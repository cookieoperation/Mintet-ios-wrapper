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
            clip.src = "data:audio/wav;base64,UklGRkQDAABXQVZFZm10IBAAAAABAAEAQB8AAIA+AAACABAAZGF0YSADAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA==";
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

/// Subclass only to install the audio unlock script before the first page
/// loads. Capacitor calls `capacitorDidLoad()` after creating the web view and
/// before loading the server URL, so the script applies to the initial document
/// and to every later navigation (including the reload after login).
final class MintetBridgeViewController: CAPBridgeViewController {
    override func capacitorDidLoad() {
        super.capacitorDidLoad()

        webView?.configuration.userContentController.addUserScript(
            WKUserScript(
                source: mintetAudioUnlockScript,
                injectionTime: .atDocumentStart,
                forMainFrameOnly: false
            )
        )
    }
}

public struct CapacitorView: UIViewControllerRepresentable {
    public func makeUIViewController(context: Context) -> CAPBridgeViewController {
        MintetBridgeViewController()
    }

    public func updateUIViewController(_ vc: CAPBridgeViewController, context: Context) {}
}
