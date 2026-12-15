# Fonic HiFi UI and playback handoff

## Changes

- Continue Listening tracks the last reported playback position independently of listening time. The app keeps up to 50 local positions and matches each to the track and session start. Older history without a matching position stays visible with “From start”. No store migration is required.
- Search and genre row playback use the entire matching collection. Row selections preserve shuffle. Explicit Play starts in order. The player disables Next when there is no successor, retaining the current position.
- Static playlists open the editor from Search and Library. The track picker explains library order. Related albums share a navigation stack and returning to an earlier album unwinds that stack.
- The player has a compact landscape layout, direct album and artist links, a working header drag, a deferred seek for the same loading entry, and visible feedback for invalid loops, speed and sleep timer state. Recovery and playback messages leave navigation accessible.
- Library, artwork, queue, EQ, diagnostics and Settings received layout, accessibility and feedback changes. File Manager drops filtered-out selections. Metadata review confirms rejection and removal. Existing optional providers are disclosed before reactivation. No new network behavior was introduced.
- The window content is constructed on the main actor. The window closure returns that value without reading actor state. Debug accessibility previews also reach presented screens.

## Verification

Xcode 27.3, iPhone 18 Pro simulator, iOS 27.2. The commands below use standard Makefile targets. Run simulator tests serially under the local simulator lock where applicable. Pick a fresh results directory for each invocation to retain earlier evidence.

```sh
make lint
# Done linting! Found 0 violations, 0 serious in 431 files.

make test-focus ONLY="Fonic HiFiUITests/SearchPaginationUITests" SIMULATOR_OS=27.2 SIMULATOR_NAME="iPhone 18 Pro"
# Focused tests: 2 total, 2 passed, 0 failed, 0 skipped
make test-focus ONLY="Fonic HiFiUITests/CollectionDetailUITests" SIMULATOR_OS=27.2 SIMULATOR_NAME="iPhone 18 Pro"
# Focused tests: 7 total, 7 passed, 0 failed, 0 skipped

make coverage-check SIMULATOR_OS=27.2 SIMULATOR_NAME="iPhone 18 Pro"
# 1706 passed, 0 failed, 0 skipped, including 72 UI tests
# Overall: 79.51% (109546/137776)
# Fonic HiFi.app: 82.63% (51672/62531)
# Coverage thresholds satisfied

make build SIMULATOR_OS=27.2 SIMULATOR_NAME="iPhone 18 Pro"
# Build Succeeded
make build-release SIMULATOR_OS=27.2 SIMULATOR_NAME="iPhone 18 Pro"
# Build Succeeded
make test-unit SIMULATOR_OS=27.2 SIMULATOR_NAME="iPhone 18 Pro"
# Unit tests: 1634 total, 1634 passed, 0 failed, 0 skipped
git diff --check
# No output, exit 0
```

The full plan preceded the final status-bar appearance, speed label, localization and Debug large-text preview adjustments. Both builds, lint and the unit target passed on the final source. Seven focused UI cases passed after the presentation changes, covering the player in both orientations, queue, album, Home, audio settings, playback controls and appearance variants. The entire coverage plan was not repeated after those adjustments.

The runs used `BUILD_DIR=build/astra-fix` and distinct `RESULTS_DIR` paths under `build/astra-fix/Results/`. See `plan/TestResults.xcresult`, `plan/screens/`, `final-unit/UnitTestResults.xcresult`, `final-debug/`, `final-release/` and the focused results in `axplayer/`, `axqueue/`, `variants/`, `axalbum/`, `axhome/`, `axsettings/` and `menu/`. The coverage summary is in `build/astra-fix/Coverage/coverage-summary.txt`.

Argent checks included resuming a 22-second position, navigation from the player, playlist editing from Search, filtering an active file selection, landscape transport and background/return/pause. In landscape the volume row can still require scrolling. At accessibility sizes the player scrolls to keep text readable.

## Remaining verification

- **UNVERIFIED on hardware.** Repeat the background/return/pause sequence with and without an A–B loop, including on iOS 27.3. The intermittent crash did not recur on the 27.2 simulator. A single successful pass cannot establish that it is eliminated.
- **UNVERIFIED on hardware.** Check haptic feel, VoiceOver, system Dynamic Type, Reduce Transparency, Reduce Motion, status-bar contrast over busy covers, and transition smoothness. Exercise interruptions, Bluetooth, AirPlay, USB DAC, gapless transitions and output fidelity.
- **UNVERIFIED with live providers.** The offline paths were checked. Review consent and provider responses with authorized test data before live verification.
- No changes to signing, capabilities, dependency pins or hosted CI. Git operations, device installation and distribution remain with the owner.
