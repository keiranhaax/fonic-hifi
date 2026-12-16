import Foundation
@testable import Fonic_HiFi
import XCTest

/// Property tests for the queue clusters (P-QUE-*): entry identity, shuffled play order,
/// manual-next availability and the metadata a queue entry carries.
@MainActor
final class QueuePropertyTests: XCTestCase {
    private static let poolSize = 5

    private static func makePool() -> [AudioTrack] {
        (0 ..< poolSize).map { index in
            AudioTrack(
                title: "Track \(index)",
                artist: "Artist",
                album: "Album",
                url: FileManager.default.temporaryDirectory.appendingPathComponent("\(UUID().uuidString).flac"),
                duration: 180,
                audioFormat: "FLAC"
            )
        }
    }

    private func makeQueue(seed: UInt64) -> AudioQueueManager {
        AudioQueueManager(
            queueStatePersister: QueuePropertyStatePersister(),
            randomNumberGenerator: QueueSeededRandomNumberGenerator(seed: seed)
        )
    }

    // MARK: - Edit sequences

    private enum Operation: CustomStringConvertible {
        case enqueue([Int])
        case enqueueNext([Int])
        case insert([Int], at: Int)
        case removeRemaining(Set<Int>)
        case moveRemaining(Set<Int>, to: Int)
        case select(Int)
        case advance
        case retreat
        case shuffle(QueueShuffleMode)
        case repeatMode(QueueRepeatMode)
        case replace([Int], start: Int?)
        /// Queues one more copy of the current track, after the current entry or at the end.
        case repeatCurrent(next: Bool)

        var description: String {
            switch self {
            case let .enqueue(tracks): "enqueue\(tracks)"
            case let .enqueueNext(tracks): "enqueueNext\(tracks)"
            case let .insert(tracks, index): "insert\(tracks)@\(index)"
            case let .removeRemaining(offsets): "removeRemaining\(offsets.sorted())"
            case let .moveRemaining(offsets, destination): "moveRemaining\(offsets.sorted())->\(destination)"
            case let .select(index): "select(\(index))"
            case .advance: "advance"
            case .retreat: "retreat"
            case let .shuffle(mode): "shuffle(\(mode))"
            case let .repeatMode(mode): "repeat(\(mode))"
            case let .replace(tracks, start): "replace\(tracks) start \(String(describing: start))"
            case let .repeatCurrent(next): "repeatCurrent(next: \(next))"
            }
        }
    }

    private static func indices(using generator: inout QueueSeededRandomNumberGenerator, maxCount: Int = 3) -> [Int] {
        (0 ..< Int.random(in: 1 ... maxCount, using: &generator)).map { _ in
            Int.random(in: 0 ..< poolSize, using: &generator)
        }
    }

    /// Offsets mostly inside the few entries after the current one, so edits that must be valid
    /// are valid in most cases, with some beyond the end.
    private static func offsets(using generator: inout QueueSeededRandomNumberGenerator) -> Set<Int> {
        let limit = Int.random(in: 0 ..< 4, using: &generator) == 0 ? 6 : 3
        return Set((0 ..< Int.random(in: 1 ... 2, using: &generator)).map { _ in Int.random(in: 0 ..< limit, using: &generator) })
    }

    /// Edits that act on the entries after the current one, plus selection.
    private static func editOperation(using generator: inout QueueSeededRandomNumberGenerator) -> Operation {
        switch Int.random(in: 0 ..< 5, using: &generator) {
        case 0: .enqueue(indices(using: &generator))
        case 1: .enqueueNext(indices(using: &generator))
        case 2: .removeRemaining(offsets(using: &generator))
        case 3: .moveRemaining(offsets(using: &generator), to: Int.random(in: 0 ... 4, using: &generator))
        default: .select(Int.random(in: 0 ..< 8, using: &generator))
        }
    }

    /// Edit operations where one in four queues another copy of the current track, so the same
    /// song is often queued twice, sometimes right behind itself.
    private static func duplicatingEditOperation(using generator: inout QueueSeededRandomNumberGenerator) -> Operation {
        Int.random(in: 0 ..< 4, using: &generator) == 0
            ? .repeatCurrent(next: Bool.random(using: &generator))
            : editOperation(using: &generator)
    }

