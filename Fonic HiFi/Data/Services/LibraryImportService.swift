//
//  LibraryImportService.swift
//  Fonic HiFi
//
//  Created by Claude on 5/28/25.
//

import Combine
import Foundation
import OSLog
import SwiftData

public enum ImportRejectionReason: Equatable, Sendable {
    case readOnly
}

public enum ImportSessionOutcome: Equatable, Sendable {
    case idle
    case running(sessionID: UUID)
    case cancelling(sessionID: UUID)
    case completed(sessionID: UUID, imported: Int, skipped: Int, failed: Int)
    case cancelled(sessionID: UUID)
    case noFilesFound(sessionID: UUID)
    case rejected(sessionID: UUID, reason: ImportRejectionReason)

    public var sessionID: UUID? {
        switch self {
        case .idle:
            nil
        case let .running(sessionID), let .cancelling(sessionID), let .completed(sessionID, _, _, _),
             let .cancelled(sessionID), let .noFilesFound(sessionID), let .rejected(sessionID, _):
            sessionID
        }
    }
}

/// Service responsible for importing audio files into the library
/// UI-bound properties are @MainActor, file I/O delegated to FileImportProcessor actor
@MainActor
public final class LibraryImportService: ObservableObject {
    // MARK: - Published Properties

    /// Current import progress (0.0 to 1.0)
    @Published public private(set) var importProgress: Double = 0.0

    /// Whether an import is currently in progress
    @Published public private(set) var isImporting: Bool = false

    /// Whether the most recent pipeline reached a terminal completion state.
    /// This is independent from the localized status text so presentation code
    /// never has to parse a translated sentence.
    @Published public private(set) var isImportComplete: Bool = false

    /// Current status message
    @Published public private(set) var statusMessage: String = ""

    /// Number of files processed
    @Published public private(set) var filesProcessed: Int = 0

    /// Total number of files to process. It grows while discovery runs.
    @Published public private(set) var totalFiles: Int = 0

    /// Whether discovery is still finding files, so `totalFiles` is not final.
    @Published public private(set) var isDiscoveringFiles: Bool = false

    /// Import errors encountered
    @Published public private(set) var importErrors: [ImportError] = []

    /// Tracks the most recent import added. It is not published per file;
    /// read it when `importOutcome` changes.
    public private(set) var importedTrackCount: Int = 0

    /// Session-identified lifecycle state for presentation surfaces.
    @Published public private(set) var importOutcome: ImportSessionOutcome = .idle

    /// Alias retained for callers that describe the value as a session outcome.
    public var sessionOutcome: ImportSessionOutcome { importOutcome }

    // MARK: - Dependencies

    private let fileProcessor: FileImportProcessor
    private let logger = Log.logger(.importService)
    private let statisticsInvalidator: () -> Void
    private let fileProcessingConcurrency: Int
    private let mutationPolicy: DataMutationPolicy
    private let progressPublishInterval: Duration

    // MARK: - Private Properties

    private var importTask: Task<Void, Never>?
    private var importGeneration: UUID?
    private var isCancellationRequested = false
    /// Live counts; the published `filesProcessed` and `totalFiles` follow them
    /// at most every `progressPublishInterval`.
    private var processedFileCount = 0
    private var discoveredFileCount = 0
    private var lastProgressPublish: ContinuousClock.Instant?
    /// Publishes counts a throttled update skipped, once the interval passes,
    /// so the surface never stays behind while the next file takes long.
    private var trailingProgressPublish: Task<Void, Never>?

    // MARK: - Initialization

    public init(
        trackDataActor: TrackDataActor,
        metadataExtractor: MetadataExtracting,
        fileProcessingConcurrency: Int = 4,
        mutationPolicy: DataMutationPolicy = .normal,
        statisticsInvalidator: @escaping () -> Void = {},
    ) {
        self.fileProcessor = FileImportProcessor(
            trackDataActor: trackDataActor,
            metadataExtractor: metadataExtractor,
        )
        self.statisticsInvalidator = statisticsInvalidator
        self.fileProcessingConcurrency = max(1, fileProcessingConcurrency)
        self.mutationPolicy = mutationPolicy
        progressPublishInterval = Self.defaultProgressPublishInterval
    }

