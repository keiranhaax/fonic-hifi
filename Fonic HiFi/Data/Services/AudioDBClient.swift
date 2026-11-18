import Foundation
import OSLog
import Synchronization

/// TheAudioDB returns optional strings (and occasionally numbers) in its v1 records.
struct AudioDBRecord: Decodable, Sendable {
    private let values: [String: String]

    init(values: [String: String]) { self.values = values }

    private struct Key: CodingKey {
        let stringValue: String
        var intValue: Int? { nil }
        init(stringValue: String) { self.stringValue = stringValue }
        init?(intValue: Int) { return nil }
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: Key.self)
        var values: [String: String] = [:]
        for key in container.allKeys {
            if let text = try? container.decode(String.self, forKey: key) {
                values[key.stringValue] = text
            } else if let number = try? container.decode(Int.self, forKey: key) {
                values[key.stringValue] = String(number)
            }
        }
        self.values = values
    }

    subscript(key: String) -> String? {
        guard let value = values[key]?.trimmingCharacters(in: .whitespacesAndNewlines),
              !value.isEmpty else { return nil }
        return String(value.prefix(50_000))
    }

    func integer(_ key: String) -> Int? {
        guard let text = self[key], let value = Int(text), value > 0 else { return nil }
        return value
    }

    func description(_ key: String) -> String? {
        (self[key] ?? self[key + "EN"])?
            .replacingOccurrences(of: "<[^>]+>", with: "", options: .regularExpression)
    }
}

/// The one HTTP path the enrichment clients share: an ephemeral session that
/// skips Low Data Mode connections, and a body reader that takes the chunks
/// URLSession delivers and stops as soon as a response passes its size cap.
enum MetadataHTTP {
    static let session: URLSession = {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.timeoutIntervalForRequest = 30
        configuration.timeoutIntervalForResource = 60
        configuration.allowsConstrainedNetworkAccess = false
        return URLSession(configuration: configuration)
    }()

    /// Returns at most `limit` body bytes. Statuses in `throttleStatuses`
    /// throw `throttled` with the server's Retry-After; any other non-2xx
    /// status throws `http`. Error bodies are not downloaded.
    static func data(
        for request: URLRequest,
        limit: Int,
        throttleStatuses: Set<Int>,
        session: URLSession = session
    ) async throws -> Data {
        let (data, response) = try await CappedResponseReader.read(request, limit: limit, session: session)
        guard let http = response as? HTTPURLResponse else { throw AudioDBClient.Failure.invalidResponse }
        if throttleStatuses.contains(http.statusCode) {
            throw AudioDBClient.Failure.throttled(AudioDBClient.retryDelay(http.value(forHTTPHeaderField: "Retry-After")))
        }
        guard (200 ..< 300).contains(http.statusCode) else { throw AudioDBClient.Failure.http(http.statusCode) }
        try Task.checkCancellation()
        return data
    }
}

/// Collects one data task's body as URLSession delivers it and cancels the
/// transfer once the body passes the limit, so an oversized response is never
/// read to the end.
private final class CappedResponseReader: NSObject, URLSessionDataDelegate, Sendable {
    private struct State {
        var body = Data()
        var response: URLResponse?
        var continuation: CheckedContinuation<(Data, URLResponse), any Error>?
        var isFinished = false
    }

    private let limit: Int
    private let state = Mutex(State())

    private init(limit: Int) {
        self.limit = limit
    }

    static func read(_ request: URLRequest, limit: Int, session: URLSession) async throws -> (Data, URLResponse) {
        let reader = CappedResponseReader(limit: limit)
        let task = session.dataTask(with: request)
        task.delegate = reader
        do {
            return try await withTaskCancellationHandler {
                try await withCheckedThrowingContinuation { continuation in
                    reader.state.withLock { $0.continuation = continuation }
                    task.resume()
                }
            } onCancel: {
                task.cancel()
            }
        } catch let error as URLError where error.code == .cancelled && Task.isCancelled {
            throw CancellationError()
        }
    }

