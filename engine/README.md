# hopp_engine

The shared Rust engine for Hopp's native apps. It holds what every platform
needs and what isn't UI:

- the backend's REST API (profile, teammates, LiveKit server)
- the signaling WebSocket (`/api/auth/websocket`), with reconnects and pings
- calls: ringing, accepting, hanging up, following the desktop app's protocol
- the call's audio through LiveKit, with the platform's own microphone and
  speaker handling (`PlatformAudio`: the voice-processing unit on iOS)

The apps reach it through bindings that [UniFFI](https://mozilla.github.io/uniffi-rs/)
generates: Swift now (`../ios`), Kotlin later for Android. See `src/lib.rs`
for the API: `HoppEngine`, `EngineListener`, `CallState`.

## Building

```sh
scripts/build-ios.sh          # XCFramework + Swift bindings into ../ios/HoppEngine
scripts/build-ios.sh --debug  # faster, for the simulator
```

Needs Xcode (for the iOS SDK). libwebrtc comes prebuilt from the
`gethopp/rust-sdks` release that the locked `webrtc-sys` names;
`scripts/fetch-webrtc.sh` downloads it into `.webrtc/`.

## Tests

```sh
LK_CUSTOM_WEBRTC="$(scripts/fetch-webrtc.sh mac-arm64-release)" cargo test
```
