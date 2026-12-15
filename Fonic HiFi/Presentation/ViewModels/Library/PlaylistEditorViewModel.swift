//
//  PlaylistEditorViewModel.swift
//  Fonic HiFi
//

import Combine
import Foundation

@MainActor
final class PlaylistEditorViewModel: ObservableObject {
    /// The playlist and its ordered tracks. Mutations return only this, not
    /// the whole library.
    @Published private(set) var playlist: PlaylistMutationSnapshot?
    /// The library tracks the Add Tracks picker offers, loaded when it opens.
    @Published private(set) var candidates: [PlaylistTrackSnapshot]?
    /// Why the picker's list could not load; the picker offers Try Again.
    @Published private(set) var candidateLoadFailure: String?
    @Published private(set) var isLoading = false
    @Published private(set) var isSaving = false
    /// Increments after each saved change, so observers such as the Library's
    /// playlist list can refresh without polling the store.
    @Published private(set) var savedChangeCount = 0
    @Published private(set) var savedMoveCount = 0
    /// Runs from each successful save, not from the view, so a delete or
    /// reorder that finishes after the editor was left still invalidates the
    /// library.
    var onSavedChange: (@MainActor () -> Void)?
    /// Set when a reload finds the playlist gone, for example deleted from
    /// another screen; the editor closes instead of showing a dead list.
    @Published private(set) var isPlaylistRemoved = false
    @Published var alert: PlaylistEditorAlert?

    private let playlistID: UUID
    private let store: any PlaylistMutationStore
    private let mutationGate = AsyncSemaphore(value: 1)

    init(playlistID: UUID, store: any PlaylistMutationStore) {
        self.playlistID = playlistID
        self.store = store
    }

    /// Picker candidates not already in the playlist, in library order.
    var availableTracks: [PlaylistTrackSnapshot] {
        guard let candidates else { return [] }
        let memberIDs = Set(playlist?.tracks.map(\.id) ?? [])
        return candidates.filter { !memberIDs.contains($0.id) }
    }

    func load() async {
        guard playlist == nil, !isLoading else { return }
        await reload()
    }

    /// Loads the playlist again, for example after it was renamed.
    func reload() async {
        isLoading = true
        defer { isLoading = false }

        do {
            playlist = try await store.playlistSnapshot(playlistID: playlistID)
        } catch PlaylistMutationError.playlistNotFound {
            isPlaylistRemoved = true
        } catch {
            present(error)
        }
    }

    /// Loads the picker's library list. Called when the picker opens, so the
    /// list is current and mutations never fetch it.
    func loadCandidates() async {
        candidateLoadFailure = nil
        do {
            candidates = try await store.playlistCandidateTracks()
        } catch is CancellationError {
            return
        } catch {
            candidateLoadFailure = (error as? LocalizedError)?.errorDescription ?? error.localizedDescription
        }
    }

    func addTracks(_ trackIDs: [UUID]) async -> Bool {
        await performMutation {
            try await store.addTracks(trackIDs, toPlaylist: playlistID)
        }
    }

    func removeTracks(at offsets: IndexSet) async {
        guard let playlist else { return }
        let trackIDs = offsets.compactMap { offset in
            playlist.tracks.indices.contains(offset) ? playlist.tracks[offset].id : nil
        }
        guard !trackIDs.isEmpty else { return }

        _ = await performMutation {
            try await store.removeTracks(trackIDs, fromPlaylist: playlistID)
        }
    }

    /// Moves rows named by track ID, so a removal saved between the gesture
    /// and this call cannot make the move land on the wrong row. The new
    /// order shows at once; a failed save reloads the stored order.
    func moveTracks(fromOffsets: IndexSet, toOffset: Int) async {
        guard let playlist, !fromOffsets.isEmpty else { return }
        let trackIDs = playlist.tracks.map(\.id)
        let moving = fromOffsets.sorted().compactMap { trackIDs.indices.contains($0) ? trackIDs[$0] : nil }
        guard !moving.isEmpty else { return }
        let anchor = Self.moveAnchor(movingOffsets: fromOffsets, toOffset: toOffset, in: trackIDs)

        var reordered = playlist.tracks
        reordered.move(fromOffsets: fromOffsets, toOffset: toOffset)
        self.playlist = PlaylistMutationSnapshot(
            id: playlist.id,
            name: playlist.name,
            playlistDescription: playlist.playlistDescription,
            isSmart: playlist.isSmart,
            tracks: reordered
        )

        let saved = await performMutation(isMove: true) {
            try await store.moveTracks(moving, inPlaylist: playlistID, before: anchor)
        }
        if !saved {
            await reload()
        }
    }

