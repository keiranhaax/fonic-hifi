@testable import Fonic_HiFi
import Foundation
import SwiftData
import XCTest

@MainActor
final class ImportedMetadataRepairTests: XCTestCase {
    private var suiteName = ""
    private var defaults = UserDefaults.standard

    override func setUp() async throws {
        try await super.setUp()
        suiteName = "ImportedMetadataRepairTests.\(UUID().uuidString)"
        defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
    }

    override func tearDown() async throws {
        defaults.removePersistentDomain(forName: suiteName)
        try await super.tearDown()
    }

    func testStagedTitlesAreRestoredOnceAndOtherTitlesAreKept() async throws {
        let store = try makeStore()
        let staged = makeTrack(title: stagedTitle("Morning Light"))
        staged.playCount = 4
        staged.isFavorite = true
        let lookalike = makeTrack(title: ".staging-notes")
        let normal = makeTrack(title: "Evening")
        let context = ModelContext(store.container)
        [staged, lookalike, normal].forEach(context.insert)
        try context.save()

        let changed = await makeRepair(store.actor).runIfNeeded()

        XCTAssertTrue(changed)
        XCTAssertTrue(defaults.bool(forKey: ImportedMetadataRepair.stagedTitlesCompletedKey))
        let tracks = try ModelContext(store.container).fetch(FetchDescriptor<Track>())
        let titles = Dictionary(uniqueKeysWithValues: tracks.map { ($0.id, $0.title) })
        XCTAssertEqual(titles[staged.id], "Morning Light")
        XCTAssertEqual(titles[lookalike.id], ".staging-notes")
        XCTAssertEqual(titles[normal.id], "Evening")
        let repaired = try XCTUnwrap(tracks.first { $0.id == staged.id })
        XCTAssertEqual(repaired.playCount, 4)
        XCTAssertTrue(repaired.isFavorite)

        let secondPass = try await store.actor.repairStagedImportTitles()
        XCTAssertEqual(secondPass, 0, "A repaired title no longer has the staged form")
    }

    func testNumberedStagedTitleIsReadLikeANewImport() async throws {
        let store = try makeStore()
        let numbered = makeTrack(title: stagedTitle("03 Evening Song"))
        let alreadyNumbered = makeTrack(title: stagedTitle("04 Night Song"))
        alreadyNumbered.trackNumber = 9
        let context = ModelContext(store.container)
        [numbered, alreadyNumbered].forEach(context.insert)
        try context.save()

        _ = try await store.actor.repairStagedImportTitles()

        let tracks = try ModelContext(store.container).fetch(FetchDescriptor<Track>())
        let first = try XCTUnwrap(tracks.first { $0.id == numbered.id })
        XCTAssertEqual(first.title, "Evening Song")
        XCTAssertEqual(first.trackNumber, 3)
        let second = try XCTUnwrap(tracks.first { $0.id == alreadyNumbered.id })
        XCTAssertEqual(second.title, "Night Song")
        XCTAssertEqual(second.trackNumber, 9, "An existing track number is kept")
    }

    func testCompletedRepairDoesNotRunAgain() async throws {
        let store = try makeStore()
        let repair = makeRepair(store.actor)
        let firstRun = await repair.runIfNeeded()
        XCTAssertFalse(firstRun, "An empty library has nothing to repair")
        XCTAssertTrue(defaults.bool(forKey: ImportedMetadataRepair.stagedTitlesCompletedKey))

        let context = ModelContext(store.container)
        let lateTitle = stagedTitle("Late")
        context.insert(makeTrack(title: lateTitle))
        try context.save()

        let secondRun = await repair.runIfNeeded()
        XCTAssertFalse(secondRun)
        let title = try ModelContext(store.container).fetch(FetchDescriptor<Track>()).first?.title
        XCTAssertEqual(title, lateTitle)
    }

