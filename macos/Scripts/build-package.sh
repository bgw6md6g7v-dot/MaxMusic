#!/bin/zsh
set -euo pipefail

root=${0:A:h:h}
version=$(<"$root/VERSION")
[[ "$version" == <->.<->.<-> ]] || exit 65
build="${MAXMUSIC_MAC_BUILD_DIR:-$HOME/Library/Caches/MaxMusic/MacBuild}"
output="${MAXMUSIC_MAC_OUTPUT_DIR:-$root/dist}"
mkdir -p "$build" "$output"
if [[ -z "${DEVELOPER_DIR:-}" && -x /Applications/Xcode.app/Contents/Developer/usr/bin/xcodebuild ]]; then
    export DEVELOPER_DIR=/Applications/Xcode.app/Contents/Developer
fi
/usr/bin/swift build --package-path "$root" --scratch-path "$build" -c release --arch arm64
binary_dir=$(/usr/bin/swift build --package-path "$root" --scratch-path "$build" -c release --arch arm64 --show-bin-path)
stage=$(/usr/bin/mktemp -d "${TMPDIR:-/tmp}/maxmusic-mac.XXXXXXXX")
trap '/bin/rm -r -- "$stage"' EXIT
app="$stage/payload/MaxMusic.app"
mkdir -p "$app/Contents/MacOS" "$app/Contents/Resources"
/usr/bin/ditto "$root/Localizations/App" "$app/Contents/Resources"
for document in LICENSE THIRD_PARTY_NOTICES.md; do
    if [[ -f "$root/../$document" ]]; then
        /usr/bin/install -m 644 "$root/../$document" "$app/Contents/Resources/$document"
    fi
done
/usr/bin/install -m 755 "$binary_dir/MaxMusic" "$app/Contents/MacOS/MaxMusic"
/usr/bin/strip -x "$app/Contents/MacOS/MaxMusic"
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
    CFBundleExecutable="MaxMusic", CFBundleIdentifier="fr.rafael.MaxMusic", CFBundleName="MaxMusic",
    CFBundleDisplayName="MaxMusic", CFBundlePackageType="APPL", CFBundleShortVersionString=version,
    CFBundleVersion=version, CFBundleDevelopmentRegion="en", CFBundleLocalizations=["en", "fr"],
    LSMinimumSystemVersion="14.0",
    NSPrincipalClass="NSApplication", NSHighResolutionCapable=True, NSBonjourServices=["_maxmusic._tcp"],
    NSBluetoothAlwaysUsageDescription="SoundShare finds nearby devices and sends audio over Bluetooth.",
    NSLocalNetworkUsageDescription="SoundShare synchronizes playback with devices on the local network.",
    CFBundleURLTypes=[{"CFBundleURLName": "fr.rafael.MaxMusic.widget", "CFBundleURLSchemes": ["maxmusic"]}],
)
app_plist.write_bytes(plistlib.dumps(info))
PY
/usr/bin/plutil -lint "$app/Contents/Info.plist" "$app/Contents/Resources/fr.lproj/InfoPlist.strings" \
    "$app/Contents/Resources/fr.lproj/Localizable.strings"
[[ "$(/usr/bin/lipo -archs "$app/Contents/MacOS/MaxMusic")" == arm64 ]]
widget="$app/Contents/PlugIns/MaxMusicWidgets.appex"
mkdir -p "$widget/Contents/MacOS" "$widget/Contents/Resources"
/usr/bin/ditto "$root/Localizations/Widget" "$widget/Contents/Resources"
/usr/bin/swiftc -parse-as-library -application-extension -O -target arm64-apple-macos14.0 \
    -module-cache-path "$build/widget-cache" -module-name MaxMusicWidgets \
    -Xlinker -e -Xlinker _NSExtensionMain -Xlinker -u -Xlinker _main \
    "$root/Widgets/MusicWidget.swift" "$root/Sources/MusicWidgetState.swift" \
    -o "$widget/Contents/MacOS/MaxMusicWidgets"
