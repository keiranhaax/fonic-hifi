import Combine
@testable import Fonic_HiFi
import Foundation
import XCTest

private struct ArmingTrackSpec {
    var album: String
    var disc: Int
    var number: Int
}

private enum ArmingPair: CaseIterable {
    case albumNeighbors
    case sameAlbumGap
    case otherAlbum

    var specs: [ArmingTrackSpec] {
        switch self {
        case .albumNeighbors: [ArmingTrackSpec(album: "A", disc: 1, number: 3), ArmingTrackSpec(album: "A", disc: 1, number: 4)]
        case .sameAlbumGap: [ArmingTrackSpec(album: "A", disc: 1, number: 3), ArmingTrackSpec(album: "A", disc: 1, number: 6)]
        case .otherAlbum: [ArmingTrackSpec(album: "A", disc: 1, number: 3), ArmingTrackSpec(album: "B", disc: 1, number: 4)]
        }
    }
}

private struct ArmingScenario: CustomStringConvertible {
    var mode: TransitionMode
    var crossfadeDuration: TimeInterval
    var pair: ArmingPair
    var fadeOutSeconds: Float?
    var fadeInSeconds: Float?

    var description: String {
        "\(mode) \(crossfadeDuration)s, \(pair), "
            + (fadeOutSeconds == nil ? "no analysis" : "analysed")
    }
}

private struct ArmingRateChange: CustomStringConvertible {
    var initial: Double
    var duringScheduling: Double?
    var afterArming: Double?

    var final: Double {
        afterArming ?? duringScheduling ?? initial
    }

    var description: String {
        "armed at \(initial)x, during scheduling \(String(describing: duringScheduling)), after \(String(describing: afterArming)) "
    }
}

private enum ArmingOvertaker: CaseIterable {
    case stop
    case pause
    case queueEdit
    case newerStart
}

private struct ArmingRace: CustomStringConvertible {
    var overtaker: ArmingOvertaker
    var queueLength: Int

    var description: String {
        "\(overtaker) with \(queueLength) queued"
    }
}

private struct ArmingFormatPair: CustomStringConvertible {
    var firstRate: Double
    var firstChannels: UInt8
    var secondRate: Double
    var secondChannels: UInt8

    var changesTheRequest: Bool {
        firstRate != secondRate || firstChannels != secondChannels
    }

    var description: String {
        "\(firstRate) Hz \(firstChannels) ch then \(secondRate) Hz \(secondChannels) ch"
    }
}

private struct ArmingCapCase: CustomStringConvertible {
    var requested: TimeInterval
    var cap: TimeInterval
    var insideArmedWindow: Bool

    var description: String {
        "requested \(requested)s, armed \(cap)s, " + (insideArmedWindow ? "inside" : "outside") + " the armed window"
    }
}

private struct ArmingQueueCase: CustomStringConvertible {
    var specs: [ArmingTrackSpec]
    var started: Int
    var queueCurrent: Int
    var crossfadeDuration: TimeInterval

    var description: String {
        "starting \(started) of \(specs.count) with \(queueCurrent) current, crossfade \(crossfadeDuration)s, albums \(specs.map { "\($0.album)\($0.disc).\($0.number)" })"
    }
}

/// Property tests for how the playback controller arms the successor on the native engine
/// (P-PLY-09, 10, 11, 14, 15 and 17), through the real controller, queue and engine manager with
/// a controlled engine, session and format source.
@MainActor
final class TransportArmingPropertyTests: XCTestCase {
    // MARK: Generators

    private static func scenario(using generator: inout QueueSeededRandomNumberGenerator) -> ArmingScenario {
        let modes: [TransitionMode] = [.off, .crossfade, .smart, .smart]
        let analysed = Bool.random(using: &generator)
        return ArmingScenario(
            mode: modes.pick(using: &generator),
            crossfadeDuration: [0, 0.5, 2, 5, 12].pick(using: &generator),
            pair: ArmingPair.allCases.pick(using: &generator),
            fadeOutSeconds: analysed ? Float.random(in: 0.5 ... 8, using: &generator) : nil,
            fadeInSeconds: analysed ? Float.random(in: 0 ... 4, using: &generator) : nil
        )
    }

    private static func rateChange(using generator: inout QueueSeededRandomNumberGenerator) -> ArmingRateChange {
        let rates: [Double] = [0.5, 1, 1.25, 1.5, 2]
        return ArmingRateChange(
            initial: rates.pick(using: &generator),
            duringScheduling: Bool.random(using: &generator) ? rates.pick(using: &generator) : nil,
            afterArming: Bool.random(using: &generator) ? rates.pick(using: &generator) : nil
        )
    }

    private static func queueCase(using generator: inout QueueSeededRandomNumberGenerator) -> ArmingQueueCase {
        let count = Int.random(in: 3 ... 5, using: &generator)
        var specs: [ArmingTrackSpec] = []
        var number = 1
        for _ in 0 ..< count {
            number += Bool.random(using: &generator) ? 1 : Int.random(in: 2 ... 4, using: &generator)
            specs.append(ArmingTrackSpec(
                album: ["A", "B"].pick(using: &generator),
                disc: Int.random(in: 0 ..< 4, using: &generator) == 0 ? 2 : 1,
                number: number
            ))
        }
        // Make album neighbours common: continue the previous track's album and numbering.
        for index in 1 ..< count {
            if Bool.random(using: &generator) {
                specs[index] = ArmingTrackSpec(album: specs[index - 1].album, disc: specs[index - 1].disc, number: specs[index - 1].number + 1)
            }
        }
        let started = Int.random(in: 0 ..< (count - 1), using: &generator)
        var queueCurrent = Int.random(in: 0 ..< count, using: &generator)
        if queueCurrent == started { queueCurrent = (started + 1) % count }
        return ArmingQueueCase(
            specs: specs,
            started: started,
            queueCurrent: queueCurrent,
            crossfadeDuration: [2, 3, 6].pick(using: &generator)
        )
    }

