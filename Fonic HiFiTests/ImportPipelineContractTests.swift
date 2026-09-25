@testable import Fonic_HiFi
import AVFoundation
import Combine
import Foundation
import SwiftData
import XCTest

@MainActor
final class ImportPipelineContractTests: XCTestCase {
    func testZeroByteWAVIsRejectedAsInvalidBeforeDetection() async throws {
        let url = try makeTemporaryAudioFile(data: Data(), fileExtension: "wav")

        do {
            _ = try await AudioFormatDetectionManager().detectFormat(at: url)
            XCTFail("A zero-byte audio file must not be accepted")
        } catch let error as DetectionError {
            guard case .invalidFile = error else {
                XCTFail("Expected invalidFile, got \(error)")
                return
            }
        } catch {
            XCTFail("Expected DetectionError.invalidFile, got \(error)")
        }
    }

    func testTruncatedWAVPayloadIsRejectedAsInvalidBeforeDetection() async throws {
        var data = makeValidPCMTestWAVData(frameCount: 4_410)
        data.removeLast(64)
        let url = try makeTemporaryAudioFile(data: data, fileExtension: "wav")

        do {
            _ = try await AudioFormatDetectionManager().detectFormat(at: url)
            XCTFail("A truncated audio payload must not be accepted")
        } catch let error as DetectionError {
            guard case .invalidFile = error else {
                XCTFail("Expected invalidFile, got \(error)")
                return
            }
        } catch {
            XCTFail("Expected DetectionError.invalidFile, got \(error)")
        }
    }

    func testValidShortWAVProducesValidAudioFileInfo() async throws {
        let data = makeValidPCMTestWAVData(frameCount: 441)
        let url = try makeTemporaryAudioFile(data: data, fileExtension: "wav")

        let info = try await AudioFormatDetectionManager().detectFormat(at: url)

        XCTAssertTrue(info.isValid)
        XCTAssertEqual(info.format, .wav)
        XCTAssertGreaterThan(info.duration, 0)
        XCTAssertGreaterThan(info.sampleRate, 0)
        XCTAssertGreaterThan(info.channels, 0)
    }

    func testOpeningAndReadingWAVPrefixDoesNotProvePayloadCompleteness() throws {
        var data = makeValidPCMTestWAVData(frameCount: 4_410)
        data.removeLast(64)
        let url = try makeTemporaryAudioFile(data: data, fileExtension: "wav")
        let file = try AVAudioFile(forReading: url)
        let buffer = try XCTUnwrap(AVAudioPCMBuffer(pcmFormat: file.processingFormat, frameCapacity: 32))
        try file.read(into: buffer, frameCount: 32)
        XCTAssertEqual(buffer.frameLength, 32, "A successful prefix decode is not a completeness check")
    }

    func testTruncatedWAVImportLeavesOriginalUnchangedAndNoTrackOrManagedCopy() async throws {
        var data = makeValidPCMTestWAVData(frameCount: 4_410)
        data.removeLast(64)
        let source = try makeTemporaryAudioFile(data: data, fileExtension: "wav")
        let music = try makeTemporaryTestDirectory(named: "truncated-import", testCase: self)
        let container = try ModelContainer(
            for: Track.self, configurations: ModelConfiguration(isStoredInMemoryOnly: true)
        )
        let trackActor = TrackDataActor(modelContainer: container)
        let processor = FileImportProcessor(
            trackDataActor: trackActor, metadataExtractor: TestMetadataExtractor(), musicContainerURL: music
        )
        let service = LibraryImportService(fileProcessor: processor)

        await service.executeImportPipeline(urls: [source])

        let count = try await trackActor.getTracksCount()
        XCTAssertEqual(count, 0)
        XCTAssertEqual(service.importErrors.count, 1)
        XCTAssertTrue(service.recentlyImported.isEmpty)
        XCTAssertTrue(try FileManager.default.contentsOfDirectory(atPath: music.path).isEmpty)
        XCTAssertEqual(try Data(contentsOf: source), data)
    }