    init(
        fileProcessor: FileImportProcessor,
        fileProcessingConcurrency: Int = 4,
        mutationPolicy: DataMutationPolicy = .normal,
        progressPublishInterval: Duration = LibraryImportService.defaultProgressPublishInterval,
        statisticsInvalidator: @escaping () -> Void = {},
    ) {
        self.fileProcessor = fileProcessor
        self.statisticsInvalidator = statisticsInvalidator
        self.fileProcessingConcurrency = max(1, fileProcessingConcurrency)
        self.mutationPolicy = mutationPolicy
        self.progressPublishInterval = progressPublishInterval
    }

    /// Progress changes reach observers at most this often; the final counts
    /// are always published.
    static let defaultProgressPublishInterval: Duration = .milliseconds(100)

    // MARK: - Public Methods

    /// Import files from selected URLs (handles security-scoped resources)
    public func importFiles(from urls: [URL]) {
        let sessionID = UUID()
        guard mutationPolicy == .normal else {
            rejectReadOnlyImport(url: urls.first, sessionID: sessionID)
            return
        }

        guard !isImporting else {
            logger.warning("Import already in progress")
            return
        }

        importProgress = 0.0
        isImportComplete = false
        filesProcessed = 0
        totalFiles = 0
        processedFileCount = 0
        discoveredFileCount = 0
        lastProgressPublish = nil
        trailingProgressPublish?.cancel()
        trailingProgressPublish = nil
        isDiscoveringFiles = false
        isCancellationRequested = false
        importErrors.removeAll()
        importedTrackCount = 0
        isImporting = true
        statusMessage = ImportStatus.scanning

        let generation = sessionID
        importGeneration = generation
        importOutcome = .running(sessionID: generation)
        let task = Task(priority: .userInitiated) { @MainActor [weak self] in
            guard let self, self.importGeneration == generation else { return }
            self.logger.info("Starting import of \(urls.count, privacy: .public) URLs")
            Metrics.increment(.importsDiscovered, by: urls.count, metadata: [
                "phase": "requested"
            ])
            await self.executeImportPipeline(urls: urls, generation: generation)

            guard self.importGeneration == generation else { return }
            self.importTask = nil
            self.importGeneration = nil
            self.isImporting = false
        }
        importTask = task
    }

    /// Cancel the current import operation
    public func cancelImport() {
        guard let task = importTask, let sessionID = importGeneration else {
            isImporting = false
            isImportComplete = false
            statusMessage = ImportStatus.cancelled
            return
        }

        // Keep the generation and task owned until the cancelled pipeline has
        // drained discovery and worker cleanup. This prevents a retrigger from
        // overlapping the previous import.
        task.cancel()
        isCancellationRequested = true
        isImportComplete = false
        importOutcome = .cancelling(sessionID: sessionID)
        statusMessage = ImportStatus.cancelled

        self.logger.info("Import operation cancelled")
    }

    // MARK: - Private Methods

    func executeImportPipeline(urls: [URL]) async {
        let sessionID = UUID()
        guard mutationPolicy == .normal else {
            rejectReadOnlyImport(url: urls.first, sessionID: sessionID)
            return
        }
        guard !isImporting else { return }

        importProgress = 0.0
        isImportComplete = false
        filesProcessed = 0
        totalFiles = 0
        processedFileCount = 0
        discoveredFileCount = 0
        lastProgressPublish = nil
        trailingProgressPublish?.cancel()
        trailingProgressPublish = nil
        isDiscoveringFiles = false
        isCancellationRequested = false
        importErrors.removeAll()
        importedTrackCount = 0
        isImporting = true
        statusMessage = ImportStatus.scanning
        importGeneration = sessionID
        importOutcome = .running(sessionID: sessionID)

        await executeImportPipeline(urls: urls, generation: sessionID)

        guard importGeneration == sessionID else { return }
        importGeneration = nil
        isImporting = false
    }

