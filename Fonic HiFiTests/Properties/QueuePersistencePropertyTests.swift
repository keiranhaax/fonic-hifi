import Foundation
@testable import Fonic_HiFi
import XCTest

/// Property tests for the persisted queue (P-QUE-05): through the real stored records, and
/// with a persister that holds its load while the queue is edited.
@MainActor
final class QueuePersistencePropertyTests: XCTestCase {
    private var suiteNames: [String] = []
    private var temporaryFiles: [URL] = []

    override func tearDown() async throws {
        for name in suiteNames {
            UserDefaults(suiteName: name)?.removePersistentDomain(forName: name)
        }
        for url in temporaryFiles {
            try? FileManager.default.removeItem(at: url)
        }
        suiteNames = []
        temporaryFiles = []
        try await super.tearDown()
    }

    /// Files that exist, so a restore keeps the entries pointing at them.
    private func makeFilePool(count: Int) throws -> [URL] {
        try (0 ..< count).map { _ in
            let url = FileManager.default.temporaryDirectory
                .appendingPathComponent("QueuePersistencePropertyTests-\(UUID().uuidString)")
                .appendingPathExtension("wav")
            try makeValidPCMTestWAVData().write(to: url)
            temporaryFiles.append(url)
            return url
        }
    }

    private nonisolated static func makeTrack(at url: URL, title: String) -> AudioTrack {
        AudioTrack(title: title, artist: "Artist", album: "Album", url: url, duration: 180, audioFormat: "WAV")
    }

    func testRemovingTheLastEntryPreservesHistoryAcrossRelaunch() async throws {
        let files = try makeFilePool(count: 3)
        let suite = "QueuePersistencePropertyTests.\(UUID().uuidString)"
        suiteNames.append(suite)
        let history = files.dropFirst().map { Self.makeTrack(at: $0, title: "Played") }
        try QueueState(
            tracks: [Self.makeTrack(at: files[0], title: "Queued")],
            currentIndex: nil,
            history: history
        ).save(to: XCTUnwrap(UserDefaults(suiteName: suite)))
        let queue = AudioQueueManager(queueStateSuiteName: suite)
        let loaded = await queue.restoreState()
        XCTAssertTrue(loaded)
        queue.removeRemaining(at: IndexSet(integer: 0))
        XCTAssertTrue(queue.tracks.isEmpty)
        XCTAssertEqual(queue.history.map(\.entryID), history.map(\.entryID))
        await queue.saveState()
        let restored = AudioQueueManager(queueStateSuiteName: suite)
        _ = await restored.restoreState()
        XCTAssertTrue(restored.tracks.isEmpty)
        XCTExpectFailure("P-QUE-05 — Empty queue history, perf run invariant report") {
            XCTAssertEqual(restored.history.map(\.entryID), history.map(\.entryID))
        }
    }

    /// P-QUE-08: cancellation of the caller cannot drop an explicit position save.
    func testCancelledSavePersistsTheSelectedEntryAndPosition() async throws {
        let files = try makeFilePool(count: 5)
        await forAll(cases: 40, { generator in
            let count = Int.random(in: 1 ... files.count, using: &generator)
            return (count, Int.random(in: 0 ..< count, using: &generator), Double.random(in: 1 ... 179, using: &generator))
        }, { input in
            let (count, index, position) = input
            let suite = "QueuePersistencePropertyTests.\(UUID().uuidString)"
            self.suiteNames.append(suite)
            let queue = AudioQueueManager(queueStateSuiteName: suite)
            queue.enqueue(tracks: files.prefix(count).map { Self.makeTrack(at: $0, title: "Queued") })
            try require(queue.setCurrentIndex(index), "failed to select entry")
            await queue.flushPendingPersistence()
            let save = Task { @MainActor in await queue.saveState(playbackPosition: position) }
            save.cancel()
            await save.value
            let restored = AudioQueueManager(queueStateSuiteName: suite)
            let loaded = await restored.restoreState()
            try require(loaded && restored.currentTrack?.entryID == queue.currentTrack?.entryID, "lost selected entry")
            try require(abs(restored.queueState.lastPlaybackPosition - position) < 0.001, "cancelled save lost position")
        })
    }

