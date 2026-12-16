@testable import Fonic_HiFi
import Foundation
import SwiftData
import XCTest

/// P-PLS-01: playlist creation, rename, delete, membership, reorder, and library invalidation
/// invariants over generated mutation sequences and error paths.
final class PlaylistPropertyTests: XCTestCase {
    // MARK: - P-PLS-01 State Machine

    private enum PlaylistMutationOp: CustomStringConvertible {
        case addTracks([Int])
        case removeTracks([Int])
        case moveTracks(fromOffsets: [Int], toOffset: Int)
        case rename(String)
        case addUnknownTrack
        case invalidMoveAnchor
        case deletePlaylist

        var description: String {
            switch self {
            case let .addTracks(indices): "add(\(indices))"
            case let .removeTracks(indices): "remove(\(indices))"
            case let .moveTracks(from, to): "move(\(from)->\(to))"
            case let .rename(name): "rename(\(name.debugDescription))"
            case .addUnknownTrack: "addUnknown"
            case .invalidMoveAnchor: "invalidMoveAnchor"
            case .deletePlaylist: "delete"
            }
        }
    }

    private struct PlaylistSequenceCase: CustomStringConvertible {
        let trackCount: Int
        let initialName: String
        let initialDescription: String?
        let operations: [PlaylistMutationOp]
        let deleteAtEnd: Bool

        var description: String {
            "tracks=\(trackCount) name=\(initialName.debugDescription) ops=\(operations) deleteEnd=\(deleteAtEnd)"
        }
    }

