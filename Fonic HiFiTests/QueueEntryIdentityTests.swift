@testable import Fonic_HiFi
import Foundation
import XCTest

/// A track queued twice is two queue entries. Navigation, selection, and
/// shuffle bookkeeping resolve entries, not library track IDs.
@MainActor
final class QueueEntryIdentityTests: XCTestCase {
    func testNavigationThroughADuplicatedTrackReachesEveryLaterEntry() throws {
        let queue = AudioQueueManager()
        let tracks = ["A", "B", "C", "D"].map { makeTrack(title: $0) }
        queue.enqueue(tracks: tracks)
        XCTAssertTrue(queue.setCurrentIndex(0))

        // Play Next on C while A plays: A, C, B, C, D.
        queue.enqueueNext(tracks: [tracks[2]])
        XCTAssertEqual(queue.tracks.map(\.title), ["A", "C", "B", "C", "D"])
        XCTAssertEqual(Set(queue.tracks.map(\.entryID)).count, 5)

        var visited: [Int] = []
        while let next = queue.peekNextManually() {
            let expectedCurrent = queue.currentTrack?.entryID
            XCTAssertTrue(queue.commitNext(next, expectedCurrentEntryID: expectedCurrent))
            visited.append(try XCTUnwrap(queue.currentIndex))
            XCTAssertLessThanOrEqual(visited.count, 4, "Navigation looped: \(visited)")
            if visited.count > 4 { break }
        }

        XCTAssertEqual(visited, [1, 2, 3, 4])
        XCTAssertEqual(queue.currentTrack?.title, "D")
    }

    func testCommitRejectsAStaleCurrentEntryOfTheSameTrack() {
        let queue = AudioQueueManager()
        let track = makeTrack(title: "Twice")
        queue.enqueue(tracks: [track, track, makeTrack(title: "After")])
        XCTAssertTrue(queue.setCurrentIndex(0))
        let firstEntry = queue.tracks[0].entryID
        XCTAssertTrue(queue.setCurrentIndex(1))

        // A request started while the first copy was current must not commit
        // now that the second copy is current, although both play one track.
        XCTAssertFalse(queue.commitNext(queue.tracks[2], expectedCurrentEntryID: firstEntry))
        XCTAssertEqual(queue.currentIndex, 1)
    }

    func testGaplessSuccessorFollowsTheEntryBeingStarted() {
        let queue = AudioQueueManager()
        let tracks = ["A", "C", "B"].map { makeTrack(title: $0) }
        queue.enqueue(tracks: tracks + [tracks[1]])
        XCTAssertTrue(queue.setCurrentIndex(2))
        let secondCopy = queue.tracks[3]

        // Playback asks for the successor of the track it is starting before
        // the queue commits it; that is the last entry, which has none.
        queue.beginNavigation(to: secondCopy)
        XCTAssertNil(queue.peekNextAfterCompletion(after: secondCopy.id))
        queue.repeatMode = .all
        XCTAssertEqual(queue.peekNextAfterCompletion(after: secondCopy.id)?.title, "A")
        queue.endNavigation(to: secondCopy)
        queue.repeatMode = .none

        // Without a navigation in flight the current copy owns the successor.
        XCTAssertTrue(queue.setCurrentIndex(1))
        XCTAssertEqual(queue.peekNextAfterCompletion(after: secondCopy.id)?.title, "B")
        XCTAssertTrue(queue.setCurrentIndex(3))
        XCTAssertNil(queue.peekNextAfterCompletion(after: secondCopy.id))
    }

    func testEndingAnOlderNavigationKeepsTheNewerMark() {
        let queue = AudioQueueManager()
        let tracks = ["A", "B", "A", "C"].map { makeTrack(title: $0) }
        queue.replaceQueue(with: [tracks[0], tracks[1], tracks[0], tracks[3]], startIndex: 1)
        let firstCopy = queue.tracks[0]
        let secondCopy = queue.tracks[2]

        queue.beginNavigation(to: firstCopy)
        queue.beginNavigation(to: secondCopy)
        queue.endNavigation(to: firstCopy)

        XCTAssertEqual(queue.peekNextAfterCompletion(after: secondCopy.id)?.title, "C")
        queue.endNavigation(to: secondCopy)
    }

    func testSelectingAnEntrySelectsThatCopy() {
        let queue = AudioQueueManager()
        let repeated = makeTrack(title: "Repeated")
        queue.enqueue(tracks: [repeated, makeTrack(title: "Middle"), repeated])
        XCTAssertTrue(queue.setCurrentIndex(1))

        XCTAssertTrue(queue.setCurrentTrack(queue.tracks[2]))

        XCTAssertEqual(queue.currentIndex, 2)
    }

    func testLibrarySelectionKeepsTheCurrentCopyOrSelectsTheFirst() {
        let queue = AudioQueueManager()
        let repeated = makeTrack(title: "Repeated")
        queue.enqueue(tracks: [repeated, makeTrack(title: "Middle"), repeated])
        // A library selection is a new value of the same track.
        let librarySelection = LegacyTrack(
            id: repeated.id,
            title: repeated.title,
            url: repeated.url,
            duration: repeated.duration,
            audioFormat: repeated.audioFormat
        )

        XCTAssertTrue(queue.setCurrentIndex(2))
        XCTAssertTrue(queue.setCurrentTrack(librarySelection))
        XCTAssertEqual(queue.currentIndex, 2)

        XCTAssertTrue(queue.setCurrentIndex(1))
        XCTAssertTrue(queue.setCurrentTrack(librarySelection))
        XCTAssertEqual(queue.currentIndex, 0)
        XCTAssertEqual(queue.tracks.count, 3)
    }

