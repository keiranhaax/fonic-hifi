@testable import Fonic_HiFi
import Foundation
import SwiftData
import XCTest

@MainActor
final class PlaylistMutationTests: XCTestCase {
    func testPopulatedDraftReopensWithExactDisplayOrderAndMembership() async throws {
        let url = try makeStoreURL()
        let saved: PlaylistMutationSnapshot
        let order: [UUID]
        do {
            let container = try makeContainer(at: url)
            let tracks = ["First", "Second", "Third"].map { makeTrack(title: $0) }
            for track in tracks { container.mainContext.insert(track) }
            try container.mainContext.save()
            let actor = TrackDataActor(modelContainer: container)
            order = [tracks[2].id, tracks[0].id, tracks[1].id]
            saved = try await actor.createPopulatedPlaylist(
                name: "  Night  ",
                description: "  After dark  ",
                entries: order.map { PlaylistDraftEntry(id: $0, origin: .picked) }
            )
            XCTAssertEqual(saved.tracks.map(\.id), order)
            XCTAssertFalse(saved.isSmart)
            XCTAssertEqual(saved.name, "Night")
            XCTAssertEqual(saved.playlistDescription, "After dark")
        }
        let reopened = try makeContainer(at: url)
        let actor = TrackDataActor(modelContainer: reopened)
        let snapshot = try await actor.playlistSnapshot(playlistID: saved.id)
        XCTAssertEqual(snapshot, saved)
        let playlists = try reopened.mainContext.fetch(FetchDescriptor<Playlist>())
        XCTAssertEqual(playlists.count, 1)
        let playlist = try XCTUnwrap(playlists.first)
        XCTAssertEqual(playlist.trackIds, order)
        XCTAssertEqual(Set(playlist.tracks.map(\.id)), Set(order))
        XCTAssertTrue(playlist.tracks.allSatisfy { $0.playlists.map(\.id) == [saved.id] })
    }

    func testUnavailablePickBlocksSaveButHandReAddSucceedsAndUndoRestoresCheck() async throws {
        let container = try makeInMemoryContainer()
        let track = makeTrack(title: "Pick")
        container.mainContext.insert(track)
        try container.mainContext.save()
        let actor = TrackDataActor(modelContainer: container)
        let pool = try await actor.playlistCandidates(for: PlaylistRequest(.init()))
        let picked = try pool.select().tracks.map { PlaylistDraftEntry(id: $0.id, origin: .picked) }
        track.unavailableCheckCount = 1
        try container.mainContext.save()
        await assertRejected(actor, entries: picked, expected: .pickedTrackUnavailable(track.id))
        XCTAssertEqual(try container.mainContext.fetchCount(FetchDescriptor<Playlist>()), 0)

        let manual = [PlaylistDraftEntry(id: track.id, origin: .manual)]
        let saved = try await actor.createPopulatedPlaylist(name: "Manual", description: "  ", entries: manual)
        XCTAssertEqual(saved.tracks.map(\.id), [track.id])
        XCTAssertNil(saved.playlistDescription)
        await assertRejected(actor, entries: picked, expected: .pickedTrackUnavailable(track.id))
        XCTAssertEqual(try ModelContext(container).fetchCount(FetchDescriptor<Playlist>()), 1)
    }

    func testValidationAndRecoveryModeNeverInsertPartialDrafts() async throws {
        let container = try makeInMemoryContainer()
        let actor = TrackDataActor(modelContainer: container)
        let readOnly = TrackDataActor(modelContainer: container, mutationPolicy: .readOnly)
        let kept = makeTrack(title: "Kept")
        let lost = makeTrack(title: "Lost")
        container.mainContext.insert(kept)
        container.mainContext.insert(lost)
        try container.mainContext.save()
        let picked = PlaylistDraftEntry(id: kept.id, origin: .picked)
        let manual = PlaylistDraftEntry(id: lost.id, origin: .manual)
        container.mainContext.delete(lost)
        try container.mainContext.save()
        await assertRejected(readOnly, entries: [picked], expected: .readOnly)
        await assertRejected(actor, entries: [picked], name: "  ", expected: .emptyName)
        await assertRejected(actor, entries: [], expected: .emptyTracks)
        await assertRejected(actor, entries: [picked, manual], expected: .missingTrack(manual.id))
        await assertRejected(actor, entries: [picked, .init(id: picked.id, origin: .manual)], expected: .duplicateTrack(picked.id))
        let context = ModelContext(container)
        XCTAssertTrue(try context.fetch(FetchDescriptor<Playlist>()).isEmpty)
        XCTAssertTrue(try context.fetch(FetchDescriptor<Track>()).allSatisfy { $0.playlists.isEmpty })
    }

