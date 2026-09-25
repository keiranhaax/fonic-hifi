# Fonic HiFi

Fonic HiFi is an in-development iOS music player for locally imported audio, built with Swift 6, SwiftUI, SwiftData, AVAudioEngine, and AudioKit.

**Status: unreleased technical preview.** This source snapshot has no Git history and has not been published as a new repository. It preserves current development work, including optional online metadata enrichment. It is not a production-readiness or hardware-quality certification.

## Playback and library

- Local folder import, metadata extraction, artwork, and a SwiftData library.
- AVAudioEngine and AudioKit playback paths for supported MP3, AAC, ALAC, FLAC, WAV, and AIFF inputs.
- Equalizer, queue controls, on-device recommendations, and app/widget integration.
- SwiftUI screens with accessibility accommodations and iOS 27 design APIs.

Bit-perfect eligibility is a software assessment, not proof of measured bit-perfect output. Gaplessness, background playback, Bluetooth, AirPlay, USB DAC behavior, and high-resolution output need real-device validation. Source sample rate and bit depth do not guarantee the hardware output format.

## Privacy and optional networking

Imported audio and library storage are local. Metadata enrichment is **off by default** in the current source:

- Enabling artwork and details lookup sends identifying artist/album metadata to TheAudioDB.
- The optional MusicBrainz and Cover Art Archive path sends identifying names, barcodes, or provider identifiers and downloads artwork.
- The optional Apple Music fallback uses MusicKit authorization and catalog requests.

Do not describe this build as making no network requests. Online lookups and artwork rights need review before a public release. Provider response data and images remain subject to their respective terms; the source-code license does not license third-party artwork.

The app does not require Exa, Brave, or private agent-tool credentials. Do not add personal API keys or local agent configuration to this source tree.

## Build requirements

- Xcode 27.x and an available iOS 27 simulator runtime.
- SwiftLint, SwiftFormat, and Python 3. `xcbeautify` is optional.
- AudioKit at the exact revision in the checked-in `Package.resolved`.

From the source directory:

```sh
make check-deps
make lint
make build
```

The Makefile defaults to an iPhone 17 Pro simulator. If that model is not installed, select an existing iOS 27 device explicitly, for example:

```sh
make check-deps SIMULATOR_NAME='iPhone Air'
make build SIMULATOR_NAME='iPhone Air'
```

Use the same override for tests. Device builds require your own signing configuration and appropriate App Group and MusicKit setup. This snapshot does not change signing, capabilities, or bundle identifiers.

## Validation

```sh
make test-focus ONLY="Fonic HiFiTests/MetadataEnrichmentTests" SIMULATOR_NAME='iPhone Air'
make test-unit SIMULATOR_NAME='iPhone Air'
make test-ui SIMULATOR_NAME='iPhone Air'
```

Run focused tests first. Test and run commands can boot or modify simulator state. Build logs, package checkouts, and result bundles belong only under the ignored `build/` directory and must not be published. Hosted CI is disabled; the former workflow is reference material under `.github/disabled-workflows/`, not an active GitHub Actions workflow.

## Project layout

- `Fonic HiFi/`: application source, resources, and privacy manifest.
- `Fonic HiFi Widget/`: widget extension and shared payload contracts.
- `Fonic HiFiTests/`, `Fonic HiFiUITests/`: unit/integration and UI tests.
- `Fonic HiFi.xcodeproj/`: project, shared scheme, and pinned Swift package resolution.
- `scripts/`: test-result, coverage, and widget-contract helpers.
- [Documentation](docs/README.md), [contributing](CONTRIBUTING.md), and [security policy](SECURITY.md).

## License and attribution

Copyright notices and source attribution are preserved. Fonic HiFi is licensed under the [MIT License](LICENSE). [AudioKit](https://audiokit.io/) is a separate dependency with its own license. Original Git history, private operational records, and personal media are intentionally not part of this snapshot.
