@testable import Fonic_HiFi
import AVFoundation
import MediaPlayer
import XCTest

/// Real facade -> queue -> controller -> adapter transitions. Fade timing and
/// optional artwork latency are controlled; audio and metadata publication are real.
@MainActor
final class CrossfadeIntegrationTests: XCTestCase {
    func testNativePauseSeekAndReplacementAtControlledFadeStages() async throws {
        try await exerciseCancellation(engineType: .avAudioEngine, steps: 4)
    }

    func testAudioKitPauseSeekAndReplacementAtControlledFadeStages() async throws {
        try await exerciseCancellation(engineType: .audioKitEngine, steps: 10)
    }

    func testNativeCommitAndNaturalCompletionAdvanceExactlyOnce() async throws {
        try await exerciseCompletion(engineType: .avAudioEngine, steps: 4)
    }

    func testAudioKitCommitAndNaturalCompletionAdvanceExactlyOnce() async throws {
        try await exerciseCompletion(engineType: .audioKitEngine, steps: 10)
    }

    func testCancellationAfterCommitKeepsTargetMetadata() async throws {
        for type in AudioEngineType.allCases {
            let artworkClock = ControlledTestClock()
            var holdArtwork = false
            let harness = try await makeHarness(type, artworkDataProvider: { _ in
                if holdArtwork { try? await artworkClock.sleep(for: .seconds(1)) }
                return nil
            })
            holdArtwork = true
            harness.setSleeper { _ in try Task.checkCancellation() }
            let transition = Task { try await harness.facade.playNext() }
            try await artworkClock.waitUntilSleeperCount()
            XCTAssertEqual(harness.facade.queueManager.currentTrack?.id, harness.tracks[1].id)
            transition.cancel()
            _ = await transition.result
            holdArtwork = false
            await assertCoherent(harness, track: harness.tracks[1], playing: true)
            await harness.facade.shutdown()
        }
    }

    func testTargetEndingDuringFadeAdvancesExactlyOnce() async throws {
        for type in AudioEngineType.allCases {
            let harness = try await makeHarness(type, targetDuration: 0.02)
            try await harness.facade.playNext()
            await waitUntil { harness.facade.queueManager.currentTrack?.id == harness.tracks[2].id }
            XCTAssertEqual(harness.facade.queueManager.history.filter { $0.id == harness.tracks[1].id }.count, 1)
            await assertCoherent(harness, track: harness.tracks[2], playing: true)
            await harness.facade.shutdown()
        }
    }

    /// Crossfade mode used to start the fade from the completion callback,
    /// after the outgoing track had ended. On the native engine the outgoing
    /// end and the incoming start now sound together before the boundary.
    func testNativeCrossfadeModeOverlapsTheOutgoingEndOnAutomaticAdvance() async throws {
        // Generous bounds: the source is long enough that the re-plan below
        // always finds the handover silent, and every wait allows for a
        // loaded machine.
        let harness = try await makeHarness(.avAudioEngine, sourceDuration: 6)
        let adapter = try XCTUnwrap(harness.engine as? AVAudioEngineAdapter)
        // Arm against a rendering source: a duration change re-plans the
        // armed handover while it is still silent.
        let clock = ContinuousClock()
        let renderDeadline = clock.now + .seconds(5)
        var rendered: TimeInterval = 0
        while rendered < 0.05, clock.now < renderDeadline {
            rendered = await harness.engine.currentTime
            try await Task.sleep(for: .milliseconds(5))
        }
        await harness.facade.updateCrossfadeDuration(0.5)
        XCTAssertEqual(adapter.preparedOverlapForTesting ?? -1, 0.5, accuracy: 0.001)

        // Place both starts on one clock from the engine's own positions: the
        // outgoing end from its last position while it still played, the
        // incoming start from its position once it owns the engine. A
        // completion-time crossfade would start the incoming track after the
        // outgoing end. (The gain ramp is main-actor paced; the adapter tests
        // cover its weights.)
        let sourceDuration = harness.tracks[0].duration
        var sourceEnd: ContinuousClock.Instant?
        var incomingStart: ContinuousClock.Instant?
        let advanceDeadline = clock.now + .seconds(15)
        while incomingStart == nil, clock.now < advanceDeadline {
            let now = clock.now
            let position = await harness.engine.currentTime
            if adapter.currentFileURLForTesting == harness.tracks[0].url, position < sourceDuration - 0.05 {
                sourceEnd = now + .milliseconds(Int(((sourceDuration - position) * 1_000).rounded()))
            } else if adapter.currentFileURLForTesting == harness.tracks[1].url {
                incomingStart = now - .milliseconds(Int((position * 1_000).rounded()))
            }
            try await Task.sleep(for: .milliseconds(2))
        }
        let end = try XCTUnwrap(sourceEnd)
        let start = try XCTUnwrap(incomingStart)
        XCTAssertLessThan(start, end - .milliseconds(200), "the incoming track started before the outgoing one ended")
        await waitUntil(seconds: 10) { harness.facade.queueManager.currentTrack?.id == harness.tracks[1].id }
        XCTAssertEqual(harness.facade.queueManager.history.filter { $0.id == harness.tracks[0].id }.count, 1)
        await assertCoherent(harness, track: harness.tracks[1], playing: true)
        await harness.facade.shutdown()
    }

