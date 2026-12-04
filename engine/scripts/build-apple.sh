#!/usr/bin/env bash
# Builds the engine for the Apple apps into apple/HoppEngine/, which the Xcode
# project uses:
#   HoppEngineFFI.xcframework  the static libraries and their C header: the
#                              iPhone, its simulator (Apple silicon) and macOS
#   hopp_engine.swift          the Swift bindings
#
# The macOS slice signals only (no `media` feature): the Mac app's calls run in
# hopp_core, so it needs neither LiveKit nor WebRTC.
#
#   engine/scripts/build-apple.sh            release build
#   engine/scripts/build-apple.sh --debug    debug build (faster, larger)
set -euo pipefail

profile=release
cargo_profile=(--release)
if [ "${1:-}" = "--debug" ]; then
  profile=debug
  cargo_profile=()
fi

engine_dir="$(cd "$(dirname "$0")/.." && pwd)"
out_dir="$(dirname "$engine_dir")/apple/HoppEngine"
cd "$engine_dir"

# The iOS SDK comes with Xcode; xcode-select may still point at the Command
# Line Tools.
if ! xcrun --sdk iphoneos --show-sdk-path >/dev/null 2>&1; then
  if [ -d /Applications/Xcode.app ]; then
    export DEVELOPER_DIR=/Applications/Xcode.app/Contents/Developer
  else
    echo "build-apple: needs Xcode for the iOS SDK" >&2
    exit 1
  fi
fi
export IPHONEOS_DEPLOYMENT_TARGET=17.0
export MACOSX_DEPLOYMENT_TARGET=14.0

rustup target add aarch64-apple-ios aarch64-apple-ios-sim aarch64-apple-darwin >/dev/null

target_dir="$(cargo metadata --format-version 1 --no-deps | python3 -c 'import json,sys; print(json.load(sys.stdin)["target_directory"])')"

build() { # rust target, libwebrtc build
  local webrtc
  webrtc="$(scripts/fetch-webrtc.sh "$2")"
  echo "build-apple: building for $1 ($profile)" >&2
  LK_CUSTOM_WEBRTC="$webrtc" cargo build "${cargo_profile[@]}" --lib --target "$1"
}
build aarch64-apple-ios ios-device-arm64-release
build aarch64-apple-ios-sim ios-simulator-arm64-release
echo "build-apple: building for aarch64-apple-darwin ($profile, signalling only)" >&2
cargo build "${cargo_profile[@]}" --lib --target aarch64-apple-darwin --no-default-features

device_lib="$target_dir/aarch64-apple-ios/$profile/libhopp_engine.a"
simulator_lib="$target_dir/aarch64-apple-ios-sim/$profile/libhopp_engine.a"
macos_lib="$target_dir/aarch64-apple-darwin/$profile/libhopp_engine.a"

work="$(mktemp -d)"
trap 'rm -rf "$work"' EXIT

echo "build-apple: generating Swift bindings" >&2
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
  -library "$macos_lib" -headers "$work/headers" \
  -output "$out_dir/HoppEngineFFI.xcframework" >/dev/null
cp "$work/bindings/hopp_engine.swift" "$out_dir/"

echo "build-apple: done, $out_dir" >&2
