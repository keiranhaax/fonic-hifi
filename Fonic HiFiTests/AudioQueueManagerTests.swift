@testable import Fonic_HiFi
import Foundation
import Synchronization
import XCTest

@MainActor
final class AudioQueueManagerTests: XCTestCase {
    private let metricsDefaultsKey = "com.fonichifi.metrics.enabled"

    override func tearDown() {
        Metrics.setSinkForTesting(nil)
        Metrics.enable(false)
        UserDefaults.standard.removeObject(forKey: metricsDefaultsKey)
        super.tearDown()
    }

    func testConvenienceEnqueueAndLookupHelpers() {
        let queue = AudioQueueManager()
        let trackA = makeTrack(title: "Alpha")
        let trackB = makeTrack(title: "Bravo")

        XCTAssertTrue(queue.isEmpty)

        queue.enqueue(track: trackA)

        XCTAssertEqual(queue.count, 1)
        XCTAssertEqual(queue.track(at: 0)?.id, trackA.id)

        XCTAssertTrue(queue.setCurrentIndex(0))
        queue.enqueueNext(track: trackB)

        XCTAssertEqual(queue.tracks.count, 2)
        XCTAssertEqual(queue.index(of: trackB), 1)
        XCTAssertTrue(queue.hasNext)
        XCTAssertFalse(queue.hasPrevious)
    }

    func testQueueMutationsEmitPrivacySafeMetricsMetadata() async {
        let recorder = QueueMetricsRecorder()
        Metrics.enable(true)
        Metrics.setSinkForTesting { counter, amount, _, metadata in
            guard counter == .queueMutation else { return }
            recorder.record(counter: counter, amount: amount, metadata: metadata)
        }

        let queue = AudioQueueManager()
        let trackA = makeTrack(title: "Alpha")
        let longTitle = String(repeating: "Z", count: 60)
        let trackB = makeTrack(title: longTitle)

        queue.enqueue(tracks: [trackA, trackB])
        var events = recorder.takeEvents()
        XCTAssertEqual(events.count, 1)
        if let event = events.first {
            XCTAssertEqual(event.counter, .queueMutation)
            XCTAssertEqual(event.amount, 1)
            XCTAssertEqual(event.metadata["action"], "enqueue")
            XCTAssertEqual(event.metadata["delta"], "2")
            XCTAssertEqual(event.metadata["size"], "2")
        }

        XCTAssertTrue(queue.setCurrentIndex(0))
        _ = queue.next()
        events = recorder.takeEvents()
        XCTAssertEqual(events.count, 1)
        if let event = events.first {
            XCTAssertEqual(event.metadata["action"], "next")
            XCTAssertEqual(event.metadata["size"], "2")
            XCTAssertNil(event.metadata["track"])
            XCTAssertFalse(event.metadata.values.contains(longTitle))
        }

        XCTAssertNotNil(queue.remove(at: 1))
        events = recorder.takeEvents()
        XCTAssertEqual(events.count, 1)
        if let event = events.first {
            XCTAssertEqual(event.metadata["action"], "remove")
            XCTAssertEqual(event.metadata["index"], "1")
            XCTAssertEqual(event.metadata["size"], "1")
            XCTAssertNil(event.metadata["track"])
            XCTAssertFalse(event.metadata.values.contains(longTitle))
        }

        queue.clear()
        events = recorder.takeEvents()
        XCTAssertEqual(events.count, 1)
        if let event = events.first {
            XCTAssertEqual(event.metadata["action"], "clear")
            XCTAssertEqual(event.metadata["size"], "0")
        }
    }

    func testNextAdvancesHistoryAndRepeatsAll() {
        let queue = AudioQueueManager()
        let tracks = [makeTrack(title: "One"), makeTrack(title: "Two"), makeTrack(title: "Three")]

        queue.enqueue(tracks: tracks)
        XCTAssertTrue(queue.setCurrentIndex(0))
        queue.repeatMode = .all

        // First advance should move to track index 1 and record history
        let firstAdvance = queue.next()
        XCTAssertEqual(firstAdvance?.id, tracks[1].id)
        XCTAssertEqual(queue.history.map(\._id), [tracks[0].id])
        XCTAssertTrue(queue.hasPrevious)

        // Advance to last element then wrap due to repeat-all
        let secondAdvance = queue.next()
        XCTAssertEqual(secondAdvance?.id, tracks[2].id)
        XCTAssertEqual(queue.history.map(\._id), [tracks[1].id, tracks[0].id])

        let wrappedAdvance = queue.next()
        XCTAssertEqual(wrappedAdvance?.id, tracks[0].id)
        XCTAssertEqual(queue.history.map(\._id), [tracks[2].id, tracks[1].id, tracks[0].id])
    }

