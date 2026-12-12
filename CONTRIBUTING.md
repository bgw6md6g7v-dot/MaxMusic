# Contributing to MaxMusic

Useful contributions include reproducing bugs, improving accessibility, translating the interface, and testing playback or SoundShare on different devices.

1. Check the issue tracker for related work. Open a focused issue for a new bug or a proposal that changes how the app works.
2. Keep changes small and describe any user-visible behavior. When changing a translation, preserve interpolation markers, keyboard shortcuts, and accessibility labels.
3. Run the tests for the platform you changed. Use synthetic media or material you have permission to redistribute. Leave credentials, device IDs, private library data, and signing files out of the repository and public reports.
4. In your pull request, list the devices or simulators tested. For performance claims, include the workload, baseline, measurement method, and results.

```sh
zsh macos/Scripts/test.sh
zsh ios/Scripts/test.sh
```

For SoundShare, include the role of each device, the transport, and whether either screen was locked. Treat simulated transport and a physical-device test as separate results.

See the [macOS](macos/README.md) and [iPhone and iPad](ios/README.md) build guides. Contributions to the project code are made under the [MIT License](LICENSE).
