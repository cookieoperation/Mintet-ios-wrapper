import BackgroundTasks
import Foundation
import UIKit
import UserNotifications

/// Bridges Mintet's SSE stream and background status polling into local iOS
/// notifications. This intentionally avoids APNs so it works with a free
/// Apple ID / sideloaded build.
final class MintetNotificationManager: NSObject {
    static let shared = MintetNotificationManager()

    /// Must match BGTaskSchedulerPermittedIdentifiers in Info.plist.
    static let backgroundTaskIdentifier = "com.cookieoperation.mintet.refresh"

    private let defaults = UserDefaults.standard
    private let firstPlaceKey = "mintet.notifications.firstPlace"
    private let latestNewsIdKey = "mintet.notifications.latestNewsId"
    private let latestNewsTitleKey = "mintet.notifications.latestNewsTitle"
    private let diagnosticsVersionKey = "mintet.notifications.diagnosticsVersion"
    private let stateQueue = DispatchQueue(label: "com.mintet.notifications.state")

    /// Bump to re-run the on-device notification self-test after a build that
    /// changes notification behavior. Lets a device confirm permission and
    /// foreground presentation without relying on the server.
    private let currentDiagnosticsVersion = 4
    private static let clientIdentifier = "ios-wrapper/1.3"

    private var streamTask: URLSessionDataTask?
    private var streamSession: URLSession?
    private var streamBuffer = Data()
    private var hasShownDeniedAlert = false
    private var hasShownDiagnosticAlert = false
    private var isSelfTestScheduled = false
    /// Notifications scheduled while the app may be foreground. If the system
    /// never calls `willPresent`, the entry stays here and a timer shows an
    /// in-app fallback banner so a foreground alert is never silently lost.
    private var pendingForeground: [String: String] = [:]

    private let serverURL: URL

    private override init() {
        serverURL = MintetNotificationManager.resolveServerURL()
        super.init()
    }

    /// Prefer the URL Capacitor actually loads in the web view so the
    /// notification manager can never drift from the app's configured server.
    private static func resolveServerURL() -> URL {
        if let bundledURL = bundledServerURL() {
            return bundledURL
        }

        if let configured = Bundle.main.object(forInfoDictionaryKey: "MintetServerURL") as? String,
           let url = URL(string: configured),
           let scheme = url.scheme?.lowercased(),
           scheme == "http" || scheme == "https" {
            return url
        }

        return URL(string: "http://localhost:3000")!
    }

    private static func bundledServerURL() -> URL? {
        guard let configURL = Bundle.main.url(forResource: "capacitor.config", withExtension: "json"),
              let data = try? Data(contentsOf: configURL),
              let object = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
              let server = object["server"] as? [String: Any],
              let urlString = server["url"] as? String,
              let url = URL(string: urlString),
              let scheme = url.scheme?.lowercased(),
              scheme == "http" || scheme == "https" else {
            return nil
        }

        return url
    }

    /// Call once during application launch, before the app finishes launching.
    func configure() {
        UNUserNotificationCenter.current().delegate = self
        refreshNotificationAuthorization()
        NSLog("[Mintet] notification manager configured for \(serverURL.absoluteString)")

        NotificationCenter.default.addObserver(
            self,
            selector: #selector(appDidBecomeActive),
            name: UIApplication.didBecomeActiveNotification,
            object: nil
        )
        NotificationCenter.default.addObserver(
            self,
            selector: #selector(appDidEnterBackground),
            name: UIApplication.didEnterBackgroundNotification,
            object: nil
        )
    }

    /// Must be called in didFinishLaunchingWithOptions.
    func registerBackgroundTask() {
        BGTaskScheduler.shared.register(
            forTaskWithIdentifier: Self.backgroundTaskIdentifier,
            using: nil
        ) { [weak self] task in
            guard let refreshTask = task as? BGAppRefreshTask else {
                task.setTaskCompleted(success: false)
                return
            }

            self?.handleBackgroundRefresh(refreshTask)
        }
    }