    func testRejectedStoreWriteLeavesNoPlaylistOrInverse() async throws {
        let url = try makeStoreURL()
        let entry: PlaylistDraftEntry
        do {
            let container = try makeContainer(at: url)
            let track = makeTrack(title: "Survivor")
            container.mainContext.insert(track)
            try container.mainContext.save()
            entry = PlaylistDraftEntry(id: track.id, origin: .picked)
        }
        do {
            // Normal actor permissions, but the store itself rejects the write.
            let container = try makeContainer(at: url, allowsSave: false)
            let actor = TrackDataActor(modelContainer: container)
            await assertRejected(actor, entries: [entry], expected: .writeFailed)
        }
        let reopened = try makeContainer(at: url)
        let context = reopened.mainContext
        XCTAssertTrue(try context.fetch(FetchDescriptor<Playlist>()).isEmpty)
        let track = try XCTUnwrap(context.fetch(FetchDescriptor<Track>()).first)
        XCTAssertEqual(track.id, entry.id)
        XCTAssertTrue(track.playlists.isEmpty)
    }

    private func assertRejected(
        _ actor: TrackDataActor,
        entries: [PlaylistDraftEntry],
        name: String = "Draft",
        expected: PlaylistDraftSaveError,
        file: StaticString = #filePath,
        line: UInt = #line
    ) async {
        do {
            _ = try await actor.createPopulatedPlaylist(name: name, description: nil, entries: entries)
            XCTFail("Unexpected playlist creation", file: file, line: line)
        } catch {
            XCTAssertEqual(error, expected, file: file, line: line)
        }
    }

    func testCreateAddReorderAndRemoveSurviveStoreRelaunch() async throws {
        let storeURL = try makeStoreURL()
        let firstTrackID: UUID
        let secondTrackID: UUID
        let thirdTrackID: UUID
        let playlistID: UUID

        do {
            let container = try makeContainer(at: storeURL)
            let context = container.mainContext
            let firstTrack = makeTrack(title: "First")
            let secondTrack = makeTrack(title: "Second")
            let thirdTrack = makeTrack(title: "Third")
            context.insert(firstTrack)
            context.insert(secondTrack)
            context.insert(thirdTrack)
            try context.save()

            firstTrackID = firstTrack.id
            secondTrackID = secondTrack.id
            thirdTrackID = thirdTrack.id

            let actor = TrackDataActor(modelContainer: container)
            let created = try await actor.createPlaylist(
                name: "  Road Trip  ",
                description: "  Driving music  ",
                isSmart: false
            )
            playlistID = created.id

            let added = try await actor.addTracks(
                trackIDs: [firstTrackID, secondTrackID, thirdTrackID, firstTrackID],
                toPlaylist: playlistID
            )
            XCTAssertEqual(
                added.playlist.tracks.map(\.id),
                [firstTrackID, secondTrackID, thirdTrackID]
            )

            let reordered = try await actor.movePlaylistTracks(
                playlistID: playlistID,
                fromOffsets: [2],
                toOffset: 0
            )
            XCTAssertEqual(
                reordered.playlist.tracks.map(\.id),
                [thirdTrackID, firstTrackID, secondTrackID]
            )

            let removed = try await actor.removeTracks(
                trackIDs: [firstTrackID],
                fromPlaylist: playlistID
            )
            XCTAssertEqual(
                removed.playlist.tracks.map(\.id),
                [thirdTrackID, secondTrackID]
            )
        }

        do {
            let relaunchedContainer = try makeContainer(at: storeURL)
            let relaunchedActor = TrackDataActor(modelContainer: relaunchedContainer)
            let state = try await relaunchedActor.playlistEditorState(playlistID: playlistID)

            XCTAssertEqual(state.playlist.name, "Road Trip")
            XCTAssertEqual(state.playlist.playlistDescription, "Driving music")
            XCTAssertEqual(
                state.playlist.tracks.map(\.id),
                [thirdTrackID, secondTrackID]
            )

            let context = relaunchedContainer.mainContext
            let tracks = try context.fetch(FetchDescriptor<Track>())
            let playlists = try context.fetch(FetchDescriptor<Playlist>())
            let playlist = try XCTUnwrap(playlists.first)

            XCTAssertEqual(tracks.count, 3, "Playlist mutations must never delete library tracks")
            XCTAssertEqual(Set(playlist.tracks.map(\.id)), [secondTrackID, thirdTrackID])
            XCTAssertEqual(playlist.trackIds, [thirdTrackID, secondTrackID])
            XCTAssertTrue(
                tracks.first(where: { $0.id == firstTrackID })?.playlists.isEmpty == true,
                "Removing membership must nullify the inverse without deleting the track"
            )

            context.delete(playlist)
            try context.save()
            XCTAssertEqual(
                try context.fetchCount(FetchDescriptor<Track>()),
                3,
                "Deleting a playlist must nullify membership rather than cascade-delete tracks"
            )
        }
    }

