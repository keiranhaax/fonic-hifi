@testable import Fonic_HiFi
import Combine
import Foundation
import os
import SwiftData
import Synchronization
import XCTest

@MainActor
final class LibraryImportServiceTests: XCTestCase {
    private let metricsDefaultsKey = "com.fonichifi.metrics.enabled"

    override func tearDown() async throws {
        Metrics.setSinkForTesting(nil)
        Metrics.enable(false)
        UserDefaults.standard.removeObject(forKey: metricsDefaultsKey)
        try await super.tearDown()
    }

    func testCancellingNoResultPipelineCancelsDiscoveryProducer() async throws {
        let schema = Schema([Track.self])
        let configuration = ModelConfiguration(isStoredInMemoryOnly: true)
        let container = try ModelContainer(for: schema, configurations: [configuration])
        let trackActor = TrackDataActor(modelContainer: container)
        let checkpoint = ControlledDiscoveryCheckpoint()
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        let managedDirectory = root.appendingPathComponent("Music", isDirectory: true)
        addTeardownBlock {
            try? FileManager.default.removeItem(at: root)
        }

        let sourceURL = try makePCMTestAudioFile(fileExtension: "wav", testCase: self)
        let processor = FileImportProcessor(
            trackDataActor: trackActor,
            metadataExtractor: TestMetadataExtractor(),
            musicContainerURL: managedDirectory,
            discoveryCheckpoint: {
                await checkpoint.wait()
            },
        )
        let service = LibraryImportService(fileProcessor: processor, fileProcessingConcurrency: 1)
        let pipelineFinished = expectation(description: "Cancelled no-result pipeline finished")
        let pipelineTask = Task { @MainActor in
            await service.executeImportPipeline(urls: [sourceURL])
            pipelineFinished.fulfill()
        }

        let discoveryStarted = await waitForDiscoveryCheckpoint(checkpoint)
        XCTAssertTrue(discoveryStarted)
        guard case let .running(sessionID) = service.importOutcome else {
            XCTFail("Expected a running import outcome")
            return
        }

        pipelineTask.cancel()
        await fulfillment(of: [pipelineFinished], timeout: 1)

        let checkpointSnapshot = await checkpoint.snapshot()
        await checkpoint.releaseAll()
        _ = await pipelineTask.result

        XCTAssertEqual(checkpointSnapshot.startedCount, 1)
        XCTAssertEqual(checkpointSnapshot.cancelledCount, 1)
        XCTAssertNil(checkpointSnapshot.unexpectedErrorDescription)
        XCTAssertEqual(service.statusMessage, "Import cancelled")
        XCTAssertEqual(service.importOutcome, .cancelled(sessionID: sessionID))
        XCTAssertFalse(service.isImportComplete)
        XCTAssertFalse(service.isImporting)
        XCTAssertTrue(FileManager.default.fileExists(atPath: sourceURL.path))
        XCTAssertTrue(try FileManager.default.contentsOfDirectory(atPath: managedDirectory.path).isEmpty)
        let trackCount = try await trackActor.getTracksCount()
        XCTAssertEqual(trackCount, 0)
    }

    func testImportFilesSkipsDuplicates() async throws {
        let environment = try makeImportTestEnvironment()
        let service = environment.service
        let temporaryFiles = try makeTemporaryAudioFiles(count: 1, testCase: self)
        guard let fileURL = temporaryFiles.first else {
            XCTFail("Expected a temporary file for testing")
            return
        }

        await service.executeImportPipeline(urls: [fileURL])
        XCTAssertEqual(service.importedTrackCount, 1)
        guard case .completed(_, 1, 0, 0) = service.importOutcome else {
            XCTFail("Expected the first import to add the file, got \(service.importOutcome)")
            return
        }

        await service.executeImportPipeline(urls: [fileURL])
        XCTAssertEqual(service.importedTrackCount, 0)
        XCTAssertTrue(service.importErrors.isEmpty, "A duplicate is skipped, not a failure")
        guard case .completed(_, 0, 1, 0) = service.importOutcome else {
            XCTFail("Expected the second import to skip the duplicate, got \(service.importOutcome)")
            return
        }

        service.importFiles(from: [fileURL])
        try await waitUntil({ service.isImporting == false })
        let duplicateSessionID = try XCTUnwrap(service.importOutcome.sessionID)
        XCTAssertEqual(
            service.importOutcome,
            .completed(sessionID: duplicateSessionID, imported: 0, skipped: 1, failed: 0)
        )
    }