    func testMixedRatesInBothDirectionsKeepEngineQueueAndMetadataCoherent() async throws {
        for type in AudioEngineType.allCases {
            for rates in [(44_100.0, 48_000.0), (48_000.0, 44_100.0)] {
                let harness = try await makeHarness(type, rates: [rates.0, rates.1, rates.0])
                // Use the actual clock here: native explicitly falls back to
                // load/start; AudioKit's own mixer must negotiate both rates.
                try await harness.facade.playNext()
                await assertCoherent(harness, track: harness.tracks[1], playing: true)
                let evidence = await harness.engine.playbackFormatEvidence()
                XCTAssertEqual(evidence?.loadedSampleRate, rates.1)
                try await harness.facade.playNext()
                await assertCoherent(harness, track: harness.tracks[2], playing: true)
                await harness.facade.shutdown()
            }
        }
    }

    func testEvidenceReportsCrossfadeOnlyWhileTheTransitionRenders() async throws {
        for type in AudioEngineType.allCases {
            let harness = try await makeHarness(type)
            let clock = ControlledTestClock()
            harness.setSleeper { try await clock.sleep(for: $0) }
            let steps = type == .avAudioEngine ? 4 : 10

            let before = await harness.engine.playbackFormatEvidence()
            XCTAssertEqual(before?.crossfadeActive, false, "\(type)")

            let transition = Task { try await harness.facade.playNext() }
            for step in 0 ..< steps {
                try await clock.waitUntilSleeperCount()
                if step == 0 {
                    let during = await harness.engine.playbackFormatEvidence()
                    XCTAssertEqual(during?.crossfadeActive, true, "\(type)")
                }
                clock.advance(by: type == .avAudioEngine ? .milliseconds(50) : .milliseconds(20))
            }
            try await transition.value
            await assertCoherent(harness, track: harness.tracks[1], playing: true)

            let after = await harness.engine.playbackFormatEvidence()
            XCTAssertEqual(after?.crossfadeActive, false, "\(type)")
            XCTAssertEqual(after?.appliedGainDB, 0, "\(type)")
            await harness.facade.shutdown()
        }
    }

    func testNativeCrossfadeIsAmplitudeSafeWithHeadroomOn() async throws {
        let ramp = try await nativeCrossfadeVolumes(headroomSettings: [true])
        assertNativeRampWeights(ramp, headroomEnabled: true)
    }

    func testNativeCrossfadeIsUnchangedWithHeadroomOff() async throws {
        // On and off again: the setting reaches the engine both ways.
        let ramp = try await nativeCrossfadeVolumes(headroomSettings: [true, false])
        assertNativeRampWeights(ramp, headroomEnabled: false)
    }

