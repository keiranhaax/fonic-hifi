import AVFAudio
import Foundation
@testable import Fonic_HiFi
import XCTest

/// Property tests for transport coherence (P-PLY-01, P-PLY-02, P-PLY-12) through the facade,
/// the queue coordinator and the playback controller, with generated PCM files (real format
/// detection and audio session) and an engine double that keeps every completion handler it
/// was given. Waits are deadline-bounded polls on observable state, not timing claims.
@MainActor
final class PlaybackTransportPropertyTests: XCTestCase {
    // MARK: - P-PLY-01

    private enum Operation: CustomStringConvertible {
        case start(Int)
        case pause
        case resume
        case seek(Double)
        /// The engine reports the end of the playing track and the test waits for the advance.
        case finish
        /// The end of the track and a pause that arrive before the advance has finished.
        case finishThenPause
        case finishThenSeek(Double)
        case finishThenStart(Int)

        var description: String {
            switch self {
            case let .start(index): "start(\(index))"
            case .pause: "pause"
            case .resume: "resume"
            case let .seek(time): "seek(\(time))"
            case .finish: "finish"
            case .finishThenPause: "finishThenPause"
            case let .finishThenSeek(time): "finishThenSeek(\(time))"
            case let .finishThenStart(index): "finishThenStart(\(index))"
            }
        }
    }

    private struct TransportInput: CustomStringConvertible {
        var trackCount: Int
        var operations: [Operation]

        var description: String {
            "\(trackCount) tracks, \(operations)"
        }
    }

    private enum Phase {
        case idle
        case playing
        case paused
        case ended
    }

    private static func transportInput(using generator: inout QueueSeededRandomNumberGenerator) -> TransportInput {
        let count = Int.random(in: 2 ... 4, using: &generator)
        var operations: [Operation] = [.start(Int.random(in: 0 ..< count, using: &generator))]
        for _ in 0 ..< Int.random(in: 2 ... 7, using: &generator) {
            let time = Double(Int.random(in: 0 ... 20, using: &generator)) / 100
            let operation: Operation = switch Int.random(in: 0 ..< 20, using: &generator) {
            case 0 ..< 2: .start(Int.random(in: 0 ..< count, using: &generator))
            case 2 ..< 4: .pause
            case 4 ..< 6: .resume
            case 6 ..< 8: .seek(time)
            case 8 ..< 11: .finish
            case 11 ..< 14: .finishThenPause
            case 14 ..< 17: .finishThenSeek(time)
            default: .finishThenStart(Int.random(in: 0 ..< count, using: &generator))
            }
            operations.append(operation)
        }
        let successorStart = Int.random(in: 0 ..< count - 1, using: &generator)
        let seek = Double.random(in: 0 ... 0.2, using: &generator)
        operations += [.start(successorStart), [.finishThenPause, .finishThenSeek(seek), .finishThenStart(0)].pick(using: &generator)]
        return TransportInput(trackCount: count, operations: operations)
    }

