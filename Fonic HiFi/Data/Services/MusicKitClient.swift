import Foundation
import MusicKit

/// Native MusicKit supplies the developer token for this app's registered App ID.
/// Only catalog requests are used; personal libraries and playback are not accessed.
actor MusicKitClient {
    static let source = "Apple Music"
    typealias Lookup = @Sendable (MetadataEnrichmentTarget) async throws -> [MetadataEnrichmentResult]
    typealias Authorization = @Sendable () async -> MusicAuthorization.Status
    typealias AccessCheck = @Sendable () async throws -> Void
    enum Failure: Error { case authorizationRequired }

    private let lookup: Lookup
    private let imageTransport: AudioDBClient.Transport
    private let authorize: Authorization
    private let accessCheck: AccessCheck
    private var retryNotBefore: Date?
    private var artworkRetryNotBefore: Date?

    init(
        lookup: Lookup? = nil,
        imageTransport: AudioDBClient.Transport? = nil,
        authorize: Authorization? = nil,
        accessCheck: AccessCheck? = nil
    ) {
        self.lookup = lookup ?? Self.lookupCatalog
        self.authorize = authorize ?? { await MusicAuthorization.request() }
        self.accessCheck = accessCheck ?? Self.checkAccess
        let configuration = URLSessionConfiguration.ephemeral
        configuration.timeoutIntervalForRequest = 30
        configuration.timeoutIntervalForResource = 60
        let session = URLSession(configuration: configuration)
        self.imageTransport = imageTransport ?? { request, limit in
            let (bytes, response) = try await session.bytes(for: request)
            guard let http = response as? HTTPURLResponse else { throw AudioDBClient.Failure.invalidResponse }
            if http.statusCode == 429 || http.statusCode == 503 {
                throw AudioDBClient.Failure.throttled(AudioDBClient.retryDelay(http.value(forHTTPHeaderField: "Retry-After")))
            }
            guard (200..<300).contains(http.statusCode) else { throw AudioDBClient.Failure.http(http.statusCode) }
            guard response.expectedContentLength <= limit else { throw AudioDBClient.Failure.responseTooLarge }
            var data = Data()
            for try await byte in bytes {
                guard data.count < limit else { throw AudioDBClient.Failure.responseTooLarge }
                data.append(byte)
            }
            try Task.checkCancellation()
            return data
        }
    }

    func fetch(_ target: MetadataEnrichmentTarget) async throws -> MetadataEnrichmentResult? {
        try Task.checkCancellation()
        if target.kind == .artist, target.providerIDs["AppleMusicArtist"] == nil { return nil }
        if let retryNotBefore, retryNotBefore > Date() { throw AudioDBClient.Failure.throttled(retryNotBefore.timeIntervalSinceNow) }
        let candidates: [MetadataEnrichmentResult]
        do {
            candidates = try await lookup(target)
        } catch let error as MusicDataRequest.Error {
            if error.status == 429 || error.status == 503 {
                let delay = AudioDBClient.retryDelay(error.originalResponse.urlResponse.value(forHTTPHeaderField: "Retry-After"))
                retryNotBefore = Date().addingTimeInterval(delay)
                throw AudioDBClient.Failure.throttled(delay)
            }
            throw error
        }
        try Task.checkCancellation()
        if let delay = candidates.compactMap(\.retryAfter).max() { retryNotBefore = Date().addingTimeInterval(delay) }
        let matches = candidates.filter { candidate in
            guard let id = candidate.providerIDs[Self.source], !target.rejectedIDs.contains(Self.source + ":" + id),
                  AudioDBClient.normalized(candidate.record["strArtist"]) == AudioDBClient.normalized(target.artist) else { return false }
            if target.kind == .artist { return target.providerIDs["AppleMusicArtist"] == id }
            guard AudioDBClient.normalized(candidate.record["strAlbum"]) == AudioDBClient.normalized(target.title) else { return false }
            if let year = target.year, let other = candidate.record.integer("intYearReleased"), year != other { return false }
            if let barcode = target.barcode, candidate.record["strUPCID"] != barcode { return false }
            if let accepted = target.providerIDs["AppleMusicAlbum"], id != accepted { return false }
            if candidate.hasCompleteTrackList {
                return target.matchesCompleteTrackList(candidate.tracks, identified: target.providerIDs["AppleMusicAlbum"] == id || target.barcode != nil)
            }
            return target.providerIDs["AppleMusicAlbum"] == id
        }
        guard matches.count == 1, var result = matches.first, let id = result.providerIDs[Self.source] else { return nil }
        // Ranked name searches cannot prove uniqueness across regional releases.
        result.requiresConfirmation = target.kind == .album && target.providerIDs["AppleMusicAlbum"] != id && target.barcode == nil
        if !result.requiresConfirmation, target.needsArtwork, result.artworkURL == nil {
            // The catalog has no artwork for this match; that is not a failure.
            result.artworkUnavailable = true
        } else if !result.requiresConfirmation, target.needsArtwork {
            do {
                if let artworkRetryNotBefore, artworkRetryNotBefore > Date() {
                    throw AudioDBClient.Failure.throttled(artworkRetryNotBefore.timeIntervalSinceNow)
                }
                guard let url = result.artworkURL, Self.isArtworkURL(url) else { throw AudioDBClient.Failure.invalidResponse }
                let data = try await imageTransport(URLRequest(url: url), 8 * 1024 * 1024)
                try Task.checkCancellation()
                guard let image = ArtworkCompressor.compress(data, maximumDimension: 1200) else { throw AudioDBClient.Failure.invalidResponse }
                result.artwork = image
            } catch {
                try Task.checkCancellation()
                if error is CancellationError { throw error }
                result.artworkFailed = true
                if case let AudioDBClient.Failure.throttled(delay) = error {
                    artworkRetryNotBefore = Date().addingTimeInterval(delay)
                    result.retryAfter = delay
                }
                AudioDBClient.logFailure(error, phase: "apple_artwork")
            }
        }
        return result
    }

    func requestAuthorization() async -> MusicAuthorization.Status {
        await authorize()
    }

    func verifyAccess() async throws {
        try await accessCheck()
    }

    /// Explicit connection check uses a public catalog query, never library metadata.
    private static func checkAccess() async throws {
        var request = MusicCatalogSearchRequest(term: "Johann Sebastian Bach", types: [MusicKit.Artist.self])
        request.limit = 1
        _ = try await request.response()
        try Task.checkCancellation()
    }

    static func connectionMessage(_ error: any Error) -> String {
        let authorizationRequired = String(localized: "Allow Apple Music access in Settings to use this fallback.")
        let buildNotAuthenticated = String(localized: "Apple Music could not authenticate this build. Check that MusicKit is enabled for Fonic’s App ID.")
        if case Failure.authorizationRequired = error { return authorizationRequired }
        // MusicKit reports token failures separately from HTTP responses.
        if let error = error as? MusicTokenRequestError {
            switch error {
            case .permissionDenied: return authorizationRequired
            case .developerTokenRequestFailed: return buildNotAuthenticated
            case .privacyAcknowledgementRequired: return String(localized: "Open the Music app to accept Apple Music’s privacy terms, then try again.")
            default: break
            }
        }
        if let error = error as? MusicDataRequest.Error, error.status == 401 || error.status == 403 { return buildNotAuthenticated }
        return String(localized: "Apple Music is unavailable. Check your connection and try again.")
    }

    static func isArtworkURL(_ url: URL) -> Bool {
        url.scheme == "https" && url.host?.lowercased().hasSuffix(".mzstatic.com") == true &&
            url.user == nil && url.password == nil && (url.port == nil || url.port == 443)
    }

    private static func lookupCatalog(_ target: MetadataEnrichmentTarget) async throws -> [MetadataEnrichmentResult] {
        guard MusicAuthorization.currentStatus == .authorized else { throw Failure.authorizationRequired }
        if target.kind == .artist { return try await artist(target) }
        let albums: MusicItemCollection<MusicKit.Album>
        if let id = target.providerIDs["AppleMusicAlbum"] {
            let request = MusicCatalogResourceRequest<MusicKit.Album>(matching: \.id, equalTo: MusicItemID(id))
            albums = try await request.response().items
        } else if let barcode = target.barcode {
            let request = MusicCatalogResourceRequest<MusicKit.Album>(matching: \.upc, equalTo: barcode)
            albums = try await request.response().items
        } else {
            var request = MusicCatalogSearchRequest(term: target.artist + " " + target.title, types: [MusicKit.Album.self])
            request.limit = 5
            albums = try await request.response().albums
        }
        if target.providerIDs["AppleMusicAlbum"] != nil || target.barcode != nil {
            guard albums.count <= 5, !albums.hasNextBatch else { return [] }
        }
        var results: [MetadataEnrichmentResult] = []
        for album in albums.prefix(5) {
            try Task.checkCancellation()
            guard AudioDBClient.normalized(album.title) == AudioDBClient.normalized(target.title),
                  AudioDBClient.normalized(album.artistName) == AudioDBClient.normalized(target.artist) else { continue }
            var result = albumResult(album)
            do {
                let detailed = try await album.with([.tracks, .artists])
                try Task.checkCancellation()
                result = albumResult(detailed)
            } catch {
                try Task.checkCancellation()
                if error is CancellationError { throw error }
                result.tracksFailed = true
                if let error = error as? MusicDataRequest.Error, error.status == 429 || error.status == 503 {
                    result.retryAfter = AudioDBClient.retryDelay(error.originalResponse.urlResponse.value(forHTTPHeaderField: "Retry-After"))
                }
                AudioDBClient.logFailure(error, phase: "apple_tracks")
            }
            results.append(result)
        }
        return results
    }

    private static func albumResult(_ album: MusicKit.Album) -> MetadataEnrichmentResult {
        var fields = ["strArtist": album.artistName, "strAlbum": album.title, "intTotalTracks": String(album.trackCount)]
        fields["strLabel"] = album.recordLabelName
        fields["strGenre"] = album.genreNames.first
        fields["strUPCID"] = album.upc
        fields["strDescription"] = album.editorialNotes?.standard ?? album.editorialNotes?.short
        if let date = album.releaseDate {
            var calendar = Calendar(identifier: .gregorian)
            calendar.timeZone = TimeZone(secondsFromGMT: 0) ?? .gmt
            fields["intYearReleased"] = String(calendar.component(.year, from: date))
        }
        let songs = (album.tracks ?? []).compactMap { track -> MusicKit.Song? in
            guard case let .song(song) = track else { return nil }
            return song
        }
        let complete = album.tracks?.hasNextBatch == false && songs.count == album.trackCount
        let discs = Dictionary(grouping: songs, by: { $0.discNumber ?? 1 })
        let records = songs.map { song in
            var values = ["strTrack": song.title, "strArtist": song.artistName]
            values["intTrackNumber"] = song.trackNumber.map(String.init)
            values["intCD"] = song.discNumber.map(String.init)
            values["intDuration"] = song.duration.map { String(Int(($0 * 1000).rounded())) }
            values["strComposer"] = song.composerName
            values["strGenre"] = song.genreNames.first
            if complete { values["intTotalTracks"] = discs[song.discNumber ?? 1].map { String($0.count) } }
            return AudioDBRecord(values: values)
        }
        var ids = [source: album.id.rawValue, "AppleMusicAlbum": album.id.rawValue]
        if album.artists?.count == 1 { ids["AppleMusicArtist"] = album.artists?.first?.id.rawValue }
        return MetadataEnrichmentResult(
            record: AudioDBRecord(values: fields), tracks: records, artwork: nil, artworkURL: album.artwork?.url(width: 1200, height: 1200),
            artworkFailed: false, tracksFailed: !complete, source: source, sourceURL: album.url, artworkSource: source,
            providerIDs: ids, hasCompleteTrackList: complete
        )
    }

    private static func artist(_ target: MetadataEnrichmentTarget) async throws -> [MetadataEnrichmentResult] {
        guard let id = target.providerIDs["AppleMusicArtist"] else { return [] }
        let request = MusicCatalogResourceRequest<MusicKit.Artist>(matching: \.id, equalTo: MusicItemID(id))
        return try await request.response().items.map { artist in
            var fields = ["strArtist": artist.name]
            fields["strGenre"] = artist.genreNames?.first
            fields["strBiography"] = artist.editorialNotes?.standard ?? artist.editorialNotes?.short
            return MetadataEnrichmentResult(
                record: AudioDBRecord(values: fields), tracks: [], artwork: nil, artworkURL: artist.artwork?.url(width: 1200, height: 1200),
                artworkFailed: false, source: source, sourceURL: artist.url, artworkSource: source,
                providerIDs: [source: artist.id.rawValue, "AppleMusicArtist": artist.id.rawValue]
            )
        }
    }
}
