# Install MaxMusic

Download the build for your platform from [GitHub Releases](https://github.com/bgw6md6g7v-dot/MaxMusic/releases). If you want to check its integrity, compare `shasum -a 256 <downloaded-file>` with the matching entry in the release’s `SHA256SUMS` file.

## Mac

1. On an Apple silicon Mac with macOS 14 or later, download `MaxMusic-<version>.app.zip` and extract it.
2. Move **MaxMusic.app** to **Applications**. If you prefer an installer, use `MaxMusic-<version>-macOS.pkg` instead.
3. Open MaxMusic. This preview uses an ad hoc signature and is not notarized. If Gatekeeper blocks it and your Mac allows user overrides, verify the checksum and follow [Apple’s instructions to open a trusted app](https://support.apple.com/en-us/102445). Keep Gatekeeper enabled.
4. Open **Library → Import Audio Files** to add your first track. Online playback needs the optional Homebrew tools below. Local playback runs without them.

```sh
brew install yt-dlp mpv ffmpeg
```

If a managed Mac does not allow the downloaded app, you can [build it locally](../macos/README.md), subject to your Mac’s policy.

## iPhone and iPad

The same `MaxMusic-iOS-<version>-public.ipa` contains both iPhone and iPad layouts. The device build uses an ad hoc build signature. iOS and iPadOS require a signing identity and provisioning profile valid for your device before the app can launch. This release has no App Store or TestFlight install link. [Apple’s device installation guide](https://developer.apple.com/documentation/xcode/distributing-apps-to-your-development-devices).

1. Download the IPA to a computer and check its checksum.
2. Use a signing tool you trust, such as [Sideloadly](https://sideloadly.io/), to sign the IPA for your Apple account and install it. In Sideloadly, connect and unlock the device, select it, drag in the IPA, and select **Start**. Follow the tool’s authentication steps on your device or computer.
3. If prompted, enable Developer Mode in **Settings → Privacy & Security**, and follow any developer-trust prompt in **Settings → General → VPN & Device Management**. [Apple’s Developer Mode guide](https://developer.apple.com/documentation/xcode/enabling-developer-mode-on-a-device).
4. Open MaxMusic, then use **Import** to copy audio from Files. Grant local-network and Bluetooth permissions if you want to try SoundShare.

If iOS says the app cannot be verified, check the selected device, the signing profile, its expiry, and your signing account’s app limits. Use the same signing account and application identifier for updates to retain the app’s library. Export important audio before replacing an installation with a differently signed build.
