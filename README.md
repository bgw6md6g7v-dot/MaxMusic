# MaxMusic

A free, open-source, ad-free music player for Mac, iPhone, and iPad. Build an offline library, make playlists, trim tracks without losing the originals, and listen together with SoundShare.

[Download MaxMusic](https://github.com/bgw6md6g7v-dot/MaxMusic/releases) · [Installation guide](docs/install.md) · [Report a bug](https://github.com/bgw6md6g7v-dot/MaxMusic/issues/new?template=bug.md) · [Français](docs/fr/README.md) · [Español](docs/es/README.md)

## Screenshots

![MaxMusic on Mac with the Songs library and player controls](docs/screenshots/macos-library.png)

[Browse genres and moods](docs/screenshots/macos-search.png). Screenshots use a synthetic demo library.

## Choose your build

| Platform | Download | Requirements |
| --- | --- | --- |
| Mac | `.app.zip` or `.pkg` | Apple silicon, macOS 14 or later. The pre-release is not notarized. |
| iPhone and iPad | One universal `.ipa` | iOS or iPadOS 17 or later. Sign the IPA for your device before installing. |

## What you can do

- Import audio files, organize playlists, and play your library offline.
- Trim audio and restore the original later. Play shuffled or repeat a track or playlist.
- Use the Mac mini-player or the device’s media controls. Browse and play side by side on iPad.
- Join playback with SoundShare on nearby compatible devices. Local network and Bluetooth support depend on the devices and permissions.
- Search online. Mac uses YouTube for public catalogue results and uses separately installed tools for online playback. iPhone and iPad use Audius, Openverse, and Wikimedia Commons. Available tracks and permitted actions depend on the source.

## Build and contribute

MaxMusic is written in Swift using native Apple frameworks. See the [Mac developer guide](macos/README.md) and the [iPhone and iPad developer guide](ios/README.md) for build instructions. [Contributions](CONTRIBUTING.md) are welcome, including accessibility reports, tests on different devices, translations, and documentation fixes.

MaxMusic’s own code is available under the [MIT License](LICENSE). See [third-party notices](THIRD_PARTY_NOTICES.md) and [privacy and media rights](docs/privacy.md) for tools, catalogues, artwork, and audio.
