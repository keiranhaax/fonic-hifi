import Foundation
import SwiftData

struct MetadataEnrichmentTarget: Sendable {
    enum Kind: String, Sendable { case artist, album }
    struct Song: Sendable {
        let id: UUID
        let title: String
        let artist: String
        let number: Int?
        let duration: TimeInterval
        var disc: Int?
        var totalTracks: Int?
    }

    let id: UUID
    let kind: Kind
    let artist: String
    let title: String
    var year: Int?
    var needsArtwork: Bool
    var songs: [Song]
    var barcode: String?
    var country: String?
    var totalTracks: Int?
    var providerIDs: [String: String] = [:]
    var rejectedIDs: [String] = []
    var downloadedSources: [String: String] = [:]
    /// The name to search for came only from folder names on this device, not
    /// from tags, so it must never leave the device as a search term.
    var hasLocallyInferredName = false

    var cacheKey: String { kind.rawValue + ":" + id.uuidString }
    var signature: String {
        let songValues = songs.map {
            [
                $0.id.uuidString, $0.title, $0.artist, $0.number.map(String.init) ?? "",
                $0.disc.map(String.init) ?? "", $0.totalTracks.map(String.init) ?? "", String($0.duration)
            ].joined(separator: "\n")
        }.sorted()
        let values = [artist, title, year.map(String.init) ?? "", barcode ?? "", country ?? "",
                      totalTracks.map(String.init) ?? "", String(needsArtwork)] + songValues +
            providerIDs.keys.sorted().map { $0 + "=" + (providerIDs[$0] ?? "") }
        return Data(values.joined(separator: "\n").utf8).sha256Hex()
    }

    /// This target as it will look once `tags` (by track ID) fill its songs'
    /// empty numbers, the way the embedded-tag backfill writes them.
    func fillingSongNumbers(from tags: [UUID: EmbeddedTagValues]) -> Self {
        var filled = self
        filled.songs = songs.map { song in
            guard let values = tags[song.id] else { return song }
            return Song(
                id: song.id, title: song.title, artist: song.artist,
                number: song.number ?? values.trackNumber, duration: song.duration,
                disc: song.disc ?? values.discNumber, totalTracks: song.totalTracks ?? values.totalTracks
            )
        }
        return filled
    }

    /// True when this target differs from `previous` only because song
    /// numbers, disc numbers or totals were filled in where they were empty,
    /// as the embedded-tag backfill does. Any other change counts as new
    /// matching evidence.
    func onlyFillsSongNumbers(of previous: Self) -> Bool {
        guard id == previous.id, kind == previous.kind, artist == previous.artist, title == previous.title,
              year == previous.year, barcode == previous.barcode, country == previous.country,
              totalTracks == previous.totalTracks, needsArtwork == previous.needsArtwork,
              providerIDs == previous.providerIDs, songs.count == previous.songs.count
        else {
            return false
        }
        let earlier = Dictionary(previous.songs.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        func filled(_ old: Int?, _ new: Int?) -> Bool { old == new || (old == nil && new != nil) }
        return songs.allSatisfy { song in
            guard let old = earlier[song.id], old.title == song.title, old.artist == song.artist,
                  old.duration == song.duration
            else {
                return false
            }
            return filled(old.number, song.number) && filled(old.disc, song.disc) && filled(old.totalTracks, song.totalTracks)
        }
    }

    var canSearch: Bool {
        guard !hasLocallyInferredName else { return false }
        let artistName = AudioDBClient.normalized(artist)
        guard !artistName.isEmpty, artistName != "unknown artist" else { return false }
        if kind == .artist { return artistName != "various artists" }
        let albumName = AudioDBClient.normalized(title)
        return !albumName.isEmpty && albumName != "unknown album"
    }

    func matchesCompleteTrackList(_ tracks: [AudioDBRecord], identified: Bool) -> Bool {
        if let totalTracks, totalTracks != tracks.count { return false }
        let positions = songs.compactMap { song in song.number.map { "\(song.disc ?? 1):\($0)" } }
        guard Set(positions).count == positions.count, identified || songs.count == tracks.count else { return false }
        var usedTracks: Set<Int> = []
        return !songs.isEmpty && songs.allSatisfy { song in
            let matching = tracks.indices.filter { index in
                let record = tracks[index]
                guard AudioDBClient.normalized(song.title) == AudioDBClient.normalized(record["strTrack"]),
                      AudioDBClient.normalized(song.artist) == AudioDBClient.normalized(record["strArtist"]) else { return false }
                if let number = song.number, number != record.integer("intTrackNumber") { return false }
                if let disc = song.disc, disc != record.integer("intCD") { return false }
                if let count = song.totalTracks, count != record.integer("intTotalTracks") { return false }
                guard let milliseconds = record.integer("intDuration"), song.duration > 0 else { return identified }
                return abs(song.duration - Double(milliseconds) / 1000) <= max(3, song.duration * 0.02)
            }
            guard matching.count == 1, let index = matching.first else { return false }
            return usedTracks.insert(index).inserted
        }
    }
}

extension TrackDataActor {
    static let locallyInferredNamesKeyPrefix = "inferred-names:"