    func testSmartPlaylistRejectsManualTrackMutations() async throws {
        let container = try makeInMemoryContainer()
        let track = makeTrack(title: "Managed")
        container.mainContext.insert(track)
        try container.mainContext.save()

        let actor = TrackDataActor(modelContainer: container)
        let playlist = try await actor.createPlaylist(
            name: "Smart",
            description: nil,
            isSmart: true
        )

        do {
            _ = try await actor.addTracks(
                trackIDs: [track.id],
                toPlaylist: playlist.id
            )
            XCTFail("A smart playlist must reject manual membership changes")
        } catch {
            XCTAssertEqual(error as? PlaylistMutationError, .smartPlaylistIsReadOnly)
        }

        let state = try await actor.playlistEditorState(playlistID: playlist.id)
        XCTAssertTrue(state.playlist.tracks.isEmpty)
    }

    func testReadOnlyPolicyRejectsPlaylistCreationBeforeSaving() async throws {
        let container = try makeInMemoryContainer()
        let actor = TrackDataActor(modelContainer: container, mutationPolicy: .readOnly)

        do {
            _ = try await actor.createPlaylist(
                name: "Read-only playlist",
                description: nil,
                isSmart: false
            )
            XCTFail("Read-only actors must reject playlist creation before inserting a model")
        } catch {
            XCTAssertEqual(error as? DataMutationError, .readOnly)
        }

        XCTAssertEqual(try container.mainContext.fetchCount(FetchDescriptor<Playlist>()), 0)
    }

    func testAddTracksValidatesAllIDsBeforeChangingPlaylist() async throws {
        let container = try makeInMemoryContainer()
        let track = makeTrack(title: "Available")
        container.mainContext.insert(track)
        try container.mainContext.save()

        let actor = TrackDataActor(modelContainer: container)
        let playlist = try await actor.createPlaylist(
            name: "Atomic",
            description: nil,
            isSmart: false
        )
        let missingID = UUID()

        do {
            _ = try await actor.addTracks(
                trackIDs: [track.id, missingID],
                toPlaylist: playlist.id
            )
            XCTFail("A missing track must reject the complete mutation")
        } catch {
            XCTAssertEqual(error as? PlaylistMutationError, .trackNotFound(missingID))
        }

        let state = try await actor.playlistEditorState(playlistID: playlist.id)
        XCTAssertTrue(state.playlist.tracks.isEmpty)
    }

    func testMutationsReturnThePlaylistAndThePickerListLoadsSeparately() async throws {
        let container = try makeInMemoryContainer()
        let banana = makeTrack(title: "Banana")
        let apple = makeTrack(title: "Apple")
        let cherry = makeTrack(title: "Cherry")
        [banana, apple, cherry].forEach(container.mainContext.insert)
        try container.mainContext.save()
        let actor = TrackDataActor(modelContainer: container)
        let playlist = try await actor.createPlaylist(name: "Fruit", description: nil, isSmart: false)

        let added = try await actor.addTracks([banana.id, apple.id], toPlaylist: playlist.id)
        let removed = try await actor.removeTracks([banana.id], fromPlaylist: playlist.id)
        let snapshot = try await actor.playlistSnapshot(playlistID: playlist.id)
        let pickerTracks = try await actor.playlistCandidateTracks()

        XCTAssertEqual(added.tracks.map(\.id), [banana.id, apple.id])
        XCTAssertEqual(removed.tracks.map(\.id), [apple.id])
        XCTAssertEqual(snapshot, removed)
        XCTAssertEqual(pickerTracks.map(\.title), ["Apple", "Banana", "Cherry"])
        XCTAssertEqual(try container.mainContext.fetchCount(FetchDescriptor<Track>()), 3)
    }

