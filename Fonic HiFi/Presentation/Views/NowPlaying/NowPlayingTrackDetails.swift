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

/// Saves the favorite the listener asked for and brings the queue in step.
@MainActor
enum NowPlayingFavoriteUpdate {
    /// Stores `isFavorite` with the data layer's explicit set, so a heart that
    /// was stale can never flip a saved favorite the wrong way, then updates
    /// every queued entry of the track with the persisted value and reports
    /// the library change, so lists that show favorites (Home's card, the
    /// Library's Favorites) refresh. Neither step depends on what is playing
    /// afterwards, so a track change during the save cannot skip them.
    /// Returns the persisted value.
    static func set(
        _ isFavorite: Bool,
        save: (Bool) async throws -> Bool,
        updateQueuedEntries: (Bool) -> Void,
        libraryDidChange: () -> Void
    ) async throws -> Bool {
        let persisted = try await save(isFavorite)
        updateQueuedEntries(persisted)
        libraryDidChange()
        return persisted
    }
}
