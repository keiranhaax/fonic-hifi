@testable import Fonic_HiFi
import Foundation
import XCTest

/// The queue is stored as a body record (entries, canonical order, modes),
/// a history record, and a small cursor record. Saves write what changed
/// and never check files; restore checks them.
@MainActor
final class QueuePersistenceTests: XCTestCase {
    private var suiteName = ""
    private var defaults = UserDefaults.standard
    private var temporaryFiles: [URL] = []

    override func setUpWithError() throws {
        try super.setUpWithError()
        suiteName = "QueuePersistenceTests.\(UUID().uuidString)"
        defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
    }

    override func tearDown() {
        defaults.removePersistentDomain(forName: suiteName)
        for url in temporaryFiles {
            try? FileManager.default.removeItem(at: url)
        }
        temporaryFiles = []
        super.tearDown()
    }

    func testExplicitSaveCompletesWhenItsCallerIsCancelled() async throws {
        let queue = AudioQueueManager(queueStateSuiteName: suiteName)
        queue.enqueue(tracks: [try makeStoredTrack(title: "Paused")])
        XCTAssertTrue(queue.setCurrentIndex(0))
        await queue.flushPendingPersistence()

        // Both run on the main actor, so the save starts already cancelled.
        let save = Task { @MainActor in
            await queue.saveState(playbackPosition: 42)
        }
        save.cancel()
        await save.value

        let restored = AudioQueueManager(queueStateSuiteName: suiteName)
        let didRestore = await restored.restoreState()
        XCTAssertTrue(didRestore)
        XCTAssertEqual(restored.queueState.lastPlaybackPosition, 42, accuracy: 0.001)
    }

    func testNavigationAndPositionSavesWriteOnlyTheSmallRecords() async {
        let persister = PartsRecordingPersister()
        let queue = AudioQueueManager(queueStatePersister: persister)
        let tracks = ["A", "B", "C"].map { makeTrack(title: $0) }

        queue.enqueue(tracks: tracks)
        XCTAssertEqual(persister.takeParts(), [[.body, .cursor]])

        XCTAssertTrue(queue.setCurrentIndex(0))
        XCTAssertEqual(persister.takeParts(), [[.cursor]])

        XCTAssertTrue(queue.commitNext(queue.tracks[1], expectedCurrentEntryID: queue.tracks[0].entryID))
        XCTAssertEqual(persister.takeParts(), [[.cursor, .history]])

        await queue.saveState(playbackPosition: 12)
        XCTAssertEqual(persister.takeParts(), [[.cursor]])

        queue.repeatMode = .all
        XCTAssertEqual(persister.takeParts(), [[.body, .cursor]])

        queue.setFavorite(true, forTrackID: tracks[0].id)
        XCTAssertEqual(persister.takeParts(), [.all])
    }

    func testSaveKeepsEntriesWhoseFileIsMissingAndRestoreDropsThem() async throws {
        let present = try makeStoredTrack(title: "Present")
        let missing = makeTrack(title: "Missing")
        let queue = AudioQueueManager(queueStateSuiteName: suiteName)
        queue.enqueue(tracks: [present, missing])
        XCTAssertTrue(queue.setCurrentIndex(0))

        await queue.saveState()

        let stored = try XCTUnwrap(QueueState.load(from: defaults))
        XCTAssertEqual(stored.tracks.map(\.id), [present.id, missing.id])

        let restored = AudioQueueManager(queueStateSuiteName: suiteName)
        let didRestore = await restored.restoreState()
        XCTAssertTrue(didRestore)
        XCTAssertEqual(restored.tracks.map(\.id), [present.id])
        XCTAssertEqual(restored.currentTrack?.id, present.id)
    }

