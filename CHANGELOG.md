# Changelog

All notable changes to this project will be documented in this file.

The format is based on [Keep a Changelog](https://keepachangelog.com/en/1.1.0/),
and this project adheres to [Semantic Versioning](https://semver.org/spec/v2.0.0.html).

## [Unreleased]

### Added

- Output negotiation at every track start: Fonic requests the source sample
  rate, I/O buffer, and channel count, waits a bounded settle window on routes
  whose clock can follow the request (USB, HDMI, DisplayPort, line out), tries
  integer multiples within the same rate family, and reports the rate and
  channels the audio session actually settled on
- Per-stage quality grades (lossless, high, lossy) with their evidence in the
  signal path diagnostics, including the system mixer, volume, spatial audio,
  and Bluetooth codec stages
- Short fades on pause and resume, so the transport stops and starts on
  silence instead of a click
- Optional on-device loudness analysis (EBU R128), off by default; it runs
  only while the app is open, reads files locally, and sends nothing anywhere
- A Transitions setting (Off, Crossfade, Smart) that replaces the crossfade
  row; Smart overlaps each pair of tracks by its own fade-out and fade-in from
  loudness analysis and keeps consecutive album tracks gapless. Smart is not
  the default and still needs listening validation on real hardware

### Changed

- Bit-perfect eligibility follows the gain and crossfade actually applied
  rather than settings flags, and the diagnostics list one stage per active
  cause: ReplayGain at 0 dB or a configured but idle crossfade no longer marks
  a track ineligible
- In Track mode, ReplayGain falls back to a loudness-derived gain for untagged
  tracks that have been analyzed
- The time-pitch stage is bypassed at 1.0x playback speed
- The library store moves to schema version 5, which adds a table for
  loudness analysis results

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