    // MARK: Fixtures

    private static func makeTrack(name: String, duration: TimeInterval = 180, spec: ArmingTrackSpec) -> AudioTrack {
        var track = LegacyTrack(
            title: name,
            artist: "Artist",
            album: spec.album,
            url: URL(fileURLWithPath: NSTemporaryDirectory())
                .appendingPathComponent(name)
                .appendingPathExtension("flac"),
            duration: duration,
            format: .flac
        )
        track.trackNumber = spec.number
        track.discNumber = spec.disc
        return track
    }

    private static func displayTrack(from audioTrack: AudioTrack) -> Track {
        Track(
            url: audioTrack.url,
            title: audioTrack.title,
            artist: audioTrack.artist,
            album: audioTrack.album,
            audioFormat: audioTrack.audioFormat,
            duration: audioTrack.duration
        )
    }

    private static func fileInfo(_ track: AudioTrack, rate: Double = 48_000, channels: UInt8 = 2) -> AudioFileInfo {
        AudioFileInfo(
            url: track.url, format: .flac, duration: track.duration,
            bitDepth: 24, sampleRate: rate, channels: channels, fileSize: 1_024
        )
    }

    private static func profile(trackID: UUID, fadeOut: Float, fadeIn: Float) -> TrackLoudnessProfile {
        TrackLoudnessProfile(
            trackID: trackID,
            integratedLoudnessLUFS: -14,
            truePeakDBTP: nil,
            startRamp: [
                LoudnessRampPoint(seconds: 0, loudnessLUFS: -105),
                LoudnessRampPoint(seconds: fadeIn, loudnessLUFS: -16),
                LoudnessRampPoint(seconds: fadeIn + 0.5, loudnessLUFS: -12),
            ],
            endRamp: [
                LoudnessRampPoint(seconds: 0, loudnessLUFS: -105),
                LoudnessRampPoint(seconds: fadeOut, loudnessLUFS: -16),
                LoudnessRampPoint(seconds: fadeOut + 0.5, loudnessLUFS: -12),
            ],
            analyzedAt: Date(),
            sourceFileSize: 1_024,
            sourceDateModified: Date()
        )
    }

    private func makeHarness(
        tracks: [AudioTrack],
        configuration: AudioEngineConfiguration,
        formats: [URL: AudioFileInfo]? = nil
    ) -> ArmingHarness {
        let stateManager = PlaybackStateManager(enableTransitionValidation: false)
        let queueManager = AudioQueueManager()
        let uiState = AudioUIState()
        let engine = ArmingEngineStub()
        let manager = AudioEngineManager(
            configuration: configuration,
            engineFactory: ArmingEngineFactoryStub(engine: engine),
            monitor: ArmingMonitorStub()
        )
        manager.overrideCurrentEngine(engine, type: .avAudioEngine, format: .flac)
        let negotiator = ArmingNegotiatorSpy()
        let profiles = ArmingLoudnessProfileStub()
        let controller = PlaybackController(
            sessionManager: ArmingSessionServiceStub(),
            formatDetectionManager: ArmingFormatTableStub(
                infos: formats ?? Dictionary(uniqueKeysWithValues: tracks.map { ($0.url, Self.fileInfo($0)) })
            ),
            validator: BitPerfectValidator(),
            stateManager: stateManager,
            queueManager: queueManager,
            engineManager: manager,
            progressTimer: ProgressTimerManager(),
            uiState: uiState,
            diagnosticsHandler: { _, _ in },
            negotiator: negotiator
        )
        controller.setLoudnessProfileProvider(profiles)
        queueManager.enqueue(tracks: tracks)
        _ = queueManager.setCurrentTrack(tracks[0])
        return ArmingHarness(
            controller: controller,
            stateManager: stateManager,
            queueManager: queueManager,
            uiState: uiState,
            engine: engine,
            engineManager: manager,
            negotiator: negotiator,
            profiles: profiles
        )
    }

    /// A harness playing the first track of `scenario`'s pair, so the successor is armed once.
    private func armedHarness(_ scenario: ArmingScenario, gapless: Bool, declines: Bool = false) async throws -> ArmingHarness {
        let tracks = scenario.pair.specs.enumerated().map { Self.makeTrack(name: "arm-\($0.offset)", spec: $0.element) }
        let harness = makeHarness(
            tracks: tracks,
            configuration: AudioEngineConfiguration.default
                .with(transitionMode: scenario.mode)
                .with(crossfadeDuration: scenario.crossfadeDuration)
                .with(enableGapless: gapless)
        )
        harness.engine.declinesArming = declines
        harness.engine.durationValue = tracks[0].duration
        if let fadeOut = scenario.fadeOutSeconds, let fadeIn = scenario.fadeInSeconds {
            for track in tracks {
                harness.profiles.profiles[track.id] = Self.profile(trackID: track.id, fadeOut: fadeOut, fadeIn: fadeIn)
            }
        }
        try await harness.controller.play(track: Self.displayTrack(from: tracks[0]), queueEntry: tracks[0])
        return harness
    }

