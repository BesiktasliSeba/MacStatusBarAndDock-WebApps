#!/bin/sh
#
# Collects the site mode app layer from the built TrollStore package: the app without its
# engine (Frameworks) and without OpenIn.appex, plus GeckoView.framework's binary and
# Info.plist, which replace the official ones in the shared engine, and the memory cuts'
# engine defaults file (engine-defaults/0-webapps.js, for the engine's
# GeckoView.framework/Frameworks/defaults/pref/ where MacStatusBar&Dock unpacks the engine).
# Writes dist/site-mode/site-mode-app-layer-<tag>.zip with a sha256 manifest and the engine pin.

set -eu

SCRIPT_DIR="$(CDPATH= cd -- "$(dirname -- "$0")" && pwd)"
ROOT_DIR="$(CDPATH= cd -- "$SCRIPT_DIR/../.." && pwd)"
. "$SCRIPT_DIR/engine.lock"

APP="$ROOT_DIR/dist/Reynard/Payload/Reynard.app"
OUT="$ROOT_DIR/dist/site-mode"
LAYER="$OUT/layer"

rm -rf "$OUT"
mkdir -p "$LAYER/Reynard.app/Frameworks/GeckoView.framework"
rsync -a --exclude '/Frameworks' --exclude '/PlugIns/OpenIn.appex' "$APP/" "$LAYER/Reynard.app/"
cp -p "$APP/Frameworks/GeckoView.framework/GeckoView" "$APP/Frameworks/GeckoView.framework/Info.plist" \
	"$LAYER/Reynard.app/Frameworks/GeckoView.framework/"
cp "$SCRIPT_DIR/engine.lock" "$LAYER/"
mkdir -p "$LAYER/engine-defaults"
cp "$SCRIPT_DIR/0-webapps.js" "$LAYER/engine-defaults/"
git -C "$ROOT_DIR" rev-parse HEAD > "$LAYER/BUILT_COMMIT"
(
	cd "$LAYER"
	find Reynard.app engine-defaults -type f | LC_ALL=C sort | while IFS= read -r file; do
		shasum -a 256 "$file"
	done > MANIFEST.sha256
	zip -qry "$OUT/site-mode-app-layer-$ENGINE_TAG.zip" Reynard.app engine-defaults MANIFEST.sha256 engine.lock BUILT_COMMIT
)
ZIP_FILE="$OUT/site-mode-app-layer-$ENGINE_TAG.zip"
ZIP_SHA256="$(shasum -a 256 "$ZIP_FILE" | awk '{print $1}')"
ZIP_BYTES="$(wc -c < "$ZIP_FILE" | tr -d ' ')"
du -sh "$LAYER/Reynard.app" "$ZIP_FILE"
printf '%s  %s (%s bytes)\n' "$ZIP_SHA256" "site-mode-app-layer-$ENGINE_TAG.zip" "$ZIP_BYTES"
if [ -n "${GITHUB_OUTPUT:-}" ]; then
	printf 'sha256=%s\nbytes=%s\n' "$ZIP_SHA256" "$ZIP_BYTES" >> "$GITHUB_OUTPUT"
fi
