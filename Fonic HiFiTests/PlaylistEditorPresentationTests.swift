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
}

private actor PlaylistStoreStub: PlaylistMutationStore {
    private let state: PlaylistEditorState
    private var failsMutations = false
    private(set) var lastAddedTrackIDs: [UUID] = []

    init(state: PlaylistEditorState) {
        self.state = state
    }

    func setFailsMutations(_ fails: Bool) {
        failsMutations = fails
    }

    func createPlaylist(
        name _: String,
        description _: String?,
        isSmart _: Bool
    ) async throws -> PlaylistMutationSnapshot {
        state.playlist
    }

    func playlistEditorState(playlistID _: UUID) async throws -> PlaylistEditorState {
        state
    }

    func renamePlaylist(playlistID _: UUID, to _: String) async throws -> PlaylistMutationSnapshot {
        try mutationResult().playlist
    }

    func deletePlaylist(playlistID _: UUID) async throws {
        _ = try mutationResult()
    }

    func playlistSnapshot(playlistID _: UUID) async throws -> PlaylistMutationSnapshot {
        state.playlist
    }

    func playlistCandidateTracks() async throws -> [PlaylistTrackSnapshot] {
        state.libraryTracks
    }

    func addTracks(_ trackIDs: [UUID], toPlaylist _: UUID) async throws -> PlaylistMutationSnapshot {
        lastAddedTrackIDs = trackIDs
        return try mutationResult().playlist
    }

    func removeTracks(_: [UUID], fromPlaylist _: UUID) async throws -> PlaylistMutationSnapshot {
        try mutationResult().playlist
    }

    func moveTracks(_: [UUID], inPlaylist _: UUID, before _: UUID?) async throws -> PlaylistMutationSnapshot {
        try mutationResult().playlist
    }

    func addTracks(
        trackIDs: [UUID],
        toPlaylist _: UUID
    ) async throws -> PlaylistEditorState {
        lastAddedTrackIDs = trackIDs
        return try mutationResult()
    }

    func removeTracks(
        trackIDs _: [UUID],
        fromPlaylist _: UUID
    ) async throws -> PlaylistEditorState {
        try mutationResult()
    }

    func movePlaylistTracks(
        playlistID _: UUID,
        fromOffsets _: [Int],
        toOffset _: Int
    ) async throws -> PlaylistEditorState {
        try mutationResult()
    }

    private func mutationResult() throws -> PlaylistEditorState {
        if failsMutations {
            throw PlaylistMutationError.invalidMove
        }
        return state
    }
}