    func testCanonicalOrderIsStoredOnceAsIndicesWhileShuffled() async throws {
        let tracks = try ["A", "B", "C", "D"].map { try makeStoredTrack(title: $0) }
        let queue = AudioQueueManager(
            queueStatePersister: UserDefaultsQueueStatePersister(suiteName: suiteName),
            randomNumberGenerator: QueueSeededRandomNumberGenerator(seed: 3)
        )
        queue.enqueue(tracks: tracks)
        XCTAssertTrue(queue.setCurrentIndex(1))
        await queue.saveState()

        var body = try storedBody()
        XCTAssertNotNil(body["tracks"])
        XCTAssertNil(body["canonicalOrder"])
        XCTAssertNil(body["originalTracks"])
        XCTAssertNil(body["history"])
        XCTAssertNil(body["shuffleSequence"])

        queue.shuffleMode = .random
        let traversal = queue.tracks.map(\.entryID)
        await queue.saveState()

        body = try storedBody()
        let canonicalOrder = try XCTUnwrap(body["canonicalOrder"] as? [Int])
        XCTAssertEqual(canonicalOrder.map { traversal[$0] }, tracks.map(\.entryID))
        XCTAssertNil(body["originalTracks"])

        let restored = AudioQueueManager(queueStateSuiteName: suiteName)
        let didRestore = await restored.restoreState()
        XCTAssertTrue(didRestore)
        XCTAssertEqual(restored.tracks.map(\.entryID), traversal)
        restored.shuffleMode = .off
        XCTAssertEqual(restored.tracks.map(\.entryID), tracks.map(\.entryID))
        XCTAssertEqual(restored.currentTrack?.entryID, tracks[1].entryID)
    }

    func testPositionSaveLeavesTheStoredBodyUntouched() async throws {
        let queue = AudioQueueManager(queueStateSuiteName: suiteName)
        queue.enqueue(tracks: try ["A", "B"].map { try makeStoredTrack(title: $0) })
        XCTAssertTrue(queue.setCurrentIndex(0))
        await queue.saveState(playbackPosition: 5)
        let body = try XCTUnwrap(defaults.data(forKey: QueueState.bodyPersistenceKey))

        XCTAssertTrue(queue.setCurrentIndex(1))
        await queue.saveState(playbackPosition: 30)

        XCTAssertEqual(defaults.data(forKey: QueueState.bodyPersistenceKey), body)
        let restored = AudioQueueManager(queueStateSuiteName: suiteName)
        let didRestore = await restored.restoreState()
        XCTAssertTrue(didRestore)
        XCTAssertEqual(restored.currentIndex, 1)
        XCTAssertEqual(restored.queueState.lastPlaybackPosition, 30, accuracy: 0.001)
    }

    func testASupersededRequestStillGetsItsRecordsWritten() async throws {
        let queue = AudioQueueManager(queueStateSuiteName: suiteName)
        let tracks = try ["A", "B"].map { try makeStoredTrack(title: $0) }

        // The enqueue changes the body; the selection right after it changes
        // only the cursor and supersedes the pending write.
        queue.enqueue(tracks: tracks)
        XCTAssertTrue(queue.setCurrentIndex(1))
        await queue.flushPendingPersistence()

        let restored = AudioQueueManager(queueStateSuiteName: suiteName)
        let didRestore = await restored.restoreState()
        XCTAssertTrue(didRestore)
        XCTAssertEqual(restored.tracks.map(\.entryID), tracks.map(\.entryID))
        XCTAssertEqual(restored.currentIndex, 1)
    }

    func testPayloadFromBeforeTheRecordSplitRestoresAndIsRewritten() async throws {
        let tracks = try ["A", "B", "C"].map { try makeStoredTrack(title: $0) }
        let legacy = QueueState(
            tracks: [tracks[2], tracks[0], tracks[1]],
            originalTracks: tracks,
            currentIndex: 1,
            shuffleMode: .random,
            repeatMode: .all,
            hasNext: true,
            hasPrevious: true,
            history: [tracks[2]],
            lastPlaybackPosition: 33
        )
        try LegacyQueuePayload.store(legacy, in: defaults)

        let queue = AudioQueueManager(queueStateSuiteName: suiteName)
        let didRestore = await queue.restoreState()

        XCTAssertTrue(didRestore)
        XCTAssertEqual(queue.tracks.map(\.id), [tracks[2].id, tracks[0].id, tracks[1].id])
        XCTAssertEqual(queue.currentTrack?.id, tracks[0].id)
        XCTAssertEqual(queue.queueState.lastPlaybackPosition, 33, accuracy: 0.001)
        XCTAssertEqual(queue.history.map(\.id), [tracks[2].id])
        XCTAssertEqual(queue.repeatMode, .all)
        XCTAssertEqual(queue.shuffleMode, .random)

        await queue.flushPendingPersistence()
        let body = try storedBody()
        XCTAssertNil(body["originalTracks"])
        XCTAssertNil(body["history"])
        XCTAssertNotNil(defaults.data(forKey: QueueState.historyPersistenceKey))
        XCTAssertNotNil(defaults.data(forKey: QueueState.cursorPersistenceKey))

        queue.shuffleMode = .off
        XCTAssertEqual(queue.tracks.map(\.id), tracks.map(\.id))
        XCTAssertEqual(queue.currentTrack?.id, tracks[0].id)
    }