    func testReadOnlyPolicyRejectsEveryImportEntryBeforeCopying() async throws {
        let root = try makeTemporaryTestDirectory(named: "read-only-import", testCase: self)
        let musicDirectory = root.appendingPathComponent("Music", isDirectory: true)
        try FileManager.default.createDirectory(at: musicDirectory, withIntermediateDirectories: true)
        let sourceURL = try makePCMTestAudioFile(fileExtension: "wav", testCase: self)
        let schema = Schema([Track.self])
        let configuration = ModelConfiguration(isStoredInMemoryOnly: true)
        let container = try ModelContainer(for: schema, configurations: [configuration])
        let trackActor = TrackDataActor(modelContainer: container, mutationPolicy: .readOnly)
        let processor = FileImportProcessor(
            trackDataActor: trackActor,
            metadataExtractor: TestMetadataExtractor(),
            musicContainerURL: musicDirectory
        )
        let service = LibraryImportService(
            fileProcessor: processor,
            fileProcessingConcurrency: 1,
            mutationPolicy: .readOnly
        )

        service.importFiles(from: [sourceURL])
        XCTAssertEqual(service.importErrors.first?.error as? ImportServiceError, .readOnly)
        guard case let .rejected(_, reason) = service.importOutcome else {
            XCTFail("Expected a read-only rejection outcome")
            return
        }
        XCTAssertEqual(reason, .readOnly)
        XCTAssertTrue(service.statusMessage.localizedCaseInsensitiveContains("read-only"))
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: musicDirectory.path), [])

        await service.executeImportPipeline(urls: [sourceURL])
        XCTAssertEqual(service.importErrors.last?.error as? ImportServiceError, .readOnly)
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: musicDirectory.path), [])
    }

    func testCancelImportStopsProcessing() async throws {
        let metadataExtractor = ControlledMetadataExtractor()
        let environment = try makeImportTestEnvironment(metadataExtractor: metadataExtractor)
        let service = environment.service
        let files = try makeTemporaryAudioFiles(count: 6, testCase: self)
        let discoveryStarted = expectation(description: "At least one file discovered")
        let discoveryObservation = service.$totalFiles
            .filter { $0 > 0 }
            .prefix(1)
            .sink { _ in
                discoveryStarted.fulfill()
            }
        defer { discoveryObservation.cancel() }

        service.importFiles(from: files)
        await fulfillment(of: [discoveryStarted], timeout: 2)

        guard case let .running(sessionID) = service.importOutcome else {
            XCTFail("Expected a running import outcome")
            return
        }

        service.cancelImport()

        XCTAssertEqual(service.statusMessage, "Import cancelled")
        XCTAssertEqual(service.importOutcome, .cancelling(sessionID: sessionID))
        XCTAssertFalse(service.isImportComplete)
        XCTAssertTrue(service.isImporting)
        XCTAssertLessThan(service.filesProcessed, service.totalFiles)

        await metadataExtractor.releaseAll()
        try await waitForCancellation(service)
        XCTAssertFalse(service.isImporting)
        XCTAssertFalse(service.isImportComplete)
        XCTAssertEqual(service.importOutcome, .cancelled(sessionID: sessionID))
    }

    func testDiscoveryCountsEveryFileWhileTheImportQueueIsFull() async throws {
        // One worker holds the first file, so the bounded queue (four files per
        // worker) cannot take more. Discovery must still count the whole folder.
        let metadataExtractor = ControlledMetadataExtractor()
        let environment = try makeImportTestEnvironment(
            metadataExtractor: metadataExtractor,
            fileProcessingConcurrency: 1
        )
        let service = environment.service
        let files = try makeTemporaryAudioFiles(count: 24, testCase: self)
        let directory = try XCTUnwrap(files.first?.deletingLastPathComponent())

        service.importFiles(from: [directory])
        try await waitUntil({ !service.isDiscoveringFiles && service.totalFiles == files.count }, timeout: 5)

        XCTAssertTrue(service.isImporting)
        XCTAssertEqual(service.filesProcessed, 0)
        XCTAssertEqual(service.importProgress, 0)

        await metadataExtractor.releaseAll()
        try await waitUntil({ !service.isImporting }, timeout: 10)
        XCTAssertEqual(service.totalFiles, files.count)
        XCTAssertEqual(service.filesProcessed, files.count)
        XCTAssertEqual(service.importProgress, 1.0, accuracy: 0.0001)
        XCTAssertFalse(service.isDiscoveringFiles)
    }

    func testProgressIsPublishedInBatchesWithExactFinalCounts() async throws {
        let environment = try makeImportTestEnvironment(progressPublishInterval: .seconds(60))
        let service = environment.service
        let files = try makeTemporaryAudioFiles(count: 12, testCase: self)
        var processedUpdates: [Int] = []
        let observation = service.$filesProcessed.dropFirst().sink { processedUpdates.append($0) }
        defer { observation.cancel() }

        await service.executeImportPipeline(urls: files)

        XCTAssertEqual(service.filesProcessed, files.count)
        XCTAssertEqual(service.totalFiles, files.count)
        XCTAssertEqual(service.importedTrackCount, files.count)
        XCTAssertEqual(service.importProgress, 1.0, accuracy: 0.0001)
        XCTAssertEqual(processedUpdates.last, files.count)
        XCTAssertLessThan(processedUpdates.count, files.count, "Progress is not published once per file")
    }

    func testThrottledProgressCatchesUpWhileTheNextFileIsSlow() async throws {
        // Two files finish within one throttle interval, then the third blocks.
        // The skipped update must still be published once the interval passes.
        let extractor = PassThenBlockMetadataExtractor(passCount: 2)
        let environment = try makeImportTestEnvironment(
            metadataExtractor: extractor,
            fileProcessingConcurrency: 1,
            progressPublishInterval: .milliseconds(300)
        )
        let service = environment.service
        let files = try makeTemporaryAudioFiles(count: 3, testCase: self)

        service.importFiles(from: files)
        try await waitUntil({ service.filesProcessed == 2 }, timeout: 3)
        XCTAssertTrue(service.isImporting)

        await extractor.releaseAll()
        try await waitUntil({ !service.isImporting }, timeout: 5)
        XCTAssertEqual(service.filesProcessed, 3)
    }

    func testCancelDuringACopyStopsThatCopyAndCleansUp() async throws {
        let root = try makeTemporaryTestDirectory(named: "cancel-during-copy", testCase: self)
        let managedDirectory = root.appendingPathComponent("Music", isDirectory: true)
        let source = root.appendingPathComponent("Long Song.wav")
        try makeValidPCMTestWAVData(frameCount: 44_100).write(to: source)
        let container = try ModelContainer(for: Schema([Track.self]), configurations: [ModelConfiguration(isStoredInMemoryOnly: true)])
        let trackActor = TrackDataActor(modelContainer: container)
        let progress = CopyProgress()
        let processor = FileImportProcessor(
            trackDataActor: trackActor,
            metadataExtractor: TestMetadataExtractor(),
            musicContainerURL: managedDirectory,
            coordinatedCopy: { source, destination in
                try FileImportProcessor.copyFileContents(
                    from: source, to: destination, chunkSize: 4_096, allowsClone: false
                ) { _ in
                    progress.recordChunk()
                    // Hold the copy mid-file until the import is cancelled.
                    let deadline = Date().addingTimeInterval(5)
                    while !Task.isCancelled, Date() < deadline { usleep(2_000) }
                }
            }
        )
        let service = LibraryImportService(fileProcessor: processor, fileProcessingConcurrency: 1)

        service.importFiles(from: [source])
        try await waitUntil({ progress.chunks > 0 }, timeout: 3)
        guard case let .running(sessionID) = service.importOutcome else {
            XCTFail("Expected a running import")
            return
        }
        service.cancelImport()
        try await waitForCancellation(service, timeout: 3)

        XCTAssertEqual(service.importOutcome, .cancelled(sessionID: sessionID))
        XCTAssertEqual(progress.chunks, 1, "The copy stops at the next chunk instead of finishing the file")
        XCTAssertTrue(try FileManager.default.contentsOfDirectory(atPath: managedDirectory.path).isEmpty)
        XCTAssertTrue(FileManager.default.fileExists(atPath: source.path))
        let trackCount = try await trackActor.getTracksCount()
        XCTAssertEqual(trackCount, 0)
    }

    func testImportPipelineStreamsDiscoveryCounts() async throws {
        let environment = try makeImportTestEnvironment(metadataExtractor: SlowMetadataExtractor(delay: 0.01))
        let service = environment.service
        let files = try makeTemporaryAudioFiles(count: 4, testCase: self)

        service.importFiles(from: files)
        try await waitUntil({ service.totalFiles == files.count })
        try await waitUntil({ service.filesProcessed == files.count })

        XCTAssertEqual(service.totalFiles, files.count)
        XCTAssertEqual(service.filesProcessed, files.count)
        XCTAssertEqual(environment.invalidationCount(), 1)
        XCTAssertFalse(service.isImporting)
        XCTAssertTrue(service.isImportComplete)
        guard case let .completed(_, imported, skipped, failed) = service.importOutcome else {
            XCTFail("Expected a completed import outcome")
            return
        }
        XCTAssertEqual(imported, files.count)
        XCTAssertEqual(skipped, 0)
        XCTAssertEqual(failed, 0)
    }

    func testImportPipelinePublishesNoFilesOutcome() async throws {
        let environment = try makeImportTestEnvironment()
        let directory = try makeTemporaryTestDirectory(named: "no-audio", testCase: self)
        try Data("not audio".utf8).write(to: directory.appendingPathComponent("readme.txt"))

        await environment.service.executeImportPipeline(urls: [directory])

        guard case let .noFilesFound(sessionID) = environment.service.importOutcome else {
            XCTFail("Expected a no-files outcome")
            return
        }
        XCTAssertEqual(environment.service.importOutcome.sessionID, sessionID)
        XCTAssertFalse(environment.service.isImporting)
        XCTAssertFalse(environment.service.isImportComplete)
    }

    func testSelectionDiscoveryCannotReadIsCountedAsAFailedImport() async throws {
        let managedDirectory = try makeTemporaryTestDirectory(named: "discovery-failure-music", testCase: self)
        let environment = try makeImportTestEnvironment(musicContainerURL: managedDirectory)
        let service = environment.service
        let missingURL = FileManager.default.temporaryDirectory.appendingPathComponent("\(UUID().uuidString).flac")
        let audioFiles = try makeTemporaryAudioFiles(count: 1, testCase: self)

        await service.executeImportPipeline(urls: [missingURL])

        guard case .completed(_, 0, 0, 1) = service.importOutcome else {
            XCTFail("An unreadable selection is one failed import, not no audio files, got \(service.importOutcome)")
            return
        }
        XCTAssertTrue(service.isImportComplete)
        XCTAssertTrue(service.statusMessage.contains("Import completed"))
        XCTAssertEqual(service.importErrors.count, 1)
        XCTAssertEqual(service.importErrors.first?.url, missingURL)
        XCTAssertEqual(service.importErrors.first?.message, ImportFailureText.notFound)

        await service.executeImportPipeline(urls: [missingURL] + audioFiles)

        guard case .completed(_, 1, 0, 1) = service.importOutcome else {
            XCTFail("The readable file still imports beside the failure, got \(service.importOutcome)")
            return
        }
        XCTAssertEqual(service.importErrors.count, 1)
    }

    func testImportPipelineHandlesNestedDirectoriesAndLargeVolume() async throws {
        let environment = try makeImportTestEnvironment(metadataExtractor: SlowMetadataExtractor(delay: 0.002))
        let service = environment.service
        let scenario = try makeNestedAudioDirectory(
            fileCountPerFolder: 12,
            depth: 3,
            branchingFactor: 2,
            duplicateCount: 0,
            testCase: self
        )

        let enumerator = FileManager.default.enumerator(
            at: scenario.root,
            includingPropertiesForKeys: [.isRegularFileKey],
            options: [.skipsHiddenFiles]
        )
        var enumeratedAudio = 0
        while let url = enumerator?.nextObject() as? URL {
            if url.pathExtension.lowercased() == "wav" {
                enumeratedAudio += 1
            }
        }
        XCTAssertEqual(enumeratedAudio, scenario.totalFiles)

        let processor = FileImportProcessor(
            trackDataActor: environment.trackActor,
            metadataExtractor: SlowMetadataExtractor(delay: 0)
        )
        let discovered = await processor.discoverAudioFiles(from: [scenario.root])
        XCTAssertEqual(discovered.count, scenario.totalFiles)

        await service.executeImportPipeline(urls: [scenario.root])

        XCTAssertEqual(service.totalFiles, scenario.totalFiles)
        XCTAssertEqual(service.filesProcessed, scenario.totalFiles)
        XCTAssertEqual(service.importedTrackCount, scenario.totalFiles)
        XCTAssertTrue(service.importErrors.isEmpty)
        XCTAssertEqual(environment.invalidationCount(), 1)
        XCTAssertEqual(service.importProgress, 1.0, accuracy: 0.0001)
        XCTAssertTrue(service.statusMessage.contains("Import completed"))
        XCTAssertTrue(service.isImportComplete)
        guard case let .completed(_, imported, skipped, failed) = service.importOutcome else {
            XCTFail("Expected a completed import outcome")
            return
        }
        XCTAssertEqual(imported, scenario.totalFiles)
        XCTAssertEqual(skipped, 0)
        XCTAssertEqual(failed, 0)
    }

    func testImportMetricsEmitsDiscoveryAndCompletionCounters() async throws {
        let environment = try makeImportTestEnvironment()
        let service = environment.service
        let files = try makeTemporaryAudioFiles(count: 2, testCase: self)
        let eventsLock = OSAllocatedUnfairLock<[(counter: MetricsCounter, amount: Int, metadata: [String: String])]>(initialState: [])

        Metrics.enable(true)
        Metrics.setSinkForTesting { counter, amount, _, metadata in
            eventsLock.withLock { state in
                state.append((counter, amount, metadata))
            }
        }

        service.importFiles(from: files)
        try await waitUntil({ service.filesProcessed == files.count })
        try await waitUntil({ service.isImporting == false })

        let events = eventsLock.withLock { $0 }

        let requested = events.first { $0.counter == .importsDiscovered && $0.metadata["phase"] == "requested" }
        XCTAssertEqual(requested?.amount, files.count)

        let discovered = events.filter { $0.counter == .importsDiscovered && $0.metadata["file"] != nil }
        XCTAssertEqual(discovered.count, files.count)

        let fileNames = Set(files.map { $0.lastPathComponent })
        XCTAssertEqual(Set(discovered.compactMap { $0.metadata["file"] }), fileNames)

        let completed = events.filter { $0.counter == .importsCompleted }
        XCTAssertEqual(completed.count, files.count)
        XCTAssertTrue(completed.allSatisfy { event in
            guard let file = event.metadata["file"], let duration = event.metadata["duration"] else { return false }
            return fileNames.contains(file) && !duration.isEmpty
        })

        XCTAssertFalse(events.contains { $0.counter == .importsFailed })
    }

    func testImportMetricsEmitsFailureWithUserFacingReason() async throws {
        let files = try makeTemporaryAudioFiles(count: 2, testCase: self)
        guard let failingFile = files.last else {
            XCTFail("Expected at least one file")
            return
        }

        let environment = try makeImportTestEnvironment(
            metadataExtractor: PartiallyFailingMetadataExtractor(
                failingIdentifiers: [failingFile.deletingPathExtension().lastPathComponent]
            )
        )
        let service = environment.service
        let eventsLock = OSAllocatedUnfairLock<[(counter: MetricsCounter, amount: Int, metadata: [String: String])]>(initialState: [])

        Metrics.enable(true)
        Metrics.setSinkForTesting { counter, amount, _, metadata in
            eventsLock.withLock { state in
                state.append((counter, amount, metadata))
            }
        }

        service.importFiles(from: files)
        try await waitUntil({ service.filesProcessed == files.count })
        try await waitUntil({ service.isImporting == false })

        let events = eventsLock.withLock { $0 }
        let failures = events.filter { $0.counter == .importsFailed }
        XCTAssertEqual(failures.count, 1)

        guard let failure = failures.first else {
            XCTFail("Expected failure event")
            return
        }

        XCTAssertEqual(failure.metadata["file"], failingFile.lastPathComponent)
        if let reason = failure.metadata["reason"] {
            // The reason is the short user-facing text, not the internal error,
            // and stays within the metrics truncation limit.
            XCTAssertEqual(reason, ImportFailureText.generic)
            XCTAssertLessThanOrEqual(reason.count, 61)
        } else {
            XCTFail("Expected failure reason metadata")
        }

        guard case let .completed(_, imported, skipped, failed) = service.importOutcome else {
            XCTFail("Expected a completed partial-failure outcome")
            return
        }
        XCTAssertEqual(imported, 1)
        XCTAssertEqual(skipped, 0)
        XCTAssertEqual(failed, 1)
    }
}