    func urlSession(
        _ session: URLSession,
        dataTask: URLSessionDataTask,
        didReceive response: URLResponse,
        completionHandler: @escaping @Sendable (URLSession.ResponseDisposition) -> Void
    ) {
        let status = (response as? HTTPURLResponse)?.statusCode ?? 0
        guard (200 ..< 300).contains(status) else {
            // The status is the answer; the error body is not needed.
            finish(.success((Data(), response)))
            completionHandler(.cancel)
            return
        }
        guard response.expectedContentLength <= Int64(limit) else {
            finish(.failure(AudioDBClient.Failure.responseTooLarge))
            completionHandler(.cancel)
            return
        }
        state.withLock { $0.response = response }
        completionHandler(.allow)
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) {
        let exceedsLimit = state.withLock { state -> Bool in
            guard !state.isFinished else { return false }
            state.body.append(data)
            return state.body.count > limit
        }
        guard exceedsLimit else { return }
        finish(.failure(AudioDBClient.Failure.responseTooLarge))
        dataTask.cancel()
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: (any Error)?) {
        if let error {
            finish(.failure(error))
            return
        }
        let (body, response) = state.withLock { ($0.body, $0.response) }
        guard let response else {
            finish(.failure(AudioDBClient.Failure.invalidResponse))
            return
        }
        finish(.success((body, response)))
    }

    /// Resumes the caller once; later callbacks, such as the completion that
    /// follows a cancelled transfer, are ignored.
    private func finish(_ result: Result<(Data, URLResponse), any Error>) {
        let continuation = state.withLock { state -> CheckedContinuation<(Data, URLResponse), any Error>? in
            guard !state.isFinished else { return nil }
            state.isFinished = true
            let continuation = state.continuation
            state.continuation = nil
            return continuation
        }
        continuation?.resume(with: result)
    }
}

/// A finished lookup and how long until the target is due again.
struct LookupCheckpoint: Sendable {
    let target: MetadataEnrichmentTarget
    let retryIn: TimeInterval
    /// A match that waits for review, stored so it survives a relaunch.
    var reviewCandidate: ReviewCandidate?
}

/// The parts of an unconfirmed match that review shows and acceptance needs.
/// Artwork, track lists and long descriptions are not stored.
struct ReviewCandidate: Codable, Sendable, Equatable {
    static let detailKeys = ["strArtist", "strAlbum", "intYearReleased", "strCountry", "strLabel"]

    let source: String
    let sourceURL: URL?
    let providerIDs: [String: String]
    let details: [String: String]

    init(_ result: MetadataEnrichmentResult) {
        source = result.source
        sourceURL = result.sourceURL
        providerIDs = result.providerIDs
        details = Dictionary(uniqueKeysWithValues: Self.detailKeys.compactMap { key in result.record[key].map { (key, $0) } })
    }

    var result: MetadataEnrichmentResult {
        MetadataEnrichmentResult(
            record: AudioDBRecord(values: details), tracks: [], artwork: nil, artworkURL: nil, artworkFailed: false,
            requiresConfirmation: true, source: source, sourceURL: sourceURL, providerIDs: providerIDs
        )
    }
}

struct MetadataEnrichmentResult: Sendable {
    let record: AudioDBRecord
    let tracks: [AudioDBRecord]
    var artwork: Data?
    var artworkURL: URL?
    /// The artwork download or decode failed; retried within the hour.
    var artworkFailed: Bool
    /// The provider offers no artwork for this match. Not a failure: the
    /// target is checked again on the normal schedule, not hourly.
    var artworkUnavailable = false
    var tracksFailed = false
    var providerFailed = false
    var requiresConfirmation = false
    var source = "TheAudioDB"
    var sourceURL: URL?
    var artworkSource = "TheAudioDB"
    var providerIDs: [String: String] = [:]
    var hasCompleteTrackList = false
    var retryAfter: TimeInterval?
}