    func testCursorForAnotherBodyFallsBackToTheBodySelection() throws {
        let tracks = ["A", "B"].map { makeTrack(title: $0) }
        try QueueState(tracks: tracks, currentIndex: 1, lastPlaybackPosition: 7).save(to: defaults)
        try QueueState(tracks: [makeTrack(title: "Elsewhere")], currentIndex: 0, lastPlaybackPosition: 99)
            .save(to: defaults, parts: .cursor)

        let loaded = try XCTUnwrap(QueueState.load(from: defaults))

        XCTAssertEqual(loaded.currentIndex, 1)
        XCTAssertEqual(loaded.lastPlaybackPosition, 7, accuracy: 0.001)
    }

    func testClearRemovesEveryRecord() async throws {
        let queue = AudioQueueManager(queueStateSuiteName: suiteName)
        queue.enqueue(tracks: [try makeStoredTrack(title: "A")])
        XCTAssertTrue(queue.setCurrentIndex(0))
        await queue.saveState(playbackPosition: 1)

        await queue.clearSavedState()

        XCTAssertNil(defaults.data(forKey: QueueState.bodyPersistenceKey))
        XCTAssertNil(defaults.data(forKey: QueueState.historyPersistenceKey))
        XCTAssertNil(defaults.data(forKey: QueueState.cursorPersistenceKey))
    }

    func testTheFirstSaveAfterClearingWritesTheWholeQueue() async throws {
        let queue = AudioQueueManager(queueStateSuiteName: suiteName)
        let tracks = try ["A", "B"].map { try makeStoredTrack(title: $0) }
        queue.enqueue(tracks: tracks)
        XCTAssertTrue(queue.setCurrentIndex(0))
        await queue.flushPendingPersistence()

        await queue.clearSavedState()
        // Navigation alone changes only the cursor.
        XCTAssertTrue(queue.setCurrentIndex(1))
        await queue.flushPendingPersistence()

        let restored = AudioQueueManager(queueStateSuiteName: suiteName)
        let didRestore = await restored.restoreState()
        XCTAssertTrue(didRestore)
        XCTAssertEqual(restored.tracks.map(\.entryID), tracks.map(\.entryID))
        XCTAssertEqual(restored.currentIndex, 1)
    }

    func testAFailedRestoreLeavesNoStaleHistoryRecordBehind() async throws {
        let missing = makeTrack(title: "Missing")
        let played = makeTrack(title: "Played before")
        try QueueState(tracks: [missing], currentIndex: 0, history: [played]).save(to: defaults)
        let queue = AudioQueueManager(queueStateSuiteName: suiteName)
        let didRestore = await queue.restoreState()
        XCTAssertFalse(didRestore)

        // A new queue whose history never changes.
        queue.enqueue(tracks: [try makeStoredTrack(title: "New")])
        XCTAssertTrue(queue.setCurrentIndex(0))
        await queue.flushPendingPersistence()

        let stored = try XCTUnwrap(QueueState.load(from: defaults))
        XCTAssertEqual(stored.tracks.count, 1)
        XCTAssertTrue(stored.history.isEmpty)
    }

    // MARK: - Restore while the queue is edited