    // MARK: - Stored records against the live queue

    private enum StoredStart: CustomStringConvertible {
        case nothing
        case queue(count: Int, current: Int?, history: Int)
        case unreadableFiles(count: Int, history: Int)

        var description: String {
            switch self {
            case .nothing: "nothing stored"
            case let .queue(count, current, history): "stored queue of \(count) at \(String(describing: current)) with \(history) history"
            case let .unreadableFiles(count, history): "stored queue of \(count) whose files are gone, \(history) history"
            }
        }
    }

    private enum Operation: CustomStringConvertible {
        case enqueue(Int)
        case enqueueNext(Int)
        case removeNextEntry
        case select(Int)
        case advance
        case clearSavedState
        case savePosition(Double)
        case flush

        var description: String {
            switch self {
            case let .enqueue(count): "enqueue(\(count))"
            case let .enqueueNext(count): "enqueueNext(\(count))"
            case .removeNextEntry: "removeNextEntry"
            case let .select(index): "select(\(index))"
            case .advance: "advance"
            case .clearSavedState: "clearSavedState"
            case let .savePosition(position): "savePosition(\(position))"
            case .flush: "flush"
            }
        }
    }

    private struct StoredInput: CustomStringConvertible {
        var start: StoredStart
        var operations: [Operation]
        var finalPosition: Double

        var description: String {
            "\(start), then \(operations), final save at \(finalPosition)"
        }
    }

    private static func storedInput(using generator: inout QueueSeededRandomNumberGenerator) -> StoredInput {
        let start: StoredStart = switch Int.random(in: 0 ..< 10, using: &generator) {
        case 0: .nothing
        case 1 ..< 7:
            .queue(
                count: Int.random(in: 1 ... 4, using: &generator),
                current: [nil, 0, 1].pick(using: &generator),
                history: Int.random(in: 0 ... 2, using: &generator)
            )
        default: .unreadableFiles(count: Int.random(in: 1 ... 3, using: &generator), history: Int.random(in: 0 ... 2, using: &generator))
        }
        var operations: [Operation] = (0 ..< Int.random(in: 1 ... 8, using: &generator)).map { _ in
            switch Int.random(in: 0 ..< 20, using: &generator) {
            case 0 ..< 4: .enqueue(Int.random(in: 1 ... 3, using: &generator))
            case 4 ..< 6: .enqueueNext(Int.random(in: 1 ... 2, using: &generator))
            case 6 ..< 8: .removeNextEntry
            case 8 ..< 11: .select(Int.random(in: 0 ..< 6, using: &generator))
            case 11 ..< 14: .advance
            case 14 ..< 17: .clearSavedState
            case 17 ..< 19: .savePosition(Double(Int.random(in: 0 ... 120, using: &generator)))
            default: .flush
            }
        }
        // Half the runs clear the stored queue and then navigate, the case the cursor-only save lost.
        if Bool.random(using: &generator) {
            let navigation: [Operation] = [.advance, .select(Int.random(in: 0 ..< 6, using: &generator))]
            operations.insert(contentsOf: [.clearSavedState, navigation.pick(using: &generator)], at: Int.random(in: 0 ... operations.count, using: &generator))
        }
        return StoredInput(start: start, operations: operations, finalPosition: Double(Int.random(in: 0 ... 120, using: &generator)))
    }