    func testRecoveryModeLeavesTitlesAndCompletionUntouched() async throws {
        let store = try makeStore()
        let originalTitle = stagedTitle("Morning Light")
        let context = ModelContext(store.container)
        context.insert(makeTrack(title: originalTitle))
        try context.save()
        let readOnlyActor = TrackDataActor(modelContainer: store.container, mutationPolicy: .readOnly)

        let changed = await makeRepair(readOnlyActor).runIfNeeded()

        XCTAssertFalse(changed)
        XCTAssertFalse(defaults.bool(forKey: ImportedMetadataRepair.stagedTitlesCompletedKey))
        XCTAssertFalse(defaults.bool(forKey: ImportedMetadataRepair.embeddedTagsCompletedKey))
        let title = try ModelContext(store.container).fetch(FetchDescriptor<Track>()).first?.title
        XCTAssertEqual(title, originalTitle)
    }

    func testEmbeddedTagBackfillFillsOnlyEmptyFieldsFromManagedFiles() async throws {
        let store = try makeStore()
        let taggedURL = try TaggedAudioFixture.flac(
            comments: [
                ("GENRE", "File genre"),
                ("TRACKNUMBER", "3"),
                ("TRACKTOTAL", "12"),
                ("DISCNUMBER", "1"),
                ("LYRICS", "File lyrics"),
                ("REPLAYGAIN_TRACK_GAIN", "-6.50 dB"),
            ],
            testCase: self
        )
        let tagged = makeTrack(title: "Tagged", url: taggedURL)
        tagged.genre = "Edited genre"
        tagged.playCount = 9
        let missing = makeTrack(title: "Missing")
        let context = ModelContext(store.container)
        [tagged, missing].forEach(context.insert)
        try context.save()
        let reader = MetadataExtractionService(formatDetectionService: AudioFormatDetectionManager())

        let changed = await makeRepair(store.actor, reader: reader).runIfNeeded()

        XCTAssertTrue(changed)
        // The missing file makes this pass an incomplete attempt, retried later.
        XCTAssertFalse(defaults.bool(forKey: ImportedMetadataRepair.embeddedTagsCompletedKey))
        XCTAssertEqual(defaults.integer(forKey: ImportedMetadataRepair.embeddedTagsAttemptsKey), 1)
        XCTAssertEqual(defaults.stringArray(forKey: ImportedMetadataRepair.embeddedTagsRetryKey), [missing.id.uuidString])
        XCTAssertNil(defaults.data(forKey: ImportedMetadataRepair.embeddedTagsPositionKey))
        let tracks = try ModelContext(store.container).fetch(FetchDescriptor<Track>())
        let repaired = try XCTUnwrap(tracks.first { $0.id == tagged.id })
        XCTAssertEqual(repaired.lyrics, "File lyrics")
        XCTAssertEqual(repaired.trackNumber, 3)
        XCTAssertEqual(repaired.totalTracks, 12)
        XCTAssertEqual(repaired.discNumber, 1)
        XCTAssertEqual(try XCTUnwrap(repaired.replayGainTrack), -6.5, accuracy: 0.001)
        XCTAssertNil(repaired.replayGainAlbum)
        XCTAssertEqual(repaired.genre, "Edited genre", "A value already in the library is never replaced")
        XCTAssertEqual(repaired.playCount, 9)
        XCTAssertEqual(repaired.title, "Tagged")
        XCTAssertNil(tracks.first { $0.id == missing.id }?.lyrics)
    }

    func testUnreadableFilesAreRetriedAFixedNumberOfTimes() async throws {
        let store = try makeStore()
        let readable = makeTrack(title: "Readable")
        let unreadable = makeTrack(title: "Unreadable")
        let context = ModelContext(store.container)
        [readable, unreadable].forEach(context.insert)
        try context.save()

        var readsPerRun: [[String]] = []
        for _ in 0 ..< ImportedMetadataRepair.maximumIncompleteAttempts {
            XCTAssertFalse(defaults.bool(forKey: ImportedMetadataRepair.embeddedTagsCompletedKey))
            let reader = ScriptedTagReader(failingAt: unreadable.url.path)
            _ = await makeRepair(store.actor, reader: reader).runIfNeeded()
            readsPerRun.append(await reader.readPaths)
        }

        XCTAssertEqual(Set(readsPerRun[0]), [readable.url.path, unreadable.url.path])
        XCTAssertEqual(readsPerRun[1], [unreadable.url.path], "A retry reads only the files that failed")
        XCTAssertEqual(readsPerRun[2], [unreadable.url.path])
        XCTAssertTrue(defaults.bool(forKey: ImportedMetadataRepair.embeddedTagsCompletedKey), "Done after the last attempt")
        XCTAssertNil(defaults.stringArray(forKey: ImportedMetadataRepair.embeddedTagsRetryKey))

        let finalReader = ScriptedTagReader()
        _ = await makeRepair(store.actor, reader: finalReader).runIfNeeded()
        let finalReads = await finalReader.readPaths
        XCTAssertTrue(finalReads.isEmpty, "A completed backfill does not run again")
    }