    // MARK: P-PLY-09

    /// P-PLY-09: turning gapless off removes only the boundaries (an overlap of zero) and keeps an
    /// armed overlap, however the pair, the mode and the analysis came to plan it. A start with
    /// gapless already off arms the same overlap and no boundary. Completion never crosses a
    /// boundary or an armed overlap with a crossfade of its own.
    func testGaplessOffRemovesOnlyBoundariesWhateverPlannedThem() async {
        let rates = PropertyHitRates(["boundary", "overlap", "smartAnalysed", "smartAlbumNeighbors"], minimumShare: 0.1)
        await forAll(cases: 60, { generator in Self.scenario(using: &generator) }, { scenario in
            let armed = try await self.armedHarness(scenario, gapless: true)
            try require(armed.engine.scheduledTransitions.count == 1, "\(armed.engine.scheduledTransitions.count) arms with gapless on")
            let overlap = armed.engine.scheduledTransitions[0].overlap
            try require(!armed.controller.shouldCrossfadeAtCompletion, "completion would crossfade over an armed handover")

            await armed.engineManager.updateConfiguration(armed.engineManager.configuration.with(enableGapless: false))
            await armed.controller.refreshPreparedTransition()
            if overlap > 0 {
                try require(armed.engine.invalidateCallCount == 0, "gapless off dropped an armed overlap of \(overlap)s")
            } else {
                try require(armed.engine.invalidateCallCount == 1, "gapless off kept an armed boundary")
            }
            try require(armed.engine.scheduledTransitions.count == 1, "the refresh armed again")
            try require(!armed.controller.shouldCrossfadeAtCompletion, "completion would crossfade after gapless was turned off")

            let started = try await self.armedHarness(scenario, gapless: false)
            try require(
                started.engine.scheduledTransitions.map(\.overlap) == (overlap > 0 ? [overlap] : []),
                "with gapless off at the start, \(started.engine.scheduledTransitions.map(\.overlap)) armed, \(overlap)s planned"
            )
            try require(!started.controller.shouldCrossfadeAtCompletion, "completion would crossfade with gapless off at the start")

            rates.beginCase()
            rates.hit("boundary", when: overlap == 0)
            rates.hit("overlap", when: overlap > 0)
            rates.hit("smartAnalysed", when: scenario.mode == .smart && scenario.fadeOutSeconds != nil)
            rates.hit("smartAlbumNeighbors", when: scenario.mode == .smart && scenario.pair == .albumNeighbors)
        })
        rates.assertReached()
    }

    // MARK: P-PLY-10

    /// P-PLY-10: when the engine does not arm an overlap, completion crossfades by the configured
    /// duration; a boundary the engine did not arm still starts normally.
    func testADeclinedOverlapCrossfadesAtCompletionAndADeclinedBoundaryDoesNot() async {
        let rates = PropertyHitRates(["declinedOverlap", "declinedBoundary"], minimumShare: 0.2)
        await forAll(cases: 60, { generator in Self.scenario(using: &generator) }, { scenario in
            let reference = try await self.armedHarness(scenario, gapless: true)
            try require(reference.engine.scheduledTransitions.count == 1, "the reference armed \(reference.engine.scheduledTransitions.count) times")
            let overlap = reference.engine.scheduledTransitions[0].overlap

            let declined = try await self.armedHarness(scenario, gapless: true, declines: true)
            try require(
                declined.engine.scheduledTransitions.map(\.overlap) == [overlap],
                "the declining engine was asked for \(declined.engine.scheduledTransitions.map(\.overlap)), the reference armed \(overlap)s"
            )
            let expected = overlap > 0 && scenario.crossfadeDuration > 0
            try require(
                declined.controller.shouldCrossfadeAtCompletion == expected,
                "completion crossfade \(declined.controller.shouldCrossfadeAtCompletion), expected \(expected) for a declined \(overlap)s handover"
            )
            rates.beginCase()
            rates.hit("declinedOverlap", when: overlap > 0)
            rates.hit("declinedBoundary", when: overlap == 0)
        })
        rates.assertReached()
    }