    private static func anyOperation(using generator: inout QueueSeededRandomNumberGenerator) -> Operation {
        switch Int.random(in: 0 ..< 15, using: &generator) {
        case 0: .insert(indices(using: &generator), at: Int.random(in: 0 ... 6, using: &generator))
        case 1: .advance
        case 2: .retreat
        case 3: .shuffle(QueueShuffleMode.allCases.pick(using: &generator))
        case 4: .repeatMode(QueueRepeatMode.allCases.pick(using: &generator))
        case 5: .replace(indices(using: &generator, maxCount: 6), start: [nil, 0, 1, 2].pick(using: &generator))
        case 6, 7: .repeatCurrent(next: Bool.random(using: &generator))
        case 8, 9, 10: .advance
        default: editOperation(using: &generator)
        }
    }

    private func apply(_ operation: Operation, to queue: AudioQueueManager, pool: [AudioTrack]) {
        switch operation {
        case let .enqueue(tracks):
            queue.enqueue(tracks: tracks.map { pool[$0] })
        case let .enqueueNext(tracks):
            queue.enqueueNext(tracks: tracks.map { pool[$0] })
        case let .insert(tracks, index):
            queue.insert(tracks: tracks.map { pool[$0] }, at: index)
        case let .removeRemaining(offsets):
            queue.removeRemaining(at: IndexSet(offsets))
        case let .moveRemaining(offsets, destination):
            queue.moveRemaining(fromOffsets: IndexSet(offsets), toOffset: destination)
        case let .select(index):
            if !queue.tracks.isEmpty {
                _ = queue.setCurrentIndex(index % queue.tracks.count)
            }
        case .advance:
            if let next = queue.peekNextManually() {
                _ = queue.commitNext(next, expectedCurrentEntryID: queue.currentTrack?.entryID)
            }
        case .retreat:
            if let previous = queue.peekPreviousManually() {
                _ = queue.commitPrevious(previous, expectedCurrentEntryID: queue.currentTrack?.entryID)
            }
        case let .shuffle(mode):
            queue.shuffleMode = mode
        case let .repeatMode(mode):
            queue.repeatMode = mode
        case let .replace(tracks, start):
            queue.replaceQueue(with: tracks.map { pool[$0] }, startIndex: start.flatMap { $0 < tracks.count ? $0 : nil })
        case let .repeatCurrent(next):
            if let current = queue.currentTrack, let copy = pool.first(where: { $0.id == current.id }) {
                if next {
                    queue.enqueueNext(tracks: [copy])
                } else {
                    queue.enqueue(tracks: [copy])
                }
            }
        }
    }

    private struct EditSequence {
        var seed: UInt64
        var initial: [Int]
        var start: Int?
        var operations: [Operation]
    }

    private static func editSequence(
        using generator: inout QueueSeededRandomNumberGenerator,
        operation: (inout QueueSeededRandomNumberGenerator) -> Operation
    ) -> EditSequence {
        EditSequence(
            seed: generator.next(),
            initial: indices(using: &generator, maxCount: 6),
            start: Bool.random(using: &generator) ? Int.random(in: 0 ..< 6, using: &generator) : nil,
            operations: (0 ..< Int.random(in: 1 ... 12, using: &generator)).map { _ in operation(&generator) }
        )
    }

    private func makeQueue(for sequence: EditSequence, pool: [AudioTrack]) -> AudioQueueManager {
        let queue = makeQueue(seed: sequence.seed)
        queue.enqueue(tracks: sequence.initial.map { pool[$0] })
        if let start = sequence.start, start < queue.tracks.count {
            _ = queue.setCurrentIndex(start)
        }
        return queue
    }

    // MARK: - P-QUE-01