    func testUnreadableFilesSurviveACancelledPassAndAreStillRetried() async throws {
        let store = try makeStore()
        let tracks = ["Unreadable", "Second", "Third"].enumerated().map { index, title in
            let track = makeTrack(title: title)
            track.dateAdded = Date(timeIntervalSince1970: TimeInterval(index + 1))
            return track
        }
        let context = ModelContext(store.container)
        tracks.forEach(context.insert)
        try context.save()
        let unreadablePath = tracks[0].url.path

        // The first launch reads the unreadable file, then stops at the second.
        let interrupted = ScriptedTagReader(cancellingAt: tracks[1].url.path, failingAt: unreadablePath)
        _ = await makeRepair(store.actor, reader: interrupted, batchSize: 1).runIfNeeded()
        XCTAssertEqual(defaults.stringArray(forKey: ImportedMetadataRepair.embeddedTagsUnreadableKey), [tracks[0].id.uuidString])
        XCTAssertNil(defaults.object(forKey: ImportedMetadataRepair.embeddedTagsAttemptsKey), "An unfinished pass is not an attempt")

        // The next launch resumes after it and finishes the pass.
        let resumed = ScriptedTagReader(failingAt: unreadablePath)
        _ = await makeRepair(store.actor, reader: resumed, batchSize: 1).runIfNeeded()
        let resumedReads = await resumed.readPaths
        XCTAssertEqual(resumedReads, [tracks[1].url.path, tracks[2].url.path])
        XCTAssertFalse(defaults.bool(forKey: ImportedMetadataRepair.embeddedTagsCompletedKey))
        XCTAssertEqual(defaults.integer(forKey: ImportedMetadataRepair.embeddedTagsAttemptsKey), 1)
        XCTAssertEqual(defaults.stringArray(forKey: ImportedMetadataRepair.embeddedTagsRetryKey), [tracks[0].id.uuidString])

        let retried = ScriptedTagReader()
        _ = await makeRepair(store.actor, reader: retried, batchSize: 1).runIfNeeded()
        let retriedReads = await retried.readPaths
        XCTAssertEqual(retriedReads, [unreadablePath], "The file unreadable before the interruption is retried")
        XCTAssertTrue(defaults.bool(forKey: ImportedMetadataRepair.embeddedTagsCompletedKey))
    }

    func testFailedLibraryWritesCountAsAttemptsAndEndTheBackfill() async throws {
        let store = try makeStore()
        let context = ModelContext(store.container)
        context.insert(makeTrack(title: "Unsaved"))
        try context.save()
        let failingStore = FailingWriteBackfillStore(actor: store.actor)

        for attempt in 1 ..< ImportedMetadataRepair.maximumIncompleteAttempts {
            _ = await makeRepair(store.actor, reader: ScriptedTagReader(), backfillStore: failingStore).runIfNeeded()
            XCTAssertFalse(defaults.bool(forKey: ImportedMetadataRepair.embeddedTagsCompletedKey))
            XCTAssertEqual(defaults.integer(forKey: ImportedMetadataRepair.embeddedTagsAttemptsKey), attempt)
        }
        _ = await makeRepair(store.actor, reader: ScriptedTagReader(), backfillStore: failingStore).runIfNeeded()

        XCTAssertTrue(defaults.bool(forKey: ImportedMetadataRepair.embeddedTagsCompletedKey), "Done after the last attempt")
        let writes = await failingStore.writeAttempts
        XCTAssertEqual(writes, ImportedMetadataRepair.maximumIncompleteAttempts)
    }

