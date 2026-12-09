# UI Test Instructions

These instructions extend the repository root guide for `Fonic HiFiUITests/`.

## Harness and Assertions

- Keep launch state deterministic and isolate tests from personal library data, credentials, network services, and prior simulator state.
- Exercise user-visible behavior through stable accessibility labels and identifiers. Do not couple tests to incidental view hierarchy or coordinates when semantic access is available.
- Prefer condition-based expectations over fixed sleeps; preserve useful failure screenshots and diagnostics.
- Add or change accessibility identifiers only when they improve a durable user or testing contract, not as a cosmetic workaround.

## Execution and Evidence

- Do not run UI tests concurrently against the same simulator, DerivedData, `build/`, or result-bundle path.
