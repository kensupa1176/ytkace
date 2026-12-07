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

EXTENSION_SOURCES=(
  "$SRC/YTKACEActivityAttributes.swift"
  "$SRC/YTKACELiveActivityWidget.swift"
  "$SRC/YTKACEDownloadIntents.swift"
)

# The buttons are App Intents, which iOS finds through the metadata Xcode
# extracts into the bundle; only an Xcode build writes it.
build_with_xcode() {
  local work="$OUT/xcode"
  rm -rf "$work" && mkdir -p "$work" &&
    cp "${EXTENSION_SOURCES[@]}" "$SRC/Info.plist" "$SRC/project.yml" "$work/" || return 1
  if ! command -v xcodegen >/dev/null 2>&1; then
    HOMEBREW_NO_AUTO_UPDATE=1 brew install xcodegen >/dev/null || return 1
  fi
  (cd "$work" && xcodegen generate --quiet) || return 1
  local flags=()
  local built="$work/build/Release-iphoneos/YTKACELiveActivity.appex"
  for attempt in 1 2; do
    (cd "$work" && xcodebuild -project YTKACELiveActivity.xcodeproj -target YTKACELiveActivity \
      -configuration Release -sdk iphoneos SYMROOT="$work/build" ${flags[@]+"${flags[@]}"} build -quiet) || return 1
    # Extensions start at NSExtensionMain; add it if Xcode didn't.
    if xcrun nm -u "$built/YTKACELiveActivity" | grep -q '_NSExtensionMain$'; then
      test -d "$built/Metadata.appintents" || return 1
      rm -rf "$APPEX" && cp -R "$built" "$APPEX"
      return 0
    fi
    echo "attempt $attempt: no NSExtensionMain entry, relinking"
    flags=(OTHER_LDFLAGS="-Wl,-e,_NSExtensionMain")
  done
  return 1
}

if ! build_with_xcode; then
  echo "::warning::Xcode build of the Live Activity failed; its buttons won't work"
  rm -rf "$APPEX"
  mkdir -p "$APPEX"
  cp "$SRC/Info.plist" "$APPEX/Info.plist"
  xcrun -sdk iphoneos swiftc -target "$TARGET" -sdk "$SDK_PATH" \
    -parse-as-library -application-extension -O -module-name YTKACELiveActivity \
    -Xlinker -e -Xlinker _NSExtensionMain \
    "${EXTENSION_SOURCES[@]}" \
    -o "$APPEX/YTKACELiveActivity"
fi

# Same module name as the extension, so the attributes type is the same type
# on both sides however ActivityKit compares it.
xcrun -sdk iphoneos swiftc -target "$TARGET" -sdk "$SDK_PATH" \
  -parse-as-library -emit-library -O -module-name YTKACELiveActivity \
  -Xlinker -install_name -Xlinker @rpath/YTKACELiveActivity.dylib \
  "$SRC/YTKACEActivityAttributes.swift" "$SRC/YTKACELiveActivityBridge.swift" \
  "$SRC/YTKACEDownloadIntents.swift" \
  -o "$OUT/YTKACELiveActivity.dylib"

echo "$OUT"