    func testRetriedFileThatBecomesReadableCompletesTheBackfill() async throws {
        let store = try makeStore()
        let track = makeTrack(title: "Late")
        let context = ModelContext(store.container)
        context.insert(track)
        try context.save()

        _ = await makeRepair(store.actor, reader: ScriptedTagReader(failingAt: track.url.path)).runIfNeeded()
        XCTAssertFalse(defaults.bool(forKey: ImportedMetadataRepair.embeddedTagsCompletedKey))
        _ = await makeRepair(store.actor, reader: ScriptedTagReader()).runIfNeeded()

        XCTAssertTrue(defaults.bool(forKey: ImportedMetadataRepair.embeddedTagsCompletedKey))
        XCTAssertNil(defaults.object(forKey: ImportedMetadataRepair.embeddedTagsAttemptsKey))
        let lyrics = try ModelContext(store.container).fetch(FetchDescriptor<Track>()).first?.lyrics
        XCTAssertNotNil(lyrics)
    }

    func testEmbeddedTagBackfillResumesAfterAnInterruptionWithoutRereading() async throws {
        let store = try makeStore()
        let tracks = (1 ... 3).map { index in
            let track = makeTrack(title: "Track \(index)")
            track.dateAdded = Date(timeIntervalSince1970: TimeInterval(index))
            return track
        }
        let context = ModelContext(store.container)
        tracks.forEach(context.insert)
        try context.save()
        let interrupted = ScriptedTagReader(cancellingAt: tracks[1].url.path)

        let firstChanged = await makeRepair(store.actor, reader: interrupted, batchSize: 1).runIfNeeded()

        XCTAssertTrue(firstChanged)
        XCTAssertFalse(defaults.bool(forKey: ImportedMetadataRepair.embeddedTagsCompletedKey))
        XCTAssertNotNil(defaults.data(forKey: ImportedMetadataRepair.embeddedTagsPositionKey))

        let resumed = ScriptedTagReader()
        let secondChanged = await makeRepair(store.actor, reader: resumed, batchSize: 1).runIfNeeded()

        XCTAssertTrue(secondChanged)
        let readPaths = await resumed.readPaths
        XCTAssertEqual(readPaths, [tracks[1].url.path, tracks[2].url.path])
        XCTAssertTrue(defaults.bool(forKey: ImportedMetadataRepair.embeddedTagsCompletedKey))
        let lyrics = try ModelContext(store.container).fetch(FetchDescriptor<Track>()).compactMap(\.lyrics)
        XCTAssertEqual(lyrics.count, 3)
    }

    func testBackfilledSongNumbersKeepTheEnrichmentLookupSchedule() async throws {
        for carries in [true, false] {
            let schema = Schema(versionedSchema: SchemaV5.self)
            let container = try ModelContainer(
                for: schema,
                configurations: [ModelConfiguration(schema: schema, isStoredInMemoryOnly: true, cloudKitDatabase: .none)]
            )
            let actor = TrackDataActor(modelContainer: container)
            let context = ModelContext(container)
            let artist = Artist(name: "Schedule Artist")
            let album = Album(title: "Schedule Album", albumArtist: artist.name)
            album.artistRelation = artist
            let track = makeTrack(title: "Song")
            track.artist = artist.name
            track.album = album.title
            track.albumArtist = artist.name
            track.artistRelation = artist
            track.albumRelation = album
            context.insert(track)
            try context.save()
            let directory = try makeTemporaryTestDirectory(named: "CarriedCheckpoints", testCase: self)
            let client = AudioDBClient(interval: .zero, checkpointURL: directory.appendingPathComponent("lookups.json"), transport: { _, _ in
                throw URLError(.notConnectedToInternet)
            })
            let service = MetadataEnrichmentService(dataActor: actor, client: client)
            service.setEnabled(true)
            let targetsBefore = try await actor.metadataEnrichmentTargets()
            _ = await client.pendingTargets(targetsBefore)
            await client.recordAttempts(targetsBefore.map { LookupCheckpoint(target: $0, retryIn: 7 * 24 * 60 * 60) })

            let repair = ImportedMetadataRepair(
                trackDataActor: actor,
                tagReader: ScriptedTagReader(trackNumber: 3),
                checkpointCarrier: carries ? service : nil,
                defaults: defaults
            )
            defaults.removeObject(forKey: ImportedMetadataRepair.embeddedTagsCompletedKey)
            defaults.removeObject(forKey: ImportedMetadataRepair.stagedTitlesCompletedKey)
            _ = await repair.runIfNeeded()

            let targetsAfter = try await actor.metadataEnrichmentTargets()
            XCTAssertEqual(targetsAfter.first { $0.kind == .album }?.songs.first?.number, 3)
            let due = await client.pendingTargets(targetsAfter)
            if carries {
                XCTAssertTrue(due.isEmpty, "Filling song numbers alone does not make an album due again")
            } else {
                XCTAssertEqual(due.map(\.kind), [.album], "Without carrying, the backfill would trigger a new lookup")
            }
        }
    }

