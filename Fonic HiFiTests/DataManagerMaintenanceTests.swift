@testable import Fonic_HiFi
import Foundation
import SwiftData
import XCTest

@MainActor
final class DataManagerMaintenanceTests: XCTestCase {
    private let completionKey = "library.albumArtistMetadataBackfill.v1.completed"

    override func setUp() async throws {
        try await super.setUp()
        clearRepairDefaults()
    }

    override func tearDown() async throws {
        clearRepairDefaults()
        try await super.tearDown()
    }

    private func clearRepairDefaults() {
        for key in [
            completionKey,
            DataManager.albumArtistBackfillAttemptsKey,
            DataManager.emptyCollectionSweepDefaultsKey,
            DataManager.emptyCollectionSweepAttemptsKey,
        ] {
            UserDefaults.standard.removeObject(forKey: key)
        }
    }

    /// P-DAT-06: another check of the same files must not invalidate every library list.
    func testLibraryRevisionChangesOnlyOnAvailabilityTransitions() async throws {
        let directory = try makeTemporaryTestDirectory(named: "Availability", testCase: self)
        await forAll(cases: 25, { rng in
            (0 ..< Int.random(in: 1 ... 8, using: &rng)).map { _ in Bool.random(using: &rng) }
        }) { present in
            let manager = try self.makeManager()
            var missing: [URL] = []
            for exists in present {
                let url = directory.appendingPathComponent(UUID().uuidString).appendingPathExtension("wav")
                if exists { try makeValidPCMTestWAVData().write(to: url) } else { missing.append(url) }
                manager.mainContext.insert(Track(url: url, title: "Recording", artist: "Artist", audioFormat: "WAV"))
            }
            try manager.mainContext.save()
            for restoring in [false, true] {
                if restoring {
                    for url in missing { try makeValidPCMTestWAVData().write(to: url) }
                }
                let before = manager.libraryRevision
                let removed = try await manager.cleanupMissingFiles()
                let after = manager.libraryRevision
                try require(removed == 0 && (after > before) == !missing.isEmpty, "incorrect availability revision")
                let repeated = try await manager.cleanupMissingFiles()
                try require(repeated == 0 && manager.libraryRevision == after, "unchanged check invalidated library")
            }
        }
    }

    func testLaunchCleanupBumpsTheLibraryRevisionOnlyWhenARecordChanged() async throws {
        let manager = try makeManager()
        let presentURL = try makeTemporaryFile(testCase: self)
        manager.mainContext.insert(Track(url: presentURL, title: "Present", artist: "Artist", album: "Album", audioFormat: "FLAC"))
        try manager.mainContext.save()
        let initialRevision = manager.libraryRevision

        let unchangedRemovals = try await manager.cleanupMissingFiles()

        XCTAssertEqual(unchangedRemovals, 0)
        XCTAssertEqual(manager.libraryRevision, initialRevision, "a check that changed nothing must not reload every list")

        manager.mainContext.insert(
            Track(url: URL(filePath: "/nonexistent/\(UUID().uuidString).flac"), title: "Missing", artist: "Artist", album: "Album", audioFormat: "FLAC")
        )
        try manager.mainContext.save()

        _ = try await manager.cleanupMissingFiles()

        XCTAssertGreaterThan(manager.libraryRevision, initialRevision, "a newly quarantined track changes availability")
        let quarantinedRevision = manager.libraryRevision

        _ = try await manager.cleanupMissingFiles()

        XCTAssertEqual(
            manager.libraryRevision,
            quarantinedRevision,
            "a track that stays missing must not bump the revision on every launch"
        )
    }

    func testRecoveryLaunchWithAnEmptyStoreDoesNotMarkTheRepairComplete() async throws {
        let manager = try makeManager(mutationPolicy: .readOnly)
        let extractor = RepairMetadataExtractor(outcomes: [:])

        await manager.backfillAlbumArtistRelationshipsIfNeeded(metadataExtractor: extractor)

        XCTAssertFalse(
            UserDefaults.standard.bool(forKey: completionKey),
            "the real library opened on a later launch still needs the repair"
        )
    }

    func testUnreadableFileStopsTheRepairAfterThreeIncompleteScans() async throws {
        let manager = try makeManager()
        let trackURL = try makeTemporaryFile(testCase: self)
        manager.mainContext.insert(
            Track(url: trackURL, title: "Unreadable", artist: "Artist", album: "Album", audioFormat: "FLAC")
        )
        try manager.mainContext.save()
        let extractor = RepairMetadataExtractor(outcomes: [trackURL: .failure])

        for attempt in 1 ..< OneTimeRepairLedger.maximumIncompleteAttempts {
            await manager.backfillAlbumArtistRelationshipsIfNeeded(metadataExtractor: extractor)
            XCTAssertFalse(UserDefaults.standard.bool(forKey: completionKey), "attempt \(attempt) stays pending")
        }
        await manager.backfillAlbumArtistRelationshipsIfNeeded(metadataExtractor: extractor)

        XCTAssertTrue(
            UserDefaults.standard.bool(forKey: completionKey),
            "the last allowed attempt ends the repair instead of rescanning on every launch"
        )
    }

