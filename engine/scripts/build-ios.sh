#!/usr/bin/env bash
# Builds the engine for iOS (iPhone and the simulator on Apple silicon) into
# ios/HoppEngine/, which the Xcode project uses:
#   HoppEngineFFI.xcframework  the static library and its C header
#   hopp_engine.swift          the Swift bindings
#
#   engine/scripts/build-ios.sh            release build
#   engine/scripts/build-ios.sh --debug    debug build (faster, larger)
set -euo pipefail

profile=release
cargo_profile=(--release)
if [ "${1:-}" = "--debug" ]; then
  profile=debug
  cargo_profile=()
fi

engine_dir="$(cd "$(dirname "$0")/.." && pwd)"
out_dir="$(dirname "$engine_dir")/ios/HoppEngine"
cd "$engine_dir"

# The iOS SDK comes with Xcode; xcode-select may still point at the Command
# Line Tools.
if ! xcrun --sdk iphoneos --show-sdk-path >/dev/null 2>&1; then
  if [ -d /Applications/Xcode.app ]; then
    export DEVELOPER_DIR=/Applications/Xcode.app/Contents/Developer
  else
    echo "build-ios: needs Xcode for the iOS SDK" >&2
    exit 1
  fi
fi
export IPHONEOS_DEPLOYMENT_TARGET=17.0

rustup target add aarch64-apple-ios aarch64-apple-ios-sim >/dev/null

target_dir="$(cargo metadata --format-version 1 --no-deps | python3 -c 'import json,sys; print(json.load(sys.stdin)["target_directory"])')"

build() { # rust target, libwebrtc build
  local webrtc
  webrtc="$(scripts/fetch-webrtc.sh "$2")"
  echo "build-ios: building for $1 ($profile)" >&2
  LK_CUSTOM_WEBRTC="$webrtc" cargo build "${cargo_profile[@]}" --lib --target "$1"
}
build aarch64-apple-ios ios-device-arm64-release
build aarch64-apple-ios-sim ios-simulator-arm64-release

device_lib="$target_dir/aarch64-apple-ios/$profile/libhopp_engine.a"
simulator_lib="$target_dir/aarch64-apple-ios-sim/$profile/libhopp_engine.a"

work="$(mktemp -d)"
trap 'rm -rf "$work"' EXIT

echo "build-ios: generating Swift bindings" >&2
cargo run --quiet --manifest-path bindgen/Cargo.toml --bin uniffi-bindgen -- \
  generate --library "$device_lib" --language swift --out-dir "$work/bindings"

# The header and module map go in a folder of their own, so they can't clash
# with other frameworks' module maps in Xcode's shared include folder.
headers="$work/headers/HoppEngineFFI"
mkdir -p "$headers"
cp "$work/bindings/HoppEngineFFI.h" "$headers/"
cp "$work/bindings/HoppEngineFFI.modulemap" "$headers/module.modulemap"

rm -rf "$out_dir"
mkdir -p "$out_dir"
xcodebuild -create-xcframework \
  -library "$device_lib" -headers "$work/headers" \
  -library "$simulator_lib" -headers "$work/headers" \
  -output "$out_dir/HoppEngineFFI.xcframework" >/dev/null
cp "$work/bindings/hopp_engine.swift" "$out_dir/"

echo "build-ios: done, $out_dir" >&2