    func testEntriesQueuedWhileTheStoredQueueLoadsFollowIt() async throws {
        let stored = ["A", "B"].map { makeTrack(title: $0) }
        let persister = GatedLoadPersister(
            stored: QueueState(tracks: stored, currentIndex: 1, history: [stored[0]], lastPlaybackPosition: 20)
        )
        let queue = AudioQueueManager(queueStatePersister: persister)

        let restore = Task { @MainActor in await queue.restoreState() }
        await persister.waitUntilLoadStarts()
        let queued = makeTrack(title: "Queued while loading")
        queue.enqueue(tracks: [queued])
        // The edit's write waits, so it cannot replace the stored queue
        // before the load has read it.
        XCTAssertTrue(persister.requestedStates.isEmpty)
        persister.releaseLoad()
        let didRestore = await restore.value

        XCTAssertTrue(didRestore)
        XCTAssertEqual(queue.tracks.map(\.id), [stored[0].id, stored[1].id, queued.id])
        XCTAssertEqual(queue.currentIndex, 1)
        XCTAssertEqual(queue.queueState.lastPlaybackPosition, 20, accuracy: 0.001)
        XCTAssertEqual(queue.history.map(\.id), [stored[0].id])
        XCTAssertEqual(persister.requestedStates.count, 1)
        XCTAssertEqual(persister.requestedStates.last?.tracks.map(\.id), queue.tracks.map(\.id))
    }

    func testASelectionMadeWhileLoadingIsKeptWhenTheStoredQueueHasNone() async {
        let stored = ["A", "B"].map { makeTrack(title: $0) }
        let persister = GatedLoadPersister(stored: QueueState(tracks: stored, currentIndex: nil))
        let queue = AudioQueueManager(queueStatePersister: persister)

        let restore = Task { @MainActor in await queue.restoreState() }
        await persister.waitUntilLoadStarts()
        let queued = makeTrack(title: "Selected while loading")
        queue.enqueue(tracks: [queued])
        XCTAssertTrue(queue.setCurrentIndex(0))
        persister.releaseLoad()
        _ = await restore.value

        XCTAssertEqual(queue.tracks.map(\.id), [stored[0].id, stored[1].id, queued.id])
        XCTAssertEqual(queue.currentTrack?.id, queued.id)
    }

    func testAnExplicitSaveWaitsForTheRestoreLoad() async {
        let stored = ["A", "B"].map { makeTrack(title: $0) }
        let persister = GatedLoadPersister(stored: QueueState(tracks: stored, currentIndex: 0))
        let queue = AudioQueueManager(queueStatePersister: persister)

        let restore = Task { @MainActor in await queue.restoreState() }
        await persister.waitUntilLoadStarts()
        // For example a suspension save while the launch restore loads.
        await queue.saveState(playbackPosition: 0)
        XCTAssertTrue(persister.requestedStates.isEmpty)
        persister.releaseLoad()
        _ = await restore.value

        XCTAssertEqual(persister.requestedStates.map { $0.tracks.map(\.id) }, [stored.map(\.id)])
    }

    func testEditsMadeWhileLoadingAreSavedWhenNothingWasStored() async {
        let persister = GatedLoadPersister(stored: nil)
        let queue = AudioQueueManager(queueStatePersister: persister)

        let restore = Task { @MainActor in await queue.restoreState() }
        await persister.waitUntilLoadStarts()
        let queued = makeTrack(title: "Queued")
        queue.enqueue(tracks: [queued])
        persister.releaseLoad()
        let didRestore = await restore.value

        XCTAssertFalse(didRestore)
        XCTAssertEqual(queue.tracks.map(\.id), [queued.id])
        XCTAssertEqual(persister.requestedStates.map { $0.tracks.map(\.id) }, [[queued.id]])
    }

    // MARK: - Helpers

    private func storedBody() throws -> [String: Any] {
        let data = try XCTUnwrap(defaults.data(forKey: QueueState.bodyPersistenceKey))
        return try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
    }

