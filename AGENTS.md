# Fonic HiFi Agent Guide

Fonic HiFi is a local-library iOS music player with optional online metadata enrichment, disabled by default. Preserve the existing consent boundaries. Do not introduce or expand cloud playback, streaming catalogs, remote metadata enrichment, telemetry, cloud inference, or uploads of library data, listening history, lyrics, prompts, or user files without explicit scope and privacy review.

Correct playback, user-data safety, and existing work take priority over speed or broad cleanup.

## Scope, Workflow, and Sources

- Follow higher-priority platform/developer instructions, the global host guidance, and applicable nested instructions. The global guidance owns general authorization, editing, memory, and completion rules; this file adds Fonic-specific requirements.
- Before editing, inspect `git status --short`, `HEAD`, the current branch, overlapping diffs, relevant source/call sites, nearby tests, and the nearest comparable implementation. Preserve pre-existing work. Read only the named plan and instructions needed for the affected paths; reuse unchanged evidence.
- Read-only reviews require inspection and evidence, not implementation or build/test runs unless requested. For code changes, implement the smallest complete path and apply the Validation Policy below. Swift code changes require `make lint`; use focused tests and builds when the changed behavior requires them.
- Current source and `Fonic HiFi.xcodeproj/project.pbxproj` govern implementation and project settings; `Package.resolved` governs dependency pins. The [Makefile](Makefile) governs commands, destinations, artifacts, and side effects. Read the relevant recipe before first use and again if it changes.
- This repository excludes private audits, plans, tracked logs, archived inputs, and local agent configuration. Use current source and tests as implementation evidence; do not reintroduce private records to fill those omissions.
- Requested durable plans belong under `docs/plans/`, which is gitignored and never published, and must be revalidated before reuse. Transient tracking and learning follow the global guidance; no repository scratch or lessons files.
- Git mutations and publication require an explicit request. If a commit is requested, follow the repository's Conventional Commit style with one logical change and an imperative summary.

## Hard Stop Conditions

Stop the affected operation and report the condition below; continue independent authorized work. Do not bypass the blocked requirement:

- `Fonic HiFi.xcodeproj/project.pbxproj` or SwiftPM `Package.resolved` is missing or locally deleted. Do not restore, recreate, or substitute a sample project.
- Required changes to signing, entitlements, App Groups, bundle identifiers, privacy declarations, deployment targets, dependencies, StoreKit, or CloudKit behavior lack explicit scope and review. Obtain the missing authority before the affected action; do not ask again for scope already approved.
- A persistence, migration, import, or playback problem could only be "fixed" by deleting the user store, library, bookmarks, or imported media. Never do this.
- A required tool (SwiftLint, SwiftFormat, an iOS 27 runtime) is missing. Report the affected check as `UNVERIFIED`; do not install or substitute tools.

## Project Baseline