private struct PartiallyFailingMetadataExtractor: MetadataExtracting {
    let failingIdentifiers: Set<String>

    func extractTrackMetadata(from url: URL) async throws -> TrackMetadata {
        if failingIdentifiers.contains(where: { url.lastPathComponent.contains($0) }) {
            throw SyntheticMetadataError()
        }
        return try await TestMetadataExtractor().extractTrackMetadata(from: url)
    }
}

private struct SyntheticMetadataError: LocalizedError {
    var errorDescription: String? {
        String(repeating: "x", count: 80)
    }
}

private final class CopyProgress: Sendable {
    private let storage = Mutex(0)
    var chunks: Int { storage.withLock { $0 } }
    func recordChunk() { storage.withLock { $0 += 1 } }
}

/// Lets the first `passCount` files through, then holds the rest until released.
private actor PassThenBlockMetadataExtractor: MetadataExtracting {
    private let passCount: Int
    private var started = 0
    private var isReleased = false
    private var waiters: [CheckedContinuation<Void, Never>] = []

    init(passCount: Int) {
        self.passCount = passCount
    }

    func extractTrackMetadata(from url: URL) async throws -> TrackMetadata {
        started += 1
        if started > passCount, !isReleased {
            await withCheckedContinuation { waiters.append($0) }
        }
        return try await TestMetadataExtractor().extractTrackMetadata(from: url)
    }

    func releaseAll() {
        isReleased = true
        waiters.forEach { $0.resume() }
        waiters = []
    }
}