    /// P-PLY-10: the re-arm decision is placed by the overlap the engine armed, not the one that
    /// was asked for. A change of the crossfade duration re-arms a successor whose armed overlap
    /// is still ahead, even where the requested overlap would already be sounding, and keeps one
    /// whose armed overlap may be sounding.
    func testTheRearmWindowFollowsTheOverlapTheEngineArmed() async {
        let rates = PropertyHitRates(["inside", "outside"], minimumShare: 0.3)
        await forAll(cases: 40, { generator in
            let requested: TimeInterval = [2, 3, 4, 6].pick(using: &generator)
            let cap = Double(Int.random(in: 1 ... Int((requested - 1) * 2), using: &generator)) / 2
            return ArmingCapCase(requested: requested, cap: cap, insideArmedWindow: Bool.random(using: &generator))
        }, { input in
            let tracks = [
                Self.makeTrack(name: "cap-0", spec: ArmingTrackSpec(album: "A", disc: 1, number: 1)),
                Self.makeTrack(name: "cap-1", spec: ArmingTrackSpec(album: "A", disc: 1, number: 2)),
            ]
            let harness = self.makeHarness(
                tracks: tracks,
                configuration: AudioEngineConfiguration.default
                    .with(transitionMode: .crossfade)
                    .with(crossfadeDuration: input.requested)
            )
            harness.engine.durationValue = tracks[0].duration
            harness.engine.armedOverlapCap = input.cap
            try await harness.controller.play(track: Self.displayTrack(from: tracks[0]), queueEntry: tracks[0])
            try require(harness.engine.scheduledTransitions.count == 1, "\(harness.engine.scheduledTransitions.count) arms")

            // The armed window ends one safety margin after the armed overlap.
            let margin = PlaybackController.rearmSafetyMargin
            let remaining = input.insideArmedWindow ? input.cap + margin - 0.3 : input.cap + margin + 0.5
            harness.engine.currentTimeValue = tracks[0].duration - remaining
            await harness.engineManager.updateConfiguration(
                harness.engineManager.configuration.with(crossfadeDuration: input.requested + 1)
            )
            await harness.controller.refreshPreparedTransitionAfterTransitionChange()

            try require(
                harness.engine.scheduledTransitions.count == (input.insideArmedWindow ? 1 : 2),
                "\(harness.engine.scheduledTransitions.count) arms with \(remaining)s left, armed overlap \(input.cap)s"
            )
            rates.beginCase()
            rates.hit("inside", when: input.insideArmedWindow)
            rates.hit("outside", when: !input.insideArmedWindow)
        })
        rates.assertReached()
    }

    // MARK: P-PLY-11

    /// P-PLY-11: a start plans its handover from the track it starts, not from the queue's current
    /// track, which the queue commits only afterwards. Whichever entry the queue still holds, the
    /// successor armed and the overlap planned equal what a committed start plans, and a smart
    /// handover is gapless exactly for consecutive tracks of one album and disc.
    func testAStartPlansFromTheTrackItStartsNotFromTheQueuesCurrentTrack() async {
        let rates = PropertyHitRates(["albumNeighbors", "notNeighbors"], minimumShare: 0.2)
        await forAll(cases: 40, { generator in Self.queueCase(using: &generator) }, { input in
            let tracks = input.specs.enumerated().map { Self.makeTrack(name: "plan-\($0.offset)", spec: $0.element) }
            var armed: [[String]] = []
            var overlaps: [TimeInterval] = []
            for current in [input.queueCurrent, input.started] {
                let harness = self.makeHarness(
                    tracks: tracks,
                    configuration: AudioEngineConfiguration.default
                        .with(transitionMode: .smart)
                        .with(crossfadeDuration: input.crossfadeDuration)
                )
                _ = harness.queueManager.setCurrentTrack(tracks[current])
                harness.engine.durationValue = tracks[input.started].duration
                try await harness.controller.play(
                    track: Self.displayTrack(from: tracks[input.started]),
                    queueEntry: tracks[input.started]
                )
                armed.append(harness.engine.scheduledTransitions.map { "\($0.url.lastPathComponent) \($0.overlap)" })
                overlaps = harness.engine.scheduledTransitions.map(\.overlap)
            }
            try require(armed[0] == armed[1], "queue current \(input.queueCurrent): \(armed[0]); committed start: \(armed[1])")
            try require(armed[1].count == 1, "\(armed[1].count) arms")
            try require(
                armed[1][0].hasPrefix("plan-\(input.started + 1).flac "),
                "armed \(armed[1][0]) after plan-\(input.started)"
            )

            let from = input.specs[input.started]
            let next = input.specs[input.started + 1]
            let consecutive = from.album == next.album && from.disc == next.disc && next.number == from.number + 1
            try require((overlaps[0] == 0) == consecutive, "overlap \(overlaps[0])s for \(from) then \(next)")
            rates.beginCase()
            rates.hit("albumNeighbors", when: consecutive)
            rates.hit("notNeighbors", when: !consecutive)
        })
        rates.assertReached()
    }

    // MARK: P-PLY-14

    /// P-PLY-14: the rate an armed successor records is the rate the engine was asked to schedule
    /// at, read before the engine call. A rate that changes while the engine schedules, or after
    /// it armed, re-arms once to the final rate on the next reapply; a final rate equal to the
    /// armed one re-arms nothing; and a second reapply changes nothing.
    func testTheArmedRateIsTheRateTheEngineWasAskedToScheduleAt() async {
        let rates = PropertyHitRates(["changedDuringScheduling", "changedAfterArming", "unchanged"], minimumShare: 0.15)
        await forAll(cases: 50, { generator in Self.rateChange(using: &generator) }, { change in
            let tracks = [
                Self.makeTrack(name: "rate-0", duration: 120, spec: ArmingTrackSpec(album: "A", disc: 1, number: 1)),
                Self.makeTrack(name: "rate-1", duration: 200, spec: ArmingTrackSpec(album: "B", disc: 1, number: 1)),
            ]
            let harness = self.makeHarness(
                tracks: tracks,
                configuration: AudioEngineConfiguration.default
                    .with(transitionMode: .off)
                    .with(crossfadeDuration: 0)
                    .with(playbackRate: change.initial)
            )
            let manager = harness.engineManager
            if let during = change.duringScheduling {
                harness.engine.onScheduleTransition = {
                    await manager.updateConfiguration(manager.configuration.with(playbackRate: during))
                }
            }
            harness.engine.durationValue = tracks[0].duration
            try await harness.controller.play(track: Self.displayTrack(from: tracks[0]), queueEntry: tracks[0])
            try require(harness.engine.scheduledTransitions.count == 1, "\(harness.engine.scheduledTransitions.count) arms at the start")
            if let after = change.afterArming {
                await manager.updateConfiguration(manager.configuration.with(playbackRate: after))
            }

            await harness.controller.reapplyPlaybackParameters()
            let expectedArms = change.final == change.initial ? 1 : 2
            try require(
                harness.engine.scheduledTransitions.count == expectedArms,
                "\(harness.engine.scheduledTransitions.count) arms, expected \(expectedArms) for \(change)"
            )
            await harness.controller.reapplyPlaybackParameters()
            try require(harness.engine.scheduledTransitions.count == expectedArms, "a second reapply armed again for \(change)")

            rates.beginCase()
            rates.hit("changedDuringScheduling", when: change.duringScheduling.map { $0 != change.initial } ?? false)
            rates.hit("changedAfterArming", when: change.afterArming.map { $0 != change.initial } ?? false)
            rates.hit("unchanged", when: change.final == change.initial)
        })
        rates.assertReached()
    }