    func testAudioFileInfoRejectsNonFiniteDuration() {
        for duration in [Double.infinity, -Double.infinity, .nan] {
            let info = AudioFileInfo(
                url: URL(fileURLWithPath: "/tmp/nonfinite.wav"),
                format: .wav,
                duration: duration,
                bitDepth: 16,
                sampleRate: 44_100,
                channels: 2,
                fileSize: 1_024,
            )

            XCTAssertFalse(info.isValid, "Duration \(duration) must be rejected")
        }
    }

    func testNonFiniteMetadataIsRejectedBeforeSwiftDataClaim() async throws {
        let root = try makeTemporaryTestDirectory(named: "nonfinite-import", testCase: self)
        let musicDirectory = root.appendingPathComponent("Music", isDirectory: true)
        try FileManager.default.createDirectory(at: musicDirectory, withIntermediateDirectories: true)

        let sourceURL = try makePCMTestAudioFile(fileExtension: "wav", testCase: self)
        let schema = Schema([Track.self])
        let configuration = ModelConfiguration(isStoredInMemoryOnly: true)
        let container = try ModelContainer(for: schema, configurations: [configuration])
        let trackActor = TrackDataActor(modelContainer: container)
        let processor = FileImportProcessor(
            trackDataActor: trackActor,
            metadataExtractor: NonFiniteMetadataExtractor(),
            musicContainerURL: musicDirectory,
        )
        let file = FileImportProcessor.DiscoveredAudioFile(
            originalURL: sourceURL,
            securityScopedBookmark: nil,
        )

        do {
            _ = try await processor.processAudioFile(file)
            XCTFail("Non-finite metadata must not be claimed")
        } catch {
            // Expected validation failure before the SwiftData commit.
        }

        XCTAssertTrue(try FileManager.default.contentsOfDirectory(atPath: musicDirectory.path).isEmpty)
        let trackCount = try await trackActor.getTracksCount()
        XCTAssertEqual(trackCount, 0)
    }

    func testShortStagedCopyFailsBeforeFormatValidationAndClaim() async throws {
        let root = try makeTemporaryTestDirectory(named: "short-copy-import", testCase: self)
        let musicDirectory = root.appendingPathComponent("Music", isDirectory: true)
        try FileManager.default.createDirectory(at: musicDirectory, withIntermediateDirectories: true)

        let sourceURL = try makePCMTestAudioFile(fileExtension: "wav", testCase: self)
        let schema = Schema([Track.self])
        let configuration = ModelConfiguration(isStoredInMemoryOnly: true)
        let container = try ModelContainer(for: schema, configurations: [configuration])
        let trackActor = TrackDataActor(modelContainer: container)
        let processor = FileImportProcessor(
            trackDataActor: trackActor,
            metadataExtractor: TestMetadataExtractor(),
            musicContainerURL: musicDirectory,
            formatValidator: { url in
                AudioFileInfo(
                    url: url,
                    format: .wav,
                    duration: 1,
                    bitDepth: 16,
                    sampleRate: 44_100,
                    channels: 2,
                    fileSize: 1,
                )
            },
            coordinatedCopy: { source, destination in
                let sourceData = try Data(contentsOf: source)
                try Data(sourceData.dropLast()).write(to: destination)
            },
        )
        let file = FileImportProcessor.DiscoveredAudioFile(
            originalURL: sourceURL,
            securityScopedBookmark: nil,
        )

        do {
            _ = try await processor.processAudioFile(file)
            XCTFail("A short staged copy must fail before claiming a Track")
        } catch {
            XCTAssertTrue(error.localizedDescription.contains("incomplete"))
        }

        XCTAssertTrue(try FileManager.default.contentsOfDirectory(atPath: musicDirectory.path).isEmpty)
        let trackCount = try await trackActor.getTracksCount()
        XCTAssertEqual(trackCount, 0)
    }

