# hopp_engine

The shared Rust engine for Hopp's native apps. It holds what every platform
needs and what isn't UI:

- the backend's REST API (profile, teammates, LiveKit server)
- the signaling WebSocket (`/api/auth/websocket`), with reconnects and pings
- calls: ringing, accepting, hanging up, following the desktop app's protocol;
  asking to join a teammate's call, and letting others into ours
- the call's audio through LiveKit, with the platform's own microphone and
  speaker handling (`PlatformAudio`: the voice-processing unit on iOS)

The Mac app runs a call's media in hopp_core instead, as the desktop app
always did: its engine is built without the `media` feature and made with
`HoppEngine::with_external_media`, which hands the app the call's tokens
(`EngineEvent::JoinCall`).

The apps reach it through bindings that [UniFFI](https://mozilla.github.io/uniffi-rs/)
generates: Swift now (`../apple`, iPhone and Mac), Kotlin later for Android. See `src/lib.rs`
for the API: `HoppEngine`, `EngineListener`, `CallState`.

## Building

```sh
scripts/build-apple.sh          # XCFramework (iPhone, simulator, Mac) + Swift bindings into ../apple/HoppEngine
scripts/build-apple.sh --debug  # faster, for the simulator
```

Needs Xcode (for the iOS SDK). libwebrtc comes prebuilt from the
`gethopp/rust-sdks` release that the locked `webrtc-sys` names;
`scripts/fetch-webrtc.sh` downloads it into `.webrtc/`.

## Tests

```sh
LK_CUSTOM_WEBRTC="$(scripts/fetch-webrtc.sh mac-arm64-release)" cargo test
```