/usr/bin/python3 - "$widget/Contents/Info.plist" "$stage/widget-entitlements.plist" "$version" <<'PYWIDGET'
import plistlib
import sys
from pathlib import Path

info, entitlements = map(Path, sys.argv[1:3])
version = sys.argv[3]
info.write_bytes(plistlib.dumps(dict(
    CFBundleName="MaxMusic Widget", CFBundleDisplayName="MaxMusic", CFBundlePackageType="XPC!",
    CFBundleExecutable="MaxMusicWidgets", CFBundleIdentifier="fr.rafael.MaxMusic.widgets",
    CFBundleShortVersionString=version, CFBundleVersion=version,
    CFBundleSupportedPlatforms=["MacOSX"], CFBundleDevelopmentRegion="en", CFBundleLocalizations=["en", "fr"], LSMinimumSystemVersion="14.0",
    NSExtension={"NSExtensionPointIdentifier": "com.apple.widgetkit-extension"},
)))
entitlements.write_bytes(plistlib.dumps({
    "com.apple.security.app-sandbox": True,
    "com.apple.security.temporary-exception.shared-preference.read-only": ["fr.rafael.MaxMusic.widget.status"],
}))
PYWIDGET
/usr/bin/plutil -lint "$widget/Contents/Resources/fr.lproj/Localizable.strings"
/usr/bin/python3 "$root/Scripts/widget-intents-metadata.py" "$widget"
signature="${MAXMUSIC_MAC_SIGN_IDENTITY:--}"
if [[ "$signature" == - ]]; then
    /usr/bin/codesign --force --sign - --entitlements "$stage/widget-entitlements.plist" "$widget"
    /usr/bin/codesign --force --sign - "$app"
else
    /usr/bin/codesign --force --sign "$signature" --options runtime --timestamp \
        --entitlements "$stage/widget-entitlements.plist" "$widget"
    /usr/bin/codesign --force --sign "$signature" --options runtime --timestamp "$app"
fi
/usr/bin/codesign --verify --deep --strict "$app"
local_bundle="$output/MaxMusic-$version.app.zip"
package="$output/MaxMusic-$version-macOS.pkg"
/usr/bin/ditto -c -k --norsrc --noextattr --keepParent "$app" "$stage/MaxMusic.app.zip"
/usr/bin/python3 - "$stage/components.plist" <<'PYCOMPONENTS'
import plistlib
import sys
from pathlib import Path

Path(sys.argv[1]).write_bytes(plistlib.dumps([{
    "RootRelativeBundlePath": "MaxMusic.app",
    "BundleIsRelocatable": False,
    "BundleIsVersionChecked": True,
    "BundleHasStrictIdentifier": True,
    "BundleOverwriteAction": "upgrade",
}]))
PYCOMPONENTS
/usr/bin/pkgbuild --root "$stage/payload" --component-plist "$stage/components.plist" \
    --install-location /Applications --identifier fr.rafael.MaxMusic.installer \
    --version "$version" --ownership recommended "$stage/MaxMusic.pkg"
/usr/bin/unzip -tq "$stage/MaxMusic.app.zip"
/usr/sbin/pkgutil --expand-full "$stage/MaxMusic.pkg" "$stage/check-package"
/usr/bin/codesign --verify --deep --strict "$stage/check-package/Payload/MaxMusic.app"
/usr/bin/python3 - "$stage/check-package/PackageInfo" "$version" <<'PYVERIFY'
import sys
from xml.etree import ElementTree

package = ElementTree.parse(sys.argv[1]).getroot()
assert package.attrib["install-location"] == "/Applications"
assert package.attrib["identifier"] == "fr.rafael.MaxMusic.installer"
assert package.attrib["version"] == sys.argv[2]
assert package.find("bundle-version/bundle").attrib["id"] == "fr.rafael.MaxMusic"
PYVERIFY
/usr/bin/ditto "$stage/MaxMusic.app.zip" "$local_bundle"
/usr/bin/ditto "$stage/MaxMusic.pkg" "$package"
/usr/bin/shasum -a 256 "$local_bundle" "$package"
