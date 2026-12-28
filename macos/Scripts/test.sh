#!/bin/zsh
set -euo pipefail

root=${0:A:h:h}
cd "$root"
build="${MAXMUSIC_MAC_TEST_DIR:-$HOME/Library/Caches/MaxMusic/MacTests}"
mkdir -p "$build"
compiler=(/usr/bin/swiftc -swift-version 5 -module-cache-path "$build/module-cache")
network_sources=(Sources/MusicSharing{Session,Relay,Stream}.swift)
for test in Sharing SharingRelay; do
    "${compiler[@]}" -O -strict-concurrency=complete -warnings-as-errors \
        "${network_sources[@]}" "Tests/${test}Tests.swift" -o "$build/$test"
    "$build/$test"
done
"${compiler[@]}" -O -strict-concurrency=complete -warnings-as-errors \
    "${network_sources[@]}" Sources/Music{BluetoothNearby,BluetoothTunnel,Nearby}.swift \
    Tests/BluetoothTunnelTests.swift -o "$build/BluetoothTunnel"
"$build/BluetoothTunnel"

music_sources=(Sources/Music{Artwork,Library,ProgressiveAudio,Offline,Collection,PlaylistTransfer,AudioEditor,AudioPreview,AudioWaveform,YouTubePage,YouTubeSearch}.swift)
for test in Artwork Offline Playback ProgressiveAudio PlaylistTransfer AudioEditor AudioPreview AudioWaveform YouTubeSearch; do
    "${compiler[@]}" "${music_sources[@]}" "Tests/${test}Tests.swift" -o "$build/$test"
    "$build/$test"
done
"${compiler[@]}" "${music_sources[@]}" Sources/LegacyMusicMigration.swift Tests/LegacyMusicMigrationTests.swift -o "$build/LegacyMusicMigration"
"$build/LegacyMusicMigration"
"${compiler[@]}" Sources/MusicWidgetState.swift Tests/MusicWidgetTests.swift -o "$build/MusicWidget"
"$build/MusicWidget"
