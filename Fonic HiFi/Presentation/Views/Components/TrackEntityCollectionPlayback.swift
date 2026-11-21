//
//  TrackEntityCollectionPlayback.swift
//  Fonic HiFi
//
//  Tapping a row in a list of library tracks plays that list from the row,
//  the way album and playlist rows do, instead of appending one track.
//

import Foundation

@MainActor
enum TrackEntityCollectionPlayback {
    /// The list as playable tracks in its visible order, with the tapped row's
    /// artwork attached so the player shows it at once. `nil` when the index
    /// is out of range or the tapped file is unavailable, which a single-row
    /// tap ignores as well.
    static func playableCollection(
        _ tracks: [TrackEntity],
        startIndex: Int,
        startArtwork: Data? = nil
    ) -> [Track]? {
        guard tracks.indices.contains(startIndex), tracks[startIndex].isAvailable else { return nil }
        var collection = tracks.map { $0.asTrackRepresentation() }
        collection[startIndex] = tracks[startIndex].asTrackRepresentation(artwork: startArtwork)
        return collection
    }
}
