import Foundation
import SwiftData

extension TrackDataActor {
    func confirmMetadataIdentity(_ target: MetadataEnrichmentTarget, providerIDs: [String: String]) throws {
        try requireMutationAllowed()
        try Task.checkCancellation()
        guard let current = try metadataEnrichmentTargets().first(where: { $0.cacheKey == target.cacheKey }),
              current.signature == target.signature else { return }
        do {
            let state = try enrichmentState(key: target.cacheKey)
            state.providerIDs.merge(providerIDs) { _, new in new }
            state.acceptedAt = Date()
            try modelContext.save()
        } catch {
            modelContext.rollback()
            throw error
        }
    }

    func enrichmentState(key: String) throws -> MetadataEnrichmentState {
        var descriptor = FetchDescriptor<MetadataEnrichmentState>(predicate: #Predicate { $0.key == key })
        descriptor.fetchLimit = 1
        if let existing = try modelContext.fetch(descriptor).first { return existing }
        let state = MetadataEnrichmentState(key: key)
        modelContext.insert(state)
        return state
    }

    func recordEnrichment(before: [String: String], after: [String: String], state: MetadataEnrichmentState, result: MetadataEnrichmentResult) {
        for (key, value) in after where before[key] != value {
            state.writtenValues[key] = value
            state.sources[key] = key == "artwork" ? result.artworkSource : result.source
            state.sourceURLs[key] = (key == "artwork" ? result.artworkURL : result.sourceURL)?.absoluteString
        }
    }

    func enrichmentValues(_ artist: Artist) -> [String: String] {
        var values = Self.artistText.compactMapValues { artist[keyPath: $0] }
        values["formationYear"] = artist.formationYear.map(String.init)
        values["genres"] = Self.encodedGenres(artist.genres)
        values["artwork"] = artist.artwork?.sha256Hex()
        values["TheAudioDBURL"] = artist.externalUrls["TheAudioDB"]
        return values
    }

    func enrichmentValues(_ album: Album) -> [String: String] {
        var values = Self.albumText.compactMapValues { album[keyPath: $0] }
        values["year"] = album.year.map(String.init)
        values["totalTracks"] = album.totalTracks > 0 ? String(album.totalTracks) : nil
        values["genres"] = Self.encodedGenres(album.genres)
        values["artwork"] = album.artwork?.sha256Hex()
        return values
    }

    func enrichmentValues(_ track: Track) -> [String: String] {
        var values = Self.trackText.compactMapValues { track[keyPath: $0] }
        values["year"] = track.year.map(String.init)
        values["trackNumber"] = track.trackNumber.map(String.init)
        values["totalTracks"] = track.totalTracks.map(String.init)
        return values
    }

    /// Reject an identity and remove only values still equal to this app's recorded downloads.
    /// Edits made since downloading, and legacy values without provenance, survive.
    func rejectMetadataEnrichment(_ target: MetadataEnrichmentTarget, provider: String, id: String, removeDownloads: Bool = false) throws {
        try requireMutationAllowed()
        try Task.checkCancellation()
        do {
            let state = try enrichmentState(key: target.cacheKey)
            let rejected = provider + ":" + id
            if !state.rejectedIDs.contains(rejected) { state.rejectedIDs.append(rejected) }
            guard removeDownloads else {
                try modelContext.save()
                return
            }
            for source in ["TheAudioDB", "MusicBrainz", "Apple Music"] {
                if let accepted = state.providerIDs[source], !state.rejectedIDs.contains(source + ":" + accepted) {
                    state.rejectedIDs.append(source + ":" + accepted)
                }
            }
            let targetID = target.id
            switch target.kind {
            case .artist:
                if let artist = try modelContext.fetch(FetchDescriptor<Artist>(predicate: #Predicate { $0.id == targetID })).first {
                    let current = enrichmentValues(artist)
                    for (key, path) in Self.artistText where isDownloaded(key, current: current, state: state) { artist[keyPath: path] = nil }
                    if isDownloaded("formationYear", current: current, state: state) { artist.formationYear = nil }
                    if isDownloaded("genres", current: current, state: state) { artist.genres = [] }
                    if isDownloaded("artwork", current: current, state: state) { artist.artwork = nil; artist.artworkUrl = nil }
                    if isDownloaded("TheAudioDBURL", current: current, state: state) { artist.externalUrls["TheAudioDB"] = nil }
                }
            case .album:
                if let album = try modelContext.fetch(FetchDescriptor<Album>(predicate: #Predicate { $0.id == targetID })).first {
                    let current = enrichmentValues(album)
                    for (key, path) in Self.albumText where isDownloaded(key, current: current, state: state) { album[keyPath: path] = nil }
                    if isDownloaded("year", current: current, state: state) { album.year = nil }
                    if isDownloaded("totalTracks", current: current, state: state) { album.totalTracks = 0 }
                    if isDownloaded("genres", current: current, state: state) { album.genres = [] }
                    if !album.hasEmbeddedArtwork, isDownloaded("artwork", current: current, state: state) {
                        album.artwork = nil
                        album.artworkUrl = nil
                    }
                }
                for song in target.songs {
                    try Task.checkCancellation()
                    guard let track = try getTrack(by: song.id), track.album == target.title,
                          (track.albumArtist ?? track.artist) == target.artist else { continue }
                    let trackState = try enrichmentState(key: "track:" + song.id.uuidString)
                    let current = enrichmentValues(track)
                    for (key, path) in Self.trackText where isDownloaded(key, current: current, state: trackState) { track[keyPath: path] = nil }
                    if isDownloaded("year", current: current, state: trackState) { track.year = nil }
                    if isDownloaded("trackNumber", current: current, state: trackState) { track.trackNumber = nil }
                    if isDownloaded("totalTracks", current: current, state: trackState) { track.totalTracks = nil }
                    clearProvenance(trackState)
                }
            }
            clearProvenance(state)
            try Task.checkCancellation()
            try modelContext.save()
        } catch {
            modelContext.rollback()
            throw error
        }
    }

    private func isDownloaded(_ key: String, current: [String: String], state: MetadataEnrichmentState) -> Bool {
        guard let recorded = state.writtenValues[key] else { return false }
        return current[key] == recorded
    }

    private func clearProvenance(_ state: MetadataEnrichmentState) {
        state.providerIDs = [:]
        state.writtenValues = [:]
        state.sources = [:]
        state.sourceURLs = [:]
        state.acceptedAt = nil
    }

    private static func encodedGenres(_ genres: [String]) -> String? {
        guard !genres.isEmpty, let data = try? JSONEncoder().encode(genres) else { return nil }
        return String(data: data, encoding: .utf8)
    }

    private static var artistText: [String: ReferenceWritableKeyPath<Artist, String?>] {
        ["biography": \.biography, "country": \.country, "primaryGenre": \.primaryGenre]
    }

    private static var albumText: [String: ReferenceWritableKeyPath<Album, String?>] {
        ["label": \.label, "primaryGenre": \.primaryGenre, "notes": \.notes, "producer": \.producer,
         "studio": \.studio, "releaseCountry": \.releaseCountry, "barcode": \.barcode, "catalogNumber": \.catalogNumber]
    }

    private static var trackText: [String: ReferenceWritableKeyPath<Track, String?>] {
        ["genre": \.genre, "label": \.label, "comments": \.comments, "composer": \.composer, "lyrics": \.lyrics]
    }
}
