#!/usr/bin/env bash
# Signs a built Hopp.app for Developer ID distribution, inside out: Sparkle's
# helpers, Sparkle, hopp_core, then the app. Apple notarizes only code signed
# with the hardened runtime and a secure timestamp, which Xcode's own signing
# doesn't give Sparkle's helpers or the hopp_core that embed-core.sh copies in.
#
#   apple/scripts/sign-mac.sh <Hopp.app> "Developer ID Application: …"
#   apple/scripts/sign-mac.sh <Hopp.app> -       ad hoc, to try it locally
set -euo pipefail

app="${1:?usage: sign-mac.sh <Hopp.app> <identity>}"
identity="${2:?usage: sign-mac.sh <Hopp.app> <identity>}"
entitlements="$(cd "$(dirname "$0")/.." && pwd)/macOS/Hopp.entitlements"

timestamp=(--timestamp)
[ "$identity" = "-" ] && timestamp=()
sign() { codesign --force --options runtime "${timestamp[@]}" --sign "$identity" "$@"; }

sparkle="$app/Contents/Frameworks/Sparkle.framework"
# As Sparkle's documentation has it: the downloader keeps its entitlements.
sign "$sparkle/Versions/B/XPCServices/Installer.xpc"
sign --preserve-metadata=entitlements "$sparkle/Versions/B/XPCServices/Downloader.xpc"
sign "$sparkle/Versions/B/Autoupdate"
sign "$sparkle/Versions/B/Updater.app"
sign "$sparkle"

# hopp_core runs as Hopp's child and uses the microphone and camera itself.
sign --entitlements "$entitlements" "$app/Contents/MacOS/hopp_core"
sign --entitlements "$entitlements" "$app"

codesign --verify --deep --strict "$app"
echo "sign-mac: signed $app" >&2
