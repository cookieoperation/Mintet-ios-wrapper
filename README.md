# Mintet iOS wrapper

Capacitor wrapper for the Mintet web app. The app loads the server configured
in `capacitor.config.json` and adds native local notifications for leaderboard
changes, new news posts, and notification-service test events.

## Configuration

Set the server URL in `capacitor.config.json` (`server.url`). The notification
manager reads the URL Capacitor copies into the app bundle, so it always uses
the same server as the web view. `MintetServerURL` in `ios/App/App/Info.plist`
is still used as a fallback for builds without a bundled config.

## How notifications work

Mintet does not use APNs because the app is sideloaded with a free Apple ID.
Instead:

- While the app is active, `GET /api/notifications/stream` keeps a Server-Sent
  Events connection open and shows local notifications immediately.
- On every foreground transition the app reconnects the stream and polls
  `GET /api/status/latest`, so changes that happened while the app was closed
  or suspended are reported on the next open.
- While backgrounded, `BGAppRefreshTask` polls the status endpoint when iOS
  decides to run it. Background execution is best-effort; iOS may delay or skip
  refreshes for sideloaded apps.
- `POST /api/notifications/test` sends a `notification.test` event that appears
  as a local notification, which is useful for checking setup.

Notification permission is requested on first launch. If notifications were
previously denied, the app shows an alert with a shortcut to Settings. On the
first launch after this diagnostics version, the app also posts a local
"Mintet notifications are working" notification about three seconds after
opening. If that does not appear, the problem is permission or device settings,
not the server.

The app identifies itself to the server as `ios-wrapper/1.0` through the
`X-Mintet-Client` header. The server logs SSE connections with that header, so
you can confirm the installed build is actually connected.

## How audio works

The web app uses two different audio paths, which iOS treats differently:

- The pronunciation on the home page is a plain `<audio>` element. iOS routes
  it to the media channel, so it plays normally.
- Every other sound (buttons, pack openings, alerts) uses Web Audio via
  Tone.js. iOS routes Web Audio to the ringer channel, which the silent switch
  mutes and which WKWebView suspends until a user gesture. After an
  interruption (call, Siri, lock screen) it can stay suspended forever.

`MintetBridgeViewController` injects a script into every page before it runs
(see `ios/App/App/CapacitorView.swift`). The script sets
`navigator.audioSession.type = "playback"` inside a user gesture (iOS 17+),
tracks every `AudioContext`, and resumes suspended or interrupted contexts from
a capture-phase gesture listener. On older iOS versions it falls back to
playing a silent clip, the legacy way of moving Web Audio to the media route.
`AppDelegate` also re-activates the native `AVAudioSession` after interruptions,
media services resets, and whenever the app becomes active again.

## Build

```bash
npm ci
npx cap sync ios
```

Then build the `App` scheme in Xcode, or push to `main` to run the unsigned IPA
GitHub Actions workflow.
