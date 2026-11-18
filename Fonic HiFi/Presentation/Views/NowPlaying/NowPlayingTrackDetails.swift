//
//  NowPlayingTrackDetails.swift
//  Fonic HiFi
//
//  What Now Playing shows about the playing track beyond the facade's display
//  copy. That copy is built from the queue entry, so it carries no lyrics, no
//  catalog fields and the favorite state from when the track was queued.
//

import Foundation

/// The playing track's persisted details, read by its durable ID whenever the
/// track changes.
struct NowPlayingTrackDetails: Equatable {
    let trackID: UUID
    /// The stored row, or `nil` when the library has no track with this ID
    /// (UI-test fixtures and similar unsaved tracks). The display copy is then
    /// the only source.
    let track: TrackEntity?
    let lyrics: String?
    /// The persisted favorite, updated after each saved change.
    var isFavorite: Bool?

    init(trackID: UUID, track: TrackEntity?, lyrics: String?) {
        self.trackID = trackID
        self.track = track
        self.lyrics = lyrics
        isFavorite = track?.isFavorite
    }

    @MainActor
    static func load(trackID: UUID, from repository: any LibraryRepository) async throws -> Self {
        let track = try await repository.track(id: trackID)
        try Task.checkCancellation()
        let lyrics = track == nil ? nil : try await repository.lyrics(forTrack: trackID)
        try Task.checkCancellation()
        return Self(trackID: trackID, track: track, lyrics: lyrics)
    }
}

/// Sets the favorite through the data actor's toggle without trusting the
/// heart's last-known state.
@MainActor
enum NowPlayingFavoriteUpdate {
    /// Makes the stored favorite `isFavorite` and returns the persisted value.
    /// The stored value is read first, so a heart that was stale (the track
    /// was favorited elsewhere, or before it was queued) never toggles a
    /// favorite away when the listener asked to keep it.
    static func set(
        _ isFavorite: Bool,
        readPersisted: () async throws -> Bool?,
        toggle: () async throws -> Bool
    ) async throws -> Bool {
        if let persisted = try await readPersisted(), persisted == isFavorite {
            return persisted
        }
        try Task.checkCancellation()
        return try await toggle()
    }
}