- iOS 27.0, Swift 6 language mode, complete strict-concurrency checking; verify the selected host toolchain before compiler-specific claims. Project/scheme: `Fonic HiFi.xcodeproj` / `Fonic HiFi`.
- AudioKit is the only third-party dependency, pinned in `Package.resolved`. Prefer existing AudioKit and Apple capabilities; check relevant documentation/types before replacing them. New dependencies and pin changes require explicit approval.
- Xcode file-system-synchronized groups discover source files automatically. Do not edit `project.pbxproj` merely to add a file, add membership for nested `AGENTS.md`, or put scratch/backup source under target roots. Genuine target/configuration changes require their own scope. See the [project map](docs/references/agent-operations.md#verified-project-facts-and-map) when locating unfamiliar code.

## Cross-Cutting Architecture

- Preserve strict concurrency. Do not bypass isolation with detached tasks, `nonisolated(unsafe)`, or `@unchecked Sendable`. A narrowly scoped exception requires a documented invariant and race-oriented tests.
- Keep UI state and playback orchestration on their established main-actor boundary. Hop explicitly from callbacks, notifications, timers, and remote commands before touching isolated state.
- Keep SwiftData operations behind the established model actor and repository boundaries; prefer identifiers or other `Sendable` values across actors.
- Views must not become independent authorities for playback, persistence, networking, or model-generated actions.
- Extend established composition, dependency injection, observation, and ownership patterns rather than creating parallel sources of truth.
- Preserve cancellation and explicit error states in streams, imports, task groups, search, and model generation. Do not continue mutating state after cancellation.
- Every repeating timer, observer, notification token, and audio tap has an explicit owner and teardown path; cancel view- or feature-owned work when its owner disappears.
- Recovery must be bounded: no retry loop without an attempt limit and a terminal, surfaced failure state.
- Keep app and widget copies of shared App Group keys and payload contracts wire-compatible until intentionally migrated.

## Privacy and Safety

- Follow `.swiftlint.yml` and the SwiftFormat behavior configured by the Makefile. Do not disable lint, compiler, test, or concurrency checks to make a change pass.
- `print()` is prohibited by lint. Route logs through `Log.logger(_:)`; never log raw paths, bookmarks, lyrics, prompts, transcripts, library metadata, user exports, secrets, credentials, or bearer-like identifiers. Use `LogPrivacy` and appropriate OSLog privacy.
- Treat agent and editor settings (for example `.claude/`), MCP server configuration, auth files, environment files, and local tool configuration as sensitive. Do not inspect values unnecessarily or copy them into source or documentation.
- Do not edit generated build products, result bundles, traces, caches, `xcuserdata`, tracked logs, or backup files as source.
- Do not leave placeholders, fake production implementations, commented-out code, or TODO-based fixes. Controlled doubles, generated media, and in-memory stores are valid in tests when they exercise the real contract.

## Tools, Artifacts, and Subagents

- Use Makefile recipes for lint/build/test/coverage/run work. The usual entry points are `make lint`, `make test-focus ONLY="Fonic HiFiTests/SomeTests[/testCase]"`, and `make build`; select only the checks required below. Read the [command and tool reference](docs/references/agent-operations.md#commands-and-tool-selection) when using another lane or an interactive tool.
- Use relevant Axiom domain guidance and references when the task needs them, not merely because of a project location or framework mention. Verify version-sensitive advice against the selected SDK; skills cannot override command, privacy, or approval boundaries.
- Reuse idle build caches and retain failure evidence while it is needed. Completion does not require deleting artifacts or simulators. Before build/test/run work, follow [artifact retention and ownership](docs/references/agent-operations.md#artifact-retention-and-ownership). Cleanup needs explicit scope and verified ownership; do not use `make clean`, blanket clone deletion, or shared-path deletion as routine finishing steps.
- When delegation is authorized and useful, use the current host's available subagents for implementation and independent review. No particular agent name or model is required. Follow the [subagent ownership contract](docs/references/agent-operations.md#subagent-ownership); if delegation/review is unavailable, continue locally and disclose the limitation.

## Hosted CI

Keep hosted CI disabled. The former workflow is preserved outside GitHub's discovery directory at [.github/disabled-workflows/main-verification.yml](.github/disabled-workflows/main-verification.yml). Do not restore a workflow under `.github/workflows/` or enable a hosted workflow without explicit scope and runner/toolchain/privacy review. Local file state does not prove GitHub's remote workflow state; verify it before making a current-status claim.

## Validation Policy

Apply this policy to changed behavior, including verification lists in nested guides. Run the narrowest meaningful check first and broaden only in proportion to risk. Escalate in order: focused tests (`make test-focus ONLY=...`) → affected target (`make test-unit` or `make test-ui`) → full plan (`make test`). Reserve `make test`, `make test-ui`, and `make coverage-check` for cross-cutting changes, shared-contract migrations, or release-sensitive work; they are not per-edit validation.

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

Simulator-only results do not prove hardware routing, interruptions, background audio, Bluetooth, AirPlay, USB DAC, high-resolution output, bit-perfect playback, or Apple Intelligence eligibility. Do not claim "fixed," "green," "gapless," "bit-perfect," or "release-ready" from static inspection alone.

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

Review the complete task diff against the starting worktree for scope, regressions, accidental formatting, secrets, absolute home paths, library metadata, and personal data. Run `git diff --check` and the applicable checks above and in nested guides. Report changed files, actual commands/outcomes, required `UNVERIFIED` checks with reasons, retained evidence locations, remaining risks, and necessary manual device scenarios. Do not equate cleanup, a passing build, or a subagent report with completion.