    /// P-PLS-01 (actor & DataManager model): every generated sequence of playlist mutations
    /// matches the ordered-set reference model, keeps scalar `trackIds` and relationship
    /// `tracks` consistent across fresh `ModelContext` refetches, never deletes library
    /// `Track` rows, and advances `DataManager.libraryRevision` on successful renames/deletes
    /// while leaving revision and stored state untouched on rejected operations.
    @MainActor
    func testPlaylistMutationSequencesPreserveMembershipOrderAndLibraryTracks() async throws {
        let schema = Schema(versionedSchema: SchemaV5.self)
        let rates = PropertyHitRates(
            ["add", "remove", "move", "renameValid", "renameBlank", "unknownTrack", "invalidMove", "delete"],
            minimumShare: 0.15
        )
        await forAll(cases: 48, { rng -> PlaylistSequenceCase in
            let trackCount = Int.random(in: 3 ... 7, using: &rng)
            let namePool = ["Road Trip", "  Late Night  ", "Hi-Res Mix", "\tStudio Cuts\n"]
            let descPool: [String?] = [nil, "", "   ", "  Lossless picks  "]
            let opCount = Int.random(in: 5 ... 9, using: &rng)
            var ops: [PlaylistMutationOp] = []
            for _ in 0 ..< opCount {
                switch Int.random(in: 0 ... 6, using: &rng) {
                case 0:
                    let count = Int.random(in: 1 ... 3, using: &rng)
                    let picks = (0 ..< count).map { _ in Int.random(in: 0 ..< trackCount, using: &rng) }
                    ops.append(.addTracks(picks))
                case 1:
                    let count = Int.random(in: 1 ... 2, using: &rng)
                    let picks = (0 ..< count).map { _ in Int.random(in: 0 ..< trackCount, using: &rng) }
                    ops.append(.removeTracks(picks))
                case 2:
                    let fromCount = Int.random(in: 1 ... 2, using: &rng)
                    let from = (0 ..< fromCount).map { _ in Int.random(in: 0 ..< trackCount, using: &rng) }
                    let to = Int.random(in: 0 ... trackCount, using: &rng)
                    ops.append(.moveTracks(fromOffsets: from, toOffset: to))
                case 3:
                    let renamed = ["  Renamed \(Int.random(in: 1 ... 99, using: &rng))  ", "Favorites II", "   ", ""].pick(using: &rng)
                    ops.append(.rename(renamed))
                case 4:
                    ops.append(.addUnknownTrack)
                case 5:
                    ops.append(.invalidMoveAnchor)
                default:
                    let picks = [Int.random(in: 0 ..< trackCount, using: &rng)]
                    ops.append(.addTracks(picks))
                }
            }
            return PlaylistSequenceCase(
                trackCount: trackCount,
                initialName: namePool.pick(using: &rng),
                initialDescription: descPool.pick(using: &rng),
                operations: ops,
                deleteAtEnd: Bool.random(using: &rng)
            )
        }) { input in
            rates.beginCase()
            let container = try ModelContainer(for: schema, configurations: [ModelConfiguration(isStoredInMemoryOnly: true)])

            // Seed library tracks before opening DataManager / TrackDataActor.
            let seedContext = ModelContext(container)
            var libraryTrackIDs: [UUID] = []
            for index in 0 ..< input.trackCount {
                let track = Track(
                    url: URL(filePath: "/playlist-prop/\(UUID().uuidString)-\(index).flac"),
                    title: String(format: "Track %02d", index),
                    artist: "Artist \(index % 3)",
                    album: "Album",
                    audioFormat: "FLAC",
                    duration: Double(120 + index * 10)
                )
                seedContext.insert(track)
                libraryTrackIDs.append(track.id)
            }
            try seedContext.save()

            let dataManager = DataManager(container: container, isFallback: false)
            let actor = dataManager.trackDataActor

            let created = try await actor.createPlaylist(
                name: input.initialName,
                description: input.initialDescription,
                isSmart: false
            )
            let playlistID = created.id
            var expectedName = input.initialName.trimmingCharacters(in: .whitespacesAndNewlines)
            let trimmedDesc = input.initialDescription?.trimmingCharacters(in: .whitespacesAndNewlines)
            let expectedDesc: String? = (trimmedDesc?.isEmpty == false) ? trimmedDesc : nil
            var expectedOrder: [UUID] = []
            var expectedRevision = dataManager.libraryRevision

            try require(created.name == expectedName, "initial playlist name not trimmed")
            try require(created.playlistDescription == expectedDesc, "initial playlist description mismatch")
            try require(created.tracks.isEmpty, "newly created playlist not empty")

            for op in input.operations {
                switch op {
                case let .addTracks(indices):
                    rates.hit("add")
                    let ids = indices.map { libraryTrackIDs[$0] }
                    let snapshot = try await actor.addTracks(ids, toPlaylist: playlistID)
                    for id in ids where !expectedOrder.contains(id) {
                        expectedOrder.append(id)
                    }
                    try require(snapshot.tracks.map(\.id) == expectedOrder, "addTracks order mismatch")

                case let .removeTracks(indices):
                    rates.hit("remove")
                    let ids = indices.map { libraryTrackIDs[$0] }
                    let snapshot = try await actor.removeTracks(ids, fromPlaylist: playlistID)
                    let idSet = Set(ids)
                    expectedOrder.removeAll(where: idSet.contains)
                    try require(snapshot.tracks.map(\.id) == expectedOrder, "removeTracks order mismatch")

                case let .moveTracks(rawFrom, rawTo):
                    guard !expectedOrder.isEmpty else { continue }
                    rates.hit("move")
                    let validOffsets = IndexSet(rawFrom.map { $0 % expectedOrder.count })
                    let boundedTo = min(rawTo, expectedOrder.count)
                    let movingIDs = validOffsets.sorted().map { expectedOrder[$0] }
                    let anchor = PlaylistEditorViewModel.moveAnchor(
                        movingOffsets: validOffsets,
                        toOffset: boundedTo,
                        in: expectedOrder
                    )
                    let snapshot = try await actor.moveTracks(movingIDs, inPlaylist: playlistID, before: anchor)
                    expectedOrder.move(fromOffsets: validOffsets, toOffset: boundedTo)
                    try require(snapshot.tracks.map(\.id) == expectedOrder, "moveTracks order mismatch")

                case let .rename(rawName):
                    let trimmed = rawName.trimmingCharacters(in: .whitespacesAndNewlines)
                    if trimmed.isEmpty {
                        rates.hit("renameBlank")
                        do {
                            _ = try await dataManager.renamePlaylist(id: playlistID, to: rawName)
                            throw PropertyViolation(description: "blank rename succeeded")
                        } catch let error as PlaylistMutationError {
                            try require(error == .emptyName, "unexpected blank rename error \(error)")
                        }
                        try require(
                            dataManager.libraryRevision == expectedRevision,
                            "rejected blank rename bumped libraryRevision"
                        )
                    } else {
                        rates.hit("renameValid")
                        let snapshot = try await dataManager.renamePlaylist(id: playlistID, to: rawName)
                        expectedName = trimmed
                        expectedRevision &+= 1
                        try require(snapshot.name == expectedName, "renamed playlist name mismatch")
                        try require(snapshot.tracks.map(\.id) == expectedOrder, "rename altered playlist tracks")
                        try require(
                            dataManager.libraryRevision == expectedRevision,
                            "valid rename did not advance libraryRevision"
                        )
                    }

                case .addUnknownTrack:
                    rates.hit("unknownTrack")
                    let missingID = UUID()
                    do {
                        _ = try await actor.addTracks([missingID], toPlaylist: playlistID)
                        throw PropertyViolation(description: "addTracks accepted unknown track ID")
                    } catch let error as PlaylistMutationError {
                        try require(error == .trackNotFound(missingID), "unexpected unknown-track error \(error)")
                    }
                    let after = try await actor.playlistSnapshot(playlistID: playlistID)
                    try require(after.tracks.map(\.id) == expectedOrder, "failed addTracks mutated playlist")

                case .invalidMoveAnchor:
                    guard let existing = expectedOrder.first else { continue }
                    rates.hit("invalidMove")
                    do {
                        _ = try await actor.moveTracks([existing], inPlaylist: playlistID, before: UUID())
                        throw PropertyViolation(description: "moveTracks accepted unknown anchor ID")
                    } catch let error as PlaylistMutationError {
                        try require(error == .invalidMove, "unexpected invalid-anchor error \(error)")
                    }
                    let after = try await actor.playlistSnapshot(playlistID: playlistID)
                    try require(after.tracks.map(\.id) == expectedOrder, "failed moveTracks mutated playlist")

                case .deletePlaylist:
                    break
                }
            }

            if input.deleteAtEnd {
                rates.hit("delete")
                try await dataManager.deletePlaylist(id: playlistID)
                expectedRevision &+= 1
                try require(
                    dataManager.libraryRevision == expectedRevision,
                    "deletePlaylist did not advance libraryRevision"
                )
                do {
                    _ = try await actor.playlistSnapshot(playlistID: playlistID)
                    throw PropertyViolation(description: "deleted playlist still resolvable")
                } catch let error as PlaylistMutationError {
                    try require(error == .playlistNotFound(playlistID), "unexpected post-delete error \(error)")
                }
                // Deleting again must fail and leave revision untouched.
                do {
                    try await dataManager.deletePlaylist(id: playlistID)
                    throw PropertyViolation(description: "second deletePlaylist succeeded")
                } catch let error as PlaylistMutationError {
                    try require(error == .playlistNotFound(playlistID), "unexpected second-delete error \(error)")
                }
                try require(
                    dataManager.libraryRevision == expectedRevision,
                    "failed deletePlaylist bumped libraryRevision"
                )
            } else {
                // Fresh-context verification of persisted playlist scalar + relationship state.
                let verifyContext = ModelContext(container)
                let playlists = try verifyContext.fetch(FetchDescriptor<Playlist>())
                try require(playlists.count == 1, "expected 1 persisted playlist, got \(playlists.count)")
                let stored = try XCTUnwrap(playlists.first)
                try require(stored.name == expectedName, "persisted playlist name mismatch")
                try require(stored.playlistDescription == expectedDesc, "persisted description mismatch")
                try require(stored.trackIds == expectedOrder, "persisted scalar trackIds mismatch")
                try require(Set(stored.tracks.map(\.id)) == Set(expectedOrder), "persisted relationship tracks mismatch")
            }

            // Library tracks are NEVER deleted by any playlist mutation (including playlist delete).
            let trackCheckContext = ModelContext(container)
            let remainingTracks = try trackCheckContext.fetch(FetchDescriptor<Track>())
            try require(
                Set(remainingTracks.map(\.id)) == Set(libraryTrackIDs),
                "playlist mutation deleted or altered library Track records"
            )
        }
        rates.assertReached()
    }