    func testNativeOverlapRampIsAmplitudeSafeWithHeadroomOn() async throws {
        let ramp = try await nativeOverlapVolumes(headroomSettings: [true])
        assertNativeRampWeights(ramp, headroomEnabled: true)
    }

    func testNativeOverlapRampIsUnchangedWithHeadroomOff() async throws {
        let ramp = try await nativeOverlapVolumes(headroomSettings: [true, false])
        assertNativeRampWeights(ramp, headroomEnabled: false)
    }

    /// AudioKit's crossfade is linear, which already sums to one; headroom
    /// does not change its curve.
    func testAudioKitCrossfadeStaysLinearWithHeadroomOn() async throws {
        let harness = try await makeHarness(.audioKitEngine)
        let adapter = try XCTUnwrap(harness.engine as? AudioKitEngineAdapter)
        await harness.facade.updateHeadroomEnabled(true)
        XCTAssertTrue(harness.facade.isHeadroomEnabled)
        let clock = ControlledTestClock()
        harness.setSleeper { try await clock.sleep(for: $0) }

        let transition = Task { try await harness.facade.playNext() }
        let steps = 10
        for step in 1 ... steps {
            try await clock.waitUntilSleeperCount()
            let gains = adapter.chainOutputGainsForTesting
            let progress = Float(step) / Float(steps)
            XCTAssertEqual(gains.active, 1 - progress, accuracy: 1e-6, "step \(step)")
            XCTAssertEqual(gains.inactive, progress, accuracy: 1e-6, "step \(step)")
            clock.advance(by: .milliseconds(20))
        }
        try await transition.value
        await assertCoherent(harness, track: harness.tracks[1], playing: true)
        await harness.facade.shutdown()
    }

    /// Raise Quiet Tracks and Headroom, set the way Settings sets them, reach
    /// the native chains: the sounding chain's limiter takes the boost and its
    /// gain node the headroom, and the armed successor is re-armed with its
    /// own raised plan. Turning both off returns both chains to unity.
    func testNativeRaiseQuietTracksAndHeadroomReachTheChains() async throws {
        let harness = try await makeHarness(.avAudioEngine, replayGainDB: 4.5)
        let adapter = try XCTUnwrap(harness.engine as? AVAudioEngineAdapter)
        // Engaging the sounding chain's limiter fades its gain node.
        adapter.setTransportFadeSleeperForTesting { _ in }
        await harness.facade.updateReplayGainMode(.track)
        XCTAssertNotNil(adapter.preparedOverlapForTesting, "crossfade mode arms the successor")

        var evidence = await harness.engine.playbackFormatEvidence()
        XCTAssertEqual(evidence?.appliedGainDB, 0)
        XCTAssertEqual(evidence?.gainLimit, .positiveGainOff, "with the setting off a quiet track is not raised")
        var limiters = adapter.limiterStatesForTesting
        XCTAssertTrue(limiters.primary.isBypassed)
        XCTAssertTrue(limiters.secondary.isBypassed)

        await harness.facade.updatePositiveGainEnabled(true)
        evidence = await harness.engine.playbackFormatEvidence()
        XCTAssertEqual(evidence?.appliedGainDB, 4.5)
        XCTAssertEqual(evidence?.limiterEngaged, true)
        XCTAssertEqual(evidence?.gainLimit, .unknownPeak(capDB: GainStagePolicy.unknownPeakBoostCapDB))
        limiters = adapter.limiterStatesForTesting
        XCTAssertFalse(limiters.primary.isBypassed, "the sounding chain's limiter takes the boost")
        XCTAssertEqual(limiters.primary.preGainDB, 4.5, accuracy: 0.001)
        XCTAssertFalse(limiters.secondary.isBypassed, "the armed successor is re-armed raised")
        XCTAssertEqual(limiters.secondary.preGainDB, 4.5, accuracy: 0.001)
        XCTAssertEqual(adapter.chainVolumesForTesting.primary, 1, "without headroom the gain node stays at unity")

        await harness.facade.updateHeadroomEnabled(true)
        evidence = await harness.engine.playbackFormatEvidence()
        XCTAssertEqual(evidence?.headroomDB, GainStagePolicy.headroomDB)
        XCTAssertEqual(
            adapter.chainVolumesForTesting.primary,
            pow(10, GainStagePolicy.headroomDB / 20),
            accuracy: 1e-6,
            "the gain node renders the headroom"
        )
        XCTAssertEqual(adapter.limiterStatesForTesting.primary.preGainDB, 4.5, accuracy: 0.001)

        await harness.facade.updateHeadroomEnabled(false)
        await harness.facade.updatePositiveGainEnabled(false)
        evidence = await harness.engine.playbackFormatEvidence()
        XCTAssertEqual(evidence?.appliedGainDB, 0)
        XCTAssertEqual(evidence?.headroomDB, 0)
        limiters = adapter.limiterStatesForTesting
        XCTAssertTrue(limiters.primary.isBypassed)
        XCTAssertTrue(limiters.secondary.isBypassed)
        XCTAssertEqual(adapter.chainVolumesForTesting.primary, 1)
        await harness.facade.shutdown()
    }

