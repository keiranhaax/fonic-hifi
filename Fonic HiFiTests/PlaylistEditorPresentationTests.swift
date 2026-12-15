@testable import Fonic_HiFi
import Foundation
import XCTest

@MainActor
final class PlaylistEditorPresentationTests: XCTestCase {
    private let alpha = PlaylistTrackSnapshot(id: UUID(), title: "Alpha", artist: "Björk", album: "Debut", duration: 200)
    private let beta = PlaylistTrackSnapshot(id: UUID(), title: "Beta", artist: "Fonic Ensemble", album: "Signal Paths", duration: 180)
    private let gamma = PlaylistTrackSnapshot(id: UUID(), title: "Gamma", artist: "Other", album: "Homogenic", duration: 240)

    // MARK: - Track Picker

    func testPickerSearchMatchesTitleArtistOrAlbumInLibraryOrder() {
        let tracks = [alpha, beta, gamma]

        XCTAssertEqual(PlaylistTrackPickerPresentation.tracks(tracks, matching: "gam").map(\.id), [gamma.id])
        XCTAssertEqual(PlaylistTrackPickerPresentation.tracks(tracks, matching: "bjork").map(\.id), [alpha.id])
        XCTAssertEqual(PlaylistTrackPickerPresentation.tracks(tracks, matching: "SIGNAL").map(\.id), [beta.id])
        XCTAssertEqual(PlaylistTrackPickerPresentation.tracks(tracks, matching: "a").map(\.id), [alpha.id, beta.id, gamma.id])
        XCTAssertTrue(PlaylistTrackPickerPresentation.tracks(tracks, matching: "zzz").isEmpty)
    }

    func testBlankSearchShowsEveryTrack() {
        let tracks = [alpha, beta, gamma]

        XCTAssertEqual(PlaylistTrackPickerPresentation.tracks(tracks, matching: "").map(\.id), tracks.map(\.id))
        XCTAssertEqual(PlaylistTrackPickerPresentation.tracks(tracks, matching: "  \n").map(\.id), tracks.map(\.id))
    }

    func testSelectionIsAddedInLibraryOrderWithoutStaleIDs() {
        let selection: Set<UUID> = [gamma.id, alpha.id, UUID()]

        XCTAssertEqual(
            PlaylistTrackPickerPresentation.orderedSelection(selection, in: [alpha, beta, gamma]),
            [alpha.id, gamma.id]
        )
    }

    // MARK: - Playback

    func testPlayStartsAtTheFirstTrack() throws {
        let request = PlaylistPlaybackRequest(startTrackID: nil, shuffled: false)

        XCTAssertEqual(try request.startIndex(in: [alpha.id, beta.id], randomIndex: { _ in 1 }), 0)
    }

    func testShuffleStartsAtTheRandomlyChosenTrack() throws {
        let request = PlaylistPlaybackRequest(startTrackID: nil, shuffled: true)

        XCTAssertEqual(try request.startIndex(in: [alpha.id, beta.id, gamma.id], randomIndex: { _ in 2 }), 2)
    }

    func testChosenTrackStartsWhereItResolvesAfterMissingTracksDrop() throws {
        // The playlist listed alpha, beta, gamma; beta is no longer in the library.
        let request = PlaylistPlaybackRequest(startTrackID: gamma.id, shuffled: false)

        XCTAssertEqual(try request.startIndex(in: [alpha.id, gamma.id]), 1)
    }

    func testMissingChosenTrackAndEmptyPlaylistFailWithReadableErrors() {
        XCTAssertThrowsError(
            try PlaylistPlaybackRequest(startTrackID: beta.id, shuffled: false).startIndex(in: [alpha.id])
        ) { error in
            XCTAssertEqual(error as? PlaylistPlaybackFailure, .trackUnavailable)
        }
        XCTAssertThrowsError(
            try PlaylistPlaybackRequest(startTrackID: nil, shuffled: true).startIndex(in: [])
        ) { error in
            XCTAssertEqual(error as? PlaylistPlaybackFailure, .nothingToPlay)
            XCTAssertEqual(error.localizedDescription, "This playlist has no playable tracks.")
        }
    }

    // MARK: - Saved Changes