    /// P-QUE-01: queue entries are identified by their own entry id. After any edit, selection,
    /// navigation or mode change the entries stay distinct even when one track is queued
    /// repeatedly, the queue state is consistent, and the owner of every queued track resolves
    /// to an entry of that track (to the current entry when that entry plays the track).
    func testEntriesStayDistinctAndOwnersResolveThroughAnyEditSequence() async {
        let rates = PropertyHitRates(["repeatedTrack", "currentTrackQueuedTwice", "shuffleActive"])
        await forAll({ generator in Self.editSequence(using: &generator) { Self.anyOperation(using: &$0) } }, { sequence in
            let pool = Self.makePool()
            let queue = self.makeQueue(for: sequence, pool: pool)
            rates.beginCase()
            var sawRepeat = false
            var sawCurrentTwice = false
            for operation in sequence.operations {
                self.apply(operation, to: queue, pool: pool)
                let entryIDs = queue.tracks.map(\.entryID)
                try require(Set(entryIDs).count == entryIDs.count, "entry ids repeat after \(operation)")
                try require(queue.validateState().isEmpty, "inconsistent state after \(operation): \(queue.validateState())")
                let trackIDs = queue.tracks.map(\.id)
                if Set(trackIDs).count < trackIDs.count { sawRepeat = true }
                if let current = queue.currentTrack, trackIDs.filter({ $0 == current.id }).count > 1 { sawCurrentTwice = true }
                for trackID in Set(trackIDs) {
                    let owner = queue.ownerEntry(forTrackID: trackID)
                    try require(owner?.id == trackID, "no entry of the track owns transport after \(operation)")
                    try require(entryIDs.contains(owner?.entryID ?? UUID()), "the owner is not a queued entry after \(operation)")
                }
                if let current = queue.currentTrack {
                    try require(
                        queue.ownerEntry(forTrackID: current.id)?.entryID == current.entryID,
                        "the current entry does not own its track after \(operation)"
                    )
                }
            }
            rates.hit("repeatedTrack", when: sawRepeat)
            rates.hit("currentTrackQueuedTwice", when: sawCurrentTwice)
            rates.hit("shuffleActive", when: queue.shuffleMode.isActive)
        })
        rates.assertReached()
    }

    /// P-QUE-01: stepping through a queue that holds a track more than once visits every entry
    /// exactly once in play order, and the gapless successor of the track that is playing is the
    /// entry that the next step reaches, whichever copy plays.
    func testNavigationVisitsEveryEntryOnceAndTheGaplessSuccessorFollowsTheOwner() async {
        let rates = PropertyHitRates(["repeatedTrack", "adjacentCopies", "shuffleActive"])
        await forAll({ generator in
            (Self.editSequence(using: &generator) { Self.duplicatingEditOperation(using: &$0) }, QueueShuffleMode.allCases.pick(using: &generator))
        }, { sequence, shuffle in
            let pool = Self.makePool()
            let queue = self.makeQueue(for: sequence, pool: pool)
            queue.shuffleMode = shuffle
            rates.beginCase()
            for operation in sequence.operations {
                self.apply(operation, to: queue, pool: pool)
            }
            guard !queue.tracks.isEmpty else { return }
            let trackIDs = queue.tracks.map(\.id)
            rates.hit("repeatedTrack", when: Set(trackIDs).count < trackIDs.count)
            rates.hit("adjacentCopies", when: zip(trackIDs, trackIDs.dropFirst()).contains { $0 == $1 })
            rates.hit("shuffleActive", when: shuffle.isActive)
            _ = queue.setCurrentIndex(0)
            let playOrder = queue.tracks.map(\.entryID)
            var visited = [queue.currentTrack?.entryID]
            while let next = queue.peekNextManually() {
                guard let current = queue.currentTrack else {
                    throw PropertyViolation(description: "no current entry mid-walk")
                }
                try require(
                    queue.peekNextAfterCompletion(after: current.id)?.entryID == next.entryID,
                    "the gapless successor of a copy that plays is not the next step"
                )
                queue.beginNavigation(to: next)
                try require(queue.ownerEntry(forTrackID: next.id)?.entryID == next.entryID, "the starting copy does not own its track")
                queue.endNavigation(to: next)
                try require(queue.commitNext(next, expectedCurrentEntryID: current.entryID), "a valid step was rejected")
                visited.append(queue.currentTrack?.entryID)
                try require(visited.count <= playOrder.count, "navigation looped: \(visited.count) steps in \(playOrder.count) entries")
            }
            try require(visited == playOrder, "the walk visited \(visited.count) entries, not every entry once in play order")
        })
        rates.assertReached()
    }

    // MARK: - P-QUE-02