    func testRepairPagesThroughEveryCandidateOnce() async throws {
        let manager = try makeManager()
        var outcomes: [URL: RepairMetadataExtractor.Outcome] = [:]
        for index in 0 ..< 205 {
            let url = URL(filePath: "/tmp/repair-page-\(index).flac")
            let track = Track(url: url, title: "Track \(index)", artist: "Artist", album: "Album", audioFormat: "FLAC")
            track.dateAdded = Date(timeIntervalSince1970: 1_700_000_000 + Double(index))
            manager.mainContext.insert(track)
            // Every other track has no album-artist tag and stays a candidate.
            outcomes[url] = .success(makeMetadata(url: url, albumArtist: index.isMultiple(of: 2) ? "Various Artists" : ""))
        }
        try manager.mainContext.save()
        let extractor = RepairMetadataExtractor(outcomes: outcomes)

        await manager.backfillAlbumArtistRelationshipsIfNeeded(metadataExtractor: extractor)

        XCTAssertTrue(UserDefaults.standard.bool(forKey: completionKey))
        let extractions = await extractor.extractionCount
        XCTAssertEqual(extractions, 205, "each candidate is read exactly once")
        let repaired = try ModelContext(manager.container).fetch(FetchDescriptor<Track>())
            .filter { $0.albumArtist == "Various Artists" }
        XCTAssertEqual(repaired.count, 103)
    }

    func testEmptyCollectionSweepRunsOnceAndNeverInReadOnlyMode() async throws {
        let readOnly = try makeManager(mutationPolicy: .readOnly)
        readOnly.mainContext.insert(Album(title: "Empty", albumArtist: "Nobody"))
        try readOnly.mainContext.save()
        await readOnly.sweepEmptyAlbumsAndArtistsIfNeeded()
        XCTAssertFalse(UserDefaults.standard.bool(forKey: DataManager.emptyCollectionSweepDefaultsKey))
        XCTAssertEqual(try readOnly.mainContext.fetchCount(FetchDescriptor<Album>()), 1)

        let manager = try makeManager()
        manager.mainContext.insert(Album(title: "Empty", albumArtist: "Nobody"))
        try manager.mainContext.save()
        await manager.sweepEmptyAlbumsAndArtistsIfNeeded()
        XCTAssertTrue(UserDefaults.standard.bool(forKey: DataManager.emptyCollectionSweepDefaultsKey))
        XCTAssertEqual(try ModelContext(manager.container).fetchCount(FetchDescriptor<Album>()), 0)

        let later = Album(title: "Later", albumArtist: "Nobody")
        manager.mainContext.insert(later)
        try manager.mainContext.save()
        await manager.sweepEmptyAlbumsAndArtistsIfNeeded()
        XCTAssertEqual(
            try ModelContext(manager.container).fetchCount(FetchDescriptor<Album>()),
            1,
            "the sweep is one-time; later removals prune in their own transaction"
        )
    }

    func testCancellationLeavesBackfillPendingForLaterRetry() async throws {
        let manager = try makeManager()
        let trackURL = try makeTemporaryFile(testCase: self)
        let track = Track(
            url: trackURL,
            title: "Cancelled",
            artist: "Artist",
            album: "Album",
            audioFormat: "FLAC"
        )
        manager.mainContext.insert(track)
        try manager.mainContext.save()

        let extractor = CancellationRepairExtractor()
        let task = Task {
            await manager.backfillAlbumArtistRelationshipsIfNeeded(metadataExtractor: extractor)
        }

        let extractionStarted = await extractor.waitUntilStarted()
        XCTAssertTrue(extractionStarted)
        task.cancel()
        await task.value

        XCTAssertFalse(UserDefaults.standard.bool(forKey: completionKey))
        let refreshed = try XCTUnwrap(
            manager.mainContext.fetch(FetchDescriptor<Track>()).first
        )
        XCTAssertNil(refreshed.albumArtist)
    }

    func testReadOnlyRecoveryDoesNotMarkCompletionOrMutateTracks() async throws {
        let manager = try makeManager(mutationPolicy: .readOnly)
        let trackURL = try makeTemporaryFile(testCase: self)
        let track = Track(
            url: trackURL,
            title: "Read Only",
            artist: "Artist",
            album: "Album",
            audioFormat: "FLAC"
        )
        manager.mainContext.insert(track)
        try manager.mainContext.save()

        let extractor = RepairMetadataExtractor(outcomes: [trackURL: .success(makeMetadata(url: trackURL))])
        await manager.backfillAlbumArtistRelationshipsIfNeeded(metadataExtractor: extractor)

        XCTAssertFalse(UserDefaults.standard.bool(forKey: completionKey))
        let refreshed = try XCTUnwrap(
            manager.mainContext.fetch(FetchDescriptor<Track>()).first
        )
        XCTAssertNil(refreshed.albumArtist)
    }

