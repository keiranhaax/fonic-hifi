@testable import Fonic_HiFi
import Foundation
import XCTest

final class PlaybackProgressPresentationTests: XCTestCase {
    func testReleaseWhileLoadingWaitsForTheLoadInsteadOfDropping() throws {
        let loading = PlaybackProgressPresentation(state: .loading(progress: 0.3), trackDuration: 180, resumePosition: nil)

        XCTAssertNil(loading.seekTarget(forProgress: 0.5), "The load is not interrupted")
        XCTAssertEqual(try XCTUnwrap(loading.deferredSeekTarget(forProgress: 0.5)), 90, accuracy: 0.0001)
        let end = try XCTUnwrap(loading.deferredSeekTarget(forProgress: 1))
        XCTAssertEqual(end, 180 - PlaybackProgressPresentation.endMargin, accuracy: 0.0001)
    }

    func testDeferredSeekOnlyAppliesWhileATrackLoads() {
        let playing = PlaybackProgressPresentation(
            state: .playing(currentTime: 10, duration: 100),
            trackDuration: 100,
            resumePosition: nil
        )
        let idle = PlaybackProgressPresentation(state: .idle, trackDuration: 100, resumePosition: 20)

        XCTAssertNil(playing.deferredSeekTarget(forProgress: 0.5), "A loaded track seeks at once")
        XCTAssertNil(idle.deferredSeekTarget(forProgress: 0.5), "Nothing is loading, so nothing waits")
    }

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

    func testInvalidTimesAreSafeToDisplayAndDoNotEnableSeeking() {
        for invalid in [Double.nan, .infinity, -.infinity, -1, .greatestFiniteMagnitude, Double(Int.max)] {
            let invalidTrack = PlaybackProgressPresentation(
                state: .playing(currentTime: invalid, duration: invalid),
                trackDuration: invalid, resumePosition: nil
            )
            XCTAssertEqual(invalidTrack.total, 0)
            XCTAssertEqual(invalidTrack.elapsed, 0)
            XCTAssertFalse(invalidTrack.canScrub)
            XCTAssertNil(invalidTrack.seekTarget(forProgress: 0.5))
            XCTAssertEqual(LocalizedFormatters.playbackClock(invalid), "0:00")
        }
        XCTAssertEqual(LocalizedFormatters.playbackClock(125.99), "2:05")
        XCTAssertEqual(LocalizedFormatters.playbackClock(3600), "60:00")
    }

    func testLoadingTrackKeepsTheBarButDoesNotSeekUntilLoaded() {
        let loading = PlaybackProgressPresentation(state: .loading(progress: 0.3), trackDuration: 180, resumePosition: nil)

        XCTAssertTrue(loading.canScrub, "The bar must not dim on every track load")
        XCTAssertNil(loading.seekTarget(forProgress: 0.5), "A release while loading must not interrupt the load")
    }

    func testSeekingTrackScrubsAndSeeks() {
        let seeking = PlaybackProgressPresentation(
            state: .seeking(targetTime: 60, currentTime: 30),
            trackDuration: 180,
            resumePosition: nil
        )

        XCTAssertTrue(seeking.canScrub)
        XCTAssertEqual(seeking.seekTarget(forProgress: 0.5), 90)
    }

    func testSeekingTrackShowsWhereTheSeekLands() {
        let forward = PlaybackProgressPresentation(
            state: .seeking(targetTime: 120, currentTime: 30),
            trackDuration: 240,
            resumePosition: nil
        )

        XCTAssertEqual(forward.elapsed, 120, "A released scrub must not show the position it is leaving")
        XCTAssertEqual(forward.total, 240)
        XCTAssertEqual(forward.progress, 0.5, accuracy: 0.0001)

        let backward = PlaybackProgressPresentation(
            state: .seeking(targetTime: 12, currentTime: 200),
            trackDuration: 240,
            resumePosition: 50
        )

        XCTAssertEqual(backward.elapsed, 12)
        XCTAssertEqual(backward.progress, 0.05, accuracy: 0.0001)
    }

    func testSeekWithoutAUsableTargetKeepsTheEnginePosition() {
        let seeking = PlaybackProgressPresentation(
            state: .seeking(targetTime: .nan, currentTime: 30),
            trackDuration: 240,
            resumePosition: nil
        )

        XCTAssertEqual(seeking.elapsed, 30)
        XCTAssertEqual(seeking.progress, 0.125, accuracy: 0.0001)
    }

    func testStoppedAndFailedSurfacesDoNotScrub() {
        let states: [PlaybackState] = [
            .idle,
            .stopped,
            .error(.playbackFailed(reason: "test"), lastKnownTime: 42),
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
