import XCTest
@testable import Fonic_HiFi

@MainActor
final class HomeLoadRequestGateTests: XCTestCase {
    /// P-HOM-02: appearances consume the revision they read, including a revision repeated by an observer.
    func testRepeatedRevisionEventsReloadOnceBetweenAppearances() async {
        await forAll({ rng in
            (0 ..< 30).map { _ in Int.random(in: 0 ... 3, using: &rng) }
        }) { events in
            var tracker = HomeLibraryRevisionTracker()
            var current: UInt64 = 0
            var consumed: UInt64?
            for event in events {
                if event == 0 {
                    tracker.recordLoad(at: current)
                    consumed = current
                } else {
                    if event == 1 { current += 1 }
                    let reload = tracker.shouldReload(for: current)
                    try require(reload == (consumed != nil && consumed != current), "incorrect reload at revision \(current)")
                    if reload { consumed = current }
                }
            }
        }
    }

    func testNewRequestInvalidatesOlderRequest() {
        var gate = HomeLoadRequestGate()

        let firstRequest = gate.begin()
        let secondRequest = gate.begin()

        XCTAssertFalse(gate.isCurrent(firstRequest))
        XCTAssertTrue(gate.isCurrent(secondRequest))
    }

    func testInvalidationRejectsCurrentRequest() {
        var gate = HomeLoadRequestGate()
        let request = gate.begin()

        gate.invalidate()

        XCTAssertFalse(gate.isCurrent(request))
    }

    func testNeverCompletingGreetingDoesNotBlockReadyLibraryContent() {
        var phase = HomeLoadPhase()

        phase.beginGreetingLoad()
        phase.finishLibraryLoad()

        XCTAssertEqual(phase.greeting, .loading)
        XCTAssertFalse(
            phase.blocksHomeContent,
            "Library-backed Home content must render without awaiting the model"
        )
    }

    // MARK: - Library revisions

    func testRevisionBeforeTheFirstLoadDoesNotReload() {
        var tracker = HomeLibraryRevisionTracker()

        XCTAssertFalse(
            tracker.shouldReload(for: 3),
            "The first load reads the current library, so nothing reloads before it starts"
        )
    }

    func testReplayedRevisionOfTheLoadedLibraryDoesNotReload() {
        var tracker = HomeLibraryRevisionTracker()
        tracker.recordLoad(at: 4)

        XCTAssertFalse(tracker.shouldReload(for: 4))
    }

    func testImportFinishingWhileHomeIsVisibleReloadsOnce() {
        var tracker = HomeLibraryRevisionTracker()
        tracker.recordLoad(at: 0)

        XCTAssertTrue(
            tracker.shouldReload(for: 1),
            "An import from the empty state must replace the welcome screen without leaving the tab"
        )
        XCTAssertFalse(tracker.shouldReload(for: 1))
        XCTAssertTrue(tracker.shouldReload(for: 2))
    }

    func testAppearanceReloadRecordsWhatItReadSoNoSecondReloadFollows() {
        var tracker = HomeLibraryRevisionTracker()
        tracker.recordLoad(at: 0)
        XCTAssertTrue(tracker.shouldReload(for: 1), "A revision while Home is hidden still reloads it")

        tracker.recordLoad(at: 1)
        XCTAssertFalse(tracker.shouldReload(for: 1))
    }

    func testUnavailableGreetingFallbackCanFinishIndependently() {
        var phase = HomeLoadPhase()

        phase.finishLibraryLoad()
        phase.beginGreetingLoad()
        phase.finishGreetingLoad()

        XCTAssertEqual(phase.library, .ready)
        XCTAssertEqual(phase.greeting, .ready)
        XCTAssertFalse(phase.blocksHomeContent)
    }
}
