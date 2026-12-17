# Fonic HiFi Agent Guide

Fonic HiFi is a local-library iOS music player with optional online metadata enrichment, disabled by default. Preserve the existing consent boundaries. Do not introduce or expand cloud playback, streaming catalogs, remote metadata enrichment, telemetry, cloud inference, or uploads of library data, listening history, lyrics, prompts, or user files without explicit scope and privacy review.

Correct playback, user-data safety, and existing work take priority over speed or broad cleanup.

## Scope and Sources

- Before editing, check `git status --short`, the current branch, and overlapping diffs, and preserve pre-existing work.
- Read-only reviews require inspection and evidence, not implementation or build/test runs unless requested.
- The [Makefile](Makefile) is the command contract for destinations, artifacts, and side effects. Read a recipe before first use and again if it changes.
- This repository excludes private audits, plans, tracked logs, archived inputs, and local agent configuration. Do not reintroduce private records to fill those omissions.
- Requested durable plans belong under `docs/plans/` (never published) and must be revalidated before reuse. Keep scratch and lessons files out of the repository.
- Git mutations and publication require an explicit request. Commits follow Conventional Commits: one logical change, imperative summary.

## Hard Stop Conditions

Stop the affected operation and ask Keiran for the one approval or prerequisite it needs (exact package and version, entitlement, or command). Do not bypass the blocked requirement or build a substitute, stub or reduced version of the blocked part; continue only work that does not depend on it:

- `Fonic HiFi.xcodeproj/project.pbxproj` or SwiftPM `Package.resolved` is missing or locally deleted. Do not restore, recreate, or substitute a sample project.
- Required changes to signing, entitlements, App Groups, bundle identifiers, privacy declarations, deployment targets, dependencies, StoreKit, or CloudKit behavior lack explicit scope and review. Obtain the missing authority before the affected action; do not ask again for scope already approved.
- A persistence, migration, import, or playback problem could only be "fixed" by deleting the user store, library, bookmarks, or imported media. Never do this.
- A required tool (SwiftLint, SwiftFormat, an iOS 27 runtime) is missing. Report the affected check as `UNVERIFIED` and give the install command for Keiran to approve; do not install it yourself or ship a version that avoids needing it.

## Project Constraints

- Prefer existing AudioKit and Apple capabilities over new code or packages. New dependencies and pin changes require explicit approval.
- Targets use file-system-synchronized groups. Do not edit `project.pbxproj` merely to add a file, add membership for nested `AGENTS.md`, or put scratch/backup source under target roots. Genuine target or configuration changes need their own scope.
- Verify the selected host toolchain before compiler-specific claims.

## Cross-Cutting Architecture

- Preserve strict concurrency. Do not bypass isolation with detached tasks, `nonisolated(unsafe)`, or `@unchecked Sendable`. A narrowly scoped exception requires a documented invariant and race-oriented tests.
- Keep UI state and playback orchestration on their established main-actor boundary. Hop explicitly from callbacks, notifications, timers, and remote commands before touching isolated state.
- Keep SwiftData operations behind the established model actor and repository boundaries; prefer identifiers or other `Sendable` values across actors.
- Views must not become independent authorities for playback, persistence, networking, or model-generated actions.
- Preserve cancellation and explicit error states in streams, imports, task groups, search, and model generation. Do not continue mutating state after cancellation.
- Every repeating timer, observer, notification token, and audio tap has an explicit owner and teardown path; cancel view- or feature-owned work when its owner disappears.
- Recovery must be bounded: no retry loop without an attempt limit and a terminal, surfaced failure state.
- Keep app and widget copies of shared App Group keys and payload contracts wire-compatible until intentionally migrated.

## Privacy and Safety

- Do not disable lint, compiler, test, or concurrency checks to make a change pass.
- Route logs through `Log.logger(_:)`; never log raw paths, bookmarks, lyrics, prompts, transcripts, library metadata, user exports, secrets, credentials, or bearer-like identifiers. Use `LogPrivacy` and appropriate OSLog privacy.
- Treat agent and editor settings (for example `.claude/`), MCP server configuration, auth files, environment files, and local tool configuration as sensitive. Do not inspect values unnecessarily or copy them into source or documentation.
- Do not edit generated build products, result bundles, traces, caches, `xcuserdata`, tracked logs, or backup files as source.
- Do not leave placeholders, fake production implementations, or commented-out code. Controlled doubles, generated media, and in-memory stores are valid in tests when they exercise the real contract.