    /// P-PLY-01: after any interleaving of user starts, pauses, resumes, seeks and natural ends of
    /// the playing track, the displayed track, the queue's current entry and the track the engine
    /// last loaded are the same track. A natural end advances exactly one entry, or ends playback
    /// on the last track's stopped surface; a pause or seek that arrives before that advance has
    /// finished applies to the entry it advanced to, and a start the user made is never reverted
    /// by the advance.
    func testTheDisplayedTrackTheQueueAndTheEngineAgreeThroughAnyInterleaving() async throws {
        let rates = PropertyHitRates(
            ["pausedBeforeTheAdvanceFinished", "seekedBeforeTheAdvanceFinished", "startedBeforeTheAdvanceFinished", "endedTheQueue"],
            minimumShare: 0.15,
            relaxed: ["endedTheQueue": 0.1]
        )
        await forAll(cases: 25, { generator in Self.transportInput(using: &generator) }, { input in
            let harness = try await TransportHarness.make(trackCount: input.trackCount)
            var sawPause = false
            var sawSeek = false
            var sawStart = false
            var sawEnd = false
            do {
                var phase = Phase.idle
                var index = 0
                for operation in input.operations {
                    let last = harness.tracks.count - 1
                    switch (operation, phase) {
                    case let (.start(target), _):
                        try await harness.facade.play(track: harness.tracks[target])
                        index = target
                        phase = .playing
                    case (.pause, .playing):
                        await harness.facade.pause()
                        phase = .paused
                    case (.resume, .paused):
                        try await harness.facade.resume()
                        phase = .playing
                    case let (.seek(time), .playing), let (.seek(time), .paused):
                        try await harness.facade.seek(to: time)
                    case (.finishThenPause, .playing) where index == last,
                         (.finishThenSeek, .playing) where index == last, (.finish, .playing):
                        harness.engine.finishCurrentTrack()
                        if index < last { index += 1 } else { phase = .ended; sawEnd = true }
                    case (.finishThenPause, .playing):
                        try await harness.engine.beginAdvance()
                        await harness.facade.pause()
                        index += 1
                        phase = .paused
                        sawPause = true
                    case let (.finishThenSeek(time), .playing):
                        try await harness.engine.beginAdvance()
                        try await harness.facade.seek(to: time)
                        try require(harness.engine.currentTimeValue == time, "seek did not land on the successor")
                        index += 1
                        sawSeek = true
                    case let (.finishThenStart(target), .playing):
                        if index < last {
                            try await harness.engine.beginAdvance()
                            sawStart = true
                        } else {
                            harness.engine.finishCurrentTrack()
                        }
                        try await harness.facade.play(track: harness.tracks[target])
                        index = target
                    default:
                        continue
                    }

                    let expectedTrack = harness.tracks[index]
                    let settled = await pollUntil {
                        harness.facade.currentTrack?.id == expectedTrack.id
                            && harness.queueManager.currentTrack?.id == expectedTrack.id
                            && harness.engine.loadedURLs.last == expectedTrack.url
                            && Self.stateMatches(phase, harness.stateManager.currentState, engine: harness.engine)
                    }
                    try require(
                        settled,
                        """
                        after \(operation): displayed \(String(describing: harness.facade.currentTrack?.title)), \
                        queue \(String(describing: harness.queueManager.currentTrack?.title)), \
                        engine loaded \(String(describing: harness.engine.loadedURLs.last?.lastPathComponent)), \
                        expected \(expectedTrack.title) in phase \(phase), engine playing \(harness.engine.isPlayingValue)
                        """
                    )
                }
            } catch {
                await harness.tearDown()
                throw error
            }
            await harness.tearDown()
            rates.beginCase()
            rates.hit("pausedBeforeTheAdvanceFinished", when: sawPause)
            rates.hit("seekedBeforeTheAdvanceFinished", when: sawSeek)
            rates.hit("startedBeforeTheAdvanceFinished", when: sawStart)
            rates.hit("endedTheQueue", when: sawEnd)
        })
        rates.assertReached()
    }

    private static func stateMatches(_ phase: Phase, _ state: PlaybackState, engine: TransportEngineDouble) -> Bool {
        switch phase {
        case .idle: true
        case .playing: state.isPlaying && engine.isPlayingValue
        case .paused: state.isPaused && !engine.isPlayingValue
        case .ended: state == .stopped && !engine.isPlayingValue
        }
    }

    // MARK: - P-PLY-02

    private enum CompletionOperation: CustomStringConvertible {
        case start(Int)
        case pause
        case resume
        /// The newest handler: the playing track ends.
        case finish
        /// A handler from an earlier start, pause or resume fires late.
        case staleFinish(Int)

        var isPause: Bool {
            if case .pause = self { true } else { false }
        }

        var isStart: Bool {
            if case .start = self { true } else { false }
        }

        var description: String {
            switch self {
            case let .start(index): "start(\(index))"
            case .pause: "pause"
            case .resume: "resume"
            case .finish: "finish"
            case let .staleFinish(pick): "staleFinish(\(pick))"
            }
        }
    }

    private struct CompletionInput: CustomStringConvertible {
        var trackCount: Int
        var operations: [CompletionOperation]

        var description: String {
            "\(trackCount) tracks, \(operations)"
        }
    }

