# Fonic Agent Operations

Task-specific reference for the [project guide](../../AGENTS.md). Read the section needed for the current task; this is not an additional checklist for every edit. Host and project approval boundaries govern every action. Inline paths are repository-relative unless absolute.

## Verified Project Facts and Map

- Baseline: iOS 27.0 deployment, Xcode 27-era APIs, Swift 6 language mode, complete strict-concurrency checking. Verify the selected host toolchain before making compiler-specific claims.
- Primary project: `Fonic HiFi.xcodeproj`; development scheme: `Fonic HiFi`.
- AudioKit is the only third-party dependency, pinned in `Package.resolved`. Prefer existing AudioKit and Apple framework capabilities; check relevant documentation or types before concluding that custom implementation is necessary. Do not update the pin incidentally; adding any package requires explicit approval.
- `Fonic HiFi/`: main app.
  - `Core/Audio/`: playback facade, engines, queue, session, DSP, and diagnostics.
  - `Core/AI/`: grounded on-device recommendations and model trust boundaries.
  - `Core/Intents/` and `Core/Services/`: App Intents and app services.
  - `Data/`: SwiftData models, schemas, actors, repositories, import, and search.
  - `Domain/`: entities, repository protocols, and use cases.
  - `Presentation/`: SwiftUI environment, state, screens, tokens, and reusable views.
  - `Shared/`: app-side widget contracts and App Group constants.
  - `Utils/`: logging, privacy, metrics, caches, and helpers.
- `Fonic HiFi Widget/`: WidgetKit extension and widget-side shared contracts.
- `Fonic HiFiTests/`: unit and integration tests (XCTest and Swift Testing). `Fonic HiFiUITests/`: UI smoke tests.

The project uses Xcode file-system-synchronized groups: files placed under synchronized target roots are discovered automatically. Do not edit `project.pbxproj` merely to add a source file; edit project configuration only for genuine target-membership, capability, build-setting, or package-linkage work. The nested `AGENTS.md` files are intentional documentation; do not add project membership for them. Do not create scratch or backup source files inside target directories.

## Commands and Tool Selection

Use the checked-in Makefile for lint, build, test, coverage, and run actions. Use available Xcode/MCP or device tools only for work those recipes do not cover, such as interactive UI checks, debugger/log inspection, active-IDE state, and result inspection. Confirm the actual project, scheme, destination, and live tool surface; do not initialize multiple integrations to duplicate a check.

For IDE-owned tools, verify that the intended project is open and external-agent permission is enabled when the selected integration requires it. Discover the installed native Xcode MCP/XcodeBuildMCP interface instead of assuming a function exists. Makefile-only work does not require an IDE bridge.

The Makefile uses `xcrun simctl`; the simulator UI host may be Device Hub on the selected Xcode 27 installation. An absent `Simulator.app` alone is not a broken installation. Use relevant build/device troubleshooting guidance, verify available commands, and check for other active users before stopping a process. This reference does not itself authorize installations, settings changes, or stopping another session's processes.

| Goal | Command or policy | Important behavior |
| --- | --- | --- |
| Host toolchain | `xcode-select -p`, `xcodebuild -version`, `swift --version` | Read-only; run before host-version claims. |
| Dependencies | `make check-deps` | Requires Xcode 27, an iOS 27 runtime and iPhone 17 Pro simulator, Python, SwiftLint, and SwiftFormat. |
| Lint | `make lint` | Requires SwiftLint; do not install it automatically. |
| Focused tests | `make test-focus ONLY="Fonic HiFiTests/SomeTests[/testCase]"` | Runs only the named test class or case; the preferred first lane for scoped changes. |
| Unit tests | `make test-unit` | Runs the full app unit/integration target and writes artifacts. |
| UI tests | `make test-ui` | Runs the UI target and mutates simulator/build state. |
| Full tests | `make test` | Recreates `build/Results/TestResults.xcresult`. |
| Debug build | `make build` | Compile-only unsigned simulator build; lint and tests remain explicit. |
| Release/analyze | `make build-release`, `make analyze` | Local checks for substantial or release-sensitive work. |
| Coverage | `make coverage-check` | Always runs the full test plan before enforcing thresholds. |
| Run | `make run` | Builds, boots, installs, and launches; mutates simulator state. |

`make install-deps` installs tools and requires explicit authorization. `make format` rewrites Swift sources repository-wide and requires explicit scope for that rewrite. `make clean` recursively removes the configured `BUILD_DIR`; it is not routine cleanup and requires an explicitly approved, validated target. xcbeautify is optional because the Makefile falls back to `cat`.

## Artifact Retention and Ownership

- Reuse `build/DerivedData` and `build/Results` only when no active run owns them. Record pre-existing paths and relevant evidence before a check. Never run concurrent builds/tests against shared DerivedData, results, simulator ownership, or build paths.
- For parallel work or when a canonical result must be retained, use an explicitly task-owned directory under `build/` through the Makefile's `BUILD_DIR` override. Confirm the resulting paths stay inside the repository. Test recipes replace their named result bundles, so choose a separate path before a rerun would overwrite needed evidence.
- Retain reusable build/package caches across tasks. Retain the result bundle, logs, and relevant screenshots/traces for an unresolved failure or pending handoff until that evidence is no longer needed. Summarize the outcome and exact retained paths; do not create duplicate evidence archives or unsolicited reports.
- Finishing a task does not authorize deletion. Cleanup requires explicit scope, exact validated paths or device IDs, verified ownership, and confirmation that no process or other session depends on the targets. Never delete user data, pre-existing/shared artifacts, or another session's evidence to meet a retention target.
- When storage pressure warrants pruning, report the measured footprint and propose the smallest safe targets. Prefer obsolete task-owned output over reusable caches or unresolved-failure evidence; perform only approved cleanup.
- Do not automatically delete test clones after UI/parallel tests, and never use `xcrun simctl --set testing delete all` as a routine cleanup step. If clone removal is explicitly requested, identify the specific test-owned device IDs, confirm they are idle, and remove only those devices. Regular simulators and unrelated sessions remain outside that scope.

## Subagent Ownership

When the user authorizes delegation and independent work justifies it, select suitable subagents available on the current host. No named agent, model, provider, or persistent agent configuration is required. The coordinator may implement critical-path work directly and owns the combined result. Keep tightly coupled or tiny tasks local.

- Each assignment states the goal, acceptance criteria, exact exclusive write paths, allowed/excluded actions, build-lane ownership, required checks, and expected handoff. Read-only work may run in parallel within approved scope; concurrent writers need disjoint ownership.
- One owner at a time controls the canonical build/simulator lane. Parallel checks require independent task-owned artifact paths and resource-safe execution; delegation does not waive the artifact policy.
- Review substantive delegated changes independently using the actual diff, handoff, and acceptance criteria, rather than inheriting the worker's conclusions or conversation. Use a separate review subagent when available; otherwise perform local review and disclose the limit. Return blockers as scoped corrective work.
- Dispatch no more work than the coordinator can verify. Worker PASS claims are evidence to inspect, not proof of integration. Reconcile the combined changes, apply the project Validation Policy, and report actual outcomes and remaining risks.
- If a subagent or review route is unavailable, continue work that can be completed locally. Do not install agents, change configuration, create branches/worktrees, or broaden the task merely to satisfy an orchestration pattern.