    func testSavedChangesCountOnlyStoreSuccesses() async {
        let playlistID = UUID()
        let state = PlaylistEditorState(
            playlist: PlaylistMutationSnapshot(
                id: playlistID,
                name: "Road Trip",
                playlistDescription: nil,
                isSmart: false,
                tracks: [alpha]
            ),
            libraryTracks: [alpha, beta, gamma]
        )
        let store = PlaylistStoreStub(state: state)
        let viewModel = PlaylistEditorViewModel(playlistID: playlistID, store: store)

        await viewModel.load()
        XCTAssertEqual(viewModel.savedChangeCount, 0)

        let didAdd = await viewModel.addTracks([beta.id, gamma.id])
        XCTAssertTrue(didAdd)
        XCTAssertEqual(viewModel.savedChangeCount, 1)
        let addedIDs = await store.lastAddedTrackIDs
        XCTAssertEqual(addedIDs, [beta.id, gamma.id])

        await store.setFailsMutations(true)
        await viewModel.removeTracks(at: IndexSet(integer: 0))
        XCTAssertEqual(viewModel.savedChangeCount, 1)
        XCTAssertNotNil(viewModel.alert)
    }

    // MARK: - Snapshot Mutations

    private func makeStore(tracks: [PlaylistTrackSnapshot]) -> (UUID, PlaylistStoreStub) {
        let playlistID = UUID()
        let state = PlaylistEditorState(
            playlist: PlaylistMutationSnapshot(id: playlistID, name: "Mix", playlistDescription: nil, isSmart: false, tracks: tracks),
            libraryTracks: [alpha, beta, gamma]
        )
        return (playlistID, PlaylistStoreStub(state: state))
    }

    func testEditorLoadsTheLibraryListOnlyForThePicker() async {
        let (playlistID, store) = makeStore(tracks: [alpha])
        let viewModel = PlaylistEditorViewModel(playlistID: playlistID, store: store)

        await viewModel.load()
        _ = await viewModel.addTracks([beta.id])
        await viewModel.removeTracks(at: IndexSet(integer: 0))
        var candidateLoads = await store.candidateLoads
        let libraryReloads = await store.libraryReloadingCalls
        XCTAssertEqual(candidateLoads, 0, "Mutations return the playlist only")
        XCTAssertEqual(libraryReloads, 0)
        XCTAssertTrue(viewModel.availableTracks.isEmpty)

        await viewModel.loadCandidates()
        candidateLoads = await store.candidateLoads
        XCTAssertEqual(candidateLoads, 1)
        XCTAssertEqual(viewModel.playlist?.tracks.map(\.id), [beta.id])
        XCTAssertEqual(viewModel.availableTracks.map(\.id), [alpha.id, gamma.id], "Members are not offered again")
    }

    func testFailedPickerListShowsItsFailureAndRetryRecovers() async {
        let (playlistID, store) = makeStore(tracks: [alpha])
        let viewModel = PlaylistEditorViewModel(playlistID: playlistID, store: store)
        await viewModel.load()
        await store.setFailsCandidates(true)

        await viewModel.loadCandidates()
        XCTAssertNil(viewModel.candidates)
        XCTAssertNotNil(viewModel.candidateLoadFailure, "The picker leaves its spinner for a failure it can retry")
        XCTAssertNil(viewModel.alert)

        await store.setFailsCandidates(false)
        await viewModel.loadCandidates()
        XCTAssertNil(viewModel.candidateLoadFailure)
        XCTAssertEqual(viewModel.availableTracks.map(\.id), [beta.id, gamma.id])
    }

    func testMoveAnchorIsTheFirstUnmovedRowAtOrAfterTheDrop() {
        let ids = [alpha.id, beta.id, gamma.id]
        XCTAssertNil(PlaylistEditorViewModel.moveAnchor(movingOffsets: [0], toOffset: 3, in: ids))
        XCTAssertEqual(PlaylistEditorViewModel.moveAnchor(movingOffsets: [2], toOffset: 0, in: ids), alpha.id)
        XCTAssertEqual(PlaylistEditorViewModel.moveAnchor(movingOffsets: [0], toOffset: 0, in: ids), beta.id)
    }

    func testMoveAfterADeleteNamesTheRowsShownNotStaleOffsets() async {
        let (playlistID, store) = makeStore(tracks: [alpha, beta, gamma])
        let viewModel = PlaylistEditorViewModel(playlistID: playlistID, store: store)
        await viewModel.load()

        await viewModel.removeTracks(at: IndexSet(integer: 0))
        await viewModel.moveTracks(fromOffsets: IndexSet(integer: 1), toOffset: 0)

        XCTAssertEqual(viewModel.savedMoveCount, 1)
        XCTAssertEqual(viewModel.savedChangeCount, 2)
        let move = await store.lastMove
        XCTAssertEqual(move?.trackIDs, [gamma.id])
        XCTAssertEqual(move?.anchor, beta.id)
        XCTAssertEqual(viewModel.playlist?.tracks.map(\.id), [gamma.id, beta.id])
    }

