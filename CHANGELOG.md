# Changelog

All notable changes to this project will be documented in this file.

The format is based on [Keep a Changelog](https://keepachangelog.com/en/1.1.0/),
and this project adheres to [Semantic Versioning](https://semver.org/spec/v2.0.0.html).

## [Unreleased]

Fonic HiFi is an unreleased technical preview. It targets iOS 27 and Xcode 27
and has no tagged releases yet; everything on `main` should be considered
in-development. Current functionality includes:

- Multi-engine audio playback (AVAudioEngine and AudioKit) for supported
  ALAC, FLAC, WAV, AIFF, MP3, and AAC inputs
- Track-transition and high-resolution playback paths requiring real-device
  verification; no measured gapless or bit-perfect guarantee
- Local-only SwiftData library with folder import, metadata extraction, and
  artwork handling
- SwiftUI interface with iOS 27 Liquid Glass design, artwork-reactive
  theming, and accessibility support
- Grounded on-device Home recommendations via Foundation Models, using bounded
  local candidate metadata, validated request-local tokens, and an immediate
  local fallback; Surprise Me remains entirely local
- Home Screen and Lock Screen widgets
- Equalizer with DSP processing

- Optional online metadata and artwork enrichment through TheAudioDB,
  MusicBrainz/Cover Art Archive, and Apple Music, disabled by default

This source-only snapshot preserves existing development work without carrying
forward the original repository history. It has not been published as a new release.
