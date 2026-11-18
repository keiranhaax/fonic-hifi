@testable import Fonic_HiFi
import Foundation
import XCTest

final class PlaybackProgressPresentationTests: XCTestCase {
    func testLoadedTrackScrubsAndStopsShortOfTheEnd() throws {
        let presentation = PlaybackProgressPresentation(
            state: .playing(currentTime: 30, duration: 240),
            trackDuration: 240,
            resumePosition: nil
        )

        XCTAssertTrue(presentation.canScrub)
        XCTAssertEqual(presentation.elapsed, 30)
        XCTAssertEqual(presentation.total, 240)
        XCTAssertEqual(presentation.progress, 0.125, accuracy: 0.0001)
        XCTAssertEqual(try XCTUnwrap(presentation.seekTarget(forProgress: 0.5)), 120, accuracy: 0.0001)
        let end = try XCTUnwrap(presentation.seekTarget(forProgress: 1))
        XCTAssertLessThan(end, 240, "Exactly the duration is rejected by the native engine")
        XCTAssertEqual(end, 240 - PlaybackProgressPresentation.endMargin, accuracy: 0.0001)
        XCTAssertEqual(try XCTUnwrap(presentation.seekTarget(forProgress: -1)), 0)
    }

    func testPausedTrackScrubs() {
        let presentation = PlaybackProgressPresentation(
            state: .paused(currentTime: 10, duration: 100),
            trackDuration: 100,
            resumePosition: nil
        )

        XCTAssertTrue(presentation.canScrub)
        XCTAssertNotNil(presentation.seekTarget(forProgress: 0.2))
    }

    func testLaunchRestoredTrackShowsItsSavedPositionAndDoesNotScrub() {
        let presentation = PlaybackProgressPresentation(
            state: .idle,
            trackDuration: 200,
            resumePosition: 50
        )

        XCTAssertFalse(presentation.canScrub)
        XCTAssertEqual(presentation.elapsed, 50, "The restored surface reads the saved position, not 0:00")
        XCTAssertEqual(presentation.total, 200)
        XCTAssertEqual(presentation.progress, 0.25, accuracy: 0.0001)
        XCTAssertNil(presentation.seekTarget(forProgress: 0.9), "A drag with nothing loaded commits nothing")
    }

    func testStoppedFailedAndLoadingSurfacesDoNotScrub() {
        let states: [PlaybackState] = [
            .stopped,
            .error(.playbackFailed(reason: "test"), lastKnownTime: 42),
            .loading(progress: 0.3),
        ]
        for state in states {
            let presentation = PlaybackProgressPresentation(state: state, trackDuration: 180, resumePosition: nil)
            XCTAssertFalse(presentation.canScrub, "\(state)")
            XCTAssertNil(presentation.seekTarget(forProgress: 0.5), "\(state)")
            XCTAssertEqual(presentation.total, 180, "\(state)")
        }
        let failed = PlaybackProgressPresentation(
            state: .error(.playbackFailed(reason: "test"), lastKnownTime: 42),
            trackDuration: 180,
            resumePosition: nil
        )
        XCTAssertEqual(failed.elapsed, 42)
    }

    func testResumePositionIsIgnoredOnceTheTrackIsLoaded() {
        let presentation = PlaybackProgressPresentation(
            state: .playing(currentTime: 5, duration: 200),
            trackDuration: 200,
            resumePosition: 50
        )

        XCTAssertEqual(presentation.elapsed, 5)
    }
}