    private static func completionInput(using generator: inout QueueSeededRandomNumberGenerator) -> CompletionInput {
        let count = Int.random(in: 3 ... 4, using: &generator)
        var operations: [CompletionOperation] = [.start(Int.random(in: 0 ..< count - 1, using: &generator))]
        let next = Int.random(in: 0 ..< count - 1, using: &generator)
        let late = CompletionOperation.staleFinish(Int.random(in: 0 ..< 8, using: &generator))
        operations += [.start(next), late, .pause, late, .resume, late, .finish]
        for _ in 0 ..< Int.random(in: 3 ... 8, using: &generator) {
            let operation: CompletionOperation = switch Int.random(in: 0 ..< 20, using: &generator) {
            case 0 ..< 3: .start(Int.random(in: 0 ..< count - 1, using: &generator))
            case 3 ..< 6: .pause
            case 6 ..< 9: .resume
            case 9 ..< 12: .finish
            default: .staleFinish(Int.random(in: 0 ..< 8, using: &generator))
            }
            operations.append(operation)
        }
        return CompletionInput(trackCount: count, operations: operations)
    }

    /// P-PLY-02: a completion belongs to the start that installed its handler. A handler from an
    /// older start, pause or resume that fires late changes nothing: the queue stays where it
    /// was, the display stays on the same track, the engine is not asked to load or play, and the
    /// next real end of the playing track still advances exactly one entry.
    func testACompletionFromAnOlderStartNeverAdvancesOrStallsTheQueue() async throws {
        let rates = PropertyHitRates(
            ["staleAfterPause", "staleAfterANewStart", "advancedAfterAStaleOne"],
            minimumShare: 0.15
        )
        await forAll(cases: 25, { generator in Self.completionInput(using: &generator) }, { input in
            let harness = try await TransportHarness.make(trackCount: input.trackCount)
            var sawStaleAfterPause = false
            var sawStaleAfterStart = false
            var sawAdvanceAfterStale = false
            do {
                var phase = Phase.idle
                var index = 0
                var lastWasStale = false
                var lastWasPause = false
                var lastWasStart = false
                for operation in input.operations {
                    let last = harness.tracks.count - 1
                    var expectsAdvance = false
                    switch (operation, phase) {
                    case let (.start(target), _):
                        try await harness.facade.play(track: harness.tracks[target])
                        index = target
                        phase = .playing
                    case (.pause, .playing):
                        await harness.facade.pause()
                        phase = .paused
                    case (.resume, .paused):
                        try await harness.facade.resume()
                        phase = .playing
                    case (.finish, .playing) where index < last:
                        harness.engine.finishCurrentTrack()
                        index += 1
                        expectsAdvance = true
                    case let (.staleFinish(pick), .playing), let (.staleFinish(pick), .paused):
                        let older = harness.engine.completionHandlerCount - 1
                        guard older > 0 else { continue }
                        let before = harness.snapshot()
                        harness.engine.fireCompletionHandler(at: pick % older)
                        // A stale completion that is not ignored shows within a few polls.
                        _ = await pollUntil(timeout: .milliseconds(80)) { harness.snapshot() != before }
                        try require(harness.snapshot() == before, "a stale completion changed the transport: \(before) -> \(harness.snapshot())")
                        sawStaleAfterPause = sawStaleAfterPause || lastWasPause
                        sawStaleAfterStart = sawStaleAfterStart || lastWasStart
                        lastWasStale = true
                        continue
                    default:
                        continue
                    }
                    lastWasPause = operation.isPause
                    lastWasStart = operation.isStart
                    let expectedTrack = harness.tracks[index]
                    let settled = await pollUntil {
                        harness.facade.currentTrack?.id == expectedTrack.id
                            && harness.queueManager.currentTrack?.id == expectedTrack.id
                            && harness.engine.loadedURLs.last == expectedTrack.url
                            && Self.stateMatches(phase, harness.stateManager.currentState, engine: harness.engine)
                    }
                    try require(
                        settled,
                        "after \(operation): displayed \(String(describing: harness.facade.currentTrack?.title)), expected \(expectedTrack.title)"
                    )
                    if expectsAdvance, lastWasStale { sawAdvanceAfterStale = true }
                    lastWasStale = false
                }
            } catch {
                await harness.tearDown()
                throw error
            }
            await harness.tearDown()
            rates.beginCase()
            rates.hit("staleAfterPause", when: sawStaleAfterPause)
            rates.hit("staleAfterANewStart", when: sawStaleAfterStart)
            rates.hit("advancedAfterAStaleOne", when: sawAdvanceAfterStale)
        })
        rates.assertReached()
    }

