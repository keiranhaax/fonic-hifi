@testable import Fonic_HiFi
import Foundation
import SwiftData
import XCTest

/// Enrichment properties over generated targets, provider outcomes, checkpoints, and repairs.
final class EnrichmentPropertyTests: XCTestCase {
    // MARK: - P-ENR-01

    private enum RetryHeaderCase: CustomStringConvertible {
        case seconds(Int)
        case httpDate(offsetSeconds: Int)
        case invalid(String?)

        var description: String {
            switch self {
            case let .seconds(value): "seconds(\(value))"
            case let .httpDate(offset): "httpDate(+\(offset)s)"
            case let .invalid(text): "invalid(\(text ?? "nil"))"
            }
        }
    }

    /// P-ENR-01 (Retry-After parsing): retry delays follow the server hint without
    /// being shortened below it (within the 60 s floor and 24 h cap).
    @MainActor
    func testRetryDelayHonorsServerHintWithinBounds() async {
        let referenceDate = Date(timeIntervalSince1970: 1_750_000_000)
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = TimeZone(secondsFromGMT: 0)
        formatter.dateFormat = "EEE, dd MMM yyyy HH:mm:ss zzz"

        let rates = PropertyHitRates(["secondsInRange", "secondsClamped", "httpDate", "invalid"], minimumShare: 0.15)
        await forAll(cases: 160, { rng -> RetryHeaderCase in
            switch Int.random(in: 0 ... 3, using: &rng) {
            case 0:
                let inRangePool = [60, 120, 600, 3_600, 14_400, 86_400]
                let value = Bool.random(using: &rng)
                    ? inRangePool.pick(using: &rng)
                    : Int.random(in: 60 ... 86_400, using: &rng)
                return .seconds(value)
            case 1:
                let lowPool = [-30, 0, 15, 59]
                let highPool = [86_401, 100_000, 120_000]
                let value = if Bool.random(using: &rng) {
                    Bool.random(using: &rng) ? lowPool.pick(using: &rng) : Int.random(in: -600 ... 59, using: &rng)
                } else {
                    Bool.random(using: &rng) ? highPool.pick(using: &rng) : Int.random(in: 86_401 ... 200_000, using: &rng)
                }
                return .seconds(value)
            case 2:
                return .httpDate(offsetSeconds: Int.random(in: -600 ... 100_000, using: &rng))
            default:
                return .invalid([nil, "", "soon", "Fri, 99 Foo 2026 00:00:00 GMT", "NaN"].pick(using: &rng))
            }
        }) { input in
            rates.beginCase()
            switch input {
            case let .seconds(seconds):
                rates.hit("secondsInRange", when: seconds >= 60 && seconds <= 86_400)
                rates.hit("secondsClamped", when: seconds < 60 || seconds > 86_400)
                let delay = AudioDBClient.retryDelay(String(seconds), now: referenceDate)
                let expected = min(86_400.0, max(60.0, Double(seconds)))
                try require(delay == expected, "seconds \(seconds) gave \(delay), expected \(expected)")
                if seconds <= 86_400 {
                    try require(delay >= Double(seconds), "shortened server hint \(seconds) to \(delay)")
                }
            case let .httpDate(offset):
                rates.hit("httpDate")
                let targetDate = referenceDate.addingTimeInterval(TimeInterval(offset))
                let header = formatter.string(from: targetDate)
                let delay = AudioDBClient.retryDelay(header, now: referenceDate)
                let expected = min(86_400.0, max(60.0, Double(offset)))
                try require(abs(delay - expected) <= 1.0, "date offset \(offset) gave \(delay), expected \(expected)")
                if offset <= 86_400 {
                    try require(delay + 1.0 >= Double(offset), "shortened date hint \(offset) to \(delay)")
                }
            case let .invalid(text):
                rates.hit("invalid")
                let delay = AudioDBClient.retryDelay(text, now: referenceDate)
                try require(delay == 60.0, "invalid header \(text ?? "nil") gave \(delay)")
            }
        }
        rates.assertReached()
    }

    private enum ProviderFailureCase: CustomStringConvertible {
        case audioDBFails(albumCount: Int, throttleDelay: TimeInterval?)
        case musicBrainzFails(albumCount: Int, throttleDelay: TimeInterval?)
        case appleFails(albumCount: Int, throttleDelay: TimeInterval?)
        case allThrottled(albumCount: Int, audioDelay: TimeInterval, mbDelay: TimeInterval, appleDelay: TimeInterval)

        var description: String {
            switch self {
            case let .audioDBFails(count, delay): "audioDBFails(\(count), throttle=\(delay.map { Int($0) } ?? -1))"
            case let .musicBrainzFails(count, delay): "musicBrainzFails(\(count), throttle=\(delay.map { Int($0) } ?? -1))"
            case let .appleFails(count, delay): "appleFails(\(count), throttle=\(delay.map { Int($0) } ?? -1))"
            case let .allThrottled(count, a, m, p): "allThrottled(\(count), \(Int(a))/\(Int(m))/\(Int(p)))"
            }
        }
    }

