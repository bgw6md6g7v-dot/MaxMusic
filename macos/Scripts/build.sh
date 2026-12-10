#!/bin/zsh
set -euo pipefail

root=${0:A:h:h}
version=$(<"$root/VERSION")
[[ "$version" == <->.<->.<-> ]] || exit 65
build="${MAXMUSIC_PUBLIC_BUILD_DIR:-$HOME/Library/Caches/MaxMusic/LocalBuild}"
output="${MAXMUSIC_PUBLIC_OUTPUT_DIR:-$root/dist}"
mkdir -p "$build" "$output"
if [[ -z "${DEVELOPER_DIR:-}" && -x /Applications/Xcode.app/Contents/Developer/usr/bin/xcodebuild ]]; then
    export DEVELOPER_DIR=/Applications/Xcode.app/Contents/Developer
fi
/usr/bin/swift build --package-path "$root" --scratch-path "$build" -c release --arch arm64
binary_dir=$(/usr/bin/swift build --package-path "$root" --scratch-path "$build" -c release --arch arm64 --show-bin-path)
stage=$(/usr/bin/mktemp -d "${TMPDIR:-/tmp}/maxmusic-local.XXXXXXXX")
trap '/bin/rm -r -- "$stage"' EXIT
app="$stage/MaxMusic.app"
mkdir -p "$app/Contents/MacOS" "$app/Contents/Resources"
/usr/bin/install -m 755 "$binary_dir/MaxMusicLocal" "$app/Contents/MacOS/MaxMusicLocal"
/usr/bin/strip -x "$app/Contents/MacOS/MaxMusicLocal"
/usr/bin/xcrun --sdk macosx actool "$root/Assets/MaxMusic.icon" --compile "$app/Contents/Resources" \
    --app-icon MaxMusic --platform macosx --minimum-deployment-target 14.0 --target-device mac \
    --optimization space --output-partial-info-plist "$stage/icon.plist" > /dev/null
/usr/bin/python3 - "$app/Contents/Info.plist" "$stage/icon.plist" "$version" <<'PY'
import plistlib
import sys
from pathlib import Path

app_plist, asset_info = map(Path, sys.argv[1:3])
version = sys.argv[3]
info = plistlib.loads(asset_info.read_bytes())
info.update(
    CFBundleExecutable="MaxMusicLocal", CFBundleIdentifier="fr.rafael.MaxMusic.Local",
    CFBundleName="MaxMusic", CFBundleDisplayName="MaxMusic", CFBundlePackageType="APPL",
    CFBundleShortVersionString=version, CFBundleVersion=version, CFBundleDevelopmentRegion="fr",
    LSMinimumSystemVersion="14.0", NSPrincipalClass="NSApplication", NSHighResolutionCapable=True,
)
app_plist.write_bytes(plistlib.dumps(info))
PY
/usr/bin/plutil -lint "$app/Contents/Info.plist"
[[ "$(/usr/bin/lipo -archs "$app/Contents/MacOS/MaxMusicLocal")" == arm64 ]]
signature="${MAXMUSIC_MAC_SIGN_IDENTITY:--}"
if [[ "$signature" == - ]]; then
    /usr/bin/codesign --force --sign - "$app"
else
    /usr/bin/codesign --force --sign "$signature" --options runtime --timestamp "$app"
fi
/usr/bin/codesign --verify --deep --strict "$app"
/usr/bin/ditto -c -k --norsrc --noextattr --keepParent "$app" "$stage/MaxMusic.zip"
/usr/bin/unzip -tq "$stage/MaxMusic.zip"
archive="$output/MaxMusic-Local-$version-macOS-arm64.zip"
/usr/bin/ditto "$stage/MaxMusic.zip" "$archive"
/usr/bin/shasum -a 256 "$archive"