    func testLookupSchedulesAreCarriedBatchByBatchDuringThePass() async throws {
        let schema = Schema(versionedSchema: SchemaV5.self)
        let container = try ModelContainer(
            for: schema,
            configurations: [ModelConfiguration(schema: schema, isStoredInMemoryOnly: true, cloudKitDatabase: .none)]
        )
        let actor = TrackDataActor(modelContainer: container)
        let context = ModelContext(container)
        let artist = Artist(name: "Batch Artist")
        var tracks: [Track] = []
        for (index, title) in ["Album A", "Album B"].enumerated() {
            let album = Album(title: title, albumArtist: artist.name)
            album.artistRelation = artist
            let track = makeTrack(title: "Song \(index)")
            track.artist = artist.name
            track.album = title
            track.albumArtist = artist.name
            track.artistRelation = artist
            track.albumRelation = album
            track.dateAdded = Date(timeIntervalSince1970: TimeInterval(index + 1))
            context.insert(track)
            tracks.append(track)
        }
        try context.save()
        let directory = try makeTemporaryTestDirectory(named: "BatchCarry", testCase: self)
        let client = AudioDBClient(interval: .zero, checkpointURL: directory.appendingPathComponent("lookups.json"), transport: { _, _ in
            throw URLError(.notConnectedToInternet)
        })
        let service = MetadataEnrichmentService(dataActor: actor, client: client)
        service.setEnabled(true)
        let targetsBefore = try await actor.metadataEnrichmentTargets()
        _ = await client.pendingTargets(targetsBefore)
        await client.recordAttempts(targetsBefore.map { LookupCheckpoint(target: $0, retryIn: 7 * 24 * 60 * 60) })
        let reader = ScriptedTagReader(blockingAt: tracks[1].url.path, trackNumber: 3)
        let repair = ImportedMetadataRepair(
            trackDataActor: actor, tagReader: reader, checkpointCarrier: service, defaults: defaults, batchSize: 1
        )

        let run = Task { await repair.runIfNeeded() }
        await reader.waitUntilBlocked()

        // Mid-pass, as a relaunch or an enrichment run started now would see it.
        let midPass = try await actor.metadataEnrichmentTargets()
        XCTAssertEqual(midPass.first { $0.title == "Album A" }?.songs.first?.number, 3)
        let dueMidPass = await client.pendingTargets(midPass)
        XCTAssertTrue(dueMidPass.isEmpty, "The finished batch's album is carried before the pass ends")

        await reader.release()
        _ = await run.value
        let afterPass = try await actor.metadataEnrichmentTargets()
        XCTAssertEqual(afterPass.first { $0.title == "Album B" }?.songs.first?.number, 3)
        let dueAfterPass = await client.pendingTargets(afterPass)
        XCTAssertTrue(dueAfterPass.isEmpty)
    }