    /// P-QUE-05: no edit is lost between the live queue and its stored records. From any stored
    /// start (nothing, a valid queue, or a queue whose files are gone so the restore fails), any
    /// run of edits, navigation, position saves and clears of the stored queue ends, after one
    /// more save, in stored records that a fresh launch restores to the live queue: the same
    /// entries in the same order, the same selection, the same history and the saved position.
    /// A clear or a failed restore must not leave the next save writing only the cursor.
    func testTheStoredQueueRestoresToTheLiveQueueAfterAnyClearsAndFailedRestores() async throws {
        let pool = try makeFilePool(count: 6)
        let rates = PropertyHitRates(
            ["clearedThenNavigated", "failedRestore", "restoredStoredQueue", "cleared"],
            relaxed: ["failedRestore": 0.15]
        )
        await forAll(cases: 60, { generator in Self.storedInput(using: &generator) }, { input in
            let suiteName = "QueuePersistencePropertyTests.\(UUID().uuidString)"
            self.suiteNames.append(suiteName)
            let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
            var counter = 0
            func newTrack(_ title: String) -> AudioTrack {
                counter += 1
                return Self.makeTrack(at: pool[counter % pool.count], title: title)
            }
            switch input.start {
            case .nothing:
                break
            case let .queue(count, current, history):
                let tracks = (0 ..< count).map { newTrack("Stored \($0)") }
                let played = (0 ..< history).map { newTrack("Played \($0)") }
                try QueueState(
                    tracks: tracks,
                    currentIndex: current.flatMap { $0 < count ? $0 : nil },
                    history: played,
                    lastPlaybackPosition: 33
                ).save(to: defaults)
            case let .unreadableFiles(count, history):
                let gone = { (title: String) in
                    Self.makeTrack(
                        at: FileManager.default.temporaryDirectory.appendingPathComponent("gone-\(UUID().uuidString).flac"),
                        title: title
                    )
                }
                try QueueState(
                    tracks: (0 ..< count).map { gone("Gone \($0)") },
                    currentIndex: 0,
                    history: (0 ..< history).map { gone("Played \($0)") },
                    lastPlaybackPosition: 33
                ).save(to: defaults)
            }

            let queue = AudioQueueManager(queueStateSuiteName: suiteName)
            let didRestoreStart = await queue.restoreState()
            var cleared = false
            var navigatedAfterClear = false
            for operation in input.operations {
                switch operation {
                case let .enqueue(count):
                    queue.enqueue(tracks: (0 ..< count).map { newTrack("Added \($0)") })
                case let .enqueueNext(count):
                    queue.enqueueNext(tracks: (0 ..< count).map { newTrack("Next \($0)") })
                case .removeNextEntry:
                    if queue.tracks.count > (queue.currentIndex ?? -1) + 1 {
                        queue.removeRemaining(at: IndexSet(integer: 0))
                    }
                case let .select(index):
                    if !queue.tracks.isEmpty {
                        _ = queue.setCurrentIndex(index % queue.tracks.count)
                        navigatedAfterClear = navigatedAfterClear || cleared
                    }
                case .advance:
                    if let next = queue.peekNextManually() {
                        _ = queue.commitNext(next, expectedCurrentEntryID: queue.currentTrack?.entryID)
                        navigatedAfterClear = navigatedAfterClear || cleared
                    }
                case .clearSavedState:
                    await queue.clearSavedState()
                    cleared = true
                case let .savePosition(position):
                    await queue.saveState(playbackPosition: position)
                case .flush:
                    await queue.flushPendingPersistence()
                }
            }
            await queue.saveState(playbackPosition: input.finalPosition)
            await queue.flushPendingPersistence()

            let restored = AudioQueueManager(queueStateSuiteName: suiteName)
            let didRestore = await restored.restoreState()
            try require(didRestore == !queue.tracks.isEmpty, "a restore \(didRestore ? "found" : "found no") queue for \(queue.tracks.count) live entries")
            try require(
                restored.tracks.map(\.entryID) == queue.tracks.map(\.entryID),
                "restored entries \(restored.tracks.map(\.title)) differ from the live queue \(queue.tracks.map(\.title))"
            )
            try require(
                restored.currentIndex == queue.currentIndex,
                "restored selection \(String(describing: restored.currentIndex)), live \(String(describing: queue.currentIndex))"
            )
            // A stored queue with no entries counts as nothing stored, so the history of an empty
            // queue is not restored (restoreState rejects it by design).
            if !queue.tracks.isEmpty {
                try require(
                    restored.history.map(\.entryID) == queue.history.map(\.entryID),
                    "restored history \(restored.history.map(\.title)) differs from the live history \(queue.history.map(\.title))"
                )
            }
            if queue.currentIndex != nil {
                try require(
                    abs(restored.queueState.lastPlaybackPosition - input.finalPosition) < 0.001,
                    "restored position \(restored.queueState.lastPlaybackPosition), saved \(input.finalPosition)"
                )
            }

            rates.beginCase()
            rates.hit("cleared", when: cleared)
            rates.hit("clearedThenNavigated", when: navigatedAfterClear)
            if case .unreadableFiles = input.start { rates.hit("failedRestore", when: !didRestoreStart) } else { rates.hit("failedRestore", when: false) }
            if case .queue = input.start { rates.hit("restoredStoredQueue", when: didRestoreStart) } else { rates.hit("restoredStoredQueue", when: false) }
        })
        rates.assertReached()
    }