    func testMoveByTrackIDStaysCorrectWhenARowWasRemovedFirst() async throws {
        let container = try makeInMemoryContainer()
        let tracks = ["A", "B", "C", "D"].map(makeTrack(title:))
        tracks.forEach(container.mainContext.insert)
        try container.mainContext.save()
        let ids = tracks.map(\.id)
        let actor = TrackDataActor(modelContainer: container)
        let playlist = try await actor.createPlaylist(name: "Order", description: nil, isSmart: false)
        _ = try await actor.addTracks(ids, toPlaylist: playlist.id)

        // The user drags D above B while a removal of A is still saving. By
        // offset that would be "row 3 to row 1", which no longer exists.
        _ = try await actor.removeTracks([ids[0]], fromPlaylist: playlist.id)
        let moved = try await actor.moveTracks([ids[3]], inPlaylist: playlist.id, before: ids[1])
        XCTAssertEqual(moved.tracks.map(\.id), [ids[3], ids[1], ids[2]])

        let toEnd = try await actor.moveTracks([ids[3]], inPlaylist: playlist.id, before: nil)
        XCTAssertEqual(toEnd.tracks.map(\.id), [ids[1], ids[2], ids[3]])

        let ontoItself = try await actor.moveTracks([ids[2]], inPlaylist: playlist.id, before: ids[2])
        XCTAssertEqual(ontoItself.tracks.map(\.id), [ids[1], ids[2], ids[3]])

        do {
            _ = try await actor.moveTracks([ids[0]], inPlaylist: playlist.id, before: ids[1])
            XCTFail("Moving a track that left the playlist must be rejected")
        } catch {
            XCTAssertEqual(error as? PlaylistMutationError, .invalidMove)
        }
        do {
            _ = try await actor.moveTracks([ids[1]], inPlaylist: playlist.id, before: ids[0])
            XCTFail("An anchor that left the playlist must be rejected")
        } catch {
            XCTAssertEqual(error as? PlaylistMutationError, .invalidMove)
        }
        let stored = try await actor.playlistSnapshot(playlistID: playlist.id)
        XCTAssertEqual(stored.tracks.map(\.id), [ids[1], ids[2], ids[3]])
    }

    func testViewModelUsesMutationResultWithoutSecondRefresh() async {
        let playlistID = UUID()
        let firstTrack = makeTrackSnapshot(title: "First")
        let secondTrack = makeTrackSnapshot(title: "Second")
        let initialState = makeEditorState(
            playlistID: playlistID,
            playlistTracks: [firstTrack],
            libraryTracks: [firstTrack, secondTrack]
        )
        let updatedState = makeEditorState(
            playlistID: playlistID,
            playlistTracks: [firstTrack, secondTrack],
            libraryTracks: [firstTrack, secondTrack]
        )
        let store = PlaylistMutationStoreSpy(
            initialState: initialState,
            mutationState: updatedState
        )
        let viewModel = PlaylistEditorViewModel(playlistID: playlistID, store: store)

        await viewModel.load()
        let didAdd = await viewModel.addTracks([secondTrack.id])

        XCTAssertTrue(didAdd)
        XCTAssertEqual(viewModel.playlist, updatedState.playlist)
        let counts = await store.callCounts()
        XCTAssertEqual(counts.loads, 1)
        XCTAssertEqual(counts.adds, 1)
    }

    private func makeStoreURL() throws -> URL {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("PlaylistMutationTests", isDirectory: true)
            .appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)

        addTeardownBlock {
            try? FileManager.default.removeItem(at: directory)
        }