    func testQueueingTheSameValueAgainAddsADistinctEntry() {
        let queue = AudioQueueManager()
        let track = makeTrack(title: "Again")

        queue.enqueue(tracks: [track])
        queue.enqueue(tracks: [track, track])
        queue.insert(tracks: [track], at: 0)

        XCTAssertEqual(queue.tracks.map(\.id), Array(repeating: track.id, count: 4))
        XCTAssertEqual(Set(queue.tracks.map(\.entryID)).count, 4)
    }

    func testShuffleRoundTripKeepsTheCurrentCopy() throws {
        let queue = AudioQueueManager(
            queueStatePersister: QueueEntryNullPersister(),
            randomNumberGenerator: QueueSeededRandomNumberGenerator(seed: 11)
        )
        let repeated = makeTrack(title: "Repeated")
        queue.enqueue(tracks: [repeated, makeTrack(title: "B"), repeated, makeTrack(title: "D")])
        XCTAssertTrue(queue.setCurrentIndex(2))
        let currentEntry = try XCTUnwrap(queue.currentTrack?.entryID)

        queue.shuffleMode = .random
        XCTAssertEqual(queue.currentTrack?.entryID, currentEntry)
        queue.shuffleMode = .off

        XCTAssertEqual(queue.currentIndex, 2)
        XCTAssertEqual(queue.currentTrack?.entryID, currentEntry)
    }

    func testRemovingOneCopyWhileShuffledKeepsTheOther() throws {
        let queue = AudioQueueManager(
            queueStatePersister: QueueEntryNullPersister(),
            randomNumberGenerator: QueueSeededRandomNumberGenerator(seed: 5)
        )
        let repeated = makeTrack(title: "Repeated")
        let first = makeTrack(title: "First")
        queue.enqueue(tracks: [first, repeated, makeTrack(title: "C"), repeated])
        XCTAssertTrue(queue.setCurrentIndex(0))
        queue.shuffleMode = .random
        XCTAssertEqual(queue.currentTrack?.id, first.id)
        let remaining = Array(queue.tracks.dropFirst())
        let removedOffset = try XCTUnwrap(remaining.firstIndex { $0.id == repeated.id })

        queue.removeRemaining(at: IndexSet(integer: removedOffset))
        queue.shuffleMode = .off

        XCTAssertEqual(queue.tracks.count, 3)
        XCTAssertEqual(queue.tracks.filter { $0.id == repeated.id }.count, 1)
    }

    func testStoredEntriesKeepTheirIdentity() throws {
        let track = makeTrack(title: "Stored")
        let data = try JSONEncoder().encode(track)

        let decoded = try JSONDecoder().decode(LegacyTrack.self, from: data)

        XCTAssertEqual(decoded.entryID, track.entryID)
        XCTAssertEqual(decoded.id, track.id)
    }

    func testEntriesStoredWithoutIdentityDecodeAsDistinctEntries() throws {
        let repeated = makeTrack(title: "Repeated")
        let other = makeTrack(title: "Other")
        let state = QueueState(
            tracks: [repeated, other, repeated.asNewEntry()],
            originalTracks: [other, repeated, repeated],
            currentIndex: 2,
            shuffleMode: .random
        )
        let legacyData = try Self.removingEntryIDs(from: JSONEncoder().encode(state))

        let decoded = try JSONDecoder().decode(QueueState.self, from: legacyData)

        XCTAssertEqual(decoded.tracks.map(\.id), [repeated.id, other.id, repeated.id])
        XCTAssertEqual(Set(decoded.tracks.map(\.entryID)).count, 3)
        // The canonical order is made of the same entries, so turning shuffle
        // off can find the current entry again.
        let canonical = try XCTUnwrap(decoded.originalTracks)
        XCTAssertEqual(canonical.map(\.id), [other.id, repeated.id, repeated.id])
        XCTAssertEqual(Set(canonical.map(\.entryID)), Set(decoded.tracks.map(\.entryID)))
        XCTAssertEqual(decoded.currentTrack?.entryID, decoded.tracks[2].entryID)
    }

    // MARK: - Helpers

    /// Removes every `entryID` key, giving the payload shape stored before
    /// queue entries had their own identity.
    static func removingEntryIDs(from data: Data) throws -> Data {
        func strip(_ value: Any) -> Any {
            if let dictionary = value as? [String: Any] {
                return dictionary.filter { $0.key != "entryID" }.mapValues(strip)
            }
            if let array = value as? [Any] {
                return array.map(strip)
            }
            return value
        }
        let object = try JSONSerialization.jsonObject(with: data)
        return try JSONSerialization.data(withJSONObject: strip(object))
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

@MainActor
private final class QueueEntryNullPersister: QueueStatePersisting {
    func requestSave(_: QueueState) {}
    func save(_: QueueState) async {}
    func load() async -> QueueState? { nil }
    func clear() async {}
    func flush() async {}
}