    /// P-QUE-02: queue edits never reorder the entries they do not touch, shuffled or not.
    /// Appending, Play Next, removing, moving and selecting leave everything outside the edit
    /// in place, the selected entry stays selected through an edit that does not select, and
    /// the final play order visits each entry once.
    func testEditsKeepTheExistingPlayOrderOfUntouchedEntries() async {
        let rates = PropertyHitRates(["shuffleActive", "validMove", "validRemove", "playNextBeforeRemaining"])
        await forAll({ generator in
            (Self.editSequence(using: &generator) { Self.editOperation(using: &$0) }, QueueShuffleMode.allCases.pick(using: &generator))
        }, { sequence, shuffle in
            let pool = Self.makePool()
            let queue = self.makeQueue(for: sequence, pool: pool)
            queue.shuffleMode = shuffle
            rates.beginCase()
            rates.hit("shuffleActive", when: shuffle.isActive)
            var sawMove = false
            var sawRemove = false
            var sawPlayNext = false
            for operation in sequence.operations {
                let before = queue.tracks.map(\.entryID)
                let currentBefore = queue.currentTrack?.entryID
                let base = queue.currentIndex.map { $0 + 1 } ?? 0
                self.apply(operation, to: queue, pool: pool)
                let after = queue.tracks.map(\.entryID)
                let remaining = Array(before.dropFirst(base))
                switch operation {
                case let .enqueue(added):
                    try require(
                        Array(after.prefix(before.count)) == before && after.count == before.count + added.count,
                        "enqueue changed the existing order: \(operation)"
                    )
                case let .enqueueNext(added):
                    if !remaining.isEmpty { sawPlayNext = true }
                    try require(
                        after.count == before.count + added.count
                            && Array(after.prefix(base)) == Array(before.prefix(base))
                            && Array(after.suffix(remaining.count)) == remaining,
                        "Play Next changed the entries around the insertion: \(operation)"
                    )
                case let .removeRemaining(offsets):
                    let valid = offsets.allSatisfy(remaining.indices.contains)
                    if valid { sawRemove = true }
                    let kept = remaining.enumerated().filter { !offsets.contains($0.offset) }.map(\.element)
                    try require(
                        after == (valid ? Array(before.prefix(base)) + kept : before),
                        "removing Up Next entries moved the others: \(operation)"
                    )
                case let .moveRemaining(offsets, destination):
                    var expected = before
                    if destination >= 0, destination <= remaining.count, offsets.allSatisfy(remaining.indices.contains) {
                        sawMove = true
                        // The moved block lands before the first entry that stays at or after the destination.
                        let moving = offsets.sorted().map { remaining[$0] }
                        let stationary = remaining.enumerated().filter { !offsets.contains($0.offset) }
                        var reordered = stationary.map(\.element)
                        reordered.insert(contentsOf: moving, at: stationary.firstIndex { $0.offset >= destination } ?? reordered.count)
                        expected = Array(before.prefix(base)) + reordered
                    }
                    try require(after == expected, "moving Up Next entries disturbed the others: \(operation)")
                default:
                    try require(after == before, "selecting changed the play order: \(operation)")
                }
                if case .select = operation {} else {
                    try require(queue.currentTrack?.entryID == currentBefore, "an edit changed the selected entry: \(operation)")
                }
                try require(queue.validateState().isEmpty, "inconsistent state after \(operation)")
            }
            rates.hit("validMove", when: sawMove)
            rates.hit("validRemove", when: sawRemove)
            rates.hit("playNextBeforeRemaining", when: sawPlayNext)
            guard !queue.tracks.isEmpty else { return }
            _ = queue.setCurrentIndex(0)
            let playOrder = queue.tracks.map(\.entryID)
            var visited = [queue.currentTrack?.entryID]
            while let next = queue.peekNextManually(), visited.count <= playOrder.count {
                _ = queue.commitNext(next, expectedCurrentEntryID: queue.currentTrack?.entryID)
                visited.append(queue.currentTrack?.entryID)
            }
            try require(visited == playOrder, "traversal did not visit each entry once in play order")
        })
        rates.assertReached()
    }

    // MARK: - P-QUE-04

    private struct NavigationInput {
        var trackCount: Int
        var current: Int?
        var shuffle: QueueShuffleMode
        var repeatMode: QueueRepeatMode
        var seed: UInt64
    }