    /// P-PLY-05: both loop points come from the live engine clock.
    func testLoopRequiresStrictlyIncreasingEnginePositions() async throws {
        let harness = try await TransportHarness.make(trackCount: 1)
        try await harness.facade.play(track: harness.tracks[0])
        await forAll({ generator in
            let a = Double.random(in: 0 ... 0.24, using: &generator)
            let b = Double.random(in: 0 ... 0.24, using: &generator)
            return (a, b)
        }, { pair in
            let (a, b) = pair
            for end in [a, b] {
                harness.facade.clearLoop()
                harness.engine.currentTimeValue = a
                await harness.facade.setLoopPointA()
                try require(harness.facade.abLoopState == ABLoopState(pointA: a), "wrong pending loop")
                harness.engine.currentTimeValue = end
                await harness.facade.setLoopPointB()
                let expected = end > a ? ABLoopState(isEnabled: true, pointA: a, pointB: end) : ABLoopState()
                try require(harness.facade.abLoopState == expected, "wrong loop for \(a) to \(end)")
            }
        })
        await harness.tearDown()
    }

    /// P-PLY-07: neither the entry nor the displayed track alone identifies a scrub target.
    func testScrubRequiresBothCapturedIdentities() async throws {
        let harness = try await TransportHarness.make(trackCount: 2)
        try await harness.facade.play(track: harness.tracks[0])
        let entry = try XCTUnwrap(harness.queueManager.currentTrack?.entryID)
        let track = harness.tracks[0].id
        await forAll(cases: 30, { generator in
            (UUID.random(using: &generator), Double.random(in: 0.01 ... 0.2, using: &generator))
        }, { pair in
            let (other, time) = pair
            for expectedEntry in [entry, other] {
                for expectedTrack in [track, harness.tracks[1].id] {
                    let before = harness.engine.seekPositions.count
                    try await harness.facade.seek(to: time, expectedEntryID: expectedEntry, expectedTrackID: expectedTrack)
                    let seeks = Array(harness.engine.seekPositions.dropFirst(before))
                    let matches = expectedEntry == entry && expectedTrack == track
                    try require(seeks == (matches ? [time] : []), "unexpected scrub for entry \(expectedEntry == entry), track \(expectedTrack == track)")
                }
            }
        })
        await harness.tearDown()
    }

    /// P-LIB-05: play the selected row in the displayed collection, replacing the previous queue.
    func testPlayingAVisibleRowReplacesTheQueueAndStartsThatRow() async {
        await forAll(cases: 25, { generator in
            let count = Int.random(in: 1 ... 6, using: &generator)
            return (Array(0 ..< count).shuffled(using: &generator), Int.random(in: 0 ..< count, using: &generator))
        }, { input in
            let (order, row) = input
            let harness = try await TransportHarness.make(trackCount: order.count + 1)
            do {
                let visible = order.map { TrackEntity(track: harness.tracks[$0]) }
                let tracks = try XCTUnwrap(TrackEntityCollectionPlayback.playableCollection(visible, startIndex: row))
                let ids = visible.map(\.id)
                for shuffle in [true, false] {
                    try await harness.facade.playCollection(tracks, startIndex: row, shuffled: shuffle)
                    let queued = harness.queueManager.tracks.map(\.id)
                    try require(harness.queueManager.shuffleMode.isActive == shuffle, "incorrect shuffle mode")
                    try require(queued.count == ids.count && Set(queued) == Set(ids), "missing or extra entries")
                    try require(shuffle || queued == ids, "queue order differs from displayed order")
                    try require(harness.queueManager.currentTrack?.id == ids[row], "wrong queue selection")
                    try require(harness.facade.currentTrack?.id == ids[row] && harness.engine.isPlayingValue, "wrong playback")
                }
            } catch {
                await harness.tearDown()
                throw error
            }
            await harness.tearDown()
        })
    }

