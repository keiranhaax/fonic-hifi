@testable import Fonic_HiFi
import SwiftData
import Synchronization
import XCTest

final class FileImportProcessorTests: XCTestCase {
    @MainActor
    func testPostCopyMetadataFailureRemovesManagedFile() async throws {
        let managedDirectory = try makeManagedImportDirectory(testCase: self)
        let sourceURL = try makePCMTestAudioFile(fileExtension: "wav", testCase: self)
        let environment = try makeTestEnvironment(
            metadataExtractor: AlwaysFailingMetadataExtractor(),
            musicContainerURL: managedDirectory,
        )
        let file = FileImportProcessor.DiscoveredAudioFile(
            originalURL: sourceURL,
            securityScopedBookmark: nil,
        )

        do {
            _ = try await environment.processor.processAudioFile(file)
            XCTFail("Expected metadata extraction to fail")
        } catch let error as FileImportProcessor.ProcessedFileError {
            // The pipeline reports an unrecognized extraction error with the generic reason.
            XCTAssertEqual(error.message, ImportFailureText.generic)
        } catch {
            XCTFail("Unexpected import error: \(error)")
        }

        XCTAssertTrue(FileManager.default.fileExists(atPath: sourceURL.path))
        XCTAssertTrue(try FileManager.default.contentsOfDirectory(atPath: managedDirectory.path).isEmpty)
        let trackCount = try await environment.trackActor.getTracksCount()
        XCTAssertEqual(trackCount, 0)
    }

    @MainActor
    func testCancellingResultStreamStopsBoundedWorkersAndCleansManagedFiles() async throws {
        let managedDirectory = try makeManagedImportDirectory(testCase: self)
        let sourceFiles = try (0 ..< 5).map { _ in
            try makePCMTestAudioFile(fileExtension: "wav", testCase: self)
        }
        let extractor = BlockingMetadataExtractor()
        let environment = try makeTestEnvironment(
            metadataExtractor: extractor,
            musicContainerURL: managedDirectory,
        )
        let files = sourceFiles.map {
            FileImportProcessor.DiscoveredAudioFile(originalURL: $0, securityScopedBookmark: nil)
        }
        let stream = await environment.processor.processFilesStream(files, maxConcurrentTasks: 2)

        let consumer = Task {
            var resultCount = 0
            for await _ in stream {
                resultCount += 1
            }
            return resultCount
        }

        let reachedConcurrencyLimit = await waitForStartedCount(2, extractor: extractor)
        XCTAssertTrue(reachedConcurrencyLimit)

        consumer.cancel()
        let resultCount = await consumer.value
        let workersStopped = await waitForNoActiveExtractions(extractor)
        let stoppedSnapshot = await extractor.snapshot()

        await extractor.releaseAll()
        let copiedFilesRemoved = await waitForEmptyDirectory(managedDirectory)
        let finalSnapshot = await extractor.snapshot()

        XCTAssertEqual(resultCount, 0, "Cancellation must not be emitted as a generic failure result")
        XCTAssertTrue(workersStopped)
        XCTAssertEqual(stoppedSnapshot.startedCount, 2, "Work must remain bounded by maxConcurrentTasks")
        XCTAssertEqual(stoppedSnapshot.activeCount, 0)
        XCTAssertEqual(stoppedSnapshot.cancelledCount, 2)
        XCTAssertEqual(finalSnapshot.startedCount, stoppedSnapshot.startedCount, "Producer scheduled work after termination")
        XCTAssertTrue(copiedFilesRemoved)
        XCTAssertTrue(sourceFiles.allSatisfy { FileManager.default.fileExists(atPath: $0.path) })
        let trackCount = try await environment.trackActor.getTracksCount()
        XCTAssertEqual(trackCount, 0)
    }