    private func makeTrack(title: String) -> AudioTrack {
        AudioTrack(
            title: title,
            artist: "Artist",
            album: "Album",
            url: FileManager.default.temporaryDirectory
                .appendingPathComponent("QueuePersistenceTests-missing-\(UUID().uuidString)")
                .appendingPathExtension("flac"),
            duration: 180,
            audioFormat: "FLAC"
        )
    }

    private func makeStoredTrack(title: String) throws -> AudioTrack {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("QueuePersistenceTests-\(UUID().uuidString)")
            .appendingPathExtension("flac")
        XCTAssertTrue(FileManager.default.createFile(atPath: url.path, contents: Data(title.utf8)))
        temporaryFiles.append(url)
        return AudioTrack(
            title: title,
            artist: "Artist",
            album: "Album",
            url: url,
            duration: 180,
            audioFormat: "FLAC"
        )
    }
}

/// The single record the queue was stored in before it was split into body,
/// history, and cursor records, and before entries had an identity or a
/// source format.
enum LegacyQueuePayload {
    static func store(_ state: QueueState, in defaults: UserDefaults) throws {
        defaults.set(try data(for: state), forKey: QueueState.bodyPersistenceKey)
    }

    static func data(for state: QueueState) throws -> Data {
        var payload: [String: Any] = [
            "tracks": state.tracks.map(record),
            "shuffleMode": state.shuffleMode.rawValue,
            "repeatMode": state.repeatMode.rawValue,
            "hasNext": state.hasNext,
            "hasPrevious": state.hasPrevious,
            "history": state.history.map(record),
            "timestamp": ISO8601DateFormatter().string(from: state.timestamp),
            "lastPlaybackPosition": state.lastPlaybackPosition,
        ]
        if let currentIndex = state.currentIndex {
            payload["currentIndex"] = currentIndex
        }
        if let originalTracks = state.originalTracks {
            payload["originalTracks"] = originalTracks.map(record)
        }
        if state.shuffleMode.isActive {
            payload["shuffleSequence"] = Array(state.tracks.indices)
        }
        return try JSONSerialization.data(withJSONObject: payload)
    }

    private static func record(_ track: AudioTrack) -> [String: Any] {
        var record: [String: Any] = [
            "id": track.id.uuidString,
            "title": track.title,
            "artist": track.artist,
            "album": track.album,
            "url": track.url.absoluteString,
            "duration": track.duration,
            "audioFormat": track.audioFormat,
            "isFavorite": track.isFavorite,
            "isAvailable": track.isAvailable,
        ]
        if let replayGainTrack = track.replayGainTrack {
            record["replayGainTrack"] = replayGainTrack
        }
        if let replayGainAlbum = track.replayGainAlbum {
            record["replayGainAlbum"] = replayGainAlbum
        }
        return record
    }
}

/// Holds `load()` until the test releases it, so the queue can be edited
/// while a restore is loading.
@MainActor
private final class GatedLoadPersister: QueueStatePersisting {
    private let stored: QueueState?
    private var loadStarted = false
    private var loadStartWaiter: CheckedContinuation<Void, Never>?
    private var loadRelease: CheckedContinuation<Void, Never>?
    private(set) var requestedStates: [QueueState] = []

    init(stored: QueueState?) {
        self.stored = stored
    }

    func requestSave(_ state: QueueState) {
        requestedStates.append(state)
    }

    func save(_ state: QueueState) async {
        requestedStates.append(state)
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

@MainActor
private final class PartsRecordingPersister: QueueStatePersisting {
    private var parts: [QueuePersistenceParts] = []

    func requestSave(_ state: QueueState) {
        requestSave(state, parts: .all)
    }

    func save(_ state: QueueState) async {
        await save(state, parts: .all)
    }

    func requestSave(_: QueueState, parts: QueuePersistenceParts) {
        self.parts.append(parts)
    }

    func save(_: QueueState, parts: QueuePersistenceParts) async {
        self.parts.append(parts)
    }

    func load() async -> QueueState? { nil }
    func clear() async {}
    func flush() async {}

    func takeParts() -> [QueuePersistenceParts] {
        let recorded = parts
        parts.removeAll()
        return recorded
    }
}