    /// P-ENR-01: a failing or throttled provider never stops lookups for other targets
    /// or providers, and retry delays follow the server hint without being shortened.
    @MainActor
    func testFailingOrThrottledProviderNeverBlocksOtherProvidersOrTargetsAndHonorsRetryDelay() async throws {
        let schema = Schema(versionedSchema: SchemaV5.self)
        let rates = PropertyHitRates(
            ["audioDBFails", "musicBrainzFails", "appleFails", "allThrottled", "throttled", "outage"],
            minimumShare: 0.15
        )
        await forAll(cases: 64, { rng -> ProviderFailureCase in
            let branch = Int.random(in: 0 ... 3, using: &rng)
            let count = Int.random(in: 2 ... 4, using: &rng)
            let isThrottle = Bool.random(using: &rng)
            let delay: TimeInterval? = isThrottle ? TimeInterval(Int.random(in: 300 ... 14_400, using: &rng)) : nil
            switch branch {
            case 0:
                return .audioDBFails(albumCount: count, throttleDelay: delay)
            case 1:
                return .musicBrainzFails(albumCount: count, throttleDelay: delay)
            case 2:
                return .appleFails(albumCount: count, throttleDelay: delay)
            default:
                return .allThrottled(
                    albumCount: count,
                    audioDelay: TimeInterval(Int.random(in: 300 ... 14_400, using: &rng)),
                    mbDelay: TimeInterval(Int.random(in: 300 ... 14_400, using: &rng)),
                    appleDelay: TimeInterval(Int.random(in: 300 ... 14_400, using: &rng))
                )
            }
        }) { input in
            rates.beginCase()
            let directory = try makeEnrichmentTempDirectory(prefix: "enr01-prop")
            defer { try? FileManager.default.removeItem(at: directory) }
            let checkpointURL = directory.appendingPathComponent("checkpoints.json")

            let container = try ModelContainer(for: schema, configurations: [ModelConfiguration(isStoredInMemoryOnly: true)])
            let actor = TrackDataActor(modelContainer: container)
            let albumCount: Int
            switch input {
            case let .audioDBFails(c, _), let .musicBrainzFails(c, _), let .appleFails(c, _), let .allThrottled(c, _, _, _):
                albumCount = c
            }

            let seeded = try seedEnrichmentLibrary(
                in: container,
                albumCount: albumCount,
                confirmedAllProviders: true,
                prepopulateArtwork: true
            )

            let counts = ProviderRequestCounter()

            let audioClient = AudioDBClient(interval: .zero, checkpointURL: checkpointURL) { request, _ in
                await counts.record("audioDB")
                switch input {
                case let .audioDBFails(_, delay):
                    if let delay { throw AudioDBClient.Failure.throttled(delay) }
                    throw URLError(.timedOut)
                case let .allThrottled(_, audioDelay, _, _):
                    throw AudioDBClient.Failure.throttled(audioDelay)
                case .musicBrainzFails, .appleFails:
                    return try makeAudioDBSuccessJSON(for: request, seeded: seeded, includeThumb: false)
                }
            }

            let mbClient = MusicBrainzClient(interval: .zero) { request, _ in
                await counts.record("musicBrainz")
                switch input {
                case let .musicBrainzFails(_, delay):
                    if let delay { throw AudioDBClient.Failure.throttled(delay) }
                    throw URLError(.notConnectedToInternet)
                case let .allThrottled(_, _, mbDelay, _):
                    throw AudioDBClient.Failure.throttled(mbDelay)
                case .audioDBFails, .appleFails:
                    return try makeMusicBrainzSuccessJSON(for: request, seeded: seeded)
                }
            }

            let appleClient = MusicKitClient(
                lookup: { target in
                    await counts.record("apple")
                    switch input {
                    case let .appleFails(_, delay):
                        if let delay { throw AudioDBClient.Failure.throttled(delay) }
                        throw URLError(.cannotConnectToHost)
                    case let .allThrottled(_, _, _, appleDelay):
                        throw AudioDBClient.Failure.throttled(appleDelay)
                    case .audioDBFails, .musicBrainzFails:
                        return [makeMusicKitSuccessResult(for: target, seeded: seeded, artworkURL: nil)]
                    }
                },
                imageTransport: { _, _ in throw URLError(.notConnectedToInternet) },
                authorize: { .denied },
                accessCheck: { throw URLError(.notConnectedToInternet) }
            )

            let service = MetadataEnrichmentService(
                dataActor: actor, client: audioClient, musicBrainz: mbClient, musicKit: appleClient
            )
            service.setMusicBrainzEnabled(true)
            service.setMusicKitEnabled(true)
            service.setActive(true)
            service.setEnabled(true)
            try await waitUntilEnrichmentIdle(service)

            let targetsAfter = try await actor.metadataEnrichmentTargets()
            let recorded = await counts.snapshot()

            switch input {
            case let .audioDBFails(_, delay):
                rates.hit("audioDBFails")
                rates.hit("throttled", when: delay != nil)
                rates.hit("outage", when: delay == nil)
                try require((recorded["audioDB"] ?? 0) == 1, "failed AudioDB called \(recorded["audioDB"] ?? 0) times")
                try require((recorded["musicBrainz"] ?? 0) >= albumCount + 1, "MusicBrainz did not continue for all targets")
                try require((recorded["apple"] ?? 0) >= albumCount + 1, "Apple Music did not continue for all targets")
                let albums = try ModelContext(container).fetch(FetchDescriptor<Album>())
                try require(albums.allSatisfy { $0.label == "MB Label" }, "healthy provider did not enrich every album")
                if let delay {
                    let early = await audioClient.pendingTargets(targetsAfter, now: Date().addingTimeInterval(delay - 30))
                    let after = await audioClient.pendingTargets(targetsAfter, now: Date().addingTimeInterval(delay + 30))
                    try require(early.isEmpty, "retry delay shortened below AudioDB hint \(delay)")
                    try require(after.count == targetsAfter.count, "targets did not become due after AudioDB hint \(delay)")
                }

            case let .musicBrainzFails(_, delay):
                rates.hit("musicBrainzFails")
                rates.hit("throttled", when: delay != nil)
                rates.hit("outage", when: delay == nil)
                try require((recorded["musicBrainz"] ?? 0) == 1, "failed MusicBrainz called \(recorded["musicBrainz"] ?? 0) times")
                try require((recorded["audioDB"] ?? 0) >= albumCount + 1, "AudioDB did not continue for all targets")
                try require((recorded["apple"] ?? 0) >= albumCount + 1, "Apple Music did not continue for all targets")
                let albums = try ModelContext(container).fetch(FetchDescriptor<Album>())
                try require(albums.allSatisfy { $0.label == "AudioDB Label" }, "AudioDB did not enrich every album")
                if let delay {
                    let early = await audioClient.pendingTargets(targetsAfter, now: Date().addingTimeInterval(delay - 30))
                    let after = await audioClient.pendingTargets(targetsAfter, now: Date().addingTimeInterval(delay + 30))
                    try require(early.isEmpty, "retry delay shortened below MusicBrainz hint \(delay)")
                    try require(after.count == targetsAfter.count, "targets did not become due after MusicBrainz hint \(delay)")
                }

            case let .appleFails(_, delay):
                rates.hit("appleFails")
                rates.hit("throttled", when: delay != nil)
                rates.hit("outage", when: delay == nil)
                try require((recorded["apple"] ?? 0) == 1, "failed Apple Music called \(recorded["apple"] ?? 0) times")
                try require((recorded["audioDB"] ?? 0) >= albumCount + 1, "AudioDB did not continue for all targets")
                let albums = try ModelContext(container).fetch(FetchDescriptor<Album>())
                try require(albums.allSatisfy { $0.label == "MB Label" || $0.label == "AudioDB Label" }, "healthy providers did not enrich albums")
                if let delay {
                    let early = await audioClient.pendingTargets(targetsAfter, now: Date().addingTimeInterval(delay - 30))
                    let after = await audioClient.pendingTargets(targetsAfter, now: Date().addingTimeInterval(delay + 30))
                    try require(early.isEmpty, "retry delay shortened below Apple hint \(delay)")
                    try require(after.count == targetsAfter.count, "targets did not become due after Apple hint \(delay)")
                }

            case let .allThrottled(_, audioDelay, mbDelay, appleDelay):
                rates.hit("allThrottled")
                rates.hit("throttled")
                try require((recorded["audioDB"] ?? 0) == 1, "throttled AudioDB called \(recorded["audioDB"] ?? 0) times")
                try require((recorded["musicBrainz"] ?? 0) == 1, "throttled MusicBrainz called \(recorded["musicBrainz"] ?? 0) times")
                try require((recorded["apple"] ?? 0) == 1, "throttled Apple Music called \(recorded["apple"] ?? 0) times")
                let minDelay = min(audioDelay, min(mbDelay, appleDelay))
                let firstTarget = try XCTUnwrap(targetsAfter.first { $0.kind == .album })
                let early = await audioClient.pendingTargets([firstTarget], now: Date().addingTimeInterval(minDelay - 30))
                let after = await audioClient.pendingTargets([firstTarget], now: Date().addingTimeInterval(minDelay + 30))
                try require(early.isEmpty, "all-throttled retry shortened below min hint \(minDelay)")
                try require(after.count == 1, "all-throttled target did not become due after min hint \(minDelay)")
            }
        }
        rates.assertReached()
    }

    // MARK: - P-ENR-03

    private enum StopPointScenario: CustomStringConvertible {
        case passEnd(albumCount: Int)
        case cancellation(albumCount: Int, finishCount: Int)
        case providerOutage(albumCount: Int, finishCount: Int, isThrottle: Bool)
        case batchMidPass(albumCount: Int)

        var description: String {
            switch self {
            case let .passEnd(count): "passEnd(\(count))"
            case let .cancellation(count, finished): "cancellation(\(count), finish=\(finished))"
            case let .providerOutage(count, finished, throttle): "outage(\(count), finish=\(finished), throttle=\(throttle))"
            case let .batchMidPass(count): "batchMidPass(\(count))"
            }
        }
    }