    @MainActor
    func testConcurrentSameSourceImportsCreateOneTrackAndManagedFile() async throws {
        let importCount = 8
        let managedDirectory = try makeManagedImportDirectory(testCase: self)
        let sourceURL = try makePCMTestAudioFile(fileExtension: "wav", testCase: self)
        let extractor = BlockingMetadataExtractor()
        let environment = try makeTestEnvironment(
            metadataExtractor: extractor,
            musicContainerURL: managedDirectory,
        )
        let discovered = FileImportProcessor.DiscoveredAudioFile(
            originalURL: sourceURL,
            securityScopedBookmark: nil,
        )
        let stream = await environment.processor.processFilesStream(
            Array(repeating: discovered, count: importCount),
            maxConcurrentTasks: importCount,
        )
        let consumer = Task {
            var results: [FileImportProcessor.ProcessedFileResult] = []
            for await result in stream {
                results.append(result)
            }
            return results
        }

        let allWorkersReachedExtraction = await waitForAllWaiters(importCount, extractor: extractor)
        let blockedSnapshot = await extractor.snapshot()
        await extractor.releaseAll()
        let results = await consumer.value

        XCTAssertTrue(allWorkersReachedExtraction, "Copy and metadata work should remain concurrent before the claim")
        XCTAssertEqual(blockedSnapshot.activeCount, importCount)
        XCTAssertEqual(results.count, importCount)
        XCTAssertEqual(results.filter(\.succeeded).count, 1)
        XCTAssertEqual(results.filter(\.isDuplicate).count, importCount - 1)
        XCTAssertTrue(results.allSatisfy { $0.error == nil })
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: managedDirectory.path).count, 1)
        XCTAssertTrue(FileManager.default.fileExists(atPath: sourceURL.path))
        let importedTrackCount = try await environment.trackActor.getTracksCount()
        XCTAssertEqual(importedTrackCount, 1)

        let verificationContext = ModelContext(environment.container)
        XCTAssertEqual(try verificationContext.fetch(FetchDescriptor<Artist>()).count, 1)
        XCTAssertEqual(try verificationContext.fetch(FetchDescriptor<Album>()).count, 1)
    }

    func testProcessFilesStreamImportsAudioFiles() async throws {
        let environment = try makeTestEnvironment()
        let processor = environment.processor
        let temporaryFiles = try makeTemporaryFiles(count: 2, testCase: self)

        let discovered = temporaryFiles.map { url in
            FileImportProcessor.DiscoveredAudioFile(originalURL: url, securityScopedBookmark: nil)
        }

        var results: [FileImportProcessor.ProcessedFileResult] = []
        let stream = await processor.processFilesStream(discovered, maxConcurrentTasks: 2)

        for await result in stream {
            results.append(result)
        }

        XCTAssertEqual(results.count, 2)
        XCTAssertEqual(results.filter { $0.identifier != nil }.count, 2)
        XCTAssertTrue(results.allSatisfy { $0.error == nil })
    }

    func testProcessFilesStreamSkipsDuplicateEntries() async throws {
        let environment = try makeTestEnvironment()
        let processor = environment.processor
        let temporaryFiles = try makeTemporaryFiles(count: 1, testCase: self)
        guard let fileURL = temporaryFiles.first else {
            XCTFail("Expected a temporary file for testing")
            return
        }
        let discovered = FileImportProcessor.DiscoveredAudioFile(originalURL: fileURL, securityScopedBookmark: nil)

        var firstPass: [FileImportProcessor.ProcessedFileResult] = []
        let firstStream = await processor.processFilesStream([discovered])
        for await result in firstStream {
            firstPass.append(result)
        }

        XCTAssertEqual(firstPass.count, 1)
        XCTAssertNotNil(firstPass.first?.identifier)

        var secondPass: [FileImportProcessor.ProcessedFileResult] = []
        let secondStream = await processor.processFilesStream([discovered])
        for await result in secondStream {
            secondPass.append(result)
        }

        XCTAssertEqual(secondPass.count, 1)
        XCTAssertNil(secondPass.first?.identifier)
        XCTAssertTrue(secondPass.first?.isDuplicate ?? false)
        XCTAssertNil(secondPass.first?.error)
    }

    func testProcessFilesStreamHandlesMixedResults() async throws {
        let files = try makeTemporaryFiles(count: 3, testCase: self)
        let failingName = files[1].deletingPathExtension().lastPathComponent
        let failingExtractor = ConditionalMetadataExtractor { url in
            url.lastPathComponent.contains(failingName)
        }
        let environment = try makeTestEnvironment(metadataExtractor: failingExtractor)
        let processor = environment.processor

        let discovered = files.map { url in
            FileImportProcessor.DiscoveredAudioFile(originalURL: url, securityScopedBookmark: nil)
        }

        var results: [FileImportProcessor.ProcessedFileResult] = []
        let stream = await processor.processFilesStream(discovered, maxConcurrentTasks: 3)

        for await result in stream {
            results.append(result)
        }

        XCTAssertEqual(results.count, 3)
        XCTAssertEqual(results.filter { $0.identifier != nil }.count, 2)
        XCTAssertEqual(results.filter { $0.error != nil }.count, 1)
        // An unrecognized error is reported with the generic reason, not its internal text.
        XCTAssertTrue(results.contains { $0.error?.message == ImportFailureText.generic })
    }

    func testDiscoverAudioFilesStreamEnumeratesDirectory() async throws {
        let environment = try makeTestEnvironment()
        let processor = environment.processor
        let files = try makeTemporaryFiles(count: 3, testCase: self)
        guard let directory = files.first?.deletingLastPathComponent() else {
            XCTFail("Expected a directory for discovery streaming")
            return
        }

        var discovered: [FileImportProcessor.DiscoveredAudioFile] = []
        let stream = await processor.discoverAudioFilesStream(from: [directory])

        for await file in stream {
            discovered.append(file)
        }

        XCTAssertEqual(discovered.count, files.count)
        let expectedNames = Set(files.map { $0.lastPathComponent })
        let yieldedNames = Set(discovered.map { $0.originalURL.lastPathComponent })
        XCTAssertEqual(yieldedNames, expectedNames)
    }

    func testProcessFilesStreamSupportsAsyncSequenceInput() async throws {
        let environment = try makeTestEnvironment()
        let processor = environment.processor
        let temporaryFiles = try makeTemporaryFiles(count: 2, testCase: self)

        let discovered = temporaryFiles.map { url in
            FileImportProcessor.DiscoveredAudioFile(originalURL: url, securityScopedBookmark: nil)
        }

        let (stream, continuation) = AsyncStream<FileImportProcessor.DiscoveredAudioFile>.makeStream()
        Task {
            for file in discovered {
                continuation.yield(file)
            }
            continuation.finish()
        }

        var results: [FileImportProcessor.ProcessedFileResult] = []
        let resultStream = await processor.processFilesStream(stream, maxConcurrentTasks: 2)

        for await result in resultStream {
            results.append(result)
        }

        XCTAssertEqual(results.count, discovered.count)
        XCTAssertEqual(results.filter { $0.identifier != nil }.count, discovered.count)
    }

    func testProcessFilesBatchReturnsAggregatedResults() async throws {
        let environment = try makeTestEnvironment()
        let processor = environment.processor
        let temporaryFiles = try makeTemporaryFiles(count: 2, testCase: self)

        let discovered = temporaryFiles.map { url in
            FileImportProcessor.DiscoveredAudioFile(originalURL: url, securityScopedBookmark: nil)
        }

        let results = await processor.processFiles(discovered, maxConcurrentTasks: 2)

        XCTAssertEqual(results.count, 2)
        XCTAssertEqual(results.filter { $0.identifier != nil }.count, 2)
        XCTAssertTrue(results.allSatisfy { $0.error == nil })
    }

    @MainActor
    func testUntaggedFileTitleComesFromSourceNameRatherThanStagedCopy() async throws {
        let managedDirectory = try makeManagedImportDirectory(testCase: self)
        let sourceDirectory = try makeTemporaryTestDirectory(named: "UntaggedTitle", testCase: self)
        let sourceURL = sourceDirectory.appendingPathComponent("Morning Light.wav")
        try makeValidPCMTestWAVData().write(to: sourceURL)
        let environment = try makeTestEnvironment(
            metadataExtractor: MetadataExtractionService(formatDetectionService: AudioFormatDetectionManager()),
            musicContainerURL: managedDirectory,
        )
        let file = FileImportProcessor.DiscoveredAudioFile(originalURL: sourceURL, securityScopedBookmark: nil)

        let results = await environment.processor.processFiles([file], maxConcurrentTasks: 1)

        XCTAssertEqual(results.filter(\.succeeded).count, 1)
        let track = try XCTUnwrap(ModelContext(environment.container).fetch(FetchDescriptor<Track>()).first)
        XCTAssertEqual(track.title, "Morning Light")
        XCTAssertEqual(track.url.lastPathComponent, "Morning Light.wav")
    }

    @MainActor
    func testUntaggedFilesInAPickedFolderTakeNamesFromTheirFolders() async throws {
        let managedDirectory = try makeManagedImportDirectory(testCase: self)
        let root = try makeTemporaryTestDirectory(named: "FolderNames", testCase: self)
        let pickedFolder = root.appendingPathComponent("Music", isDirectory: true)
        let albumFolder = pickedFolder.appendingPathComponent("Some Artist/Some Album", isDirectory: true)
        try FileManager.default.createDirectory(at: albumFolder, withIntermediateDirectories: true)
        try makeValidPCMTestWAVData().write(to: albumFolder.appendingPathComponent("01 First Light.wav"))
        let looseAlbum = pickedFolder.appendingPathComponent("Loose Album", isDirectory: true)
        try FileManager.default.createDirectory(at: looseAlbum, withIntermediateDirectories: true)
        try makeValidPCMTestWAVData().write(to: looseAlbum.appendingPathComponent("02 Second Light.wav"))
        let container = try ModelContainer(
            for: Schema(versionedSchema: SchemaV5.self),
            configurations: [ModelConfiguration(isStoredInMemoryOnly: true)]
        )
        let processor = FileImportProcessor(
            trackDataActor: TrackDataActor(modelContainer: container),
            metadataExtractor: MetadataExtractionService(formatDetectionService: AudioFormatDetectionManager()),
            securityAccessor: StubSecurityAccessor(),
            musicContainerURL: managedDirectory,
        )

        let discovered = await processor.discoverAudioFiles(from: [pickedFolder])
        XCTAssertEqual(
            Set(discovered.map(\.folderNames)), [["Music", "Some Artist", "Some Album"], ["Music", "Loose Album"]]
        )
        let results = await processor.processFiles(discovered, maxConcurrentTasks: 1)

        XCTAssertEqual(results.filter(\.succeeded).count, 2)
        let tracks = try ModelContext(container).fetch(FetchDescriptor<Track>())
        let track = try XCTUnwrap(tracks.first { $0.title == "First Light" })
        XCTAssertEqual(track.trackNumber, 1)
        XCTAssertEqual(track.artist, "Some Artist")
        XCTAssertEqual(track.album, "Some Album")
        let loose = try XCTUnwrap(tracks.first { $0.title == "Second Light" })
        XCTAssertEqual(loose.album, "Loose Album")
        XCTAssertEqual(loose.artist, "Unknown Artist", "The picked folder is never an artist")
    }

    @MainActor
    func testImportStoresEmbeddedLyricsNumbersAndReplayGain() async throws {
        let managedDirectory = try makeManagedImportDirectory(testCase: self)
        let sourceURL = try TaggedAudioFixture.flac(
            comments: [
                ("TITLE", "Tagged Song"),
                ("TRACKNUMBER", "5"),
                ("TRACKTOTAL", "9"),
                ("DISCNUMBER", "2"),
                ("LYRICS", "First line\nSecond line"),
                ("REPLAYGAIN_TRACK_GAIN", "-3.00 dB"),
            ],
            testCase: self
        )
        let environment = try makeTestEnvironment(
            metadataExtractor: MetadataExtractionService(formatDetectionService: AudioFormatDetectionManager()),
            musicContainerURL: managedDirectory,
        )
        let file = FileImportProcessor.DiscoveredAudioFile(originalURL: sourceURL, securityScopedBookmark: nil)

        let results = await environment.processor.processFiles([file], maxConcurrentTasks: 1)

        XCTAssertEqual(results.filter(\.succeeded).count, 1)
        let track = try XCTUnwrap(ModelContext(environment.container).fetch(FetchDescriptor<Track>()).first)
        XCTAssertEqual(track.title, "Tagged Song")
        XCTAssertEqual(track.lyrics, "First line\nSecond line")
        XCTAssertEqual(track.trackNumber, 5)
        XCTAssertEqual(track.totalTracks, 9)
        XCTAssertEqual(track.discNumber, 2)
        XCTAssertEqual(try XCTUnwrap(track.replayGainTrack), -3, accuracy: 0.001)
    }

    @MainActor
    func testManagedSourceIsADuplicateWithoutAnotherCopy() async throws {
        let managedDirectory = try makeManagedImportDirectory(testCase: self)
        let schema = Schema([Track.self])
        let container = try ModelContainer(for: schema, configurations: [ModelConfiguration(isStoredInMemoryOnly: true)])
        let trackActor = TrackDataActor(modelContainer: container)
        let copiedSources = MaterializedURLRecorder()
        let processor = FileImportProcessor(
            trackDataActor: trackActor,
            metadataExtractor: StubMetadataExtractor(),
            securityAccessor: StubSecurityAccessor(),
            musicContainerURL: managedDirectory,
            coordinatedCopy: { source, destination in
                copiedSources.record(source)
                try FileImportProcessor.copyFileContents(from: source, to: destination)
            },
        )
        let source = try XCTUnwrap(makeTemporaryFiles(count: 1, testCase: self).first)
        let first = await processor.processFiles(
            [FileImportProcessor.DiscoveredAudioFile(originalURL: source, securityScopedBookmark: nil)],
            maxConcurrentTasks: 1
        )
        XCTAssertEqual(first.filter(\.succeeded).count, 1)
        let managedURL = try XCTUnwrap(ModelContext(container).fetch(FetchDescriptor<Track>()).first?.url)

        // Picking the library's own copy, for example through the Files app.
        let second = await processor.processFiles(
            [FileImportProcessor.DiscoveredAudioFile(originalURL: managedURL, securityScopedBookmark: nil)],
            maxConcurrentTasks: 1
        )

        XCTAssertTrue(second.first?.isDuplicate == true)
        XCTAssertEqual(copiedSources.urls.count, 1, "The managed file is recognized before it is copied")
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: managedDirectory.path).count, 1)
        let trackCount = try await trackActor.getTracksCount()
        XCTAssertEqual(trackCount, 1)
    }

    @MainActor
    func testNewImportKeepsOffTheManagedNameOfAMissingTrack() async throws {
        let managedDirectory = try makeManagedImportDirectory(testCase: self)
        let environment = try makeTestEnvironment(
            metadataExtractor: MetadataExtractionService(formatDetectionService: AudioFormatDetectionManager()),
            musicContainerURL: managedDirectory,
        )
        let firstFile = try makeNamedSourceFile("Morning Light.wav", testCase: self)
        let secondFile = try makeNamedSourceFile("Morning Light.wav", testCase: self)

        let first = await environment.processor.processFiles([firstFile], maxConcurrentTasks: 1)
        XCTAssertEqual(first.filter(\.succeeded).count, 1)
        let lostURL = try XCTUnwrap(ModelContext(environment.container).fetch(FetchDescriptor<Track>()).first?.url)
        try FileManager.default.removeItem(at: lostURL)

        // A different recording with the same file name finds the path free on disk,
        // but the missing track still owns that name.
        let second = await environment.processor.processFiles([secondFile], maxConcurrentTasks: 1)

        XCTAssertEqual(second.filter(\.succeeded).count, 1)
        let tracks = try ModelContext(environment.container).fetch(FetchDescriptor<Track>())
        XCTAssertEqual(tracks.count, 2)
        let lost = try XCTUnwrap(tracks.first { $0.url == lostURL })
        let added = try XCTUnwrap(tracks.first { $0.id != lost.id })
        XCTAssertNotEqual(added.url, lostURL)
        XCTAssertNotEqual(added.fileName, lost.fileName)
        XCTAssertTrue(FileManager.default.fileExists(atPath: added.url.path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: lostURL.path))
    }

    @MainActor
    func testReimportingAMissingTracksSourceRepairsTheSameTrack() async throws {
        // The source looks known to the cache until the launch check marks the
        // track unavailable, and unknown to it afterwards.
        for markedUnavailable in [false, true] {
            let managedDirectory = try makeManagedImportDirectory(testCase: self)
            let environment = try makeTestEnvironment(
                metadataExtractor: MetadataExtractionService(formatDetectionService: AudioFormatDetectionManager()),
                musicContainerURL: managedDirectory,
            )
            let file = try makeNamedSourceFile("Morning Light.wav", testCase: self)

            let first = await environment.processor.processFiles([file], maxConcurrentTasks: 1)
            XCTAssertEqual(first.filter(\.succeeded).count, 1)
            let context = ModelContext(environment.container)
            let original = try XCTUnwrap(context.fetch(FetchDescriptor<Track>()).first)
            let trackID = original.id
            let lostURL = original.url
            if markedUnavailable {
                original.unavailableCheckCount = 2
                original.unavailableSince = Date(timeIntervalSinceNow: -3_600)
                original.availabilityLastCheckedAt = .now
                try context.save()
            }
            try FileManager.default.removeItem(at: lostURL)

            let second = await environment.processor.processFiles([file], maxConcurrentTasks: 1)

            XCTAssertEqual(second.first?.isDuplicate, true, "markedUnavailable: \(markedUnavailable)")
            XCTAssertEqual(second.first?.repairedTrack, true, "markedUnavailable: \(markedUnavailable)")
            let tracks = try ModelContext(environment.container).fetch(FetchDescriptor<Track>())
            XCTAssertEqual(tracks.count, 1)
            let repaired = try XCTUnwrap(tracks.first)
            XCTAssertEqual(repaired.id, trackID)
            XCTAssertNotEqual(repaired.url, lostURL)
            XCTAssertTrue(FileManager.default.fileExists(atPath: repaired.url.path))
            XCTAssertEqual(repaired.fileName, repaired.url.deletingPathExtension().lastPathComponent)
            XCTAssertEqual(repaired.fileExtension, "wav")
            XCTAssertEqual(repaired.unavailableCheckCount, 0)
            XCTAssertNil(repaired.unavailableSince)
            XCTAssertNil(repaired.availabilityLastCheckedAt)
            XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: managedDirectory.path).count, 1)
        }
    }

    @MainActor
    func testDamagedFileFailsWithOneReasonThatNeverNamesTheStagedCopy() async throws {
        let managedDirectory = try makeManagedImportDirectory(testCase: self)
        let sourceDirectory = try makeTemporaryTestDirectory(named: "DamagedImport", testCase: self)
        let sourceURL = sourceDirectory.appendingPathComponent("Damaged Song.wav")
        // A real WAV whose payload was cut short, as an interrupted download leaves it.
        try makeValidPCMTestWAVData().dropLast(4_000).write(to: sourceURL)
        let environment = try makeTestEnvironment(
            metadataExtractor: MetadataExtractionService(formatDetectionService: AudioFormatDetectionManager()),
            musicContainerURL: managedDirectory,
        )
        let file = FileImportProcessor.DiscoveredAudioFile(originalURL: sourceURL, securityScopedBookmark: nil)

        let results = await environment.processor.processFiles([file], maxConcurrentTasks: 1)

        let message = try XCTUnwrap(results.first?.error?.message)
        XCTAssertEqual(message, ImportFailureText.damaged)
        XCTAssertFalse(message.contains(ImportStagingName.prefix))
        XCTAssertTrue(try FileManager.default.contentsOfDirectory(atPath: managedDirectory.path).isEmpty)
    }

    func testFailureReasonsAreUserFacing() {
        let staged = URL(filePath: "/Music/" + ImportStagingName.stagedFileName(for: "Song.flac"))
        XCTAssertEqual(
            FileImportProcessor.importFailureReason(for: MetadataExtractionError.invalidFormat(staged)),
            ImportFailureText.undecodable
        )
        XCTAssertEqual(FileImportProcessor.importFailureReason(for: CocoaError(.fileWriteOutOfSpace)), ImportFailureText.outOfSpace)
        XCTAssertEqual(
            FileImportProcessor.importFailureReason(for: FileImportProcessor.UbiquitousDownloadError.stalled),
            FileImportProcessor.UbiquitousDownloadError.stalled.errorDescription
        )
        XCTAssertEqual(FileImportProcessor.importFailureReason(for: POSIXError(.ENOSPC)), ImportFailureText.outOfSpace)
        XCTAssertEqual(FileImportProcessor.importFailureReason(for: URLError(.badURL)), ImportFailureText.generic)
    }

    @MainActor
    func testEachImportedFileIsFormatDetectedOnce() async throws {
        let managedDirectory = try makeManagedImportDirectory(testCase: self)
        let detector = CountingFormatDetector()
        let schema = Schema([Track.self])
        let container = try ModelContainer(for: schema, configurations: [ModelConfiguration(isStoredInMemoryOnly: true)])
        let processor = FileImportProcessor(
            trackDataActor: TrackDataActor(modelContainer: container),
            metadataExtractor: MetadataExtractionService(formatDetectionService: detector),
            securityAccessor: StubSecurityAccessor(),
            musicContainerURL: managedDirectory,
            formatValidator: { url in try await detector.detectFormat(at: url) },
        )
        let files = try makeTemporaryFiles(count: 3, testCase: self).map {
            FileImportProcessor.DiscoveredAudioFile(originalURL: $0, securityScopedBookmark: nil)
        }

        let results = await processor.processFiles(files, maxConcurrentTasks: 2)

        XCTAssertEqual(results.filter(\.succeeded).count, 3)
        let detections = await detector.detectionCount
        XCTAssertEqual(detections, 3, "Validation's result is reused by metadata extraction")
    }

    func testCopiesKeepTheSourceDatesWhetherClonedOrCopied() throws {
        let directory = try makeTemporaryTestDirectory(named: "CopyDates", testCase: self)
        let source = directory.appendingPathComponent("source.bin")
        try Data((0 ..< 10_000).map { UInt8($0 % 251) }).write(to: source)
        let modified = Date(timeIntervalSince1970: 1_000_000_000)
        try FileManager.default.setAttributes([.modificationDate: modified], ofItemAtPath: source.path)

        for allowsClone in [true, false] {
            let destination = directory.appendingPathComponent("copy-\(allowsClone).bin")
            try FileImportProcessor.copyFileContents(from: source, to: destination, chunkSize: 4_096, allowsClone: allowsClone)

            let attributes = try FileManager.default.attributesOfItem(atPath: destination.path)
            let copiedDate = try XCTUnwrap(attributes[.modificationDate] as? Date)
            XCTAssertEqual(copiedDate.timeIntervalSince1970, modified.timeIntervalSince1970, accuracy: 1, "clone: \(allowsClone)")
            XCTAssertEqual(try Data(contentsOf: destination), try Data(contentsOf: source))
        }
    }

    @MainActor
    func testImportedTrackKeepsTheSourceFileModificationDate() async throws {
        let managedDirectory = try makeManagedImportDirectory(testCase: self)
        let source = try XCTUnwrap(makeTemporaryFiles(count: 1, testCase: self).first)
        let modified = Date(timeIntervalSince1970: 1_000_000_000)
        try FileManager.default.setAttributes([.modificationDate: modified], ofItemAtPath: source.path)
        let environment = try makeTestEnvironment(musicContainerURL: managedDirectory)

        let results = await environment.processor.processFiles(
            [FileImportProcessor.DiscoveredAudioFile(originalURL: source, securityScopedBookmark: nil)],
            maxConcurrentTasks: 1
        )

        XCTAssertEqual(results.filter(\.succeeded).count, 1)
        let track = try XCTUnwrap(ModelContext(environment.container).fetch(FetchDescriptor<Track>()).first)
        XCTAssertEqual(track.dateModified.timeIntervalSince1970, modified.timeIntervalSince1970, accuracy: 1)
    }

    func testWriteErrorDuringTheByteCopyEndsTheCopyWithThatError() throws {
        let directory = try makeTemporaryTestDirectory(named: "CopyWriteError", testCase: self)
        let source = directory.appendingPathComponent("source.bin")
        try Data(repeating: 7, count: 8 * 1_048_576).write(to: source)
        let destination = directory.appendingPathComponent("copy.bin")

        // A file-size limit makes copyfile's writes fail partway, like a full
        // disk. Without stopping on the error, copyfile would retry forever.
        let previousHandler = signal(SIGXFSZ, SIG_IGN)
        var previousLimit = rlimit()
        getrlimit(RLIMIT_FSIZE, &previousLimit)
        var limit = rlimit(rlim_cur: 1_048_576, rlim_max: previousLimit.rlim_max)
        setrlimit(RLIMIT_FSIZE, &limit)
        let outcome = Result {
            try FileImportProcessor.copyFileContents(from: source, to: destination, chunkSize: 65_536, allowsClone: false)
        }
        setrlimit(RLIMIT_FSIZE, &previousLimit)
        signal(SIGXFSZ, previousHandler)

        XCTAssertThrowsError(try outcome.get()) { error in
            XCTAssertEqual((error as? POSIXError)?.code, .EFBIG)
            XCTAssertEqual(FileImportProcessor.importFailureReason(for: error), ImportFailureText.notCopied)
        }
        XCTAssertFalse(FileManager.default.fileExists(atPath: destination.path))
    }

    func testCopyStopsOnDataErrorsButSkipsAttributesItCannotSet() {
        let action = FileImportProcessor.copyStatusAction
        XCTAssertEqual(action(COPYFILE_COPY_DATA, COPYFILE_ERR, false), COPYFILE_QUIT, "A failed write is not retried")
        XCTAssertEqual(action(COPYFILE_COPY_XATTR, COPYFILE_ERR, false), COPYFILE_SKIP, "An attribute error skips that attribute")
        XCTAssertEqual(action(COPYFILE_COPY_XATTR, COPYFILE_ERR, true), COPYFILE_QUIT, "Cancellation stops any step")
        XCTAssertEqual(action(COPYFILE_COPY_DATA, COPYFILE_PROGRESS, false), COPYFILE_CONTINUE)
        XCTAssertEqual(action(COPYFILE_COPY_DATA, COPYFILE_PROGRESS, true), COPYFILE_QUIT)
    }

    func testChunkedCopyCopiesEveryByte() throws {
        let directory = try makeTemporaryTestDirectory(named: "ChunkedCopy", testCase: self)
        let source = directory.appendingPathComponent("source.bin")
        let payload = Data((0 ..< 10_000).map { UInt8($0 % 251) })
        try payload.write(to: source)
        let destination = directory.appendingPathComponent("copy.bin")
        var chunkSizes: [Int] = []

        try FileImportProcessor.copyFileContents(from: source, to: destination, chunkSize: 4_096, allowsClone: false) {
            chunkSizes.append($0)
        }

        XCTAssertEqual(try Data(contentsOf: destination), payload)
        XCTAssertEqual(chunkSizes, [4_096, 8_192, 10_000], "Progress arrives per block as bytes copied so far")
    }

    func testCancelledCopyStopsAtTheNextChunkAndRemovesThePartialFile() async throws {
        let directory = try makeTemporaryTestDirectory(named: "ChunkedCopy", testCase: self)
        let source = directory.appendingPathComponent("source.bin")
        // 4 MiB in 64 KiB blocks: well above the volume block size, so the
        // copy really runs in many blocks and a stop is a mid-file stop.
        let fileSize = 4 * 1_048_576
        try Data((0 ..< fileSize).map { UInt8($0 % 251) }).write(to: source)
        let destination = directory.appendingPathComponent("copy.bin")

        let copy = Task { () -> (reported: [Int], cancelled: Bool) in
            var reported: [Int] = []
            do {
                try FileImportProcessor.copyFileContents(
                    from: source, to: destination, chunkSize: 65_536, allowsClone: false
                ) { copied in
                    reported.append(copied)
                    // Cancel as if the person tapped Cancel during the first block.
                    withUnsafeCurrentTask { $0?.cancel() }
                }
                return (reported, false)
            } catch {
                return (reported, error is CancellationError)
            }
        }
        let outcome = await copy.value

        XCTAssertTrue(outcome.cancelled)
        XCTAssertEqual(outcome.reported.count, 1, "The copy stops at the next block")
        XCTAssertLessThan(outcome.reported.first ?? fileSize, fileSize, "It stopped before the end of the file")
        XCTAssertFalse(FileManager.default.fileExists(atPath: destination.path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: source.path))
    }

    @MainActor
    func testStalledSourceDownloadFailsOnlyThatFileBeforeCopying() async throws {
        let managedDirectory = try makeManagedImportDirectory(testCase: self)
        let sourceFiles = try makeTemporaryFiles(count: 2, testCase: self)
        let stalledURL = sourceFiles[0].standardizedFileURL
        let materializedURLs = MaterializedURLRecorder()
        let environment = try makeTestEnvironment(
            musicContainerURL: managedDirectory,
            materializer: { url in
                materializedURLs.record(url.standardizedFileURL)
                if url.standardizedFileURL == stalledURL {
                    throw FileImportProcessor.UbiquitousDownloadError.stalled
                }
            },
        )
        let files = sourceFiles.map {
            FileImportProcessor.DiscoveredAudioFile(originalURL: $0, securityScopedBookmark: nil)
        }

        let results = await environment.processor.processFiles(files, maxConcurrentTasks: 2)

        XCTAssertEqual(Set(materializedURLs.urls), Set(sourceFiles.map(\.standardizedFileURL)))
        let stalledResult = try XCTUnwrap(results.first { $0.file.originalURL.standardizedFileURL == stalledURL })
        XCTAssertEqual(
            stalledResult.errorDescription,
            FileImportProcessor.UbiquitousDownloadError.stalled.errorDescription
        )
        XCTAssertEqual(results.filter(\.succeeded).count, 1)
        XCTAssertTrue(sourceFiles.allSatisfy { FileManager.default.fileExists(atPath: $0.path) })
        // Only the successfully imported file reaches the managed container.
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: managedDirectory.path).count, 1)
        let trackCount = try await environment.trackActor.getTracksCount()
        XCTAssertEqual(trackCount, 1)
    }
}

