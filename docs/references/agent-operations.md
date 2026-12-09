# Fonic Agent Operations

Task-specific reference for the [project guide](../../AGENTS.md). Read the section the current task needs. Host and project approval boundaries govern every action. Inline paths are repository-relative unless absolute.

## Commands and Tool Selection

Use the checked-in Makefile (`make help`) for lint, build, test, coverage, and run actions. Use Xcode, MCP, or device tools only for work those recipes do not cover, such as interactive UI checks, debugger or log inspection, and result inspection. Confirm such a tool targets the actual project, scheme, and destination before relying on it.

The simulator UI host on Xcode 27 may be Device Hub; an absent `Simulator.app` alone is not a broken installation. Check for other active users before stopping a process. This reference does not authorize installations, settings changes, or stopping another session's processes.

- `make test-ui`, `make test`, and `make run` mutate simulator state.
- `make install-deps` installs tools and requires explicit authorization. `make format` rewrites Swift sources repository-wide and requires explicit scope for that rewrite. `make clean` recursively removes the configured `BUILD_DIR`; it is not routine cleanup and requires an explicitly approved, validated target.

## Artifact Retention and Ownership

- Reuse `build/DerivedData` and `build/Results` only when no active run owns them. Record pre-existing paths and relevant evidence before a check. Never run concurrent builds/tests against shared DerivedData, results, simulator ownership, or build paths.
- For parallel work or when a canonical result must be retained, use an explicitly task-owned directory under `build/` through the Makefile's `BUILD_DIR` override. Confirm the resulting paths stay inside the repository. Test recipes replace their named result bundles, so choose a separate path before a rerun would overwrite needed evidence.
- Retain reusable build/package caches across tasks. Retain the result bundle, logs, and relevant screenshots/traces for an unresolved failure or pending handoff until that evidence is no longer needed. Summarize the outcome and exact retained paths; do not create duplicate evidence archives or unsolicited reports.
- Finishing a task does not authorize deletion. Cleanup requires explicit scope, exact validated paths or device IDs, verified ownership, and confirmation that no process or other session depends on the targets. Never delete user data, pre-existing/shared artifacts, or another session's evidence to meet a retention target.
- When storage pressure warrants pruning, report the measured footprint and propose the smallest safe targets. Prefer obsolete task-owned output over reusable caches or unresolved-failure evidence; perform only approved cleanup.
- Do not automatically delete test clones after UI/parallel tests, and never use `xcrun simctl --set testing delete all` as a routine cleanup step. If clone removal is explicitly requested, identify the specific test-owned device IDs, confirm they are idle, and remove only those devices. Regular simulators and unrelated sessions remain outside that scope.

## Subagent Ownership

Delegate only when the user authorizes it. The coordinator owns the combined result.

- Each assignment states its exclusive write paths and its allowed and excluded actions; concurrent writers need disjoint paths. One owner at a time controls the canonical build/simulator lane; parallel checks need independent task-owned artifact paths.
- Worker PASS claims are evidence to inspect, not proof of integration. Review the actual diff and apply the project Validation Policy to the combined changes.
- Do not install agents, change configuration, create branches/worktrees, or broaden the task merely to satisfy an orchestration pattern.