    /// P-ENR-03: finished lookups are persisted at every stop point (batch of 20, pass end,
    /// cancellation, provider outage): the stored checkpoint file always contains every
    /// lookup that finished before the stop.
    @MainActor
    func testFinishedLookupsPersistAtEveryStopPoint() async throws {
        let schema = Schema(versionedSchema: SchemaV5.self)
        let rates = PropertyHitRates(["passEnd", "cancellation", "providerOutage", "batchMidPass"], minimumShare: 0.15)
        await forAll(cases: 32, { rng -> StopPointScenario in
            switch Int.random(in: 0 ... 3, using: &rng) {
            case 0:
                return .passEnd(albumCount: Int.random(in: 2 ... 5, using: &rng))
            case 1:
                let count = Int.random(in: 3 ... 6, using: &rng)
                // Total targets = 1 artist + count albums; finish 1...count before blocking on next.
                return .cancellation(albumCount: count, finishCount: Int.random(in: 1 ... count, using: &rng))
            case 2:
                let count = Int.random(in: 3 ... 6, using: &rng)
                return .providerOutage(
                    albumCount: count,
                    finishCount: Int.random(in: 1 ... count, using: &rng),
                    isThrottle: Bool.random(using: &rng)
                )
            default:
                // 21..23 albums => 22..24 targets (1 artist + albums) so target #21 crosses the 20-lookup batch flush.
                return .batchMidPass(albumCount: Int.random(in: 21 ... 23, using: &rng))
            }
        }) { input in
            rates.beginCase()
            let directory = try makeEnrichmentTempDirectory(prefix: "enr03-prop")
            defer { try? FileManager.default.removeItem(at: directory) }
            let checkpointURL = directory.appendingPathComponent("checkpoints.json")

            let container = try ModelContainer(for: schema, configurations: [ModelConfiguration(isStoredInMemoryOnly: true)])
            let actor = TrackDataActor(modelContainer: container)
            let albumCount: Int
            let blockOnTargetIndex: Int?
            let failOnTargetIndex: Int?
            let failWithThrottle: Bool

            switch input {
            case let .passEnd(count):
                rates.hit("passEnd")
                albumCount = count
                blockOnTargetIndex = nil
                failOnTargetIndex = nil
                failWithThrottle = false
            case let .cancellation(count, finished):
                rates.hit("cancellation")
                albumCount = count
                blockOnTargetIndex = finished
                failOnTargetIndex = nil
                failWithThrottle = false
            case let .providerOutage(count, finished, isThrottle):
                rates.hit("providerOutage")
                albumCount = count
                blockOnTargetIndex = nil
                failOnTargetIndex = finished
                failWithThrottle = isThrottle
            case let .batchMidPass(count):
                rates.hit("batchMidPass")
                albumCount = count
                blockOnTargetIndex = 20
                failOnTargetIndex = nil
                failWithThrottle = false
            }

            let seeded = try seedEnrichmentLibrary(
                in: container,
                albumCount: albumCount,
                confirmedAllProviders: true,
                prepopulateArtwork: true
            )
            let gate = EnrichmentTransportGate()
            let tracker = TargetStartTracker()

            let client = AudioDBClient(interval: .zero, checkpointURL: checkpointURL) { request, _ in
                let path = request.url?.lastPathComponent ?? ""
                if path == "artist.php" || path == "search.php" || path == "searchalbum.php" {
                    let startedIndex = await tracker.recordTargetStart()
                    if let failOnTargetIndex, startedIndex == failOnTargetIndex {
                        if failWithThrottle {
                            throw AudioDBClient.Failure.throttled(900)
                        }
                        throw URLError(.notConnectedToInternet)
                    }
                    if let blockOnTargetIndex, startedIndex == blockOnTargetIndex {
                        try await gate.arriveAndWait()
                        try Task.checkCancellation()
                    }
                }
                return try makeAudioDBSuccessJSON(for: request, seeded: seeded, includeThumb: false)
            }

            let service = MetadataEnrichmentService(
                dataActor: actor,
                client: client,
                musicBrainz: offlineMusicBrainzClient(),
                musicKit: offlineMusicKitClient()
            )
            service.setActive(true)
            service.setEnabled(true)

            let expectedPersistedCount: Int
            switch input {
            case let .passEnd(count):
                try await waitUntilEnrichmentIdle(service)
                expectedPersistedCount = count + 1

            case let .providerOutage(_, finished, isThrottle):
                try await waitUntilEnrichmentIdle(service)
                // When throttled, target `finished` itself is also checkpointed with the throttle delay.
                expectedPersistedCount = isThrottle ? finished + 1 : finished

            case let .cancellation(_, finished):
                do {
                    try await gate.waitUntilArrived()
                } catch {
                    await gate.release()
                    service.setActive(false)
                    throw error
                }
                service.setActive(false)
                await gate.release()
                try await waitUntilEnrichmentIdle(service)
                expectedPersistedCount = finished

            case .batchMidPass:
                do {
                    try await gate.waitUntilArrived()
                } catch {
                    await gate.release()
                    service.setActive(false)
                    throw error
                }
                // While STILL blocked mid-pass on target index 20, the first 20 finished targets must already be on disk.
                let midTargets = try await actor.metadataEnrichmentTargets()
                let midOrdered = midTargets.filter { $0.kind == .album } + midTargets.filter { $0.kind == .artist }
                let midDiskClient = offlineAudioDBClient(checkpointURL: checkpointURL)
                await midDiskClient.setCheckpointScope("audiodb-v2|mb=false|apple=false")
                let midPendingKeys = Set(await midDiskClient.pendingTargets(midTargets).map(\.cacheKey))
                service.setActive(false)
                await gate.release()
                try await waitUntilEnrichmentIdle(service)
                for target in midOrdered.prefix(20) {
                    try require(!midPendingKeys.contains(target.cacheKey), "batch-20 target \(target.cacheKey) missing on disk mid-pass")
                }
                expectedPersistedCount = 20
            }

            let finalTargets = try await actor.metadataEnrichmentTargets()
            let orderedFinalTargets = finalTargets.filter { $0.kind == .album } + finalTargets.filter { $0.kind == .artist }
            let reloadedClient = offlineAudioDBClient(checkpointURL: checkpointURL)
            await reloadedClient.setCheckpointScope("audiodb-v2|mb=false|apple=false")
            let pendingKeys = Set(await reloadedClient.pendingTargets(finalTargets).map(\.cacheKey))
            for target in orderedFinalTargets.prefix(expectedPersistedCount) {
                try require(!pendingKeys.contains(target.cacheKey), "finished target \(target.cacheKey) lost after \(input)")
            }
        }
        rates.assertReached()
    }

    // MARK: - P-ENR-04

    private enum CarryMutation: CustomStringConvertible {
        case fillOnly
        case changeExistingNumber
        case changeYear
        case changeNeedsArtwork
        case changeSongTitle
        case addSong

        var description: String {
            switch self {
            case .fillOnly: "fillOnly"
            case .changeExistingNumber: "changeExistingNumber"
            case .changeYear: "changeYear"
            case .changeNeedsArtwork: "changeNeedsArtwork"
            case .changeSongTitle: "changeSongTitle"
            case .addSong: "addSong"
            }
        }
    }

    private struct CarryCase: CustomStringConvertible {
        let songs: [MetadataEnrichmentTarget.Song]
        let fills: [(number: Int?, disc: Int?, totalTracks: Int?)]
        let mutation: CarryMutation
        let hasReviewCandidate: Bool

        var description: String {
            "songs=\(songs.count) mutation=\(mutation) review=\(hasReviewCandidate)"
        }
    }