    func testManualNextAndPreviousAdvanceUnderRepeatOne() {
        let queue = AudioQueueManager()
        let tracks = [makeTrack(title: "One"), makeTrack(title: "Two"), makeTrack(title: "Three")]

        queue.enqueue(tracks: tracks)
        XCTAssertTrue(queue.setCurrentIndex(1))
        queue.repeatMode = .one

        XCTAssertEqual(queue.nextManually()?.id, tracks[2].id)
        XCTAssertEqual(queue.previousManually()?.id, tracks[1].id)
    }

    func testNaturalNextStillRepeatsUnderRepeatOne() {
        let queue = AudioQueueManager()
        let tracks = [makeTrack(title: "One"), makeTrack(title: "Two"), makeTrack(title: "Three")]

        queue.enqueue(tracks: tracks)
        XCTAssertTrue(queue.setCurrentIndex(1))
        queue.repeatMode = .one

        XCTAssertEqual(queue.next()?.id, tracks[1].id)
        XCTAssertEqual(queue.currentIndex, 1)
    }

    func testShuffleAndRestoreOrderPreservesCurrentTrack() {
        let queue = AudioQueueManager()
        let tracks = [makeTrack(title: "A"), makeTrack(title: "B"), makeTrack(title: "C"), makeTrack(title: "D")]

        queue.enqueue(tracks: tracks)
        XCTAssertTrue(queue.setCurrentIndex(1))

        // Enabling shuffle should notify and produce a sequence
        queue.shuffleMode = .random
        queue.shuffle()
        XCTAssertTrue(queue.shuffleMode.isActive)
        XCTAssertEqual(queue.queueState.shuffleSequence?.count, tracks.count)

        queue.restoreOrder()

        XCTAssertEqual(queue.tracks.map(\._id), tracks.map(\._id))
        let restoredIDs = queue.tracks.map(\._id)
        XCTAssertEqual(
            queue.currentIndex,
            1,
            "currentIndex=\(String(describing: queue.currentIndex)); restored=\(restoredIDs) expected=\(tracks.map(\._id))"
        )
        XCTAssertEqual(
            queue.currentTrack?.id,
            tracks[1].id,
            "currentIndex=\(String(describing: queue.currentIndex)); restored=\(restoredIDs)"
        )
        XCTAssertFalse(queue.shuffleMode.isActive)
        XCTAssertNil(queue.queueState.shuffleSequence)
    }

    func testDelegateReceivesNotificationsForQueueMutations() {
        let delegate = QueueDelegateSpy()
        let queue = AudioQueueManager(delegate: delegate)
        let trackA = makeTrack(title: "First")
        let trackB = makeTrack(title: "Second")

        queue.enqueue(tracks: [trackA, trackB])
        XCTAssertEqual(delegate.updatedTracksCount, 1)

        XCTAssertTrue(queue.setCurrentIndex(0))
        XCTAssertEqual(delegate.currentTrackChanges.count, 1)

        queue.shuffleMode = .smart
        XCTAssertEqual(delegate.shuffleModeChanges, [.smart])

        queue.repeatMode = .all
        XCTAssertEqual(delegate.repeatModeChanges, [.all])

        _ = queue.next()
        XCTAssertEqual(delegate.historyAdditions.map(\._id), [trackA.id])

        _ = queue.remove(track: trackB)
        XCTAssertEqual(delegate.updatedTracksCount, 2)

        queue.clear()
        XCTAssertEqual(delegate.updatedTracksCount, 3)
        // Verify that the last track change was to nil (track cleared)
        if let lastEntry = delegate.currentTrackChanges.last {
            XCTAssertNil(lastEntry, "Expected cleared track to be nil")
        } else {
            XCTFail("Expected currentTrackChanges to have entries")
        }

        // Switch to passive delegate to execute default extension methods
        let passiveDelegate = PassiveQueueDelegate()
        queue.delegate = passiveDelegate
        queue.enqueue(tracks: [trackA])
        queue.shuffleMode = .random
        queue.repeatMode = .one
        XCTAssertTrue(queue.setCurrentIndex(0))
        _ = queue.next()
    }