        return directory.appendingPathComponent("Library.store")
    }

    private func makeContainer(at storeURL: URL, allowsSave: Bool = true) throws -> ModelContainer {
        let schema = Schema(versionedSchema: SchemaV3.self)
        let configuration = ModelConfiguration(
            "PlaylistMutationFixture",
            schema: schema,
            url: storeURL,
            allowsSave: allowsSave,
            cloudKitDatabase: .none
        )
        return try ModelContainer(
            for: schema,
            migrationPlan: FonicHiFiMigrationPlan.self,
            configurations: [configuration]
        )
    }

    private func makeInMemoryContainer() throws -> ModelContainer {
        let schema = Schema(versionedSchema: SchemaV3.self)
        let configuration = ModelConfiguration(
            "PlaylistMutationFixture",
            schema: schema,
            isStoredInMemoryOnly: true,
            cloudKitDatabase: .none
        )
        return try ModelContainer(
            for: schema,
            migrationPlan: FonicHiFiMigrationPlan.self,
            configurations: [configuration]
        )
    }

    private func makeTrack(title: String) -> Track {
        Track(
            url: FileManager.default.temporaryDirectory
                .appendingPathComponent("\(UUID().uuidString).flac"),
            title: title,
            artist: "Fixture Artist",
            album: "Fixture Album",
            audioFormat: "FLAC",
            duration: 180
        )
    }

    func testSmartPlaylistTrackIDsApplyRulesSortAndLimit() async throws {
        let container = try makeInMemoryContainer()
        let context = container.mainContext
        let topMatch = makeTrack(title: "Top Match")
        topMatch.genre = "Rock"
        topMatch.isFavorite = true
        topMatch.playCount = 9
        let secondMatch = makeTrack(title: "Second Match")
        secondMatch.genre = "Rock"
        secondMatch.isFavorite = true
        secondMatch.playCount = 4
        let lowerMatch = makeTrack(title: "Lower Match")
        lowerMatch.genre = "Rock"
        lowerMatch.isFavorite = true
        lowerMatch.playCount = 1
        let rejected = makeTrack(title: "Rejected")
        rejected.genre = "Rock"
        rejected.isFavorite = false

        let playlist = Playlist(name: "Favorites", type: .smart)
        playlist.smartFilters = [
            SmartPlaylistRule(field: .genre, operator: .equals, value: "Rock"),
            SmartPlaylistRule(field: .isFavorite, operator: .isTrue, value: "true"),
        ]
        playlist.sortOrder = .playCount
        playlist.maxTracks = 2

        for model in [topMatch, secondMatch, lowerMatch, rejected] {
            context.insert(model)
        }
        context.insert(playlist)
        try context.save()

        let actor = TrackDataActor(modelContainer: container)
        let ids = try await actor.smartPlaylistTrackIDs(playlistID: playlist.id)

        XCTAssertEqual(ids, [topMatch.id, secondMatch.id])
    }
}

private actor PlaylistMutationStoreSpy: PlaylistMutationStore {
    private let initialState: PlaylistEditorState
    private let mutationState: PlaylistEditorState
    private var loadCount = 0
    private var addCount = 0

    init(initialState: PlaylistEditorState, mutationState: PlaylistEditorState) {
        self.initialState = initialState
        self.mutationState = mutationState
    }

    func createPlaylist(
        name _: String,
        description _: String?,
        isSmart _: Bool
    ) async throws -> PlaylistMutationSnapshot {
        initialState.playlist
    }

    func playlistEditorState(playlistID _: UUID) async throws -> PlaylistEditorState {
        loadCount += 1
        return initialState
    }

    func renamePlaylist(playlistID _: UUID, to _: String) async throws -> PlaylistMutationSnapshot {
        mutationState.playlist
    }

    func deletePlaylist(playlistID _: UUID) async throws {}

    func playlistSnapshot(playlistID _: UUID) async throws -> PlaylistMutationSnapshot {
        loadCount += 1
        return initialState.playlist
    }

    func playlistCandidateTracks() async throws -> [PlaylistTrackSnapshot] {
        initialState.libraryTracks
    }

    func addTracks(_: [UUID], toPlaylist _: UUID) async throws -> PlaylistMutationSnapshot {
        addCount += 1
        return mutationState.playlist
    }

    func removeTracks(_: [UUID], fromPlaylist _: UUID) async throws -> PlaylistMutationSnapshot {
        mutationState.playlist
    }

    func moveTracks(_: [UUID], inPlaylist _: UUID, before _: UUID?) async throws -> PlaylistMutationSnapshot {
        mutationState.playlist
    }

    func addTracks(
        trackIDs _: [UUID],
        toPlaylist _: UUID
    ) async throws -> PlaylistEditorState {
        addCount += 1
        return mutationState
    }

    func removeTracks(
        trackIDs _: [UUID],
        fromPlaylist _: UUID
    ) async throws -> PlaylistEditorState {
        mutationState
    }

    func movePlaylistTracks(
        playlistID _: UUID,
        fromOffsets _: [Int],
        toOffset _: Int
    ) async throws -> PlaylistEditorState {
        mutationState
    }

    func callCounts() -> (loads: Int, adds: Int) {
        (loadCount, addCount)
    }
}

private func makeTrackSnapshot(title: String) -> PlaylistTrackSnapshot {
    PlaylistTrackSnapshot(
        id: UUID(),
        title: title,
        artist: "Fixture Artist",
        album: "Fixture Album",
        duration: 180
    )
}

private func makeEditorState(
    playlistID: UUID,
    playlistTracks: [PlaylistTrackSnapshot],
    libraryTracks: [PlaylistTrackSnapshot]
) -> PlaylistEditorState {
    PlaylistEditorState(
        playlist: PlaylistMutationSnapshot(
            id: playlistID,
            name: "Fixture Playlist",
            playlistDescription: nil,
            isSmart: false,
            tracks: playlistTracks
        ),
        libraryTracks: libraryTracks
    )
}
