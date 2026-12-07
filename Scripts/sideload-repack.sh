#!/usr/bin/env bash
set -euo pipefail

if [[ $# -lt 2 || $# -gt 3 ]]; then
  echo "usage: sideload-repack.sh input.ipa YTKACE.dylib [output.ipa]" >&2
  exit 2
fi

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
INPUT="$(cd "$(dirname "$1")" && pwd)/$(basename "$1")"
DYLIB="$(cd "$(dirname "$2")" && pwd)/$(basename "$2")"
OUTPUT="${3:-$PWD/YTKACE_YouTube.ipa}"
OUTPUT="$(python3 -c 'import os,sys; print(os.path.abspath(sys.argv[1]))' "$OUTPUT")"
WORK="$(mktemp -d)"
trap 'rm -rf "$WORK"' EXIT

command -v unzip >/dev/null 2>&1
command -v zip >/dev/null 2>&1
command -v python3 >/dev/null 2>&1
test -f "$INPUT"
test -f "$DYLIB"

unzip -q "$INPUT" -d "$WORK"
APP="$(find "$WORK/Payload" -mindepth 1 -maxdepth 1 -type d -name '*.app' -print -quit)"
test -n "$APP"

case "$(cd "$APP" && pwd)" in
  "$WORK"/*) ;;
  *) echo "invalid app path" >&2; exit 1 ;;
esac

EXECUTABLE="$(
  python3 - "$APP/Info.plist" <<'PY'
import plistlib
import sys
with open(sys.argv[1], "rb") as handle:
    print(plistlib.load(handle)["CFBundleExecutable"])
PY
)"
MAIN="$APP/$EXECUTABLE"

rm -rf "$APP/YTKACE.bundle"
rm -rf "$APP/Extensions/AppMigrationExtension.appex"
rm -rf "$APP/_CodeSignature"
find "$APP" -maxdepth 1 -type f \( -name 'YTK@*' -o -name 'YTK-*' \) -delete
python3 "$ROOT/Tools/sanitize_plist.py" "$APP/Info.plist"

python3 "$ROOT/Tools/macho_inject.py" "$MAIN" \
  --add-load '@rpath/YTKACE.dylib'

mkdir -p "$APP/Frameworks"
cp "$DYLIB" "$APP/Frameworks/YTKACE.dylib"
cp -R "$ROOT/Resources/YTKACE.bundle" "$APP/YTKACE.bundle"

# Optional Open in YTKACE Safari extension (Scripts/build-safari-extension.sh).
if [[ -n "${SAFARI_EXTENSION_APPEX:-}" ]]; then
  test -f "$SAFARI_EXTENSION_APPEX/Info.plist"
  EXTENSION="$APP/PlugIns/OpenInYTKACE.appex"
  mkdir -p "$APP/PlugIns"
  rm -rf "$EXTENSION"
  cp -R "$SAFARI_EXTENSION_APPEX" "$EXTENSION"
  python3 - "$APP/Info.plist" "$EXTENSION/Info.plist" <<'PY'
import plistlib
import sys
with open(sys.argv[1], "rb") as handle:
    app = plistlib.load(handle)
with open(sys.argv[2], "rb") as handle:
    ext = plistlib.load(handle)
# The extension has to sit under the app's bundle id and match its version.
ext["CFBundleIdentifier"] = app["CFBundleIdentifier"] + ".OpenInYTKACE"
ext["CFBundleShortVersionString"] = app["CFBundleShortVersionString"]
ext["CFBundleVersion"] = app["CFBundleVersion"]
with open(sys.argv[2], "wb") as handle:
    plistlib.dump(ext, handle)
PY
fi

# Optional Live Activities (Scripts/build-live-activity.sh): the widget
# extension that draws them and the bridge YTKACE loads to start them.
if [[ -n "${LIVE_ACTIVITY_DIR:-}" && -f "$LIVE_ACTIVITY_DIR/YTKACELiveActivity.dylib" ]]; then
  EXTENSION="$APP/PlugIns/YTKACELiveActivity.appex"
  mkdir -p "$APP/PlugIns"
  rm -rf "$EXTENSION"
  cp -R "$LIVE_ACTIVITY_DIR/YTKACELiveActivity.appex" "$EXTENSION"
  cp "$LIVE_ACTIVITY_DIR/YTKACELiveActivity.dylib" "$APP/Frameworks/YTKACELiveActivity.dylib"
  # The buttons are Live Activity intents, which iOS runs in the app: the app
  # lists them too (merged into its own App Intents metadata if it has any),
  # and the bridge dylib carries their code.
  if [[ -f "$EXTENSION/Metadata.appintents/extract.actionsdata" ]]; then
    python3 - "$EXTENSION/Metadata.appintents" "$APP/Metadata.appintents" <<'PY'
import json
import os
import shutil
import sys
source, target = sys.argv[1], sys.argv[2]
if not os.path.isdir(target):
    shutil.copytree(source, target)
    sys.exit(0)
path = os.path.join(target, "extract.actionsdata")
with open(os.path.join(source, "extract.actionsdata"), encoding="utf-8") as handle:
    ours = json.load(handle)
with open(path, encoding="utf-8") as handle:
    theirs = json.load(handle)
theirs.setdefault("actions", {}).update(ours.get("actions", {}))
with open(path, "w", encoding="utf-8") as handle:
    json.dump(theirs, handle)
PY
  fi
  python3 - "$APP/Info.plist" "$EXTENSION/Info.plist" <<'PY'
import plistlib
import sys
with open(sys.argv[1], "rb") as handle:
    app = plistlib.load(handle)
with open(sys.argv[2], "rb") as handle:
    ext = plistlib.load(handle)
ext["CFBundleIdentifier"] = app["CFBundleIdentifier"] + ".YTKACELiveActivity"
ext["CFBundleShortVersionString"] = app["CFBundleShortVersionString"]
ext["CFBundleVersion"] = app["CFBundleVersion"]
# The platform and SDK keys Xcode writes into every extension.
for key, value in app.items():
    if key.startswith("DT") or key in ("BuildMachineOSBuild", "UIRequiredDeviceCapabilities"):
        ext[key] = value
with open(sys.argv[2], "wb") as handle:
    plistlib.dump(ext, handle)
# Download progress changes often; let iOS take updates at that pace.
app["NSSupportsLiveActivities"] = True
app["NSSupportsLiveActivitiesFrequentUpdates"] = True
with open(sys.argv[1], "wb") as handle:
    plistlib.dump(app, handle)
PY
fi

bash "$ROOT/Scripts/sign-bundle.sh" "$APP"

mkdir -p "$(dirname "$OUTPUT")"
ARCHIVE="$WORK/YTKACE_YouTube.ipa"
(
  cd "$WORK"
  zip -qry "$ARCHIVE" Payload
)
mv -f "$ARCHIVE" "$OUTPUT"

echo "$OUTPUT"
