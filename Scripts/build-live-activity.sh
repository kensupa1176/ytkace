#!/usr/bin/env bash
set -euo pipefail

# Builds the YTKACE Live Activity widget extension and the bridge the tweak
# loads to start activities (ActivityKit is Swift only).
# usage: build-live-activity.sh out_dir
if [[ $# -ne 1 ]]; then
  echo "usage: build-live-activity.sh out_dir" >&2
  exit 2
fi

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
SRC="$ROOT/LiveActivity"
mkdir -p "$1"
OUT="$(cd "$1" && pwd)"
APPEX="$OUT/YTKACELiveActivity.appex"
SDK_PATH="$(xcrun -sdk iphoneos --show-sdk-path)"
TARGET="arm64-apple-ios17.0"

rm -rf "$APPEX"
mkdir -p "$APPEX"
cp "$SRC/Info.plist" "$APPEX/Info.plist"

xcrun -sdk iphoneos swiftc -target "$TARGET" -sdk "$SDK_PATH" \
  -parse-as-library -application-extension -O -module-name YTKACELiveActivity \
  -Xlinker -e -Xlinker _NSExtensionMain \
  "$SRC/YTKACEActivityAttributes.swift" "$SRC/YTKACELiveActivityWidget.swift" \
  -o "$APPEX/YTKACELiveActivity"

# Same module name as the extension, so the attributes type is the same type
# on both sides however ActivityKit compares it.
xcrun -sdk iphoneos swiftc -target "$TARGET" -sdk "$SDK_PATH" \
  -parse-as-library -emit-library -O -module-name YTKACELiveActivity \
  -Xlinker -install_name -Xlinker @rpath/YTKACELiveActivity.dylib \
  "$SRC/YTKACEActivityAttributes.swift" "$SRC/YTKACELiveActivityBridge.swift" \
  -o "$OUT/YTKACELiveActivity.dylib"

echo "$OUT"