    func scheduleBackgroundRefresh() {
        let request = BGAppRefreshTaskRequest(identifier: Self.backgroundTaskIdentifier)
        request.earliestBeginDate = Date(timeIntervalSinceNow: 15 * 60)

        do {
            try BGTaskScheduler.shared.submit(request)
        } catch {
            // iOS may reject duplicate requests; this is expected occasionally.
        }
    }

    /// Checks the real permission state instead of assuming the prompt was
    /// accepted. Denied permission is the most common reason a sideloaded
    /// build shows nothing even though the network side is healthy.
    private func refreshNotificationAuthorization() {
        let center = UNUserNotificationCenter.current()

        center.getNotificationSettings { [weak self] settings in
            guard let self else { return }

            NSLog("[Mintet] notification authorization status: \(settings.authorizationStatus.rawValue)")
            self.report("settings", settings: settings)

            switch settings.authorizationStatus {
            case .notDetermined:
                center.requestAuthorization(options: [.alert, .sound, .badge]) { granted, error in
                    if let error {
                        NSLog("[Mintet] notification authorization failed: \(error.localizedDescription)")
                    }
                    NSLog("[Mintet] notification authorization granted: \(granted)")
                    self.report(
                        "authorization",
                        detail: "granted=\(granted) error=\(error?.localizedDescription ?? "none")"
                    )

                    DispatchQueue.main.async {
                        if granted {
                            self.runOnDeviceSelfTestIfNeeded()
                        } else {
                            self.presentNotificationsDisabledAlert()
                        }
                    }
                }

            case .denied:
                DispatchQueue.main.async {
                    self.presentNotificationsDisabledAlert()
                }

            case .authorized, .provisional, .ephemeral:
                DispatchQueue.main.async {
                    self.runOnDeviceSelfTestIfNeeded()
                }

            @unknown default:
                break
            }
        }
    }

    /// Proves permission and foreground presentation work without involving
    /// the server. Runs once per diagnostics version so reinstalling a fresh
    /// build gives a clear yes/no signal.
    private func runOnDeviceSelfTestIfNeeded() {
        DispatchQueue.main.async { [weak self] in
            self?.runSelfTestOnMain(attempt: 0)
        }
    }

    /// Waits until the app is actually foreground-active before firing. This
    /// removes the main source of ambiguity: a self-test scheduled at launch
    /// is meaningless if the user backgrounds the app three seconds later.
    private func runSelfTestOnMain(attempt: Int) {
        guard defaults.integer(forKey: diagnosticsVersionKey) < currentDiagnosticsVersion else {
            return
        }
        guard !isSelfTestScheduled else { return }

        guard UIApplication.shared.applicationState == .active else {
            guard attempt < 30 else { return }
            DispatchQueue.main.asyncAfter(deadline: .now() + 1) { [weak self] in
                self?.runSelfTestOnMain(attempt: attempt + 1)
            }
            return
        }

        isSelfTestScheduled = true
        defaults.set(currentDiagnosticsVersion, forKey: diagnosticsVersionKey)
        NSLog("[Mintet] scheduling on-device notification self-test (app active)")

        DispatchQueue.main.asyncAfter(deadline: .now() + 2) { [weak self] in
            self?.notifyUser(
                title: "Mintet notifications are working",
                body: "This test was generated on your device, so alerts are enabled."
            )
        }
    }

    private func presentNotificationsDisabledAlert() {
        guard !hasShownDeniedAlert else { return }
        hasShownDeniedAlert = true

        let show = { [weak self] in
            guard let self else { return }

            guard let scene = UIApplication.shared.connectedScenes
                .compactMap({ $0 as? UIWindowScene })
                .first(where: { $0.activationState == .foregroundActive }),
                  let window = scene.windows.first(where: { $0.isKeyWindow }) ?? scene.windows.first,
                  let root = window.rootViewController else {
                self.hasShownDeniedAlert = false
                return
            }

            guard root.presentedViewController == nil else { return }

            let alert = UIAlertController(
                title: "Notifications are turned off",
                message: "Mintet cannot show news or leaderboard alerts until notifications are allowed. Open Settings and enable Notifications for Mintet.",
                preferredStyle: .alert
            )

            alert.addAction(UIAlertAction(title: "Open Settings", style: .default) { _ in
                if let url = URL(string: UIApplication.openSettingsURLString) {
                    UIApplication.shared.open(url)
                }
            })
            alert.addAction(UIAlertAction(title: "Later", style: .cancel))
            root.present(alert, animated: true)
        }

        if Thread.isMainThread {
            show()
        } else {
            DispatchQueue.main.async(execute: show)
        }
    }