    /// AudioKit has no limiter, so with Raise Quiet Tracks on a quiet track
    /// still plays at unity, as the Settings footer says.
    func testAudioKitKeepsAQuietTrackAtUnityWithRaiseQuietTracksOn() async throws {
        let harness = try await makeHarness(.audioKitEngine, replayGainDB: 4.5)
        let adapter = try XCTUnwrap(harness.engine as? AudioKitEngineAdapter)
        await harness.facade.updateReplayGainMode(.track)
        await harness.facade.updatePositiveGainEnabled(true)
        XCTAssertTrue(harness.facade.isPositiveGainEnabled)

        let evidence = await harness.engine.playbackFormatEvidence()
        XCTAssertEqual(evidence?.appliedGainDB, 0)
        XCTAssertEqual(evidence?.limiterEngaged, false)
        XCTAssertEqual(evidence?.gainLimit, .unsupported(.engine))
        XCTAssertEqual(adapter.chainOutputGainsForTesting.active, 1)
        await harness.facade.shutdown()
    }

    private func exerciseCancellation(engineType: AudioEngineType, steps: Int) async throws {
        for stage in [0, steps / 2, steps - 1] {
            for action in ["pause", "seek", "replace", "next"] {
                let harness = try await makeHarness(engineType)
                let clock = ControlledTestClock()
                harness.setSleeper { try await clock.sleep(for: $0) }
                let transition = Task { try await harness.facade.playNext() }
                try await clock.waitUntilSleeperCount()
                for _ in 0 ..< stage {
                    clock.advance(by: engineType == .avAudioEngine ? .milliseconds(50) : .milliseconds(20))
                    try await clock.waitUntilSleeperCount()
                }
                // Until completion, all public state still describes source.
                XCTAssertEqual(harness.facade.queueManager.currentTrack?.id, harness.tracks[0].id)
                XCTAssertEqual(harness.facade.currentTrack?.id, harness.tracks[0].id)
                switch action {
                case "pause":
                    await harness.facade.pause()
                    _ = await transition.result
                    await assertCoherent(harness, track: harness.tracks[0], playing: false)
                    try await harness.facade.resume()
                    await assertCoherent(harness, track: harness.tracks[0], playing: true)
                case "seek":
                    try await harness.facade.seek(to: 1.25)
                    _ = await transition.result
                    await assertCoherent(harness, track: harness.tracks[0], playing: true)
                    let time = await harness.engine.currentTime
                    XCTAssertEqual(time, 1.25, accuracy: 0.2)
                case "replace":
                    try await harness.facade.play(track: harness.tracks[2])
                    _ = await transition.result
                    await assertCoherent(harness, track: harness.tracks[2], playing: true)
                default:
                    // The newer next request replaces the uncommitted request;
                    // it must not skip the still-uncommitted target.
                    harness.setSleeper { _ in try Task.checkCancellation() }
                    try await harness.facade.playNext()
                    _ = await transition.result
                    await assertCoherent(harness, track: harness.tracks[1], playing: true)
                }
                await harness.facade.shutdown()
            }
        }
    }