    // MARK: P-PLY-15

    /// P-PLY-15: an arming that waits on the successor's analysis and is overtaken by a newer
    /// command (stop, pause, a queue edit, a newer start) neither schedules the stale successor nor
    /// leaves the engine armed, restarted or playing against the newer command.
    func testAnArmingOvertakenByANewerCommandSchedulesNothingStale() async {
        let rates = PropertyHitRates(["stop", "pause", "queueEdit", "newerStart"], minimumShare: 0.1)
        await forAll(cases: 20, { generator in
            ArmingRace(overtaker: ArmingOvertaker.allCases.pick(using: &generator), queueLength: Int.random(in: 3 ... 5, using: &generator))
        }, { race in
            let tracks = (0 ..< race.queueLength).map {
                Self.makeTrack(name: "race-\($0)", spec: ArmingTrackSpec(album: "Album \($0)", disc: 1, number: 1))
            }
            let harness = self.makeHarness(
                tracks: tracks,
                configuration: AudioEngineConfiguration.default.with(transitionMode: .off).with(crossfadeDuration: 0)
            )
            let profiles = ArmingSuspendingLoudnessProvider()
            harness.controller.setLoudnessProfileProvider(profiles)
            profiles.suspendedTrackID = tracks[1].id
            let start = Task { @MainActor in
                try await harness.controller.play(track: Self.displayTrack(from: tracks[0]), queueEntry: tracks[0])
            }
            let suspended = await profiles.waitUntilSuspended()
            guard suspended else {
                // Nothing asked for the successor's analysis: release whatever is waiting and fail.
                start.cancel()
                profiles.release()
                _ = await start.result
                throw PropertyViolation(description: "the start never asked for the successor's analysis (\(race))")
            }

            var overtakingFailure: Error?
            do {
                switch race.overtaker {
                case .stop:
                    await harness.controller.stop()
                case .pause:
                    await harness.controller.pause()
                case .queueEdit:
                    harness.queueManager.removeRemaining(at: IndexSet(integer: 0))
                    await harness.controller.refreshPreparedTransition()
                case .newerStart:
                    try await harness.controller.play(track: Self.displayTrack(from: tracks[1]), queueEntry: tracks[1])
                }
            } catch {
                overtakingFailure = error
            }
            // The stale lookup is always released, so a failure cannot leave the start waiting.
            profiles.release()
            _ = await start.result
            if let overtakingFailure { throw overtakingFailure }

            let scheduled = harness.engine.scheduledTransitions.map(\.url)
            switch race.overtaker {
            case .stop:
                try require(scheduled.isEmpty, "a stale arming scheduled \(scheduled.count) after stop")
                try require(harness.stateManager.currentState == .stopped, "the transport is \(harness.stateManager.currentState) after stop")
            case .pause:
                try require(scheduled.isEmpty, "a stale arming scheduled \(scheduled.count) after pause")
                try require(harness.stateManager.currentState.isPaused, "the transport is \(harness.stateManager.currentState) after pause")
                let playing = await harness.engine.isPlaying
                try require(!playing, "the engine plays after pause")
            case .queueEdit:
                try require(scheduled == [tracks[2].url], "armed \(scheduled.map(\.lastPathComponent)) after the successor was removed")
            case .newerStart:
                try require(scheduled == [tracks[2].url], "armed \(scheduled.map(\.lastPathComponent)) after a newer start of the second track")
                try require(harness.uiState.currentTrack?.id == tracks[1].id, "the newer start does not own the transport")
            }
            rates.beginCase()
            rates.hit(String(describing: race.overtaker), when: true)
        })
        rates.assertReached()
    }

    // MARK: P-PLY-17

