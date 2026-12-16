import Foundation
@testable import Fonic_HiFi
import XCTest

/// Property tests for failed starts and queue navigation (P-PLY-13), run through the real
/// queue coordinator and queue manager with a playback double that fails chosen tracks.
@MainActor
final class PlaybackNavigationPropertyTests: XCTestCase {
    private enum Behavior: CaseIterable {
        case playable
        case unavailable
        case brokenFile
        case brokenEngine
    }

    private enum Step: String {
        case next
        case previous
        /// Clears every engine failure, as a session or engine that came back.
        case recoverEngine
    }

    private struct NavigationInput: CustomStringConvertible {
        var behaviors: [Behavior]
        var repeatAll: Bool
        var start: Int
        var steps: [Step]

        var description: String {
            "tracks \(behaviors), repeatAll \(repeatAll), start \(start), steps \(steps.map(\.rawValue))"
        }
    }

    private static func navigationInput(using generator: inout QueueSeededRandomNumberGenerator) -> NavigationInput {
        let count = Int.random(in: 2 ... 6, using: &generator)
        let behaviors: [Behavior] = (0 ..< count).map { _ in
            switch Int.random(in: 0 ..< 20, using: &generator) {
            case 0 ..< 8: .playable
            case 8 ..< 11: .unavailable
            case 11 ..< 16: .brokenFile
            default: .brokenEngine
            }
        }
        let steps: [Step] = (0 ..< Int.random(in: 4 ... 10, using: &generator)).map { _ in
            switch Int.random(in: 0 ..< 20, using: &generator) {
            case 0 ..< 10: .next
            case 10 ..< 17: .previous
            default: .recoverEngine
            }
        }
        return NavigationInput(
            behaviors: behaviors,
            repeatAll: Bool.random(using: &generator),
            start: Int.random(in: 0 ..< count, using: &generator),
            steps: steps
        )
    }

