import Combine
@testable import Fonic_HiFi
import Foundation
import XCTest

/// Regression coverage for shuffled-queue edits: incremental edits keep the
/// existing traversal, and every regeneration draws a fresh permutation.
@MainActor
final class QueueShuffleTraversalTests: XCTestCase {
    // MARK: - Selecting a missing track

    func testShuffledSetCurrentTrackSelectsAppendedTrackWithoutReordering() throws {
        let (queue, _) = makeShuffledQueue(trackCount: 6, startIndex: 2)
        advance(queue, times: 2)
        let traversal = ids(queue.tracks)
        let history = ids(queue.history)
        let missing = makeTrack(title: "Missing")

        XCTAssertTrue(queue.setCurrentTrack(missing))

        XCTAssertEqual(queue.currentTrack?.id, missing.id)
        XCTAssertEqual(queue.currentIndex, traversal.count)
        XCTAssertEqual(ids(queue.tracks), traversal + [missing.id])
        XCTAssertEqual(ids(queue.history), history)
        XCTAssertEqual(queue.queueState.shuffleSequence, Array(queue.tracks.indices))
        XCTAssertTrue(queue.validateState().isEmpty, "\(queue.validateState())")
    }

    // MARK: - Add to Queue / Play Next while shuffled

    func testShuffledEnqueueAppendsToEndOfTraversalWithoutReordering() throws {
        let (queue, _) = makeShuffledQueue(trackCount: 6, startIndex: 1)
        advance(queue, times: 2)
        let traversal = ids(queue.tracks)
        let history = ids(queue.history)
        let currentIndex = try XCTUnwrap(queue.currentIndex)
        let currentID = queue.currentTrack?.id
        let added = [makeTrack(title: "Added 1"), makeTrack(title: "Added 2")]

        queue.enqueue(tracks: added)

        XCTAssertEqual(ids(queue.tracks), traversal + ids(added))
        XCTAssertEqual(queue.currentIndex, currentIndex)
        XCTAssertEqual(queue.currentTrack?.id, currentID)
        XCTAssertEqual(ids(queue.history), history)
        XCTAssertEqual(queue.queueState.shuffleSequence, Array(queue.tracks.indices))
        XCTAssertTrue(queue.validateState().isEmpty, "\(queue.validateState())")
    }

    func testShuffledEnqueueNextInsertsImmediatelyAfterCurrent() throws {
        let (queue, _) = makeShuffledQueue(trackCount: 6, startIndex: 3)
        advance(queue, times: 2)
        let traversal = ids(queue.tracks)
        let history = ids(queue.history)
        let currentIndex = try XCTUnwrap(queue.currentIndex)
        let currentID = queue.currentTrack?.id
        let playNext = [makeTrack(title: "Next 1"), makeTrack(title: "Next 2")]

        queue.enqueueNext(tracks: playNext)

        let expected = Array(traversal.prefix(currentIndex + 1)) + ids(playNext) +
            Array(traversal.dropFirst(currentIndex + 1))
        XCTAssertEqual(ids(queue.tracks), expected)
        XCTAssertEqual(queue.currentIndex, currentIndex)
        XCTAssertEqual(queue.currentTrack?.id, currentID)
        XCTAssertEqual(ids(queue.history), history)
        XCTAssertEqual(queue.peekNextManually()?.id, playNext[0].id)
        XCTAssertEqual(queue.queueState.shuffleSequence, Array(queue.tracks.indices))
        XCTAssertTrue(queue.validateState().isEmpty, "\(queue.validateState())")
    }

    func testShuffledEditsMapToCanonicalPositionsWhenShuffleTurnsOff() throws {
        let (queue, canonical) = makeShuffledQueue(trackCount: 5, startIndex: 1)
        let playNext = makeTrack(title: "Play Next")
        let addToQueue = makeTrack(title: "Add To Queue")

        queue.enqueueNext(tracks: [playNext])
        queue.enqueue(tracks: [addToQueue])
        queue.shuffleMode = .off

        // Play Next follows the current track's canonical position; Add to
        // Queue lands at the canonical end.
        let expected = [canonical[0].id, canonical[1].id, playNext.id] +
            ids(Array(canonical.dropFirst(2))) + [addToQueue.id]
        XCTAssertEqual(ids(queue.tracks), expected)
        XCTAssertEqual(queue.currentTrack?.id, canonical[1].id)
        XCTAssertTrue(queue.validateState().isEmpty, "\(queue.validateState())")
    }