    /// P-PLY-17: a crossfade keeps the output session as it is, so a target that asks the session
    /// for another rate or channel count starts through a normal start, which negotiates the
    /// output for the target, and the engine never crossfades across it. A target with the same
    /// request crossfades with no new negotiation.
    func testACrossfadeAcrossAnotherOutputRequestStartsTheTargetThroughNegotiation() async {
        let rates = PropertyHitRates(["sameRequest", "rateChange", "channelChange"], minimumShare: 0.15)
        await forAll(cases: 50, { generator in
            let sampleRates: [Double] = [44_100, 48_000, 88_200, 96_000]
            let channelCounts: [UInt8] = [1, 2, 6]
            let firstRate = sampleRates.pick(using: &generator)
            let firstChannels = channelCounts.pick(using: &generator)
            let same = Int.random(in: 0 ..< 5, using: &generator) < 2
            return ArmingFormatPair(
                firstRate: firstRate,
                firstChannels: firstChannels,
                secondRate: same ? firstRate : sampleRates.pick(using: &generator),
                secondChannels: same ? firstChannels : channelCounts.pick(using: &generator)
            )
        }, { input in
            let tracks = [
                Self.makeTrack(name: "format-0", spec: ArmingTrackSpec(album: "A", disc: 1, number: 1)),
                Self.makeTrack(name: "format-1", spec: ArmingTrackSpec(album: "A", disc: 1, number: 2)),
            ]
            let harness = self.makeHarness(
                tracks: tracks,
                configuration: AudioEngineConfiguration.default.with(crossfadeDuration: 3),
                formats: [
                    tracks[0].url: Self.fileInfo(tracks[0], rate: input.firstRate, channels: input.firstChannels),
                    tracks[1].url: Self.fileInfo(tracks[1], rate: input.secondRate, channels: input.secondChannels),
                ]
            )
            harness.engine.durationValue = tracks[0].duration
            try await harness.controller.play(track: Self.displayTrack(from: tracks[0]), queueEntry: tracks[0])
            let requestsBefore = harness.negotiator.preparedRequests.count
            let loadsBefore = harness.engine.loadedURLs.count

            try await harness.controller.crossfade(to: tracks[1], displayTrack: Self.displayTrack(from: tracks[1]))

            if input.changesTheRequest {
                try require(harness.engine.crossfadeCalls.isEmpty, "the engine crossfaded across \(input)")
                try require(harness.engine.loadedURLs.count == loadsBefore + 1, "the target was not loaded by a start for \(input)")
                try require(harness.engine.loadedURLs.last == tracks[1].url, "another file was loaded for \(input)")
                try require(harness.negotiator.preparedRequests.count == requestsBefore + 1, "the output was not negotiated for \(input)")
                let request = harness.negotiator.preparedRequests.last
                try require(request?.sampleRate == input.secondRate, "negotiated \(String(describing: request?.sampleRate)) Hz for \(input)")
                try require(request?.channelCount == Int(input.secondChannels), "negotiated \(String(describing: request?.channelCount)) channels for \(input)")
            } else {
                try require(harness.engine.crossfadeCalls.map(\.url) == [tracks[1].url], "the same request did not crossfade for \(input)")
                try require(harness.negotiator.preparedRequests.count == requestsBefore, "the same request negotiated again for \(input)")
                try require(harness.engine.loadedURLs.count == loadsBefore, "the same request reloaded for \(input)")
            }
            rates.beginCase()
            rates.hit("sameRequest", when: !input.changesTheRequest)
            rates.hit("rateChange", when: input.firstRate != input.secondRate)
            rates.hit("channelChange", when: input.firstChannels != input.secondChannels)
        })
        rates.assertReached()
    }
}

@MainActor
private struct ArmingHarness {
    let controller: PlaybackController
    let stateManager: PlaybackStateManager
    let queueManager: AudioQueueManager
    let uiState: AudioUIState
    let engine: ArmingEngineStub
    let engineManager: AudioEngineManager
    let negotiator: ArmingNegotiatorSpy
    let profiles: ArmingLoudnessProfileStub
}

@MainActor
private final class ArmingSessionServiceStub: AudioSessionService {
    private(set) var preferredSampleRates: [Double] = []
    private(set) var eventLog: [String] = []
    private(set) var nowPlayingInfos: [[String: Any]] = []
    private var sessionActive = false

    func configureAudioSession() async throws {}

    func activateAudioSession() async throws {
        sessionActive = true
        eventLog.append("activateAudioSession")
    }

    func setPreferredSampleRate(_ sampleRate: Double) async {
        preferredSampleRates.append(sampleRate)
        eventLog.append("setPreferredSampleRate")
    }

    func setPreferredIOBufferDuration(_: TimeInterval) async {
        eventLog.append("setPreferredIOBufferDuration")
    }

    func setPreferredOutputChannels(_: Int) async {
        eventLog.append("setPreferredOutputChannels")
    }

    var currentIOBufferDuration: TimeInterval { get async { 0.0116 } }

    /// Reports the last preferred rate as settled, so negotiation matches
    /// without settle windows and the tests stay about the controller.
    func outputSnapshot() async -> AudioSessionOutputSnapshot {
        eventLog.append("outputSnapshot")
        return AudioSessionOutputSnapshot(
            isActive: sessionActive,
            sampleRate: preferredSampleRates.last ?? 48_000,
            channels: 2,
            ioBufferDuration: 0.0116,
            outputLatency: 0.01,
            otherAudioPlaying: false,
            secondaryAudioShouldBeSilenced: false,
            routePortType: "USBAudio"
        )
    }

    func deactivateAudioSession() async throws {
        sessionActive = false
        eventLog.append("deactivateAudioSession")
    }

    var isSessionActive: Bool { get async { sessionActive } }
    var currentRoute: String { get async { "Stub Route" } }
    var isBackgroundAudioEnabled: Bool { get async { true } }

    func handleInterruption(_: AudioInterruptionType) async {}
    func handleRouteChange(_: AudioRouteChange) async {}

