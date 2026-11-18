@testable import Fonic_HiFi
import Foundation
import XCTest

/// Covers the widget's reading of a playback snapshot. The model is compiled into
/// both targets from the mirrored contract, so these tests exercise the code the
/// widget extension runs.
final class WidgetPlaybackProgressTests: XCTestCase {
    private let snapshotDate = Date(timeIntervalSince1970: 1_000_000)

    func testPlayingSnapshotProjectsPositionToTheEntryDate() throws {
        let state = playingState(currentTime: 60, duration: 240)
        let entryDate = snapshotDate.addingTimeInterval(30)

        let progress = WidgetPlaybackProgress(state: state, trackDuration: 240, at: entryDate)

        XCTAssertTrue(progress.isPlaying)
        XCTAssertEqual(progress.elapsed, 90, accuracy: 0.001)
        let interval = try XCTUnwrap(progress.liveInterval)
        XCTAssertEqual(interval.lowerBound.timeIntervalSince(snapshotDate), -60, accuracy: 0.001)
        XCTAssertEqual(interval.upperBound.timeIntervalSince(snapshotDate), 180, accuracy: 0.001)
        let projectedEnd = try XCTUnwrap(progress.projectedEnd)
        XCTAssertEqual(projectedEnd.timeIntervalSince(snapshotDate), 180, accuracy: 0.001)
    }

    func testPlayingEntryHandsOverToAnEndedEntryShortlyAfterTheProjectedTrackEnd() throws {
        let state = playingState(currentTime: 60, duration: 240)
        let progress = WidgetPlaybackProgress(state: state, trackDuration: 240, at: snapshotDate)

        let endDate = try XCTUnwrap(progress.playbackEndDate)
        XCTAssertEqual(
            endDate.timeIntervalSince(snapshotDate),
            180 + WidgetPlaybackProgress.trackEndSettleDelay,
            accuracy: 0.001
        )

        let justBefore = WidgetPlaybackProgress(
            state: state,
            trackDuration: 240,
            at: endDate.addingTimeInterval(-0.5)
        )
        XCTAssertTrue(justBefore.isPlaying)

        // Without a newer snapshot the app has stopped reporting (it was
        // terminated or crashed), so the entry must not keep a pause control.
        let ended = WidgetPlaybackProgress(state: state, trackDuration: 240, at: endDate)
        XCTAssertFalse(ended.isPlaying)
        XCTAssertEqual(ended.elapsed, 240, accuracy: 0.001)
        XCTAssertEqual(ended.fraction, 1, accuracy: 0.0001)
        XCTAssertNil(ended.liveInterval)
        XCTAssertNil(ended.projectedEnd)
        XCTAssertNil(ended.playbackEndDate)
        XCTAssertNil(ended.fallbackReloadDate(after: endDate))
    }

    func testFallbackReloadOfAnUnchangedSnapshotStaysEnded() throws {
        let state = playingState(currentTime: 200, duration: 240)
        let progress = WidgetPlaybackProgress(state: state, trackDuration: 240, at: snapshotDate)

        let reloadDate = try XCTUnwrap(progress.fallbackReloadDate(after: snapshotDate))
        XCTAssertEqual(
            reloadDate.timeIntervalSince(snapshotDate),
            WidgetPlaybackProgress.minimumReloadDelay + 10,
            accuracy: 0.001
        )

        // Re-reading the same snapshot after its track has ended must not turn
        // the entry back into a playing one until the snapshot goes stale.
        let reread = WidgetPlaybackProgress(state: state, trackDuration: 240, at: reloadDate)
        XCTAssertFalse(reread.isPlaying)
        XCTAssertEqual(reread.elapsed, 240, accuracy: 0.001)
        XCTAssertNil(reread.playbackEndDate)
        XCTAssertNil(reread.fallbackReloadDate(after: reloadDate))
    }

    func testEntryInsideTheSettleWindowKeepsPlayingAndReloadsOnce() throws {
        let state = playingState(currentTime: 238, duration: 240)
        let entryDate = snapshotDate.addingTimeInterval(5)

        let progress = WidgetPlaybackProgress(state: state, trackDuration: 240, at: entryDate)

        XCTAssertTrue(progress.isPlaying)
        XCTAssertEqual(progress.elapsed, 240, accuracy: 0.001)
        XCTAssertNil(progress.liveInterval)
        let endDate = try XCTUnwrap(progress.playbackEndDate)
        XCTAssertEqual(
            endDate.timeIntervalSince(snapshotDate),
            2 + WidgetPlaybackProgress.trackEndSettleDelay,
            accuracy: 0.001
        )
        let reloadDate = try XCTUnwrap(progress.fallbackReloadDate(after: entryDate))
        XCTAssertEqual(
            reloadDate.timeIntervalSince(entryDate),
            WidgetPlaybackProgress.minimumReloadDelay,
            accuracy: 0.001
        )
    }

    func testLongTrackReloadIsCappedAtTheLiveTimelineSpan() throws {
        let state = playingState(currentTime: 0, duration: 3_600)
        let progress = WidgetPlaybackProgress(state: state, trackDuration: 3_600, at: snapshotDate)

        let reloadDate = try XCTUnwrap(progress.fallbackReloadDate(after: snapshotDate))
        XCTAssertEqual(
            reloadDate.timeIntervalSince(snapshotDate),
            WidgetPlaybackProgress.maximumLiveTimelineSpan,
            accuracy: 0.001
        )
        let endDate = try XCTUnwrap(progress.playbackEndDate)
        XCTAssertEqual(
            endDate.timeIntervalSince(snapshotDate),
            3_600 + WidgetPlaybackProgress.trackEndSettleDelay,
            accuracy: 0.001
        )
    }