    /// P-QUE-03: an idle queue presents its first selection without starting the engine.
    func testFirstAdditionSelectsAndDisplaysWithoutStarting() async {
        await forAll(cases: 20, { generator in
            (Int.random(in: 2 ... 6, using: &generator), Bool.random(using: &generator))
        }, { input in
            let (count, insertNext) = input
            let harness = try await TransportHarness.make(trackCount: count, populateQueue: false)
            let first = harness.tracks[0]
            if insertNext {
                harness.facade.enqueueNext(first)
            } else {
                harness.facade.enqueue(Array(harness.tracks.dropLast()))
            }
            let selection = harness.queueManager.currentTrack?.entryID
            let displayed = harness.facade.currentTrack?.id
            harness.facade.enqueueNext(harness.tracks[count - 1])
            let retained = selection != nil && selection == harness.queueManager.currentTrack?.entryID
            let selected = harness.queueManager.currentTrack?.id == first.id
            let visible = displayed == first.id && harness.facade.currentTrack?.id == first.id && harness.facade.showMiniPlayer
            let idle = !harness.stateManager.currentState.isPlaying && harness.engine.loadedURLs.isEmpty
            await harness.tearDown()
            try require(retained && selected && visible && idle, "initial selection was missing, replaced, or started")
        })
    }

    /// P-PLY-13: file detection fails before the engine has been touched.
    func testMissingSuccessorKeepsThePriorTransportUntilTheNextCommand() async {
        await forAll(cases: 20, { generator in
            (Int.random(in: 0 ... 3, using: &generator), Double.random(in: 0.01 ... 0.2, using: &generator))
        }, { input in
            let (start, time) = input
            let harness = try await TransportHarness.make(trackCount: start + 3, missing: start + 1)
            do {
                try await harness.facade.play(track: harness.tracks[start])
                try await harness.facade.seek(to: time)
                let before = harness.stateManager.currentState
                let loads = harness.engine.loadedURLs
                do {
                    try await harness.facade.playNext()
                    throw PropertyViolation(description: "advanced to a missing file")
                } catch is DetectionError {}
                try require(harness.engine.loadedURLs == loads && harness.engine.isPlayingValue, "engine lost prior playback")
                try require(harness.stateManager.currentState == before, "failed start changed playback state")
                try require(harness.facade.currentTrack?.id == harness.tracks[start].id, "display changed")
                try require(harness.queueManager.currentTrack?.id == harness.tracks[start].id, "queue moved")
                try await harness.facade.playNext()
                try require(harness.facade.currentTrack?.id == harness.tracks[start + 2].id, "did not skip failed file")
            } catch {
                await harness.tearDown()
                throw error
            }
            await harness.tearDown()
        })
    }

    // MARK: - P-PLY-12

    func testMediaResetCancelsUncommittedSelectionBeforeRecovery() async {
        await forAll(cases: 15, { generator in
            let first = Int.random(in: 0 ..< 3, using: &generator)
            return (first, (first + Int.random(in: 1 ... 2, using: &generator)) % 3)
        }, { input in
            let (first, next) = input
            let harness = try await TransportHarness.make(trackCount: 3)
            do {
                try await harness.facade.play(track: harness.tracks[first])
                harness.engine.holdingLoad = true
                let selection = Task { @MainActor in try await harness.facade.play(track: harness.tracks[next]) }
                let started = await pollUntil { harness.engine.loadedURLs.last == harness.tracks[next].url }
                await harness.facade.audioSessionMediaServicesWereReset()
                let cancelledBeforeReturn = harness.engine.loadWasCancelled
                harness.engine.holdingLoad = false
                let result = await selection.result
                try require(started, "selection never reached the engine")
                // Supersession can consume CancellationError at the facade boundary.
                if case let .failure(error) = result, !(error is CancellationError) { throw error }
                try require(cancelledBeforeReturn, "recovery returned before cancelling the old engine load")
                try require(harness.stateManager.currentState.isPaused, "recovery did not pause")
                try require(harness.facade.currentTrack?.id == harness.tracks[first].id, "selection replaced recovery")
                try require(harness.queueManager.currentTrack?.id == harness.tracks[first].id, "selection moved the queue")
            } catch {
                await harness.tearDown()
                throw error
            }
            await harness.tearDown()
        })
    }

    private enum RecoveryScenario: CustomStringConvertible {
        /// The engine stopped rendering under "playing", and a pause may not keep the frame.
        case renderStopped(pauseLosesPosition: Bool)
        /// A resume restarted the engine after the failure was reported.
        case stillRendering
        case pausedByTheListener

        var description: String {
            switch self {
            case let .renderStopped(losesPosition): "render stopped, pause loses the position: \(losesPosition)"
            case .stillRendering: "engine still rendering"
            case .pausedByTheListener: "paused by the listener"
            }
        }
    }

