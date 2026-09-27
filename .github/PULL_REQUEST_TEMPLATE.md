## Summary

<!-- What does this change and why? Link the issue it addresses, e.g. "Fixes #12". -->

## Validation

<!-- Commands you ran and their outcomes. See CONTRIBUTING.md for the lanes. -->

- [ ] `make lint` passes with 0 violations
- [ ] Focused tests pass: `make test-focus ONLY="Fonic HiFiTests/..."`
- [ ] `make build` succeeds

**Tested on:** <!-- simulator model / physical device, iOS version, audio output if relevant -->

**Not verified:** <!-- anything that needs real hardware (Bluetooth, AirPlay, USB DAC, gapless) or that you couldn't check -->

## Checklist

- [ ] One logical change, with a [Conventional Commits](https://www.conventionalcommits.org/) title
- [ ] No signing, bundle ID, App Group, or team changes
- [ ] No new network requests, telemetry, or dependencies (or discussed in an issue first)
- [ ] No `print()`; logs go through `Log.logger(_:)` without paths or library metadata
- [ ] App and widget copies of shared contracts updated together (if touched)
- [ ] Screenshots attached for visible UI changes
