# MaxMusic for iPhone and iPad

MaxMusic plays imported audio files and tracks from Audius, Openverse, and Wikimedia Commons. Create playlists, listen offline when a source permits downloading, and trim an imported file while keeping the original.

Search uses the Openverse API. MaxMusic is an independent app. Where a catalog provides a source page or license, open it from the track menu. Check the original license before reusing a recording. [Openverse Terms of Service](https://docs.openverse.org/terms_of_service.html)

## Listen and organize

1. Tap **Import Audio** to copy audio files from Files into MaxMusic.
2. Enter a track title or artist under **Search**. Choose **Playlists** to search Audius playlists. The search field also accepts the direct HTTPS URL of an audio file you can play.
3. Play a result or add it to a playlist. Use **Download** when available to save an offline copy. Keep the track’s attribution and follow its license.
4. Open an editable track’s menu in the library to trim it or restore its original.

On iPad, the library and player can appear side by side. The player supplies controls on the Lock Screen and pauses when the active audio output is lost. The app defaults to English and supports French through the system’s language preferences.

## SoundShare

Open **SoundShare** to find nearby devices and join a listening session. Open **My Profile** to edit your name or photo. A green indicator means nearby, and a blue indicator means the person is listening.

SoundShare uses the local network, direct Wi-Fi, or Bluetooth LE on supported connections. Grant the relevant iOS permissions on both devices. Only share recordings you own or whose licenses permit sharing. Some sources permit individual streaming only.

## Build and test

Use a Mac with Xcode initialized and the iOS 26 SDK or newer. The device build targets iOS and iPadOS 17 and later. From the repository root:

```sh
zsh ios/Scripts/test.sh
zsh ios/Scripts/build-ipa.sh
```

The script writes `ios/dist/MaxMusic-iOS-<version>-public.ipa`. It builds one ARM64 device executable for iPhone and iPad and verifies the archive, signature, device families, app icons and the absence of private runtime components. The checked-in public sources and the Apple SDK are sufficient to build it. To redirect the output, set `MAXMUSIC_IOS_OUTPUT_DIR`.

To build the same public sources for a Simulator on your Mac:

```sh
xcodebuild -downloadPlatform iOS
zsh ios/Scripts/build-ipa.sh --simulator
xcrun simctl install booted ios/dist/MaxMusic-Simulator.app
xcrun simctl launch booted fr.rafael.MaxMusic.public
```

Boot the desired Simulator first. Use its language settings, or pass `-AppleLanguages '(fr)' -AppleLocale fr_FR` after the bundle identifier when launching, to check the French interface.

### Install on your own device

The IPA uses an ad hoc signature for archive validation. This signature does not provide an Apple development profile. To sideload it, use an IPA signing tool with your own Apple development identity and a provisioning profile for the target device. Select the IPA and the connected iPhone or iPad in the tool, then complete Apple authentication in that tool. iOS can reject an IPA with a profile that excludes the target device or conflicts with an existing installation. [Apple distribution and signing documentation](https://developer.apple.com/documentation/xcode/preparing-your-app-for-distribution)

The public bundle identifier is `fr.rafael.MaxMusic.public`. Keep a consistent identifier and signing team for updates so the device can recognize the app and preserve its library. The public edition has its own local library and preferences. Import files you want to use in that library.

Check the physical-device behaviors before a production release: iPhone and iPad rotation, library persistence, Lock Screen playback, AirPods controls, and Wi-Fi and Bluetooth SoundShare sessions. The repository checks use synthetic files for local import, persistence, removal, and interrupted downloads.

## Source layout

| Path | Contents |
| --- | --- |
| `Sources/` | SwiftUI views, AVFoundation playback, local library, and catalogs |
| `Shared/` | Audio editing and SoundShare transport |
| `Resources/` | Interface translations and permission descriptions |
| `Assets/` | App icon and wordmark |
| `Scripts/` | Build and test commands |
| `Tests/` | Reproducible checks using synthetic audio |

Search sends the entered terms to the relevant catalog providers. When discovery is active, SoundShare advertises the chosen profile to compatible nearby devices. Imported audio, playlists, and their metadata are stored in the app’s library.