    func updateNowPlayingInfo(_ info: [String: Any]) async {
        nowPlayingInfos.append(info)
        eventLog.append("updateNowPlayingInfo")
    }

    func clearNowPlayingInfo() async {
        eventLog.append("clearNowPlayingInfo")
    }

    func enableRemoteCommands() async {}
    func disableRemoteCommands() async {}

    func getAvailableOutputs() async -> [AudioDevice] { [] }
    func setPreferredOutput(_: AudioDevice) async throws {}
}

/// Answers no analysis; the lookup for `suspendedTrackID` waits until
/// `release()`, so a test can act while a start or an arming is mid-flight.
@MainActor
private final class ArmingSuspendingLoudnessProvider: LoudnessProfileProviding {
    var suspendedTrackID: UUID?
    private var continuation: CheckedContinuation<Void, Never>?

    func loudnessProfile(forTrack id: UUID) async -> TrackLoudnessProfile? {
        guard id == suspendedTrackID else { return nil }
        suspendedTrackID = nil
        await withCheckedContinuation { continuation in
            self.continuation = continuation
        }
        return nil
    }

    /// Whether a lookup reached the gate within `timeout`. A regression that never asks for the
    /// successor's analysis then fails the test instead of hanging it.
    func waitUntilSuspended(timeout: Duration = .seconds(5)) async -> Bool {
        let clock = ContinuousClock()
        let deadline = clock.now.advanced(by: timeout)
        while continuation == nil {
            guard clock.now < deadline else { return false }
            try? await Task.sleep(for: .milliseconds(2))
        }
        return true
    }

    func release() {
        let suspended = continuation
        continuation = nil
        suspended?.resume()
    }
}

@MainActor
private final class ArmingLoudnessProfileStub: LoudnessProfileProviding {
    var profiles: [UUID: TrackLoudnessProfile] = [:]

    func loudnessProfile(forTrack id: UUID) async -> TrackLoudnessProfile? {
        profiles[id]
    }
}

/// Records what the controller asks of output negotiation and answers with a
/// fixed matched result, so the ordering contract is observable without
/// settle windows.
@MainActor
private final class ArmingNegotiatorSpy: OutputNegotiating {
    struct VerifyCall: Equatable {
        let request: OutputRequest
        let allowSettling: Bool
    }

    private(set) var preparedRequests: [OutputRequest] = []
    private(set) var verifyCalls: [VerifyCall] = []
    private(set) var releaseCount = 0
    let result = OutputNegotiationResult(
        outcome: .matched,
        sessionSampleRate: 48_000,
        sessionChannels: 2,
        ioBufferDuration: 0.0107,
        otherAudioPlaying: false,
        attempts: 0,
        settledAfter: 0,
        failureReasons: []
    )

    func prepare(_ request: OutputRequest) async {
        preparedRequests.append(request)
    }

    func verify(_ request: OutputRequest, allowSettling: Bool) async -> OutputNegotiationResult {
        verifyCalls.append(VerifyCall(request: request, allowSettling: allowSettling))
        return result
    }

    func release() async {
        releaseCount += 1
    }
}

/// Answers each URL with its own format; unknown URLs fail as missing.
private actor ArmingFormatTableStub: FormatDetectionService {
    let infos: [URL: AudioFileInfo]

    init(infos: [URL: AudioFileInfo]) {
        self.infos = infos
    }

    func detectFormat(at url: URL) async throws -> AudioFileInfo {
        guard let info = infos[url] else { throw DetectionError.fileNotFound(url) }
        return info
    }

    func validateFile(at url: URL) async -> Bool {
        infos[url] != nil
    }

    func isFormatSupported(_: AudioFormat) -> Bool {
        true
    }

    func getFormatCapabilities(_: AudioFormat) -> FormatCapabilities? {
        nil
    }
}

@MainActor
private final class ArmingMonitorStub: AudioPerformanceMonitoring {
    var metricsPublisher: AnyPublisher<AudioMetrics, Never> { Empty(completeImmediately: false).eraseToAnyPublisher() }
    var isMonitoring: Bool { get async { false } }
    func startMonitoring(updateInterval _: TimeInterval) async {}
    func stopMonitoring() async {}
    func updateMonitoringInterval(_: TimeInterval) async {}
    func getCurrentMetrics() async -> AudioMetrics { .empty }
    func getSystemAudioMetrics() async -> SystemAudioMetrics {
        SystemAudioMetrics(
            systemAudioCPU: 0,
            activeAudioSessions: 0,
            systemAudioMemory: 0,
            deviceInfo: AudioDeviceInfo(
                deviceID: "stub",
                name: "stub",
                sampleRate: 44_100,
                bitDepth: 16,
                channels: 2,
                bufferSize: 512,
                latency: 0
            ),
            interruptionCount: 0,
            audioUnitLoad: 0
        )
    }

    func attachToEngine(_: AudioEngineService) async {}
    func detachFromEngine() async {}
    var currentEngine: AudioEngineService? { get async { nil } }
    func startProfiling(duration _: TimeInterval?) async {}
    func stopProfiling() async {}
    var isProfiling: Bool { get async { false } }
}

@MainActor
private final class ArmingEngineFactoryStub: AudioEngineFactoring {
    private let engine: AudioEngineService
    private let engineType: AudioEngineType

    init(engine: AudioEngineService, engineType: AudioEngineType = .avAudioEngine) {
        self.engine = engine
        self.engineType = engineType
    }