private actor ControlledMetadataExtractor: MetadataExtracting {
    private var isReleased = false
    private var waiters: [UUID: CheckedContinuation<Void, Never>] = [:]

    func extractTrackMetadata(from url: URL) async throws -> TrackMetadata {
        let waiterID = UUID()

        await withTaskCancellationHandler {
            await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
                guard !isReleased, !Task.isCancelled else {
                    continuation.resume()
                    return
                }
                waiters[waiterID] = continuation
            }
        } onCancel: {
            Task {
                await self.resumeWaiter(id: waiterID)
            }
        }

        try Task.checkCancellation()
        return try await TestMetadataExtractor().extractTrackMetadata(from: url)
    }

    func releaseAll() {
        isReleased = true
        let continuations = Array(waiters.values)
        waiters.removeAll()
        continuations.forEach { $0.resume() }
    }

    private func resumeWaiter(id: UUID) {
        guard let continuation = waiters.removeValue(forKey: id) else { return }
        continuation.resume()
    }
}

private actor ControlledDiscoveryCheckpoint {
    struct Snapshot: Sendable {
        let startedCount: Int
        let cancelledCount: Int
        let unexpectedErrorDescription: String?
    }

    private var startedCount = 0
    private var cancelledCount = 0
    private var unexpectedErrorDescription: String?
    private var waiters: [UUID: CheckedContinuation<Void, Error>] = [:]

    func wait() async {
        let waiterID = UUID()
        startedCount += 1

        do {
            try await withTaskCancellationHandler {
                try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
                    guard !Task.isCancelled else {
                        continuation.resume(throwing: CancellationError())
                        return
                    }
                    waiters[waiterID] = continuation
                }
            } onCancel: {
                Task {
                    await self.cancelWaiter(id: waiterID)
                }
            }
            try Task.checkCancellation()
        } catch is CancellationError {
            cancelledCount += 1
        } catch {
            unexpectedErrorDescription = error.localizedDescription
        }
    }

    func snapshot() -> Snapshot {
        Snapshot(
            startedCount: startedCount,
            cancelledCount: cancelledCount,
            unexpectedErrorDescription: unexpectedErrorDescription,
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

private func waitForDiscoveryCheckpoint(_ checkpoint: ControlledDiscoveryCheckpoint) async -> Bool {
    let clock = ContinuousClock()
    let deadline = clock.now.advanced(by: .seconds(2))
    while clock.now < deadline {
        if await checkpoint.snapshot().startedCount > 0 {
            return true
        }
        await Task.yield()
    }
    return await checkpoint.snapshot().startedCount > 0
}