    /// P-ENR-04 (pure & checkpoint carry): carrying checkpoints accepts targets whose only
    /// change is filling empty song numbers/discs/totals (keeping both pre- and post-write
    /// signatures off the due list, along with any review candidate), and rejects all other edits.
    @MainActor
    func testCheckpointCarryAcceptsOnlyEmptyNumberFillsAndRejectsOtherEdits() async throws {
        let rates = PropertyHitRates(
            ["fillOnly", "changeExistingNumber", "changeYear", "changeNeedsArtwork", "changeSongTitle", "addSong"],
            minimumShare: 0.1
        )
        await forAll(cases: 120, { rng -> CarryCase in
            let songCount = Int.random(in: 1 ... 4, using: &rng)
            var songs: [MetadataEnrichmentTarget.Song] = []
            var fills: [(number: Int?, disc: Int?, totalTracks: Int?)] = []
            for index in 0 ..< songCount {
                let hasNum = Bool.random(using: &rng)
                let hasDisc = Bool.random(using: &rng)
                let hasTotal = Bool.random(using: &rng)
                let song = MetadataEnrichmentTarget.Song(
                    id: UUID.random(using: &rng),
                    title: "Track \(index + 1)",
                    artist: "Artist",
                    number: hasNum ? index + 1 : nil,
                    duration: 180 + Double(index * 10),
                    disc: hasDisc ? 1 : nil,
                    totalTracks: hasTotal ? songCount : nil
                )
                songs.append(song)
                fills.append((
                    number: hasNum ? nil : index + 1,
                    disc: hasDisc ? nil : 1,
                    totalTracks: hasTotal ? nil : songCount
                ))
            }
            // Guarantee at least one empty field for fillOnly and at least one filled number for changeExistingNumber.
            let mutation: CarryMutation = [.fillOnly, .changeExistingNumber, .changeYear, .changeNeedsArtwork, .changeSongTitle, .addSong]
                .pick(using: &rng)
            if mutation == .fillOnly, songs.allSatisfy({ $0.number != nil && $0.disc != nil && $0.totalTracks != nil }) {
                let first = songs[0]
                songs[0] = MetadataEnrichmentTarget.Song(
                    id: first.id, title: first.title, artist: first.artist,
                    number: nil, duration: first.duration, disc: first.disc, totalTracks: first.totalTracks
                )
                fills[0].number = 1
            } else if mutation == .changeExistingNumber, songs.allSatisfy({ $0.number == nil }) {
                let first = songs[0]
                songs[0] = MetadataEnrichmentTarget.Song(
                    id: first.id, title: first.title, artist: first.artist,
                    number: 1, duration: first.duration, disc: first.disc, totalTracks: first.totalTracks
                )
                fills[0].number = nil
            }
            return CarryCase(songs: songs, fills: fills, mutation: mutation, hasReviewCandidate: Bool.random(using: &rng))
        }) { input in
            rates.beginCase()
            rates.hit(input.mutation.description)

            let directory = try makeEnrichmentTempDirectory(prefix: "enr04-carry")
            defer { try? FileManager.default.removeItem(at: directory) }
            let checkpointURL = directory.appendingPathComponent("checkpoints.json")

            let albumID = UUID()
            let original = MetadataEnrichmentTarget(
                id: albumID, kind: .album, artist: "Artist", title: "Album", year: 2020,
                needsArtwork: true, songs: input.songs
            )

            let candidate: MetadataEnrichmentTarget
            switch input.mutation {
            case .fillOnly:
                let tags = Dictionary(uniqueKeysWithValues: zip(input.songs, input.fills).map { song, fill in
                    (song.id, EmbeddedTagValues(trackNumber: fill.number, totalTracks: fill.totalTracks, discNumber: fill.disc))
                })
                candidate = original.fillingSongNumbers(from: tags)
            case .changeExistingNumber:
                var mutatedSongs = input.songs
                if let idx = mutatedSongs.firstIndex(where: { $0.number != nil }) {
                    let s = mutatedSongs[idx]
                    mutatedSongs[idx] = MetadataEnrichmentTarget.Song(
                        id: s.id, title: s.title, artist: s.artist,
                        number: (s.number ?? 1) + 10, duration: s.duration, disc: s.disc, totalTracks: s.totalTracks
                    )
                }
                candidate = MetadataEnrichmentTarget(
                    id: albumID, kind: .album, artist: "Artist", title: "Album", year: 2020,
                    needsArtwork: true, songs: mutatedSongs
                )
            case .changeYear:
                candidate = MetadataEnrichmentTarget(
                    id: albumID, kind: .album, artist: "Artist", title: "Album", year: 2021,
                    needsArtwork: true, songs: input.songs
                )
            case .changeNeedsArtwork:
                candidate = MetadataEnrichmentTarget(
                    id: albumID, kind: .album, artist: "Artist", title: "Album", year: 2020,
                    needsArtwork: false, songs: input.songs
                )
            case .changeSongTitle:
                var mutatedSongs = input.songs
                let s = mutatedSongs[0]
                mutatedSongs[0] = MetadataEnrichmentTarget.Song(
                    id: s.id, title: s.title + " (Remix)", artist: s.artist,
                    number: s.number, duration: s.duration, disc: s.disc, totalTracks: s.totalTracks
                )
                candidate = MetadataEnrichmentTarget(
                    id: albumID, kind: .album, artist: "Artist", title: "Album", year: 2020,
                    needsArtwork: true, songs: mutatedSongs
                )
            case .addSong:
                var mutatedSongs = input.songs
                mutatedSongs.append(MetadataEnrichmentTarget.Song(
                    id: UUID(), title: "Bonus", artist: "Artist", number: input.songs.count + 1, duration: 90
                ))
                candidate = MetadataEnrichmentTarget(
                    id: albumID, kind: .album, artist: "Artist", title: "Album", year: 2020,
                    needsArtwork: true, songs: mutatedSongs
                )
            }

            let expectedFillOnly = input.mutation == .fillOnly
            try require(candidate.onlyFillsSongNumbers(of: original) == expectedFillOnly, "onlyFillsSongNumbers mismatch for \(input.mutation)")

            let reviewCandidate: ReviewCandidate? = input.hasReviewCandidate
                ? ReviewCandidate(MetadataEnrichmentResult(
                    record: AudioDBRecord(values: ["strArtist": "Artist", "strAlbum": "Album"]),
                    tracks: [], artwork: nil, artworkURL: nil, artworkFailed: false,
                    requiresConfirmation: true, source: "TheAudioDB", providerIDs: ["TheAudioDB": "9001"]
                ))
                : nil

            let client = offlineAudioDBClient(checkpointURL: checkpointURL)
            await client.setCheckpointScope("audiodb-v2|mb=false|apple=false")
            await client.recordAttempts([LookupCheckpoint(target: original, retryIn: 7 * 24 * 60 * 60, reviewCandidate: reviewCandidate)])
            await client.carryCheckpoints(from: [original], to: [candidate])

            let reloaded = offlineAudioDBClient(checkpointURL: checkpointURL)
            await reloaded.setCheckpointScope("audiodb-v2|mb=false|apple=false")
            let pendingOriginal = await reloaded.pendingTargets([original])
            let pendingCandidate = await reloaded.pendingTargets([candidate])

            if expectedFillOnly {
                try require(pendingOriginal.isEmpty, "pre-write signature became due after fillOnly carry")
                try require(pendingCandidate.isEmpty, "post-write signature became due after fillOnly carry")
                let restored = await reloaded.reviewCandidates(for: [candidate])
                try require(restored[candidate.cacheKey] == reviewCandidate, "review candidate not preserved across carry")
            } else {
                try require(pendingOriginal.isEmpty, "rejected carry unexpectedly dropped original checkpoint")
                try require(pendingCandidate.count == 1, "non-fill mutation \(input.mutation) should have become due")
            }
        }
        rates.assertReached()
    }

    /// P-ENR-04 (end-to-end per-batch backfill): a backfill that fills song numbers carries
    /// checkpoints per batch before writing, so albums stay off the due list both mid-pass
    /// and after the backfill completes.
    @MainActor
    func testBackfillCarriesCheckpointsPerBatchBeforeWritingSoAlbumsStayOffDueList() async throws {
        let schema = Schema(versionedSchema: SchemaV5.self)
        await forAll(cases: 16, { rng -> (albumCount: Int, batchSize: Int) in
            (Int.random(in: 2 ... 4, using: &rng), Int.random(in: 1 ... 2, using: &rng))
        }) { input in
            let directory = try makeEnrichmentTempDirectory(prefix: "enr04-e2e")
            defer { try? FileManager.default.removeItem(at: directory) }
            let checkpointURL = directory.appendingPathComponent("checkpoints.json")

            let suiteName = "EnrichmentPropertyTests.Carry.\(UUID().uuidString)"
            let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
            defer { defaults.removePersistentDomain(forName: suiteName) }

            let container = try ModelContainer(for: schema, configurations: [ModelConfiguration(isStoredInMemoryOnly: true)])
            let setup = ModelContext(container)
            var trackPaths: [String] = []
            for albumIndex in 0 ..< input.albumCount {
                let url = URL(filePath: "/enr04/\(UUID().uuidString)-\(albumIndex).flac")
                let track = Track(
                    url: url, title: "Song \(albumIndex)", artist: "Artist", album: "Album \(albumIndex)",
                    audioFormat: "FLAC", duration: 180
                )
                track.dateAdded = Date(timeIntervalSince1970: TimeInterval(albumIndex + 1))
                setup.insert(track)
                let album = Album(title: "Album \(albumIndex)", albumArtist: "Artist")
                setup.insert(album)
                trackPaths.append(url.path)
            }
            let artist = Artist(name: "Artist")
            setup.insert(artist)
            try setup.save()

            let actor = TrackDataActor(modelContainer: container)
            let client = offlineAudioDBClient(checkpointURL: checkpointURL)
            await client.setCheckpointScope("audiodb-v2|mb=false|apple=false")
            let initialTargets = try await actor.metadataEnrichmentTargets()
            for target in initialTargets {
                await client.recordAttempt(target, retryIn: 7 * 24 * 60 * 60)
            }

            let service = MetadataEnrichmentService(
                dataActor: actor,
                client: client,
                musicBrainz: offlineMusicBrainzClient(),
                musicKit: offlineMusicKitClient()
            )
            service.setEnabled(true)

            let blockPath = input.batchSize < trackPaths.count ? trackPaths[input.batchSize] : nil
            let gate = EnrichmentTransportGate()
            let reader = NumberFillTagReader(blockPath: blockPath, gate: gate)

            let repairTask = Task {
                await ImportedMetadataRepair(
                    trackDataActor: actor, tagReader: reader, checkpointCarrier: service,
                    defaults: defaults, batchSize: input.batchSize
                ).runIfNeeded()
            }

            if blockPath != nil {
                do {
                    try await gate.waitUntilArrived()
                } catch {
                    await gate.release()
                    repairTask.cancel()
                    _ = await repairTask.value
                    throw error
                }
                // Mid-pass: batch 0 is written, batch 1 is blocked; zero albums may be due.
                let midTargets = try await actor.metadataEnrichmentTargets()
                let midPending = await client.pendingTargets(midTargets)
                await gate.release()
                try require(midPending.isEmpty, "mid-pass backfill made \(midPending.count) targets due")
            }

            _ = await repairTask.value
            let afterTargets = try await actor.metadataEnrichmentTargets()
            let afterPending = await client.pendingTargets(afterTargets)
            try require(afterPending.isEmpty, "post-backfill made \(afterPending.count) targets due")
            let persistedTracks = try ModelContext(container).fetch(FetchDescriptor<Track>())
            try require(persistedTracks.allSatisfy { $0.trackNumber == 1 && $0.discNumber == 1 }, "backfill did not fill song numbers")
        }
    }

    // MARK: - P-ENR-06

    private enum ReviewResolution: CustomStringConvertible {
        case accept
        case reject
        case targetYearChanged
        case targetArtworkAdded
        case scopeChanged