    private struct RecoveryInput: CustomStringConvertible {
        var startIndex: Int
        var position: Double
        var scenario: RecoveryScenario

        var description: String {
            "track \(startIndex) at \(position) s, \(scenario)"
        }
    }

    private static func recoveryInput(using generator: inout QueueSeededRandomNumberGenerator) -> RecoveryInput {
        let scenario: RecoveryScenario = switch Int.random(in: 0 ..< 10, using: &generator) {
        case 0 ..< 3: .renderStopped(pauseLosesPosition: false)
        case 3 ..< 6: .renderStopped(pauseLosesPosition: true)
        case 6 ..< 8: .stillRendering
        default: .pausedByTheListener
        }
        return RecoveryInput(
            startIndex: Int.random(in: 0 ..< 2, using: &generator),
            position: Double(Int.random(in: 1 ... 20, using: &generator)) / 100,
            scenario: scenario
        )
    }

    /// P-PLY-12: when the engine could not restart and stopped rendering under "playing", the
    /// transport moves to an error state at the position the engine reported before it was
    /// silenced (even when the pause does not keep the frame), the listener is told, the track
    /// stays selected everywhere, nothing renders, and Play reloads the same track at that
    /// position. A failure report that a pause or a restart already overcame changes nothing.
    func testAFailedEngineRecoveryLeavesAResumableErrorAtTheReadPosition() async throws {
        let rates = PropertyHitRates(
            ["renderStopped", "positionLostByPause", "ignoredReport"],
            minimumShare: 0.15
        )
        await forAll(cases: 30, { generator in Self.recoveryInput(using: &generator) }, { input in
            let harness = try await TransportHarness.make(trackCount: 2)
            do {
                let track = harness.tracks[input.startIndex]
                try await harness.facade.play(track: track)
                harness.engine.currentTimeValue = input.position
                switch input.scenario {
                case let .renderStopped(losesPosition):
                    harness.engine.simulateRenderStop()
                    harness.engine.pauseLosesPosition = losesPosition
                    await harness.facade.handleEngineConfigurationRecoveryFailure()
                    let state = harness.stateManager.currentState
                    try require(state.isError, "the transport is \(state), not an error")
                    try require(abs((state.currentTime ?? -1) - input.position) < 0.001, "the error holds \(String(describing: state.currentTime)) s, read \(input.position) s")
                    try require(harness.facade.playbackError != nil, "the listener was not told")
                    try require(!harness.engine.isPlayingValue, "the engine renders under the error")
                    try require(harness.facade.currentTrack?.id == track.id && harness.queueManager.currentTrack?.id == track.id, "the selection moved")
                    let loads = harness.engine.loadedURLs.count
                    try await harness.facade.resume()
                    try require(harness.stateManager.currentState.isPlaying && harness.engine.isPlayingValue, "Play did not resume")
                    try require(harness.engine.loadedURLs.count == loads + 1 && harness.engine.loadedURLs.last == track.url, "Play did not reload the same track")
                    try require(
                        abs((harness.engine.seekPositions.last ?? -1) - input.position) < 0.001,
                        "Play restarted at \(String(describing: harness.engine.seekPositions.last)), expected \(input.position)"
                    )
                    try require(harness.facade.playbackError == nil, "the error outlived the restart")
                case .stillRendering:
                    await harness.facade.handleEngineConfigurationRecoveryFailure()
                    try require(harness.stateManager.currentState.isPlaying && harness.engine.isPlayingValue, "a restart that worked was reported as a failure")
                    try require(harness.facade.playbackError == nil, "a banner for a restart that worked")
                case .pausedByTheListener:
                    await harness.facade.pause()
                    let paused = harness.stateManager.currentState
                    await harness.facade.handleEngineConfigurationRecoveryFailure()
                    try require(harness.stateManager.currentState == paused, "a paused transport was changed by a failure report")
                    try require(harness.facade.playbackError == nil, "a banner for a stop the listener did not hear")
                }
            } catch {
                await harness.tearDown()
                throw error
            }
            await harness.tearDown()
            rates.beginCase()
            if case .renderStopped(let losesPosition) = input.scenario {
                rates.hit("renderStopped")
                rates.hit("positionLostByPause", when: losesPosition)
                rates.hit("ignoredReport", when: false)
            } else {
                rates.hit("renderStopped", when: false)
                rates.hit("positionLostByPause", when: false)
                rates.hit("ignoredReport")
            }
        })
        rates.assertReached()
    }
}

