@testable import Fonic_HiFi
import SwiftData
import XCTest

@MainActor
final class LibraryStatisticsCacheTests: XCTestCase {
    private func makeInMemoryContainer() throws -> ModelContainer {
        let schema = Schema(versionedSchema: SchemaV3.self)
        let configuration = ModelConfiguration(
            schema: schema,
            isStoredInMemoryOnly: true,
            allowsSave: true,
            cloudKitDatabase: .none
        )
        return try ModelContainer(for: schema, configurations: [configuration])
    }

    private func seedTracks(_ count: Int, dataManager: DataManager) throws {
        for index in 0 ..< count {
            let track = Track(
                url: URL(fileURLWithPath: "/tmp/cache-track-\(index).flac"),
                title: "Track-\(index)",
                artist: "Artist-\(index)",
                album: "Album-\(index % 3)",
                audioFormat: "FLAC",
                duration: 200,
                sampleRate: 48_000,
                bitDepth: 24,
                channels: 2,
                isLossless: true
            )

            track.fileSize = 4_000_000
            dataManager.mainContext.insert(track)
        }

        try dataManager.mainContext.save()
    }

    func testDataManagerCacheAvoidsRecomputation() async throws {
        let container = try makeInMemoryContainer()
        let dataManager = DataManager(container: container, isFallback: false)
        let repository = try XCTUnwrap(dataManager.makeLibraryRepository() as? SwiftDataLibraryRepository)
        await repository.updateStatisticsCacheTTL(5)
        try seedTracks(5, dataManager: dataManager)

        _ = try await dataManager.getLibraryStatistics()
        let firstCount = await repository.statisticsComputationCount
        XCTAssertEqual(firstCount, 1)

        _ = try await dataManager.getLibraryStatistics()
        let secondCount = await repository.statisticsComputationCount
        XCTAssertEqual(secondCount, 1)
    }

    func testDataManagerCacheExpiresAfterTTL() async throws {
        let container = try makeInMemoryContainer()
        let dataManager = DataManager(container: container, isFallback: false)
        let repository = try XCTUnwrap(dataManager.makeLibraryRepository() as? SwiftDataLibraryRepository)
        await repository.updateStatisticsCacheTTL(0.05)
        try seedTracks(2, dataManager: dataManager)

        _ = try await dataManager.getLibraryStatistics()
        let firstCount = await repository.statisticsComputationCount
        XCTAssertEqual(firstCount, 1)

        try await Task.sleep(nanoseconds: 100_000_000)

        _ = try await dataManager.getLibraryStatistics()
        let secondCount = await repository.statisticsComputationCount
        XCTAssertEqual(secondCount, 2)
    }

    func testRepositoryCacheAvoidsRecomputation() async throws {
        let container = try makeInMemoryContainer()
        let dataManager = DataManager(container: container, isFallback: false)
        try seedTracks(3, dataManager: dataManager)

        let repository = SwiftDataLibraryRepository(container: container)
        await repository.updateStatisticsCacheTTL(5)

        _ = try await repository.libraryStatistics()
        let firstCount = await repository.statisticsComputationCount
        XCTAssertEqual(firstCount, 1)

        _ = try await repository.libraryStatistics()
        let secondCount = await repository.statisticsComputationCount
        XCTAssertEqual(secondCount, 1)
    }

    func testManagerAndRepositoryShareStatisticsAndInvalidateBeforeNextRead() async throws {
        let manager = DataManager(container: try makeInMemoryContainer(), isFallback: false)
        let repository = try XCTUnwrap(manager.makeLibraryRepository() as? SwiftDataLibraryRepository)
        try seedTracks(3, dataManager: manager)
        let first = try await manager.getLibraryStatistics()
        let shared = try await repository.libraryStatistics()
        XCTAssertEqual(first.trackCount, shared.trackCount)
        let count = await repository.statisticsComputationCount
        XCTAssertEqual(count, 1)
        try seedTracks(1, dataManager: manager)
        manager.invalidateLibrary()
        let refreshed = try await repository.libraryStatistics()
        XCTAssertEqual(refreshed.trackCount, 4)
        let refreshedCount = await repository.statisticsComputationCount
        XCTAssertEqual(refreshedCount, 2)
    }

    func testGenreCacheRefreshesAfterLibraryChanges() async throws {
        let manager = DataManager(container: try makeInMemoryContainer(), isFallback: false)
        try seedTracks(2, dataManager: manager)
        let tracks = try manager.mainContext.fetch(FetchDescriptor<Track>())
        tracks[0].genre = "Jazz"
        tracks[1].genre = "Jazz"
        try manager.mainContext.save()
        let first = try await manager.getUniqueGenres()
        XCTAssertEqual(first, ["Jazz"])
        tracks[1].genre = "Rock"
        try manager.mainContext.save()
        let cached = try await manager.getUniqueGenres()
        XCTAssertEqual(cached, first)
        manager.invalidateLibrary()
        let refreshed = try await manager.getUniqueGenres()
        XCTAssertEqual(refreshed, ["Jazz", "Rock"])
    }

    func testCancelledGenreReadDoesNotPopulateCache() async throws {
        let manager = DataManager(container: try makeInMemoryContainer(), isFallback: false)
        try seedTracks(1, dataManager: manager)
        let task = Task {
            withUnsafeCurrentTask { $0?.cancel() }
            return try await manager.getUniqueGenres()
        }
        do {
            _ = try await task.value
            XCTFail("Cancellation must propagate")
        } catch is CancellationError {
            // A cancelled read must not cache the original empty genre list.
        }
        let track = try XCTUnwrap(manager.mainContext.fetch(FetchDescriptor<Track>()).first)
        track.genre = "Ambient"
        try manager.mainContext.save()
        let genres = try await manager.getUniqueGenres()
        XCTAssertEqual(genres, ["Ambient"])
    }
}