    private func exerciseCompletion(engineType: AudioEngineType, steps: Int) async throws {
        let harness = try await makeHarness(engineType, targetDuration: 0.4)
        let clock = ControlledTestClock()
        harness.setSleeper { try await clock.sleep(for: $0) }
        let transition = Task { try await harness.facade.playNext() }
        for _ in 0 ..< steps {
            try await clock.waitUntilSleeperCount()
            clock.advance(by: engineType == .avAudioEngine ? .milliseconds(50) : .milliseconds(20))
        }
        try await transition.value
        await assertCoherent(harness, track: harness.tracks[1], playing: true)
        harness.setSleeper { _ in try Task.checkCancellation() }
        await waitUntil { harness.facade.queueManager.currentTrack?.id == harness.tracks[2].id }
        XCTAssertEqual(harness.facade.queueManager.history.filter { $0.id == harness.tracks[1].id }.count, 1)
        await assertCoherent(harness, track: harness.tracks[2], playing: true)
        await harness.facade.shutdown()
    }

    /// A manual skip's crossfade on the native engine, after the headroom
    /// setting has been set to each value in turn.
    private func nativeCrossfadeVolumes(headroomSettings: [Bool]) async throws -> RampVolumes {
        let harness = try await makeHarness(.avAudioEngine)
        let adapter = try XCTUnwrap(harness.engine as? AVAudioEngineAdapter)
        for enabled in headroomSettings {
            await harness.facade.updateHeadroomEnabled(enabled)
        }
        XCTAssertEqual(harness.facade.isHeadroomEnabled, headroomSettings.last)
        let clock = ControlledTestClock()
        harness.setSleeper { try await clock.sleep(for: $0) }
        let before = adapter.chainVolumesForTesting

        let transition = Task { try await harness.facade.playNext() }
        var steps: [(primary: Float, secondary: Float)] = []
        for _ in 0 ..< 4 {
            try await clock.waitUntilSleeperCount()
            steps.append(adapter.chainVolumesForTesting)
            clock.advance(by: .milliseconds(50))
        }
        try await transition.value
        await assertCoherent(harness, track: harness.tracks[1], playing: true)
        await harness.facade.shutdown()
        return RampVolumes(before: before, steps: steps)
    }

    /// Crossfade mode's armed overlap on the native engine, after the
    /// headroom setting has been set to each value in turn. The ramp runs on
    /// a controlled clock; the source is far longer than the test, so the
    /// boundary never commits.
    private func nativeOverlapVolumes(headroomSettings: [Bool]) async throws -> RampVolumes {
        let harness = try await makeHarness(.avAudioEngine)
        let adapter = try XCTUnwrap(harness.engine as? AVAudioEngineAdapter)
        for enabled in headroomSettings {
            await harness.facade.updateHeadroomEnabled(enabled)
        }
        XCTAssertEqual(harness.facade.isHeadroomEnabled, headroomSettings.last)
        let clock = ControlledTestClock()
        adapter.setOverlapSleeperForTesting { try await clock.sleep(for: $0) }
        // Re-arm against a rendering source, so the ramp starts on the
        // controlled clock: a duration change re-plans the armed handover.
        let wallClock = ContinuousClock()
        let renderDeadline = wallClock.now + .seconds(5)
        var rendered: TimeInterval = 0
        while rendered < 0.05, wallClock.now < renderDeadline {
            rendered = await harness.engine.currentTime
            try await Task.sleep(for: .milliseconds(5))
        }
        await harness.facade.updateCrossfadeDuration(0.5)
        XCTAssertEqual(adapter.preparedOverlapForTesting ?? -1, 0.5, accuracy: 0.001)

        // The ramp waits for the window to open.
        try await clock.waitUntilSleeperCount()
        let before = adapter.chainVolumesForTesting
        clock.advance(by: .seconds(60))
        var steps: [(primary: Float, secondary: Float)] = []
        for _ in 0 ..< 10 {
            try await clock.waitUntilSleeperCount()
            steps.append(adapter.chainVolumesForTesting)
            clock.advance(by: .milliseconds(50))
        }
        XCTAssertEqual(adapter.currentFileURLForTesting, harness.tracks[0].url, "the boundary has not committed")
        await harness.facade.shutdown()
        return RampVolumes(before: before, steps: steps)
    }