## Tools and Artifacts

- Run lint, build, test, coverage, and run work through Makefile recipes (`make help` lists them). Read the [command reference](docs/references/agent-operations.md#commands-and-tool-selection) before using another lane or an interactive tool.
- Reuse idle build caches and retain failure evidence while it is needed. Follow [artifact retention and ownership](docs/references/agent-operations.md#artifact-retention-and-ownership) before build, test, or run work. Cleanup needs explicit scope and verified ownership; `make clean`, blanket clone deletion, and shared-path deletion are never routine finishing steps.
- When delegation is authorized, follow the [subagent ownership rules](docs/references/agent-operations.md#subagent-ownership).

## Hosted CI

Keep hosted CI disabled. The former workflow is preserved outside GitHub's discovery directory at [.github/disabled-workflows/main-verification.yml](.github/disabled-workflows/main-verification.yml). Do not restore a workflow under `.github/workflows/` or enable a hosted workflow without explicit scope and runner/toolchain/privacy review. Local file state does not prove GitHub's remote workflow state; verify it before making a current-status claim.

## Validation Policy

Swift code changes require `make lint`. For changed behavior, including verification lists in nested guides, run the narrowest meaningful check first and broaden in proportion to risk: focused tests (`make test-focus ONLY=...`), then the affected target (`make test-unit` or `make test-ui`), then the full plan (`make test`). Reserve `make test`, `make test-ui`, and `make coverage-check` for cross-cutting changes, shared-contract migrations, or release-sensitive work.

| Change | Minimum validation |
| --- | --- |
| Copy, localization strings, or design tokens | Build the owning target; no test run unless behavior changed. |
| Comments, documentation, or instructions | Inspect the changed text and verify affected links, paths, commands, and configuration claims; run `git diff --check`. No app build or tests unless executable behavior is affected. |
| Pure logic or state | Run the closest focused tests; broaden to the full unit target only when shared state, protocols, or multiple call sites are touched. |
| SwiftUI | Build the owning target and perform relevant visual/accessibility QA when tools permit. |
| Audio or playback | Run relevant focused tests, build the app, and exercise the required runtime or device scenario. |
| SwiftData or import | Run data tests and the applicable migration, import, cancellation, or recovery scenario. |
| Foundation Models | Test affected fallback, output-validation, bounds, deduplication, and cancellation contracts; validate eligible-device behavior when claimed. |
| Widget or App Intent | Build the app and extension as applicable; check shared-state compatibility and degraded states. |
| Project, dependency, entitlement, capability, or release | Use a fresh isolated build, relevant tests, and capability/privacy review. |

Simulator-only results do not prove hardware routing, interruptions, background audio or execution, Bluetooth, AirPlay, USB DAC, gapless or high-resolution output, bit-perfect playback, widget refresh timing, or Apple Intelligence eligibility or performance. Do not claim "fixed," "green," "gapless," "bit-perfect," or "release-ready" from static inspection alone.

## Specialized Instructions

Load the guide for the affected paths; do not read every domain guide for a narrow task.

- [Audio](<Fonic HiFi/Core/Audio/AGENTS.md>): playback ownership, sessions, routes, DSP, hardware evidence.
- [AI](<Fonic HiFi/Core/AI/AGENTS.md>): Foundation Models trust boundaries, fallback, validation.
- [App Intents](<Fonic HiFi/Core/Intents/AGENTS.md>): routing, contracts, unavailable-service behavior.
- [Data](<Fonic HiFi/Data/AGENTS.md>): SwiftData, migrations, imports, user data, CloudKit boundaries.
- [Presentation](<Fonic HiFi/Presentation/AGENTS.md>): SwiftUI ownership, design system, accessibility, visual QA.
- [Widget](<Fonic HiFi Widget/AGENTS.md>): App Group payloads, timelines, degraded states.
- [Unit/integration tests](<Fonic HiFiTests/AGENTS.md>): conventions and fixtures.
- [UI tests](<Fonic HiFiUITests/AGENTS.md>): launch state, identifiers, harness, simulator QA.

## Completion

Review the task diff for scope, accidental formatting, secrets, absolute home paths, library metadata, and personal data, and run `git diff --check`. Report `UNVERIFIED` checks with reasons, retained evidence locations, and the manual device scenarios still needed.