    private func presentDiagnosticAlert(title: String, message: String) {
        guard !hasShownDiagnosticAlert else { return }
        hasShownDiagnosticAlert = true

        DispatchQueue.main.async {
            guard let scene = UIApplication.shared.connectedScenes
                .compactMap({ $0 as? UIWindowScene })
                .first(where: { $0.activationState == .foregroundActive }),
                  let window = scene.windows.first(where: { $0.isKeyWindow }) ?? scene.windows.first,
                  let root = window.rootViewController,
                  root.presentedViewController == nil else {
                return
            }

            let alert = UIAlertController(
                title: title,
                message: message,
                preferredStyle: .alert
            )
            alert.addAction(UIAlertAction(title: "OK", style: .default))
            root.present(alert, animated: true)
        }
    }

    /// Posts device-side notification state to the server so failures are
    /// visible without Xcode or a Mac. Best-effort only.
    private func report(
        _ event: String,
        detail: String? = nil,
        settings: UNNotificationSettings? = nil
    ) {
        DispatchQueue.main.async {
            let appState = UIApplication.shared.applicationState

            var payload: [String: Any] = [
                "event": event,
                "build": Self.clientIdentifier,
                "server": self.serverURL.absoluteString,
                "appState": Self.describe(appState: appState)
            ]

            if let detail {
                payload["detail"] = detail
            }

            if let settings {
                payload["authorizationStatus"] = settings.authorizationStatus.rawValue
                payload["alertSetting"] = settings.alertSetting.rawValue
                payload["soundSetting"] = settings.soundSetting.rawValue
                payload["badgeSetting"] = settings.badgeSetting.rawValue
                payload["notificationCenterSetting"] = settings.notificationCenterSetting.rawValue
                payload["showPreviewsSetting"] = settings.showPreviewsSetting.rawValue
                payload["alertStyle"] = settings.alertStyle.rawValue
                payload["scheduledDeliverySetting"] = settings.scheduledDeliverySetting.rawValue
                payload["timeSensitiveSetting"] = settings.timeSensitiveSetting.rawValue
            }

            guard let body = try? JSONSerialization.data(withJSONObject: payload) else {
                return
            }

            var request = URLRequest(
                url: self.serverURL.appendingPathComponent("api/notifications/client-report")
            )
            request.httpMethod = "POST"
            request.timeoutInterval = 10
            request.setValue("application/json", forHTTPHeaderField: "Content-Type")
            request.setValue(Self.clientIdentifier, forHTTPHeaderField: "X-Mintet-Client")
            request.httpBody = body

            URLSession.shared.dataTask(with: request).resume()
        }
    }

    private static func describe(appState: UIApplication.State) -> String {
        switch appState {
        case .active:
            return "active"
        case .inactive:
            return "inactive"
        case .background:
            return "background"
        @unknown default:
            return "unknown"
        }
    }

    @objc private func appDidBecomeActive() {
        // Force a fresh connection. An SSE task can survive a suspend in a
        // half-dead state where no error is reported, which would otherwise
        // leave the app receiving no events for the whole foreground session.
        stopStream()
        startStream()

        // SSE is only alive while the app is active, so compare the latest
        // status again on every foreground. This catches anything posted while
        // the app was suspended, even if iOS never ran the background task.
        pollStatus(notify: true)
        refreshNotificationAuthorization()
        scheduleBackgroundRefresh()
    }

