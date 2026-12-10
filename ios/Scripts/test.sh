#!/bin/zsh
set -euo pipefail

ios_dir=${0:A:h:h}
work_dir=$(/usr/bin/mktemp -d "${TMPDIR:-/tmp}/maxmusic-tests.XXXXXXXX")
trap '/bin/rm -r -- "$work_dir"' EXIT

sources=("$ios_dir"/Sources/MobileAudio{Library,Download}.swift
         "$ios_dir"/Sources/Mobile{AudiusCatalog,Catalog,OnlineSource}.swift
         "$ios_dir"/Tests/AudioStoreChecks.swift)

/usr/bin/swiftc -O -module-cache-path "$work_dir/module-cache" "${sources[@]}" -o "$work_dir/audio-public"
"$work_dir/audio-public"

if [[ -f "$ios_dir/Sources/Private/MobileYouTubeCatalog.swift" ]]; then
    /usr/bin/swiftc -O -module-cache-path "$work_dir/module-cache" -D MAXMUSIC_PRIVATE_SOURCES \
        "${sources[@]}" "$ios_dir"/Sources/Private/{MobileYouTubeCatalog,MusicYouTubePage}.swift \
        -o "$work_dir/audio-private"
    "$work_dir/audio-private"
fi
