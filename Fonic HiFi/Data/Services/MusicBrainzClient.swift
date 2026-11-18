import Foundation

private struct MBArtistCredit: Decodable {
    let name: String
    let joinphrase: String?
    let artist: MBArtist
}

private struct MBArtist: Decodable {
    let id: String
    let name: String
    let country: String?
}

private struct MBSearch: Decodable {
    let count: Int
    let releases: [MBRelease]
}

private struct MBRelease: Decodable {
    let id: String
    let title: String
    let date: String?
    let country: String?
    let barcode: String?
    let artistCredit: [MBArtistCredit]?
    let releaseGroup: MBGroup?
    let media: [MBMedium]?
    let labelInfo: [MBLabelInfo]?

    enum CodingKeys: String, CodingKey {
        case id, title, date, country, barcode, media
        case artistCredit = "artist-credit", releaseGroup = "release-group", labelInfo = "label-info"
    }
}

private struct MBGroup: Decodable { let id: String }
private struct MBLabelInfo: Decodable {
    let label: MBLabel?
    let catalogNumber: String?
    enum CodingKeys: String, CodingKey { case label, catalogNumber = "catalog-number" }
}
private struct MBLabel: Decodable { let name: String }
private struct MBMedium: Decodable {
    let position: Int?
    let trackCount: Int
    let tracks: [MBSong]?
    enum CodingKeys: String, CodingKey { case position, tracks, trackCount = "track-count" }
}
private struct MBSong: Decodable {
    let title: String
    let position: Int
    let length: Int?
    let artistCredit: [MBArtistCredit]?
    enum CodingKeys: String, CodingKey { case title, position, length, artistCredit = "artist-credit" }
}
private struct MBCoverArt: Decodable {
    let images: [MBCoverImage]
}
private struct MBCoverImage: Decodable {
    let front: Bool
    let approved: Bool
    let thumbnails: [String: String]
}