    func testStaleSnapshotIsNotPlayingAndKeepsTheLastKnownPosition() {
        let state = playingState(currentTime: 60, duration: 600)
        let entryDate = snapshotDate.addingTimeInterval(WidgetPlaybackProgress.staleSnapshotAge + 1)

        let progress = WidgetPlaybackProgress(state: state, trackDuration: 600, at: entryDate)

        XCTAssertFalse(progress.isPlaying)
        XCTAssertEqual(progress.elapsed, 60, accuracy: 0.001)
        XCTAssertNil(progress.liveInterval)
        XCTAssertNil(progress.playbackEndDate)
        XCTAssertNil(progress.fallbackReloadDate(after: entryDate))
    }

    func testPausedSnapshotNeedsNoFollowUpEntryOrReload() {
        let state = WidgetPlaybackState(
            isPlaying: false,
            currentTime: 75,
            duration: 240,
            shuffleEnabled: false,
            repeatMode: "none",
            hasNext: true,
            hasPrevious: true,
            timestamp: snapshotDate,
            playbackRate: 0
        )
        let entryDate = snapshotDate.addingTimeInterval(120)

        let progress = WidgetPlaybackProgress(state: state, trackDuration: 240, at: entryDate)

        XCTAssertFalse(progress.isPlaying)
        XCTAssertEqual(progress.elapsed, 75, accuracy: 0.001)
        XCTAssertNil(progress.playbackEndDate)
        XCTAssertNil(progress.fallbackReloadDate(after: entryDate))
    }

    func testMissingStateDurationFallsBackToTheTrackDuration() {
        let state = playingState(currentTime: 30, duration: 0)

        let progress = WidgetPlaybackProgress(state: state, trackDuration: 120, at: snapshotDate)

        XCTAssertEqual(progress.duration, 120, accuracy: 0.001)
        XCTAssertEqual(progress.fraction, 0.25, accuracy: 0.0001)
        XCTAssertNotNil(progress.playbackEndDate)
    }

    func testNormalSpeedBarAndLabelsShareOneInterval() {
        let state = playingState(currentTime: 60, duration: 240)

        let progress = WidgetPlaybackProgress(state: state, trackDuration: 240, at: snapshotDate)

        XCTAssertNotNil(progress.liveInterval)
        XCTAssertEqual(progress.progressInterval, progress.liveInterval)
    }

    func testHalfSpeedBarFillsAtThePlaybackRateWhileLabelsStayStatic() throws {
        let state = playingState(currentTime: 60, duration: 240, rate: 0.5)
        let entryDate = snapshotDate.addingTimeInterval(20)

        let progress = WidgetPlaybackProgress(state: state, trackDuration: 240, at: entryDate)

        XCTAssertTrue(progress.isPlaying)
        XCTAssertEqual(progress.elapsed, 70, accuracy: 0.001)
        XCTAssertNil(progress.liveInterval, "Timer text would count wall-clock seconds as track seconds")
        let interval = try XCTUnwrap(progress.progressInterval)
        let span = interval.upperBound.timeIntervalSince(interval.lowerBound)
        XCTAssertEqual(span, 480, accuracy: 0.001)
        // The system draws (now - start) / span, which must equal elapsed / duration.
        XCTAssertEqual(entryDate.timeIntervalSince(interval.lowerBound) / span, 70.0 / 240.0, accuracy: 0.0001)
        let projectedEnd = try XCTUnwrap(progress.projectedEnd)
        XCTAssertEqual(interval.upperBound.timeIntervalSince(projectedEnd), 0, accuracy: 0.001)
    }

    func testDoubleSpeedBarReachesTheEndAtTheProjectedTrackEnd() throws {
        let state = playingState(currentTime: 60, duration: 240, rate: 2)

        let progress = WidgetPlaybackProgress(state: state, trackDuration: 240, at: snapshotDate)

        let interval = try XCTUnwrap(progress.progressInterval)
        XCTAssertEqual(interval.lowerBound.timeIntervalSince(snapshotDate), -30, accuracy: 0.001)
        XCTAssertEqual(interval.upperBound.timeIntervalSince(snapshotDate), 90, accuracy: 0.001)
        XCTAssertNil(progress.liveInterval)
        let endDate = try XCTUnwrap(progress.playbackEndDate)
        XCTAssertEqual(
            endDate.timeIntervalSince(snapshotDate),
            90 + WidgetPlaybackProgress.trackEndSettleDelay,
            accuracy: 0.001
        )
    }

    func testPausedSnapshotHasNoMovingBar() {
        let state = WidgetPlaybackState(
            isPlaying: false,
            currentTime: 75,
            duration: 240,
            shuffleEnabled: false,
            repeatMode: "none",
            hasNext: true,
            hasPrevious: true,
            timestamp: snapshotDate,
            playbackRate: 0
        )

        let progress = WidgetPlaybackProgress(state: state, trackDuration: 240, at: snapshotDate)

        XCTAssertNil(progress.progressInterval)
        XCTAssertNil(progress.liveInterval)
    }

    // MARK: - Helpers

    private func playingState(
        currentTime: TimeInterval,
        duration: TimeInterval,
        rate: Float = 1
    ) -> WidgetPlaybackState {
        WidgetPlaybackState(
            isPlaying: true,
            currentTime: currentTime,
            duration: duration,
            shuffleEnabled: false,
            repeatMode: "none",
            hasNext: true,
            hasPrevious: true,
            timestamp: snapshotDate,
            playbackRate: rate
        )
    }
}