    func selectEngineType(for _: AudioFormat, configuration _: AudioEngineConfiguration) -> AudioEngineType {
        engineType
    }

    func makeEngine(for _: AudioFormat, configuration _: AudioEngineConfiguration) async throws -> AudioEngineService {
        engine
    }
}

@MainActor
private final class ArmingEngineStub: AudioEngineService {
    struct CrossfadeCall: Sendable {
        let url: URL
        let duration: TimeInterval
        let playbackRate: Double
        let gainStage: GainStagePlan

        var gainDB: Float { gainStage.requestedDB }
    }

    var currentTimeValue: TimeInterval = 0
    var durationValue: TimeInterval = 120
    var isPlayingValue = false
    var volumeValue: Float = 1
    var stopCallCount = 0
    var pauseCallCount = 0
    /// Simulates a pause the engine stood down from because a resume landed
    /// during its fade: the engine reports that it is still playing.
    var pauseKeepsPlaying = false
    var loadedURLs: [URL] = []
    var seekPositions: [TimeInterval] = []
    struct ScheduledTransition: Sendable {
        let url: URL
        let overlap: TimeInterval
        let gainStage: GainStagePlan

        var gainDB: Float { gainStage.requestedDB }
    }

    var preparedURLs: [URL] = []
    var scheduledTransitions: [ScheduledTransition] = []
    var appliedGainStages: [GainStagePlan] = []
    /// The requests the applied plans were resolved from.
    var appliedGains: [Float] { appliedGainStages.map(\.requestedDB) }
    var preparedTransitionToConsume: PreparedTrackTransition = .none
    var crossfadeCalls: [CrossfadeCall] = []
    /// Lets controller tests plan boosts; both real engines report `false`.
    var supportsPositiveGainValue = false
    var supportsPositiveGain: Bool { supportsPositiveGainValue }
    var invalidateCallCount = 0
    /// Holds a crossfade inside the engine, as a rendering ramp does, until
    /// the test advances it.
    var crossfadeClock: ControlledTestClock?
    var seekError: (any Error)?
    var playError: (any Error)?

    var currentTime: TimeInterval { get async { currentTimeValue } }
    var duration: TimeInterval { get async { durationValue } }
    var isPlaying: Bool { get async { isPlayingValue } }
    var volume: Float { get async { volumeValue } }
    var audioFormat: AudioFormat? { get async { .flac } }

    func load(url: URL) async throws {
        loadedURLs.append(url)
    }

    func play() async throws {
        if let playError {
            throw playError
        }
        isPlayingValue = true
    }

    func pause() async {
        pauseCallCount += 1
        if !pauseKeepsPlaying {
            isPlayingValue = false
        }
    }

    func stop() async {
        stopCallCount += 1
        isPlayingValue = false
    }

    func seek(to time: TimeInterval) async throws {
        seekPositions.append(time)
        if let seekError {
            throw seekError
        }
        currentTimeValue = time
    }

    func setVolume(_ volume: Float) async {
        volumeValue = volume
    }

    func setPlaybackRate(_: Double) async {}

    func applyGainStage(_ plan: GainStagePlan) async {
        appliedGainStages.append(plan)
    }

    func configure(with _: AudioEngineConfiguration) async throws {}

    func prepareNext(url: URL) async {
        preparedURLs.append(url)
    }

    /// Runs once inside the next `scheduleTransition`, as a change that
    /// lands while the engine schedules.
    var onScheduleTransition: (@MainActor () async -> Void)?
    /// Models the native engine's report of what it armed: by default the
    /// requested overlap; `declinesArming` is a fallback (nothing armed),
    /// `armedOverlapCap` a shortened overlap.
    var declinesArming = false
    var armedOverlapCap: TimeInterval?
    private var armedOverlap: TimeInterval?

    var armedTransitionOverlap: TimeInterval? {
        get async { armedOverlap }
    }

    func scheduleTransition(to url: URL, overlap: TimeInterval, gainStage: GainStagePlan) async {
        preparedURLs.append(url)
        scheduledTransitions.append(ScheduledTransition(url: url, overlap: overlap, gainStage: gainStage))
        armedOverlap = declinesArming ? nil : min(overlap, armedOverlapCap ?? overlap)
        if let hook = onScheduleTransition {
            onScheduleTransition = nil
            await hook()
        }
    }

    func consumePreparedTransition(to _: URL) async -> PreparedTrackTransition {
        defer { preparedTransitionToConsume = .none }
        return preparedTransitionToConsume
    }

    func invalidatePreparedTransition() async {
        invalidateCallCount += 1
        armedOverlap = nil
    }

    /// The handler the controller installed last.
    private(set) var completionHandler: (() -> Void)?

    func setCompletionHandler(_ handler: @escaping () -> Void) {
        completionHandler = handler
    }

    func crossfade(to url: URL, duration: TimeInterval, playbackRate: Double, gainStage: GainStagePlan) async throws {
        crossfadeCalls.append(
            CrossfadeCall(url: url, duration: duration, playbackRate: playbackRate, gainStage: gainStage)
        )
        if let crossfadeClock {
            try await crossfadeClock.sleep(for: .seconds(1))
        }
        currentTimeValue = 0
        isPlayingValue = true
    }

    var metricsAvailability: AudioMetricsAvailability { .available }

    func availableMetrics() async -> AudioMetrics? {
        .empty
    }

    func collectMetrics() async {}
}
