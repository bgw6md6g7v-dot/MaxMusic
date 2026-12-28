# MaxMusic for Mac

## Listen and organize

Open **Search** to find titles. Press Return on a nonempty query to reveal **Tracks / Playlists** below the search field. Editing the query hides the switch again. Local matches update while you type. Press Return to search the online catalogue or choose a genre or mood card to search directly. Escape cancels a search while the search field has focus.

The sidebar gives you **Playlists**, **Songs**, **Artists**, and **Recents**. Playlists and albums have separate sections on the same page. Use the filter, sort, and favorite controls to find local tracks. Use the diagonal arrow in the player to move playback into the menu bar. Click the MaxMusic icon to show or dismiss the mini-player. Its search, playlist navigation, volume and playback controls use the same library as the main window. The expand arrow brings the main window back. The **Library**, **View**, and **Playback** menus list their keyboard shortcuts.

Choose **Library → Import Audio Files** (⌘O) to copy M4A, AAC, or MP3 music into the MaxMusic library. Your source files stay where they are. Eligible tracks can be downloaded, played offline, trimmed, or restored to their unedited version. MaxMusic’s M3U8 export is available for playlists made entirely of shareable YouTube links.

## Dependencies and storage

- Local playback uses Apple’s audio frameworks. The optional Mac catalogue and playback path use public YouTube metadata and separately installed Homebrew tools. Install `yt-dlp`, `mpv`, and `ffmpeg` as needed.
- Your library is stored in `~/Library/Application Support/MaxMusic/Musique`. For returning DashDocs users, MaxMusic imports the existing music library once and preserves the source. It keeps SoundShare pairing credentials in Keychain.
- The recent playback cache holds up to six tracks, expires after 24 hours, and is bounded to 32 MiB after cleanup. Offline copies and edits use their own storage.
- Add **MaxMusic** from the macOS widget gallery. To restore an older build, keep a copy of the previous app and back up your music library before replacing the bundle.

## Build and test

Use an Apple silicon Mac with Xcode 26 or later. The ARM64 build runs on macOS 14 or later. Liquid Glass styling is available on macOS 26 or later.

From the repository root:

```sh
zsh macos/Scripts/test.sh
zsh macos/Scripts/build-package.sh
```

The build script verifies the ARM64 executable, embedded widget, bundle signature, and installer metadata. It writes the app archive and installer to `macos/dist/`. Set `MAXMUSIC_MAC_OUTPUT_DIR` to use another output directory. Set `MAXMUSIC_MAC_SIGN_IDENTITY` to a signing identity you control if you want to produce a signed build. The release previews use ad hoc signatures. See [installation and verification](../docs/install.md).

The test script uses synthetic tracks and isolated data to cover migration, artwork, offline storage, playback, editing, search fixtures, and SoundShare transports. On-device AirPods, network availability, and physical Bluetooth require separate checks.
