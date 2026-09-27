# Security Policy

Fonic HiFi stores imported audio and its library locally, but supports optional online metadata and artwork lookups through TheAudioDB, MusicBrainz/Cover Art Archive, and Apple Music. These features default to off. Security review covers both local parsing, bookmarks, SwiftData, and App Group contracts, and the network request, response, consent, and downloaded-artwork boundaries.

## Supported Versions

Fonic HiFi is in active development and publishes source-only pre-releases (for example `v1.0.0-alpha.1`).

| Version | Supported |
| --- | --- |
| Latest `main` | ✅ |
| Latest pre-release tag | ✅ (fixed in the next pre-release) |
| Older tags | ❌ |

Until a stable 1.0 release exists, security fixes land on `main` and ship in the next pre-release; older tags are not patched.

## Reporting a Vulnerability

**Please do not report security vulnerabilities through public GitHub issues, discussions, or pull requests.**

Report privately through GitHub's private vulnerability reporting:
[open a security advisory](https://github.com/keiranhaax/fonic-hifi/security/advisories/new)
(also reachable from the repository's **Security** tab via **Report a vulnerability**).
Only the maintainers can see the report.

Include a description of the issue, reproduction steps or a proof-of-concept file, the
affected component (e.g., import pipeline, metadata parsing, bookmark handling), and the
impact you believe it has. Do not include secrets or personal data.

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