    func testPartialMetadataFailureRemainsRetryableAndCompletesAfterRetry() async throws {
        let manager = try makeManager()
        let firstURL = try makeTemporaryFile(testCase: self)
        let secondURL = try makeTemporaryFile(testCase: self)
        let firstTrack = Track(
            url: firstURL,
            title: "First",
            artist: "Artist",
            album: "Album",
            audioFormat: "FLAC"
        )
        let secondTrack = Track(
            url: secondURL,
            title: "Second",
            artist: "Artist",
            album: "Album",
            audioFormat: "FLAC"
        )
        manager.mainContext.insert(firstTrack)
        manager.mainContext.insert(secondTrack)
        try manager.mainContext.save()

        let firstAttempt = RepairMetadataExtractor(outcomes: [
            firstURL: .failure,
            secondURL: .success(makeMetadata(url: secondURL, albumArtist: "Various Artists")),
        ])
        await manager.backfillAlbumArtistRelationshipsIfNeeded(metadataExtractor: firstAttempt)

        XCTAssertFalse(UserDefaults.standard.bool(forKey: completionKey))
        var tracks = try manager.mainContext.fetch(FetchDescriptor<Track>())
        XCTAssertNil(tracks.first { $0.id == firstTrack.id }?.albumArtist)
        XCTAssertEqual(tracks.first { $0.id == secondTrack.id }?.albumArtist, "Various Artists")

        let retry = RepairMetadataExtractor(outcomes: [
            firstURL: .success(makeMetadata(url: firstURL, albumArtist: "Various Artists")),
        ])
        await manager.backfillAlbumArtistRelationshipsIfNeeded(metadataExtractor: retry)

        XCTAssertTrue(UserDefaults.standard.bool(forKey: completionKey))
        tracks = try manager.mainContext.fetch(FetchDescriptor<Track>())
        XCTAssertTrue(tracks.allSatisfy { $0.albumArtist == "Various Artists" })
    }

    private func makeManager(mutationPolicy: DataMutationPolicy = .normal) throws -> DataManager {
        // The full production schema: the repair also prunes albums and
        // artists it leaves empty, with their enrichment state.
        let schema = Schema(versionedSchema: SchemaV5.self)
        let configuration = ModelConfiguration(isStoredInMemoryOnly: true)
        let container = try ModelContainer(for: schema, configurations: [configuration])
        return DataManager(container: container, isFallback: false, mutationPolicy: mutationPolicy)
    }

    private func makeTemporaryFile(testCase: XCTestCase) throws -> URL {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let url = directory.appendingPathComponent("repair.flac")
        try Data([0x01, 0x02, 0x03]).write(to: url)
        testCase.addTeardownBlock {
            try? FileManager.default.removeItem(at: directory)
        }
        return url
    }

    private func makeMetadata(url: URL, albumArtist: String = "Various Artists") -> TrackMetadata {
        TrackMetadata(
            url: url,
            title: "Repaired",
            artist: "Guest Artist",
            album: "Compilation Album",
            albumArtist: albumArtist,
            audioFormat: "FLAC",
            duration: 1,
            sampleRate: 44_100,
            bitDepth: 16,
            channels: 2,
            isLossless: true
        )
    }
}

private actor RepairMetadataExtractor: MetadataExtracting {
    enum Outcome: Sendable {
        case success(TrackMetadata)
        case failure
    }

    private let outcomes: [URL: Outcome]
    private(set) var extractionCount = 0

    init(outcomes: [URL: Outcome]) {
        self.outcomes = outcomes
    }

    func extractTrackMetadata(from url: URL) async throws -> TrackMetadata {
        extractionCount += 1
        guard let outcome = outcomes[url] else { throw RepairExtractorError.missing }
        switch outcome {
        case let .success(metadata):
            return metadata
        case .failure:
            throw RepairExtractorError.failure
        }
    }

    func extractMetadata(from urls: [URL], maxConcurrentTasks _: Int) async throws -> [TrackMetadata] {
        var values: [TrackMetadata] = []
        for url in urls {
            values.append(try await extractTrackMetadata(from: url))
        }
        return values
    }
}

private actor CancellationRepairExtractor: MetadataExtracting {
    private var started = false

    func extractTrackMetadata(from _: URL) async throws -> TrackMetadata {
        started = true
        while true {
            try Task.checkCancellation()
            try await Task.sleep(for: .milliseconds(20))
        }
    }

    func extractMetadata(from _: [URL], maxConcurrentTasks _: Int) async throws -> [TrackMetadata] {
        try await extractTrackMetadata(from: URL(filePath: "/cancelled"))
        return []
    }

    func waitUntilStarted() async -> Bool {
        let clock = ContinuousClock()
        let deadline = clock.now.advanced(by: .seconds(2))
        while clock.now < deadline {
            if started { return true }
            await Task.yield()
        }
        return started
    }
}

private enum RepairExtractorError: Error {
    case missing
    case failure
}