    @objc private func appDidEnterBackground() {
        stopStream()
        scheduleBackgroundRefresh()
    }

    // MARK: - SSE while active

    func startStream() {
        guard streamTask == nil else { return }

        var request = URLRequest(
            url: serverURL.appendingPathComponent("api/notifications/stream")
        )
        request.timeoutInterval = 60 * 60
        request.cachePolicy = .reloadIgnoringLocalCacheData
        request.setValue("text/event-stream", forHTTPHeaderField: "Accept")
        request.setValue("no-cache", forHTTPHeaderField: "Cache-Control")
        request.setValue(Self.clientIdentifier, forHTTPHeaderField: "X-Mintet-Client")

        let configuration = URLSessionConfiguration.default
        configuration.timeoutIntervalForRequest = 60 * 60
        configuration.requestCachePolicy = .reloadIgnoringLocalCacheData

        let session = URLSession(
            configuration: configuration,
            delegate: self,
            delegateQueue: nil
        )

        streamSession = session
        streamBuffer.removeAll(keepingCapacity: true)
        NSLog("[Mintet] opening SSE stream at \(request.url?.absoluteString ?? "unknown")")
        streamTask = session.dataTask(with: request)
        streamTask?.resume()
    }

    func stopStream() {
        streamTask?.cancel()
        streamTask = nil
        streamSession?.invalidateAndCancel()
        streamSession = nil
        streamBuffer.removeAll(keepingCapacity: true)
    }

    // MARK: - Background polling

    private func handleBackgroundRefresh(_ task: BGAppRefreshTask) {
        scheduleBackgroundRefresh()

        let lock = NSLock()
        var completed = false

        let complete: (Bool) -> Void = { success in
            lock.lock()
            defer { lock.unlock() }
            guard !completed else { return }
            completed = true
            task.setTaskCompleted(success: success)
        }

        task.expirationHandler = {
            complete(false)
        }

        pollStatus { success in
            complete(success)
        }
    }

    func pollStatus(
        notify: Bool = true,
        completion: ((Bool) -> Void)? = nil
    ) {
        var request = URLRequest(
            url: serverURL.appendingPathComponent("api/status/latest")
        )
        request.timeoutInterval = 20
        request.cachePolicy = .reloadIgnoringLocalCacheData
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        request.setValue(Self.clientIdentifier, forHTTPHeaderField: "X-Mintet-Client")

        URLSession.shared.dataTask(with: request) { [weak self] data, response, error in
            guard let self,
                  error == nil,
                  let httpResponse = response as? HTTPURLResponse,
                  (200..<300).contains(httpResponse.statusCode),
                  let data else {
                completion?(false)
                return
            }

            do {
                let status = try JSONDecoder().decode(MintetStatus.self, from: data)
                self.apply(status: status, notify: notify)
                completion?(true)
            } catch {
                completion?(false)
            }
        }.resume()
    }

    // MARK: - State comparison

    @discardableResult
    private func apply(
        status: MintetStatus,
        notify: Bool,
        fallbackTitle: String? = nil,
        fallbackBody: String? = nil
    ) -> Bool {
        stateQueue.sync {
            var changed = false

            let oldFirstPlace = defaults.string(forKey: firstPlaceKey)
            if let firstPlace = status.firstPlace?.trimmingCharacters(in: .whitespacesAndNewlines),
               !firstPlace.isEmpty {
                if let oldFirstPlace, oldFirstPlace != firstPlace {
                    changed = true

                    if notify {
                        notifyUser(
                            title: fallbackTitle ?? "Mintet leaderboard",
                            body: fallbackBody ?? "\(firstPlace) moved to 1st place"
                        )
                    }
                }

                defaults.set(firstPlace, forKey: firstPlaceKey)
            }

            let oldNewsId = defaults.object(forKey: latestNewsIdKey) as? Int
            if let latestNewsId = status.latestNewsId, latestNewsId > 0 {
                if let oldNewsId, latestNewsId > oldNewsId {
                    changed = true

                    if notify {
                        notifyUser(
                            title: fallbackTitle ?? "New Mintet news post",
                            body: fallbackBody
                                ?? "New news post: \(status.latestNewsTitle ?? "Untitled")"
                        )
                    }
                }

                defaults.set(latestNewsId, forKey: latestNewsIdKey)
            }

            if let latestNewsTitle = status.latestNewsTitle {
                defaults.set(latestNewsTitle, forKey: latestNewsTitleKey)
            }

            return changed
        }
    }