    func testPreviousReturnsNilWhenAtBeginningWithoutRepeat() {
        let queue = AudioQueueManager()
        let tracks = [makeTrack(title: "Solo")]
        queue.enqueue(tracks: tracks)
        XCTAssertTrue(queue.setCurrentIndex(0))

        queue.repeatMode = .none
        XCTAssertNil(queue.previous())
    }

    func testEnqueueLaterAppendsAfterCurrentQueue() {
        let queue = AudioQueueManager()
        let trackA = makeTrack(title: "Alpha")
        let trackB = makeTrack(title: "Bravo")

        queue.enqueue(tracks: [trackA])
        queue.enqueueLater(tracks: [trackB])

        XCTAssertEqual(queue.tracks.map(\._id), [trackA.id, trackB.id])
    }

    func testMoveReordersTracksAndAdjustsCurrentIndex() {
        let queue = AudioQueueManager()
        let tracks = ["One", "Two", "Three"].map { makeTrack(title: $0) }
        queue.enqueue(tracks: tracks)
        XCTAssertTrue(queue.setCurrentIndex(2))

        queue.move(from: 2, to: 0)

        XCTAssertEqual(queue.tracks.map(\._id), [tracks[2].id, tracks[0].id, tracks[1].id])
        XCTAssertEqual(queue.currentIndex, 0)
    }

    func testRemoveRemainingUsesCurrentPositionAndStableOffsets() {
        let firstQueue = AudioQueueManager()
        let firstTracks = ["A", "B", "C", "D"].map { makeTrack(title: $0) }
        firstQueue.enqueue(tracks: firstTracks)
        XCTAssertTrue(firstQueue.setCurrentIndex(0))

        firstQueue.removeRemaining(at: IndexSet([0, 2]))

        XCTAssertEqual(firstQueue.tracks.map(\._id), [firstTracks[0].id, firstTracks[2].id])
        XCTAssertEqual(firstQueue.currentTrack?.id, firstTracks[0].id)

        let middleQueue = AudioQueueManager()
        let middleTracks = ["A", "B", "C", "D", "E"].map { makeTrack(title: $0) }
        middleQueue.enqueue(tracks: middleTracks)
        XCTAssertTrue(middleQueue.setCurrentIndex(2))

        middleQueue.removeRemaining(at: IndexSet([0, 1]))

        XCTAssertEqual(middleQueue.tracks.map(\._id), Array(middleTracks.prefix(3)).map(\._id))
        XCTAssertEqual(middleQueue.currentTrack?.id, middleTracks[2].id)
    }

    func testMoveRemainingUsesCollectionDestinationSemantics() {
        let queue = AudioQueueManager()
        let tracks = ["A", "B", "C", "D", "E"].map { makeTrack(title: $0) }
        queue.enqueue(tracks: tracks)
        XCTAssertTrue(queue.setCurrentIndex(1))

        queue.moveRemaining(fromOffsets: IndexSet(integer: 0), toOffset: 3)

        XCTAssertEqual(queue.tracks.map(\._id), [tracks[0].id, tracks[1].id, tracks[3].id, tracks[4].id, tracks[2].id])
        XCTAssertEqual(queue.currentTrack?.id, tracks[1].id)

        queue.moveRemaining(fromOffsets: IndexSet(integer: 2), toOffset: 0)

        XCTAssertEqual(queue.tracks.map(\._id), tracks.map(\._id))
    }

    func testMoveRemainingSupportsMultipleOffsetsWithoutCurrentTrack() {
        let queue = AudioQueueManager()
        let tracks = ["A", "B", "C", "D"].map { makeTrack(title: $0) }
        queue.enqueue(tracks: tracks)

        queue.moveRemaining(fromOffsets: IndexSet([0, 2]), toOffset: 4)

        XCTAssertEqual(queue.tracks.map(\._id), [tracks[1].id, tracks[3].id, tracks[0].id, tracks[2].id])
        XCTAssertNil(queue.currentTrack)
    }