/// One concrete provider. Network I/O, JSON decoding and image processing stay off MainActor.
actor AudioDBClient {
    typealias Transport = @Sendable (URLRequest, Int) async throws -> Data

    enum Failure: Error {
        case invalidResponse
        case responseTooLarge
        case http(Int)
        case throttled(TimeInterval)
    }

    private enum ResponseKey: String, CodingKey { case artists, album, track }

    private struct Response: Decodable {
        let artists: [AudioDBRecord]?
        let album: [AudioDBRecord]?
        let track: [AudioDBRecord]?
        let keys: Set<String>

        init(from decoder: Decoder) throws {
            let container = try decoder.container(keyedBy: ResponseKey.self)
            artists = try container.decodeIfPresent([AudioDBRecord].self, forKey: .artists)
            album = try container.decodeIfPresent([AudioDBRecord].self, forKey: .album)
            track = try container.decodeIfPresent([AudioDBRecord].self, forKey: .track)
            keys = Set(container.allKeys.map(\.stringValue))
        }
    }

    private let transport: Transport
    private let interval: Duration
    private let clock = ContinuousClock()
    private var lastRequest: ContinuousClock.Instant?
    private var retryNotBefore: Date?
    private struct Checkpoint: Codable {
        let signature: String
        let retryAfter: Date
        var reviewCandidate: ReviewCandidate?
        /// The signature a carried checkpoint had just before; it is accepted
        /// too while the local change that caused the carry is being written.
        var previousSignature: String?

        func matches(_ signature: String) -> Bool {
            self.signature == signature || previousSignature == signature
        }
    }
    private let checkpointURL: URL?
    private var checkpoints: [String: Checkpoint]?
    private var checkpointScope = ""

    init(
        interval: Duration = .milliseconds(2100),
        checkpointURL: URL? = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask).first?
            .appendingPathComponent("MetadataEnrichment/checkpoints.json"),
        transport: Transport? = nil
    ) {
        self.interval = interval
        self.checkpointURL = checkpointURL
        self.transport = transport ?? { request, limit in
            try await MetadataHTTP.data(for: request, limit: limit, throttleStatuses: [429])
        }
    }

    func setCheckpointScope(_ scope: String) { checkpointScope = scope }

    func pendingTargets(_ targets: [MetadataEnrichmentTarget], now: Date = Date(), force: Set<String> = []) -> [MetadataEnrichmentTarget] {
        if checkpoints == nil { checkpoints = loadCheckpoints() }
        let keys = Set(targets.map(\.cacheKey))
        checkpoints = checkpoints?.filter { keys.contains($0.key) }
        return targets.filter { target in
            if force.contains(target.cacheKey) { return true }
            guard let previous = checkpoints?[target.cacheKey] else { return true }
            return !previous.matches(checkpointScope + target.signature) || previous.retryAfter <= now
        }
    }

    func recordAttempt(_ target: MetadataEnrichmentTarget, retryIn: TimeInterval = 7 * 24 * 60 * 60) {
        recordAttempts([LookupCheckpoint(target: target, retryIn: retryIn)])
    }

    /// Records several finished lookups with one write of the checkpoint file.
    func recordAttempts(_ attempts: [LookupCheckpoint]) {
        guard !attempts.isEmpty else { return }
        if checkpoints == nil { checkpoints = loadCheckpoints() }
        let now = Date()
        for attempt in attempts {
            checkpoints?[attempt.target.cacheKey] = Checkpoint(
                signature: checkpointScope + attempt.target.signature,
                retryAfter: now.addingTimeInterval(attempt.retryIn),
                reviewCandidate: attempt.reviewCandidate
            )
        }
        saveCheckpoints()
    }

    /// Stored matches awaiting review whose target has not changed since.
    func reviewCandidates(for targets: [MetadataEnrichmentTarget]) -> [String: ReviewCandidate] {
        if checkpoints == nil { checkpoints = loadCheckpoints() }
        var candidates: [String: ReviewCandidate] = [:]
        for target in targets {
            guard let checkpoint = checkpoints?[target.cacheKey],
                  checkpoint.matches(checkpointScope + target.signature),
                  let candidate = checkpoint.reviewCandidate
            else {
                continue
            }
            candidates[target.cacheKey] = candidate
        }
        return candidates
    }

    func hasCheckpoints() -> Bool {
        if checkpoints == nil { checkpoints = loadCheckpoints() }
        return checkpoints?.isEmpty == false
    }

    /// Re-signs checkpoints for targets that change only because a local
    /// backfill fills song numbers, so that change alone does not make every
    /// album due for another lookup. The backfill calls this before it writes,
    /// so the old signature stays accepted until the write lands. Checkpoints
    /// already re-signed by a lookup, or targets that changed in any other way,
    /// are left alone.
    func carryCheckpoints(from previous: [MetadataEnrichmentTarget], to current: [MetadataEnrichmentTarget]) {
        if checkpoints == nil { checkpoints = loadCheckpoints() }
        let earlier = Dictionary(previous.map { ($0.cacheKey, $0) }, uniquingKeysWith: { first, _ in first })
        var changed = false
        for target in current {
            guard let old = earlier[target.cacheKey], old.signature != target.signature,
                  target.onlyFillsSongNumbers(of: old),
                  let checkpoint = checkpoints?[target.cacheKey],
                  checkpoint.signature.hasSuffix(old.signature)
            else {
                continue
            }
            let scope = checkpoint.signature.dropLast(old.signature.count)
            checkpoints?[target.cacheKey] = Checkpoint(
                signature: scope + target.signature,
                retryAfter: checkpoint.retryAfter,
                reviewCandidate: checkpoint.reviewCandidate,
                previousSignature: checkpoint.signature
            )
            changed = true
        }
        if changed { saveCheckpoints() }
    }

    /// Forgets a stored match once it has been accepted or rejected.
    func clearReviewCandidate(_ cacheKey: String) {
        if checkpoints == nil { checkpoints = loadCheckpoints() }
        guard checkpoints?[cacheKey]?.reviewCandidate != nil else { return }
        checkpoints?[cacheKey]?.reviewCandidate = nil
        saveCheckpoints()
    }

    private func saveCheckpoints() {
        guard let checkpointURL, let checkpoints else { return }
        do {
            try FileManager.default.createDirectory(at: checkpointURL.deletingLastPathComponent(), withIntermediateDirectories: true)
            try JSONEncoder().encode(checkpoints).write(to: checkpointURL, options: .atomic)
        } catch {
            // This cache is disposable; the accepted metadata is already in the library.
            Log.logger(.dataMetadataExtraction).warning("Could not save metadata lookup checkpoints")
        }
    }

    private func loadCheckpoints() -> [String: Checkpoint] {
        checkpointURL.flatMap { try? Data(contentsOf: $0) }
            .flatMap { try? JSONDecoder().decode([String: Checkpoint].self, from: $0) } ?? [:]
    }

    func fetch(_ target: MetadataEnrichmentTarget) async throws -> MetadataEnrichmentResult? {
        let response: Response
        let matches: [AudioDBRecord]
        switch target.kind {
        case .artist:
            if let id = target.providerIDs["TheAudioDB"] {
                response = try await request("artist.php", query: ["i": id])
            } else if let id = target.providerIDs["MusicBrainzArtist"] {
                response = try await request("artist-mb.php", query: ["i": id])
            } else {
                response = try await request("search.php", query: ["s": target.artist])
            }
            guard response.keys.contains("artists") else { throw Failure.invalidResponse }
            matches = (response.artists ?? []).filter {
                Self.artistMatches(target.artist, record: $0) && Self.identityMatches(target, record: $0)
            }
        case .album:
            response = try await request("searchalbum.php", query: ["s": target.artist, "a": target.title])
            guard response.keys.contains("album") else { throw Failure.invalidResponse }
            matches = (response.album ?? []).filter {
                Self.artistMatches(target.artist, record: $0) &&
                    Self.normalized($0["strAlbum"]) == Self.normalized(target.title) &&
                    Self.identityMatches(target, record: $0) &&
                    (target.year == nil || $0.integer("intYearReleased") == nil || $0.integer("intYearReleased") == target.year)
            }
        }

        let record: AudioDBRecord
        if matches.count == 1, let match = matches.first {
            record = match
        } else if target.kind == .album, let year = target.year {
            let dated = matches.filter { $0.integer("intYearReleased") == year }
            guard dated.count == 1, let match = dated.first else { return nil }
            record = match
        } else {
            return nil
        }

        var tracks: [AudioDBRecord] = []
        var tracksFailed = false
        if target.kind == .album, let albumID = record["idAlbum"] {
            do {
                let response = try await request("track.php", query: ["m": albumID])
                guard response.keys.contains("track") else { throw Failure.invalidResponse }
                tracks = response.track ?? []
            } catch {
                try Task.checkCancellation()
                if error is CancellationError { throw error }
                tracksFailed = true
                Self.logFailure(error, phase: "tracks")
            }
        }
        // The public search is truncated. One returned name is not proof of identity.
        let confirmed = target.providerIDs["TheAudioDB"] != nil ||
            (target.kind == .artist && target.providerIDs["MusicBrainzArtist"] != nil) ||
            (target.barcode != nil && target.barcode == record["strUPCID"])
        let imageKey = target.kind == .artist ? "strArtistThumb" : "strAlbumThumb"
        let artworkURL = Self.imageURL(record[imageKey])
        var artwork: Data?
        var artworkFailed = false
        if confirmed, target.needsArtwork, let artworkURL {
            do {
                var request = URLRequest(url: artworkURL)
                request.setValue("image/*", forHTTPHeaderField: "Accept")
                let data = try await transport(request, 8 * 1024 * 1024)
                try Task.checkCancellation()
                guard let compressed = ArtworkCompressor.compress(data, maximumDimension: 1200) else { throw Failure.invalidResponse }
                artwork = compressed
            } catch {
                try Task.checkCancellation()
                if error is CancellationError { throw error }
                artworkFailed = true
                Self.logFailure(error, phase: "artwork")
            }
        }
        let id = record[target.kind == .artist ? "idArtist" : "idAlbum"]
        var ids: [String: String] = [:]
        ids["TheAudioDB"] = id
        ids["MusicBrainzArtist"] = record[target.kind == .artist ? "strMusicBrainzID" : "strMusicBrainzArtistID"]
        if target.kind == .album { ids["MusicBrainzReleaseGroup"] = record["strMusicBrainzID"] }
        let path = target.kind == .artist ? "artist" : "album"
        return MetadataEnrichmentResult(
            record: record, tracks: tracks, artwork: artwork, artworkURL: artworkURL, artworkFailed: artworkFailed,
            artworkUnavailable: target.needsArtwork && artworkURL == nil,
            tracksFailed: tracksFailed, requiresConfirmation: !confirmed,
            sourceURL: id.flatMap { URL(string: "https://www.theaudiodb.com/\(path)/\($0)") }, providerIDs: ids,
            retryAfter: retryNotBefore.map { max(0, $0.timeIntervalSinceNow) }
        )
    }

    /// Only controlled phase names and error identifiers are logged, never URLs or response content.
    static func logFailure(_ error: Error, phase: String) {
        let logger = Log.logger(.dataMetadataExtraction)
        if case let Failure.http(status) = error {
            logger.warning("Metadata enrichment failed: phase=\(phase, privacy: .public) http_status=\(status, privacy: .public)")
        } else {
            let error = error as NSError
            logger.warning(
                "Metadata enrichment failed: phase=\(phase, privacy: .public) domain=\(error.domain, privacy: .public) code=\(error.code, privacy: .public)"
            )
        }
    }

    private func request(_ endpoint: String, query: [String: String]) async throws -> Response {
        try Task.checkCancellation()
        if let retryNotBefore, retryNotBefore > Date() { throw Failure.throttled(retryNotBefore.timeIntervalSinceNow) }
        if let lastRequest {
            let remaining = interval - lastRequest.duration(to: clock.now)
            if remaining > .zero { try await Task.sleep(for: remaining) }
        }
        try Task.checkCancellation()
        // 123 is TheAudioDB's documented public v1 API key, not a private credential.
        var components = URLComponents(string: "https://www.theaudiodb.com/api/v1/json/123/" + endpoint)
        components?.queryItems = query.sorted { $0.key < $1.key }.map { URLQueryItem(name: $0.key, value: $0.value) }
        guard let url = components?.url else { throw Failure.invalidResponse }
        var request = URLRequest(url: url)
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        request.setValue("FonicHiFi/1.0", forHTTPHeaderField: "User-Agent")
        lastRequest = clock.now
        let data: Data
        do {
            data = try await transport(request, 2 * 1024 * 1024)
        } catch let Failure.throttled(delay) {
            retryNotBefore = Date().addingTimeInterval(delay)
            throw Failure.throttled(delay)
        }
        try Task.checkCancellation()
        return try JSONDecoder().decode(Response.self, from: data)
    }

    static func normalized(_ text: String?) -> String {
        (text ?? "").folding(options: [.caseInsensitive, .diacriticInsensitive], locale: Locale(identifier: "en_US_POSIX"))
            .split(whereSeparator: \.isWhitespace).joined(separator: " ")
    }

    static func artistMatches(_ name: String, record: AudioDBRecord) -> Bool {
        let names = [record["strArtist"], record["strArtistAlternate"]].compactMap { $0 }
        return names.contains { normalized($0) == normalized(name) }
    }

    private static func identityMatches(_ target: MetadataEnrichmentTarget, record: AudioDBRecord) -> Bool {
        if let id = target.providerIDs["TheAudioDB"], record[target.kind == .artist ? "idArtist" : "idAlbum"] != id { return false }
        if let id = target.providerIDs["MusicBrainzArtist"],
           record[target.kind == .artist ? "strMusicBrainzID" : "strMusicBrainzArtistID"] != id { return false }
        if target.kind == .album, let id = target.providerIDs["MusicBrainzReleaseGroup"], record["strMusicBrainzID"] != id { return false }
        if let barcode = target.barcode, let other = record["strUPCID"], barcode != other { return false }
        return true
    }

    static func retryDelay(_ value: String?, now: Date = Date()) -> TimeInterval {
        if let value, let seconds = TimeInterval(value) { return min(24 * 60 * 60, max(60, seconds)) }
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = TimeZone(secondsFromGMT: 0)
        formatter.dateFormat = "EEE, dd MMM yyyy HH:mm:ss zzz"
        return value.flatMap { formatter.date(from: $0) }.map { min(24 * 60 * 60, max(60, $0.timeIntervalSince(now))) } ?? 60
    }

    static func imageURL(_ text: String?) -> URL? {
        guard let text, var components = URLComponents(string: text),
              let host = components.host?.lowercased(),
              host == "theaudiodb.com" || host.hasSuffix(".theaudiodb.com"),
              components.user == nil, components.password == nil,
              components.port == nil || components.port == 443,
              components.scheme == "https" || components.scheme == "http" else { return nil }
        components.scheme = "https"
        return components.url
    }
}
