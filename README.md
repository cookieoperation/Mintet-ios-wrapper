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

## Live Activities (Dynamic Island / Lock Screen)

Playing Pacman Rush or Money Quest shows a Live Activity: the Dynamic Island on
iPhone, and a Lock Screen banner on iPhone and iPad. It displays the game, the
player's score (fruit or gold), the clock, the room size and the current status
(waiting, playing, question time, finished).

- `ios/App/MintetWidgets` is the WidgetKit extension with the Dynamic Island
  and Lock Screen UI.
- `ios/App/Shared/MintetGameActivityAttributes.swift` is compiled into both the
  app and the extension so they share the activity state type.
- `ios/App/App/MintetLiveActivityManager.swift` starts, updates and ends the
  activity through ActivityKit.
- The document-start script in `CapacitorView.swift` watches the game screens
  and posts state changes to the app, so the remote web app needs no changes.
  The widget counts the clock down by itself; the app only pushes when the game
  state changes (or every 15 seconds to re-sync).

Live Activities require iOS 16.1+, so the deployment target is 16.2. Dynamic
Island needs an iPhone 14 Pro or newer; iPad shows the Lock Screen presentation
on iPadOS 17+. If Live Activities are disabled in Settings, the game keeps
working without one.

## Build

```bash
npm ci
npx cap sync ios
```

Then build the `App` scheme in Xcode, or push to `main` to run the unsigned IPA
GitHub Actions workflow.