    /// The fixtures play at unity, so each chain volume is its weight. With
    /// headroom on the weights are the amplitude-safe curve: they sum to one
    /// at every step and end exactly on the incoming chain. With it off they
    /// are, bit for bit, the equal-power expression the native ramps rendered
    /// before headroom chose their curve.
    private func assertNativeRampWeights(
        _ ramp: RampVolumes,
        headroomEnabled: Bool,
        file: StaticString = #filePath,
        line: UInt = #line
    ) {
        XCTAssertEqual(ramp.before.primary, 1, "the source starts at its own gain", file: file, line: line)
        XCTAssertEqual(ramp.before.secondary, 0, "the incoming chain starts silent", file: file, line: line)
        XCTAssertFalse(ramp.steps.isEmpty, file: file, line: line)
        for (index, volumes) in ramp.steps.enumerated() {
            let progress = min(1, Double(index + 1) / Double(ramp.steps.count))
            let label = "step \(index + 1) of \(ramp.steps.count)"
            if headroomEnabled {
                let expected = TransitionPlanner.transitionWeights(progress: progress, amplitudeSafe: true)
                XCTAssertEqual(volumes.primary, expected.source, label, file: file, line: line)
                XCTAssertEqual(volumes.secondary, expected.target, label, file: file, line: line)
                XCTAssertEqual(
                    Double(volumes.primary) + Double(volumes.secondary),
                    1,
                    accuracy: Double(Float.ulpOfOne),
                    "the weights sum to one, \(label)",
                    file: file,
                    line: line
                )
            } else {
                XCTAssertEqual(volumes.primary.bitPattern, Float(cos(progress * .pi / 2)).bitPattern, label, file: file, line: line)
                XCTAssertEqual(volumes.secondary.bitPattern, Float(sin(progress * .pi / 2)).bitPattern, label, file: file, line: line)
            }
        }
        if headroomEnabled, let end = ramp.steps.last {
            XCTAssertEqual(end.primary, 0, "the ramp ends exactly on the incoming chain", file: file, line: line)
            XCTAssertEqual(end.secondary, 1, "the ramp ends exactly on the incoming chain", file: file, line: line)
        }
    }

    private func makeHarness(
        _ engineType: AudioEngineType, rates: [Double] = [44_100, 44_100, 44_100],
        sourceDuration: TimeInterval = 20,
        targetDuration: TimeInterval = 20,
        replayGainDB: Float? = nil,
        artworkDataProvider: PlaybackArtworkDataProvider? = nil
    ) async throws -> Harness {
        let suite = "crossfade-integration-\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defaults.set(engineType.rawValue, forKey: AudioEnginePreference.storageKey)
        let engine: any AudioEngineService = engineType == .avAudioEngine
            ? try AVAudioEngineAdapter() : AudioKitEngineAdapter()
        let facade = AudioEngineFacade(
            configuration: AudioEngineConfiguration(crossfadeDuration: 0.2),
            sessionManager: AudioSessionManager(notificationCenter: NotificationCenter()),
            engineFactory: AudioEngineFactory(preferences: defaults),
            stateManager: PlaybackStateManager(enableTransitionValidation: false),
            queueManager: AudioQueueManager(queueStateSuiteName: suite),
            playbackSettingsStore: AudioPlaybackSettingsStore(suiteName: suite),
            runtimeMonitoringEnabled: false,
            artworkDataProvider: artworkDataProvider
        )
        addTeardownBlock { @MainActor in
            await facade.shutdown()
            defaults.removePersistentDomain(forName: suite)
        }
        try await facade.initialize()
        await facade.updateCrossfadeDuration(0.2)
        facade.setCurrentEngine(engine, type: engineType, format: .wav)
        let tracks = try rates.enumerated().map { index, rate in
            let duration = switch index {
            case 0: sourceDuration
            case 1: targetDuration
            default: TimeInterval(20)
            }
            let url = try makePCMTestAudioFile(
                duration: duration, sampleRate: rate, fileExtension: "wav", testCase: self
            )
            let track = Track(url: url, title: "Transition \(index)", artist: "Fixture",
                              album: "Closeout", audioFormat: "WAV", duration: duration)
            track.sampleRate = rate
            track.replayGainTrack = replayGainDB
            return track
        }
        facade.queueManager.replaceQueue(with: tracks.map { $0.toAudioTrack() }, startIndex: 0)
        try await facade.play(track: tracks[0])
        await waitUntil { facade.currentTrack?.id == tracks[0].id }
        return Harness(facade: facade, engine: engine, tracks: tracks)
    }