    func testCancelledSingleImportRemovesManagedCopy() async throws {
        let root = try makeTemporaryTestDirectory(named: "cancelled-import", testCase: self)
        let musicDirectory = root.appendingPathComponent("Music", isDirectory: true)
        try FileManager.default.createDirectory(at: musicDirectory, withIntermediateDirectories: true)

        let sourceURL = try makePCMTestAudioFile(fileExtension: "wav", testCase: self)
        let schema = Schema([Track.self])
        let configuration = ModelConfiguration(isStoredInMemoryOnly: true)
        let container = try ModelContainer(for: schema, configurations: [configuration])
        let trackActor = TrackDataActor(modelContainer: container)
        let extractor = CancellationBlockingMetadataExtractor()
        let processor = FileImportProcessor(
            trackDataActor: trackActor,
            metadataExtractor: extractor,
            musicContainerURL: musicDirectory,
        )
        let file = FileImportProcessor.DiscoveredAudioFile(
            originalURL: sourceURL,
            securityScopedBookmark: nil,
        )

        let importTask = Task {
            try await processor.processAudioFile(file)
        }

        let extractionStarted = await extractor.waitForStart()
        XCTAssertTrue(extractionStarted)

        importTask.cancel()
        do {
            _ = try await importTask.value
            XCTFail("Cancellation must stop the import")
        } catch is CancellationError {
            // Expected.
        } catch {
            XCTFail("Expected CancellationError, got \(error)")
        }

        XCTAssertTrue(try FileManager.default.contentsOfDirectory(atPath: musicDirectory.path).isEmpty)
        let trackCount = try await trackActor.getTracksCount()
        XCTAssertEqual(trackCount, 0)
    }

    func testCancelImportKeepsOwnershipUntilPipelineSettles() async throws {
        let schema = Schema([Track.self])
        let configuration = ModelConfiguration(isStoredInMemoryOnly: true)
        let container = try ModelContainer(for: schema, configurations: [configuration])
        let trackActor = TrackDataActor(modelContainer: container)
        let extractor = PipelineGateMetadataExtractor()
        let musicDirectory = try makeTemporaryTestDirectory(named: "cancel-retrigger", testCase: self)
        let processor = FileImportProcessor(
            trackDataActor: trackActor,
            metadataExtractor: extractor,
            musicContainerURL: musicDirectory,
        )
        let service = LibraryImportService(fileProcessor: processor, fileProcessingConcurrency: 1)
        let files = try makeTemporaryAudioFiles(count: 1, testCase: self)
        let originalData = try Data(contentsOf: files[0])

        service.importFiles(from: files)
        let firstStarted = await extractor.waitForStartedCount(atLeast: 1)
        XCTAssertTrue(firstStarted)

        let prematureTerminal = expectation(description: "No terminal cancellation while extractor is held")
        prematureTerminal.isInverted = true
        let observation = service.$importOutcome.sink { outcome in
            if case .cancelled = outcome { prematureTerminal.fulfill() }
        }
        service.cancelImport()
        let cancellationObserved = await extractor.waitForCancellation()
        XCTAssertTrue(cancellationObserved, "Worker must observe cancellation while cleanup is still held")
        await fulfillment(of: [prematureTerminal], timeout: 0.1)
        observation.cancel()
        XCTAssertTrue(service.isImporting)
        guard case .cancelling = service.importOutcome else {
            await extractor.releaseAll()
            XCTFail("Terminal cancellation was published before the worker returned")
            return
        }
        service.importFiles(from: files)
        let startedCount = await extractor.numberStarted
        XCTAssertEqual(startedCount, 1)

        let terminal = expectation(description: "Cancelled after cleanup")
        let terminalObservation = service.$isImporting.removeDuplicates().dropFirst().sink { importing in
            if !importing { terminal.fulfill() }
        }
        await extractor.releaseAll()
        await fulfillment(of: [terminal], timeout: 2)
        terminalObservation.cancel()
        guard case .cancelled = service.importOutcome else { return XCTFail("Expected cancelled") }
        let count = try await trackActor.getTracksCount()
        XCTAssertEqual(count, 0)
        XCTAssertTrue(service.recentlyImported.isEmpty)
        XCTAssertTrue(try FileManager.default.contentsOfDirectory(atPath: musicDirectory.path).isEmpty)
        XCTAssertEqual(try Data(contentsOf: files[0]), originalData)

        service.importFiles(from: files)
        let restarted = await extractor.waitForStartedCount(atLeast: 2)
        XCTAssertTrue(restarted, "A new import is accepted only after cleanup")
        let finished = expectation(description: "Replacement import completes")
        let finishObservation = service.$isImporting.removeDuplicates().dropFirst().sink { importing in
            if !importing { finished.fulfill() }
        }
        await extractor.releaseAll()
        await fulfillment(of: [finished], timeout: 2)
        finishObservation.cancel()
        let finalCount = try await trackActor.getTracksCount()
        XCTAssertEqual(finalCount, 1)
        XCTAssertEqual(service.recentlyImported.count, 1)
        XCTAssertEqual(try Data(contentsOf: files[0]), originalData)
    }