    func testUnshuffledPlayNextSurvivesShuffleRoundTrip() {
        let queue = makeQueue()
        let canonical = ["A", "B", "C", "D"].map { makeTrack(title: $0) }
        queue.enqueue(tracks: canonical)
        XCTAssertTrue(queue.setCurrentIndex(1))
        let playNext = makeTrack(title: "Play Next")

        queue.enqueueNext(tracks: [playNext])
        let playOrder = [canonical[0].id, canonical[1].id, playNext.id, canonical[2].id, canonical[3].id]
        XCTAssertEqual(ids(queue.tracks), playOrder)

        queue.shuffleMode = .random
        queue.shuffleMode = .off

        XCTAssertEqual(ids(queue.tracks), playOrder)
        XCTAssertEqual(queue.currentTrack?.id, canonical[1].id)
    }

    // MARK: - Remove / move while shuffled

    func testShuffledRemoveAndMoveEditTraversalWithoutReshuffling() throws {
        let (queue, canonical) = makeShuffledQueue(trackCount: 6, startIndex: 0)
        let currentID = queue.currentTrack?.id
        let traversal = ids(queue.tracks)

        // The current track is first, so Up Next offset n is traversal index n + 1.
        XCTAssertEqual(queue.currentIndex, 0)
        let removed = queue.tracks[3]
        queue.removeRemaining(at: IndexSet(integer: 2))
        var expected = traversal
        expected.remove(at: 3)
        XCTAssertEqual(ids(queue.tracks), expected)
        XCTAssertEqual(queue.currentTrack?.id, currentID)

        queue.moveRemaining(fromOffsets: IndexSet(integer: 3), toOffset: 0)
        let moved = expected.remove(at: 4)
        expected.insert(moved, at: 1)
        XCTAssertEqual(ids(queue.tracks), expected)
        XCTAssertEqual(queue.currentTrack?.id, currentID)
        XCTAssertEqual(queue.queueState.shuffleSequence, Array(queue.tracks.indices))

        // A shuffled move edits the traversal only; the canonical order keeps
        // every surviving track in its original position.
        queue.shuffleMode = .off
        XCTAssertEqual(ids(queue.tracks), ids(canonical).filter { $0 != removed.id })
        XCTAssertEqual(queue.currentTrack?.id, currentID)
    }

    func testUnshuffledMoveKeepsCanonicalOrderInSync() {
        let queue = makeQueue()
        let canonical = ["A", "B", "C", "D"].map { makeTrack(title: $0) }
        queue.enqueue(tracks: canonical)
        XCTAssertTrue(queue.setCurrentIndex(0))

        queue.moveRemaining(fromOffsets: IndexSet(integer: 2), toOffset: 0)
        let playOrder = [canonical[0].id, canonical[3].id, canonical[1].id, canonical[2].id]
        XCTAssertEqual(ids(queue.tracks), playOrder)

        queue.shuffleMode = .random
        queue.shuffleMode = .off

        XCTAssertEqual(ids(queue.tracks), playOrder)
        XCTAssertEqual(queue.currentTrack?.id, canonical[0].id)
    }

    // MARK: - Fresh permutations

