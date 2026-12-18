import Foundation

/// Origin travels with the row on move and undo. Every hand insertion is manual,
/// even when the same ID appeared in an earlier generated revision.
struct PlaylistDraftEntry: Equatable, Sendable {
    enum Origin: Equatable, Sendable {
        case picked, manual
    }

    let id: UUID
    let origin: Origin
}

enum PlaylistDraftSaveError: Error, Equatable, Sendable {
    case emptyName, emptyTracks, readOnly, writeFailed, cancelled
    case duplicateTrack(UUID)
    case missingTrack(UUID)
    case pickedTrackUnavailable(UUID)
}

/// Saves the reviewed order in one write. Use createPlaylist for empty manual playlists.
protocol PlaylistDraftSaving: Sendable {
    func createPopulatedPlaylist(
        name: String,
        description: String?,
        entries: [PlaylistDraftEntry]
    ) async throws(PlaylistDraftSaveError) -> PlaylistMutationSnapshot
}
