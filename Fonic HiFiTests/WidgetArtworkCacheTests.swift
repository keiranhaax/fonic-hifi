@testable import Fonic_HiFi
import Foundation
import UIKit
import XCTest

@MainActor
final class WidgetArtworkCacheTests: XCTestCase {
    /// P-WID-04: eviction follows display order, then pruning and format changes invalidate only stale thumbnails.
    func testCacheFollowsDisplayOrderAndInvalidatesLegacyThumbnails() async throws {
        let data = try makePatternImageData()
        let probe = makeCacheDirectory()
        let id = UUID()
        _ = try await WidgetArtworkCache(cacheDirectory: probe).storeArtworkData(data, forTrackId: id)
        let bytes = try XCTUnwrap(probe.appendingPathComponent("\(id.uuidString).jpg").resourceValues(forKeys: [.fileSizeKey]).fileSize)
        await forAll(cases: 12, { rng in
            let ids = (0 ..< Int.random(in: 2 ... 6, using: &rng)).map { _ in UUID.random(using: &rng) }
            return (ids, UUID.random(using: &rng))
        }) { input in
            let (ids, newest) = input
            let directory = self.makeCacheDirectory()
            let cap = Int64(bytes * ids.count + bytes / 2)
            let cache = WidgetArtworkCache(cacheDirectory: directory, maxCacheSize: cap)
            for key in ids.reversed() { _ = try await cache.storeArtworkData(data, forTrackId: key) }
            for key in ids { _ = await cache.existingArtworkKeys(for: [key]) }
            _ = try await cache.storeArtworkData(data, forTrackId: newest)
            let files = try FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: [.fileSizeKey])
            let size = try files.reduce(Int64(0)) { total, file in
                let length = try XCTUnwrap(file.resourceValues(forKeys: [.fileSizeKey]).fileSize)
                return total + Int64(length)
            }
            try require(size <= cap, "cache used \(size) bytes with a \(cap)-byte limit")
            let actual = await cache.cachedTrackIds()
            let expected = Set((ids + [newest]).suffix(actual.count))
            try require(!actual.isEmpty && actual.count <= ids.count && Set(actual) == expected, "incorrect cache eviction")
            await cache.removeArtwork(forTrackIds: [newest])
            let retained = await cache.cachedTrackIds()
            try require(Set(retained) == expected.subtracting([newest]), "prune removed unrelated artwork")
            try Data("legacy".utf8).write(to: directory.appendingPathComponent(".format"))
            let reopened = WidgetArtworkCache(cacheDirectory: directory, maxCacheSize: cap)
            let legacy = await reopened.cachedTrackIds()
            try require(legacy.isEmpty, "stale format survived")
            _ = try await reopened.storeArtworkData(data, forTrackId: newest)
            let regenerated = await reopened.cachedTrackIds()
            try require(regenerated == [newest], "cache did not regenerate")
        }
    }

    func testStoreAndLoadArtworkRoundTrip() async throws {
        let cache = makeCache()
        let trackId = UUID()
        let sourceData = try makeImageData(
            color: .systemBlue,
            size: CGSize(width: 1000, height: 1000)
        )

        let key = try await cache.storeArtworkData(sourceData, forTrackId: trackId)
        let cachedTrackIds = await cache.cachedTrackIds()
        let loadedData = try await cache.loadArtworkData(forKey: trackId.uuidString)

        XCTAssertEqual(key, trackId.uuidString)
        XCTAssertEqual(cachedTrackIds, [trackId])
        XCTAssertNotNil(loadedData.flatMap(UIImage.init(data:)))
    }

    func testStoredThumbnailsAreSizedForThreeTimesTheLargestCover() async throws {
        let cache = makeCache()
        let trackId = UUID()
        let sourceData = try makeImageData(
            color: .systemTeal,
            size: CGSize(width: 1400, height: 1000)
        )

        _ = try await cache.storeArtworkData(sourceData, forTrackId: trackId)
        let stored = try await cache.loadArtworkData(forKey: trackId.uuidString)

        let image = try XCTUnwrap(stored.flatMap(UIImage.init(data:)))
        let pixelSize = CGSize(width: image.size.width * image.scale, height: image.size.height * image.scale)
        XCTAssertEqual(max(pixelSize.width, pixelSize.height), 360, accuracy: 0.5)
    }

    func testThumbnailsFromAnEarlierFormatAreDiscardedWhenTheCacheOpens() async throws {
        let directory = makeCacheDirectory()
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let legacyId = UUID()
        let legacyData = try makeImageData(color: .brown, size: CGSize(width: 200, height: 200))
        // Earlier releases wrote 200-pixel files and no format marker.
        try legacyData.write(to: directory.appendingPathComponent("\(legacyId.uuidString).jpg"))

        let cache = WidgetArtworkCache(cacheDirectory: directory)
        let afterOpen = await cache.cachedTrackIds()
        XCTAssertTrue(afterOpen.isEmpty)

        let currentId = UUID()
        _ = try await cache.storeArtworkData(legacyData, forTrackId: currentId)
        let reopened = WidgetArtworkCache(cacheDirectory: directory)
        let afterReopen = await reopened.cachedTrackIds()
        XCTAssertEqual(afterReopen, [currentId], "Files in the current format survive a relaunch")
    }

    func testStoreArtworkDataRejectsInvalidImageData() async throws {
        let cache = makeCache()
        let key = try await cache.storeArtworkData(
            Data([0xDE, 0xAD, 0xBE, 0xEF]),
            forTrackId: UUID()
        )
        XCTAssertNil(key)
    }

    func testRemoveArtworkDeletesEntry() async throws {
        let cache = makeCache()
        let trackId = UUID()
        let sourceData = try makeImageData(
            color: .systemGreen,
            size: CGSize(width: 700, height: 700)
        )
        _ = try await cache.storeArtworkData(sourceData, forTrackId: trackId)

        let cachedBeforeRemoval = await cache.cachedTrackIds()
        await cache.removeArtwork(forTrackIds: [trackId])
        let cachedAfterRemoval = await cache.cachedTrackIds()
        let loadedAfterRemoval = try await cache.loadArtworkData(forKey: trackId.uuidString)

        XCTAssertEqual(cachedBeforeRemoval, [trackId])
        XCTAssertTrue(cachedAfterRemoval.isEmpty)
        XCTAssertNil(loadedAfterRemoval)
    }

    func testCachedTrackIdsListThumbnailsAndRemovalIsSelective() async throws {
        let cache = makeCache()
        let keepId = UUID()
        let removeId = UUID()
        let sourceData = try makeImageData(
            color: .systemOrange,
            size: CGSize(width: 600, height: 600)
        )

        _ = try await cache.storeArtworkData(sourceData, forTrackId: keepId)
        _ = try await cache.storeArtworkData(sourceData, forTrackId: removeId)
        let listed = await cache.cachedTrackIds()
        await cache.removeArtwork(forTrackIds: [removeId])

        let remaining = await cache.cachedTrackIds()
        XCTAssertEqual(Set(listed), [keepId, removeId])
        XCTAssertEqual(remaining, [keepId])
    }

    func testEvictionRemovesTheLeastRecentlyShownThumbnail() async throws {
        let sourceData = try makePatternImageData()
        let probeDirectory = makeCacheDirectory()
        let probeId = UUID()
        _ = try await WidgetArtworkCache(cacheDirectory: probeDirectory)
            .storeArtworkData(sourceData, forTrackId: probeId)
        let thumbnailSize = try XCTUnwrap(
            probeDirectory.appendingPathComponent("\(probeId.uuidString).jpg")
                .resourceValues(forKeys: [.fileSizeKey]).fileSize
        )

        // Room for two thumbnails: the third write evicts down to three quarters,
        // which removes exactly one.
        let cache = WidgetArtworkCache(
            cacheDirectory: makeCacheDirectory(),
            maxCacheSize: Int64(thumbnailSize) * 28 / 10
        )
        let shownAgain = UUID()
        let notShownSince = UUID()
        let newest = UUID()
        _ = try await cache.storeArtworkData(sourceData, forTrackId: shownAgain)
        _ = try await cache.storeArtworkData(sourceData, forTrackId: notShownSince)
        _ = await cache.existingArtworkKeys(for: [shownAgain])
        _ = try await cache.storeArtworkData(sourceData, forTrackId: newest)

        let remaining = await cache.cachedTrackIds()
        XCTAssertEqual(Set(remaining), [shownAgain, newest])
    }

    func testCacheFilesSurviveActorRelaunch() async throws {
        let directory = makeCacheDirectory()
        let trackId = UUID()
        let sourceData = try makeImageData(
            color: .cyan,
            size: CGSize(width: 500, height: 500)
        )

        let firstInstance = WidgetArtworkCache(cacheDirectory: directory)
        _ = try await firstInstance.storeArtworkData(sourceData, forTrackId: trackId)

        let relaunchedInstance = WidgetArtworkCache(cacheDirectory: directory)
        let cachedTrackIds = await relaunchedInstance.cachedTrackIds()
        let loaded = try await relaunchedInstance.loadArtworkData(forKey: trackId.uuidString)

        XCTAssertEqual(cachedTrackIds, [trackId])
        XCTAssertNotNil(loaded)
    }

    func testProcessingRunsOffMainThread() async throws {
        let sourceData = try makeImageData(
            color: .magenta,
            size: CGSize(width: 900, height: 900)
        )

        let result = try await WidgetArtworkProcessor.makeJPEGThumbnail(
            from: sourceData,
            maxPixelSize: 200,
            compressionQuality: 0.7
        )

        XCTAssertNotNil(result)
        XCTAssertFalse(result?.processedOnMainThread ?? true)
    }

    func testCancellationPropagatesThroughProcessing() async throws {
        let directory = makeCacheDirectory()
        let gate = ArtworkProcessingGate()
        let cache = WidgetArtworkCache(
            cacheDirectory: directory,
            processor: { data, _, _ in
                try await gate.process(data)
            }
        )

        let task = Task {
            try await cache.storeArtworkData(Data([0x01]), forTrackId: UUID())
        }

        try await gate.waitUntilStarted()
        task.cancel()
        await gate.release()

        do {
            _ = try await task.value
            XCTFail("Expected cancellation to propagate")
        } catch is CancellationError {
            // Expected.
        }
    }

    private func makeCache() -> WidgetArtworkCache {
        WidgetArtworkCache(cacheDirectory: makeCacheDirectory())
    }

    private func makeCacheDirectory() -> URL {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("WidgetArtworkCacheTests-\(UUID().uuidString)", isDirectory: true)
        addTeardownBlock {
            try? FileManager.default.removeItem(at: directory)
        }
        return directory
    }

    /// A blocky multi-color image whose thumbnail is several kilobytes, so the
    /// cache's small metadata file does not change eviction arithmetic.
    private func makePatternImageData() throws -> Data {
        let size = CGSize(width: 800, height: 800)
        let cells = 40
        let cell = size.width / CGFloat(cells)
        let image = UIGraphicsImageRenderer(size: size).image { context in
            for row in 0 ..< cells {
                for column in 0 ..< cells {
                    let seed = CGFloat((row * 7 + column * 13) % 17) / 17
                    UIColor(hue: seed, saturation: 0.8, brightness: 0.5 + seed / 2, alpha: 1).setFill()
                    context.fill(CGRect(x: CGFloat(column) * cell, y: CGFloat(row) * cell, width: cell, height: cell))
                }
            }
        }
        return try XCTUnwrap(image.pngData())
    }

    private func makeImageData(color: UIColor, size: CGSize) throws -> Data {
        let renderer = UIGraphicsImageRenderer(size: size)
        let image = renderer.image { context in
            color.setFill()
            context.fill(CGRect(origin: .zero, size: size))
        }
        return try XCTUnwrap(image.pngData())
    }
}

