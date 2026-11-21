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

    private func makeHarness(
        _ engineType: AudioEngineType, rates: [Double] = [44_100, 44_100, 44_100],
        sourceDuration: TimeInterval = 20,
        targetDuration: TimeInterval = 20,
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