    func testCarryTouchesOnlyTheBatchAlbumsAndSkipsWhenNothingIsScheduled() async throws {
        let library = try makeAlbumLibrary(["Album A", "Album B"])
        let busy = RecordingCarrier(needsCarry: true)
        _ = await ImportedMetadataRepair(
            trackDataActor: library.actor, tagReader: ScriptedTagReader(trackNumber: 3),
            checkpointCarrier: busy, defaults: defaults, batchSize: 1
        ).runIfNeeded()
        XCTAssertEqual(busy.carriedAlbums, [["Album A"], ["Album B"]], "Each batch carries only its own album")

        defaults.removeObject(forKey: ImportedMetadataRepair.embeddedTagsCompletedKey)
        let idle = RecordingCarrier(needsCarry: false)
        _ = await ImportedMetadataRepair(
            trackDataActor: library.actor, tagReader: ScriptedTagReader(includesLyrics: false, discNumber: 2),
            checkpointCarrier: idle, defaults: defaults, batchSize: 1
        ).runIfNeeded()
        XCTAssertTrue(idle.carriedAlbums.isEmpty, "With lookups off or nothing scheduled, nothing is carried")

        let directory = try makeTemporaryTestDirectory(named: "NoCheckpoints", testCase: self)
        let client = AudioDBClient(interval: .zero, checkpointURL: directory.appendingPathComponent("lookups.json"), transport: { _, _ in
            throw URLError(.notConnectedToInternet)
        })
        let service = MetadataEnrichmentService(dataActor: library.actor, client: client)
        let offWithoutCheckpoints = await service.needsCheckpointCarry()
        service.setEnabled(true)
        let onWithoutCheckpoints = await service.needsCheckpointCarry()
        let targets = try await library.actor.metadataEnrichmentTargets()
        await client.recordAttempts(targets.map { LookupCheckpoint(target: $0, retryIn: 60) })
        let onWithCheckpoints = await service.needsCheckpointCarry()
        service.setEnabled(false)
        let offWithCheckpoints = await service.needsCheckpointCarry()
        XCTAssertEqual(
            [offWithoutCheckpoints, onWithoutCheckpoints, onWithCheckpoints, offWithCheckpoints],
            [false, false, true, false]
        )
    }

    func testStagedNameParsingRequiresTheExactGeneratedForm() {
        let identifier = UUID()
        XCTAssertEqual(
            ImportStagingName.sourceName(fromStagedName: ImportStagingName.stagedFileName(for: "01 Song", id: identifier)),
            "01 Song"
        )
        XCTAssertNil(ImportStagingName.sourceName(fromStagedName: ".staging-\(identifier.uuidString)-"))
        XCTAssertNil(ImportStagingName.sourceName(fromStagedName: ".staging-not-a-uuid-value-at-all-0000000000-Song"))
        XCTAssertNil(ImportStagingName.sourceName(fromStagedName: "Song"))
    }

    // MARK: - Helpers

    private struct Store {
        let container: ModelContainer
        let actor: TrackDataActor
    }

    private struct AlbumLibrary {
        let actor: TrackDataActor
        let tracks: [Track]
    }

    /// One artist with one single-track album per title, imported in order.
    private func makeAlbumLibrary(_ titles: [String]) throws -> AlbumLibrary {
        let schema = Schema(versionedSchema: SchemaV5.self)
        let container = try ModelContainer(
            for: schema,
            configurations: [ModelConfiguration(schema: schema, isStoredInMemoryOnly: true, cloudKitDatabase: .none)]
        )
        let context = ModelContext(container)
        let artist = Artist(name: "Library Artist")
        let tracks = titles.enumerated().map { index, title in
            let album = Album(title: title, albumArtist: artist.name)
            album.artistRelation = artist
            let track = makeTrack(title: "Song \(index)")
            track.artist = artist.name
            track.album = title
            track.albumArtist = artist.name
            track.artistRelation = artist
            track.albumRelation = album
            track.dateAdded = Date(timeIntervalSince1970: TimeInterval(index + 1))
            context.insert(track)
            return track
        }
        try context.save()
        return AlbumLibrary(actor: TrackDataActor(modelContainer: container), tracks: tracks)
    }

    private func makeStore() throws -> Store {
        let schema = Schema([Track.self, Album.self, Artist.self, Playlist.self])
        let configuration = ModelConfiguration(isStoredInMemoryOnly: true)
        let container = try ModelContainer(for: schema, configurations: [configuration])
        return Store(container: container, actor: TrackDataActor(modelContainer: container))
    }

    private func makeRepair(
        _ actor: TrackDataActor,
        reader: any EmbeddedTagReading = ScriptedTagReader(returnsTags: false),
        batchSize: Int = 50,
        backfillStore: (any ImportedTagBackfillStore)? = nil
    ) -> ImportedMetadataRepair {
        ImportedMetadataRepair(
            trackDataActor: actor, tagReader: reader, defaults: defaults, batchSize: batchSize, backfillStore: backfillStore
        )
    }