    /// P-QUE-04: Next is offered exactly when a manual Next can move. For every queue shape,
    /// selection, repeat mode and shuffle state the published manual-next flag equals whether a
    /// manual next entry exists, and it implies the natural-completion flag: an explicit skip
    /// escapes repeat-one, so on the last entry it has nowhere to go while the track still repeats.
    func testManualNextIsAvailableExactlyWhenAManualNextEntryExists() async {
        let rates = PropertyHitRates(["withManualNext", "withoutManualNext", "repeatOne", "currentIsLast"])
        await forAll({ generator in
            let count = Int.random(in: 0 ... 6, using: &generator)
            // A third of the selections are the last entry, where manual and natural next differ.
            let current: Int? = switch Int.random(in: 0 ..< 3, using: &generator) {
            case 0 where count > 0: count - 1
            case 1 where count > 0: Int.random(in: 0 ..< count, using: &generator)
            default: nil
            }
            return NavigationInput(
                trackCount: count,
                current: current,
                shuffle: QueueShuffleMode.allCases.pick(using: &generator),
                repeatMode: QueueRepeatMode.allCases.pick(using: &generator),
                seed: generator.next()
            )
        }, { input in
            let pool = Self.makePool()
            let queue = self.makeQueue(seed: input.seed)
            queue.enqueue(tracks: (0 ..< input.trackCount).map { pool[$0 % pool.count] })
            if let current = input.current {
                _ = queue.setCurrentIndex(current)
            }
            queue.shuffleMode = input.shuffle
            queue.repeatMode = input.repeatMode

            let state = queue.queueState
            let hasEntry = queue.peekNextManually() != nil
            rates.beginCase()
            rates.hit("withManualNext", when: hasEntry)
            rates.hit("withoutManualNext", when: !hasEntry)
            rates.hit("repeatOne", when: input.repeatMode == .one)
            rates.hit("currentIsLast", when: input.current != nil && input.current == input.trackCount - 1)
            try require(state.hasManualNext == hasEntry, "hasManualNext \(state.hasManualNext) with a manual next entry \(hasEntry)")
            if state.hasManualNext {
                try require(state.hasNext, "a manual next with no natural next")
            }
            if input.repeatMode != .one {
                try require(state.hasManualNext == state.hasNext, "manual and natural next disagree outside repeat-one")
            }
        })
        rates.assertReached()
    }

    // MARK: - P-QUE-06

    private struct EntryMetadata {
        var sampleRate: Double
        var bitDepth: Int
        var channels: Int
        var isLossless: Bool
        var isFavorite: Bool
        var isAvailable: Bool
        var trackNumber: Int?
        var discNumber: Int?
        var replayGainTrack: Double?
        var replayGainAlbum: Double?
    }