// MARK: - Test Helpers

private struct TestEnvironment {
    let processor: FileImportProcessor
    let container: ModelContainer
    let trackActor: TrackDataActor
}

private func makeTestEnvironment(
    metadataExtractor: MetadataExtracting = StubMetadataExtractor(),
    musicContainerURL: URL? = nil,
    materializer: FileImportProcessor.Materializer? = nil,
) throws -> TestEnvironment {
    let schema = Schema([Track.self])
    let configuration = ModelConfiguration(isStoredInMemoryOnly: true)
    let container = try ModelContainer(for: schema, configurations: [configuration])
    let trackActor = TrackDataActor(modelContainer: container)

    let processor = if let materializer {
        FileImportProcessor(
            trackDataActor: trackActor,
            metadataExtractor: metadataExtractor,
            securityAccessor: StubSecurityAccessor(),
            musicContainerURL: musicContainerURL,
            materializer: materializer,
        )
    } else {
        FileImportProcessor(
            trackDataActor: trackActor,
            metadataExtractor: metadataExtractor,
            securityAccessor: StubSecurityAccessor(),
            musicContainerURL: musicContainerURL,
        )
    }

    return TestEnvironment(processor: processor, container: container, trackActor: trackActor)
}

private func makeTemporaryFiles(count: Int, testCase: XCTestCase) throws -> [URL] {
    let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)

    var urls: [URL] = []
    for index in 0..<count {
        let url = directory.appendingPathComponent("track\(index).wav")
        let frameCount = max(441, (index + 1) * 256)
        try makeValidPCMTestWAVData(frameCount: frameCount).write(to: url)
        urls.append(url)
    }

    testCase.addTeardownBlock {
        try? FileManager.default.removeItem(at: directory)
    }

    return urls
}