    private func makeTemporaryAudioFile(data: Data, fileExtension: String) throws -> URL {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let url = directory.appendingPathComponent("fixture").appendingPathExtension(fileExtension)
        try data.write(to: url)
        addTeardownBlock {
            try? FileManager.default.removeItem(at: directory)
        }
        return url
    }
}

private struct NonFiniteMetadataExtractor: MetadataExtracting {
    func extractTrackMetadata(from url: URL) async throws -> TrackMetadata {
        TrackMetadata(
            url: url,
            title: "Invalid duration",
            artist: "Artist",
            album: "Album",
            audioFormat: "WAV",
            duration: .infinity,
            sampleRate: 44_100,
            bitDepth: 16,
            channels: 2,
            isLossless: true,
            sourceURL: url,
        )
    }

    func extractMetadata(from urls: [URL], maxConcurrentTasks: Int) async throws -> [TrackMetadata] {
        var results: [TrackMetadata] = []
        results.reserveCapacity(urls.count)
        for url in urls {
            results.append(try await extractTrackMetadata(from: url))
        }
        return results
    }
}

private actor CancellationBlockingMetadataExtractor: MetadataExtracting {
    private var started = false
    private var waiter: CheckedContinuation<Void, Error>?

    func extractTrackMetadata(from url: URL) async throws -> TrackMetadata {
        started = true
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
                waiter = continuation
            }
        } onCancel: {
            Task { await self.cancelWaiter() }
        }

        return try await TestMetadataExtractor().extractTrackMetadata(from: url)
    }

    func waitForStart(timeout: Duration = .seconds(2)) async -> Bool {
        let clock = ContinuousClock()
        let deadline = clock.now.advanced(by: timeout)
        while clock.now < deadline {
            if started { return true }
            await Task.yield()
        }
        return started
    }

    func extractMetadata(from urls: [URL], maxConcurrentTasks: Int) async throws -> [TrackMetadata] {
        var results: [TrackMetadata] = []
        results.reserveCapacity(urls.count)
        for url in urls {
            results.append(try await extractTrackMetadata(from: url))
        }
        return results
    }

    private func cancelWaiter() {
        guard let waiter else { return }
        self.waiter = nil
        waiter.resume(throwing: CancellationError())
    }
}

private actor PipelineGateMetadataExtractor: MetadataExtracting {
    private var startedCount = 0
    private var cancellationObserved = false
    private var waiters: [UUID: CheckedContinuation<Void, Never>] = [:]
    var numberStarted: Int { startedCount }

    func extractTrackMetadata(from url: URL) async throws -> TrackMetadata {
        let waiterID = UUID()
        startedCount += 1

        await withTaskCancellationHandler {
            await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
                waiters[waiterID] = continuation
            }
        } onCancel: {
            Task { await self.observeCancellation() }
        }

        try Task.checkCancellation()
        return try await TestMetadataExtractor().extractTrackMetadata(from: url)
    }

    func extractMetadata(from urls: [URL], maxConcurrentTasks: Int) async throws -> [TrackMetadata] {
        var results: [TrackMetadata] = []
        results.reserveCapacity(urls.count)
        for url in urls {
            results.append(try await extractTrackMetadata(from: url))
        }
        return results
    }

    func waitForStartedCount(atLeast expected: Int, timeout: Duration = .seconds(2)) async -> Bool {
        let clock = ContinuousClock()
        let deadline = clock.now.advanced(by: timeout)
        while clock.now < deadline {
            if startedCount >= expected { return true }
            await Task.yield()
        }
        return startedCount >= expected
    }

    func releaseAll() {
        let continuations = Array(waiters.values)
        waiters.removeAll()
        continuations.forEach { $0.resume() }
    }

    func waitForCancellation() async -> Bool {
        let clock = ContinuousClock()
        let deadline = clock.now.advanced(by: .seconds(2))
        while !cancellationObserved, clock.now < deadline { await Task.yield() }
        return cancellationObserved
    }

    private func observeCancellation() {
        cancellationObserved = true
    }
}