    /// P-QUE-06: a queue entry carries the track's source format and favorite flag. Whatever
    /// the format and flags of a track, its entry, the snapshot rebuilt from that entry and the
    /// stored form of the entry all report them unchanged.
    func testQueueEntryRoundTripsSourceFormatAndFavorite() async {
        let rates = PropertyHitRates(["favorite", "notFavorite", "highResolution"])
        await forAll({ generator in
            (
                EntryMetadata(
                    sampleRate: [44_100, 48_000, 96_000, 192_000].pick(using: &generator),
                    bitDepth: [16, 24, 32].pick(using: &generator),
                    channels: Int.random(in: 1 ... 8, using: &generator),
                    isLossless: Bool.random(using: &generator),
                    isFavorite: Bool.random(using: &generator),
                    isAvailable: Bool.random(using: &generator),
                    trackNumber: [nil, 1, 9].pick(using: &generator),
                    discNumber: [nil, 1, 2].pick(using: &generator),
                    replayGainTrack: [nil, -7.5, 0, 3.25].pick(using: &generator),
                    replayGainAlbum: [nil, -3, 1.5].pick(using: &generator)
                ),
                UUID.random(using: &generator)
            )
        }, { metadata, id in
            rates.beginCase()
            rates.hit("favorite", when: metadata.isFavorite)
            rates.hit("notFavorite", when: !metadata.isFavorite)
            rates.hit("highResolution", when: metadata.sampleRate > 48_000 || metadata.bitDepth > 16)
            let snapshot = PlayableTrackSnapshot(
                id: id,
                resolvedURL: URL(fileURLWithPath: "/synthetic/entry.flac"),
                replayGainTrack: metadata.replayGainTrack,
                replayGainAlbum: metadata.replayGainAlbum,
                isAvailable: metadata.isAvailable,
                isFavorite: metadata.isFavorite,
                title: "Entry",
                artist: "Artist",
                album: "Album",
                audioFormat: "FLAC",
                duration: 200,
                sampleRate: metadata.sampleRate,
                bitDepth: metadata.bitDepth,
                channels: metadata.channels,
                isLossless: metadata.isLossless,
                trackNumber: metadata.trackNumber,
                discNumber: metadata.discNumber
            )
            let entry = snapshot.audioTrack
            try require(PlayableTrackSnapshot(audioTrack: entry) == snapshot, "the snapshot changed through its queue entry")

            let decoded = try JSONDecoder().decode(LegacyTrack.self, from: JSONEncoder().encode(entry))
            try require(decoded.entryID == entry.entryID, "the stored entry lost its identity")
            try require(
                decoded.sampleRate == metadata.sampleRate && decoded.bitDepth == metadata.bitDepth
                    && decoded.channels == metadata.channels && decoded.isLossless == metadata.isLossless
                    && decoded.isFavorite == metadata.isFavorite,
                "the stored entry lost its format or favorite flag"
            )
            try require(PlayableTrackSnapshot(audioTrack: decoded) == snapshot, "the snapshot changed through the stored entry")
        })
        rates.assertReached()
    }

    /// P-QUE-06: a favorite change reaches every entry of the track in the queue, its canonical
    /// order and the history, and nothing else: no other track's flag, no order and no entry id.
    func testFavoriteChangeReachesEveryEntryOfTheTrackAndNothingElse() async {
        let rates = PropertyHitRates(["changesAnEntry", "targetQueuedTwice", "targetInHistory"])
        await forAll({ generator in
            (
                Self.editSequence(using: &generator) { Self.anyOperation(using: &$0) },
                Int.random(in: 0 ..< Self.poolSize, using: &generator),
                Bool.random(using: &generator),
                // Where to pick the target among the entries the queue and history hold, or -1 for any pool track.
                Int.random(in: -1 ..< 40, using: &generator)
            )
        }, { sequence, poolIndex, isFavorite, pick in
            let pool = Self.makePool()
            let queue = self.makeQueue(for: sequence, pool: pool)
            for operation in sequence.operations {
                self.apply(operation, to: queue, pool: pool)
            }
            let known = queue.tracks + queue.history
            let target = pick < 0 || known.isEmpty ? pool[poolIndex].id : known[pick % known.count].id
            rates.beginCase()
            rates.hit("targetQueuedTwice", when: queue.tracks.filter { $0.id == target }.count > 1)
            rates.hit("targetInHistory", when: queue.history.contains { $0.id == target })
            var changedEntry = false
            let before = queue.tracks
            let historyBefore = queue.history
            queue.setFavorite(isFavorite, forTrackID: target)

            try require(queue.tracks.map(\.entryID) == before.map(\.entryID), "a favorite change reordered the queue")
            for (old, new) in zip(before, queue.tracks) {
                try require(new.isFavorite == (old.id == target ? isFavorite : old.isFavorite), "a queue entry kept a stale or foreign flag")
                if old.id == target, old.isFavorite != isFavorite { changedEntry = true }
            }
            for (old, new) in zip(historyBefore, queue.history) {
                try require(new.isFavorite == (old.id == target ? isFavorite : old.isFavorite), "a history entry kept a stale or foreign flag")
            }
            // Turning shuffle off reads the canonical order, which was updated as well.
            queue.shuffleMode = .off
            for entry in queue.tracks where entry.id == target {
                try require(entry.isFavorite == isFavorite, "the canonical order kept a stale flag")
            }
            rates.hit("changesAnEntry", when: changedEntry)
        })
        rates.assertReached()
    }
}

@MainActor
private final class QueuePropertyStatePersister: QueueStatePersisting {
    func requestSave(_: QueueState) {}

    func save(_: QueueState) async {}

    func load() async -> QueueState? { nil }

    func clear() async {}

    func flush() async {}
}