        var description: String {
            switch self {
            case .accept: "accept"
            case .reject: "reject"
            case .targetYearChanged: "targetYearChanged"
            case .targetArtworkAdded: "targetArtworkAdded"
            case .scopeChanged: "scopeChanged"
            }
        }
    }

    private struct ReviewCase: CustomStringConvertible {
        let isArtist: Bool
        let resolution: ReviewResolution
        let providerID: String
        let country: String
        let label: String

        var description: String {
            "kind=\(isArtist ? "artist" : "album") resolution=\(resolution) id=\(providerID)"
        }
    }

    /// P-ENR-06: a pending review suggestion is stored with its checkpoint, restored while
    /// the target and scope are unchanged, invalidated if target or scope changes, and
    /// cleared from disk on accept or reject.
    @MainActor
    func testReviewSuggestionPersistsWithCheckpointRestoresUnchangedAndClearsOnResolution() async throws {
        let schema = Schema(versionedSchema: SchemaV5.self)
        let rates = PropertyHitRates(
            ["artist", "album", "accept", "reject", "targetYearChanged", "targetArtworkAdded", "scopeChanged"],
            minimumShare: 0.1,
            relaxed: ["targetYearChanged": 0.05]
        )
        await forAll(cases: 40, { rng -> ReviewCase in
            let isArtist = Bool.random(using: &rng)
            var choices: [ReviewResolution] = [.accept, .reject, .targetArtworkAdded, .scopeChanged]
            if !isArtist { choices.append(.targetYearChanged) }
            return ReviewCase(
                isArtist: isArtist,
                resolution: choices.pick(using: &rng),
                providerID: String(Int.random(in: 1000 ... 9999, using: &rng)),
                country: ["UK", "US", "JP", "DE"].pick(using: &rng),
                label: ["Warp", "4AD", "Ninja Tune", "Sub Pop"].pick(using: &rng)
            )
        }) { input in
            rates.beginCase()
            rates.hit("artist", when: input.isArtist)
            rates.hit("album", when: !input.isArtist)
            rates.hit(input.resolution.description)

            let directory = try makeEnrichmentTempDirectory(prefix: "enr06-prop")
            defer { try? FileManager.default.removeItem(at: directory) }
            let checkpointURL = directory.appendingPathComponent("checkpoints.json")

            let container = try ModelContainer(for: schema, configurations: [ModelConfiguration(isStoredInMemoryOnly: true)])
            let setup = ModelContext(container)
            let artistName = "Boards of Canada"
            let albumTitle = "Geogaddi"
            let artist = Artist(name: artistName)
            setup.insert(artist)
            let album = Album(title: albumTitle, albumArtist: artistName)
            album.year = 2002
            setup.insert(album)
            let track = Track(
                url: URL(filePath: "/enr06/\(UUID().uuidString).flac"),
                title: "Music Is Math", artist: artistName, album: albumTitle, audioFormat: "FLAC", duration: 321
            )
            setup.insert(track)
            try setup.save()

            let actor = TrackDataActor(modelContainer: container)
            let audioClient = AudioDBClient(interval: .zero, checkpointURL: checkpointURL) { request, _ in
                let path = request.url?.lastPathComponent ?? ""
                if path == "search.php" {
                    let body: [String: Any] = input.isArtist
                        ? ["artists": [["idArtist": input.providerID, "strArtist": artistName, "strCountry": input.country]]]
                        : ["artists": NSNull()]
                    return try JSONSerialization.data(withJSONObject: body)
                }
                if path == "searchalbum.php" {
                    let body: [String: Any] = input.isArtist
                        ? ["album": NSNull()]
                        : ["album": [[
                            "idAlbum": input.providerID,
                            "strArtist": artistName,
                            "strAlbum": albumTitle,
                            "intYearReleased": "2002",
                            "strLabel": input.label,
                            "strCountry": input.country,
                        ]]]
                    return try JSONSerialization.data(withJSONObject: body)
                }
                return Data("{\"track\":[]}".utf8)
            }

            let initialService = MetadataEnrichmentService(
                dataActor: actor,
                client: audioClient,
                musicBrainz: offlineMusicBrainzClient(),
                musicKit: offlineMusicKitClient()
            )
            initialService.setActive(true)
            initialService.setEnabled(true)
            try await waitUntilEnrichmentIdle(initialService)

            // Simulate relaunch: fresh client + service whose transport MUST NOT be touched during refreshReviewItems().
            let offlineClient = offlineAudioDBClient(checkpointURL: checkpointURL)
            let relaunched = MetadataEnrichmentService(
                dataActor: actor,
                client: offlineClient,
                musicBrainz: offlineMusicBrainzClient(),
                musicKit: offlineMusicKitClient()
            )
            await relaunched.refreshReviewItems()

            let targetKind: MetadataEnrichmentTarget.Kind = input.isArtist ? .artist : .album
            let restoredItem = try XCTUnwrap(relaunched.reviewItems.first { $0.target.kind == targetKind })
            let candidate = try XCTUnwrap(restoredItem.candidate, "review suggestion not restored after relaunch")
            try require(candidate.providerIDs["TheAudioDB"] == input.providerID, "restored wrong provider ID")
            try require(candidate.record["strCountry"] == input.country, "restored wrong country detail")
            if !input.isArtist {
                try require(candidate.record["strLabel"] == input.label, "restored wrong label detail")
            }

            switch input.resolution {
            case .accept:
                // Confirming clears the stored candidate on disk and persists the confirmed provider ID.
                let confirmClient = offlineAudioDBClient(checkpointURL: checkpointURL)
                let confirmService = MetadataEnrichmentService(
                    dataActor: actor,
                    client: confirmClient,
                    musicBrainz: offlineMusicBrainzClient(),
                    musicKit: offlineMusicKitClient()
                )
                confirmService.setActive(true)
                confirmService.setEnabled(true)
                try await waitUntilEnrichmentIdle(confirmService)
                await confirmService.refreshReviewItems()
                let item = try XCTUnwrap(confirmService.reviewItems.first { $0.target.kind == targetKind })
                await confirmService.confirm(item)
                try await waitUntilEnrichmentIdle(confirmService)

                let postDisk = offlineAudioDBClient(checkpointURL: checkpointURL)
                await postDisk.setCheckpointScope("audiodb-v2|mb=false|apple=false")
                let refreshedTargets = try await actor.metadataEnrichmentTargets()
                let remaining = await postDisk.reviewCandidates(for: refreshedTargets)
                try require(remaining[item.id] == nil, "accepted suggestion was not cleared from disk")
                let targetAfter = try XCTUnwrap(refreshedTargets.first { $0.cacheKey == item.id })
                try require(targetAfter.providerIDs["TheAudioDB"] == input.providerID, "accepted ID not saved")

            case .reject:
                await relaunched.reject(restoredItem)
                let postDisk = offlineAudioDBClient(checkpointURL: checkpointURL)
                await postDisk.setCheckpointScope("audiodb-v2|mb=false|apple=false")
                let refreshedTargets = try await actor.metadataEnrichmentTargets()
                let remaining = await postDisk.reviewCandidates(for: refreshedTargets)
                try require(remaining[restoredItem.id] == nil, "rejected suggestion was not cleared from disk")
                let targetAfter = try XCTUnwrap(refreshedTargets.first { $0.cacheKey == restoredItem.id })
                try require(targetAfter.rejectedIDs.contains("TheAudioDB:" + input.providerID), "rejected ID not persisted")

            case .targetYearChanged:
                let editContext = ModelContext(container)
                let fetchedAlbum = try XCTUnwrap(editContext.fetch(FetchDescriptor<Album>()).first)
                fetchedAlbum.year = 2003
                try editContext.save()
                await relaunched.refreshReviewItems()
                let itemAfter = try XCTUnwrap(relaunched.reviewItems.first { $0.target.kind == .album })
                try require(itemAfter.candidate == nil, "stale suggestion restored after album year changed")

            case .targetArtworkAdded:
                let editContext = ModelContext(container)
                if input.isArtist {
                    let fetchedArtist = try XCTUnwrap(editContext.fetch(FetchDescriptor<Artist>()).first)
                    fetchedArtist.artwork = Data([9, 8, 7])
                } else {
                    let fetchedAlbum = try XCTUnwrap(editContext.fetch(FetchDescriptor<Album>()).first)
                    fetchedAlbum.artwork = Data([9, 8, 7])
                }
                try editContext.save()
                await relaunched.refreshReviewItems()
                let itemAfter = try XCTUnwrap(relaunched.reviewItems.first { $0.target.kind == targetKind })
                try require(itemAfter.candidate == nil, "stale suggestion restored after artwork need changed")

            case .scopeChanged:
                relaunched.setMusicBrainzEnabled(true)
                await relaunched.refreshReviewItems()
                let itemAfter = try XCTUnwrap(relaunched.reviewItems.first { $0.target.kind == targetKind })
                try require(itemAfter.candidate == nil, "stale suggestion restored after checkpoint scope changed")
            }
        }
        rates.assertReached()
    }