    private func handle(eventName: String, payload: [String: Any]) {
        let title = payload["title"] as? String ?? "Mintet"
        let body = payload["body"] as? String ?? ""
        let data = payload["data"] as? [String: Any] ?? [:]

        switch eventName {
        case "leaderboard.first_place_changed":
            let status = MintetStatus(
                firstPlace: data["firstPlace"] as? String,
                latestNewsId: nil,
                latestNewsTitle: nil
            )
            apply(status: status, notify: true, fallbackTitle: title, fallbackBody: body)

        case "news.created":
            let status = MintetStatus(
                firstPlace: nil,
                latestNewsId: data["latestNewsId"] as? Int,
                latestNewsTitle: data["latestNewsTitle"] as? String
            )
            apply(status: status, notify: true, fallbackTitle: title, fallbackBody: body)

        default:
            // Includes notification.test, which is sent by the admin test
            // endpoint. Generic events still produce a visible notification.
            if !body.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                notifyUser(title: title, body: body)
            }
        }
    }

    private func notifyUser(title: String, body: String) {
        let content = UNMutableNotificationContent()
        content.title = title
        content.body = body
        content.sound = .default

        let identifier = "mintet-\(UUID().uuidString)"
        let request = UNNotificationRequest(
            identifier: identifier,
            content: content,
            trigger: nil
        )

        let center = UNUserNotificationCenter.current()
        // The delegate is a weak reference. Re-assert it at delivery time in
        // case anything cleared it between launch and now.
        center.delegate = self
        let delegateIsSelf = (center.delegate as AnyObject?) === self

        DispatchQueue.main.async {
            self.pendingForeground[identifier] = title
        }

        center.add(request) { error in
            if let error {
                DispatchQueue.main.async {
                    self.pendingForeground.removeValue(forKey: identifier)
                }
                NSLog("[Mintet] failed to queue local notification: \(error.localizedDescription)")
                self.report(
                    "schedule-failed",
                    detail: "\(error.localizedDescription) delegateIsSelf=\(delegateIsSelf)"
                )
                self.presentDiagnosticAlert(
                    title: "Notification failed",
                    message: error.localizedDescription
                )
            } else {
                NSLog("[Mintet] local notification queued: \(title)")
                self.report(
                    "scheduled",
                    detail: "\(title) delegateIsSelf=\(delegateIsSelf)"
                )
                self.reportDeliveryState(identifier: identifier, expectedTitle: title)
                self.scheduleForegroundFallback(identifier: identifier, body: body)
            }
        }
    }

    /// If `willPresent` has not fired shortly after scheduling, the system is
    /// not presenting the notification even though the app is foreground.
    /// Show an in-app banner so the alert is still visible, and report it.
    private func scheduleForegroundFallback(identifier: String, body: String) {
        DispatchQueue.main.asyncAfter(deadline: .now() + 2) { [weak self] in
            guard let self, let title = self.pendingForeground[identifier] else {
                return
            }

            self.pendingForeground.removeValue(forKey: identifier)

            let state = UIApplication.shared.applicationState
            self.report(
                "presented-fallback",
                detail: "\(title) appState=\(Self.describe(appState: state))"
            )

            if state == .active {
                self.presentInAppBanner(title: title, body: body)
            }
        }
    }

    /// Confirms whether the request actually reached the system. A delivered
    /// notification that produced no `willPresent` means the banner was
    /// suppressed by the device; a still-pending request means scheduling.
    private func reportDeliveryState(identifier: String, expectedTitle: String) {
        DispatchQueue.main.asyncAfter(deadline: .now() + 4) {
            let appState = UIApplication.shared.applicationState
            let center = UNUserNotificationCenter.current()

            center.getPendingNotificationRequests { pending in
                center.getDeliveredNotifications { delivered in
                    let isPending = pending.contains { $0.identifier == identifier }
                    let isDelivered = delivered.contains {
                        $0.request.identifier == identifier
                    }
                    let delegateIsSelf = (center.delegate as AnyObject?) === self

                    self.report(
                        "delivery-state",
                        detail: "expected=[\(expectedTitle)] isPending=\(isPending) isDelivered=\(isDelivered) delegateIsSelf=\(delegateIsSelf) appState=\(Self.describe(appState: appState)) pendingCount=\(pending.count) deliveredCount=\(delivered.count)"
                    )
                }
            }
        }
    }

    /// Native top banner used when the system does not present a foreground
    /// notification. Keeps alerts visible regardless of Focus or system
    /// notification presentation behavior.
    private func presentInAppBanner(title: String, body: String) {
        DispatchQueue.main.async {
            guard let scene = UIApplication.shared.connectedScenes
                .compactMap({ $0 as? UIWindowScene })
                .first(where: { $0.activationState == .foregroundActive }),
                  let window = scene.windows.first(where: { $0.isKeyWindow }) ?? scene.windows.first else {
                return
            }

            let banner = UIView()
            banner.backgroundColor = .secondarySystemBackground
            banner.layer.cornerRadius = 16
            banner.layer.cornerCurve = .continuous
            banner.layer.shadowColor = UIColor.black.cgColor
            banner.layer.shadowOpacity = 0.18
            banner.layer.shadowRadius = 12
            banner.layer.shadowOffset = CGSize(width: 0, height: 6)
            banner.translatesAutoresizingMaskIntoConstraints = false

            let titleLabel = UILabel()
            titleLabel.text = title
            titleLabel.font = .preferredFont(forTextStyle: .headline)
            titleLabel.textColor = .label
            titleLabel.numberOfLines = 1

            let bodyLabel = UILabel()
            bodyLabel.text = body
            bodyLabel.font = .preferredFont(forTextStyle: .subheadline)
            bodyLabel.textColor = .secondaryLabel
            bodyLabel.numberOfLines = 2

            let stack = UIStackView(arrangedSubviews: [titleLabel, bodyLabel])
            stack.axis = .vertical
            stack.spacing = 2
            stack.translatesAutoresizingMaskIntoConstraints = false

            banner.addSubview(stack)
            window.addSubview(banner)

            NSLayoutConstraint.activate([
                banner.leadingAnchor.constraint(
                    equalTo: window.safeAreaLayoutGuide.leadingAnchor,
                    constant: 12
                ),
                banner.trailingAnchor.constraint(
                    equalTo: window.safeAreaLayoutGuide.trailingAnchor,
                    constant: -12
                ),
                banner.topAnchor.constraint(
                    equalTo: window.safeAreaLayoutGuide.topAnchor,
                    constant: 8
                ),
                stack.leadingAnchor.constraint(equalTo: banner.leadingAnchor, constant: 16),
                stack.trailingAnchor.constraint(equalTo: banner.trailingAnchor, constant: -16),
                stack.topAnchor.constraint(equalTo: banner.topAnchor, constant: 12),
                stack.bottomAnchor.constraint(equalTo: banner.bottomAnchor, constant: -12)
            ])

            banner.alpha = 0
            banner.transform = CGAffineTransform(translationX: 0, y: -24)
            UIView.animate(withDuration: 0.25) {
                banner.alpha = 1
                banner.transform = .identity
            }

            DispatchQueue.main.asyncAfter(deadline: .now() + 5) {
                UIView.animate(
                    withDuration: 0.25,
                    animations: {
                        banner.alpha = 0
                        banner.transform = CGAffineTransform(translationX: 0, y: -24)
                    },
                    completion: { _ in
                        banner.removeFromSuperview()
                    }
                )
            }
        }
    }

    // MARK: - SSE parsing

    private func consumeStreamBuffer() {
        let separator = Data("\n\n".utf8)

        while let separatorRange = streamBuffer.range(of: separator) {
            let eventData = streamBuffer.subdata(in: 0..<separatorRange.lowerBound)
            streamBuffer.removeSubrange(0..<separatorRange.upperBound)
            parse(eventData: eventData)
        }
    }

    private func parse(eventData: Data) {
        guard let text = String(data: eventData, encoding: .utf8) else { return }

        var eventName = "message"
        var dataLines: [String] = []

        for line in text.split(whereSeparator: \.isNewline) {
            if line.hasPrefix("event:") {
                eventName = String(line.dropFirst("event:".count))
                    .trimmingCharacters(in: .whitespaces)
            } else if line.hasPrefix("data:") {
                dataLines.append(
                    String(line.dropFirst("data:".count))
                        .trimmingCharacters(in: .whitespaces)
                )
            }
        }

        guard !dataLines.isEmpty else { return }

        let payloadData = Data(dataLines.joined(separator: "\n").utf8)

        if eventName == "snapshot" {
            if let status = try? JSONDecoder().decode(MintetStatus.self, from: payloadData) {
                // Notify when the snapshot differs from the last state we
                // stored. This is how changes made while the app was closed or
                // suspended are surfaced on the next launch/foreground.
                // A fresh install has no stored state, so it seeds silently.
                apply(status: status, notify: true)
            }
            return
        }

        if eventName == "ping" {
            return
        }

        guard let object = try? JSONSerialization.jsonObject(with: payloadData),
              let payload = object as? [String: Any] else {
            return
        }

        handle(eventName: eventName, payload: payload)
    }
}