// MARK: - Harness

@MainActor
private func pollUntil(timeout: Duration = .seconds(5), _ condition: @MainActor () -> Bool) async -> Bool {
    let clock = ContinuousClock()
    let deadline = clock.now.advanced(by: timeout)
    while !condition() {
        guard clock.now < deadline else { return false }
        try? await Task.sleep(for: .milliseconds(2))
    }
    return true
}

/// What a stale completion must leave alone.
private struct TransportSnapshot: Equatable {
    var displayedTrack: UUID?
    var queuedTrack: UUID?
    var isPlaying: Bool
    var isPaused: Bool
    var engineEvents: Int
}

@MainActor
private final class TransportHarness {
    let facade: AudioEngineFacade
    let engine: TransportEngineDouble
    let stateManager: PlaybackStateManager
    let queueManager: AudioQueueManager
    let tracks: [Track]
    private let suiteName: String
    private let fileURLs: [URL]

    private init(
        facade: AudioEngineFacade,
        engine: TransportEngineDouble,
        stateManager: PlaybackStateManager,
        queueManager: AudioQueueManager,
        tracks: [Track],
        suiteName: String,
        fileURLs: [URL]
    ) {
        self.facade = facade
        self.engine = engine
        self.stateManager = stateManager
        self.queueManager = queueManager
        self.tracks = tracks
        self.suiteName = suiteName
        self.fileURLs = fileURLs
    }

    static func make(trackCount: Int, missing: Int? = nil, populateQueue: Bool = true) async throws -> TransportHarness {
        let suiteName = "PlaybackTransportPropertyTests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        defaults.set(AudioEngineType.avAudioEngine.rawValue, forKey: AudioEnginePreference.storageKey)
        let notificationCenter = NotificationCenter()
        let stateManager = PlaybackStateManager()
        let queueManager = AudioQueueManager(queueStateSuiteName: suiteName)
        let facade = AudioEngineFacade(
            configuration: .default.with(performanceMode: .efficiency),
            sessionManager: AudioSessionManager(notificationCenter: notificationCenter),
            engineFactory: AudioEngineFactory(preferences: defaults),
            stateManager: stateManager,
            queueManager: queueManager,
            playbackSettingsStore: AudioPlaybackSettingsStore(suiteName: suiteName),
            runtimeMonitoringEnabled: false,
            applicationNotificationCenter: notificationCenter
        )
        try await facade.initialize()
        let engine = TransportEngineDouble()
        facade.setCurrentEngine(engine, type: .avAudioEngine, format: .wav)

        var fileURLs: [URL] = []
        var tracks: [Track] = []
        for index in 0 ..< trackCount {
            let url = FileManager.default.temporaryDirectory
                .appendingPathComponent("transport-property-\(index)-\(UUID().uuidString)")
                .appendingPathExtension("wav")
            if index != missing {
                try writePCMFile(to: url)
                fileURLs.append(url)
            }
            tracks.append(Track(
                url: url,
                title: "Transport \(index)",
                artist: "Artist",
                album: "Album",
                audioFormat: "WAV",
                duration: 0.25
            ))
        }
        if populateQueue { facade.replaceQueue(with: tracks, startIndex: 0) }
        await facade.settlePreparedTransitionRefresh()
        return TransportHarness(
            facade: facade,
            engine: engine,
            stateManager: stateManager,
            queueManager: queueManager,
            tracks: tracks,
            suiteName: suiteName,
            fileURLs: fileURLs
        )
    }

    func snapshot() -> TransportSnapshot {
        TransportSnapshot(
            displayedTrack: facade.currentTrack?.id,
            queuedTrack: queueManager.currentTrack?.id,
            isPlaying: stateManager.currentState.isPlaying,
            isPaused: stateManager.currentState.isPaused,
            engineEvents: engine.events.count
        )
    }

    func tearDown() async {
        await facade.shutdown()
        UserDefaults(suiteName: suiteName)?.removePersistentDomain(forName: suiteName)
        for url in fileURLs {
            try? FileManager.default.removeItem(at: url)
        }
    }