private struct StubMetadataExtractor: MetadataExtracting {
    func extractTrackMetadata(from url: URL) async throws -> TrackMetadata {
        TrackMetadata(
            url: url,
            title: url.lastPathComponent,
            artist: "Artist",
            album: "Album",
            audioFormat: "FLAC",
            duration: 180,
            sampleRate: 96_000,
            bitDepth: 24,
            channels: 2,
            isLossless: true,
            sourceURL: url
        )
    }
}

/// Real detection that counts how often it runs.
private actor CountingFormatDetector: FormatDetectionService {
    private let detector = AudioFormatDetectionManager()
    private(set) var detectionCount = 0

    func detectFormat(at url: URL) async throws -> AudioFileInfo {
        detectionCount += 1
        return try await detector.detectFormat(at: url)
    }

    func validateFile(at url: URL) async -> Bool {
        await detector.validateFile(at: url)
    }

    func isFormatSupported(_: AudioFormat) -> Bool {
        true
    }

    func getFormatCapabilities(_: AudioFormat) -> FormatCapabilities? {
        nil
    }
}

private final class MaterializedURLRecorder: Sendable {
    private let storage = Mutex<[URL]>([])

    var urls: [URL] { storage.withLock { $0 } }

    func record(_ url: URL) {
        storage.withLock { $0.append(url) }
    }
}

