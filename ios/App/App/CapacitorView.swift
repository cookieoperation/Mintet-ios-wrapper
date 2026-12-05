import SwiftUI
import Capacitor
import WebKit

/// Injected into every document before the web app runs.
///
/// Mintet's in-app sounds use Web Audio (Tone.js), while the pronunciation on
/// the home page is a plain `<audio>` element. On iOS those take different
/// routes: Web Audio goes to the ringer channel (muted by the silent switch,
/// suspended until a gesture) and `<audio>` goes to the media channel. That is
/// why pronunciation is audible while every button, pack and alert sound is
/// silent. This script fixes both halves:
///
/// 1. `navigator.audioSession.type = "playback"` moves Web Audio onto the media
///    channel (iOS 17+). It must be set synchronously inside a user gesture.
/// 2. Every `AudioContext` is tracked and resumed from a capture-phase gesture
///    listener. WKWebView can leave a context suspended or "interrupted" (after
///    a call, Siri, lock or page reload) and then every later sound fails
///    silently. Capture phase means app handlers calling stopPropagation
///    cannot hide the gesture from us.
private let mintetAudioUnlockScript = """
(function () {
    if (window.__mintetAudioUnlockInstalled) return;
    window.__mintetAudioUnlockInstalled = true;

    var contexts = [];

    function track(context) {
        if (context && contexts.indexOf(context) === -1) contexts.push(context);
        return context;
    }

    function wrapConstructor(name) {
        var Native = window[name];
        if (typeof Native !== "function") return;

        function Wrapped() {
            return track(Reflect.construct(Native, arguments));
        }
        Wrapped.prototype = Native.prototype;
        try { Object.defineProperty(Wrapped, "name", { value: Native.name }); } catch (error) {}
        window[name] = Wrapped;
    }

    wrapConstructor("AudioContext");
    wrapConstructor("webkitAudioContext");

    // Legacy unlock for iOS versions without navigator.audioSession: playing a
    // short silent clip inside the gesture moves Web Audio to the media route.
    var silentClipPlayed = false;
    function playSilentClip() {
        if (silentClipPlayed) return;
        silentClipPlayed = true;

        try {
            var clip = document.createElement("audio");
            clip.src = "data:audio/wav;base64,UklGRkQDAABXQVZFZm10IBAAAAABAAEAQB8AAIA+AAACABAAZGF0YSADAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA==";
            clip.play().catch(function () {});
        } catch (error) {}
    }

    function unlock() {
        // Synchronous inside the gesture: iOS ignores this if it is deferred.
        try {
            if (navigator.audioSession) navigator.audioSession.type = "playback";
        } catch (error) {}

        if (!navigator.audioSession) playSilentClip();

        contexts.forEach(function (context) {
            if (context.state === "running") return;

            if (context.state === "interrupted" && typeof context.suspend === "function") {
                // WebKit does not resume an interrupted context directly.
                context.suspend().then(function () {
                    return context.resume();
                }).catch(function () {});
            } else {
                context.resume().catch(function () {});
            }
        });
    }

    ["pointerdown", "touchstart", "touchend", "mousedown", "click", "keydown"]
        .forEach(function (type) {
            window.addEventListener(type, unlock, true);
        });

    document.addEventListener("visibilitychange", function () {
        if (!document.hidden) unlock();
    });
})();
"""

