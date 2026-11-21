@testable import Fonic_HiFi
import Foundation
import SwiftData

/// Test conveniences over the production discovery and processing streams.
/// The app uses `startDiscovery` and `startProcessing` directly.
extension FileImportProcessor {
    func discoverAudioFiles(from urls: [URL]) async -> [DiscoveredAudioFile] {
        var audioFiles: [DiscoveredAudioFile] = []
        let discovery = startDiscovery(from: urls)
        for await file in discovery.stream {
            audioFiles.append(file)
        }
        await withTaskCancellationHandler {
            await discovery.producer.value
        } onCancel: {
            discovery.producer.cancel()
        }
        return audioFiles
    }

    func discoverAudioFilesStream(from urls: [URL]) -> AsyncStream<DiscoveredAudioFile> {
        startDiscovery(from: urls).stream
    }

    func processFilesStream(
        _ files: [DiscoveredAudioFile],
        maxConcurrentTasks: Int = 3
    ) -> AsyncStream<ProcessedFileResult> {
        let stream = AsyncStream<DiscoveredAudioFile> { continuation in
            for file in files {
                continuation.yield(file)
            }
            continuation.finish()
        }
        return processFilesStream(stream, maxConcurrentTasks: maxConcurrentTasks)
    }

    func processFilesStream(
        _ files: AsyncStream<DiscoveredAudioFile>,
        maxConcurrentTasks: Int = 3
    ) -> AsyncStream<ProcessedFileResult> {
        startProcessing(files, maxConcurrentTasks: maxConcurrentTasks).stream
    }

    /// Results in order of completion, after the workers' cleanup has finished.
    func processFiles(
        _ files: [DiscoveredAudioFile],
        maxConcurrentTasks: Int = 3
    ) async -> [ProcessedFileResult] {
        var results: [ProcessedFileResult] = []
        let input = AsyncStream<DiscoveredAudioFile> { continuation in
            files.forEach { continuation.yield($0) }
            continuation.finish()
        }
        let processing = startProcessing(input, maxConcurrentTasks: maxConcurrentTasks)
        for await result in processing.stream {
            results.append(result)
        }
        await withTaskCancellationHandler {
            await processing.producer.value
        } onCancel: {
            processing.producer.cancel()
        }
        return results
    }

    /// Imports one file and throws its failure; a duplicate throws too.
    func processAudioFile(_ file: DiscoveredAudioFile) async throws -> PersistentIdentifier {
        let results = await processFiles([file], maxConcurrentTasks: 1)
        try Task.checkCancellation()
        guard let result = results.first else { throw CancellationError() }
        switch result.outcome {
        case let .imported(identifier):
            return identifier
        case .duplicate:
            throw ProcessedFileError(message: "Duplicate file already exists")
        case let .failed(error):
            throw error
        }
    }
}
