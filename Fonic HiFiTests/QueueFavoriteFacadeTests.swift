@testable import Fonic_HiFi
import Foundation
import XCTest

/// The Now Playing favorite toggle updates queued entries through the facade.
@MainActor
final class QueueFavoriteFacadeTests: XCTestCase {
    func testFacadeUpdatesEveryQueuedEntryOfTheTrack() async throws {
        let suiteName = "QueueFavoriteFacadeTests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }
        let queueManager = AudioQueueManager(queueStateSuiteName: suiteName)
        let facade = AudioEngineFacade(
            sessionManager: AudioSessionManager(notificationCenter: NotificationCenter()),
            queueManager: queueManager,
            playbackSettingsStore: AudioPlaybackSettingsStore(suiteName: suiteName),
            runtimeMonitoringEnabled: false
        )
        let favorite = makeTrack(title: "Favorite")
        let other = makeTrack(title: "Other")
        facade.enqueue([favorite, other, favorite])

        facade.updateQueuedFavorite(true, forTrackID: favorite.id)

        XCTAssertEqual(queueManager.tracks.map(\.isFavorite), [true, false, true])
        facade.updateQueuedFavorite(false, forTrackID: favorite.id)
        XCTAssertEqual(queueManager.tracks.map(\.isFavorite), [false, false, false])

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
            duration: 180
        )
    }
}