/// Core CC0 metadata only. Genres, annotations and other supplementary data are not requested.
actor MusicBrainzClient {
    private let transport: AudioDBClient.Transport
    private let interval: Duration
    private let clock = ContinuousClock()
    private var lastRequest: ContinuousClock.Instant?
    private var retryNotBefore: Date?
    private var artworkRetryNotBefore: Date?

    init(interval: Duration = .milliseconds(1100), transport: AudioDBClient.Transport? = nil) {
        self.interval = interval
        let configuration = URLSessionConfiguration.ephemeral
        configuration.timeoutIntervalForRequest = 30
        configuration.timeoutIntervalForResource = 60
        let session = URLSession(configuration: configuration)
        self.transport = transport ?? { request, limit in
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
        if target.kind == .artist { return try await fetchArtist(target) }
        let candidates: [MBRelease]
        if let id = target.providerIDs["MusicBrainzRelease"], UUID(uuidString: id) != nil {
            candidates = [try await release(id)]
        } else {
            let query = target.barcode.map { "barcode:\(quoted($0))" } ??
                "release:\(quoted(target.title)) AND artist:\(quoted(target.artist))"
            let search: MBSearch = try await request(path: "release/", query: ["query": query, "limit": "5"])
            // Do not infer uniqueness from a truncated candidate list or probe an unbounded catalog.
            guard search.count <= 5, search.count == search.releases.count else { return nil }
            candidates = search.releases.filter { compatible($0, with: target) }
        }
        var matches: [(MBRelease, [AudioDBRecord])] = []
        for candidate in candidates {
            try Task.checkCancellation()
            guard !target.rejectedIDs.contains("MusicBrainz:" + candidate.id) else { continue }
            let full = complete(candidate) ? candidate : try await release(candidate.id)
            let tracks = records(full)
            guard compatible(full, with: target), complete(full), reliable(target, release: full, tracks: tracks) else { continue }
            matches.append((full, tracks))
        }
        guard matches.count == 1, let (release, tracks) = matches.first else { return nil }
        var fields: [String: String] = ["strAlbum": release.title, "strArtist": target.artist, "intTotalTracks": String(tracks.count)]
        fields["intYearReleased"] = release.date.map { String($0.prefix(4)) }
        fields["strCountry"] = release.country
        fields["strLabel"] = release.labelInfo?.compactMap { $0.label?.name }.first
        fields["strCatalogNumber"] = release.labelInfo?.compactMap(\.catalogNumber).first
        fields["strUPCID"] = release.barcode
        var ids = ["MusicBrainz": release.id, "MusicBrainzRelease": release.id]
        ids["MusicBrainzReleaseGroup"] = release.releaseGroup?.id
        if release.artistCredit?.count == 1 { ids["MusicBrainzArtist"] = release.artistCredit?.first?.artist.id }
        var result = MetadataEnrichmentResult(
            record: AudioDBRecord(values: fields), tracks: tracks, artwork: nil, artworkURL: nil, artworkFailed: false,
            source: "MusicBrainz", sourceURL: URL(string: "https://musicbrainz.org/release/" + release.id),
            artworkSource: "Cover Art Archive", providerIDs: ids, hasCompleteTrackList: true
        )
        if target.needsArtwork {
            do {
                if let artworkRetryNotBefore, artworkRetryNotBefore > Date() {
                    throw AudioDBClient.Failure.throttled(artworkRetryNotBefore.timeIntervalSinceNow)
                }
                let coverURL = URL(string: "https://coverartarchive.org/release/" + release.id)
                guard let coverURL else { throw AudioDBClient.Failure.invalidResponse }
                if let url = try await coverImageURL(coverURL) {
                    let imageData = try await transport(URLRequest(url: url), 8 * 1024 * 1024)
                    try Task.checkCancellation()
                    guard let artwork = ArtworkCompressor.compress(imageData, maximumDimension: 1200) else { throw AudioDBClient.Failure.invalidResponse }
                    result.artwork = artwork
                    result.artworkURL = url
                } else {
                    result.artworkUnavailable = true
                }
            } catch {
                try Task.checkCancellation()
                if error is CancellationError { throw error }
                result.artworkFailed = true
                if case let AudioDBClient.Failure.throttled(delay) = error {
                    artworkRetryNotBefore = Date().addingTimeInterval(delay)
                    result.retryAfter = delay
                }
                AudioDBClient.logFailure(error, phase: "cover_art")
            }
        }
        return result
    }

    /// The approved front cover's image, or `nil` when the Cover Art Archive
    /// has none: it answers 404 for a release without art, which is not a failure.
    private func coverImageURL(_ coverURL: URL) async throws -> URL? {
        let data: Data
        do {
            data = try await transport(URLRequest(url: coverURL), 1024 * 1024)
        } catch AudioDBClient.Failure.http(404) {
            return nil
        }
        try Task.checkCancellation()
        let cover = try JSONDecoder().decode(MBCoverArt.self, from: data)
        guard let image = cover.images.first(where: { $0.front && $0.approved }),
              let text = image.thumbnails["1200"] ?? image.thumbnails["500"]
        else {
            return nil
        }
        guard let url = Self.imageURL(text) else { throw AudioDBClient.Failure.invalidResponse }
        return url
    }

    private func fetchArtist(_ target: MetadataEnrichmentTarget) async throws -> MetadataEnrichmentResult? {
        guard let id = target.providerIDs["MusicBrainzArtist"], UUID(uuidString: id) != nil,
              !target.rejectedIDs.contains("MusicBrainz:" + id) else { return nil }
        let artist: MBArtist = try await request(path: "artist/" + id)
        guard artist.id == id else { return nil }
        var fields = ["strArtist": artist.name]
        fields["strCountry"] = artist.country
        return MetadataEnrichmentResult(
            record: AudioDBRecord(values: fields), tracks: [], artwork: nil, artworkURL: nil, artworkFailed: false,
            source: "MusicBrainz", sourceURL: URL(string: "https://musicbrainz.org/artist/" + id),
            providerIDs: ["MusicBrainz": id, "MusicBrainzArtist": id]
        )
    }

    private func release(_ id: String) async throws -> MBRelease {
        guard UUID(uuidString: id) != nil else { throw AudioDBClient.Failure.invalidResponse }
        let value: MBRelease = try await request(path: "release/" + id, query: ["inc": "artist-credits+recordings+labels+release-groups"])
        guard value.id == id else { throw AudioDBClient.Failure.invalidResponse }
        return value
    }

    private func request<T: Decodable>(path: String, query: [String: String] = [:]) async throws -> T {
        try Task.checkCancellation()
        if let retryNotBefore, retryNotBefore > Date() { throw AudioDBClient.Failure.throttled(retryNotBefore.timeIntervalSinceNow) }
        if let lastRequest {
            let remaining = interval - lastRequest.duration(to: clock.now)
            if remaining > .zero { try await Task.sleep(for: remaining) }
        }
        try Task.checkCancellation()
        var components = URLComponents(string: "https://musicbrainz.org/ws/2/" + path)
        var parameters = query
        parameters["fmt"] = "json"
        components?.queryItems = parameters.sorted { $0.key < $1.key }.map { URLQueryItem(name: $0.key, value: $0.value) }
        guard let url = components?.url else { throw AudioDBClient.Failure.invalidResponse }
        var request = URLRequest(url: url)
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        request.setValue("FonicHiFi/1.0 (https://github.com/keiranhaax/fonic-hifi/issues)", forHTTPHeaderField: "User-Agent")
        lastRequest = clock.now
        let data: Data
        do {
            data = try await transport(request, 2 * 1024 * 1024)
        } catch let AudioDBClient.Failure.throttled(delay) {
            retryNotBefore = Date().addingTimeInterval(delay)
            throw AudioDBClient.Failure.throttled(delay)
        }
        try Task.checkCancellation()
        return try JSONDecoder().decode(T.self, from: data)
    }

    private func quoted(_ value: String) -> String {
        "\"" + value.replacingOccurrences(of: "\\", with: "\\\\").replacingOccurrences(of: "\"", with: "\\\"") + "\""
    }

    private func compatible(_ release: MBRelease, with target: MetadataEnrichmentTarget) -> Bool {
        guard AudioDBClient.normalized(release.title) == AudioDBClient.normalized(target.title) else { return false }
        let credits = release.artistCredit ?? []
        guard AudioDBClient.normalized(creditName(credits)) == AudioDBClient.normalized(target.artist) else { return false }
        if let year = target.year, let date = release.date, !date.isEmpty, Int(date.prefix(4)) != year { return false }
        if let country = target.country, let other = release.country, country != other { return false }
        if let barcode = target.barcode, release.barcode != barcode { return false }
        return true
    }

    private func creditName(_ credits: [MBArtistCredit]) -> String {
        credits.map { $0.name + ($0.joinphrase ?? "") }.joined()
    }

    private func records(_ release: MBRelease) -> [AudioDBRecord] {
        (release.media ?? []).flatMap { medium in
            (medium.tracks ?? []).map { track in
                var fields = ["strTrack": track.title, "strArtist": creditName(track.artistCredit ?? release.artistCredit ?? []),
                              "intTrackNumber": String(track.position), "intTotalTracks": String(medium.trackCount)]
                fields["intCD"] = medium.position.map(String.init)
                fields["intDuration"] = track.length.map(String.init)
                return AudioDBRecord(values: fields)
            }
        }
    }

    private func complete(_ release: MBRelease) -> Bool {
        guard let media = release.media, !media.isEmpty else { return false }
        return media.allSatisfy { $0.position != nil && $0.trackCount > 0 && $0.trackCount == $0.tracks?.count }
    }

    private func reliable(_ target: MetadataEnrichmentTarget, release: MBRelease, tracks: [AudioDBRecord]) -> Bool {
        let identified = target.providerIDs["MusicBrainzRelease"] == release.id || (target.barcode != nil && target.barcode == release.barcode)
        return target.matchesCompleteTrackList(tracks, identified: identified)
    }

    static func imageURL(_ text: String) -> URL? {
        guard let url = URL(string: text), url.scheme == "https", let host = url.host?.lowercased(),
              host == "archive.org" || host.hasSuffix(".archive.org") || host == "coverartarchive.org",
              url.user == nil, url.password == nil, url.port == nil || url.port == 443 else { return nil }
        return url
    }
}