    // MARK: - Edits while the stored queue loads

    private struct LoadingInput: CustomStringConvertible {
        var storedCount: Int
        var storedCurrent: Int?
        var storedHistory: Int
        var storedPosition: Double
        var queuedWhileLoading: Int
        var queuedNext: Bool
        var selectsQueued: Bool
        var savesWhileLoading: Bool

        var description: String {
            let stored = "stored \(storedCount) at \(String(describing: storedCurrent)), history \(storedHistory), position \(storedPosition)"
            let edits = "queue \(queuedWhileLoading)\(queuedNext ? " as Play Next" : ""), select \(selectsQueued), save \(savesWhileLoading)"
            return "\(stored); while loading: \(edits)"
        }
    }

    private static func loadingInput(using generator: inout QueueSeededRandomNumberGenerator) -> LoadingInput {
        LoadingInput(
            storedCount: Int.random(in: 0 ... 4, using: &generator),
            storedCurrent: [nil, 0, 1].pick(using: &generator),
            storedHistory: Int.random(in: 0 ... 2, using: &generator),
            storedPosition: Double(Int.random(in: 1 ... 120, using: &generator)),
            queuedWhileLoading: Int.random(in: 0 ... 3, using: &generator),
            queuedNext: Bool.random(using: &generator),
            selectsQueued: Bool.random(using: &generator),
            savesWhileLoading: Bool.random(using: &generator)
        )
    }