private struct StubSecurityAccessor: SecurityScopedAccessing {
    func startAccessing(_ url: URL) -> Bool { url.startAccessingSecurityScopedResource() }

    func stopAccessing(_ url: URL) {
        url.stopAccessingSecurityScopedResource()
    }
}

private struct ConditionalMetadataExtractor: MetadataExtracting, Sendable {
    let shouldFail: @Sendable (URL) -> Bool

    func extractTrackMetadata(from url: URL) async throws -> TrackMetadata {
        if shouldFail(url) {
            throw NSError(domain: "ConditionalMetadataExtractor", code: 1, userInfo: [NSLocalizedDescriptionKey: "metadata unavailable"])
        }
        return try await StubMetadataExtractor().extractTrackMetadata(from: url)
    }
}

private enum InjectedMetadataError: Error {
    case failure
}

private struct AlwaysFailingMetadataExtractor: MetadataExtracting {
    func extractTrackMetadata(from _: URL) async throws -> TrackMetadata {
        throw InjectedMetadataError.failure
    }
}

private actor BlockingMetadataExtractor: MetadataExtracting {
    struct Snapshot: Sendable {
        let startedCount: Int
        let activeCount: Int
        let cancelledCount: Int
        let waitingCount: Int
    }

    private var startedCount = 0
    private var activeCount = 0
    private var cancelledCount = 0
    private var waiters: [UUID: CheckedContinuation<Void, Error>] = [:]

    func extractTrackMetadata(from url: URL) async throws -> TrackMetadata {
        let waiterID = UUID()
        startedCount += 1
        activeCount += 1

        do {
            try await withTaskCancellationHandler {
                try await withCheckedThrowingContinuation { continuation in
                    waiters[waiterID] = continuation
                }
            } onCancel: {
                Task {
                    await self.cancelWaiter(id: waiterID)
                }
            }
            try Task.checkCancellation()
            let metadata = try await StubMetadataExtractor().extractTrackMetadata(from: url)
            activeCount -= 1
            return metadata
        } catch {
            activeCount -= 1
            if error is CancellationError {
                cancelledCount += 1
            }
            throw error
        }
    }

    func snapshot() -> Snapshot {
        Snapshot(
            startedCount: startedCount,
            activeCount: activeCount,
            cancelledCount: cancelledCount,
            waitingCount: waiters.count,
        )
    }

    func releaseAll() {
        let continuations = Array(waiters.values)
        waiters.removeAll()
        continuations.forEach { $0.resume() }
    }

    private func cancelWaiter(id: UUID) {
        guard let continuation = waiters.removeValue(forKey: id) else { return }
        continuation.resume(throwing: CancellationError())
    }
}

