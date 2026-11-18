@testable import Fonic_HiFi
import Foundation
import SwiftData
import XCTest

@MainActor
final class LoudnessAnalysisCoordinatorTests: XCTestCase {
    func testRunsOnlyWhenEnabledAndActiveAndSkipsFailedTracksForTheSession() async throws {
        let container = try makeContainer()
        let store = LoudnessAnalysisStore(modelContainer: container, mutationPolicy: .normal)
        let playable = try insertTrack(
            url: makePCMTestAudioFile(duration: 1, testCase: self),
            into: container
        )
        let missing = try insertTrack(
            url: URL(fileURLWithPath: "/nonexistent/\(UUID().uuidString).caf"),
            into: container
        )
        let coordinator = LoudnessAnalysisCoordinator(store: store)

        coordinator.requestRun()
        XCTAssertFalse(coordinator.isRunning, "disabled and inactive")
        coordinator.setEnabled(true)
        XCTAssertFalse(coordinator.isRunning, "enabled but not in the foreground")
        coordinator.setActive(true)
        XCTAssertTrue(coordinator.isRunning)

        try await waitUntil(timeout: .seconds(15)) { !coordinator.isRunning }
        XCTAssertEqual(coordinator.analyzedCount, 1)
        let analyzed = await store.loudnessProfile(forTrack: playable.id)
        XCTAssertNotNil(analyzed)
        XCTAssertEqual(analyzed?.sourceFileSize, playable.fileSize)
        let unreadable = await store.loudnessProfile(forTrack: missing.id)
        XCTAssertNil(unreadable)

        // The unreadable file stays pending in the store but is not retried
        // this session, so the next run finds nothing to do.
        let pending = try await store.pendingCandidates(limit: 10)
        XCTAssertEqual(pending.map(\.trackID), [missing.id])
        coordinator.requestRun()
        try await waitUntil(timeout: .seconds(5)) { !coordinator.isRunning }
        XCTAssertEqual(coordinator.analyzedCount, 1)
    }

    func testRequestsDuringARunFoldIntoOneMorePassAndDisablingStops() async throws {
        let container = try makeContainer()
        let store = LoudnessAnalysisStore(modelContainer: container, mutationPolicy: .normal)
        for _ in 0 ..< 3 {
            _ = try insertTrack(url: makePCMTestAudioFile(duration: 1, testCase: self), into: container)
        }
        let coordinator = LoudnessAnalysisCoordinator(store: store)
        coordinator.setActive(true)
        coordinator.setEnabled(true)
        XCTAssertTrue(coordinator.isRunning)
        coordinator.requestRun()
        coordinator.requestRun()

        try await waitUntil(timeout: .seconds(20)) { !coordinator.isRunning }
        let analyzed = try await store.analyzedCount()
        XCTAssertEqual(analyzed, 3)
        XCTAssertEqual(coordinator.analyzedCount, 3)

        coordinator.setEnabled(false)
        coordinator.requestRun()
        XCTAssertFalse(coordinator.isRunning)
    }

    func testABatchOfUnreadableFilesAtTheFrontDoesNotStopAnalysis() async throws {
        let container = try makeContainer()
        let store = LoudnessAnalysisStore(modelContainer: container, mutationPolicy: .normal)
        for index in 0 ... LoudnessAnalysisCoordinator.batchSize {
            let unreadable = try insertTrack(
                url: URL(fileURLWithPath: "/nonexistent/\(UUID().uuidString).caf"),
                into: container
            )
            unreadable.dateAdded = Date(timeIntervalSince1970: 1_700_000_000 + Double(index))
        }
        let playable = try insertTrack(url: makePCMTestAudioFile(duration: 1, testCase: self), into: container)
        playable.dateAdded = Date(timeIntervalSince1970: 1_800_000_000)
        try container.mainContext.save()
        let coordinator = LoudnessAnalysisCoordinator(store: store)

        coordinator.setEnabled(true)
        coordinator.setActive(true)
        try await waitUntil(timeout: .seconds(20)) { !coordinator.isRunning }

        let analyzed = await store.loudnessProfile(forTrack: playable.id)
        XCTAssertNotNil(analyzed, "the playable track behind a full batch of failures is still analyzed")
        XCTAssertEqual(coordinator.analyzedCount, 1)
    }

    func testReadOnlyLibraryNeverRuns() async throws {
        let container = try makeContainer()
        let store = LoudnessAnalysisStore(modelContainer: container, mutationPolicy: .readOnly)
        _ = try insertTrack(url: makePCMTestAudioFile(duration: 1, testCase: self), into: container)
        let coordinator = LoudnessAnalysisCoordinator(store: store, allowsChanges: false)

        coordinator.setEnabled(true)
        coordinator.setActive(true)
        coordinator.requestRun()

        XCTAssertFalse(coordinator.isRunning)
        let analyzed = try await store.analyzedCount()
        XCTAssertEqual(analyzed, 0)
    }

    // MARK: - Helpers

    private func makeContainer() throws -> ModelContainer {
        let schema = Schema(versionedSchema: SchemaV5.self)
        let configuration = ModelConfiguration(isStoredInMemoryOnly: true)
        return try ModelContainer(for: schema, configurations: [configuration])
    }

    private func insertTrack(url: URL, into container: ModelContainer) throws -> Track {
        let attributes = try? FileManager.default.attributesOfItem(atPath: url.path)
        let track = Track(url: url, title: url.lastPathComponent, audioFormat: "CAF", duration: 1)
        track.fileSize = (attributes?[.size] as? Int64) ?? 0
        track.dateModified = (attributes?[.modificationDate] as? Date) ?? Date(timeIntervalSince1970: 1_700_000_000)
        container.mainContext.insert(track)
        try container.mainContext.save()
        return track
    }

    private func waitUntil(timeout: Duration, _ predicate: () -> Bool) async throws {
        let clock = ContinuousClock()
        let deadline = clock.now + timeout
        while !predicate(), clock.now < deadline {
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTAssertTrue(predicate(), "Condition not met before the deadline")
    }
}
