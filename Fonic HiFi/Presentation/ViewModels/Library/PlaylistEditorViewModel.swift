//
//  PlaylistEditorViewModel.swift
//  Fonic HiFi
//

import Combine
import Foundation

@MainActor
final class PlaylistEditorViewModel: ObservableObject {
    @Published private(set) var state: PlaylistEditorState?
    @Published private(set) var isLoading = false
    @Published private(set) var isSaving = false
    /// Increments after each saved change, so observers such as the Library's
    /// playlist list can refresh without polling the store.
    @Published private(set) var savedChangeCount = 0
    @Published var alert: PlaylistEditorAlert?

    private let playlistID: UUID
    private let store: any PlaylistMutationStore
    private let mutationGate = AsyncSemaphore(value: 1)

    init(playlistID: UUID, store: any PlaylistMutationStore) {
        self.playlistID = playlistID
        self.store = store
    }

    var availableTracks: [PlaylistTrackSnapshot] {
        state?.availableTracks ?? []
    }

    func load() async {
        guard state == nil, !isLoading else { return }
        isLoading = true
        defer { isLoading = false }

        do {
            state = try await store.playlistEditorState(playlistID: playlistID)
        } catch {
            present(error)
        }
    }

    func addTracks(_ trackIDs: [UUID]) async -> Bool {
        await performMutation {
            try await store.addTracks(trackIDs: trackIDs, toPlaylist: playlistID)
        }
    }

    func removeTracks(at offsets: IndexSet) async {
        guard let state else { return }
        let trackIDs = offsets.compactMap { offset in
            state.playlist.tracks.indices.contains(offset) ? state.playlist.tracks[offset].id : nil
        }
        guard !trackIDs.isEmpty else { return }

        _ = await performMutation {
            try await store.removeTracks(trackIDs: trackIDs, fromPlaylist: playlistID)
        }
    }

    func moveTracks(fromOffsets: IndexSet, toOffset: Int) async {
        guard !fromOffsets.isEmpty else { return }
        _ = await performMutation {
            try await store.movePlaylistTracks(
                playlistID: playlistID,
                fromOffsets: Array(fromOffsets),
                toOffset: toOffset
            )
        }
    }

    private func performMutation(
        _ operation: () async throws -> PlaylistEditorState
    ) async -> Bool {
        do {
            try await mutationGate.acquire()
        } catch {
            return false
        }

        isSaving = true

        do {
            state = try await operation()
            await mutationGate.release()
            isSaving = false
            savedChangeCount += 1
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

    func startIndex(
        in resolvedTrackIDs: [UUID],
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
        guard shuffled, let index = randomIndex(resolvedTrackIDs.indices) else { return 0 }
        return index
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
