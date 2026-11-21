@testable import Fonic_HiFi
import Foundation
import SwiftData
import XCTest

/// Now Playing reads lyrics, catalog fields and the favorite by track ID
/// because the facade publishes a reduced display copy of the playing track.
@MainActor
final class NowPlayingTrackDetailsTests: XCTestCase {
    private func makeContainer() throws -> ModelContainer {
        let schema = Schema(versionedSchema: SchemaV3.self)
        let configuration = ModelConfiguration(
            schema: schema,
            isStoredInMemoryOnly: true,
            allowsSave: true,
            cloudKitDatabase: .none
        )
        return try ModelContainer(for: schema, configurations: [configuration])
    }

    private func insertTrack(
        in container: ModelContainer,
        lyrics: String? = nil,
        isFavorite: Bool = false
    ) throws -> Track {
        let track = Track(
            url: URL(fileURLWithPath: "/tmp/now-playing-details.flac"),
            title: "Sung",
            artist: "Artist",
            album: "Album",
            audioFormat: "FLAC",
            duration: 200,
            sampleRate: 96_000,
            bitDepth: 24,
            isLossless: true
        )
        track.lyrics = lyrics
        track.isFavorite = isFavorite
        track.genre = "Jazz"
        track.year = 2019
        track.bitrate = 2_304
        track.fileSize = 50_000_000
        container.mainContext.insert(track)
        try container.mainContext.save()
        return track
    }

    func testPlayingTrackLyricsAndCatalogFieldsComeFromTheLibrary() async throws {
        let container = try makeContainer()
        let stored = try insertTrack(in: container, lyrics: "Verse one\nVerse two", isFavorite: true)
        // What the facade publishes for a started track.
        let displayCopy = PlayableTrackSnapshot(track: stored).makeDisplayTrack()
        XCTAssertNil(displayCopy.lyrics, "Precondition: the display copy carries no lyrics")
        XCTAssertNil(displayCopy.genre)

        let details = try await NowPlayingTrackDetails.load(
            trackID: displayCopy.id,
            from: SwiftDataLibraryRepository(container: container)
        )

        XCTAssertEqual(details.trackID, stored.id)
        XCTAssertEqual(details.lyrics, "Verse one\nVerse two")
        XCTAssertEqual(details.isFavorite, true)
        XCTAssertEqual(details.track?.genre, "Jazz")
        XCTAssertEqual(details.track?.year, 2019)
        XCTAssertEqual(details.track?.bitrate, 2_304)
        XCTAssertEqual(details.track?.fileSize, 50_000_000)
    }

    func testTrackTheLibraryDoesNotStoreLeavesTheDisplayCopyAsTheSource() async throws {
        let container = try makeContainer()

        let details = try await NowPlayingTrackDetails.load(
            trackID: UUID(),
            from: SwiftDataLibraryRepository(container: container)
        )

        XCTAssertNil(details.track)
        XCTAssertNil(details.lyrics)
        XCTAssertNil(details.isFavorite, "No stored value, so the heart keeps the display copy's state")
    }

    func testStaleHeartDoesNotRemoveAFavoriteSavedEarlier() async throws {
        let container = try makeContainer()
        let stored = try insertTrack(in: container)
        let repository = SwiftDataLibraryRepository(container: container)
        let actor = TrackDataActor(modelContainer: container)
        // Favorited, then skipped away; the queue entry still says "not a favorite".
        let favorited = try await actor.setFavorite(trackUUID: stored.id, isFavorite: true)
        XCTAssertTrue(favorited)
        let staleHeart = false

        var queuedUpdates: [Bool] = []
        var libraryChanges = 0
        let persisted = try await NowPlayingFavoriteUpdate.set(
            !staleHeart,
            save: { try await actor.setFavorite(trackUUID: stored.id, isFavorite: $0) },
            updateQueuedEntries: { queuedUpdates.append($0) },
            libraryDidChange: { libraryChanges += 1 }
        )

        XCTAssertTrue(persisted)
        let reread = try await repository.track(id: stored.id)
        XCTAssertEqual(reread?.isFavorite, true, "The tap must not remove the favorite")
        XCTAssertEqual(queuedUpdates, [true], "Queued entries must learn the stored value")
        XCTAssertEqual(libraryChanges, 1, "Home and Library favorites must hear about the change")
    }

    func testRemovingAFavoriteSavesAndUpdatesTheQueue() async throws {
        let container = try makeContainer()
        let stored = try insertTrack(in: container, isFavorite: true)
        let repository = SwiftDataLibraryRepository(container: container)
        let actor = TrackDataActor(modelContainer: container)

        var queuedUpdates: [Bool] = []
        var libraryChanges = 0
        let persisted = try await NowPlayingFavoriteUpdate.set(
            false,
            save: { try await actor.setFavorite(trackUUID: stored.id, isFavorite: $0) },
            updateQueuedEntries: { queuedUpdates.append($0) },
            libraryDidChange: { libraryChanges += 1 }
        )

        XCTAssertFalse(persisted)
        let reread = try await repository.track(id: stored.id)
        XCTAssertEqual(reread?.isFavorite, false)
        XCTAssertEqual(queuedUpdates, [false])
        XCTAssertEqual(libraryChanges, 1)
    }

    func testFailedChangeIsThrownAndLeavesTheQueueAlone() async throws {
        let container = try makeContainer()
        let actor = TrackDataActor(modelContainer: container)
        let unknownTrack = UUID()
        var queuedUpdates: [Bool] = []
        var libraryChanges = 0

        do {
            _ = try await NowPlayingFavoriteUpdate.set(
                true,
                save: { try await actor.setFavorite(trackUUID: unknownTrack, isFavorite: $0) },
                updateQueuedEntries: { queuedUpdates.append($0) },
                libraryDidChange: { libraryChanges += 1 }
            )
            XCTFail("A favorite change for a track the library does not store must fail")
        } catch {
            XCTAssertFalse(error is CancellationError)
        }
        XCTAssertTrue(queuedUpdates.isEmpty)
        XCTAssertEqual(libraryChanges, 0)
    }
}