    func testFailedMoveRestoresTheStoredOrder() async {
        let (playlistID, store) = makeStore(tracks: [alpha, beta])
        let viewModel = PlaylistEditorViewModel(playlistID: playlistID, store: store)
        await viewModel.load()
        await store.setFailsMutations(true)

        await viewModel.moveTracks(fromOffsets: IndexSet(integer: 1), toOffset: 0)

        XCTAssertEqual(viewModel.playlist?.tracks.map(\.id), [alpha.id, beta.id])
        XCTAssertNotNil(viewModel.alert)
    }
}

private actor PlaylistStoreStub: PlaylistMutationStore {
    private let state: PlaylistEditorState
    private var playlist: PlaylistMutationSnapshot
    private var failsMutations = false
    private(set) var lastAddedTrackIDs: [UUID] = []
    private(set) var lastMove: (trackIDs: [UUID], anchor: UUID?)?
    private(set) var candidateLoads = 0
    private var failsCandidates = false

    func setFailsCandidates(_ fails: Bool) {
        failsCandidates = fails
    }
    /// Calls to the editor-state variants that reload the whole library.
    private(set) var libraryReloadingCalls = 0

    init(state: PlaylistEditorState) {
        self.state = state
        playlist = state.playlist
    }

    func setFailsMutations(_ fails: Bool) {
        failsMutations = fails
    }

    func createPlaylist(
        name _: String,
        description _: String?,
        isSmart _: Bool
    ) async throws -> PlaylistMutationSnapshot {
        playlist
    }

    func playlistEditorState(playlistID _: UUID) async throws -> PlaylistEditorState {
        libraryReloadingCalls += 1
        return state
    }

    func renamePlaylist(playlistID _: UUID, to _: String) async throws -> PlaylistMutationSnapshot {
        try checkFailure()
        return playlist
    }

    func deletePlaylist(playlistID _: UUID) async throws {
        try checkFailure()
    }

    func playlistSnapshot(playlistID _: UUID) async throws -> PlaylistMutationSnapshot {
        playlist
    }

    func playlistCandidateTracks() async throws -> [PlaylistTrackSnapshot] {
        candidateLoads += 1
        if failsCandidates {
            throw PlaylistMutationError.invalidMove
        }
        return state.libraryTracks
    }

    func addTracks(_ trackIDs: [UUID], toPlaylist _: UUID) async throws -> PlaylistMutationSnapshot {
        try checkFailure()
        lastAddedTrackIDs = trackIDs
        let added = state.libraryTracks.filter { trackIDs.contains($0.id) }
        return replaceTracks(playlist.tracks + added)
    }

    func removeTracks(_ trackIDs: [UUID], fromPlaylist _: UUID) async throws -> PlaylistMutationSnapshot {
        try checkFailure()
        return replaceTracks(playlist.tracks.filter { !trackIDs.contains($0.id) })
    }

    func moveTracks(_ trackIDs: [UUID], inPlaylist _: UUID, before anchor: UUID?) async throws -> PlaylistMutationSnapshot {
        try checkFailure()
        lastMove = (trackIDs, anchor)
        let moving = playlist.tracks.filter { trackIDs.contains($0.id) }
        var rest = playlist.tracks.filter { !trackIDs.contains($0.id) }
        let insertion = anchor.flatMap { id in rest.firstIndex { $0.id == id } } ?? rest.endIndex
        rest.insert(contentsOf: moving, at: insertion)
        return replaceTracks(rest)
    }

    func addTracks(
        trackIDs _: [UUID],
        toPlaylist _: UUID
    ) async throws -> PlaylistEditorState {
        libraryReloadingCalls += 1
        return state
    }

    func removeTracks(
        trackIDs _: [UUID],
        fromPlaylist _: UUID
    ) async throws -> PlaylistEditorState {
        libraryReloadingCalls += 1
        return state
    }

    func movePlaylistTracks(
        playlistID _: UUID,
        fromOffsets _: [Int],
        toOffset _: Int
    ) async throws -> PlaylistEditorState {
        libraryReloadingCalls += 1
        return state
    }

    private func checkFailure() throws {
        if failsMutations {
            throw PlaylistMutationError.invalidMove
        }
    }

    private func replaceTracks(_ tracks: [PlaylistTrackSnapshot]) -> PlaylistMutationSnapshot {
        playlist = PlaylistMutationSnapshot(
            id: playlist.id,
            name: playlist.name,
            playlistDescription: playlist.playlistDescription,
            isSmart: playlist.isSmart,
            tracks: tracks
        )
        return playlist
    }
}