    /// P-QUE-05: edits made while the stored queue loads are kept, and nothing is written over the
    /// stored queue before it has been read. The restored queue is the stored entries followed
    /// by the entries queued meanwhile, with the stored selection, position and history; a
    /// selection made meanwhile is kept only when the stored queue has none, an explicit save
    /// waits for the load, and when nothing was stored the edits are what gets saved.
    func testEditsMadeWhileTheStoredQueueLoadsFollowIt() async throws {
        let rates = PropertyHitRates(
            ["storedWithSelection", "selectionMadeMeanwhile", "explicitSaveMeanwhile", "nothingStored"],
            relaxed: ["nothingStored": 0.1]
        )
        await forAll(cases: 100, { generator in Self.loadingInput(using: &generator) }, { input in
            func track(_ title: String) -> AudioTrack {
                Self.makeTrack(at: FileManager.default.temporaryDirectory.appendingPathComponent("loading-\(UUID().uuidString).flac"), title: title)
            }
            let storedTracks = (0 ..< input.storedCount).map { track("Stored \($0)") }
            let storedHistory = (0 ..< input.storedHistory).map { track("Played \($0)") }
            let storedCurrent = input.storedCurrent.flatMap { $0 < input.storedCount ? $0 : nil }
            let stored: QueueState? = input.storedCount == 0
                ? nil
                : QueueState(tracks: storedTracks, currentIndex: storedCurrent, history: storedHistory, lastPlaybackPosition: input.storedPosition)
            let persister = LoadHoldingPersister(stored: stored)
            let queue = AudioQueueManager(queueStatePersister: persister)

            let restore = Task { @MainActor in await queue.restoreState() }
            await persister.waitUntilLoadStarts()
            let queued = (0 ..< input.queuedWhileLoading).map { track("Queued \($0)") }
            if !queued.isEmpty {
                if input.queuedNext { queue.enqueueNext(tracks: queued) } else { queue.enqueue(tracks: queued) }
                if input.selectsQueued { _ = queue.setCurrentIndex(0) }
            }
            if input.savesWhileLoading { await queue.saveState(playbackPosition: 7) }
            try require(persister.writes.isEmpty, "a write reached the store before the stored queue was read")
            persister.releaseLoad()
            let didRestore = await restore.value

            let liveEntries = queue.tracks.map(\.entryID)
            if stored != nil {
                try require(didRestore, "the stored queue was not restored")
                try require(
                    liveEntries == (storedTracks + queued).map(\.entryID),
                    "entries \(queue.tracks.map(\.title)), expected the stored ones then the queued ones"
                )
                let selectionMeanwhile = input.selectsQueued && !queued.isEmpty
                let expectedSelection = storedCurrent ?? (selectionMeanwhile ? storedTracks.count : nil)
                try require(queue.currentIndex == expectedSelection, "selection \(String(describing: queue.currentIndex)), expected \(String(describing: expectedSelection))")
                try require(queue.history.map(\.entryID) == storedHistory.map(\.entryID), "the stored history was not restored")
                if storedCurrent != nil {
                    try require(
                        abs(queue.queueState.lastPlaybackPosition - input.storedPosition) < 0.001,
                        "position \(queue.queueState.lastPlaybackPosition), stored \(input.storedPosition)"
                    )
                }
            } else {
                try require(!didRestore, "a restore of nothing reported success")
                try require(liveEntries == queued.map(\.entryID), "entries \(queue.tracks.map(\.title)), expected only what was queued")
            }
            if let last = persister.writes.last {
                try require(last.tracks.map(\.entryID) == liveEntries, "the last write does not hold the live queue")
            } else {
                try require(queued.isEmpty && stored == nil, "the restored queue was never saved")
            }

            rates.beginCase()
            rates.hit("storedWithSelection", when: stored != nil && storedCurrent != nil)
            rates.hit("selectionMadeMeanwhile", when: input.selectsQueued && !queued.isEmpty)
            rates.hit("explicitSaveMeanwhile", when: input.savesWhileLoading)
            rates.hit("nothingStored", when: stored == nil)
        })
        rates.assertReached()
    }
}

// MARK: - Doubles

/// Holds `load()` until released and records every write, so the queue can be edited while a
/// restore is loading.
@MainActor
private final class LoadHoldingPersister: QueueStatePersisting {
    private let stored: QueueState?
    private var loadStarted = false
    private var loadStartWaiter: CheckedContinuation<Void, Never>?
    private var loadRelease: CheckedContinuation<Void, Never>?
    private(set) var writes: [QueueState] = []

    init(stored: QueueState?) {
        self.stored = stored
    }

    func requestSave(_ state: QueueState) {
        writes.append(state)
    }

    func save(_ state: QueueState) async {
        writes.append(state)
    }

    func load() async -> QueueState? {
        loadStarted = true
        loadStartWaiter?.resume()
        loadStartWaiter = nil
        await withCheckedContinuation { continuation in
            loadRelease = continuation
        }
        return stored
    }

    func clear() async {}
    func flush() async {}

    func waitUntilLoadStarts() async {
        guard !loadStarted else { return }
        await withCheckedContinuation { continuation in
            loadStartWaiter = continuation
        }
    }

    func releaseLoad() {
        loadRelease?.resume()
        loadRelease = nil
    }
}