    func testRemoveRemainingRejectsInvalidOffsetsAtomically() {
        let queue = AudioQueueManager()
        let tracks = ["A", "B", "C"].map { makeTrack(title: $0) }
        queue.enqueue(tracks: tracks)
        XCTAssertTrue(queue.setCurrentIndex(0))

        queue.removeRemaining(at: IndexSet([0, 99]))

        XCTAssertEqual(queue.tracks.map(\._id), tracks.map(\._id))
        XCTAssertEqual(queue.currentTrack?.id, tracks[0].id)
    }

    func testRemoveRemainingWhileShuffledUpdatesTraversalAndCanonicalOrder() {
        let queue = AudioQueueManager()
        let tracks = ["A", "B", "C", "D"].map { makeTrack(title: $0) }
        queue.enqueue(tracks: tracks)
        XCTAssertTrue(queue.setCurrentIndex(1))
        queue.shuffleMode = .random
        let shuffledIDs = queue.tracks.map(\._id)
        let currentID = queue.currentTrack?.id
        let removedID = shuffledIDs[1]

        queue.removeRemaining(at: IndexSet(integer: 0))

        XCTAssertEqual(queue.tracks.map(\._id), [shuffledIDs[0]] + Array(shuffledIDs.dropFirst(2)))
        XCTAssertEqual(queue.currentTrack?.id, currentID)

        queue.restoreOrder()

        XCTAssertEqual(queue.tracks.map(\._id), tracks.map(\._id).filter { $0 != removedID })
        XCTAssertEqual(queue.currentTrack?.id, currentID)
    }

    func testMoveRemainingWhileShuffledUpdatesTraversalOnly() {
        let queue = AudioQueueManager()
        let tracks = ["A", "B", "C", "D", "E"].map { makeTrack(title: $0) }
        queue.enqueue(tracks: tracks)
        XCTAssertTrue(queue.setCurrentIndex(2))
        queue.shuffleMode = .random
        let shuffledIDs = queue.tracks.map(\._id)
        let currentID = queue.currentTrack?.id
        let remaining = Array(shuffledIDs.dropFirst())

        queue.moveRemaining(
            fromOffsets: IndexSet(integer: 0),
            toOffset: remaining.count
        )

        XCTAssertEqual(queue.tracks.map(\._id), [shuffledIDs[0]] + Array(remaining.dropFirst()) + [remaining[0]])
        XCTAssertEqual(queue.currentTrack?.id, currentID)

        queue.restoreOrder()

        XCTAssertEqual(queue.tracks.map(\._id), tracks.map(\._id))
        XCTAssertEqual(queue.currentTrack?.id, currentID)
    }

    func testRemainingEditsAreNoOpsWhenCurrentTrackIsLast() {
        let queue = AudioQueueManager()
        let tracks = ["A", "B", "C"].map { makeTrack(title: $0) }
        queue.enqueue(tracks: tracks)
        XCTAssertTrue(queue.setCurrentIndex(2))

        queue.removeRemaining(at: IndexSet(integer: 0))
        queue.moveRemaining(fromOffsets: IndexSet(integer: 0), toOffset: 1)

        XCTAssertEqual(queue.tracks.map(\._id), tracks.map(\._id))
        XCTAssertEqual(queue.currentTrack?.id, tracks[2].id)
    }

    func testClearHistoryRemovesRecordedTracks() {
        let queue = AudioQueueManager()
        let tracks = [makeTrack(title: "Intro"), makeTrack(title: "Outro")]
        queue.enqueue(tracks: tracks)
        XCTAssertTrue(queue.setCurrentIndex(0))

        _ = queue.next()
        XCTAssertFalse(queue.history.isEmpty)

        queue.clearHistory()
        XCTAssertTrue(queue.history.isEmpty)
    }