    /// The row the moved rows land before: the first unmoved row at or after
    /// the drop offset, or `nil` for the end.
    static func moveAnchor(movingOffsets: IndexSet, toOffset: Int, in trackIDs: [UUID]) -> UUID? {
        trackIDs.indices.first { $0 >= toOffset && !movingOffsets.contains($0) }.map { trackIDs[$0] }
    }

    private func performMutation(
        isMove: Bool = false,
        _ operation: () async throws -> PlaylistMutationSnapshot
    ) async -> Bool {
        do {
            try await mutationGate.acquire()
        } catch {
            return false
        }

        isSaving = true

        do {
            playlist = try await operation()
            await mutationGate.release()
            isSaving = false
            if isMove { savedMoveCount += 1 }
            savedChangeCount += 1
            onSavedChange?()
            return true
        } catch {
            await mutationGate.release()
            isSaving = false
            present(error)
            return false
        }
    }

    private func present(_ error: Error) {
        alert = PlaylistEditorAlert(
            message: (error as? LocalizedError)?.errorDescription ?? error.localizedDescription
        )
    }
}

struct PlaylistEditorAlert: Identifiable, Equatable {
    let id = UUID()
    let message: String
}

/// Search and selection rules for the Add Tracks picker.
enum PlaylistTrackPickerPresentation {
    /// The tracks whose title, artist, or album contain `query`, in library order.
    static func tracks(
        _ tracks: [PlaylistTrackSnapshot],
        matching query: String
    ) -> [PlaylistTrackSnapshot] {
        let query = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !query.isEmpty else { return tracks }
        return tracks.filter { track in
            track.title.localizedStandardContains(query)
                || track.artist.localizedStandardContains(query)
                || track.album.localizedStandardContains(query)
        }
    }

    /// The selected tracks in library order, so a playlist gains them in the
    /// order the picker showed them. Selections no longer offered are dropped.
    static func orderedSelection(
        _ selection: Set<UUID>,
        in tracks: [PlaylistTrackSnapshot]
    ) -> [UUID] {
        tracks.map(\.id).filter { selection.contains($0) }
    }
}

/// Where playlist playback starts among the tracks that still resolve, so a
/// track removed from the library never shifts the chosen starting point.
struct PlaylistPlaybackRequest: Equatable {
    /// The track the listener chose, or `nil` for Play and Shuffle.
    let startTrackID: UUID?
    let shuffled: Bool

    /// An automatic start, from Play or Shuffle, skips `unavailableIDs`; a
    /// track the listener chose is returned as chosen.
    func startIndex(
        in resolvedTrackIDs: [UUID],
        unavailableIDs: Set<UUID> = [],
        randomIndex: (Range<Int>) -> Int? = { $0.randomElement() }
    ) throws -> Int {
        guard !resolvedTrackIDs.isEmpty else {
            throw PlaylistPlaybackFailure.nothingToPlay
        }
        if let startTrackID {
            guard let index = resolvedTrackIDs.firstIndex(of: startTrackID) else {
                throw PlaylistPlaybackFailure.trackUnavailable
            }
            return index
        }
        let playable = resolvedTrackIDs.indices.filter { !unavailableIDs.contains(resolvedTrackIDs[$0]) }
        guard let first = playable.first else {
            throw PlaylistPlaybackFailure.nothingToPlay
        }
        guard shuffled, let position = randomIndex(playable.indices) else { return first }
        return playable[position]
    }
}

enum PlaylistPlaybackFailure: LocalizedError, Equatable {
    case libraryUnavailable
    case nothingToPlay
    case trackUnavailable

    var errorDescription: String? {
        switch self {
        case .libraryUnavailable:
            String(localized: "Your music library is unavailable.")
        case .nothingToPlay:
            String(localized: "This playlist has no playable tracks.")
        case .trackUnavailable:
            String(localized: "The selected track is no longer in your library.")
        }
    }
}
