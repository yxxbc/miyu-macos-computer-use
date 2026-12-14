#!/bin/zsh
# Build OverlayProto.app (standalone, does NOT touch installed package).
# Usage: ./build.sh [OUT_DIR]   (default: ./OverlayProto.app)
set -euo pipefail
cd "$(dirname "$0")"
OUT="${1:-OverlayProto.app}"
SIGN_ID="${CU_SIGN_ID:-}"
if [[ -z "$SIGN_ID" ]]; then
  SIGN_ID="$(security find-identity -v -p codesigning 2>/dev/null | awk -F'"' 'NR==1 {print $2}')"
fi
[[ -z "$SIGN_ID" ]] && SIGN_ID="-"
rm -rf "$OUT"
mkdir -p "$OUT/Contents/MacOS"
swiftc -O -o "$OUT/Contents/MacOS/OverlayProto" main.swift \
  -framework AppKit -framework ApplicationServices -framework ScreenCaptureKit -framework QuartzCore
cp Info.plist "$OUT/Contents/Info.plist"
codesign --force --sign "$SIGN_ID" --timestamp=none "$OUT"
codesign --verify "$OUT"
echo "built $OUT (sign: $SIGN_ID)"
codesign -dv "$OUT" 2>&1 | head -n 5
