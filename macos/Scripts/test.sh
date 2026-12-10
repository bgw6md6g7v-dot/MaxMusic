#!/bin/zsh
set -euo pipefail

root=${0:A:h:h}
build=$(/usr/bin/mktemp -d "${TMPDIR:-/tmp}/maxmusic-local-checks.XXXXXXXX")
trap '/bin/rm -r -- "$build"' EXIT
/usr/bin/swiftc -swift-version 5 \
    "$root/Sources/MaxMusicLocal/LocalPlayer.swift" "$root/Sources/MaxMusicLocal/AudioExcerpt.swift" \
    "$root/Tests/LocalAudioChecks.swift" -o "$build/LocalAudioChecks"
"$build/LocalAudioChecks"
