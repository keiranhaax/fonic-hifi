# Changelog

All notable changes to this project will be documented in this file.

The format is based on [Keep a Changelog](https://keepachangelog.com/en/1.1.0/),
and this project adheres to [Semantic Versioning](https://semver.org/spec/v2.0.0.html).

## [Unreleased]

## [1.0.0-alpha.1] - 2026-09-27

First public pre-release. Fonic HiFi targets iOS 27 and Xcode 27 and is
distributed as source only; there is no App Store or TestFlight build. Expect
breaking changes before 1.0.0. The public repository starts from a fresh
history; earlier development history is not included.

### Added

- Multi-engine audio playback (AVAudioEngine and AudioKit) for supported
  ALAC, FLAC, WAV, AIFF, MP3, and AAC inputs
- Track-transition and high-resolution playback paths requiring real-device
  verification; no measured gapless or bit-perfect guarantee
- Local-only SwiftData library with folder import, metadata extraction, and
  artwork handling
- SwiftUI interface with iOS 27 Liquid Glass design, artwork-reactive
  theming, a System/Light/Dark appearance setting, and accessibility support
- Grounded on-device Home recommendations via Foundation Models, using bounded
  local candidate metadata, validated request-local tokens, and an immediate
  local fallback; Surprise Me remains entirely local
- Home Screen and Lock Screen widgets
- 10-band equalizer with DSP processing
- Optional online metadata and artwork enrichment through TheAudioDB,
  MusicBrainz/Cover Art Archive, and Apple Music, disabled by default

### Changed

Since the initial public source commit:

- The native AVAudioEngine path is the default engine and now decodes FLAC,
  so FLAC gets native gapless scheduling and EQ; AudioKit remains an explicit
  choice or availability fallback.
- Playback stays in context with the mini player instead of opening Now
  Playing, and lyrics show in the artwork area.
- Library, Home, Now Playing, and Settings received UI/UX and Liquid Glass
  refinements, including contrast-safe artwork accents and a non-blocking
  import status.
- The audio render tap is installed only while runtime monitoring is active.

### Fixed

- Playback recovers from failed starts, and a failed start keeps the previous
  track playing.
- Shuffle order stays stable across queue edits, and collections start with
  consistent shuffle behavior.
- Widgets show live progress without using up WidgetKit's reload budget.
- Playback App Intents work when the system launches the app in the
  background.
- Imports keep waiting for iCloud downloads that are still progressing.
- Equalizer drags start on the slider thumb, so swipes elsewhere scroll the
  list.
- Connecting Apple Music completes after the system permission prompt.

[Unreleased]: https://github.com/keiranhaax/fonic-hifi/compare/v1.0.0-alpha.1...HEAD
[1.0.0-alpha.1]: https://github.com/keiranhaax/fonic-hifi/releases/tag/v1.0.0-alpha.1
