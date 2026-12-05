import ActivityKit
import Foundation
import WebKit

/// Owns the single Live Activity used for an ongoing Mintet game.
///
/// The activity is driven from the web view by a document-start script (see
/// `CapacitorView.swift`), so the wrapper works with the remote web app without
/// needing it to know anything about ActivityKit.
final class MintetLiveActivityManager {
    static let shared = MintetLiveActivityManager()

    private let lock = NSLock()
    private var activity: Activity<MintetGameActivityAttributes>?

    private init() {}

    var isEnabled: Bool {
        ActivityAuthorizationInfo().areActivitiesEnabled
    }

    func handle(action: String, payload: [String: Any]) {
        let game = payload["game"] as? String ?? "Mintet"
        let rawState = payload["state"] as? [String: Any] ?? [:]
        let state = MintetGameActivityAttributes.ContentState(
            game: game,
            status: rawState["status"] as? String ?? "",
            timer: rawState["timer"] as? String ?? "",
            timerEndsAt: (rawState["timerEndsAt"] as? Double).map {
                Date(timeIntervalSince1970: $0 / 1000)
            },
            score: rawState["score"] as? Int ?? 0,
            scoreLabel: rawState["scoreLabel"] as? String ?? "score",
            players: rawState["players"] as? Int ?? 0,
            detail: rawState["detail"] as? String,
            updatedAt: Date()
        )

        switch action {
        case "start":
            start(game: game, state: state)
        case "update":
            update(state: state)
        case "end":
            end()
        default:
            break
        }
    }

    func start(game: String, state: MintetGameActivityAttributes.ContentState) {
        guard isEnabled else { return }

        lock.lock()
        let existing = activity
        lock.unlock()

        if let existing, existing.attributes.gameName == game {
            update(state: state)
            return
        }

        if existing != nil {
            end()
        }

        // Clear activities left behind by a crash or force quit.
        for stale in Activity<MintetGameActivityAttributes>.activities {
            Task { await stale.end(nil, dismissalPolicy: .immediate) }
        }

        do {
            let attributes = MintetGameActivityAttributes(gameName: game)
            let content = ActivityContent(
                state: state,
                staleDate: Date().addingTimeInterval(15 * 60)
            )
            let requested = try Activity.request(
                attributes: attributes,
                content: content,
                pushType: nil
            )

            lock.lock()
            activity = requested
            lock.unlock()
        } catch {
            NSLog("[Mintet] unable to start live activity: \(error.localizedDescription)")
        }
    }

    func update(state: MintetGameActivityAttributes.ContentState) {
        lock.lock()
        let current = activity
        lock.unlock()

        guard let current else { return }

        let content = ActivityContent(
            state: state,
            staleDate: Date().addingTimeInterval(15 * 60)
        )
        Task { await current.update(content) }
    }

    func end() {
        lock.lock()
        let current = activity
        activity = nil
        lock.unlock()

        guard let current else { return }
        Task { await current.end(nil, dismissalPolicy: .immediate) }
    }
}

/// Receives `{ action, game, state }` messages from the injected game watcher.
final class MintetLiveActivityMessageHandler: NSObject, WKScriptMessageHandler {
    static let name = "mintetLiveActivity"

    func userContentController(
        _ userContentController: WKUserContentController,
        didReceive message: WKScriptMessage
    ) {
        guard message.name == Self.name,
              let payload = message.body as? [String: Any],
              let action = payload["action"] as? String else {
            return
        }

        DispatchQueue.main.async {
            MintetLiveActivityManager.shared.handle(action: action, payload: payload)
        }
    }
}
