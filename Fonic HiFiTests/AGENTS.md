# Unit and Integration Test Instructions

These instructions extend the repository root guide for `Fonic HiFiTests/`.

## Test Design

- Follow the existing XCTest or Swift Testing convention in the affected area; do not migrate frameworks during unrelated work.
- Prefer the real lightweight boundary under test: in-memory SwiftData for persistence behavior, generated valid media for audio logic, and controlled doubles for external or nondeterministic collaborators.
- Never use a text file renamed with an audio extension; deferred media cleanup can remove it and destabilize tests.
- Do not weaken production isolation to simplify a test.

## Execution

- Do not run test processes concurrently against the same DerivedData, `build/`, or result-bundle path.
- Investigate failures against the current worktree and execution order before changing assertions or production behavior.
- Report skipped, quarantined, device-only, and order-dependent coverage explicitly.