    // MARK: - P-ENR-07

    private enum ArtworkOutcomeCase: CustomStringConvertible {
        case audioDBMissingThumb(isArtist: Bool, blankText: String?)
        case audioDBDownloadFailure(isArtist: Bool, httpStatus: Int?)
        case musicBrainzCover404
        case musicBrainzCoverNoApprovedFront(reason: Int)
        case musicBrainzCoverFailure(httpStatus: Int?)
        case appleMissingArtwork
        case appleDownloadFailure(httpStatus: Int?)

        var isUnavailableNotFailure: Bool {
            switch self {
            case .audioDBMissingThumb, .musicBrainzCover404, .musicBrainzCoverNoApprovedFront, .appleMissingArtwork:
                true
            case .audioDBDownloadFailure, .musicBrainzCoverFailure, .appleDownloadFailure:
                false
            }
        }

        var description: String {
            switch self {
            case let .audioDBMissingThumb(artist, text): "audioDBMissing(artist=\(artist), text=\(text ?? "nil"))"
            case let .audioDBDownloadFailure(artist, code): "audioDBFail(artist=\(artist), status=\(code ?? -1))"
            case .musicBrainzCover404: "mbCover404"
            case let .musicBrainzCoverNoApprovedFront(reason): "mbNoApprovedFront(\(reason))"
            case let .musicBrainzCoverFailure(code): "mbCoverFail(status=\(code ?? -1))"
            case .appleMissingArtwork: "appleMissingArtwork"
            case let .appleDownloadFailure(code): "appleFail(status=\(code ?? -1))"
            }
        }
    }

    /// P-ENR-07: provider outcomes meaning "no artwork exists" (no image, 404, no approved
    /// cover, no artwork in match) never count as failed downloads and keep the normal 7-day
    /// retry schedule, whereas true download/decode errors set `artworkFailed` and retry hourly.
    @MainActor
    func testMissingArtworkOutcomesNeverCountAsFailuresOrShortenSchedule() async throws {
        let schema = Schema(versionedSchema: SchemaV5.self)
        let rates = PropertyHitRates(
            ["audioDBUnavailable", "mbUnavailable", "appleUnavailable", "audioDBFailure", "mbFailure", "appleFailure"],
            minimumShare: 0.1
        )
        await forAll(cases: 60, { rng -> ArtworkOutcomeCase in
            switch Int.random(in: 0 ... 5, using: &rng) {
            case 0:
                return .audioDBMissingThumb(isArtist: Bool.random(using: &rng), blankText: [nil, "", "   "].pick(using: &rng))
            case 1:
                return .audioDBDownloadFailure(isArtist: Bool.random(using: &rng), httpStatus: [nil, 500, 503, 200].pick(using: &rng))
            case 2:
                return Bool.random(using: &rng)
                    ? .musicBrainzCover404
                    : .musicBrainzCoverNoApprovedFront(reason: Int.random(in: 0 ... 3, using: &rng))
            case 3:
                return .musicBrainzCoverFailure(httpStatus: [nil, 500, 503].pick(using: &rng))
            case 4:
                return .appleMissingArtwork
            default:
                return .appleDownloadFailure(httpStatus: [nil, 503, 200].pick(using: &rng))
            }
        }) { input in
            rates.beginCase()
            switch input {
            case .audioDBMissingThumb: rates.hit("audioDBUnavailable")
            case .musicBrainzCover404, .musicBrainzCoverNoApprovedFront: rates.hit("mbUnavailable")
            case .appleMissingArtwork: rates.hit("appleUnavailable")
            case .audioDBDownloadFailure: rates.hit("audioDBFailure")
            case .musicBrainzCoverFailure: rates.hit("mbFailure")
            case .appleDownloadFailure: rates.hit("appleFailure")
            }

            let releaseID = UUID().uuidString.lowercased()
            let artistMBID = UUID().uuidString.lowercased()
            let song = MetadataEnrichmentTarget.Song(
                id: UUID(), title: "Track One", artist: "Artist", number: 1, duration: 200, disc: 1, totalTracks: 1
            )
            let albumTarget = MetadataEnrichmentTarget(
                id: UUID(), kind: .album, artist: "Artist", title: "Album", year: 2020,
                needsArtwork: true, songs: [song],
                providerIDs: [
                    "TheAudioDB": "5001",
                    "MusicBrainzRelease": releaseID,
                    "AppleMusicAlbum": "7001",
                ]
            )
            let artistTarget = MetadataEnrichmentTarget(
                id: UUID(), kind: .artist, artist: "Artist", title: "", year: nil,
                needsArtwork: true, songs: [],
                providerIDs: ["TheAudioDB": "4001", "MusicBrainzArtist": artistMBID]
            )

            // 1. Verify direct client-level artwork flags.
            let directResult: MetadataEnrichmentResult?
            switch input {
            case let .audioDBMissingThumb(isArtist, blankText):
                let target = isArtist ? artistTarget : albumTarget
                let client = AudioDBClient(interval: .zero, checkpointURL: nil) { request, _ in
                    let path = request.url?.lastPathComponent ?? ""
                    if path == "artist.php" {
                        var obj: [String: String] = [
                            "idArtist": "4001",
                            "strArtist": "Artist",
                            "strMusicBrainzID": artistMBID,
                        ]
                        if let blankText { obj["strArtistThumb"] = blankText }
                        return try JSONSerialization.data(withJSONObject: ["artists": [obj]])
                    }
                    if path == "searchalbum.php" {
                        var obj: [String: String] = ["idAlbum": "5001", "strArtist": "Artist", "strAlbum": "Album"]
                        if let blankText { obj["strAlbumThumb"] = blankText }
                        return try JSONSerialization.data(withJSONObject: ["album": [obj]])
                    }
                    return Data("{\"track\":[]}".utf8)
                }
                directResult = try await client.fetch(target)

            case let .audioDBDownloadFailure(isArtist, httpStatus):
                let target = isArtist ? artistTarget : albumTarget
                let client = AudioDBClient(interval: .zero, checkpointURL: nil) { request, _ in
                    let path = request.url?.lastPathComponent ?? ""
                    if path == "cover.jpg" {
                        if let httpStatus {
                            if httpStatus == 200 { return Data("not-an-image".utf8) }
                            throw AudioDBClient.Failure.http(httpStatus)
                        }
                        throw URLError(.networkConnectionLost)
                    }
                    if path == "artist.php" {
                        return try JSONSerialization.data(withJSONObject: [
                            "artists": [[
                                "idArtist": "4001",
                                "strArtist": "Artist",
                                "strMusicBrainzID": artistMBID,
                                "strArtistThumb": "https://www.theaudiodb.com/images/cover.jpg",
                            ]],
                        ])
                    }
                    if path == "searchalbum.php" {
                        return try JSONSerialization.data(withJSONObject: [
                            "album": [[
                                "idAlbum": "5001",
                                "strArtist": "Artist",
                                "strAlbum": "Album",
                                "strAlbumThumb": "https://www.theaudiodb.com/images/cover.jpg",
                            ]],
                        ])
                    }
                    return Data("{\"track\":[]}".utf8)
                }
                directResult = try await client.fetch(target)

            case .musicBrainzCover404, .musicBrainzCoverNoApprovedFront, .musicBrainzCoverFailure:
                let client = MusicBrainzClient(interval: .zero) { request, _ in
                    if request.url?.host == "coverartarchive.org" {
                        switch input {
                        case .musicBrainzCover404:
                            throw AudioDBClient.Failure.http(404)
                        case let .musicBrainzCoverNoApprovedFront(reason):
                            let images: [[String: Any]] = switch reason {
                            case 0: []
                            case 1: [["front": false, "approved": true, "thumbnails": ["500": "https://archive.org/download/cover.jpg"]]]
                            case 2: [["front": true, "approved": false, "thumbnails": ["500": "https://archive.org/download/cover.jpg"]]]
                            default: [["front": true, "approved": true, "thumbnails": ["250": "https://archive.org/download/cover.jpg"]]]
                            }
                            return try JSONSerialization.data(withJSONObject: ["images": images])
                        case let .musicBrainzCoverFailure(httpStatus):
                            if let httpStatus { throw AudioDBClient.Failure.http(httpStatus) }
                            throw URLError(.timedOut)
                        default:
                            throw AudioDBClient.Failure.http(404)
                        }
                    }
                    return try makeSingleReleaseMBJSON(releaseID: releaseID, artistMBID: artistMBID, title: "Album", artist: "Artist")
                }
                directResult = try await client.fetch(albumTarget)

            case .appleMissingArtwork, .appleDownloadFailure:
                let artworkURL: URL? = switch input {
                case .appleMissingArtwork: nil
                case .appleDownloadFailure: URL(string: "https://is1-ssl.mzstatic.com/image/thumb/cover.jpg")
                default: nil
                }
                let client = MusicKitClient(
                    lookup: { _ in
                        [MetadataEnrichmentResult(
                            record: AudioDBRecord(values: ["strArtist": "Artist", "strAlbum": "Album", "strLabel": "Apple Label"]),
                            tracks: [AudioDBRecord(values: [
                                "strTrack": "Track One", "strArtist": "Artist",
                                "intTrackNumber": "1", "intCD": "1", "intTotalTracks": "1", "intDuration": "200000",
                            ])],
                            artwork: nil, artworkURL: artworkURL, artworkFailed: false,
                            source: MusicKitClient.source, artworkSource: MusicKitClient.source,
                            providerIDs: [MusicKitClient.source: "7001", "AppleMusicAlbum": "7001"],
                            hasCompleteTrackList: true
                        )]
                    },
                    imageTransport: { _, _ in
                        if case let .appleDownloadFailure(httpStatus) = input {
                            if let httpStatus {
                                if httpStatus == 200 { return Data("corrupt-bytes".utf8) }
                                throw AudioDBClient.Failure.http(httpStatus)
                            }
                            throw URLError(.timedOut)
                        }
                        throw URLError(.notConnectedToInternet)
                    },
                    authorize: { .denied },
                    accessCheck: { throw URLError(.notConnectedToInternet) }
                )
                directResult = try await client.fetch(albumTarget)
            }

            let unwrapped = try XCTUnwrap(directResult, "expected enrichment result for \(input)")
            try require(unwrapped.artwork == nil, "expected nil artwork for \(input)")
            if input.isUnavailableNotFailure {
                try require(!unwrapped.artworkFailed, "unavailable outcome \(input) counted as artworkFailed")
                try require(unwrapped.artworkUnavailable, "unavailable outcome \(input) did not set artworkUnavailable")
            } else {
                try require(unwrapped.artworkFailed, "failure outcome \(input) did not set artworkFailed")
                try require(!unwrapped.artworkUnavailable, "failure outcome \(input) set artworkUnavailable")
            }

            // 2. Verify service-level scheduling: unavailable keeps the 7-day retry, failure shortens to 1 hour.
            let directory = try makeEnrichmentTempDirectory(prefix: "enr07-sched")
            defer { try? FileManager.default.removeItem(at: directory) }
            let checkpointURL = directory.appendingPathComponent("checkpoints.json")

            let container = try ModelContainer(for: schema, configurations: [ModelConfiguration(isStoredInMemoryOnly: true)])
            let seeded = try seedEnrichmentLibrary(
                in: container, albumCount: 1, confirmedAllProviders: true, prepopulateArtwork: false
            )
            let actor = TrackDataActor(modelContainer: container)

            let schedAudio = AudioDBClient(interval: .zero, checkpointURL: checkpointURL) { request, _ in
                let path = request.url?.lastPathComponent ?? ""
                if path == "cover.jpg" {
                    throw AudioDBClient.Failure.http(503)
                }
                return try makeAudioDBSuccessJSON(
                    for: request, seeded: seeded, includeThumb: !input.isUnavailableNotFailure
                )
            }
            let service = MetadataEnrichmentService(
                dataActor: actor,
                client: schedAudio,
                musicBrainz: offlineMusicBrainzClient(),
                musicKit: offlineMusicKitClient()
            )
            service.setActive(true)
            service.setEnabled(true)
            try await waitUntilEnrichmentIdle(service)

            let targetsAfter = try await actor.metadataEnrichmentTargets()
            let twoHoursLater = await schedAudio.pendingTargets(targetsAfter, now: Date().addingTimeInterval(2 * 60 * 60))
            let eightDaysLater = await schedAudio.pendingTargets(targetsAfter, now: Date().addingTimeInterval(8 * 24 * 60 * 60))
            if input.isUnavailableNotFailure {
                try require(twoHoursLater.isEmpty, "no-artwork outcome shortened retry schedule to hourly")
                try require(eightDaysLater.count == targetsAfter.count, "no-artwork outcome did not become due after 7 days")
            } else {
                try require(twoHoursLater.count == targetsAfter.count, "artwork failure did not schedule hourly retry")
            }
        }
        rates.assertReached()
    }
}

