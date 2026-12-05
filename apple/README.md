# Hopp for iPhone and Mac

Two native apps on the shared Rust engine (`../engine`), which signs in,
keeps the connection to the server and runs the calls' signalling:

- **iOS/**: an audio-only iPhone app. The engine joins the call itself
  (LiveKit, the phone's microphone and speaker); CallKit gives it the
  system's call screen, the lock screen and the car. A call wakes the app
  with a VoIP push when the server has an APNs key (`APNS_KEY` and the
  rest in `../selfhost/.env.example`); without one, it rings only while the
  app is open.
- **macOS/**: the menu bar app, which replaced the Tauri app in 1.4.0. The
  call itself runs in hopp_core, as before (microphone, speakers, screen
  sharing, remote control, drawing, camera, transcription and their
  windows). The engine only signals and hands the app the call's tokens.
- **Shared/**: what both use (the Keychain, the engine's events, small views).

## Building

```sh
../engine/scripts/build-apple.sh --debug   # builds HoppEngine/ (not checked in)
xcodegen generate                           # only after changing project.yml
open Hopp.xcodeproj
```

The Mac app needs hopp_core next to it: build it first
(`cd ../core && cargo build --release`) and the build copies it into the app.
Local builds are signed ad hoc, so macOS asks for the permissions (screen
recording, accessibility, microphone) again; the CI build carries 360Geo's
Developer ID certificate, like the Tauri app did, and keeps them.

The Mac app signs in to the server in its `HoppServer` Info.plist key, which
CI sets, or the one in Settings. It takes over the Tauri app's settings and
sign-in from `~/Library/Application Support/nl.360geo.hopp/app_state.json`
the first time it starts.

## Not there yet

- iPhone: requests to join our call while the app is in the background
  (they show on the call screen), and distribution beyond TestFlight (a
  Custom App through Apple Business and Jamf).
- Mac: rooms and invites, the permissions window, updates (Sparkle) and the
  release build.