    private func makeTrack(title: String, url: URL? = nil) -> Track {
        Track(
            url: url ?? URL(filePath: "/imported-metadata-repair/\(UUID().uuidString).wav"),
            title: title,
            artist: "Artist",
            album: "Album",
            audioFormat: "WAV",
            duration: 60
        )
    }

    /// A title as earlier imports stored it: the staged file name without its
    /// extension. Each call generates a new staging identifier.
    private func stagedTitle(_ name: String) -> String {
        ImportStagingName.stagedFileName(for: name)
    }
}

/// Returns lyrics named after each file, or nothing, and records what it read.
/// Throws `CancellationError` for one path to model an interrupted launch, and
/// a read error for another to model an unreadable file.
private actor ScriptedTagReader: EmbeddedTagReading {
    private let cancellingPath: String?
    private let failingPath: String?
    private let blockingPath: String?
    private let returnsTags: Bool
    private let trackNumber: Int?
    private let discNumber: Int?
    private let includesLyrics: Bool
    private(set) var readPaths: [String] = []
    private var blocked: CheckedContinuation<Void, Never>?
    private var blockObservers: [CheckedContinuation<Void, Never>] = []

    init(
        cancellingAt path: String? = nil, failingAt failingPath: String? = nil, blockingAt blockingPath: String? = nil,
        returnsTags: Bool = true, trackNumber: Int? = nil, includesLyrics: Bool = true, discNumber: Int? = nil
    ) {
        cancellingPath = path
        self.failingPath = failingPath
        self.blockingPath = blockingPath
        self.returnsTags = returnsTags
        self.trackNumber = trackNumber
        self.discNumber = discNumber
        self.includesLyrics = includesLyrics
    }

    func waitUntilBlocked() async {
        guard blocked == nil else { return }
        await withCheckedContinuation { blockObservers.append($0) }
    }

    func release() {
        blocked?.resume()
        blocked = nil
    }

    func extractEmbeddedTags(from url: URL) async throws -> EmbeddedTagValues {
        readPaths.append(url.path)
        if url.path == blockingPath {
            await withCheckedContinuation { continuation in
                blocked = continuation
                blockObservers.forEach { $0.resume() }
                blockObservers = []
            }
        }
        if url.path == cancellingPath { throw CancellationError() }
        if url.path == failingPath { throw CocoaError(.fileReadCorruptFile) }
        guard returnsTags else { return EmbeddedTagValues() }
        return EmbeddedTagValues(
            lyrics: includesLyrics ? "Lyrics for \(url.lastPathComponent)" : nil,
            trackNumber: trackNumber,
            discNumber: discNumber
        )
    }
}

/// Reads through the real store but fails every write, as a full disk would.
private actor FailingWriteBackfillStore: ImportedTagBackfillStore {
    let actor: TrackDataActor
    private(set) var writeAttempts = 0

    init(actor: TrackDataActor) {
        self.actor = actor
    }

    func importedTagBackfillPositions() async throws -> [ImportedTagBackfillPosition] {
        try await actor.importedTagBackfillPositions()
    }

    func importedTagBackfillCandidates(ids: [UUID]) async throws -> [ImportedTagBackfillCandidate] {
        try await actor.importedTagBackfillCandidates(ids: ids)
    }

    func applyImportedTagBackfill(_: [ImportedTagBackfillUpdate]) async throws -> Int {
        writeAttempts += 1
        throw TrackDataError.saveFailed(CocoaError(.fileWriteOutOfSpace))
    }

    func metadataEnrichmentTargets() async throws -> [MetadataEnrichmentTarget] {
        try await actor.metadataEnrichmentTargets()
    }
}

/// Records which albums each carry received, without touching any schedule.
@MainActor
private final class RecordingCarrier: EnrichmentCheckpointCarrying {
    let needsCarry: Bool
    private(set) var carriedAlbums: [[String]] = []

    init(needsCarry: Bool) {
        self.needsCarry = needsCarry
    }

    func needsCheckpointCarry() async -> Bool {
        needsCarry
    }

    func carryCheckpoints(from previous: [MetadataEnrichmentTarget], to _: [MetadataEnrichmentTarget]) async {
        carriedAlbums.append(previous.map(\.title))
    }
}