    func testReplaceQueueResetsTracksAndCurrentIndex() {
        let queue = AudioQueueManager()
        let original = [makeTrack(title: "A"), makeTrack(title: "B")]
        queue.enqueue(tracks: original)
        XCTAssertTrue(queue.setCurrentIndex(0))

        let replacement = [makeTrack(title: "NewA"), makeTrack(title: "NewB"), makeTrack(title: "NewC")]
        queue.replaceQueue(with: replacement, startIndex: 1)

        XCTAssertEqual(queue.tracks.map(\._id), replacement.map(\._id))
        XCTAssertEqual(queue.currentIndex, 1)
    }

    func testPeekNavigationHelpers() {
        let queue = AudioQueueManager()
        let tracks = [makeTrack(title: "Blue"), makeTrack(title: "Green"), makeTrack(title: "Red")]
        queue.enqueue(tracks: tracks)

        XCTAssertTrue(queue.setCurrentIndex(1))
        XCTAssertEqual(queue.peekNextAfterCompletion()?.id, tracks[2].id)
        XCTAssertEqual(queue.peekPreviousManually()?.id, tracks[0].id)

        queue.repeatMode = .all
        XCTAssertTrue(queue.setCurrentIndex(tracks.count - 1))
        XCTAssertEqual(queue.peekNextAfterCompletion()?.id, tracks.first?.id)
        XCTAssertEqual(queue.peekNextAfterCompletion(after: tracks[2].id)?.id, tracks.first?.id)
    }

    func testShufflePublishesPhysicalTraversalIndexes() throws {
        let queue = AudioQueueManager()
        let tracks = (0 ..< 8).map { makeTrack(title: "Track \($0)") }
        queue.enqueue(tracks: tracks)
        XCTAssertTrue(queue.setCurrentIndex(3))

        queue.shuffleMode = .random

        XCTAssertEqual(queue.queueState.shuffleSequence, Array(queue.tracks.indices))
        let index = try XCTUnwrap(queue.currentIndex)
        if queue.tracks.indices.contains(index + 1) {
            XCTAssertEqual(queue.peekNextAfterCompletion()?.id, queue.tracks[index + 1].id)
        }
    }

    func testReplaceQueueWhileShuffledPreservesRequestedTrack() {
        let queue = AudioQueueManager()
        queue.shuffleMode = .random
        let replacement = [makeTrack(title: "A"), makeTrack(title: "B"), makeTrack(title: "C")]

        queue.replaceQueue(with: replacement, startIndex: 1)

        XCTAssertEqual(queue.currentTrack?.id, replacement[1].id)
    }

    func testReplaceQueueWhileShuffledPreservesNoSelection() {
        let queue = AudioQueueManager()
        queue.shuffleMode = .random

        queue.replaceQueue(
            with: [makeTrack(title: "A"), makeTrack(title: "B")],
            startIndex: nil
        )

        XCTAssertNil(queue.currentIndex)
        XCTAssertNil(queue.currentTrack)
    }

    func testMoveToNextAndPreviousRespectAvailability() {
        let queue = AudioQueueManager()
        let tracks = [makeTrack(title: "First"), makeTrack(title: "Second")]
        queue.enqueue(tracks: tracks)

        XCTAssertTrue(queue.setCurrentIndex(0))
        XCTAssertTrue(queue.moveToNext())
        XCTAssertEqual(queue.currentIndex, 1)

        XCTAssertFalse(queue.moveToNext())
        XCTAssertTrue(queue.moveToPrevious())
        XCTAssertEqual(queue.currentIndex, 0)

        queue.repeatMode = .none
        XCTAssertFalse(queue.moveToPrevious())
    }

    func testSaveRestoreAndClearState() async {
        let suiteName = "AudioQueueManagerTests.\(UUID().uuidString)"
        guard let defaults = UserDefaults(suiteName: suiteName) else {
            return XCTFail("Unable to create isolated defaults suite")
        }
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let queue = AudioQueueManager(queueStateSuiteName: suiteName)
        let tracks = [
            makeTrack(title: "Keep", createFile: true),
            makeTrack(title: "Rotate", createFile: true),
        ]
        queue.enqueue(tracks: tracks)
        XCTAssertTrue(queue.setCurrentIndex(1))

        await queue.saveState(playbackPosition: 42.5)

        let restored = AudioQueueManager(queueStateSuiteName: suiteName)
        let didRestore = await restored.restoreState()
        XCTAssertTrue(didRestore)
        XCTAssertEqual(restored.tracks.map(\._id), tracks.map(\._id))
        XCTAssertEqual(restored.currentIndex, 1)
        XCTAssertEqual(restored.queueState.lastPlaybackPosition, 42.5, accuracy: 0.001)

        await restored.clearSavedState()

        let empty = AudioQueueManager(queueStateSuiteName: suiteName)
        let didRestoreEmptyState = await empty.restoreState()
        XCTAssertFalse(didRestoreEmptyState)
    }

