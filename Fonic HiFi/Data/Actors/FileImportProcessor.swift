//
//  FileImportProcessor.swift
//  Fonic HiFi
//
//  Created by Claude on 2025-09-30.
//

@preconcurrency import Foundation
import OSLog
import SwiftData

protocol SecurityScopedAccessing: Sendable {
    func startAccessing(_ url: URL) -> Bool
    func stopAccessing(_ url: URL)
}

struct DefaultSecurityScopedAccessor: SecurityScopedAccessing {
    func startAccessing(_ url: URL) -> Bool {
        url.startAccessingSecurityScopedResource()
    }

    func stopAccessing(_ url: URL) {
        url.stopAccessingSecurityScopedResource()
    }
}

/// Names of the uniquely prefixed copies the import pipeline stages in the
/// managed container before validation and the move to the final name.
enum ImportStagingName {
    static let prefix = ".staging-"

    static func stagedFileName(for sourceFileName: String, id: UUID = UUID()) -> String {
        "\(prefix)\(id.uuidString)-\(sourceFileName)"
    }

    /// The source name inside a staged name, or `nil` when `name` does not
    /// have the exact `.staging-<UUID>-<name>` form.
    static func sourceName(fromStagedName name: String) -> String? {
        guard name.hasPrefix(prefix) else { return nil }
        let remainder = name.dropFirst(prefix.count)
        let identifierLength = 36
        guard remainder.count > identifierLength + 1 else { return nil }
        let identifierEnd = remainder.index(remainder.startIndex, offsetBy: identifierLength)
        guard UUID(uuidString: String(remainder[..<identifierEnd])) != nil,
              remainder[identifierEnd] == "-"
        else {
            return nil
        }
        let sourceName = remainder[remainder.index(after: identifierEnd)...]
        return sourceName.isEmpty ? nil : String(sourceName)
    }
}

/// Carries a copy's progress reporter into copyfile's C callback, and the
/// error the callback saw when it stopped a failing copy.
private final class CopyProgressContext {
    let report: (Int) -> Void
    var failure: Int32?

    init(report: @escaping (Int) -> Void) {
        self.report = report
    }
}

