#!/usr/bin/env bash
# Downloads the prebuilt libwebrtc that the locked webrtc-sys expects, for one
# platform, and prints the directory to pass as LK_CUSTOM_WEBRTC.
#
# webrtc-sys would download it itself, but into a folder inside its build
# cache, which shared build caches (mbx) can't write to.
#
#   scripts/fetch-webrtc.sh mac-arm64-release
#   scripts/fetch-webrtc.sh ios-device-arm64-release
#   scripts/fetch-webrtc.sh ios-simulator-arm64-release
set -euo pipefail

triple="${1:?usage: fetch-webrtc.sh <triple, e.g. ios-device-arm64-release>}"
engine_dir="$(cd "$(dirname "$0")/.." && pwd)"

# The tag webrtc-sys was built against, from the locked webrtc-sys-build.
build_lib="$(cd "$engine_dir" && cargo metadata --format-version 1 --locked 2>/dev/null \
  | python3 -c 'import json,sys,os; m=json.load(sys.stdin); print(next(os.path.join(os.path.dirname(p["manifest_path"]),"src","lib.rs") for p in m["packages"] if p["name"]=="webrtc-sys-build"))')"
tag="$(sed -n 's/^pub const WEBRTC_TAG: &str = "\(.*\)";/\1/p' "$build_lib")"
[ -n "$tag" ] || { echo "fetch-webrtc: no WEBRTC_TAG in $build_lib" >&2; exit 1; }

dest="$engine_dir/.webrtc/$tag"
if [ ! -d "$dest/$triple/lib" ]; then
  mkdir -p "$dest"
  zip="$dest/$triple.zip"
  echo "fetch-webrtc: downloading $triple ($tag)" >&2
  curl -fL --retry 3 -o "$zip" "https://github.com/gethopp/rust-sdks/releases/download/$tag/webrtc-$triple.zip"
  unzip -q -o "$zip" -d "$dest"
  rm "$zip"
fi
echo "$dest/$triple"
