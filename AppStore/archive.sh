#!/bin/zsh
set -euo pipefail
cd "$(dirname "$0")"
ARCHIVE="$1"
BIN_DIR="$2"
APP="$ARCHIVE/Products/Applications/Local Rewind.app"
RESOURCES="$APP/Contents/Resources"
test -s "$RESOURCES/mlx-swift_Cmlx.bundle/Contents/Resources/default.metallib"
EXECUTABLE="$APP/Contents/MacOS/LocalRecorder"
test "$(lipo -archs "$EXECUTABLE")" = arm64
if nm -u "$EXECUTABLE" | grep -E 'AXUIElement|AXIsProcessTrusted|NSAppleScript'; then
    echo "Unexpected cross-app access in Store executable." >&2
    exit 1
fi
for library in ${(f)"$(xcrun swift-stdlib-tool --print --platform macosx --scan-executable "$EXECUTABLE")"}; do
    test -s "$APP/Contents/Frameworks/${library:t}"
done
cp PrivacyInfo.xcprivacy "$RESOURCES/"
mkdir "$ARCHIVE/dSYMs"
cp -R "$BIN_DIR/LocalRecorder.dSYM" "$ARCHIVE/dSYMs/"

# SwiftPM links the packages statically. Ship the notices with the executable.
(
    cd ../.build/checkouts
    for notice in */LICENSE* */COPYING mlx-swift/ACKNOWLEDGMENTS.md mlx-swift/Source/Cmlx/*/LICENSE*; do
        printf '\n%s\n\n' "$notice"
        cat "$notice"
    done
) > "$RESOURCES/ThirdPartyNotices.txt"

# SwiftPM's resource bundle and executable share the same Xcode and SDK.
python3 - "$ARCHIVE" "$APP" <<'PY'
from datetime import datetime, timezone
from pathlib import Path
import plistlib, sys

archive, app = map(Path, sys.argv[1:])
plist = app / "Contents/Info.plist"
info = plistlib.loads(plist.read_bytes())
build = plistlib.loads((app / "Contents/Resources/mlx-swift_Cmlx.bundle/Contents/Info.plist").read_bytes())
for key in build:
    if key.startswith("DT") or key in ("BuildMachineOSBuild", "CFBundleDevelopmentRegion",
                                       "CFBundleInfoDictionaryVersion", "CFBundleSupportedPlatforms"):
        info[key] = build[key]
info["LSApplicationCategoryType"] = "public.app-category.productivity"
plist.write_bytes(plistlib.dumps(info))
properties = {key: info[key] for key in ("CFBundleIdentifier", "CFBundleShortVersionString", "CFBundleVersion")}
properties.update(ApplicationPath="Applications/" + app.name, Architectures=["arm64"])
(archive / "Info.plist").write_bytes(plistlib.dumps(dict(
    ApplicationProperties=properties, ArchiveVersion=2, CreationDate=datetime.now(timezone.utc).replace(tzinfo=None),
    Name=info["CFBundleName"], SchemeName=info["CFBundleName"])))
PY
plutil -lint "$APP/Contents/Info.plist" "$ARCHIVE/Info.plist" PrivacyInfo.xcprivacy LocalRewind.entitlements
codesign --force --sign - --options runtime --entitlements LocalRewind.entitlements "$APP"
codesign --verify --deep --strict "$APP"
codesign -d --xml --entitlements - "$APP" | python3 -c '
import plistlib, sys
from pathlib import Path
assert plistlib.loads(sys.stdin.buffer.read()) == plistlib.loads(Path("LocalRewind.entitlements").read_bytes())
'
echo "Ad hoc archive for distribution signing in Xcode: $ARCHIVE"
