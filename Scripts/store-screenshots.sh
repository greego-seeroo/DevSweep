#!/bin/bash
# App Store screenshots without screen recording: the real window, drawn
# offscreen with demo data (Scripts/store-screenshots.swift), placed under a
# headline at 2880×1800 (Scripts/compose-screenshot.swift).
#
#   Scripts/store-screenshots.sh        # → AppStore/screenshots/en/*.png
set -euo pipefail
cd "$(dirname "$0")/.."

OUT="AppStore/screenshots/en"
TMP="$(mktemp -d)"
mkdir -p "$OUT"

# Top-level code has to live in a file called main.swift.
cp Scripts/store-screenshots.swift "$TMP/main.swift"
swiftc -swift-version 5 -sdk "$(xcrun --sdk macosx --show-sdk-path)" -target "$(uname -m)-apple-macos14.0" \
  -framework SwiftUI -framework AppKit \
  Sources/Core/*.swift $(ls Sources/App/*.swift | grep -v DevSweepApp.swift) "$TMP/main.swift" \
  -o "$TMP/shots"
swiftc -O Scripts/compose-screenshot.swift -o "$TMP/compose"

echo "› drawing the window"
"$TMP/shots" "$TMP"

echo "› composing"
while IFS=$'\t' read -r scene headline; do
  "$TMP/compose" "$TMP/raw-$scene.png" "$headline" "$OUT/$scene.png" 2880 1800
  echo "  $OUT/$scene.png"
done <<'TSV'
01-overview	See exactly where your disk space went
02-large-files	Clear old installers. Keep the newest
03-developer	Find the gigabytes your dev tools left behind
04-system-data	Clear macOS System Data, explained in plain words
TSV