/// Actor responsible for file I/O operations during import
/// Runs off main thread to prevent UI blocking
actor FileImportProcessor {
    typealias FormatValidator = @Sendable (URL) async throws -> AudioFileInfo
    typealias Materializer = @Sendable (URL) async throws -> Void
    typealias CoordinatedCopy = @Sendable (URL, URL) throws -> Void
    typealias FileMover = @Sendable (URL, URL) throws -> Void
    typealias FileRemover = @Sendable (URL) throws -> Void

    private static let maxCollisionRetries = 8

    struct DiscoveredAudioFile: Sendable {
        let originalURL: URL
        let securityScopedBookmark: Data?
        /// Folders from the picked folder down to the file's parent, which
        /// untagged files take artist and album names from; empty for a file
        /// picked on its own.
        let folderNames: [String]

        init(originalURL: URL, securityScopedBookmark: Data?, folderNames: [String] = []) {
            self.originalURL = originalURL
            self.securityScopedBookmark = securityScopedBookmark
            self.folderNames = folderNames
        }
    }

    struct ProcessedFileError: Error, Sendable, LocalizedError {
        let message: String

        var errorDescription: String? { message }
    }

    enum ProcessedFileOutcome: Sendable {
        case imported(PersistentIdentifier)
        case duplicate
        case failed(ProcessedFileError)
    }

    struct ProcessedFileResult: Sendable {
        let file: DiscoveredAudioFile
        let outcome: ProcessedFileOutcome
        let duration: TimeInterval
        /// Set on a duplicate outcome that repaired the existing track, which the library must reload.
        var repairedTrack = false

        var identifier: PersistentIdentifier? {
            guard case let .imported(identifier) = outcome else { return nil }
            return identifier
        }

        var error: ProcessedFileError? {
            guard case let .failed(error) = outcome else { return nil }
            return error
        }

        var succeeded: Bool {
            if case .imported = outcome { return true }
            return false
        }

        var isDuplicate: Bool {
            if case .duplicate = outcome { return true }
            return false
        }

        var errorDescription: String? { error?.message }
    }

    /// Bounds for waiting on a file-provider (for example iCloud Drive) download
    /// before the coordinated copy reads the source.
    struct UbiquitousDownloadPolicy: Sendable, Equatable {
        /// Interval between download-state probes.
        let pollInterval: Duration
        /// Longest wait without any observed download activity.
        let idleTimeout: Duration
        /// Absolute bound on the wait, even while the provider reports activity.
        let overallTimeout: Duration

        /// Large hi-res files on slow connections can take many minutes; the idle
        /// timeout, not the overall cap, is what ends a download that never starts.
        static let `default` = UbiquitousDownloadPolicy(
            pollInterval: .milliseconds(250),
            idleTimeout: .seconds(30),
            overallTimeout: .seconds(30 * 60)
        )
    }

    /// Whether a source item still has to be downloaded before it can be read.
    enum UbiquitousDownloadStatus: Sendable, Equatable {
        /// Not managed by a file provider; nothing to download.
        case notUbiquitous
        /// A local copy is available to read.
        case local
        /// The item still has to be downloaded.
        case pending
    }

    /// One observation of a source item's download state.
    struct UbiquitousDownloadObservation: Sendable, Equatable {
        let status: UbiquitousDownloadStatus
        /// The provider reports an active transfer.
        let isDownloading: Bool
        /// Locally allocated bytes; grows for providers that write incrementally.
        let allocatedByteCount: Int64?
    }

    /// Why waiting for a file-provider download ended without a local copy.
    enum UbiquitousDownloadError: Error, LocalizedError, Equatable, Sendable {
        /// No download activity was observed for the policy's idle timeout.
        case stalled
        /// The download was still in progress at the policy's overall cap.
        case timedOut

        var errorDescription: String? {
            switch self {
            case .stalled:
                String(
                    localized: "The audio file stopped downloading. Check your connection and try again.",
                    comment: "Import failure reason"
                )
            case .timedOut:
                String(localized: "The audio file could not be downloaded in time.", comment: "Import failure reason")
            }
        }
    }

    // MARK: - Properties

    private let logger = Log.logger(.dataFileImportProcessor)
    private let trackDataActor: TrackDataActor
    private let metadataExtractor: MetadataExtracting
    private let securityAccessor: SecurityScopedAccessing
    private let musicContainerOverride: URL?
    private let discoveryCheckpoint: (@Sendable () async -> Void)?
    private let formatValidator: FormatValidator
    private let materializer: Materializer
    private let coordinatedCopy: CoordinatedCopy
    private let fileMover: FileMover
    private let fileRemover: FileRemover

    private let supportedExtensions = Set(AudioFormat.supportedExtensions)

    /// App container directory for storing copied music files
    private lazy var musicContainerURL: URL = {
        if let musicContainerOverride {
            return musicContainerOverride
        }

        if let documentsURL = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask).first {
            return documentsURL.appendingPathComponent("Music", isDirectory: true)
        }

        return FileManager.default.temporaryDirectory.appendingPathComponent("Music", isDirectory: true)
    }()

    // MARK: - Initialization

    init(
        trackDataActor: TrackDataActor,
        metadataExtractor: MetadataExtracting,
        securityAccessor: SecurityScopedAccessing = DefaultSecurityScopedAccessor(),
        musicContainerURL: URL? = nil,
        discoveryCheckpoint: (@Sendable () async -> Void)? = nil,
        formatValidator: @escaping FormatValidator = FileImportProcessor.defaultFormatValidator,
        materializer: @escaping Materializer = FileImportProcessor.materializeUbiquitousItem,
        coordinatedCopy: @escaping CoordinatedCopy = FileImportProcessor.coordinateCopy,
        fileMover: @escaping FileMover = FileImportProcessor.moveItem,
        fileRemover: @escaping FileRemover = FileImportProcessor.removeItem,
    ) {
        self.trackDataActor = trackDataActor
        self.metadataExtractor = metadataExtractor
        self.securityAccessor = securityAccessor
        musicContainerOverride = musicContainerURL
        self.discoveryCheckpoint = discoveryCheckpoint
        self.formatValidator = formatValidator
        self.materializer = materializer
        self.coordinatedCopy = coordinatedCopy
        self.fileMover = fileMover
        self.fileRemover = fileRemover
    }

    // MARK: - Public Methods

    /// Reports how many files discovery has yielded so far, and once more with
    /// `isFinished` when discovery ends, including after cancellation.
    typealias DiscoveryProgress = @Sendable (_ discoveredCount: Int, _ isFinished: Bool) -> Void

    /// A selected item, or a file inside a selected folder, that discovery
    /// could not read and so left out.
    struct DiscoveryFailure: Sendable {
        let url: URL
        let message: String
    }

    typealias DiscoveryFailureReport = @Sendable (DiscoveryFailure) -> Void

    /// The consumer owns both termination and the producer's completed cleanup.
    /// Discovery is not held back by the consumer, so `progress` counts files as
    /// they are found rather than as they are taken for import.
    func startDiscovery(
        from urls: [URL],
        progress: DiscoveryProgress? = nil,
        failure: DiscoveryFailureReport? = nil
    ) -> (
        stream: AsyncStream<DiscoveredAudioFile>, producer: Task<Void, Never>
    ) {
        let (stream, continuation) = AsyncStream<DiscoveredAudioFile>.makeStream()
        let producer = Task {
            await self.emitDiscoveredFiles(from: urls, to: continuation, progress: progress, failure: failure)
        }
        continuation.onTermination = { @Sendable _ in
            producer.cancel()
        }
        return (stream, producer)
    }

    func startProcessing(
        _ files: AsyncStream<DiscoveredAudioFile>,
        maxConcurrentTasks: Int = 3
    ) -> (stream: AsyncStream<ProcessedFileResult>, producer: Task<Void, Never>) {
        do {
            try ensureMusicContainerExists()
        } catch {
            logger.error("Failed to prepare music container: \(error.localizedDescription, privacy: .private)")
            return Self.makeContainerPreparationFailureStream(from: files, error: error)
        }

        let baseDirectory = musicContainerURL
        let extractor = metadataExtractor
        let trackActor = trackDataActor
        let accessor = securityAccessor
        let log = logger
        let validate = formatValidator
        let materialize = materializer
        let copy = coordinatedCopy
        let move = fileMover
        let remove = fileRemover

        let (stream, continuation) = AsyncStream<ProcessedFileResult>.makeStream()
        let producer = Task {
            await Self.emitProcessedFiles(
                from: files,
                maxConcurrentTasks: maxConcurrentTasks,
                baseDirectory: baseDirectory,
                metadataExtractor: extractor,
                trackDataActor: trackActor,
                securityAccessor: accessor,
                logger: log,
                formatValidator: validate,
                materializer: materialize,
                coordinatedCopy: copy,
                fileMover: move,
                fileRemover: remove,
                to: continuation,
            )
        }
        continuation.onTermination = { @Sendable _ in
            producer.cancel()
        }
        return (stream, producer)
    }

    // MARK: - Private Methods

    private struct ImportQueueStats {
        let startedAt: Date
        var nextProgressLog: Date
        var completed = 0
        var successes = 0
        var duplicates = 0
        var failures = 0
        var totalDuration: TimeInterval = 0
        var inFlight = 0
        var maxInFlight = 0

        init(startedAt: Date = Date()) {
            self.startedAt = startedAt
            nextProgressLog = startedAt
        }

        mutating func recordLaunch() {
            inFlight += 1
            if inFlight > maxInFlight {
                maxInFlight = inFlight
            }
        }

        mutating func recordCompletion(for result: ProcessedFileResult) {
            inFlight = max(inFlight - 1, 0)
            completed += 1
            totalDuration += result.duration
            if result.succeeded {
                successes += 1
            } else if result.isDuplicate {
                duplicates += 1
            } else {
                failures += 1
            }
        }
    }

    private static func makeContainerPreparationFailureStream(
        from files: AsyncStream<DiscoveredAudioFile>,
        error: Error,
    ) -> (stream: AsyncStream<ProcessedFileResult>, producer: Task<Void, Never>) {
        let message = error.localizedDescription
        let (stream, continuation) = AsyncStream<ProcessedFileResult>.makeStream()
        let producer = Task {
            var iterator = files.makeAsyncIterator()
            while !Task.isCancelled, let file = await iterator.next() {
                let yieldResult = continuation.yield(
                    ProcessedFileResult(
                        file: file,
                        outcome: .failed(ProcessedFileError(message: message)),
                        duration: 0,
                    ),
                )
                guard Self.consumerIsActive(after: yieldResult) else { break }
            }
            continuation.finish()
        }
        continuation.onTermination = { @Sendable _ in
            producer.cancel()
        }
        return (stream, producer)
    }

    private static func emitProcessedFiles(
        from files: AsyncStream<DiscoveredAudioFile>,
        maxConcurrentTasks: Int,
        baseDirectory: URL,
        metadataExtractor: MetadataExtracting,
        trackDataActor: TrackDataActor,
        securityAccessor: SecurityScopedAccessing,
        logger: Logger,
        formatValidator: @escaping FormatValidator,
        materializer: @escaping Materializer,
        coordinatedCopy: @escaping CoordinatedCopy,
        fileMover: @escaping FileMover,
        fileRemover: @escaping FileRemover,
        to continuation: AsyncStream<ProcessedFileResult>.Continuation
    ) async {
        defer { continuation.finish() }

        var iterator = files.makeAsyncIterator()
        let concurrency = max(1, maxConcurrentTasks)

        // The cache is owned by this loop alone and consulted before a worker
        // starts, so workers never hold a copy that the next success would
        // have to duplicate.
        let loadedCache = await loadSourceHashCache(from: trackDataActor, logger: logger)
        var hashCache = loadedCache.cache
        guard !Task.isCancelled else { return }
        var stats = ImportQueueStats()

        await withTaskGroup(of: ProcessedFileResult?.self) { group in
            var inFlight = 0
            var isExhausted = false
            var isStopped = false

            while !isStopped {
                // Keep up to `concurrency` imports running.
                while !isStopped, !isExhausted, inFlight < concurrency {
                    if Task.isCancelled {
                        isStopped = true
                        break
                    }
                    guard let discoveredFile = await iterator.next() else {
                        isExhausted = true
                        break
                    }

                    // A cache miss means the source is new. A hit only says the
                    // library knows it, and its managed file may have vanished
                    // since the last launch check, so the library check decides.
                    let isKnownSource = hashCache.contains(
                        urlHash: discoveredFile.originalURL.librarySourceHash(),
                        bookmarkHash: discoveredFile.securityScopedBookmark?.sha256Hex(),
                        urlString: discoveredFile.originalURL.absoluteString
                    )

                    // A loaded cache already answers the source checks for a miss, so
                    // the per-file library query is needed only without it, for a
                    // known source, or for a source inside the managed folder (the
                    // cache has no managed URLs).
                    let checksLibraryFirst = isKnownSource || !loadedCache.isComplete ||
                        Self.isInside(discoveredFile.originalURL, directory: baseDirectory)
                    group.addTask {
                        await Self.processDiscoveredFile(
                            discoveredFile,
                            checksLibraryFirst: checksLibraryFirst,
                            baseDirectory: baseDirectory,
                            metadataExtractor: metadataExtractor,
                            trackDataActor: trackDataActor,
                            securityAccessor: securityAccessor,
                            logger: logger,
                            formatValidator: formatValidator,
                            materializer: materializer,
                            coordinatedCopy: coordinatedCopy,
                            fileMover: fileMover,
                            fileRemover: fileRemover,
                        )
                    }
                    inFlight += 1
                    stats.recordLaunch()
                }

                guard !isStopped, inFlight > 0, let next = await group.next() else { break }
                inFlight -= 1
                guard let result = next else { break }

                stats.recordCompletion(for: result)

                if result.succeeded {
                    let urlHash = result.file.originalURL.librarySourceHash()
                    let bookmarkHash = result.file.securityScopedBookmark?.sha256Hex()
                    let urlString = result.file.originalURL.absoluteString
                    hashCache.addEntry(urlHash: urlHash, bookmarkHash: bookmarkHash, urlString: urlString)
                }

                let yieldResult = continuation.yield(result)
                guard Self.consumerIsActive(after: yieldResult), !Task.isCancelled else { break }

                logQueueProgressIfNeeded(stats: &stats, logger: logger)
            }

            group.cancelAll()
        }

        logQueueSummary(stats: stats, logger: logger)
    }

    private static func consumerIsActive(
        after result: AsyncStream<some Sendable>.Continuation.YieldResult,
    ) -> Bool {
        switch result {
        case .enqueued, .dropped:
            true
        case .terminated:
            false
        @unknown default:
            false
        }
    }

    /// `isComplete` is false when loading failed and the cache is empty, so
    /// each file must be checked against the library instead.
    private static func loadSourceHashCache(
        from trackDataActor: TrackDataActor,
        logger: Logger
    ) async -> (cache: SourceHashCache, isComplete: Bool) {
        do {
            return (try await trackDataActor.loadSourceHashCache(), true)
        } catch {
            logger.warning("Failed to load hash cache, falling back to per-file checks: \(error.localizedDescription, privacy: .private)")
            return (SourceHashCache(), false)
        }
    }

    private static func isInside(_ url: URL, directory: URL) -> Bool {
        let path = url.standardizedFileURL.resolvingSymlinksInPath().pathComponents
        let root = directory.standardizedFileURL.resolvingSymlinksInPath().pathComponents
        return path.count > root.count && path.starts(with: root)
    }

    private static func processDiscoveredFile(
        _ file: DiscoveredAudioFile,
        checksLibraryFirst: Bool,
        baseDirectory: URL,
        metadataExtractor: MetadataExtracting,
        trackDataActor: TrackDataActor,
        securityAccessor: SecurityScopedAccessing,
        logger: Logger,
        formatValidator: FormatValidator,
        materializer: Materializer,
        coordinatedCopy: CoordinatedCopy,
        fileMover: FileMover,
        fileRemover: FileRemover,
    ) async -> ProcessedFileResult? {
        let taskStart = Date()

        do {
            try Task.checkCancellation()

            let importResult = try await Self.importFile(
                file,
                checksLibraryFirst: checksLibraryFirst,
                baseDirectory: baseDirectory,
                metadataExtractor: metadataExtractor,
                trackDataActor: trackDataActor,
                securityAccessor: securityAccessor,
                logger: logger,
                formatValidator: formatValidator,
                materializer: materializer,
                coordinatedCopy: coordinatedCopy,
                fileMover: fileMover,
                fileRemover: fileRemover,
            )
            let duration = Date().timeIntervalSince(taskStart)
            switch importResult {
            case let .created(identifier):
                return ProcessedFileResult(
                    file: file,
                    outcome: .imported(identifier),
                    duration: duration,
                )
            case .duplicate:
                return ProcessedFileResult(
                    file: file,
                    outcome: .duplicate,
                    duration: duration,
                )
            case .repaired:
                return ProcessedFileResult(
                    file: file,
                    outcome: .duplicate,
                    duration: duration,
                    repairedTrack: true,
                )
            }
        } catch is CancellationError {
            return nil
        } catch {
            let duration = Date().timeIntervalSince(taskStart)
            let filename = file.originalURL.lastPathComponent
            let errorDescription = error.localizedDescription
            logger.error(
                """
                File import failed for \(filename, privacy: .private(mask: .hash)):
                \(errorDescription, privacy: .private)
                """
            )
            return ProcessedFileResult(
                file: file,
                outcome: .failed(ProcessedFileError(message: Self.importFailureReason(for: error))),
                duration: duration,
            )
        }
    }

    /// One user-facing reason per failed file. Internal error text names the
    /// staged copy and uses developer wording, so it goes to the log only.
    static func importFailureReason(for error: any Error) -> String {
        if let error = error as? ImportValidationError {
            return error.errorDescription ?? ImportFailureText.generic
        }
        if let error = error as? UbiquitousDownloadError {
            return error.errorDescription ?? ImportFailureText.generic
        }
        if let error = error as? DataMutationError {
            return error.errorDescription ?? ImportFailureText.generic
        }
        if let error = error as? DetectionError {
            switch error {
            case .fileNotFound: return ImportFailureText.notFound
            case .accessDenied: return ImportFailureText.noPermission
            case .unknownFormat: return ImportFailureText.unsupported
            case .invalidFile: return ImportFailureText.damaged
            case .timeout: return ImportFailureText.timedOut
            case .assetLoadingFailed, .metadataExtractionFailed: return ImportFailureText.undecodable
            }
        }
        if let error = error as? MetadataExtractionError {
            switch error {
            case .fileNotFound: return ImportFailureText.notFound
            case .fileNotAccessible: return ImportFailureText.noPermission
            case .noAudioTrack: return ImportFailureText.noAudio
            case .invalidFormat: return ImportFailureText.undecodable
            case .extractionFailed: return ImportFailureText.unreadableDetails
            }
        }
        if error is TrackDataError {
            return ImportFailureText.notSaved
        }
        if let error = error as? POSIXError {
            switch error.code {
            case .ENOSPC, .EDQUOT: return ImportFailureText.outOfSpace
            case .EACCES, .EPERM: return ImportFailureText.noPermission
            case .ENOENT: return ImportFailureText.notFound
            default: return ImportFailureText.notCopied
            }
        }
        if let error = error as? CocoaError {
            switch error.code {
            case .fileWriteOutOfSpace: return ImportFailureText.outOfSpace
            case .fileReadNoPermission, .fileWriteNoPermission: return ImportFailureText.noPermission
            case .fileReadNoSuchFile, .fileNoSuchFile: return ImportFailureText.notFound
            default: return ImportFailureText.notCopied
            }
        }
        return ImportFailureText.generic
    }

    private static func logQueueProgressIfNeeded(
        stats: inout ImportQueueStats,
        logger: Logger
    ) {
        let now = Date()
        guard stats.completed % 10 == 0 || now.timeIntervalSince(stats.nextProgressLog) >= 5 else {
            return
        }

        let completed = stats.completed
        let inFlight = stats.inFlight
        let maxInFlight = stats.maxInFlight
        let successes = stats.successes
        let duplicates = stats.duplicates
        let failures = stats.failures
        let elapsed = now.timeIntervalSince(stats.startedAt)
        let throughput = elapsed > 0 ? Double(completed) / elapsed : Double(completed)
        logger.info(
            """
            import.queue.metrics completed=\(completed, privacy: .public) \
            inFlight=\(inFlight, privacy: .public) \
            maxInFlight=\(maxInFlight, privacy: .public) \
            successes=\(successes, privacy: .public) \
            duplicates=\(duplicates, privacy: .public) \
            failures=\(failures, privacy: .public) \
            throughput=\(throughput, format: .fixed(precision: 2), privacy: .public)
            """
        )
        stats.nextProgressLog = now
    }

    private static func logQueueSummary(stats: ImportQueueStats, logger: Logger) {
        let totalElapsed = Date().timeIntervalSince(stats.startedAt)
        let averageDuration = stats.completed > 0 ? stats.totalDuration / Double(stats.completed) : 0
        logger.info(
            """
            import.queue.summary files=\(stats.completed, privacy: .public) \
            successes=\(stats.successes, privacy: .public) \
            duplicates=\(stats.duplicates, privacy: .public) \
            failures=\(stats.failures, privacy: .public) \
            maxInFlight=\(stats.maxInFlight, privacy: .public) \
            elapsed=\(totalElapsed, format: .fixed(precision: 2), privacy: .public) \
            avgDuration=\(averageDuration, format: .fixed(precision: 2), privacy: .public)
            """
        )
    }

    private func emitDiscoveredFiles(
        from urls: [URL],
        to continuation: AsyncStream<DiscoveredAudioFile>.Continuation,
        progress: DiscoveryProgress? = nil,
        failure: DiscoveryFailureReport? = nil,
    ) async {
        var totalYielded = 0
        defer { progress?(totalYielded, true) }

        for url in urls {
            if Task.isCancelled {
                break
            }

            if let discoveryCheckpoint {
                await discoveryCheckpoint()
                if Task.isCancelled {
                    break
                }
            }

            var isDirectory: ObjCBool = false
            let accessed = securityAccessor.startAccessing(url)

            guard FileManager.default.fileExists(atPath: url.path, isDirectory: &isDirectory) else {
                if accessed {
                    securityAccessor.stopAccessing(url)
                }
                failure?(DiscoveryFailure(url: url, message: ImportFailureText.notFound))
                continue
            }

            if isDirectory.boolValue {
                let completed = await enumerateAudioFiles(in: url, requiresSecurityScope: accessed, failure: failure) { file in
                    let yieldResult = continuation.yield(file)
                    guard Self.consumerIsActive(after: yieldResult) else {
                        return false
                    }
                    totalYielded += 1
                    progress?(totalYielded, false)
                    return true
                }
                if !completed {
                    break
                }
            } else if supportedExtensions.contains(url.pathExtension.lowercased()) {
                let bookmark = bookmarkData(for: url, requiresSecurityScope: accessed, alreadyAccessing: accessed)
                if accessed {
                    securityAccessor.stopAccessing(url)
                }
                let yieldResult = continuation.yield(
                    DiscoveredAudioFile(originalURL: url, securityScopedBookmark: bookmark),
                )
                guard Self.consumerIsActive(after: yieldResult) else {
                    break
                }
                totalYielded += 1
                progress?(totalYielded, false)
                await Task.yield()
            } else {
                if accessed {
                    securityAccessor.stopAccessing(url)
                }
            }
        }

        continuation.finish()
        logger.info("import.discovery.summary urls=\(urls.count, privacy: .public) files=\(totalYielded, privacy: .public)")
    }

    private func enumerateAudioFiles(
        in directoryURL: URL,
        requiresSecurityScope: Bool,
        failure: DiscoveryFailureReport?,
        yield: (DiscoveredAudioFile) -> Bool,
    ) async -> Bool {
        let fileManager = FileManager.default

        defer {
            if requiresSecurityScope {
                securityAccessor.stopAccessing(directoryURL)
            }
        }

        guard let enumerator = fileManager.enumerator(
            at: directoryURL,
            includingPropertiesForKeys: [.isRegularFileKey],
            options: [.skipsHiddenFiles, .skipsPackageDescendants],
            errorHandler: { url, _ in
                failure?(DiscoveryFailure(url: url, message: ImportFailureText.generic))
                return true
            }
        ) else {
            failure?(DiscoveryFailure(url: directoryURL, message: ImportFailureText.generic))
            return true
        }
        let rootComponents = directoryURL.resolvingSymlinksInPath().standardizedFileURL.pathComponents

        while let fileURL = enumerator.nextObject() as? URL {
            if Task.isCancelled {
                return false
            }

            let resourceValues: URLResourceValues
            do {
                resourceValues = try fileURL.resourceValues(forKeys: [.isRegularFileKey])
            } catch {
                if supportedExtensions.contains(fileURL.pathExtension.lowercased()) {
                    failure?(DiscoveryFailure(url: fileURL, message: ImportFailureText.generic))
                }
                continue
            }
            guard resourceValues.isRegularFile == true else {
                continue
            }

            if supportedExtensions.contains(fileURL.pathExtension.lowercased()) {
                let bookmark = bookmarkData(for: fileURL, requiresSecurityScope: requiresSecurityScope)
                let fileComponents = fileURL.resolvingSymlinksInPath().standardizedFileURL.pathComponents
                let folderNames = fileComponents.starts(with: rootComponents)
                    ? [directoryURL.lastPathComponent] + fileComponents.dropFirst(rootComponents.count).dropLast()
                    : []
                let file = DiscoveredAudioFile(
                    originalURL: fileURL,
                    securityScopedBookmark: bookmark,
                    folderNames: folderNames
                )
                guard yield(file) else {
                    return false
                }
                await Task.yield()
            }
        }

        return true
    }

    private func ensureMusicContainerExists() throws {
        let fileManager = FileManager.default
        if !fileManager.fileExists(atPath: self.musicContainerURL.path) {
            try fileManager.createDirectory(
                at: self.musicContainerURL,
                withIntermediateDirectories: true,
                attributes: nil,
            )
        }

        // A cancelled or crashed copy can leave only our uniquely-prefixed
        // staging files behind. Remove those entries before the next import;
        // never touch user-created files in the Music directory.
        let entries = try fileManager.contentsOfDirectory(
            at: self.musicContainerURL,
            includingPropertiesForKeys: nil,
            options: [],
        )
        for entry in entries where entry.lastPathComponent.hasPrefix(ImportStagingName.prefix) {
            do {
                try fileManager.removeItem(at: entry)
            } catch {
                logger.warning("Failed to sweep an import staging entry: \(error.localizedDescription, privacy: .private)")
            }
        }
    }

    private func bookmarkData(
        for url: URL,
        requiresSecurityScope: Bool,
        alreadyAccessing: Bool = false,
    ) -> Data? {
        var started = false
        if requiresSecurityScope, !alreadyAccessing {
            started = securityAccessor.startAccessing(url)
        }

        defer {
            if requiresSecurityScope, !alreadyAccessing, started {
                securityAccessor.stopAccessing(url)
            }
        }

        do {
            return try url.bookmarkData(options: [], includingResourceValuesForKeys: nil, relativeTo: nil)
        } catch {
            logger.error("Failed to create bookmark for \(url.lastPathComponent, privacy: .private(mask: .hash)): \(error.localizedDescription, privacy: .private)")
            return nil
        }
    }

    private static func importFile(
        _ file: DiscoveredAudioFile,
        checksLibraryFirst: Bool = true,
        baseDirectory: URL,
        metadataExtractor: MetadataExtracting,
        trackDataActor: TrackDataActor,
        securityAccessor: SecurityScopedAccessing,
        logger: Logger,
        formatValidator: FormatValidator,
        materializer: Materializer,
        coordinatedCopy: CoordinatedCopy,
        fileMover: FileMover,
        fileRemover: FileRemover,
    ) async throws -> TrackImportClaimResult {
        let (resolvedURL, stopAccess) = try resolveSecurityScopedURL(
            for: file,
            securityAccessor: securityAccessor,
        )
        defer { stopAccess() }

        // The claim below re-checks atomically; this early check only avoids
        // copying a file the library already has.
        if checksLibraryFirst, let existingTrackID = try await trackDataActor.trackExists(
            for: file.originalURL,
            bookmark: file.securityScopedBookmark
        ) {
            let existingMetadata = try await trackDataActor.getTrackMetadata(for: existingTrackID)
            // A track whose managed file is gone is not a duplicate: the claim
            // below repairs it from this copy.
            if ManagedMediaURLResolver.resolveAvailableURL(existingMetadata.url) != nil {
                logger.notice("Duplicate import skipped for: \(file.originalURL.lastPathComponent, privacy: .private(mask: .hash))")
                return .duplicate(existingMetadata.url)
            }
        }

        try Task.checkCancellation()

        try await materializer(resolvedURL)
        try Task.checkCancellation()

        guard let attributes = try? FileManager.default.attributesOfItem(atPath: resolvedURL.path),
              let fileSize = (attributes[.size] as? NSNumber)?.int64Value,
              fileSize > 0
        else {
            throw ImportValidationError.emptyFile
        }

        var stagingURL: URL?
        var managedFileURL: URL?
        defer {
            if let stagingURL {
                removeUnclaimedFile(stagingURL, remover: fileRemover, logger: logger)
            }
            if let managedFileURL {
                removeUnclaimedFile(managedFileURL, remover: fileRemover, logger: logger)
            }
        }

        do {
            stagingURL = baseDirectory.appendingPathComponent(
                ImportStagingName.stagedFileName(for: resolvedURL.lastPathComponent),
            )
            guard let currentStagingURL = stagingURL else { throw ImportValidationError.stagingFailed }
            try coordinatedCopy(resolvedURL, currentStagingURL)

            guard let stagedAttributes = try? FileManager.default.attributesOfItem(atPath: currentStagingURL.path),
                  let stagedFileSize = (stagedAttributes[.size] as? NSNumber)?.int64Value,
                  stagedFileSize == fileSize
            else {
                throw ImportValidationError.stagedFileSizeMismatch
            }

            let formatInfo = try await formatValidator(currentStagingURL)
            guard formatInfo.isValid else {
                throw ImportValidationError.invalidFormat
            }

            try Task.checkCancellation()
            // The staged copy has a generated name; untagged titles come from the source.
            // The validated format is passed on, so the file is not detected twice.
            let extraction = try await metadataExtractor.extractImportMetadata(
                from: currentStagingURL,
                source: ImportedFileSource(url: resolvedURL, folderNames: file.folderNames),
                detectedFormat: formatInfo,
            )
            let trackMetadata = extraction.metadata
            guard Self.isFinite(trackMetadata) else {
                throw ImportValidationError.invalidMetadata
            }
            if !extraction.inferredNames.isEmpty {
                // Recorded before the track exists, so a folder-derived name is
                // never eligible for a lookup, even if a later step fails.
                try await trackDataActor.recordLocallyInferredNames(
                    extraction.inferredNames,
                    sourceHash: file.originalURL.librarySourceHash()
                )
            }
            try Task.checkCancellation()
            // A missing track's file leaves its path free on disk, but the track
            // still owns it; taking it over would bring the old track back with
            // this file's audio.
            let namesOwnedPath = try await trackDataActor.managedFileNameInUse(
                fileName: resolvedURL.deletingPathExtension().lastPathComponent,
                fileExtension: resolvedURL.pathExtension.lowercased()
            )
            let destinationURL = try moveStagedFile(
                currentStagingURL,
                sourceURL: resolvedURL,
                baseDirectory: baseDirectory,
                startsFromUniqueName: namesOwnedPath,
                mover: fileMover,
            )
            managedFileURL = destinationURL
            stagingURL = nil

            let enrichedMetadata = trackMetadata
                .withManagedURL(destinationURL)
                .withSourceInfo(
                sourceURL: file.originalURL,
                sourceBookmark: file.securityScopedBookmark,
            )

            try Task.checkCancellation()
            let claimResult = try await trackDataActor.claimImportedTrack(from: enrichedMetadata)
            if case .created = claimResult {
                // This source now has a new track; its record must describe only
                // what this import inferred. A duplicate keeps the old record,
                // since the existing track still carries its folder names.
                do {
                    try await trackDataActor.replaceLocallyInferredNames(
                        extraction.inferredNames,
                        sourceHash: file.originalURL.librarySourceHash()
                    )
                } catch {
                    // Leaving a stale record only keeps names out of lookups.
                    logger.warning("Could not update inferred-name record: \(error.localizedDescription, privacy: .private)")
                }
            }
            if case let .duplicate(existingManagedURL) = claimResult {
                managedFileURL = nil
                // Only remove a duplicate destination when it is distinct
                // from the managed URL retained by the winning Track claim.
                // This ownership result avoids a check-then-delete race.
                if existingManagedURL.standardizedFileURL != destinationURL.standardizedFileURL {
                    removeUnclaimedFile(destinationURL, remover: fileRemover, logger: logger)
                }
            }
            if case .created = claimResult {
                managedFileURL = nil
            }
            if case .repaired = claimResult {
                managedFileURL = nil
            }
            return claimResult
        } catch {
            throw error
        }
    }

    private static func removeUnclaimedFile(
        _ fileURL: URL,
        remover: FileRemover,
        logger: Logger,
    ) {
        do {
            try remover(fileURL)
        } catch {
            logger.error(
                "Failed to remove an unclaimed import file: \(error.localizedDescription, privacy: .private)",
            )
        }
    }

    private static func resolveSecurityScopedURL(
        for file: DiscoveredAudioFile,
        securityAccessor: SecurityScopedAccessing,
    ) throws -> (URL, @Sendable () -> Void) {
        var resolvedURL = file.originalURL
        var startedAccessing = false

        if let bookmark = file.securityScopedBookmark {
            var isStale = false
            resolvedURL = try URL(
                resolvingBookmarkData: bookmark,
                options: [],
                relativeTo: nil,
                bookmarkDataIsStale: &isStale,
            )
            startedAccessing = securityAccessor.startAccessing(resolvedURL)
        } else {
            startedAccessing = securityAccessor.startAccessing(resolvedURL)
        }

        let finalURL = resolvedURL
        let didStartAccessing = startedAccessing

        let stopAccess: @Sendable () -> Void = {
            if didStartAccessing {
                securityAccessor.stopAccessing(finalURL)
            }
        }

        return (resolvedURL, stopAccess)
    }

    private static func moveStagedFile(
        _ stagingURL: URL,
        sourceURL: URL,
        baseDirectory: URL,
        startsFromUniqueName: Bool,
        mover: FileMover,
    ) throws -> URL {
        var destinationURL = startsFromUniqueName
            ? uniqueDestinationURL(for: sourceURL, in: baseDirectory, attempt: 0)
            : baseDirectory.appendingPathComponent(sourceURL.lastPathComponent)

        for attempt in 0 ..< maxCollisionRetries {
            if FileManager.default.fileExists(atPath: destinationURL.path) {
                destinationURL = uniqueDestinationURL(for: sourceURL, in: baseDirectory, attempt: attempt)
                continue
            }

            do {
                try mover(stagingURL, destinationURL)
                return destinationURL
            } catch let error as NSError where Self.isFileExistsError(error) {
                destinationURL = uniqueDestinationURL(for: sourceURL, in: baseDirectory, attempt: attempt)
            }
        }

        throw ImportValidationError.destinationCollisionLimit
    }

    private static func uniqueDestinationURL(for sourceURL: URL, in baseDirectory: URL, attempt: Int) -> URL {
        let baseName = sourceURL.deletingPathExtension().lastPathComponent
        let ext = sourceURL.pathExtension
        let uniqueSuffix = "\(attempt + 1)-\(UUID().uuidString.prefix(8))"
        let newFileName = ext.isEmpty ? "\(baseName)-\(uniqueSuffix)" : "\(baseName)-\(uniqueSuffix).\(ext)"
        return baseDirectory.appendingPathComponent(newFileName)
    }

    private static func isFileExistsError(_ error: NSError) -> Bool {
        error.domain == NSCocoaErrorDomain && error.code == NSFileWriteFileExistsError
    }

    private static func isFinite(_ metadata: TrackMetadata) -> Bool {
        metadata.duration.isFinite && metadata.duration > 0 &&
            metadata.sampleRate.isFinite && metadata.sampleRate > 0 &&
            metadata.bitDepth > 0 && metadata.channels > 0 &&
            (metadata.bitrate ?? 0) >= 0 &&
            metadata.replayGainTrack.map { $0.isFinite } ?? true &&
            metadata.replayGainAlbum.map { $0.isFinite } ?? true
    }

    private nonisolated static func defaultFormatValidator(_ url: URL) async throws -> AudioFileInfo {
        try await AudioFormatDetectionManager.shared.detectFormat(at: url)
    }

    private nonisolated static func materializeUbiquitousItem(_ url: URL) async throws {
        try await awaitUbiquitousDownload(
            policy: .default,
            clock: ContinuousClock(),
            probe: { try observeUbiquitousDownload(at: url) },
            requestDownload: { try FileManager.default.startDownloadingUbiquitousItem(at: url) }
        )
    }

    /// Waits for a file-provider item to become local. The wait continues while the
    /// provider reports an active transfer or the observed state changes, fails once
    /// nothing has happened for `idleTimeout`, and never exceeds `overallTimeout`.
    /// Cancellation ends the wait at the next probe or sleep.
    nonisolated static func awaitUbiquitousDownload<C: Clock>(
        policy: UbiquitousDownloadPolicy,
        clock: C,
        probe: @Sendable () throws -> UbiquitousDownloadObservation,
        requestDownload: @Sendable () throws -> Void
    ) async throws where C.Duration == Duration {
        var previous = try probe()
        guard previous.status == .pending else { return }

        try requestDownload()
        let start = clock.now
        var lastActivity = start

        while true {
            try Task.checkCancellation()
            let observation = try probe()
            guard observation.status == .pending else { return }

            let now = clock.now
            if observation.isDownloading || observation != previous {
                lastActivity = now
            }
            previous = observation

            if start.duration(to: now) >= policy.overallTimeout {
                throw UbiquitousDownloadError.timedOut
            }
            if lastActivity.duration(to: now) >= policy.idleTimeout {
                throw UbiquitousDownloadError.stalled
            }
            try await clock.sleep(for: policy.pollInterval)
        }
    }

    private nonisolated static func observeUbiquitousDownload(at url: URL) throws -> UbiquitousDownloadObservation {
        // URL resource values are cached per URL object; polling must read fresh state.
        var probeURL = url
        probeURL.removeAllCachedResourceValues()
        let values = try probeURL.resourceValues(forKeys: [
            .isUbiquitousItemKey,
            .ubiquitousItemDownloadingStatusKey,
            .ubiquitousItemDownloadingErrorKey,
            .ubiquitousItemIsDownloadingKey,
            .totalFileAllocatedSizeKey,
        ])
        guard values.isUbiquitousItem == true else {
            return UbiquitousDownloadObservation(status: .notUbiquitous, isDownloading: false, allocatedByteCount: nil)
        }
        if let error = values.ubiquitousItemDownloadingError {
            throw error
        }

        let isLocal = values.ubiquitousItemDownloadingStatus == .current ||
            values.ubiquitousItemDownloadingStatus == .downloaded
        return UbiquitousDownloadObservation(
            status: isLocal ? .local : .pending,
            isDownloading: values.ubiquitousItemIsDownloading ?? false,
            allocatedByteCount: values.totalFileAllocatedSize.map(Int64.init)
        )
    }

    private nonisolated static func coordinateCopy(_ sourceURL: URL, _ destinationURL: URL) throws {
        let coordinator = NSFileCoordinator()
        var coordinationError: NSError?
        var copyError: Error?
        coordinator.coordinate(readingItemAt: sourceURL, options: [], error: &coordinationError) { coordinatedURL in
            do {
                try copyFileContents(from: coordinatedURL, to: destinationURL)
            } catch {
                copyError = error
            }
        }
        if let coordinationError { throw coordinationError }
        if let copyError { throw copyError }
    }

    static let copyChunkSize = 1_048_576

    /// Copies a source into the managed container with copyfile(3), as
    /// `copyItem` did: an APFS clone when the volume allows it (instant, and it
    /// shares blocks), otherwise a byte copy in `chunkSize` blocks whose
    /// progress callback stops the copy once the task is cancelled. The stat
    /// metadata copyfile carries over keeps the source's modification date,
    /// which the library shows as "Date Modified", without the app reading the
    /// picked file's timestamps itself. A failed or cancelled copy leaves no
    /// destination. `didCopyChunk` receives the bytes copied so far.
    nonisolated static func copyFileContents(
        from sourceURL: URL,
        to destinationURL: URL,
        chunkSize: Int = copyChunkSize,
        allowsClone: Bool = true,
        didCopyChunk: (Int) -> Void = { _ in },
    ) throws {
        try Task.checkCancellation()
        guard let state = copyfile_state_alloc() else { throw CocoaError(.fileWriteUnknown) }
        defer { copyfile_state_free(state) }

        // copyfile reads this state value as a uint32_t.
        var blockSize = UInt32(clamping: max(1, chunkSize))
        copyfile_state_set(state, UInt32(COPYFILE_STATE_BSIZE), &blockSize)
        let progressCallback: copyfile_callback_t = { what, stage, state, _, _, context in
            let progress = context.map { Unmanaged<CopyProgressContext>.fromOpaque($0).takeUnretainedValue() }
            if what == COPYFILE_COPY_DATA, stage == COPYFILE_ERR {
                progress?.failure = errno
            }
            if what == COPYFILE_COPY_DATA, stage == COPYFILE_PROGRESS, let state, let progress {
                var copied: off_t = 0
                copyfile_state_get(state, UInt32(COPYFILE_STATE_COPIED), &copied)
                progress.report(Int(copied))
            }
            return FileImportProcessor.copyStatusAction(what: what, stage: stage, isCancelled: Task.isCancelled)
        }
        copyfile_state_set(state, UInt32(COPYFILE_STATE_STATUS_CB), unsafeBitCast(progressCallback, to: UnsafeRawPointer.self))

        // COPYFILE_CLONE clones when it can and otherwise copies data, stat
        // metadata, ACLs and extended attributes, failing if the destination exists.
        let flags = allowsClone ? copyfile_flags_t(COPYFILE_CLONE) : copyfile_flags_t(COPYFILE_ALL | COPYFILE_EXCL)
        let (result, failure) = withoutActuallyEscaping(didCopyChunk) { report in
            let context = CopyProgressContext(report: report)
            return withExtendedLifetime(context) {
                copyfile_state_set(state, UInt32(COPYFILE_STATE_STATUS_CTX), Unmanaged.passUnretained(context).toOpaque())
                let result = copyfile(sourceURL.path, destinationURL.path, state, flags)
                return (result, context.failure ?? errno)
            }
        }

        guard result == 0, !Task.isCancelled else {
            try? FileManager.default.removeItem(at: destinationURL)
            if result == 0 || Task.isCancelled || failure == ECANCELED { throw CancellationError() }
            throw POSIXError(POSIXErrorCode(rawValue: failure) ?? .EIO)
        }
    }

    /// What copyfile should do after a status callback. A data error stops the
    /// copy, because continuing would retry the failed write forever (for
    /// example on a full disk), and its errno is reported. An extended
    /// attribute that cannot be set on the copy is skipped, as before.
    /// Cancellation stops any step.
    nonisolated static func copyStatusAction(what: Int32, stage: Int32, isCancelled: Bool) -> Int32 {
        if isCancelled { return COPYFILE_QUIT }
        guard stage == COPYFILE_ERR else { return COPYFILE_CONTINUE }
        return what == COPYFILE_COPY_DATA ? COPYFILE_QUIT : COPYFILE_SKIP
    }

    private nonisolated static func moveItem(_ sourceURL: URL, _ destinationURL: URL) throws {
        try FileManager.default.moveItem(at: sourceURL, to: destinationURL)
    }

    private nonisolated static func removeItem(_ url: URL) throws {
        guard FileManager.default.fileExists(atPath: url.path) else { return }
        try FileManager.default.removeItem(at: url)
    }
}