    func testChangingCurrentTrackResetsPersistedPosition() async {
        let suiteName = "AudioQueueManagerTests.\(UUID().uuidString)"
        guard let defaults = UserDefaults(suiteName: suiteName) else {
            return XCTFail("Unable to create isolated defaults suite")
        }
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let queue = AudioQueueManager(queueStateSuiteName: suiteName)
        let tracks = [
            makeTrack(title: "First", createFile: true),
            makeTrack(title: "Second", createFile: true),
        ]
        queue.enqueue(tracks: tracks)
        XCTAssertTrue(queue.setCurrentIndex(0))
        await queue.saveState(playbackPosition: 42.5)

        XCTAssertTrue(queue.setCurrentIndex(1))
        await queue.flushPendingPersistence()

        let restored = AudioQueueManager(queueStateSuiteName: suiteName)
        let didRestore = await restored.restoreState()
        XCTAssertTrue(didRestore)
        XCTAssertEqual(restored.currentIndex, 1)
        XCTAssertEqual(restored.queueState.lastPlaybackPosition, 0, accuracy: 0.001)
    }

    func testShuffledEditsPersistTraversalAndCanonicalOrder() async {
        let suiteName = "AudioQueueManagerTests.\(UUID().uuidString)"
        guard let defaults = UserDefaults(suiteName: suiteName) else {
            return XCTFail("Unable to create isolated defaults suite")
        }
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let queue = AudioQueueManager(queueStateSuiteName: suiteName)
        await queue.clearSavedState()

        let tracks = ["A", "B", "C", "D"].map { makeTrack(title: $0, createFile: true) }
        queue.enqueue(tracks: tracks)
        XCTAssertTrue(queue.setCurrentIndex(2))
        queue.shuffleMode = .random
        queue.moveRemaining(fromOffsets: IndexSet(integer: 0), toOffset: 3)
        let traversalIDs = queue.tracks.map(\._id)
        let currentID = queue.currentTrack?.id
        await queue.saveState()

        let restored = AudioQueueManager(queueStateSuiteName: suiteName)
        let didRestore = await restored.restoreState()
        XCTAssertTrue(didRestore)
        XCTAssertEqual(restored.tracks.map(\._id), traversalIDs)
        XCTAssertEqual(restored.currentTrack?.id, currentID)

        restored.restoreOrder()

        XCTAssertEqual(restored.tracks.map(\._id), tracks.map(\._id))
        XCTAssertEqual(restored.currentTrack?.id, currentID)

        await queue.clearSavedState()
    }

    func testDebugInfoAndValidateState() {
        let queue = AudioQueueManager()
        let tracks = [makeTrack(title: "Live"), makeTrack(title: "Archive")]
        queue.enqueue(tracks: tracks)
        XCTAssertTrue(queue.setCurrentIndex(0))

        let debugText = queue.debugInfo
        XCTAssertTrue(debugText.contains("Tracks:"))

        let issues = queue.validateState()
        XCTAssertTrue(issues.isEmpty)
    }

    func testSetCurrentTrackAppendsIfTrackNotInQueue() {
        let queue = AudioQueueManager()
        let existingTrack = makeTrack(title: "Existing")
        let newTrack = makeTrack(title: "New Track")

        // Setup: queue has one track
        queue.enqueue(tracks: [existingTrack])
        XCTAssertTrue(queue.setCurrentIndex(0))
        XCTAssertEqual(queue.tracks.count, 1)

        // Act: set current to track NOT in queue
        let result = queue.setCurrentTrack(newTrack)

        // Assert: track was appended and selected
        XCTAssertTrue(result, "setCurrentTrack should succeed for missing track")
        XCTAssertEqual(queue.tracks.count, 2, "Track should be appended")
        XCTAssertEqual(queue.currentTrack?.id, newTrack.id)
        XCTAssertEqual(queue.currentIndex, 1, "Should select appended track")
    }

