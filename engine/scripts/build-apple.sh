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
#   engine/scripts/build-apple.sh             release build
#   engine/scripts/build-apple.sh --debug     debug build (faster, larger)
#   engine/scripts/build-apple.sh --only mac  one app's slices: mac, or ios
#                                             (the iPhone only, for a release)
set -euo pipefail

profile=release
cargo_profile=(--release)
only=""
while [ $# -gt 0 ]; do
  case "$1" in
    --debug) profile=debug; cargo_profile=() ;;
    --only) only="${2:?--only takes mac or ios}"; shift ;;
    *) echo "build-apple: unknown option $1" >&2; exit 1 ;;
  esac
  shift
done
case "$only" in
  "") slices=(device simulator macos) ;;
  ios) slices=(device) ;;
  mac) slices=(macos) ;;
  *) echo "build-apple: --only takes mac or ios" >&2; exit 1 ;;
esac
wants() { [[ " ${slices[*]} " == *" $1 "* ]]; }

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
  LK_CUSTOM_WEBRTC="$webrtc" cargo build ${cargo_profile[@]+"${cargo_profile[@]}"} --lib --target "$1"
}
libraries=()
if wants device; then
  build aarch64-apple-ios ios-device-arm64-release
  libraries+=("$target_dir/aarch64-apple-ios/$profile/libhopp_engine.a")
fi
if wants simulator; then
  build aarch64-apple-ios-sim ios-simulator-arm64-release
  libraries+=("$target_dir/aarch64-apple-ios-sim/$profile/libhopp_engine.a")
fi
if wants macos; then
  echo "build-apple: building for aarch64-apple-darwin ($profile, signalling only)" >&2
  cargo build ${cargo_profile[@]+"${cargo_profile[@]}"} --lib --target aarch64-apple-darwin --no-default-features
  libraries+=("$target_dir/aarch64-apple-darwin/$profile/libhopp_engine.a")
fi

work="$(mktemp -d)"
trap 'rm -rf "$work"' EXIT

echo "build-apple: generating Swift bindings" >&2
# The bindings are the same from every slice: the media feature changes
# nothing the apps call.
cargo run --quiet --manifest-path bindgen/Cargo.toml --bin uniffi-bindgen -- \
  generate --library "${libraries[0]}" --language swift --out-dir "$work/bindings"

# The header and module map go in a folder of their own, so they can't clash
# with other frameworks' module maps in Xcode's shared include folder.
headers="$work/headers/HoppEngineFFI"
mkdir -p "$headers"
cp "$work/bindings/HoppEngineFFI.h" "$headers/"
cp "$work/bindings/HoppEngineFFI.modulemap" "$headers/module.modulemap"

rm -rf "$out_dir"
mkdir -p "$out_dir"
xcframework_args=()
for library in "${libraries[@]}"; do
  xcframework_args+=(-library "$library" -headers "$work/headers")
done
xcodebuild -create-xcframework "${xcframework_args[@]}" \
  -output "$out_dir/HoppEngineFFI.xcframework" >/dev/null
cp "$work/bindings/hopp_engine.swift" "$out_dir/"

echo "build-apple: done, $out_dir" >&2
