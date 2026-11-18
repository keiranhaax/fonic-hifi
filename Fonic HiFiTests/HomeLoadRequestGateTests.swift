import XCTest
@testable import Fonic_HiFi

@MainActor
final class HomeLoadRequestGateTests: XCTestCase {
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
            tracker.shouldReload(for: 3, isVisible: true),
            "The first load reads the current library, so nothing reloads before it starts"
        )
    }

    func testReplayedRevisionOfTheLoadedLibraryDoesNotReload() {
        var tracker = HomeLibraryRevisionTracker()
        tracker.recordLoad(at: 4)

        XCTAssertFalse(tracker.shouldReload(for: 4, isVisible: true))
    }

    func testImportFinishingWhileHomeIsVisibleReloadsOnce() {
        var tracker = HomeLibraryRevisionTracker()
        tracker.recordLoad(at: 0)

        XCTAssertTrue(
            tracker.shouldReload(for: 1, isVisible: true),
            "An import from the empty state must replace the welcome screen without leaving the tab"
        )
        XCTAssertFalse(tracker.shouldReload(for: 1, isVisible: true))
        XCTAssertTrue(tracker.shouldReload(for: 2, isVisible: true))
    }

    func testRevisionWhileHomeIsHiddenWaitsForTheNextAppearance() {
        var tracker = HomeLibraryRevisionTracker()
        tracker.recordLoad(at: 0)

        XCTAssertFalse(tracker.shouldReload(for: 1, isVisible: false))
        XCTAssertEqual(tracker.loadedRevision, 0)

        // The appearance reload records what it read; no second reload follows.
        tracker.recordLoad(at: 1)
        XCTAssertFalse(tracker.shouldReload(for: 1, isVisible: true))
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