// MARK: - Test Doubles & Fixture Helpers

private struct SeededEnrichmentLibrary: Sendable {
    let artistName: String
    let artistAudioDBID: String
    let artistMBID: String
    let artistAppleID: String
    let albums: [(title: String, year: Int, audioDBID: String, mbReleaseID: String, appleAlbumID: String, trackTitle: String)]
}

@MainActor
private func seedEnrichmentLibrary(
    in container: ModelContainer,
    albumCount: Int,
    confirmedAllProviders: Bool,
    prepopulateArtwork: Bool
) throws -> SeededEnrichmentLibrary {
    let context = ModelContext(container)
    let artistName = "Orbital"
    let artistAudioDBID = "1001"
    let artistMBID = UUID().uuidString.lowercased()
    let artistAppleID = "9001"

    let artist = Artist(name: artistName)
    if prepopulateArtwork { artist.artwork = Data([1, 2, 3]) }
    context.insert(artist)
    if confirmedAllProviders {
        let artistState = MetadataEnrichmentState(key: "artist:" + artist.id.uuidString)
        artistState.providerIDs = [
            "TheAudioDB": artistAudioDBID,
            "MusicBrainzArtist": artistMBID,
            "AppleMusicArtist": artistAppleID,
        ]
        context.insert(artistState)
    }

    var albums: [(title: String, year: Int, audioDBID: String, mbReleaseID: String, appleAlbumID: String, trackTitle: String)] = []
    for index in 0 ..< albumCount {
        let title = String(format: "Album %02d", index)
        let year = 2000 + index
        let audioDBID = String(2000 + index)
        let mbReleaseID = UUID().uuidString.lowercased()
        let appleAlbumID = String(8000 + index)
        let trackTitle = "Song \(index)"

        let album = Album(title: title, albumArtist: artistName)
        album.year = year
        if prepopulateArtwork { album.artwork = Data([1, 2, 3]) }
        context.insert(album)

        let track = Track(
            url: URL(filePath: "/enr-prop/\(UUID().uuidString)-\(index).flac"),
            title: trackTitle, artist: artistName, album: title, audioFormat: "FLAC", duration: 200
        )
        track.trackNumber = 1
        track.discNumber = 1
        track.totalTracks = 1
        context.insert(track)

        if confirmedAllProviders {
            let albumState = MetadataEnrichmentState(key: "album:" + album.id.uuidString)
            albumState.providerIDs = [
                "TheAudioDB": audioDBID,
                "MusicBrainzRelease": mbReleaseID,
                "AppleMusicAlbum": appleAlbumID,
            ]
            context.insert(albumState)
        }
        albums.append((title, year, audioDBID, mbReleaseID, appleAlbumID, trackTitle))
    }
    try context.save()
    return SeededEnrichmentLibrary(
        artistName: artistName,
        artistAudioDBID: artistAudioDBID,
        artistMBID: artistMBID,
        artistAppleID: artistAppleID,
        albums: albums
    )
}

private func makeAudioDBSuccessJSON(
    for request: URLRequest,
    seeded: SeededEnrichmentLibrary,
    includeThumb: Bool
) throws -> Data {
    let path = request.url?.lastPathComponent ?? ""
    let queryItems = URLComponents(url: request.url ?? URL(filePath: "/"), resolvingAgainstBaseURL: false)?.queryItems ?? []
    let query = Dictionary(uniqueKeysWithValues: queryItems.compactMap { item in item.value.map { (item.name, $0) } })

    if path == "artist.php" || path == "search.php" {
        var obj: [String: String] = [
            "idArtist": seeded.artistAudioDBID,
            "strArtist": seeded.artistName,
            "strMusicBrainzID": seeded.artistMBID,
            "strCountry": "UK",
        ]
        if includeThumb { obj["strArtistThumb"] = "https://www.theaudiodb.com/images/cover.jpg" }
        return try JSONSerialization.data(withJSONObject: ["artists": [obj]])
    }
    if path == "searchalbum.php" {
        let wantedTitle = query["a"] ?? ""
        if let album = seeded.albums.first(where: { $0.title == wantedTitle }) {
            var obj: [String: String] = [
                "idAlbum": album.audioDBID,
                "strArtist": seeded.artistName,
                "strAlbum": album.title,
                "strMusicBrainzArtistID": seeded.artistMBID,
                "strLabel": "AudioDB Label",
            ]
            if includeThumb { obj["strAlbumThumb"] = "https://www.theaudiodb.com/images/cover.jpg" }
            return try JSONSerialization.data(withJSONObject: ["album": [obj]])
        }
        return Data("{\"album\":null}".utf8)
    }
    return Data("{\"track\":[]}".utf8)
}

