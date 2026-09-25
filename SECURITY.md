# Security Policy

Fonic HiFi stores imported audio and its library locally, but supports optional online metadata and artwork lookups through TheAudioDB, MusicBrainz/Cover Art Archive, and Apple Music. These features default to off. Security review covers both local parsing, bookmarks, SwiftData, and App Group contracts, and the network request, response, consent, and downloaded-artwork boundaries.

## Supported Versions

The project is currently an unreleased technical preview.

| Version | Supported |
| --- | --- |
| Latest `main` | ✅ |
| Tagged pre-releases (once published) | Latest tag only |
| Anything older | ❌ |

Until a stable 1.0 release exists, security fixes land on `main` only. After tagged releases begin, only the most recent release receives fixes.

## Reporting a Vulnerability

**Please do not report security vulnerabilities through public GitHub issues, discussions, or pull requests.**

This snapshot has no new public repository or configured private reporting endpoint.
Arrange a private channel with the maintainer before sharing details. Before publication,
the maintainer must configure and verify a private reporting route. Do not send secrets,
exploit details, or proof-of-concept files through a public channel.

In that private follow-up, include a description of the issue, reproduction steps or a
proof-of-concept file, the affected component (e.g., import pipeline, metadata parsing,
bookmark handling), and the impact you believe it has.

If a sample media file triggers the issue, describe how to construct it rather than attaching copyrighted material.

### What to Expect

- Acknowledgement of your report within 7 days.
- An assessment and, when confirmed, a fix on `main` with credit in the release notes (unless you prefer to remain anonymous).
- Coordinated disclosure: please allow a fix to land before publishing details.

## Scope

In scope:

- Crashes or memory corruption triggered by malformed audio files or metadata
- Path traversal or sandbox escape via imports, bookmarks, or file access
- Data exposure through logs, exports, or the App Group shared with the widget

Out of scope:

- Issues requiring a jailbroken device or physical access to an unlocked device
- Vulnerabilities in Apple frameworks or in AudioKit itself (report upstream; we will track the pinned version)