    private func executeImportPipeline(urls: [URL], generation: UUID?) async {
        guard mutationPolicy == .normal else {
            rejectReadOnlyImport(url: urls.first, sessionID: generation ?? UUID())
            return
        }

        guard ownsImportState(generation) else { return }

        isImportComplete = false
        let concurrency = fileProcessingConcurrency
        let pipelineLogger = logger
        let discoveryStarted = Date()
        var successes = 0
        var duplicates = 0
        var failures = 0
        var repairedAnyTrack = false
        var accumulatedDuration: TimeInterval = 0

        self.statusMessage = ImportStatus.scanning
        self.isDiscoveringFiles = true

        let queueCapacity = max(1, concurrency * 4)
        let queueSemaphore = AsyncSemaphore(value: queueCapacity)
        let (queueStream, queueContinuation) = AsyncStream<FileImportProcessor.DiscoveredAudioFile>.makeStream(
            bufferingPolicy: .bufferingOldest(queueCapacity)
        )

        @Sendable
        func enqueue(_ file: FileImportProcessor.DiscoveredAudioFile) async -> Bool {
            do {
                try await queueSemaphore.acquire()
            } catch {
                return false
            }

            switch queueContinuation.yield(file) {
            case .enqueued:
                return true
            case .dropped:
                await queueSemaphore.release()
                pipelineLogger.error("Import queue dropped a discovered file")
                return false
            case .terminated:
                await queueSemaphore.release()
                return false
            @unknown default:
                await queueSemaphore.release()
                return false
            }
        }

        // Discovery runs ahead of the bounded import queue, so it reports its
        // own count. Only the newest count matters; older ones are dropped.
        let (discoveryCounts, discoveryCountContinuation) = AsyncStream<Int>.makeStream(
            bufferingPolicy: .bufferingNewest(1)
        )
        let discoveryCountUpdates = Task(priority: .userInitiated) {
            for await count in discoveryCounts where self.ownsImportState(generation) {
                self.recordDiscoveredFileCount(count)
            }
            guard self.ownsImportState(generation) else { return }
            self.finishDiscovery()
            let discoveryElapsed = Date().timeIntervalSince(discoveryStarted)
            self.logger.info("import.discovery.summary discovered=\(self.discoveredFileCount, privacy: .public) elapsed=\(String(format: "%.2f", discoveryElapsed), privacy: .public)")
        }

        // Items discovery could not read never reach the import queue, so they
        // are recorded as failed imports here and counted once discovery ends.
        let (discoveryFailures, discoveryFailureContinuation) = AsyncStream<FileImportProcessor.DiscoveryFailure>
            .makeStream()
        let discoveryFailureUpdates = Task(priority: .userInitiated) { () -> Int in
            var count = 0
            for await failure in discoveryFailures where self.ownsImportState(generation) {
                count += 1
                self.importErrors.append(ImportError(
                    url: failure.url,
                    error: ImportServiceError.processingFailed(failure.message),
                    message: failure.message
                ))
                Metrics.increment(.importsFailed, metadata: [
                    "file": LogPrivacy.filename(failure.url),
                    "reason": LogPrivacy.truncated(failure.message, limit: 60)
                ])
            }
            return count
        }

        let discoveryTask = Task(priority: .userInitiated) {
            let discovery = await self.fileProcessor.startDiscovery(
                from: urls,
                progress: { count, isFinished in
                    discoveryCountContinuation.yield(count)
                    if isFinished { discoveryCountContinuation.finish() }
                },
                failure: { discoveryFailureContinuation.yield($0) }
            )

            await withTaskCancellationHandler {
                for await file in discovery.stream {
                    if Task.isCancelled { break }

                    guard await enqueue(file) else { break }

                    Metrics.increment(.importsDiscovered, metadata: [
                        "file": LogPrivacy.filename(file.originalURL)
                    ])
                }
                await discovery.producer.value
            } onCancel: {
                discovery.producer.cancel()
            }

            queueContinuation.finish()
            discoveryFailureContinuation.finish()
            await discoveryCountUpdates.value
        }

        let processingStarted = Date()
        let processing = await self.fileProcessor.startProcessing(
            queueStream,
            maxConcurrentTasks: concurrency
        )

        await withTaskCancellationHandler {
            for await result in processing.stream {
                // A permit represents one discovered file waiting for a result.
                // Release it before handling cancellation so discovery cannot
                // remain blocked behind a result that will no longer be consumed.
                await queueSemaphore.release()

                if Task.isCancelled {
                    break
                }

                guard ownsImportState(generation) else {
                    discoveryTask.cancel()
                    processing.producer.cancel()
                    queueContinuation.finish()
                    break
                }

                accumulatedDuration += result.duration

                if result.identifier != nil {
                    self.importedTrackCount += 1
                    successes += 1
                    Metrics.increment(.importsCompleted, metadata: [
                        "file": LogPrivacy.filename(result.file.originalURL),
                        "duration": String(format: "%.2f", result.duration)
                    ])
                } else if result.isDuplicate {
                    duplicates += 1
                    if result.repairedTrack {
                        repairedAnyTrack = true
                    }
                    self.logger.notice(
                        "Duplicate import skipped: \(result.file.originalURL.lastPathComponent, privacy: .private(mask: .hash))"
                    )
                } else {
                    failures += 1
                    let message = result.errorDescription ?? "Unknown failure"
                    let failure: Error = result.error ?? ImportServiceError.processingFailed(message)
                    self.importErrors.append(ImportError(
                        url: result.file.originalURL,
                        error: failure,
                        message: message
                    ))
                    Metrics.increment(.importsFailed, metadata: [
                        "file": LogPrivacy.filename(result.file.originalURL),
                        "reason": LogPrivacy.truncated(message, limit: 60)
                    ])
                }

                self.updateProgress()

                let processed = self.processedFileCount
                if processed % 20 == 0 || processed == self.discoveredFileCount {
                    let elapsed = Date().timeIntervalSince(processingStarted)
                    let throughput = elapsed > 0 ? Double(processed) / elapsed : Double(processed)
                    let remaining = self.discoveredFileCount - processed
                    let throughputLabel = String(format: "%.2f", throughput)
                    self.logger.info(
                        """
                        import.pipeline.progress processed=\(processed, privacy: .public) successes=\(successes, privacy: .public)
                        duplicates=\(duplicates, privacy: .public) failures=\(failures, privacy: .public) remaining=\(remaining, privacy: .public)
                        discovered=\(self.discoveredFileCount, privacy: .public) concurrency=\(concurrency, privacy: .public) throughput=\(throughputLabel, privacy: .public)
                        """
                    )
                }
            }

            // Stream termination is only a cancellation request. Join the
            // task group and discovery's security-scope cleanup before terminal
            // state releases ownership or permits a new import.
            await processing.producer.value
            await discoveryTask.value
            failures += await discoveryFailureUpdates.value
        } onCancel: {
            processing.producer.cancel()
            discoveryTask.cancel()
            queueContinuation.finish()
        }

        guard ownsImportState(generation) else { return }
        publishProgress(force: true)
        let totalDiscovered = discoveredFileCount
        // A cancelled import can leave a committed repair or new track whose
        // result was never consumed, so it reloads the library too.
        if successes > 0 || repairedAnyTrack || Task.isCancelled {
            statisticsInvalidator()
        }

        if Task.isCancelled {
            self.isImportComplete = false
            self.statusMessage = ImportStatus.cancelled
            if let generation {
                self.importOutcome = .cancelled(sessionID: generation)
            } else {
                self.isImporting = false
            }
            self.logger.info("Import task cancelled")
            return
        }

        guard totalDiscovered > 0 || failures > 0 else {
            self.isImportComplete = false
            self.statusMessage = ImportStatus.noAudioFiles
            if let generation {
                self.importOutcome = .noFilesFound(sessionID: generation)
            }
            self.isImporting = false
            return
        }

        let elapsed = Date().timeIntervalSince(processingStarted)
        let summary = ImportStatus.completed(
            imported: successes,
            skipped: duplicates,
            failed: failures
        )
        self.statusMessage = summary
        self.isImportComplete = true
        if let generation {
            self.importOutcome = .completed(
                sessionID: generation,
                imported: successes,
                skipped: duplicates,
                failed: failures
            )
        }
        self.isImporting = false
        let averageDuration = self.totalFiles > 0 ? accumulatedDuration / Double(self.totalFiles) : 0
        self.logger.info(
            """
            Import completed successfully:
            discovered=\(totalDiscovered, privacy: .public) imported=\(successes, privacy: .public) duplicates=\(duplicates, privacy: .public) failed=\(failures, privacy: .public)
            avgDuration=\(String(format: "%.2f", averageDuration), privacy: .public) elapsed=\(String(format: "%.2f", elapsed), privacy: .public)
            """
        )
    }

