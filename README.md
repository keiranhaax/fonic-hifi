<div align="center">

<picture>
  <source media="(prefers-color-scheme: dark)" srcset="docs/images/icon-dark.png">
  <img src="docs/images/icon-light.png" width="128" height="128" alt="Fonic HiFi app icon">
</picture>

# Fonic HiFi

**A privacy-first music player for your own audio files on iPhone.**

Import your local library, play lossless and high-resolution files through a native or AudioKit engine, and keep everything on your device.

[![Latest release](https://img.shields.io/github/v/release/keiranhaax/fonic-hifi?include_prereleases&sort=semver)](https://github.com/keiranhaax/fonic-hifi/releases)
[![License: MIT](https://img.shields.io/badge/license-MIT-blue.svg)](LICENSE)
![Platform: iOS 27](https://img.shields.io/badge/platform-iOS%2027-lightgrey.svg?logo=apple)
![Swift 6](https://img.shields.io/badge/Swift-6-F05138.svg?logo=swift&logoColor=white)
![Xcode 27](https://img.shields.io/badge/Xcode-27-147EFB.svg?logo=xcode&logoColor=white)
[![Last commit](https://img.shields.io/github/last-commit/keiranhaax/fonic-hifi)](https://github.com/keiranhaax/fonic-hifi/commits/main)
[![PRs welcome](https://img.shields.io/badge/PRs-welcome-brightgreen.svg)](CONTRIBUTING.md)

</div>

> [!NOTE]
> Fonic HiFi is in active development. Releases are source-only pre-releases; there is no App Store or TestFlight build yet. You can build it from source today, and contributions are very welcome, especially testing on real devices and audio hardware.

<p align="center">
  <img src="docs/images/screenshot-home.png" width="200" alt="Home screen with a featured track, generated mixes, and artists">
  <img src="docs/images/screenshot-now-playing.png" width="200" alt="Now Playing showing a 24-bit, 96 kHz FLAC track with a Hi-Res Lossless badge">
  <img src="docs/images/screenshot-album.png" width="200" alt="Album page with Play and Shuffle buttons and the track list">
  <img src="docs/images/screenshot-audio-settings.png" width="200" alt="Audio settings with engine choice, gapless playback, crossfade, and ReplayGain">
</p>

<p align="center"><sub>Screenshots from the iOS 27 simulator using the app's generated sample data.</sub></p>

## Why Fonic HiFi?

Most music apps on iOS are built around streaming. Fonic HiFi is for people who own their music: it plays files you import, stores your library locally, and makes no network requests unless you turn on metadata lookups yourself. There is no account, no analytics, and no telemetry.

## Features

### Playback

- **Formats:** MP3, AAC, ALAC, FLAC, WAV, and AIFF, including high-resolution sources.
- **Two engines:** a native `AVAudioEngine` path by default, with AudioKit as an explicit choice or format fallback.
- **10-band equalizer** from 32 Hz to 16 kHz.
- **Gapless playback**, crossfade, and ReplayGain (track or album). Smart transitions overlap each pair of tracks by its own fade-out and fade-in, keep album tracks gapless, and normalize untagged tracks, all from an optional on-device loudness analysis (EBU R128) that reads your files locally and sends nothing anywhere.
- **Volume options**, both off by default: Raise Quiet Tracks lets ReplayGain turn quiet tracks up as well as down, through a peak limiter on the native engine, and Headroom plays processed audio 3 dB lower and keeps native crossfades and Smart overlaps from peaking above the louder track.
- Playback speed, sleep timer, shuffle and repeat, and a persistent queue.
- **Signal path diagnostics** that show which processing stages (EQ, ReplayGain, speed, crossfade, the system mixer, Bluetooth codecs) keep the output from being bit-perfect, grade each stage lossless, high, or lossy, and report the sample rate and channels the audio session settled on at track start. This is a software assessment, not a hardware measurement.
- Background audio, lock screen and Control Center controls, and AirPlay route selection.

Gapless transitions, tracks raised through the peak limiter, Bluetooth, AirPlay, USB DAC, and high-resolution output are implemented but still need validation on real hardware. The source file's sample rate and bit depth don't guarantee the format the hardware outputs.

### Library

- Import folders or files from the Files app, including iCloud Drive. Files without tags are named from their file name and, in a folder import, their folder names.
- Metadata and artwork extraction, embedded lyrics, and a SwiftData library of songs, albums, artists, and playlists, with genre browsing on Home.
- Library search, playlists you can rename and delete, a Favorites list, and a built-in file manager for imported media.
- One track menu wherever a track is listed: Play Next, Add to Queue, Add to Playlist, Add to or Remove from Favorites, Track Info, and Remove from Library. Queue changes show a brief confirmation.
- Remove from Library asks first, then deletes the app's own copy of the file if it keeps one; files stored elsewhere stay where they are.

### Interface

- SwiftUI with iOS 27 Liquid Glass, a mini player, and a full-screen Now Playing view with lyrics.
- Colors that adapt to the current album artwork, with contrast safeguards.
- VoiceOver labels, Dynamic Type, and other accessibility accommodations.

### System integration

- Home Screen widgets (small, medium, large) and Lock Screen widgets.
- App Intents for Shortcuts and Siri: play/pause, skip, and shuffle.
- On-device Home recommendations with Apple Foundation Models on eligible devices, with a local fallback everywhere else. Nothing is sent to a server.

## Privacy

Your audio files, library, listening history, and lyrics stay on your device. Recommendations run on-device.

Online metadata enrichment is **off by default**. Each source is a separate toggle in Settings:

| Source | Sent when enabled | Used for |
| --- | --- | --- |
| [TheAudioDB](https://www.theaudiodb.com) | Artist and album names, or TheAudioDB and MusicBrainz IDs | Artwork, album and track details |
| [MusicBrainz](https://musicbrainz.org) and [Cover Art Archive](https://coverartarchive.org) | Artist/album names, barcodes, or MusicBrainz IDs | Metadata and artwork |
| Apple Music (MusicKit) | Artist and album names, barcodes, or Apple Music IDs, after you grant MusicKit access | Fallback metadata and artwork |

For a file without artist or album tags, Fonic shows names taken from the folders it was imported from. Those names stay on the device: they are never sent as search terms.

Requests to TheAudioDB, MusicBrainz, and the Cover Art Archive, and artwork downloads from every source, are not made over a Low Data Mode connection; lookups resume when the connection allows them.

Data returned by these services, including artwork, is subject to each provider's terms; the MIT license covers this source code only.

## Getting started

### Requirements

- A Mac with **Xcode 27** and an **iOS 27** simulator runtime
- [SwiftLint](https://github.com/realm/SwiftLint) and [SwiftFormat](https://github.com/nicklockwood/SwiftFormat) (`make install-deps` installs them with Homebrew)
- Python 3, used by the repository scripts

### Build and run

```sh
git clone https://github.com/keiranhaax/fonic-hifi.git
cd fonic-hifi
make check-deps SIMULATOR_NAME='iPhone Air'
make build SIMULATOR_NAME='iPhone Air'
make run SIMULATOR_NAME='iPhone Air'     # build, boot the simulator, install, and launch
```

The Makefile targets an iPhone 17 Pro simulator by default; pass any installed iOS 27 simulator with `SIMULATOR_NAME`. You can also open the project with `make open` and run the **Fonic HiFi** scheme from Xcode. `make help` lists every command.

Simulator builds need no Apple Developer account. To run on your own iPhone, see [Building for a Device](CONTRIBUTING.md#building-for-a-device).

### Tests

```sh
make test-focus ONLY="Fonic HiFiTests/QueueCoordinatorTests" SIMULATOR_NAME='iPhone Air'   # one class
make test-unit SIMULATOR_NAME='iPhone Air'                                                  # unit and integration
make test-ui SIMULATOR_NAME='iPhone Air'                                                    # UI tests
```

Test lanes fail on any skipped test and also check that the app and widget copies of the shared data contracts still match.

## How it's built

- **Swift 6** language mode with complete strict-concurrency checking.
- **`AudioEngineFacade`** is the single UI-facing entry point for playback. Below it, `PlaybackController`, `QueueCoordinator`, and `AudioEngineManager` handle commands, the queue, and engine selection, while `AudioSessionManager` owns the audio session, interruptions, and route changes.
- **SwiftData** persistence runs behind a model actor. Views read value-type snapshots through a `LibraryRepository` protocol rather than live models.
- **Dependency injection** uses SwiftUI environment values set up in `FonicHiFiApp`.
- **AudioKit** is the only third-party dependency, pinned in `Package.resolved`.

```text
Fonic HiFi/            App source
  Core/Audio/          Playback facade, engines, queue, session, DSP, diagnostics
  Core/AI/             On-device recommendations
  Core/Intents/        App Intents
  Data/                SwiftData models, migrations, import pipeline, enrichment clients
  Domain/              Sendable entities and repository protocols
  Presentation/        SwiftUI views, view models, design tokens
Fonic HiFi Widget/     WidgetKit extension and shared payload contracts
Fonic HiFiTests/       Unit and integration tests
Fonic HiFiUITests/     UI tests
scripts/               Test-result, coverage, and widget-contract helpers
```

More background is in [docs/](docs/README.md), including the [logging and privacy guidelines](docs/references/observability-sop.md).

## Contributing

Bug reports, fixes, tests, and ideas are all welcome. Start with [CONTRIBUTING.md](CONTRIBUTING.md) for the workflow and the checks each PR should pass, then look for issues labeled [`good first issue`](https://github.com/keiranhaax/fonic-hifi/labels/good%20first%20issue) or [`help wanted`](https://github.com/keiranhaax/fonic-hifi/labels/help%20wanted).

Help is especially useful with:

- **Real-device testing.** Gapless transitions, Bluetooth, AirPlay, USB DACs, and high-resolution output can't be verified in the simulator.
- **Accessibility** reviews with VoiceOver and large text sizes.
- **Test coverage** for import, queue, and playback edge cases.

This repository includes an `AGENTS.md` guide for AI coding assistants; it doubles as a detailed reference for the project's conventions.

## Security

Please report vulnerabilities privately through [GitHub private vulnerability reporting](https://github.com/keiranhaax/fonic-hifi/security/advisories/new), not in public issues. See [SECURITY.md](SECURITY.md).

## License

Fonic HiFi is released under the [MIT License](LICENSE).

It builds on [AudioKit](https://audiokit.io/) (MIT) and can optionally use data from [TheAudioDB](https://www.theaudiodb.com), [MusicBrainz](https://musicbrainz.org), the [Cover Art Archive](https://coverartarchive.org), and Apple Music.