    /// P-PLY-13: a failed start leaves the queue where it was, and navigation steps over a track
    /// only for a failure of its own file. A command makes at most one start attempt, never on an
    /// unavailable entry or one whose file already failed, and always on the first entry in its
    /// direction that is still playable. A file failure marks the entry, so the next command moves
    /// past it. An engine failure does not, so the next command in that direction tries the same
    /// entry again. A failed command keeps the current entry and the history, and a queue with
    /// nothing playable left ends the command without an attempt, so the walk is bounded.
    func testNavigationStepsOverFileFailuresAndRetriesEngineFailures() async {
        let engineManager = AudioEngineManager(
            configuration: AudioEngineConfiguration.default
                .with(crossfadeDuration: 0)
                .with(transitionMode: .off),
            engineFactory: AudioEngineFactory(),
            monitor: AudioMonitor()
        )
        let rates = PropertyHitRates(
            ["fileFailure", "engineFailure", "steppedOver", "engineRetried", "exhausted"],
            relaxed: ["engineRetried": 0.1, "exhausted": 0.1]
        )
        await forAll(cases: 150, { generator in Self.navigationInput(using: &generator) }, { input in
            let playback = FailingStartPlayback()
            let queue = AudioQueueManager(queueStatePersister: NavigationStatePersister())
            let tracks = input.behaviors.enumerated().map { index, behavior in
                var track = AudioTrack(
                    title: "Track \(index)",
                    artist: "Artist",
                    album: "Album",
                    url: FileManager.default.temporaryDirectory.appendingPathComponent("\(UUID().uuidString).flac"),
                    duration: 180,
                    audioFormat: "FLAC"
                )
                track.isAvailable = behavior != .unavailable
                return track
            }
            queue.enqueue(tracks: tracks)
            try require(queue.setCurrentIndex(input.start), "the start index was rejected")
            queue.repeatMode = input.repeatAll ? .all : .none
            let coordinator = QueueCoordinator(
                queueManager: queue,
                stateManager: PlaybackStateManager(),
                engineManager: engineManager,
                playbackController: playback
            )

            let entries = queue.tracks
            let count = entries.count
            var marked = Set<Int>()
            var engineBroken = Set<Int>()
            var engineFailedBefore = Set<Int>()
            for (index, behavior) in input.behaviors.enumerated() {
                switch behavior {
                case .brokenFile: playback.failures[entries[index].id] = AudioError.fileNotFound(entries[index].url)
                case .brokenEngine:
                    engineBroken.insert(index)
                    playback.failures[entries[index].id] = AudioError.sessionConfigurationFailed(reason: "property")
                default: break
                }
            }

            func isPlayable(_ index: Int) -> Bool {
                entries[index].isAvailable && !marked.contains(index)
            }
            func neighbor(of index: Int, forward: Bool) -> Int? {
                if forward { return index + 1 < count ? index + 1 : (input.repeatAll ? 0 : nil) }
                return index - 1 >= 0 ? index - 1 : (input.repeatAll ? count - 1 : nil)
            }
            func firstPlayable(from candidate: Int?, forward: Bool) -> Int? {
                var visited = Set<Int>()
                var index = candidate
                while let current = index {
                    if isPlayable(current) { return current }
                    guard visited.insert(current).inserted else { return nil }
                    index = neighbor(of: current, forward: forward)
                }
                return nil
            }

            var sawFileFailure = false
            var sawEngineFailure = false
            var sawSteppedOver = false
            var sawEngineRetry = false
            var sawExhausted = false
            for step in input.steps {
                if step == .recoverEngine {
                    for index in engineBroken { playback.failures[entries[index].id] = nil }
                    engineBroken.removeAll()
                    continue
                }
                let forward = step == .next
                guard let current = queue.currentIndex else { throw PropertyViolation(description: "no current entry") }
                let candidate = neighbor(of: current, forward: forward)
                let expected = firstPlayable(from: candidate, forward: forward)
                let attemptsBefore = playback.attempts.count
                let finishesBefore = playback.finishCalls
                let historyBefore = queue.history.map(\.entryID)

                var moved = false
                var threw = false
                do {
                    moved = try await (forward ? coordinator.playNext() : coordinator.playPrevious())
                } catch {
                    threw = true
                }
                let attempts = Array(playback.attempts[attemptsBefore...])
                try require(attempts.count <= 1, "\(step.rawValue) made \(attempts.count) start attempts")

                guard let target = expected else {
                    try require(attempts.isEmpty, "\(step.rawValue) tried an unplayable entry")
                    if forward, candidate != nil {
                        try require(threw && !moved, "\(step.rawValue) with nothing playable left did not fail")
                        sawExhausted = true
                    } else if forward {
                        try require(!threw && !moved, "\(step.rawValue) past the end failed or moved")
                        try require(playback.finishCalls == finishesBefore + 1, "the end of the queue was not finished once")
                    } else {
                        try require(!threw && !moved, "previous with nothing playable failed or moved")
                    }
                    try require(queue.currentIndex == current, "the current entry changed without a start")
                    continue
                }

                try require(attempts.count == 1, "\(step.rawValue) did not try the entry at \(target)")
                try require(
                    attempts[0].entryID == entries[target].entryID,
                    "\(step.rawValue) from \(current) tried \(String(describing: entries.firstIndex { $0.entryID == attempts[0].entryID })), expected \(target)"
                )
                if target != candidate { sawSteppedOver = true }
                if engineFailedBefore.contains(target) { sawEngineRetry = true }
                if playback.failures[entries[target].id] != nil {
                    try require(threw && !moved, "a start that failed was reported as done")
                    try require(queue.currentIndex == current, "a failed start moved the queue to \(String(describing: queue.currentIndex))")
                    try require(queue.history.map(\.entryID) == historyBefore, "a failed start changed the history")
                    if engineBroken.contains(target) {
                        engineFailedBefore.insert(target)
                        sawEngineFailure = true
                    } else {
                        marked.insert(target)
                        sawFileFailure = true
                    }
                } else {
                    try require(!threw && moved, "a start that worked was reported as failed")
                    try require(queue.currentIndex == target, "the queue is at \(String(describing: queue.currentIndex)), expected \(target)")
                    if forward {
                        // A hop onto the entry already playing (a wrapped queue with one playable entry)
                        // adds nothing to the history.
                        let expectedHistory = target == current ? historyBefore : [entries[current].entryID] + historyBefore.filter { $0 != entries[current].entryID }
                        try require(
                            queue.history.map(\.entryID) == Array(expectedHistory.prefix(queue.history.count)),
                            "the history is not the previous entry followed by the older ones"
                        )
                    }
                }
            }
            rates.beginCase()
            rates.hit("fileFailure", when: sawFileFailure)
            rates.hit("engineFailure", when: sawEngineFailure)
            rates.hit("steppedOver", when: sawSteppedOver)
            rates.hit("engineRetried", when: sawEngineRetry)
            rates.hit("exhausted", when: sawExhausted)
        })
        rates.assertReached()
    }
}

// MARK: - Doubles

@MainActor
private final class FailingStartPlayback: PlaybackQueueHandling {
    private(set) var attempts: [AudioTrack] = []
    private(set) var finishCalls = 0
    /// The error a start of the track with this id throws.
    var failures: [UUID: any Error] = [:]
    var shouldCrossfadeAtCompletion = false

    func play(track _: Track, queueEntry: AudioTrack?) async throws {
        guard let queueEntry else { return }
        attempts.append(queueEntry)
        if let error = failures[queueEntry.id] {
            throw error
        }
    }

    func crossfade(to _: AudioTrack, displayTrack _: Track) async throws {}
    func stop() async {}

    func finishQueuePlayback() async {
        finishCalls += 1
    }

    func prepareUpcomingTrackForCurrentPlayback() async {}
}

@MainActor
private final class NavigationStatePersister: QueueStatePersisting {
    func requestSave(_: QueueState) {}
    func save(_: QueueState) async {}
    func load() async -> QueueState? { nil }
    func clear() async {}
    func flush() async {}
}