private enum ImportValidationError: Error, LocalizedError, Sendable {
    case emptyFile
    case stagedFileSizeMismatch
    case invalidFormat
    case invalidMetadata
    case stagingFailed
    case destinationCollisionLimit

    var errorDescription: String? {
        switch self {
        case .emptyFile:
            String(localized: "The audio file is empty.", comment: "Import failure reason")
        case .stagedFileSizeMismatch:
            String(
                localized: "The copied audio file was incomplete and was not added to your library.",
                comment: "Import failure reason"
            )
        case .invalidFormat:
            ImportFailureText.undecodable
        case .invalidMetadata:
            String(localized: "The audio file contains invalid metadata.", comment: "Import failure reason")
        case .stagingFailed, .destinationCollisionLimit:
            ImportFailureText.notCopied
        }
    }
}

/// User-facing import failure reasons, shown once per file next to its name.
enum ImportFailureText {
    static let generic = String(localized: "The file could not be imported.", comment: "Import failure reason")
    static let notFound = String(localized: "The file could not be found.", comment: "Import failure reason")
    static let noPermission = String(
        localized: "Fonic HiFi does not have permission to read this file.",
        comment: "Import failure reason"
    )
    static let unsupported = String(localized: "This audio format is not supported.", comment: "Import failure reason")
    static let damaged = String(localized: "The audio file is damaged or incomplete.", comment: "Import failure reason")
    static let undecodable = String(localized: "The audio file could not be decoded.", comment: "Import failure reason")
    static let noAudio = String(localized: "The file does not contain audio.", comment: "Import failure reason")
    static let unreadableDetails = String(
        localized: "The details in this audio file could not be read.",
        comment: "Import failure reason"
    )
    static let timedOut = String(localized: "Reading the audio file took too long.", comment: "Import failure reason")
    static let notSaved = String(
        localized: "The track could not be saved to your library.",
        comment: "Import failure reason"
    )
    static let outOfSpace = String(
        localized: "There is not enough storage to import this file.",
        comment: "Import failure reason"
    )
    static let notCopied = String(
        localized: "The file could not be copied into your library.",
        comment: "Import failure reason"
    )
}

private extension TrackMetadata {
    func withManagedURL(_ managedURL: URL) -> TrackMetadata {
        TrackMetadata(
            url: managedURL,
            title: title,
            artist: artist,
            album: album,
            albumArtist: albumArtist,
            genre: genre,
            year: year,
            trackNumber: trackNumber,
            totalTracks: totalTracks,
            discNumber: discNumber,
            totalDiscs: totalDiscs,
            composer: composer,
            conductor: conductor,
            audioFormat: audioFormat,
            duration: duration,
            sampleRate: sampleRate,
            bitDepth: bitDepth,
            bitrate: bitrate,
            channels: channels,
            isLossless: isLossless,
            artwork: artwork,
            lyrics: lyrics,
            comment: comment,
            sourceURL: sourceURL,
            sourceBookmark: sourceBookmark,
            sourceURLHash: sourceURLHash,
            sourceBookmarkHash: sourceBookmarkHash,
            replayGainTrack: replayGainTrack,
            replayGainAlbum: replayGainAlbum,
            isFavorite: isFavorite,
        )
    }
}
