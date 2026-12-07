#!/usr/bin/env bash
set -euo pipefail

# One hash for everything the Live Activity and Safari extensions are built
# from. Prebuilt/sources.sha256 records the one Prebuilt/ was built from.
ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "$ROOT"
git ls-files -s LiveActivity SafariExtension Scripts/build-live-activity.sh Scripts/build-safari-extension.sh |
  sha256sum | cut -d' ' -f1