    func testReplaceQueueWhileShuffledDrawsFreshPermutationFromGenerator() {
        let seed: UInt64 = 0x5EED_F0C1
        let queue = makeQueue(seed: seed)
        var expectedGenerator = QueueSeededRandomNumberGenerator(seed: seed)
        queue.shuffleMode = .random // Empty queue: nothing is drawn.
        let first = (0 ..< 8).map { makeTrack(title: "First \($0)") }
        let second = (0 ..< 8).map { makeTrack(title: "Second \($0)") }

        queue.replaceQueue(with: first, startIndex: 0)
        let firstPermutation = QueueShuffleMode.random.generateShuffleSequence(
            trackCount: first.count, currentIndex: 0, tracks: first, using: &expectedGenerator
        )
        XCTAssertEqual(ids(queue.tracks), firstPermutation.map { first[$0].id })

        // Same tracks, same length, same start index: a cached permutation
        // would repeat here.
        queue.replaceQueue(with: first, startIndex: 0)
        let repeatedQueuePermutation = QueueShuffleMode.random.generateShuffleSequence(
            trackCount: first.count, currentIndex: 0, tracks: first, using: &expectedGenerator
        )
        XCTAssertNotEqual(repeatedQueuePermutation, firstPermutation)
        XCTAssertEqual(ids(queue.tracks), repeatedQueuePermutation.map { first[$0].id })

        // A different queue of the same length and start index.
        queue.replaceQueue(with: second, startIndex: 0)
        let secondPermutation = QueueShuffleMode.random.generateShuffleSequence(
            trackCount: second.count, currentIndex: 0, tracks: second, using: &expectedGenerator
        )
        XCTAssertEqual(ids(queue.tracks), secondPermutation.map { second[$0].id })
        XCTAssertEqual(queue.currentTrack?.id, second[0].id)
    }

    // MARK: - Repeat modes while shuffled

    func testShuffledRepeatOneRepeatsOnCompletionAndMatchesGaplessSuccessor() throws {
        let (queue, _) = makeShuffledQueue(trackCount: 5, startIndex: 2)
        advance(queue, times: 1)
        let current = try XCTUnwrap(queue.currentTrack)
        queue.repeatMode = .one

        // Natural completion and the gapless successor must agree on repeat-one.
        XCTAssertEqual(queue.peekNextAfterCompletion()?.id, current.id)
        XCTAssertEqual(queue.peekNextAfterCompletion(after: current.id)?.id, current.id)
        XCTAssertEqual(queue.queueState.nextTrack?.id, current.id)

        // An explicit skip still escapes repeat-one.
        let traversal = ids(queue.tracks)
        let currentIndex = try XCTUnwrap(queue.currentIndex)
        XCTAssertEqual(queue.peekNextManually()?.id, traversal[currentIndex + 1])
    }

    func testShuffledRepeatAllWrapsToStartOfTraversal() throws {
        let (queue, _) = makeShuffledQueue(trackCount: 3, startIndex: 0)
        advance(queue, times: 2)
        XCTAssertEqual(queue.currentIndex, 2)
        queue.repeatMode = .all

        XCTAssertEqual(queue.peekNextAfterCompletion()?.id, queue.tracks.first?.id)
        XCTAssertEqual(queue.peekNextAfterCompletion(after: try XCTUnwrap(queue.currentTrack).id)?.id, queue.tracks.first?.id)
    }

    // MARK: - One snapshot per logical mutation

    func testShuffledIncrementalEditsEmitOneSnapshotEach() {
        let persister = QueueRecordingStatePersister()
        let queue = AudioQueueManager(
            queueStatePersister: persister,
            randomNumberGenerator: QueueSeededRandomNumberGenerator(seed: 7)
        )
        queue.enqueue(tracks: (0 ..< 4).map { makeTrack(title: "Track \($0)") })
        XCTAssertTrue(queue.setCurrentIndex(0))
        queue.shuffleMode = .random
        _ = persister.takeRequestedStates()
        let recorder = QueueSnapshotRecorder(queue.queueStatePublisher)

        XCTAssertTrue(queue.setCurrentTrack(makeTrack(title: "Missing")))
        assertSingleSnapshot(recorder: recorder, persister: persister, matching: queue)

        queue.enqueue(tracks: [makeTrack(title: "Added")])
        assertSingleSnapshot(recorder: recorder, persister: persister, matching: queue)

        queue.enqueueNext(tracks: [makeTrack(title: "Next")])
        assertSingleSnapshot(recorder: recorder, persister: persister, matching: queue)
    }