@MainActor
private func makeManagedImportDirectory(testCase: XCTestCase) throws -> URL {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
    let managedDirectory = root.appendingPathComponent("Music", isDirectory: true)
    testCase.addTeardownBlock {
        try? FileManager.default.removeItem(at: root)
    }
    return managedDirectory
}

/// A valid WAV with this file name in a directory of its own, so two calls with
/// the same name are two different sources.
@MainActor
private func makeNamedSourceFile(
    _ name: String,
    testCase: XCTestCase
) throws -> FileImportProcessor.DiscoveredAudioFile {
    let directory = try makeTemporaryTestDirectory(named: "NamedSource", testCase: testCase)
    let url = directory.appendingPathComponent(name)
    try makeValidPCMTestWAVData().write(to: url)
    return FileImportProcessor.DiscoveredAudioFile(originalURL: url, securityScopedBookmark: nil)
}

private func waitForStartedCount(_ expectedCount: Int, extractor: BlockingMetadataExtractor) async -> Bool {
    let clock = ContinuousClock()
    let deadline = clock.now.advanced(by: .seconds(2))
    while clock.now < deadline {
        if await extractor.snapshot().startedCount >= expectedCount {
            return true
        }
        await Task.yield()
    }
    return await extractor.snapshot().startedCount >= expectedCount
}