    private static func writePCMFile(to url: URL) throws {
        let format = try XCTUnwrap(AVAudioFormat(standardFormatWithSampleRate: 44_100, channels: 2))
        let buffer = try XCTUnwrap(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 11_025))
        buffer.frameLength = 11_025
        let file = try AVAudioFile(forWriting: url, settings: format.settings)
        try file.write(from: buffer)
    }
}

/// Records what the controller asks of the engine and keeps every completion handler it is given,
/// so a test can fire the newest one (the track ends) or an older one (a late, stale completion).
@MainActor
private final class TransportEngineDouble: AudioEngineService {
    enum Event: Equatable {
        case load(URL)
        case play
        case pause
        case stop
        case seek(TimeInterval)
        case prepareNext(URL)
        case invalidate
    }

    private(set) var events: [Event] = []
    var currentTimeValue: TimeInterval = 0
    /// Matches the generated files so progress ticks never change the state.
    var durationValue: TimeInterval = 0.25
    private(set) var isPlayingValue = false
    /// A pause that does not keep the frame, as an adapter may not.
    var pauseLosesPosition = false
    private var completionHandlers: [() -> Void] = []

    var completionHandlerCount: Int { completionHandlers.count }

    var loadedURLs: [URL] {
        events.compactMap { event in
            if case let .load(url) = event { url } else { nil }
        }
    }

    var seekPositions: [TimeInterval] {
        events.compactMap { event in
            if case let .seek(time) = event { time } else { nil }
        }
    }

    var currentTime: TimeInterval { get async { currentTimeValue } }
    var duration: TimeInterval { get async { durationValue } }
    var isPlaying: Bool { get async { isPlayingValue } }
    var volume: Float { get async { 1 } }
    var audioFormat: AudioFormat? { get async { .wav } }

    /// The engine stops rendering on its own, as after a failed rebuild.
    func simulateRenderStop() {
        isPlayingValue = false
    }

    /// The natural end of the track: the newest handler fires.
    func finishCurrentTrack() {
        isPlayingValue = false
        completionHandlers.last?()
    }

    /// A late completion from an earlier handler.
    func fireCompletionHandler(at index: Int) {
        guard completionHandlers.indices.contains(index) else { return }
        completionHandlers[index]()
    }

    var holdingLoad = false
    private(set) var loadWasCancelled = false

    // The completion hops to the main actor. Wait for the successor load to enter
    // before issuing a command, then release it when the caller next suspends.
    func beginAdvance() async throws {
        let count = loadedURLs.count
        holdingLoad = true
        defer { Task { @MainActor in self.holdingLoad = false } }
        finishCurrentTrack()
        let started = await pollUntil { self.loadedURLs.count > count }
        try require(started, "natural completion never started loading the successor")
    }

    func load(url: URL) async throws {
        events.append(.load(url))
        if holdingLoad {
            let released = await pollUntil { !self.holdingLoad || Task.isCancelled }
            try require(released, "successor load was never released")
            loadWasCancelled = Task.isCancelled
            try Task.checkCancellation()
        }
        isPlayingValue = false
        currentTimeValue = 0
    }

    func play() async throws {
        events.append(.play)
        isPlayingValue = true
    }

    func pause() async {
        events.append(.pause)
        isPlayingValue = false
        if pauseLosesPosition {
            currentTimeValue = 0
        }
    }

    func stop() async {
        events.append(.stop)
        isPlayingValue = false
    }

    func seek(to time: TimeInterval) async throws {
        events.append(.seek(time))
        currentTimeValue = time
    }

    func setVolume(_: Float) async {}
    func setPlaybackRate(_: Double) async {}
    func applyGainStage(_: GainStagePlan) async {}
    func configure(with _: AudioEngineConfiguration) async throws {}

    func prepareNext(url: URL) async {
        events.append(.prepareNext(url))
    }

    func invalidatePreparedTransition() async {
        events.append(.invalidate)
    }

    func crossfade(to _: URL, duration _: TimeInterval, playbackRate _: Double, gainStage _: GainStagePlan) async throws {}

    func setCompletionHandler(_ handler: @escaping () -> Void) {
        completionHandlers.append(handler)
    }

    var metricsAvailability: AudioMetricsAvailability { .available }
    func availableMetrics() async -> AudioMetrics? { .empty }
    func collectMetrics() async {}
}
