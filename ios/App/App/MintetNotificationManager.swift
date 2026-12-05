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
    private let stateQueue = DispatchQueue(label: "com.mintet.notifications.state")

    private var streamTask: URLSessionDataTask?
    private var streamSession: URLSession?
    private var streamBuffer = Data()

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
        requestNotificationAuthorization()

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

    private func requestNotificationAuthorization() {
        UNUserNotificationCenter.current().requestAuthorization(
            options: [.alert, .sound, .badge]
        ) { _, _ in }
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

        let request = UNNotificationRequest(
            identifier: "mintet-\(UUID().uuidString)",
            content: content,
            trigger: nil
        )

        UNUserNotificationCenter.current().add(request)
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
        if #available(iOS 14.0, *) {
            completionHandler([.banner, .list, .sound])
        } else {
            completionHandler([.alert, .sound])
        }
    }
}
