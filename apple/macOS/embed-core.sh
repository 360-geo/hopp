#!/bin/sh
# Puts hopp_core next to the app's executable (Contents/MacOS), signed like
# the app. CI builds it first and passes HOPP_CORE_PATH; locally it's taken
# from core/target if it's there (cd core && cargo build --release).
set -eu
core="${HOPP_CORE_PATH:-}"
if [ -z "$core" ]; then
  for candidate in "$SRCROOT/../core/target/release/hopp_core" "$SRCROOT/../core/target/debug/hopp_core"; do
    if [ -x "$candidate" ]; then core="$candidate"; break; fi
  done
fi
if [ -z "$core" ] || [ ! -x "$core" ]; then
  echo "warning: hopp_core isn't built, so calls won't work (cd core && cargo build --release)"
  exit 0
fi
dest="$TARGET_BUILD_DIR/$EXECUTABLE_FOLDER_PATH/hopp_core"
cp "$core" "$dest"
identity="${EXPANDED_CODE_SIGN_IDENTITY:--}"
codesign --force --sign "$identity" --options runtime \
  --entitlements "$SRCROOT/macOS/Hopp.entitlements" "$dest"