private actor ArtworkProcessingGate {
    private struct StartWaiter {
        let continuation: CheckedContinuation<Void, Error>
    }

    private var started = false
    private var startWaiters: [UUID: StartWaiter] = [:]
    private var releaseWaiters: [UUID: CheckedContinuation<Void, Error>] = [:]

    func process(_ data: Data) async throws -> WidgetArtworkProcessingResult? {
        started = true
        let waiters = Array(startWaiters.values)
        startWaiters.removeAll()
        waiters.forEach { $0.continuation.resume(returning: ()) }

        let waiterId = UUID()
        try await withArtworkGateTimeout("artwork processor release") {
            try await self.suspendForRelease(waiterId: waiterId)
        }
        try Task.checkCancellation()
        return WidgetArtworkProcessingResult(data: data, processedOnMainThread: false)
    }

    func waitUntilStarted() async throws {
        if started {
            return
        }

        let waiterId = UUID()
        try await withArtworkGateTimeout("artwork processor start") {
            try await self.suspendUntilStarted(waiterId: waiterId)
        }
    }

    func release() {
        let continuations = Array(releaseWaiters.values)
        releaseWaiters.removeAll()
        continuations.forEach { $0.resume(returning: ()) }
    }

    private func suspendUntilStarted(waiterId: UUID) async throws {
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
                if Task.isCancelled {
                    continuation.resume(throwing: CancellationError())
                } else if started {
                    continuation.resume(returning: ())
                } else {
                    startWaiters[waiterId] = StartWaiter(continuation: continuation)
                }
            }
        } onCancel: {
            Task { await self.cancelStartWaiter(waiterId) }
        }
    }

    private func suspendForRelease(waiterId: UUID) async throws {
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
                if Task.isCancelled {
                    continuation.resume(throwing: CancellationError())
                } else {
                    releaseWaiters[waiterId] = continuation
                }
            }
        } onCancel: {
            Task { await self.cancelReleaseWaiter(waiterId) }
        }
    }

    private func cancelStartWaiter(_ waiterId: UUID) {
        startWaiters.removeValue(forKey: waiterId)?.continuation.resume(
            throwing: CancellationError()
        )
    }

    private func cancelReleaseWaiter(_ waiterId: UUID) {
        releaseWaiters.removeValue(forKey: waiterId)?.resume(
            throwing: CancellationError()
        )
    }
}

private enum ArtworkGateError: Error, CustomStringConvertible {
    case timedOut(String)

    var description: String {
        switch self {
        case let .timedOut(operation):
            "Timed out waiting for \(operation)"
        }
    }
}

private func withArtworkGateTimeout<Value: Sendable>(
    _ operationDescription: String,
    timeout: Duration = .seconds(2),
    operation: @escaping @Sendable () async throws -> Value
) async throws -> Value {
    try await withThrowingTaskGroup(of: Value.self) { group in
        defer { group.cancelAll() }

        group.addTask {
            try await operation()
        }
        group.addTask {
            try await Task.sleep(for: timeout)
            throw ArtworkGateError.timedOut(operationDescription)
        }

        guard let value = try await group.next() else {
            throw ArtworkGateError.timedOut(operationDescription)
        }
        return value
    }
}