private struct MintetStatus: Decodable {
    let firstPlace: String?
    let latestNewsId: Int?
    let latestNewsTitle: String?
}

extension MintetNotificationManager: URLSessionDataDelegate {
    func urlSession(
        _ session: URLSession,
        dataTask: URLSessionDataTask,
        didReceive response: URLResponse,
        completionHandler: @escaping (URLSession.ResponseDisposition) -> Void
    ) {
        if let httpResponse = response as? HTTPURLResponse {
            NSLog("[Mintet] SSE response status: \(httpResponse.statusCode)")
        }

        completionHandler(.allow)
    }

    func urlSession(
        _ session: URLSession,
        dataTask: URLSessionDataTask,
        didReceive data: Data
    ) {
        streamBuffer.append(data)
        consumeStreamBuffer()
    }

    func urlSession(
        _ session: URLSession,
        task: URLSessionTask,
        didCompleteWithError error: Error?
    ) {
        if let error {
            NSLog("[Mintet] SSE stream ended: \(error.localizedDescription)")
        } else {
            NSLog("[Mintet] SSE stream ended without error")
        }

        streamTask = nil
        streamSession?.invalidateAndCancel()
        streamSession = nil
        streamBuffer.removeAll(keepingCapacity: true)

        guard UIApplication.shared.applicationState == .active else { return }

        DispatchQueue.main.asyncAfter(deadline: .now() + 5) { [weak self] in
            guard let self, UIApplication.shared.applicationState == .active else { return }
            self.startStream()
        }
    }
}

extension MintetNotificationManager: UNUserNotificationCenterDelegate {
    func userNotificationCenter(
        _ center: UNUserNotificationCenter,
        willPresent notification: UNNotification,
        withCompletionHandler completionHandler: @escaping (UNNotificationPresentationOptions) -> Void
    ) {
        let identifier = notification.request.identifier
        DispatchQueue.main.async { [weak self] in
            self?.pendingForeground.removeValue(forKey: identifier)
        }

        report("presented", detail: notification.request.content.title)

        if #available(iOS 14.0, *) {
            completionHandler([.banner, .list, .sound])
        } else {
            completionHandler([.alert, .sound])
        }
    }
}
