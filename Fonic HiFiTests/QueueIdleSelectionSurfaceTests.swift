@testable import Fonic_HiFi
import Foundation
import XCTest

/// Add to Queue or Play Next with nothing playing shows the queued
/// selection on the playback surface, paused, without starting audio.
@MainActor
final class QueueIdleSelectionSurfaceTests: XCTestCase {
    func testQueueingWithNothingPlayingShowsThePausedSelection() async throws {
        let suiteName = "QueueIdleSelectionSurfaceTests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }
        let stateManager = PlaybackStateManager()
        let queueManager = AudioQueueManager(queueStateSuiteName: suiteName)
        let facade = AudioEngineFacade(
            sessionManager: AudioSessionManager(notificationCenter: NotificationCenter()),
            stateManager: stateManager,
            queueManager: queueManager,
            playbackSettingsStore: AudioPlaybackSettingsStore(suiteName: suiteName),
            runtimeMonitoringEnabled: false
        )
        let first = makeTrack(title: "First")
        let second = makeTrack(title: "Second")

        facade.enqueue([first, second])

        XCTAssertEqual(queueManager.currentTrack?.id, first.id)
        XCTAssertEqual(facade.currentTrack?.id, first.id)
        XCTAssertTrue(facade.showMiniPlayer)
        XCTAssertFalse(stateManager.currentState.isPlaying)
        XCTAssertFalse(facade.isPlaying)

        // Once something is on the surface, queueing leaves it alone.
        let third = makeTrack(title: "Third")
        facade.enqueueNext(third)
        XCTAssertEqual(facade.currentTrack?.id, first.id)
        XCTAssertEqual(queueManager.tracks.map(\.id), [first.id, third.id, second.id])

        await facade.shutdown()
        await queueManager.clearSavedState()
    }

    private func makeTrack(title: String) -> Track {
        Track(
            url: FileManager.default.temporaryDirectory
                .appendingPathComponent(UUID().uuidString)
                .appendingPathExtension("flac"),
            title: title,
            artist: "Artist",
            album: "Album",
            audioFormat: "FLAC",
            duration: 180,
            sampleRate: 96_000,
            bitDepth: 24,
            isLossless: true
        )
    }
}
