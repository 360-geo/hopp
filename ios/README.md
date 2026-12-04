# Hopp for iPhone

An audio-only Hopp client: sign in, see who's online, call a teammate or take
their call. Screen sharing stays on the Mac. The other side's Mac transcribes
the call as usual: the phone joins as a regular audio participant.

The app is a thin SwiftUI layer over the shared Rust engine (`../engine`).

## Running it

```sh
../engine/scripts/build-ios.sh --debug   # builds HoppEngine/ (not checked in)
xcodegen generate                         # only after changing project.yml
open Hopp.xcodeproj
```

Pick a simulator or a connected iPhone and run. On first launch, enter the
server (the same host as in the desktop app's settings) and sign in.

Signing in opens the web app's `/login-app?client=mobile`, which ends on
`hopp:///authenticate?token=…`. That needs the web app change in
`web-app/src/lib/open-app.ts` to be deployed. Until then, paste a token from
the web app's Settings page.

## Not there yet

- Incoming calls while the app is closed or in the background (needs VoIP
  push and CallKit, plus a backend change to send the push).
- CallKit: the system call screen, the lock screen, car and headset buttons.
- Ringing on several of your own devices at once: answering on one doesn't
  stop the others yet.
- Distribution: needs the Apple Developer account (TestFlight, then a Custom
  App through Apple Business Manager and Jamf).
