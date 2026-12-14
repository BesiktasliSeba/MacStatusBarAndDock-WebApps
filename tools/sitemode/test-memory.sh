#!/bin/sh
#
# Mac test of site mode's memory cuts: browser/Reynard/Client/SiteMode/SiteModeMemory.swift
# (Foundation only) built with tests/memory-test.swift and run against the committed engine
# defaults file, tools/sitemode/0-webapps.js. `--write` writes that file from the code instead.
# A Swift before 6.2 does not know `nonisolated` on a type: it is taken out of the copy built
# here (the logic does not depend on it).

set -eu

SCRIPT_DIR="$(CDPATH= cd -- "$(dirname -- "$0")" && pwd)"
ROOT_DIR="$(CDPATH= cd -- "$SCRIPT_DIR/../.." && pwd)"
SOURCE="$ROOT_DIR/browser/Reynard/Client/SiteMode/SiteModeMemory.swift"
DEFAULTS="$SCRIPT_DIR/0-webapps.js"

WORK="$(mktemp -d)"
trap 'rm -rf "$WORK"' EXIT
sed -E 's/^([[:space:]]*)nonisolated (enum|struct) /\1\2 /' "$SOURCE" > "$WORK/SiteModeMemory.swift"
cp "$SCRIPT_DIR/tests/memory-test.swift" "$WORK/main.swift"
swiftc -O -o "$WORK/memory-test" "$WORK/SiteModeMemory.swift" "$WORK/main.swift"

if [ "${1:-}" = "--write" ]; then
	"$WORK/memory-test" --print-defaults > "$DEFAULTS"
	echo "wrote $DEFAULTS"
fi
"$WORK/memory-test" "$DEFAULTS"
