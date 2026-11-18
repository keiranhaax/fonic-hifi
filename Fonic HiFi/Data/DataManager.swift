//
//  DataManager.swift
//  Fonic HiFi
//
//  Created by Claude on 5/28/25.
//

import Combine
import Foundation
import OSLog
import SwiftData

/// Controls whether persistence authorities may save user-visible changes.
public enum DataMutationPolicy: Equatable, Sendable {
    case normal
    case readOnly
}

/// Typed failure returned when a recovery-mode authority cannot save changes.
public enum DataMutationError: Equatable, LocalizedError, Sendable {
    case readOnly

    public var errorDescription: String? {
        switch self {
        case .readOnly:
            "Changes cannot be saved while Fonic HiFi is in read-only recovery mode."
        }
    }
}

/// Centralized data management for the Fonic HiFi app
@MainActor
public final class DataManager: ObservableObject {
    // MARK: - Properties

    public let isFallback: Bool

    /// Immutable policy shared by all persistence and import authorities.
    public let mutationPolicy: DataMutationPolicy

    /// The SwiftData model container
    public let container: ModelContainer

    /// The main model context for UI operations
    public let mainContext: ModelContext

    /// Background context for import operations
    public let backgroundContext: ModelContext

    /// Track data actor for concurrency-safe operations
    public let trackDataActor: TrackDataActor

    /// Recent searches actor for managing search history
    public let recentSearchesActor: RecentSearchesActor

    /// Metadata extraction service
    public let metadataExtractor: MetadataExtractionService

    lazy var metadataEnrichmentService = MetadataEnrichmentService(
        dataActor: trackDataActor,
        allowsChanges: mutationPolicy == .normal,
        didChangeLibrary: { [weak self] in self?.invalidateLibrary() }
    )

    /// On-device loudness analyses: the store owns every write, and the
    /// coordinator runs the analysis in the foreground when the user turns
    /// it on.
    public private(set) lazy var loudnessAnalysisStore = LoudnessAnalysisStore(
        modelContainer: container,
        mutationPolicy: mutationPolicy
    )

    lazy var loudnessAnalysisCoordinator = LoudnessAnalysisCoordinator(
        store: loudnessAnalysisStore,
        allowsChanges: mutationPolicy == .normal
    )

    /// Library import service
    public private(set) lazy var importService: LibraryImportService = {
        LibraryImportService(
            trackDataActor: trackDataActor,
            metadataExtractor: metadataExtractor,
            mutationPolicy: mutationPolicy,
            statisticsInvalidator: { [weak self] in
                self?.invalidateLibrary()
            }
        )
    }()

    private var libraryRepositoryCache: SwiftDataLibraryRepository?
    var genreCache: (revision: UInt64, values: [String])?

    /// Recovery state surfaced to the UI when operating in limited mode
    @Published public private(set) var importRecoveryState: ImportRecoveryState?

    /// Monotonic signal for repository-backed consumers to refresh after writes.
    @Published public private(set) var libraryRevision: UInt64 = 0

    /// Logger for data operations
    let logger = Log.logger(.dataManager)
    static let initLogger = Log.logger(.dataManagerInit)

    // MARK: - Initialization

    init(
        container: ModelContainer,
        isFallback: Bool,
        importRecoveryState: ImportRecoveryState? = nil,
        mutationPolicy: DataMutationPolicy = .normal,
    ) {
        self.container = container
        mainContext = container.mainContext
        backgroundContext = ModelContext(container)
        self.isFallback = isFallback
        self.mutationPolicy = mutationPolicy
        self.importRecoveryState = importRecoveryState

        mainContext.autosaveEnabled = true
        backgroundContext.autosaveEnabled = false

        let formatDetectionService = AudioFormatDetectionManager()
        metadataExtractor = MetadataExtractionService(formatDetectionService: formatDetectionService)
        trackDataActor = TrackDataActor(modelContainer: container, mutationPolicy: mutationPolicy)
        recentSearchesActor = RecentSearchesActor(modelContainer: container, mutationPolicy: mutationPolicy)
        logger.info("DataManager initialized\(isFallback ? " in fallback mode" : "", privacy: .public) successfully")
    }
}

// MARK: - Library Repository Factory

extension DataManager: LibraryRepositoryFactory {
    public func makeLibraryRepository() -> LibraryRepository {
        swiftDataLibraryRepository
    }

    /// The concrete repository, for queries the `LibraryRepository` protocol
    /// does not declare.
    var swiftDataLibraryRepository: SwiftDataLibraryRepository {
        if let libraryRepositoryCache {
            return libraryRepositoryCache
        }

        let repository = SwiftDataLibraryRepository(container: container)
        libraryRepositoryCache = repository
        return repository
    }

    func invalidateLibraryStatisticsCache() {
        libraryRepositoryCache?.invalidateLibraryStatisticsCache()
    }

    func invalidateLibrary() {
        genreCache = nil
        invalidateLibraryStatisticsCache()
        libraryRevision &+= 1
    }
}

/// Data manager errors
public enum DataManagerError: LocalizedError {
    case initializationFailed(Error)
    case modelValidationFailed(String, Error)
    case fetchFailed(Error)
    case searchFailed(Error)
    case cleanupFailed(Error)
    case emergencyFallbackFailed(Error)

    public var errorDescription: String? {
        switch self {
        case let .initializationFailed(error):
            "Failed to initialize data manager: \(error.localizedDescription)"
        case let .modelValidationFailed(modelName, error):
            "Model '\(modelName)' validation failed: \(error.localizedDescription)"
        case let .fetchFailed(error):
            "Failed to fetch data: \(error.localizedDescription)"
        case let .searchFailed(error):
            "Search operation failed: \(error.localizedDescription)"
        case let .cleanupFailed(error):
            "Cleanup operation failed: \(error.localizedDescription)"
        case let .emergencyFallbackFailed(error):
            "Emergency fallback initialization failed: \(error.localizedDescription)"
        }
    }
}
