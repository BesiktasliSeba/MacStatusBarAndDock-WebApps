#!/bin/sh
#
# Mac test of the state a site app publishes for MacStatusBar&Dock's background unloading:
# browser/Reynard/Client/SiteMode/SiteModeUnloadState.swift built with tests/unloadstate-test.swift.

set -eu

SCRIPT_DIR="$(CDPATH= cd -- "$(dirname -- "$0")" && pwd)"
ROOT_DIR="$(CDPATH= cd -- "$SCRIPT_DIR/../.." && pwd)"
SOURCE="$ROOT_DIR/browser/Reynard/Client/SiteMode/SiteModeUnloadState.swift"

WORK="$(mktemp -d)"
trap 'rm -rf "$WORK"' EXIT
# (the app builds with nonisolated types; a plain Mac swiftc may predate that keyword on types)
sed 's/^nonisolated struct /struct /; s/^    nonisolated struct /    struct /' "$SOURCE" > "$WORK/SiteModeUnloadState.swift"
cp "$SCRIPT_DIR/tests/unloadstate-test.swift" "$WORK/main.swift"
swiftc -O -o "$WORK/unloadstate-test" "$WORK/SiteModeUnloadState.swift" "$WORK/main.swift"
"$WORK/unloadstate-test"