    // MARK: - File Management (Delegated to FileImportProcessor)

    // All file I/O operations moved to FileImportProcessor actor

    /// Update import progress
    private func updateProgress() {
        processedFileCount += 1
        publishProgress()
    }

    private func recordDiscoveredFileCount(_ count: Int) {
        guard count > discoveredFileCount else { return }
        discoveredFileCount = count
        publishProgress()
    }

    private func finishDiscovery() {
        isDiscoveringFiles = false
        publishProgress(force: true)
    }

    /// Publishes the live counts at most every `progressPublishInterval`, and
    /// only values that changed, so a large import does not redraw observers
    /// for every file. The progress fraction only means something once
    /// discovery has a final total; until then the surface shows an
    /// indeterminate bar. A cancelled session keeps its "Import cancelled" status.
    private func publishProgress(force: Bool = false) {
        let now = ContinuousClock.now
        if !force, let lastProgressPublish, lastProgressPublish.duration(to: now) < progressPublishInterval {
            scheduleTrailingProgressPublish(after: progressPublishInterval - lastProgressPublish.duration(to: now))
            return
        }
        trailingProgressPublish?.cancel()
        trailingProgressPublish = nil
        lastProgressPublish = now
        if totalFiles != discoveredFileCount { totalFiles = discoveredFileCount }
        if filesProcessed != processedFileCount { filesProcessed = processedFileCount }
        let progress = totalFiles > 0 ? Double(filesProcessed) / Double(totalFiles) : 0.0
        if importProgress != progress { importProgress = progress }
        guard !isCancellationRequested else { return }
        let message = isDiscoveringFiles
            ? ImportStatus.discovering(totalFiles)
            : ImportStatus.processed(filesProcessed, total: totalFiles)
        if statusMessage != message { statusMessage = message }
    }