private func makeMusicBrainzSuccessJSON(for request: URLRequest, seeded: SeededEnrichmentLibrary) throws -> Data {
    let path = request.url?.path ?? ""
    if path.contains("/artist/") {
        let body: [String: Any] = ["id": seeded.artistMBID, "name": seeded.artistName, "country": "GB"]
        return try JSONSerialization.data(withJSONObject: body)
    }
    if let album = seeded.albums.first(where: { path.contains($0.mbReleaseID) }) {
        return try makeSingleReleaseMBJSON(
            releaseID: album.mbReleaseID, artistMBID: seeded.artistMBID,
            title: album.title, artist: seeded.artistName, year: album.year, trackTitle: album.trackTitle
        )
    }
    return Data("{\"count\":0,\"releases\":[]}".utf8)
}

private func makeSingleReleaseMBJSON(
    releaseID: String,
    artistMBID: String,
    title: String,
    artist: String,
    year: Int = 2020,
    trackTitle: String = "Track One"
) throws -> Data {
    let body: [String: Any] = [
        "id": releaseID,
        "title": title,
        "date": "\(year)-01-01",
        "country": "GB",
        "artist-credit": [["name": artist, "artist": ["id": artistMBID, "name": artist]]],
        "label-info": [["label": ["name": "MB Label"]]],
        "media": [[
            "position": 1,
            "track-count": 1,
            "tracks": [[
                "title": trackTitle,
                "position": 1,
                "length": 200_000,
                "artist-credit": [["name": artist, "artist": ["id": artistMBID, "name": artist]]],
            ]],
        ]],
    ]
    return try JSONSerialization.data(withJSONObject: body)
}

private func makeMusicKitSuccessResult(
    for target: MetadataEnrichmentTarget,
    seeded: SeededEnrichmentLibrary,
    artworkURL: URL?
) -> MetadataEnrichmentResult {
    if target.kind == .artist {
        return MetadataEnrichmentResult(
            record: AudioDBRecord(values: ["strArtist": seeded.artistName, "strGenre": "Electronic"]),
            tracks: [], artwork: nil, artworkURL: artworkURL, artworkFailed: false,
            source: MusicKitClient.source, artworkSource: MusicKitClient.source,
            providerIDs: [MusicKitClient.source: seeded.artistAppleID, "AppleMusicArtist": seeded.artistAppleID]
        )
    }
    let album = seeded.albums.first { $0.title == target.title }
    let appleID = album?.appleAlbumID ?? "8000"
    let trackTitle = album?.trackTitle ?? "Song 0"
    return MetadataEnrichmentResult(
        record: AudioDBRecord(values: ["strArtist": seeded.artistName, "strAlbum": target.title, "strLabel": "Apple Label"]),
        tracks: [AudioDBRecord(values: [
            "strTrack": trackTitle, "strArtist": seeded.artistName,
            "intTrackNumber": "1", "intCD": "1", "intTotalTracks": "1", "intDuration": "200000",
        ])],
        artwork: nil, artworkURL: artworkURL, artworkFailed: false,
        source: MusicKitClient.source, artworkSource: MusicKitClient.source,
        providerIDs: [MusicKitClient.source: appleID, "AppleMusicAlbum": appleID],
        hasCompleteTrackList: true
    )
}

@MainActor
private func waitUntilEnrichmentIdle(_ service: MetadataEnrichmentService, timeout: Duration = .seconds(5)) async throws {
    let deadline = ContinuousClock.now + timeout
    while service.isRunning {
        if ContinuousClock.now >= deadline {
            throw PropertyViolation(description: "MetadataEnrichmentService did not become idle within \(timeout)")
        }
        try await Task.sleep(for: .milliseconds(5))
    }
}

private actor ProviderRequestCounter {
    private var counts: [String: Int] = [:]

    func record(_ provider: String) {
        counts[provider, default: 0] += 1
    }

    func snapshot() -> [String: Int] {
        counts
    }
}

private actor TargetStartTracker {
    private var count = 0

    func recordTargetStart() -> Int {
        let index = count
        count += 1
        return index
    }
}

private actor EnrichmentTransportGate {
    private var arrived = false
    private var released = false
    private var arrivalWaiters: [UUID: CheckedContinuation<Void, any Error>] = [:]
    private var releaseWaiters: [UUID: CheckedContinuation<Void, any Error>] = [:]

    func arriveAndWait(timeout: Duration = .seconds(5)) async throws {
        arrived = true
        let arrivals = arrivalWaiters.values
        arrivalWaiters.removeAll()
        for waiter in arrivals { waiter.resume() }
        guard !released else { return }
        try Task.checkCancellation()

        let id = UUID()
        let timer = Task { [weak self] in
            do {
                try await Task.sleep(for: timeout)
                await self?.failReleaseWaiter(id: id, reason: "EnrichmentTransportGate.arriveAndWait timed out after \(timeout)")
            } catch {}
        }
        defer { timer.cancel() }

        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, any Error>) in
                if Task.isCancelled {
                    continuation.resume(throwing: CancellationError())
                } else if released {
                    continuation.resume()
                } else {
                    releaseWaiters[id] = continuation
                }
            }
        } onCancel: {
            Task { await self.cancelReleaseWaiter(id: id) }
        }
    }

    func waitUntilArrived(timeout: Duration = .seconds(5)) async throws {
        guard !arrived else { return }
        try Task.checkCancellation()

        let id = UUID()
        let timer = Task { [weak self] in
            do {
                try await Task.sleep(for: timeout)
                await self?.failArrivalWaiter(id: id, reason: "EnrichmentTransportGate.waitUntilArrived timed out after \(timeout)")
            } catch {}
        }
        defer { timer.cancel() }

        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, any Error>) in
                if Task.isCancelled {
                    continuation.resume(throwing: CancellationError())
                } else if arrived {
                    continuation.resume()
                } else {
                    arrivalWaiters[id] = continuation
                }
            }
        } onCancel: {
            Task { await self.cancelArrivalWaiter(id: id) }
        }
    }

    func release() {
        released = true
        let waiters = releaseWaiters.values
        releaseWaiters.removeAll()
        for waiter in waiters { waiter.resume() }
    }

    private func failArrivalWaiter(id: UUID, reason: String) {
        arrivalWaiters.removeValue(forKey: id)?.resume(throwing: PropertyViolation(description: reason))
    }

    private func cancelArrivalWaiter(id: UUID) {
        arrivalWaiters.removeValue(forKey: id)?.resume(throwing: CancellationError())
    }

    private func failReleaseWaiter(id: UUID, reason: String) {
        releaseWaiters.removeValue(forKey: id)?.resume(throwing: PropertyViolation(description: reason))
    }

    private func cancelReleaseWaiter(id: UUID) {
        releaseWaiters.removeValue(forKey: id)?.resume(throwing: CancellationError())
    }
}

private actor NumberFillTagReader: EmbeddedTagReading {
    private let blockPath: String?
    private let gate: EnrichmentTransportGate

    init(blockPath: String?, gate: EnrichmentTransportGate) {
        self.blockPath = blockPath
        self.gate = gate
    }

    func extractEmbeddedTags(from url: URL) async throws -> EmbeddedTagValues {
        if url.path == blockPath {
            try await gate.arriveAndWait()
        }
        return EmbeddedTagValues(trackNumber: 1, totalTracks: 1, discNumber: 1)
    }
}

private func offlineAudioDBClient(checkpointURL: URL?) -> AudioDBClient {
    AudioDBClient(interval: .zero, checkpointURL: checkpointURL) { _, _ in
        throw URLError(.notConnectedToInternet)
    }
}

private func offlineMusicBrainzClient() -> MusicBrainzClient {
    MusicBrainzClient(interval: .zero) { _, _ in
        throw URLError(.notConnectedToInternet)
    }
}

private func offlineMusicKitClient() -> MusicKitClient {
    MusicKitClient(
        lookup: { _ in throw URLError(.notConnectedToInternet) },
        imageTransport: { _, _ in throw URLError(.notConnectedToInternet) },
        authorize: { .denied },
        accessCheck: { throw URLError(.notConnectedToInternet) }
    )
}

private func makeEnrichmentTempDirectory(prefix: String) throws -> URL {
    let directory = FileManager.default.temporaryDirectory
        .appendingPathComponent("\(prefix)-\(UUID().uuidString)", isDirectory: true)
    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    return directory
}
