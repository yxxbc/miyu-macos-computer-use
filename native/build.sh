#!/bin/zsh
# Build, assemble the signed .app bundle, and stage it into bin/.
#
# Why an .app: TCC grants (Accessibility / Screen Recording) attach to the
# signed bundle identity. A bare binary shows up in System Settings as an
# anonymous duplicate entry, making it easy to authorize the wrong copy.
# The bundle has a stable Bundle ID and an icon, so Settings shows exactly
# one recognizable entry. Signing matters: any re-sign invalidates grants.
# Override the identity with CU_SIGN_ID.
set -euo pipefail
cd "$(dirname "$0")/.."

SIGN_ID="${CU_SIGN_ID:-}"
if [[ -z "$SIGN_ID" ]]; then
  SIGN_ID="$(security find-identity -v -p codesigning 2>/dev/null | awk -F'"' 'NR==1 {print $2}')"
fi
[[ -z "$SIGN_ID" ]] && SIGN_ID="-"

APP=native/MiyuComputerUse.app
rm -rf "$APP"
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources" bin

swiftc -O -o "$APP/Contents/MacOS/MiyuComputerUse" native/main.swift \
  -framework AppKit -framework ApplicationServices -framework ScreenCaptureKit \
  -framework LocalAuthentication
cp native/Info.plist "$APP/Contents/Info.plist"

# Assemble AppIcon.icns from the PNG set in native/icon/.
python3 - <<'PY'
import struct, os
icondir = "native/icon"
def png(path):
    with open(path, "rb") as f: return f.read()
entries = [
    (b"icp4", "icon_16.png"), (b"icp5", "icon_32.png"), (b"ic11", "icon_32.png"),
    (b"icp6", "icon_64.png"), (b"ic12", "icon_128.png"), (b"ic07", "icon_128.png"),
    (b"ic08", "icon_256.png"), (b"ic09", "icon_256.png"), (b"ic10", "icon_512.png"),
    (b"ic14", "icon_512.png"),
]
body = b""
for typ, name in entries:
    data = png(os.path.join(icondir, name))
    body += typ + struct.pack(">I", len(data) + 8) + data
icns = b"icns" + struct.pack(">I", len(body) + 8) + body
with open("native/MiyuComputerUse.app/Contents/Resources/AppIcon.icns", "wb") as f:
    f.write(icns)
print("icns ok", len(icns))
PY

codesign --force --sign "$SIGN_ID" --timestamp=none "$APP"
codesign --verify "$APP"

# Stage: the package ships the .app; the Python shell invokes its binary.
rm -rf bin/MiyuComputerUse.app
cp -R "$APP" bin/MiyuComputerUse.app
# Convenience symlink for scripts that look for the bare helper name.
ln -sf "MiyuComputerUse.app/Contents/MacOS/MiyuComputerUse" bin/miyu-computer-use
echo "built bin/MiyuComputerUse.app (sign: $SIGN_ID)"
