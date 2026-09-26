@testable import Fonic_HiFi
import Foundation
import SwiftData
import XCTest

@MainActor
final class LibraryAddToPlaylistTests: XCTestCase {
    func testAddingThroughThePlaylistStoreRecordsOneSuccess() async throws {
        let container = try makeInMemoryContainer()
        let track = makeTrack(title: "Signal")
        container.mainContext.insert(track)
        try container.mainContext.save()
        let store = TrackDataActor(modelContainer: container)
        let playlist = try await store.createPlaylist(name: "Road Trip", description: nil, isSmart: false)
        let model = AddToPlaylistModel()

        let added = await model.add([track.id], toPlaylist: playlist.id, using: store)

        XCTAssertTrue(added)
        XCTAssertEqual(model.addedPlaylistIDs, [playlist.id])
        XCTAssertEqual(model.completedAdditions, 1)
        XCTAssertNil(model.pendingPlaylistID)
        XCTAssertNil(model.failure)
        let state = try await store.playlistEditorState(playlistID: playlist.id)
        XCTAssertEqual(state.playlist.tracks.map(\.id), [track.id])
    }

    func testReadOnlyLibraryReportsTheStoreFailure() async throws {
        let container = try makeInMemoryContainer()
        let track = makeTrack(title: "Signal")
        let playlist = Playlist(name: "Road Trip")
        container.mainContext.insert(track)
        container.mainContext.insert(playlist)
        try container.mainContext.save()
        let store = TrackDataActor(modelContainer: container, mutationPolicy: .readOnly)
        let model = AddToPlaylistModel()

        let added = await model.add([track.id], toPlaylist: playlist.id, using: store)

        XCTAssertFalse(added)
        XCTAssertEqual(model.failure?.message, DataMutationError.readOnly.errorDescription)
        XCTAssertTrue(model.addedPlaylistIDs.isEmpty)
        XCTAssertEqual(model.completedAdditions, 0)
        XCTAssertNil(model.pendingPlaylistID)
    }

    func testSmartPlaylistRejectsManualAdditions() async throws {
        let container = try makeInMemoryContainer()
        let track = makeTrack(title: "Signal")
        let playlist = Playlist(name: "Favorites", type: .smart)
        container.mainContext.insert(track)
        container.mainContext.insert(playlist)
        try container.mainContext.save()
        let model = AddToPlaylistModel()

        let added = await model.add(
            [track.id],
            toPlaylist: playlist.id,
            using: TrackDataActor(modelContainer: container)
        )

        XCTAssertFalse(added)
        XCTAssertEqual(model.failure?.message, PlaylistMutationError.smartPlaylistIsReadOnly.errorDescription)
    }

    func testMissingStoreReportsUnavailableStorage() async {
        let model = AddToPlaylistModel()

        let added = await model.add([UUID()], toPlaylist: UUID(), using: nil)

        XCTAssertFalse(added)
        XCTAssertEqual(model.failure?.message, "Playlist storage is unavailable.")
    }

    func testEmptyRequestChangesNothing() async {
        let model = AddToPlaylistModel()

        let added = await model.add([], toPlaylist: UUID(), using: nil)

        XCTAssertFalse(added)
        XCTAssertNil(model.failure)
        XCTAssertEqual(model.completedAdditions, 0)
    }

    private func makeInMemoryContainer() throws -> ModelContainer {
        let schema = Schema(versionedSchema: SchemaV3.self)
        let configuration = ModelConfiguration(
            schema: schema,
            isStoredInMemoryOnly: true,
            allowsSave: true,
            cloudKitDatabase: .none
        )
        return try ModelContainer(for: schema, configurations: [configuration])
    }

    private func makeTrack(title: String) -> Track {
        Track(
            url: URL(fileURLWithPath: "/fixture/\(UUID().uuidString).flac"),
            title: title,
            artist: "Fixture Artist",
            album: "Fixture Album",
            audioFormat: "FLAC",
            duration: 180
        )
    }
}