    private func scheduleTrailingProgressPublish(after delay: Duration) {
        guard trailingProgressPublish == nil else { return }
        trailingProgressPublish = Task { [weak self] in
            try? await Task.sleep(for: delay)
            guard !Task.isCancelled, let self else { return }
            self.trailingProgressPublish = nil
            self.publishProgress(force: true)
        }
    }

    private func ownsImportState(_ generation: UUID?) -> Bool {
        guard let generation else { return true }
        return importGeneration == generation
    }

    private func rejectReadOnlyImport(url: URL?, sessionID: UUID) {
        let error = ImportServiceError.readOnly
        importErrors.append(ImportError(
            url: url,
            error: error,
            message: error.localizedDescription
        ))
        isImportComplete = false
        statusMessage = error.localizedDescription
        importOutcome = .rejected(sessionID: sessionID, reason: .readOnly)
        isImporting = false
    }
}

private enum ImportStatus {
    static let scanning = String(
        localized: "Scanning for audio files...",
        comment: "Import progress status while the app discovers supported audio files"
    )

    static let cancelled = String(
        localized: "Import cancelled",
        comment: "Import progress status after the user cancels an import"
    )

    static let noAudioFiles = String(
        localized: "No audio files found",
        comment: "Import progress status when discovery finds no supported audio files"
    )

    static func discovering(_ count: Int) -> String {
        String(
            localized: "Found \(count) audio files so far",
            comment: "Import progress status while discovery is still finding audio files"
        )
    }

    static func processed(_ count: Int, total: Int) -> String {
        String(
            localized: "Processed \(count) of \(total) files",
            comment: "Import progress status with processed and discovered file counts"
        )
    }

    static func completed(imported: Int, skipped: Int, failed: Int) -> String {
        String(
            localized: "Import completed: \(imported) imported, \(skipped) skipped, \(failed) failed",
            comment: "Import completion summary with imported, duplicate, and failed file counts"
        )
    }
}

// MARK: - Supporting Types

/// Error information for import failures
public struct ImportError: Identifiable, Equatable {
    public let id = UUID()
    public let url: URL?
    public let error: Error
    public let message: String
    public let timestamp: Date = .init()

    public static func == (lhs: ImportError, rhs: ImportError) -> Bool {
        lhs.id == rhs.id
    }
}

// MARK: - Extensions

public enum ImportServiceError: Error, LocalizedError, Equatable, Sendable {
    case serviceUnavailable
    case processingFailed(String)
    case readOnly

    public var errorDescription: String? {
        switch self {
        case .serviceUnavailable:
            "The library import service is unavailable."
        case let .processingFailed(message):
            message
        case .readOnly:
            "Import is unavailable while Fonic HiFi is in read-only recovery mode."
        }
    }
}