    // MARK: - P-PLS-01 Editor ViewModel, AddToPlaylistModel, and Failure Invariants

    private enum EditorRejectionMode: String {
        case normalSuccess
        case readOnlyStore
        case smartPlaylist
        case externallyDeleted
    }

    private struct EditorFlowCase: CustomStringConvertible {
        let mode: EditorRejectionMode
        let trackCount: Int
        let initialMemberCount: Int
        let moveFrom: Int
        let moveTo: Int

        var description: String {
            "mode=\(mode.rawValue) tracks=\(trackCount) members=\(initialMemberCount) move=\(moveFrom)->\(moveTo)"
        }
    }

    /// P-PLS-01 (view models + invalidation + error rollback): `PlaylistEditorViewModel` and
    /// `AddToPlaylistModel` invalidate `DataManager.libraryRevision` once per saved mutation,
    /// keep `availableTracks` disjoint from playlist members, never invalidate on rejected
    /// mutations (read-only, smart playlist, or externally deleted playlist), and roll back
    /// optimistic move order when a move save fails.
    @MainActor
    func testPlaylistEditorAndAddSheetInvalidationAndRollbackInvariants() async throws {
        let schema = Schema(versionedSchema: SchemaV5.self)
        let rates = PropertyHitRates(
            ["normalSuccess", "readOnlyStore", "smartPlaylist", "externallyDeleted"],
            minimumShare: 0.15
        )
        let modes: [EditorRejectionMode] = [.normalSuccess, .readOnlyStore, .smartPlaylist, .externallyDeleted]
        await forAll(cases: 64, { rng -> EditorFlowCase in
            let mode = modes.pick(using: &rng)
            let trackCount = Int.random(in: 4 ... 6, using: &rng)
            let initialMemberCount = Int.random(in: 2 ... (trackCount - 1), using: &rng)
            let moveFrom = Int.random(in: 0 ..< initialMemberCount, using: &rng)
            let moveTo = Int.random(in: 0 ... initialMemberCount, using: &rng)
            return EditorFlowCase(
                mode: mode,
                trackCount: trackCount,
                initialMemberCount: initialMemberCount,
                moveFrom: moveFrom,
                moveTo: moveTo
            )
        }) { input in
            rates.beginCase()
            rates.hit(input.mode.rawValue)

            let container = try ModelContainer(for: schema, configurations: [ModelConfiguration(isStoredInMemoryOnly: true)])
            let seedContext = ModelContext(container)
            var trackIDs: [UUID] = []
            for index in 0 ..< input.trackCount {
                let track = Track(
                    url: URL(filePath: "/playlist-vm/\(UUID().uuidString)-\(index).flac"),
                    title: String(format: "Song %02d", index),
                    artist: "Artist",
                    album: "Album",
                    audioFormat: "FLAC",
                    duration: 180
                )
                seedContext.insert(track)
                trackIDs.append(track.id)
            }
            let initialMembers = Array(trackIDs.prefix(input.initialMemberCount))
            let extraTrackID = trackIDs[input.initialMemberCount]

            let playlist = Playlist(
                name: "Test Playlist",
                type: input.mode == .smartPlaylist ? .smart : .static
            )
            if input.mode != .smartPlaylist {
                playlist.trackIds = initialMembers
                let seededTracks = try seedContext.fetch(FetchDescriptor<Track>())
                let byID = Dictionary(uniqueKeysWithValues: seededTracks.map { ($0.id, $0) })
                playlist.tracks = initialMembers.compactMap { byID[$0] }
            }
            seedContext.insert(playlist)
            try seedContext.save()
            let playlistID = playlist.id

            let policy: DataMutationPolicy = input.mode == .readOnlyStore ? .readOnly : .normal
            let dataManager = DataManager(container: container, isFallback: policy == .readOnly, mutationPolicy: policy)
            let viewModel = PlaylistEditorViewModel(playlistID: playlistID, store: dataManager.trackDataActor)
            viewModel.onSavedChange = {
                dataManager.invalidateLibrary()
            }
            await viewModel.load()
            await viewModel.loadCandidates()
            try require(viewModel.playlist != nil, "viewModel failed to load initial playlist")

            let startRevision = dataManager.libraryRevision
            let startSavedChanges = viewModel.savedChangeCount
            let sheetModel = AddToPlaylistModel()

            switch input.mode {
            case .normalSuccess:
                let added = await viewModel.addTracks([extraTrackID])
                try require(added, "normal addTracks failed")
                try require(viewModel.savedChangeCount == startSavedChanges + 1, "savedChangeCount did not increment on add")
                try require(dataManager.libraryRevision == startRevision &+ 1, "libraryRevision did not increment on add")
                let expectedAfterAdd = initialMembers + [extraTrackID]
                try require(viewModel.playlist?.tracks.map(\.id) == expectedAfterAdd, "playlist tracks mismatch after add")
                let memberSet = Set(expectedAfterAdd)
                try require(
                    viewModel.availableTracks.allSatisfy { !memberSet.contains($0.id) },
                    "availableTracks still contains playlist member"
                )

                var expectedAfterMove = expectedAfterAdd
                expectedAfterMove.move(fromOffsets: IndexSet(integer: input.moveFrom), toOffset: input.moveTo)
                await viewModel.moveTracks(fromOffsets: IndexSet(integer: input.moveFrom), toOffset: input.moveTo)
                try require(viewModel.savedMoveCount == 1, "savedMoveCount did not increment on move")
                try require(dataManager.libraryRevision == startRevision &+ 2, "libraryRevision did not increment on move")
                try require(viewModel.playlist?.tracks.map(\.id) == expectedAfterMove, "viewModel move order mismatch")

                await viewModel.removeTracks(at: IndexSet(integer: 0))
                let expectedAfterRemove = Array(expectedAfterMove.dropFirst())
                try require(dataManager.libraryRevision == startRevision &+ 3, "libraryRevision did not increment on remove")
                try require(viewModel.playlist?.tracks.map(\.id) == expectedAfterRemove, "viewModel remove order mismatch")

                let sheetAdded = await sheetModel.add([expectedAfterMove[0]], toPlaylist: playlistID, using: dataManager.trackDataActor)
                try require(sheetAdded, "AddToPlaylistModel failed on normal playlist")
                try require(sheetModel.addedPlaylistIDs.contains(playlistID), "AddToPlaylistModel did not record playlistID")
                try require(sheetModel.completedAdditions == 1, "AddToPlaylistModel completedAdditions mismatch")
                try require(sheetModel.failure == nil && sheetModel.pendingPlaylistID == nil, "AddToPlaylistModel state dirty")

            case .readOnlyStore:
                let added = await viewModel.addTracks([extraTrackID])
                try require(!added, "read-only addTracks succeeded")
                try require(viewModel.alert != nil, "read-only addTracks did not surface alert")
                try require(dataManager.libraryRevision == startRevision, "read-only failure bumped libraryRevision")
                try require(viewModel.savedChangeCount == startSavedChanges, "read-only failure bumped savedChangeCount")

                // Optimistic move must roll back to stored order on read-only rejection.
                await viewModel.moveTracks(fromOffsets: IndexSet(integer: input.moveFrom), toOffset: input.moveTo)
                try require(
                    viewModel.playlist?.tracks.map(\.id) == initialMembers,
                    "failed read-only move did not roll back optimistic order"
                )
                try require(viewModel.savedMoveCount == 0, "failed read-only move incremented savedMoveCount")
                try require(dataManager.libraryRevision == startRevision, "failed read-only move bumped libraryRevision")

                let sheetAdded = await sheetModel.add([extraTrackID], toPlaylist: playlistID, using: dataManager.trackDataActor)
                try require(!sheetAdded && sheetModel.failure != nil && sheetModel.completedAdditions == 0, "sheet accepted read-only add")

            case .smartPlaylist:
                let added = await viewModel.addTracks([extraTrackID])
                try require(!added, "smart playlist accepted manual addTracks")
                try require(viewModel.alert != nil, "smart playlist rejection did not surface alert")
                try require(dataManager.libraryRevision == startRevision, "smart playlist rejection bumped libraryRevision")

                let sheetAdded = await sheetModel.add([extraTrackID], toPlaylist: playlistID, using: dataManager.trackDataActor)
                try require(!sheetAdded && sheetModel.failure != nil && sheetModel.completedAdditions == 0, "sheet accepted smart add")

            case .externallyDeleted:
                try await dataManager.deletePlaylist(id: playlistID)
                let revAfterDelete = dataManager.libraryRevision
                try require(revAfterDelete == startRevision &+ 1, "external delete did not bump libraryRevision")

                // Attempting to move on a deleted playlist fails, reloads, and marks `isPlaylistRemoved`.
                await viewModel.moveTracks(fromOffsets: IndexSet(integer: input.moveFrom), toOffset: input.moveTo)
                try require(viewModel.isPlaylistRemoved, "editor did not mark playlist removed after external delete")
                try require(dataManager.libraryRevision == revAfterDelete, "failed move on deleted playlist bumped libraryRevision")
                try require(viewModel.savedMoveCount == 0, "failed move on deleted playlist incremented savedMoveCount")
            }
        }
        rates.assertReached()
    }
}
