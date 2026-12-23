#!/bin/bash
# Local macOS build. Set CODE_SIGN_IDENTITY to use a signing certificate.
set -euo pipefail

case "$*" in
    "") config=release ;;
    --debug) config=debug ;;
    -h|--help) echo "用法  $0 [--debug]"; exit 0 ;;
    *) echo "用法  $0 [--debug]" >&2; exit 2 ;;
esac

cd "$(dirname "$0")/.."
root="$(pwd -P)"
app_name="语音监工.app"
target="$root/build/$app_name"
identity="${CODE_SIGN_IDENTITY:--}"

ui_assets=(Resources/LookoutUI/{Wordmark.png,Companion.png,Voice.png,Settings.png,Chat.png,Type.png,sun.svg,moon.svg,arrow-right.svg,file.svg,checkbox.svg,volume-x.svg,Pixelarticons-LICENSE.txt})
for source in Resources/Info.plist Resources/AppIcon.icns Resources/Kangaroo.rig Resources/Silero16k.bin Resources/Silero-LICENSE.txt "${ui_assets[@]}" LICENSE NOTICE ASSETS.md Vendor/TapQ/LICENSE Vendor/TapQ/NOTICE; do
    if [[ ! -s "$source" ]]; then
        echo "缺少打包文件 $source" >&2
        exit 1
    fi
done
/usr/bin/plutil -lint Resources/Info.plist
swift build -c "$config" --product Lookout
bin="$(swift build -c "$config" --show-bin-path)"

# Assemble a clean bundle so stale tools, credentials and test fixtures cannot
# leak into subsequent builds. Leave the last good build in place until signed.
mkdir -p "$root/build"
stage="$(mktemp -d "$root/build/.lookout.XXXXXX")"
cleanup() {
    if [[ -d "$stage/previous.app" && ! -e "$target" ]]; then
        mv "$stage/previous.app" "$target" || return 1
    fi
    rm -rf "$stage"
}
trap cleanup EXIT
app="$stage/$app_name"
resources="$app/Contents/Resources"
mkdir -p "$app/Contents/MacOS" "$resources/Vendor/TapQ"
install -m 755 "$bin/Lookout" "$app/Contents/MacOS/Lookout"
install -m 644 Resources/Info.plist "$app/Contents/Info.plist"
install -m 644 Resources/AppIcon.icns Resources/Kangaroo.rig Resources/Silero16k.bin Resources/Silero-LICENSE.txt LICENSE NOTICE ASSETS.md "$resources/"
install -m 644 Vendor/TapQ/LICENSE Vendor/TapQ/NOTICE "$resources/Vendor/TapQ/"

mkdir -p "$resources/LookoutUI"
install -m 644 "${ui_assets[@]}" "$resources/LookoutUI/"

# Remove local build paths and debug symbols before distributing a Release.
if [[ "$config" == release ]]; then
    /usr/bin/strip -S "$app/Contents/MacOS/Lookout"
fi
/usr/bin/codesign --force --sign "$identity" "$app"
/usr/bin/codesign --verify --strict --verbose=2 "$app"

if [[ -e "$target" || -L "$target" ]]; then
    if [[ -L "$target" || "$(/usr/bin/plutil -extract CFBundleIdentifier raw -o - "$target/Contents/Info.plist" 2>/dev/null)" != cn.lookout.agent ]]; then
        echo "目标已有其他文件，已保留 $target" >&2
        exit 1
    fi
    mv "$target" "$stage/previous.app"
fi
mv "$app" "$target"
printf '%s\n' "$target"