    func testSetCurrentTrackSelectsExistingTrack() {
        let queue = AudioQueueManager()
        let tracks = [makeTrack(title: "A"), makeTrack(title: "B")]

        queue.enqueue(tracks: tracks)
        XCTAssertTrue(queue.setCurrentIndex(0))

        // Act: set current to track already in queue
        let result = queue.setCurrentTrack(tracks[1])

        // Assert: existing track selected, queue unchanged
        XCTAssertTrue(result)
        XCTAssertEqual(queue.currentTrack?.id, tracks[1].id)
        XCTAssertEqual(queue.tracks.count, 2, "Queue should be unchanged")
        XCTAssertEqual(queue.currentIndex, 1)
    }
}

// MARK: - Helpers

private final class QueueMetricsRecorder: Sendable {
    typealias Event = (counter: MetricsCounter, amount: Int, metadata: [String: String])
    private let events = Mutex<[Event]>([])

    func record(counter: MetricsCounter, amount: Int, metadata: [String: String]) {
        events.withLock {
            $0.append((counter, amount, metadata))
        }
    }

    func takeEvents() -> [Event] {
        events.withLock {
            let snapshot = $0
            $0.removeAll()
            return snapshot
        }
    }
}

@MainActor
private func makeTrack(
    title: String,
    artist: String = "Artist",
    album: String = "Album",
    createFile: Bool = false
) -> AudioTrack {
    let directory = URL(fileURLWithPath: NSTemporaryDirectory())
        .appendingPathComponent(UUID().uuidString, isDirectory: true)
    let fileURL = directory.appendingPathComponent("\(title).flac")

    if createFile {
        try? FileManager.default.createDirectory(
            at: directory,
            withIntermediateDirectories: true
        )
        FileManager.default.createFile(
            atPath: fileURL.path,
            contents: Data(title.utf8),
            attributes: nil
        )
    }

    return AudioTrack(
        title: title,
        artist: artist,
        album: album,
        url: fileURL,
        duration: 180,
        audioFormat: "FLAC"
    )
}

@MainActor
private final class QueueDelegateSpy: AudioQueueDelegate {
    private(set) var updatedTracksCount = 0
    private(set) var currentTrackChanges: [AudioTrack?] = []
    private(set) var shuffleModeChanges: [QueueShuffleMode] = []
    private(set) var repeatModeChanges: [QueueRepeatMode] = []
    private(set) var historyAdditions: [AudioTrack] = []

    func audioQueue(_ queue: AudioQueue, didUpdateTracks tracks: [AudioTrack]) {
        updatedTracksCount += 1
        XCTAssertEqual(queue.tracks.count, tracks.count)
    }

    func audioQueue(_ queue: AudioQueue, didChangeCurrentTrack track: AudioTrack?, at index: Int?) {
        XCTAssertEqual(queue.currentIndex, index)
        currentTrackChanges.append(track)
    }

    func audioQueue(_ queue: AudioQueue, didChangeShuffleMode shuffleMode: QueueShuffleMode) {
        XCTAssertTrue(queue.shuffleMode == shuffleMode)
        shuffleModeChanges.append(shuffleMode)
    }

    func audioQueue(_ queue: AudioQueue, didChangeRepeatMode repeatMode: QueueRepeatMode) {
        XCTAssertTrue(queue.repeatMode == repeatMode)
        repeatModeChanges.append(repeatMode)
    }

    func audioQueue(_ queue: AudioQueue, didAddToHistory track: AudioTrack) {
        XCTAssertFalse(queue.history.isEmpty)
        historyAdditions.append(track)
    }
}

@MainActor
private final class PassiveQueueDelegate: AudioQueueDelegate {
    func audioQueue(_: AudioQueue, didUpdateTracks _: [AudioTrack]) {}
}

private extension AudioTrack {
    var _id: UUID { id }
}