private func waitForAllWaiters(_ expectedCount: Int, extractor: BlockingMetadataExtractor) async -> Bool {
    let clock = ContinuousClock()
    let deadline = clock.now.advanced(by: .seconds(2))
    while clock.now < deadline {
        let snapshot = await extractor.snapshot()
        if snapshot.startedCount >= expectedCount, snapshot.waitingCount >= expectedCount {
            return true
        }
        await Task.yield()
    }
    let snapshot = await extractor.snapshot()
    return snapshot.startedCount >= expectedCount && snapshot.waitingCount >= expectedCount
}

private func waitForNoActiveExtractions(_ extractor: BlockingMetadataExtractor) async -> Bool {
    let clock = ContinuousClock()
    let deadline = clock.now.advanced(by: .seconds(2))
    while clock.now < deadline {
        if await extractor.snapshot().activeCount == 0 {
            return true
        }
        await Task.yield()
    }
    return await extractor.snapshot().activeCount == 0
}

private func waitForEmptyDirectory(_ directory: URL) async -> Bool {
    let clock = ContinuousClock()
    let deadline = clock.now.advanced(by: .seconds(2))
    while clock.now < deadline {
        if (try? FileManager.default.contentsOfDirectory(atPath: directory.path).isEmpty) == true {
            return true
        }
        await Task.yield()
    }
    return (try? FileManager.default.contentsOfDirectory(atPath: directory.path).isEmpty) == true
}
