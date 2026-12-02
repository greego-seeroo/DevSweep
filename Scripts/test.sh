#!/bin/bash
# Runs DevSweep's test suite. Add --live to include the slower checks that scan
# this machine's real caches and verify every offered row against the guard.
set -euo pipefail
cd "$(dirname "$0")/.."   # repository root

BIN="$(mktemp -d)/devsweep-tests"

swiftc \
  -swift-version 5 \
  -sdk "$(xcrun --sdk macosx --show-sdk-path)" \
  -target "$(uname -m)-apple-macos14.0" \
  Sources/Core/*.swift \
  Tests/main.swift \
  -o "$BIN"

# The localization checks read a catalog synced from the current sources, in
# a scratch directory — so a string added to the code without translations
# fails the suite, and the repository's catalog is never written by a test run.
SYNC="$(mktemp -d)"
cp Resources/Localizable.xcstrings "$SYNC/Localizable.xcstrings"
if swiftc -c -whole-module-optimization -swift-version 5 \
     -sdk "$(xcrun --sdk macosx --show-sdk-path)" -target "$(uname -m)-apple-macos14.0" \
     -framework SwiftUI -framework AppKit \
     -emit-localized-strings -emit-localized-strings-path "$SYNC" \
     Sources/Core/*.swift Sources/App/*.swift -o "$SYNC/DevSweep.o" 2>/dev/null \
   && xcrun xcstringstool sync "$SYNC/Localizable.xcstrings" --stringsdata "$SYNC"/*.stringsdata >/dev/null 2>&1; then
  export DEVSWEEP_SYNCED_CATALOG="$SYNC/Localizable.xcstrings"
else
  echo "warning: could not sync the string catalog; checking the committed one"
fi

"$BIN" "$@"

# The window itself, offscreen: toolbar, modes, search, keyboard, VoiceOver
# names, the confirm sheet, snapshots in light and dark. Needs a logged-in
# session (an NSWindow), not screen-recording permission.
if [[ " $* " == *" --ui "* ]]; then
  UI_BIN="$(dirname "$BIN")/devsweep-ui-tests"
  swiftc \
    -swift-version 5 \
    -sdk "$(xcrun --sdk macosx --show-sdk-path)" \
    -target "$(uname -m)-apple-macos14.0" \
    -framework SwiftUI -framework AppKit \
    Sources/Core/*.swift $(ls Sources/App/*.swift | grep -v DevSweepApp.swift) \
    Tests/UI/main.swift \
    -o "$UI_BIN"
  echo
  echo "— UI (offscreen window) —"
  "$UI_BIN"
fi

# The view model is driven headlessly against this machine's real caches, so
# it belongs with the live checks. Compiled separately: it needs ScanModel and
# SwiftUI, which the core suite deliberately leaves out.
if [[ " $* " == *" --live "* ]]; then
  MODEL_BIN="$(dirname "$BIN")/devsweep-model-tests"
  swiftc \
    -swift-version 5 \
    -sdk "$(xcrun --sdk macosx --show-sdk-path)" \
    -target "$(uname -m)-apple-macos14.0" \
    -framework SwiftUI -framework AppKit \
    Sources/Core/*.swift Sources/App/ScanModel.swift \
    Tests/Model/main.swift \
    -o "$MODEL_BIN"
  echo
  echo "— Live view model (slow) —"
  "$MODEL_BIN"
fi