    // MARK: - Helpers

    private func makeQueue(seed: UInt64 = 0xF0_41C) -> AudioQueueManager {
        AudioQueueManager(
            queueStatePersister: QueueRecordingStatePersister(),
            randomNumberGenerator: QueueSeededRandomNumberGenerator(seed: seed)
        )
    }

    private func makeShuffledQueue(
        trackCount: Int,
        startIndex: Int
    ) -> (queue: AudioQueueManager, canonical: [AudioTrack]) {
        let queue = makeQueue()
        let canonical = (0 ..< trackCount).map { makeTrack(title: "Track \($0)") }
        queue.enqueue(tracks: canonical)
        XCTAssertTrue(queue.setCurrentIndex(startIndex))
        queue.shuffleMode = .random
        XCTAssertEqual(queue.currentTrack?.id, canonical[startIndex].id)
        return (queue, canonical)
    }

    private func advance(_ queue: AudioQueueManager, times: Int) {
        for _ in 0 ..< times {
            guard let next = queue.peekNextAfterCompletion() else {
                return XCTFail("The queue has no next track")
            }
            XCTAssertTrue(queue.commitNext(next, expectedCurrentEntryID: queue.currentTrack?.entryID))
        }
    }

    private func assertSingleSnapshot(
        recorder: QueueSnapshotRecorder,
        persister: QueueRecordingStatePersister,
        matching queue: AudioQueueManager,
        file: StaticString = #filePath,
        line: UInt = #line
    ) {
        let events = recorder.takeEvents()
        XCTAssertEqual(events.count, 1, file: file, line: line)
        XCTAssertEqual(events.first?.tracks.map(\.id), ids(queue.tracks), file: file, line: line)
        XCTAssertEqual(events.first?.currentTrack?.id, queue.currentTrack?.id, file: file, line: line)
        XCTAssertEqual(events.first?.shuffleSequence, Array(queue.tracks.indices), file: file, line: line)
        XCTAssertEqual(persister.takeRequestedStates().count, 1, file: file, line: line)
    }

    private func ids(_ tracks: [AudioTrack]) -> [UUID] {
        tracks.map(\.id)
    }

    private func makeTrack(title: String) -> AudioTrack {
        AudioTrack(
            title: title,
            artist: "Artist",
            album: "Album",
            url: FileManager.default.temporaryDirectory.appendingPathComponent("\(UUID().uuidString).flac"),
            duration: 180,
            audioFormat: "FLAC"
        )
    }
}

/// Deterministic SplitMix64 generator for reproducible shuffle tests.
struct QueueSeededRandomNumberGenerator: RandomNumberGenerator {
    private var state: UInt64

    init(seed: UInt64) {
        state = seed
    }

    mutating func next() -> UInt64 {
        state &+= 0x9E37_79B9_7F4A_7C15
        var value = state
        value = (value ^ (value >> 30)) &* 0xBF58_476D_1CE4_E5B9
        value = (value ^ (value >> 27)) &* 0x94D0_49BB_1331_11EB
        return value ^ (value >> 31)
    }
}

@MainActor
private final class QueueRecordingStatePersister: QueueStatePersisting {
    private var requestedStates: [QueueState] = []

    func requestSave(_ state: QueueState) {
        requestedStates.append(state)
    }

    func save(_ state: QueueState) async {
        requestedStates.append(state)
    }

    func load() async -> QueueState? {
        nil
    }

    func clear() async {
        requestedStates.removeAll()
    }

    func flush() async {}

    func takeRequestedStates() -> [QueueState] {
        let states = requestedStates
        requestedStates.removeAll()
        return states
    }
}

private final class QueueSnapshotRecorder {
    private var events: [QueueState] = []
    private var cancellable: AnyCancellable?

    init(_ publisher: AnyPublisher<QueueState, Never>) {
        cancellable = publisher.sink { [weak self] state in
            self?.events.append(state)
        }
    }

    func takeEvents() -> [QueueState] {
        let snapshot = events
        events.removeAll()
        return snapshot
    }
}