    private func assertCoherent(_ harness: Harness, track: Track, playing: Bool) async {
        await waitUntil { harness.facade.currentTrack?.id == track.id }
        XCTAssertEqual(harness.activeURL, track.url)
        // Crossfade mode arms the successor on the native engine; its chain is
        // scheduled to play at the overlap and counts as a playing node.
        XCTAssertEqual(harness.playerCount, playing ? 1 + harness.armedChainCount : 0)
        XCTAssertEqual(harness.facade.currentTrack?.id, track.id)
        XCTAssertEqual(harness.facade.queueManager.currentTrack?.id, track.id)
        XCTAssertEqual(harness.facade.currentState.isPlaying, playing)
        let metadata = MPNowPlayingInfoCenter.default().nowPlayingInfo
        XCTAssertEqual(metadata?[MPMediaItemPropertyTitle] as? String, track.title)
        XCTAssertEqual(metadata?[MPMediaItemPropertyPlaybackDuration] as? Double, track.duration)
        let time = await harness.engine.currentTime
        XCTAssertEqual(harness.facade.currentState.currentTime ?? 0, time, accuracy: 0.25)
        XCTAssertEqual(metadata?[MPNowPlayingInfoPropertyElapsedPlaybackTime] as? Double ?? 0, time, accuracy: 0.25)
    }

    private func waitUntil(seconds: Int = 3, _ predicate: () -> Bool) async {
        let clock = ContinuousClock()
        let deadline = clock.now.advanced(by: .seconds(seconds))
        while !predicate(), clock.now < deadline { await Task.yield() }
        XCTAssertTrue(predicate(), "Expected transition state before deadline")
    }

    /// Source (primary) and incoming (secondary) chain volumes before a native
    /// ramp's first step and after each step.
    private struct RampVolumes {
        let before: (primary: Float, secondary: Float)
        let steps: [(primary: Float, secondary: Float)]
    }

    @MainActor
    private struct Harness {
        let facade: AudioEngineFacade
        let engine: any AudioEngineService
        let tracks: [Track]

        var activeURL: URL? {
            (engine as? AVAudioEngineAdapter)?.currentFileURLForTesting
                ?? (engine as? AudioKitEngineAdapter)?.currentFileURLForTesting
        }
        var playerCount: Int {
            (engine as? AVAudioEngineAdapter)?.activePlayerCountForTesting
                ?? (engine as? AudioKitEngineAdapter)?.activePlayerCountForTesting ?? -1
        }
        /// Native successor chains armed at a render boundary.
        var armedChainCount: Int {
            (engine as? AVAudioEngineAdapter)?.preparedOverlapForTesting == nil ? 0 : 1
        }
        func setSleeper(_ sleep: @escaping @MainActor (Duration) async throws -> Void) {
            (engine as? AVAudioEngineAdapter)?.setCrossfadeSleeperForTesting(sleep)
            (engine as? AudioKitEngineAdapter)?.setCrossfadeSleeperForTesting(sleep)
        }
    }
}