/// Watches the Pacman Rush / Money Quest screens and turns the game board into
/// a Live Activity (Dynamic Island on iPhone, Lock Screen banner on iPhone and
/// iPad). It reads the same DOM the player sees, so it keeps working with the
/// remote web app without any changes on the web side.
private let mintetGameActivityScript = #"""
(function () {
    if (window.__mintetGameActivityInstalled) return;
    window.__mintetGameActivityInstalled = true;

    var bridge = function () {
        try {
            return window.webkit && window.webkit.messageHandlers && window.webkit.messageHandlers.mintetLiveActivity;
        } catch (error) {
            return null;
        }
    };

    var post = function (action, game, state) {
        var target = bridge();
        if (!target) return;

        try {
            target.postMessage({ action: action, game: game, state: state });
        } catch (error) {}
    };

    var text = function (root, selector) {
        var element = root.querySelector(selector);
        return element ? (element.textContent || "").replace(/[ \t\n\r]+/g, " ").trim() : "";
    };

    var hasToken = function (element, prefix) {
        var names = (element.className || "").split(" ");
        for (var i = 0; i < names.length; i += 1) {
            if (names[i].indexOf(prefix) === 0) return true;
        }
        return false;
    };

    var clock = function (value) {
        var match = value.match(/([0-9]+):([0-9]{2})/);
        if (!match) return null;

        return {
            text: match[1] + ":" + match[2],
            seconds: parseInt(match[1], 10) * 60 + parseInt(match[2], 10)
        };
    };

    var detect = function () {
        var path = window.location.pathname || "";
        var game = null;
        if (path.indexOf("/pacman-rush") === 0) game = "Pacman Rush";
        else if (path.indexOf("/money-quest") === 0) game = "Money Quest";
        if (!game) return null;

        // The board only renders while a game view is open.
        var board = document.querySelector('[class*="gamePage"]');
        if (!board) return null;

        var rows = board.querySelectorAll('[class*="scoreRow"]');
        var mine = null;
        for (var i = 0; i < rows.length; i += 1) {
            if (hasToken(rows[i], "me") || hasToken(rows[i], "scoreMe")) {
                mine = rows[i];
                break;
            }
        }

        var remaining = clock(text(board, '[class*="timer"]'));
        var score = 0;
        var scoreLabel = game === "Pacman Rush" ? "fruit" : "gold";

        if (mine) {
            var scoreNode = mine.querySelector(game === "Pacman Rush" ? '[class*="score"]' : '[class*="scoreGold"]');
            var digits = (scoreNode ? scoreNode.textContent || "" : "").match(/[0-9]+/);
            if (digits) score = parseInt(digits[0], 10);
        }

        var status = "Playing";
        if (board.querySelector('[class*="resultCard"]')) status = "Finished";
        else if (board.querySelector('[class*="questionCard"]')) status = "Question time";
        else if (board.querySelector('[class*="lobby"]')) status = "Waiting for players";

        var detail = text(board, '[class*="eventBanner"]');

        return {
            game: game,
            state: {
                status: status,
                timer: remaining ? remaining.text : "",
                timerEndsAt: remaining && remaining.seconds > 0 ? Date.now() + remaining.seconds * 1000 : null,
                score: score,
                scoreLabel: scoreLabel,
                players: rows.length,
                detail: detail.slice(0, 60)
            }
        };
    };

    var active = false;
    var currentGame = null;
    var lastKey = "";
    var lastSentAt = 0;

    var stop = function () {
        if (!active) return;

        active = false;
        post("end", currentGame, {});
        currentGame = null;
        lastKey = "";
    };

    var tick = function () {
        var found = detect();
        if (!found) {
            stop();
            return;
        }

        var now = Date.now();
        var key = [found.state.status, found.state.score, found.state.players, found.state.detail].join("|");

        if (!active || currentGame !== found.game) {
            active = true;
            currentGame = found.game;
            lastKey = key;
            lastSentAt = now;
            post("start", found.game, found.state);
            return;
        }

        // The widget counts the clock down on its own. Push when something
        // meaningful changed, or every 15s to re-sync the countdown.
        var changed = key !== lastKey && now - lastSentAt >= 2000;
        if (changed || now - lastSentAt >= 15000) {
            lastKey = key;
            lastSentAt = now;
            post("update", currentGame, found.state);
        }
    };

    setInterval(tick, 1000);
    window.addEventListener("pagehide", stop);
    document.addEventListener("visibilitychange", function () {
        if (!document.hidden) tick();
    });
})();
"""#

/// Subclass only to install the injected scripts before the first page loads.
/// Capacitor calls `capacitorDidLoad()` after creating the web view and before
/// loading the server URL, so they apply to the initial document and to every
/// later navigation (including the reload after login).
final class MintetBridgeViewController: CAPBridgeViewController {
    private let liveActivityHandler = MintetLiveActivityMessageHandler()

    override func capacitorDidLoad() {
        super.capacitorDidLoad()

        guard let controller = webView?.configuration.userContentController else { return }

        controller.addUserScript(
            WKUserScript(
                source: mintetAudioUnlockScript,
                injectionTime: .atDocumentStart,
                forMainFrameOnly: false
            )
        )
        controller.addUserScript(
            WKUserScript(
                source: mintetGameActivityScript,
                injectionTime: .atDocumentStart,
                forMainFrameOnly: true
            )
        )
        controller.add(
            liveActivityHandler,
            name: MintetLiveActivityMessageHandler.name
        )
    }
}

public struct CapacitorView: UIViewControllerRepresentable {
    public func makeUIViewController(context: Context) -> CAPBridgeViewController {
        MintetBridgeViewController()
    }

    public func updateUIViewController(_ vc: CAPBridgeViewController, context: Context) {}
}