    /// Records that an imported file's artist or album name came from its
    /// folders, keyed by the source hash the track will carry. The import
    /// writes this before claiming the track, so the name is never searchable.
    func recordLocallyInferredNames(_ names: Set<LocallyInferredName>, sourceHash: String) throws {
        try requireMutationAllowed()
        guard !names.isEmpty else { return }
        do {
            let state = try enrichmentState(key: Self.locallyInferredNamesKeyPrefix + sourceHash)
            for name in names {
                state.sources[name.rawValue] = "Folder name"
            }
            try modelContext.save()
        } catch {
            modelContext.rollback()
            throw error
        }
    }

    /// Makes the record match what a new import of this source inferred,
    /// after that import created its track. A re-import that found real tags
    /// clears the record, so its names become eligible for lookups again.
    func replaceLocallyInferredNames(_ names: Set<LocallyInferredName>, sourceHash: String) throws {
        try requireMutationAllowed()
        let key = Self.locallyInferredNamesKeyPrefix + sourceHash
        var descriptor = FetchDescriptor<MetadataEnrichmentState>(predicate: #Predicate { $0.key == key })
        descriptor.fetchLimit = 1
        do {
            let existing = try modelContext.fetch(descriptor).first
            if names.isEmpty {
                guard let existing else { return }
                modelContext.delete(existing)
            } else {
                let state = try existing ?? enrichmentState(key: key)
                state.sources = Dictionary(uniqueKeysWithValues: names.map { ($0.rawValue, "Folder name") })
            }
            if modelContext.hasChanges { try modelContext.save() }
        } catch {
            modelContext.rollback()
            throw error
        }
    }

    /// Only value snapshots leave the model actor. Artwork blobs aren't loaded to build the work list.
    func metadataEnrichmentTargets() throws -> [MetadataEnrichmentTarget] {
        try Task.checkCancellation()
        let provenance = try modelContext.fetch(FetchDescriptor<MetadataEnrichmentState>())
        let states = Dictionary(grouping: provenance, by: \.key).compactMapValues(\.first)
        let inferredBySource = Dictionary(
            provenance.compactMap { state -> (String, Set<String>)? in
                guard state.key.hasPrefix(Self.locallyInferredNamesKeyPrefix) else { return nil }
                return (String(state.key.dropFirst(Self.locallyInferredNamesKeyPrefix.count)), Set(state.sources.keys))
            },
            uniquingKeysWith: { $0.union($1) }
        )
        var artistArtwork = FetchDescriptor<Artist>(predicate: #Predicate { $0.artwork != nil })
        artistArtwork.propertiesToFetch = [\.id]
        let artistsWithArtwork = Set(try modelContext.fetch(artistArtwork).map(\.id))
        var albumArtwork = FetchDescriptor<Album>(predicate: #Predicate { $0.artwork != nil })
        albumArtwork.propertiesToFetch = [\.id]
        let albumsWithArtwork = Set(try modelContext.fetch(albumArtwork).map(\.id))

        var tracks = FetchDescriptor<Track>()
        tracks.propertiesToFetch = [
            \.id, \.title, \.artist, \.album, \.albumArtist, \.trackNumber, \.discNumber, \.totalTracks,
            \.duration, \.sourceURLHash,
        ]
        let libraryTracks = try modelContext.fetch(tracks)
        let songsByAlbum = Dictionary(grouping: libraryTracks) { track in
            enrichmentAlbumKey(track.album, track.albumArtist ?? track.artist)
        }

        // Names inferred from folders stay local. An album is not searchable
        // when its title or album artist was inferred for any of its tracks;
        // an artist is searchable only while some track names it in a tag, so
        // an artist left without tracks is never searched either.
        var inferredAlbumKeys: Set<String> = []
        var taggedArtistNames: Set<String> = []
        for track in libraryTracks {
            let inferred = track.sourceURLHash.flatMap { inferredBySource[$0] } ?? []
            let artistInferred = inferred.contains(LocallyInferredName.artist.rawValue)
            if inferred.contains(LocallyInferredName.album.rawValue) || (artistInferred && track.albumArtist == nil) {
                inferredAlbumKeys.insert(enrichmentAlbumKey(track.album, track.albumArtist ?? track.artist))
            }
            if !artistInferred {
                taggedArtistNames.insert(enrichmentNameKey(track.artist))
            }
            if let albumArtist = track.albumArtist {
                taggedArtistNames.insert(enrichmentNameKey(albumArtist))
            }
        }

        var artists = FetchDescriptor<Artist>(sortBy: [SortDescriptor(\.name)])
        artists.propertiesToFetch = [\.id, \.name]
        var targets = try modelContext.fetch(artists).map { artist in
            let nameKey = enrichmentNameKey(artist.name)
            return MetadataEnrichmentTarget(
                id: artist.id, kind: .artist, artist: artist.name, title: "", year: nil,
                needsArtwork: !artistsWithArtwork.contains(artist.id), songs: [],
                hasLocallyInferredName: !taggedArtistNames.contains(nameKey)
            )
        }
        var albums = FetchDescriptor<Album>(sortBy: [SortDescriptor(\.title)])
        albums.propertiesToFetch = [\.id, \.title, \.albumArtist, \.year, \.barcode, \.releaseCountry]
        for album in try modelContext.fetch(albums) {
            try Task.checkCancellation()
            let albumKey = enrichmentAlbumKey(album.title, album.albumArtist)
            let songs = (songsByAlbum[albumKey] ?? []).map { track in
                MetadataEnrichmentTarget.Song(
                    id: track.id, title: track.title, artist: track.artist,
                    number: track.trackNumber, duration: track.duration, disc: track.discNumber, totalTracks: track.totalTracks
                )
            }
            guard !songs.isEmpty else { continue }
            targets.append(MetadataEnrichmentTarget(
                id: album.id, kind: .album, artist: album.albumArtist, title: album.title, year: album.year,
                needsArtwork: !albumsWithArtwork.contains(album.id), songs: songs,
                barcode: album.barcode, country: album.releaseCountry,
                hasLocallyInferredName: inferredAlbumKeys.contains(albumKey)
            ))
        }
        return targets.filter(\.canSearch).map { target in
            var target = target
            if let state = states[target.cacheKey] {
                target.providerIDs = state.providerIDs
                target.rejectedIDs = state.rejectedIDs
                target.downloadedSources = state.sources
            }
            if target.kind == .artist {
                let related = targets.filter { $0.kind == .album && $0.artist == target.artist }
                for provider in ["MusicBrainzArtist", "AppleMusicArtist"] where target.providerIDs[provider] == nil {
                    let ids = related.compactMap { states[$0.cacheKey]?.providerIDs[provider] }
                    if !related.isEmpty, ids.count == related.count, Set(ids).count == 1 { target.providerIDs[provider] = ids.first }
                }
            }
            return target
        }
    }

    /// Fill missing metadata in place; imported media, durable identity and user fields are untouched.
    func applyMetadataEnrichment(_ result: MetadataEnrichmentResult, to target: MetadataEnrichmentTarget) throws -> Bool {
        try requireMutationAllowed()
        try Task.checkCancellation()
        guard !result.requiresConfirmation else { return false }
        var completed = false
        defer { if !completed { modelContext.rollback() } }
        do {
            let state = try enrichmentState(key: target.cacheKey)
            if let id = result.providerIDs[result.source], state.rejectedIDs.contains(result.source + ":" + id) { return false }
            switch target.kind {
            case .artist:
                let id = target.id
                var descriptor = FetchDescriptor<Artist>(predicate: #Predicate { $0.id == id })
                descriptor.fetchLimit = 1
                guard let artist = try modelContext.fetch(descriptor).first, artist.name == target.artist else { return false }
                let before = enrichmentValues(artist)
                enrichArtist(artist, with: result)
                recordEnrichment(before: before, after: enrichmentValues(artist), state: state, result: result)
            case .album:
                let id = target.id
                var descriptor = FetchDescriptor<Album>(predicate: #Predicate { $0.id == id })
                descriptor.fetchLimit = 1
                guard let album = try modelContext.fetch(descriptor).first,
                      album.title == target.title, album.albumArtist == target.artist, album.year == target.year else { return false }
                let before = enrichmentValues(album)
                enrichAlbum(album, with: result)
                recordEnrichment(before: before, after: enrichmentValues(album), state: state, result: result)
                for song in target.songs {
                    try Task.checkCancellation()
                    guard let track = try getTrack(by: song.id),
                          track.title == song.title, track.artist == song.artist,
                          enrichmentAlbumKey(track.album, track.albumArtist ?? track.artist) ==
                          enrichmentAlbumKey(target.title, target.artist) else { continue }
                    let matches = result.tracks.filter { Self.matches(song, record: $0) }
                    let record = matches.count == 1 ? matches.first : nil
                    let before = enrichmentValues(track)
                    enrichTrack(track, record: record, album: album)
                    let trackState = try enrichmentState(key: "track:" + track.id.uuidString)
                    recordEnrichment(before: before, after: enrichmentValues(track), state: trackState, result: result)
                }
            }
            state.providerIDs.merge(result.providerIDs) { _, new in new }
            state.acceptedAt = Date()
            try Task.checkCancellation()
            let changed = modelContext.hasChanges
            if changed { try modelContext.save() }
            completed = true
            return changed
        } catch {
            modelContext.rollback()
            throw error
        }
    }

    private func enrichArtist(_ artist: Artist, with result: MetadataEnrichmentResult) {
        let record = result.record
        if artist.biography?.isEmpty != false { artist.biography = record.description("strBiography") }
        if artist.country?.isEmpty != false { artist.country = record["strCountry"] }
        if artist.primaryGenre?.isEmpty != false { artist.primaryGenre = record["strGenre"] }
        if artist.genres.isEmpty, let genre = record["strGenre"] { artist.genres = [genre] }
        if artist.formationYear == nil { artist.formationYear = record.integer("intFormedYear") }
        if artist.artwork == nil, let artwork = result.artwork {
            artist.artwork = artwork
            artist.artworkUrl = result.artworkURL
        }
        if artist.externalUrls["TheAudioDB"] == nil, let id = record.integer("idArtist") {
            artist.externalUrls["TheAudioDB"] = "https://www.theaudiodb.com/artist/\(id)"
        }
    }

    private func enrichAlbum(_ album: Album, with result: MetadataEnrichmentResult) {
        let record = result.record
        if album.year == nil { album.year = record.integer("intYearReleased") }
        if album.label?.isEmpty != false { album.label = record["strLabel"] }
        if album.primaryGenre?.isEmpty != false { album.primaryGenre = record["strGenre"] }
        if album.genres.isEmpty, let genre = record["strGenre"] { album.genres = [genre] }
        if album.notes?.isEmpty != false { album.notes = record.description("strDescription") }
        if album.producer?.isEmpty != false { album.producer = record["strProducer"] }
        if album.studio?.isEmpty != false { album.studio = record["strStudio"] }
        if album.releaseCountry?.isEmpty != false { album.releaseCountry = record["strCountry"] }
        if album.barcode?.isEmpty != false { album.barcode = record["strUPCID"] }
        if album.catalogNumber?.isEmpty != false { album.catalogNumber = record["strCatalogNumber"] }
        if album.totalTracks == 0, result.hasCompleteTrackList {
            album.totalTracks = record.integer("intTotalTracks") ?? result.tracks.count
        }
        if album.artwork == nil, let artwork = result.artwork {
            album.artwork = artwork
            album.artworkUrl = result.artworkURL
            // Downloading artwork never makes it embedded in the user's audio files.
        }
    }

    private func enrichTrack(_ track: Track, record: AudioDBRecord?, album: Album) {
        if track.genre?.isEmpty != false { track.genre = record?["strGenre"] ?? album.primaryGenre }
        if track.year == nil { track.year = album.year }
        if track.label?.isEmpty != false { track.label = album.label }
        guard let record else { return }
        if track.totalTracks == nil { track.totalTracks = record.integer("intTotalTracks") }
        if track.trackNumber == nil { track.trackNumber = record.integer("intTrackNumber") }
        if track.comments?.isEmpty != false { track.comments = record.description("strDescription") }
        if track.composer?.isEmpty != false { track.composer = record["strComposer"] }
        if track.lyrics?.isEmpty != false { track.lyrics = record["strTrackLyrics"] }
    }

    private func enrichmentAlbumKey(_ title: String, _ artist: String) -> String {
        // Local album identity preserves punctuation, matching the import pipeline.
        [artist, title].map(enrichmentNameKey).joined(separator: "\n")
    }

    private func enrichmentNameKey(_ name: String) -> String {
        name.trimmingCharacters(in: .whitespacesAndNewlines)
            .folding(options: [.caseInsensitive, .diacriticInsensitive], locale: .current)
    }

    private static func matches(_ song: MetadataEnrichmentTarget.Song, record: AudioDBRecord) -> Bool {
        guard AudioDBClient.normalized(song.title) == AudioDBClient.normalized(record["strTrack"]),
              AudioDBClient.normalized(song.artist) == AudioDBClient.normalized(record["strArtist"]) else { return false }
        if let number = song.number, let other = record.integer("intTrackNumber"), number != other { return false }
        if let disc = song.disc, let other = record.integer("intCD"), disc != other { return false }
        if let milliseconds = record.integer("intDuration"), song.duration > 0 {
            return abs(song.duration - Double(milliseconds) / 1000) <= max(3, song.duration * 0.02)
        }
        return true
    }
}
