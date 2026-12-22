#!/bin/zsh
set -euo pipefail

ROOT="$(cd "$(dirname "$0")" && pwd)"
export SWIFT_MODULECACHE_PATH="$ROOT/.swift-module-cache"
export CLANG_MODULE_CACHE_PATH="$ROOT/.clang-module-cache"
mkdir -p "$SWIFT_MODULECACHE_PATH" "$CLANG_MODULE_CACHE_PATH"

unset LOCAL_REWIND_APP_STORE
linker_flags=()
if [[ "${1:-}" == --app-store ]]; then
    unset LOCAL_REWIND_PROFILING LOCAL_REWIND_DEBUGGING
    export LOCAL_REWIND_APP_STORE=1
    # SwiftPM otherwise records the deployment target as the SDK in LC_BUILD_VERSION.
    minimum="$(plutil -extract LSMinimumSystemVersion raw "$ROOT/Info.plist")"
    sdk="$(xcrun --sdk macosx --show-sdk-version)"
    linker_flags=(-Xlinker -platform_version -Xlinker macos -Xlinker "$minimum" -Xlinker "$sdk")
elif (( $# )); then
    echo "Usage: $0 [--app-store]" >&2
    exit 1
fi

swift build --package-path "$ROOT" --scratch-path "$ROOT/.build" -c release "${linker_flags[@]}"
BIN_DIR="$(swift build --package-path "$ROOT" --scratch-path "$ROOT/.build" -c release --show-bin-path)"
BIN="$BIN_DIR/LocalRecorder"
test -x "$BIN"
APP="$ROOT/../Local Rewind.app"
if [[ -n "${LOCAL_REWIND_APP_STORE:-}" ]]; then
    ARCHIVE="$(mktemp -d "$ROOT/.build/store.XXXXXX")/Local Rewind.xcarchive"
    APP="$ARCHIVE/Products/Applications/Local Rewind.app"
fi
rm -rf "$APP"
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources"
cp "$BIN" "$APP/Contents/MacOS/LocalRecorder"
cp "$ROOT/Info.plist" "$APP/Contents/Info.plist"
# Keep the Swift compatibility runtime available on Macs without Xcode.
EXECUTABLE="$APP/Contents/MacOS/LocalRecorder"
mkdir -p "$APP/Contents/Frameworks"
xcrun swift-stdlib-tool --copy --platform macosx --scan-executable "$EXECUTABLE" \
    --destination "$APP/Contents/Frameworks"
for library in "$APP/Contents/Frameworks"/*.dylib(N); do
    codesign --force --sign - "$library"
done
otool -l "$EXECUTABLE" | sed -n 's/^ *path \(\/.*\.xctoolchain\/.*\) (offset [0-9]*)$/\1/p' |
while IFS= read -r rpath; do
    install_name_tool -delete_rpath "$rpath" "$EXECUTABLE"
done
install_name_tool -add_rpath @executable_path/../Frameworks "$EXECUTABLE"
# MLX loads its compiled Metal kernels from package resource bundles at
# runtime. Preserve every SwiftPM resource bundle inside the app bundle.
for bundle in "$BIN_DIR"/*.bundle; do
    cp -R "$bundle" "$APP/Contents/Resources/"
done
# Build the macOS app icon from the checked-in 1024px icon artwork.
ICONSET="$ROOT/.app-icon.iconset"
rm -rf "$ICONSET"
mkdir -p "$ICONSET"
for spec in "16 16x16" "32 16x16@2x" "32 32x32" "64 32x32@2x" "128 128x128" "256 128x128@2x" "256 256x256" "512 256x256@2x" "512 512x512" "1024 512x512@2x"; do
    size="${spec%% *}"
    name="${spec#* }"
    sips -s format png -z "$size" "$size" "$ROOT/Assets/LocalRewindIcon.png" --out "$ICONSET/icon_${name}.png" >/dev/null
done
iconutil -c icns "$ICONSET" -o "$APP/Contents/Resources/AppIcon.icns"
rm -rf "$ICONSET"
chmod +x "$APP/Contents/MacOS/LocalRecorder"
if [[ -n "${LOCAL_REWIND_APP_STORE:-}" ]]; then
    exec "$ROOT/AppStore/archive.sh" "$ARCHIVE" "$BIN_DIR"
fi
# Sign the app bundle so macOS TCC can associate Microphone and
# System Audio Recording Only permissions with this app copy.
codesign --force --deep --sign - --timestamp=none "$APP"
echo "Built arm64 app: $APP"
