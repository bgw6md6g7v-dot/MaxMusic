#!/bin/zsh
set -euo pipefail

ios_dir=${0:A:h:h}
edition=public
platform=iphoneos
if [[ $# -eq 1 && "$1" == --private ]]; then
    edition=private
elif [[ $# -eq 1 && "$1" == --simulator ]]; then
    platform=iphonesimulator
elif (( $# != 0 )); then
    print -u2 "Usage: zsh ios/Scripts/build-ipa.sh [--private | --simulator]"
    exit 64
fi
stage_root="${MAXMUSIC_IOS_BUILD_DIR:-$HOME/Library/Caches/MaxMusic/ios-build}"
output_dir="${MAXMUSIC_IOS_OUTPUT_DIR:-$ios_dir/dist}"
min_version=17.0
if [[ -z "${DEVELOPER_DIR:-}" && -x /Applications/Xcode.app/Contents/Developer/usr/bin/xcodebuild ]]; then
    export DEVELOPER_DIR=/Applications/Xcode.app/Contents/Developer
fi
if ! sdk=$(/usr/bin/xcrun --sdk "$platform" --show-sdk-path 2>/dev/null); then
    print -u2 "The $platform SDK is required. Install Xcode and run its first-launch setup."
    exit 69
fi
sdk_version=$(/usr/bin/xcrun --sdk "$platform" --show-sdk-version)
sdk_build=$(/usr/bin/xcrun --sdk "$platform" --show-sdk-build-version)
if (( ${sdk_version%%.*} < 26 )); then
    print -u2 "Liquid Glass requires the iOS 26 SDK or later."
    exit 69
fi
product=$(/usr/bin/python3 - "$ios_dir/product.json" "$edition" <<'PYCONFIG'
import json
import re
import sys

with open(sys.argv[1]) as stream:
    config = json.load(stream)
values = (
    (config["version"], r"[0-9]+\.[0-9]+\.[0-9]+"),
    (config["name"], r"[A-Za-z][A-Za-z0-9]+"),
    (config["bundleIdentifiers"][sys.argv[2]], r"[A-Za-z][A-Za-z0-9-]+(?:\.[A-Za-z][A-Za-z0-9-]+)+"),
)
for value, pattern in values:
    if re.fullmatch(pattern, value) is None:
        raise SystemExit("Invalid MaxMusic identity in product.json.")
    print(value)
PYCONFIG
)
properties=("${(@f)product}")
version="$properties[1]"
music_name="$properties[2]"
music_bundle_id="$properties[3]"
stage_root=${stage_root:A}
output_dir=${output_dir:A}
mkdir -p "$stage_root" "$output_dir"
stage=$(/usr/bin/mktemp -d "$stage_root/build.XXXXXXXX")
pending_output=""
trap '/usr/bin/python3 -c "import shutil, sys; shutil.rmtree(sys.argv[1])" "$stage"
      if [[ -n "$pending_output" ]]; then /bin/rm -f -- "$pending_output"; fi' EXIT

bundle="$stage/Payload/$music_name.app"
arch=arm64
target="arm64-apple-ios$min_version"
if [[ "$platform" == iphonesimulator ]]; then
    arch=$(/usr/bin/uname -m)
    target="${arch}-apple-ios${min_version}-simulator"
fi
mkdir -p "$bundle" "$stage_root/module-cache"
/bin/cp "$ios_dir/Assets/${music_name}Mark.png" "$bundle/${music_name}Mark.png"
if [[ -d "$ios_dir/Resources" ]]; then
    for localization in "$ios_dir"/Resources/*.lproj(N); do
        /usr/bin/ditto "$localization" "$bundle/${localization:t}"
    done
fi
for notice in LICENSE THIRD_PARTY_NOTICES.md; do
    if [[ -f "$ios_dir/../$notice" ]]; then /bin/cp "$ios_dir/../$notice" "$bundle/$notice"; fi
done
/usr/bin/xcrun --sdk "$platform" actool "$ios_dir/Assets/$music_name.icon" \
    --compile "$bundle" --app-icon "$music_name" --platform "$platform" \
    --minimum-deployment-target "$min_version" --target-device iphone --target-device ipad --optimization space \
    --output-partial-info-plist "$stage/icon.plist" --output-format human-readable-text

print -r -- "enum MobileProduct { static let name = \"$music_name\" }" > "$stage/MobileProduct.swift"
sources=("$ios_dir"/Sources/*.swift "$ios_dir"/Shared/*.swift "$stage/MobileProduct.swift")
runtime_flags=()
if [[ "$edition" == private ]]; then
    runtime_sources="$ios_dir/Runtime"
    if [[ ! -f "$runtime_sources/MaxMusicYTDLP.h" || ! -f "$ios_dir/Scripts/prepare-ytdlp.sh" ]]; then
        print -u2 "The private edition requires the private sources and playback engine."
        exit 66
    fi
    runtime_cache="$stage_root/ytdlp"
    /bin/zsh "$ios_dir/Scripts/prepare-ytdlp.sh" "$bundle" "$runtime_cache"
    headers="$runtime_cache/Python.xcframework/ios-arm64/Python.framework/Headers"
    for file in MaxMusicYTDLP ytdlp_js; do
        /usr/bin/xcrun --sdk "$platform" clang -std=c17 -Wall -Wextra -Werror -Os \
            -target "arm64-apple-ios$min_version" -isysroot "$sdk" -I "$headers" \
            -c "$runtime_sources/$file.c" -o "$stage/$file.o"
    done
    sources+=("$ios_dir"/Sources/Private/*.swift)
    runtime_flags=(-D MAXMUSIC_PRIVATE_SOURCES -D MAXMUSIC_YTDLP \
        -import-objc-header "$runtime_sources/MaxMusicYTDLP.h" "$stage/MaxMusicYTDLP.o" "$stage/ytdlp_js.o" \
        -F "$bundle/Frameworks" -framework Python -framework JavaScriptCore \
        -Xlinker -rpath -Xlinker @executable_path/Frameworks)
fi

/usr/bin/xcrun --sdk "$platform" swiftc -swift-version 5 -parse-as-library "${runtime_flags[@]}" \
    -Osize -whole-module-optimization -target "$target" -sdk "$sdk" \
    -module-cache-path "$stage_root/module-cache" -Xlinker -dead_strip \
    "${sources[@]}" \
    -o "$bundle/$music_name"

/usr/bin/python3 - "$stage/icon.plist" "$bundle/Info.plist" \
    "$min_version" "$sdk_version" "$sdk_build" "$version" "$music_name" "$music_bundle_id" "$platform" <<'PY'
import plistlib
import sys

icon_plist, destination, minimum_ios, sdk, sdk_build, version, name, bundle_id, platform = sys.argv[1:]
with open(icon_plist, "rb") as icon_file:
    info = plistlib.load(icon_file)

orientations = [
    "UIInterfaceOrientationPortrait",
    "UIInterfaceOrientationLandscapeLeft",
    "UIInterfaceOrientationLandscapeRight",
]
info.update(
    CFBundleDevelopmentRegion="en",
    CFBundleLocalizations=["en", "fr"],
    CFBundleDisplayName=name,
    CFBundleExecutable=name,
    CFBundleIdentifier=bundle_id,
    CFBundleInfoDictionaryVersion="6.0",
    CFBundleName=name,
    CFBundlePackageType="APPL",
    CFBundleShortVersionString=version,
    CFBundleSupportedPlatforms=["iPhoneOS" if platform == "iphoneos" else "iPhoneSimulator"],
    CFBundleVersion=version,
    DTPlatformName=platform,
    DTSDKName=platform + sdk,
    DTSDKBuild=sdk_build,
    LSRequiresIPhoneOS=True,
    MinimumOSVersion=minimum_ios,
    NSBonjourServices=["_maxmusic._tcp"],
    NSBluetoothAlwaysUsageDescription="SoundShare uses Bluetooth to find nearby devices and share audio without a common network.",
    NSLocalNetworkUsageDescription="SoundShare connects nearby devices and synchronizes playback over the local network or direct Wi-Fi.",
    UIApplicationSceneManifest={"UIApplicationSupportsMultipleScenes": False},
    UIBackgroundModes=["audio", "bluetooth-central", "bluetooth-peripheral"],
    UIDeviceFamily=[1, 2],
    UILaunchScreen={},
    UISupportedInterfaceOrientations=orientations,
)
info["UISupportedInterfaceOrientations~ipad"] = orientations + ["UIInterfaceOrientationPortraitUpsideDown"]
with open(destination, "wb") as target:
    plistlib.dump(info, target)
PY
/usr/bin/plutil -lint "$bundle/Info.plist"
/usr/bin/strip -x "$bundle/$music_name"
/usr/bin/codesign --force --sign - "$bundle"
/usr/bin/codesign --verify --deep --strict "$bundle"
[[ "$(/usr/bin/lipo -archs "$bundle/$music_name")" == "$arch" ]]
if [[ "$platform" == iphonesimulator ]]; then
    /usr/bin/vtool -show-build "$bundle/$music_name" | /usr/bin/grep -Eq 'platform[[:space:]]+IOSSIMULATOR$'
    simulator_app="$output_dir/$music_name-Simulator.app"
    /usr/bin/ditto "$bundle" "$simulator_app"
    /usr/bin/codesign --verify --deep --strict "$simulator_app"
    print "Simulator app: $simulator_app"
    exit 0
fi
/usr/bin/vtool -show-build "$bundle/$music_name" | /usr/bin/grep -Eq 'platform[[:space:]]+IOS$'

(
    cd "$stage"
    /usr/bin/zip -q -r -9 "$stage/$music_name-iOS.ipa" Payload
)
/usr/bin/unzip -tq "$stage/$music_name-iOS.ipa"
/usr/bin/python3 - "$stage/$music_name-iOS.ipa" "$version" "$music_name" "$music_bundle_id" "$edition" <<'PY'
from plistlib import loads
from sys import argv
from zipfile import ZipFile

path, version, name, bundle_id, edition = argv[1:]
with ZipFile(path) as ipa:
    folder = f"Payload/{name}.app/"
    plist = loads(ipa.read(folder + "Info.plist"))
    expected = {
        "UIDeviceFamily": [1, 2],
        "CFBundleDevelopmentRegion": "en",
        "CFBundleLocalizations": ["en", "fr"],
        "CFBundleShortVersionString": version,
        "CFBundleDisplayName": name,
        "CFBundleExecutable": name,
        "CFBundleIdentifier": bundle_id,
        "CFBundleSupportedPlatforms": ["iPhoneOS"],
        "NSBonjourServices": ["_maxmusic._tcp"],
        "UIBackgroundModes": ["audio", "bluetooth-central", "bluetooth-peripheral"],
    }
    if any(plist.get(key) != value for key, value in expected.items()):
        raise SystemExit("Incompatible metadata for an iPhone and iPad IPA.")
    if not plist.get("NSBluetoothAlwaysUsageDescription"):
        raise SystemExit("SoundShare Bluetooth usage description is missing.")
    for key in ("CFBundleIcons", "CFBundleIcons~ipad"):
        icon = plist.get(key, {}).get("CFBundlePrimaryIcon", {})
        if icon.get("CFBundleIconName") != name:
            raise SystemExit(f"Missing MaxMusic icon in {key}.")
    required = [
        "Assets.car", name, name + "Mark.png",
        name + "60x60@2x.png", name + "76x76@2x~ipad.png",
    ]
    if edition == "private":
        required += [
            "Frameworks/Python.framework/Python", "Frameworks/_ssl.framework/_ssl",
            "PythonRuntime/packages/maxmusic_ytdlp.py", "PythonRuntime/ca.pem",
        ]
    bundle_files = set(ipa.namelist())
    if not {folder + file for file in required} <= bundle_files:
        raise SystemExit("A required bundle file is missing.")
    if edition == "public" and any(
        file.startswith((folder + "PythonRuntime/", folder + "Frameworks/"))
        for file in bundle_files
    ):
        raise SystemExit("A private dependency is present in the public IPA.")
PY
suffix=""
if [[ "$edition" == public ]]; then suffix="-public"; fi
output="$output_dir/$music_name-iOS-$version$suffix.ipa"
pending_output=$(/usr/bin/mktemp "$output_dir/.$music_name-iOS-$version.XXXXXXXX")
/bin/cp "$stage/$music_name-iOS.ipa" "$pending_output"
/usr/bin/cmp -s "$stage/$music_name-iOS.ipa" "$pending_output"
/bin/chmod 644 "$pending_output"
/bin/mv -f -- "$pending_output" "$output"
print "iPhone and iPad IPA: $output"
