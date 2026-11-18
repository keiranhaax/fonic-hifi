//
//  DataManager+LibraryRemoval.swift
//  Fonic HiFi
//

import Foundation

@MainActor
extension DataManager {
    /// Removes tracks from the library at the user's explicit request: their
    /// records, playlist entries, loudness analyses, albums and artists left
    /// empty, and their managed media files. Library consumers refresh
    /// afterwards; the caller updates the queue and Now Playing from
    /// `removedTrackIDs`.
    func removeTracksFromLibrary(trackIDs: [UUID]) async throws -> LibraryRemovalResult {
        let result = try await trackDataActor.removeTracksFromLibrary(trackIDs: trackIDs)
        if !result.removedTrackIDs.isEmpty {
            invalidateLibrary()
        }
        return result
    }

    /// Renames a playlist and refreshes library consumers.
    func renamePlaylist(id: UUID, to name: String) async throws -> PlaylistMutationSnapshot {
        let snapshot = try await trackDataActor.renamePlaylist(playlistID: id, to: name)
        invalidateLibrary()
        return snapshot
    }

    /// Deletes a playlist (never its tracks) and refreshes library consumers.
    func deletePlaylist(id: UUID) async throws {
        try await trackDataActor.deletePlaylist(playlistID: id)
        invalidateLibrary()
    }
}
