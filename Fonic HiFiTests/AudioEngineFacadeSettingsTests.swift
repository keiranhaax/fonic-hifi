import Combine
@testable import Fonic_HiFi
import XCTest

@MainActor
final class AudioEngineFacadeSettingsTests: XCTestCase {
    func testInitializationRestoresPersistedEqualizerBeforeEngineCreation() async throws {
        let store = AudioPlaybackSettingsStore(
            defaults: makeAudioEngineFacadeDefaults("equalizer-restore")
        )
        let persistedConfiguration = try XCTUnwrap(EqualizerConfiguration.presets["Rock"])
        await store.setEqualizerConfiguration(persistedConfiguration)
        let facade = AudioEngineFacade(
            monitor: AudioMonitor(),
            playbackSettingsStore: store,
            runtimeMonitoringEnabled: false
        )
        let engine = MockAudioEngineService(supportsEqualizer: true)
        facade.setCurrentEngine(engine, type: .avAudioEngine)

        try await facade.initialize()

        XCTAssertEqual(facade.equalizerConfiguration, persistedConfiguration)
        XCTAssertEqual(engine.equalizerConfigurations.last, persistedConfiguration)
        XCTAssertEqual(
            facade.equalizerApplicationResult,
            .applied(engine: .avAudioEngine)
        )
        await facade.shutdown()
    }

    func testApplyEqualizerPersistsAndPublishesSupportedResult() async throws {
        let store = AudioPlaybackSettingsStore(
            defaults: makeAudioEngineFacadeDefaults("equalizer-supported")
        )
        let facade = AudioEngineFacade(playbackSettingsStore: store)
        let engine = MockAudioEngineService(supportsEqualizer: true)
        facade.setCurrentEngine(engine, type: .avAudioEngine)
        await Task.yield()
        let configuration = try XCTUnwrap(EqualizerConfiguration.presets["Vocal"])

        let result = await facade.applyEQ(configuration)
        let persistedConfiguration = await store.equalizerConfiguration()

        XCTAssertEqual(result, .applied(engine: .avAudioEngine))
        XCTAssertEqual(facade.equalizerApplicationResult, result)
        XCTAssertEqual(engine.equalizerConfigurations.last, configuration)
        XCTAssertEqual(persistedConfiguration, configuration)
    }

    func testApplyEqualizerPersistsAndPublishesUnsupportedResult() async throws {
        let store = AudioPlaybackSettingsStore(
            defaults: makeAudioEngineFacadeDefaults("equalizer-unsupported")
        )
        let facade = AudioEngineFacade(playbackSettingsStore: store)
        let engine = MockAudioEngineService(supportsEqualizer: false)
        facade.setCurrentEngine(engine, type: .audioKitEngine)
        await Task.yield()
        let configuration = try XCTUnwrap(EqualizerConfiguration.presets["Bass Boost"])

        let result = await facade.applyEQ(configuration)
        let persistedConfiguration = await store.equalizerConfiguration()

        XCTAssertEqual(result, .unsupported(engine: .audioKitEngine))
        XCTAssertEqual(facade.equalizerApplicationResult, result)
        XCTAssertNotNil(result.unavailableMessage)
        XCTAssertTrue(engine.equalizerConfigurations.isEmpty)
        XCTAssertEqual(persistedConfiguration, configuration)
    }

    func testExternalQueueModeChangesInvalidateFacade() {
        let queueManager = AudioQueueManager()
        let facade = AudioEngineFacade(
            sessionManager: AudioSessionManager(),
            formatDetectionManager: AudioFormatDetectionManager(),
            stateManager: PlaybackStateManager(),
            queueManager: queueManager,
            validator: BitPerfectValidator(),
            monitor: AudioMonitor(),
            playbackSettingsStore: AudioPlaybackSettingsStore(defaults: makeAudioEngineFacadeDefaults()),
        )
        var observedShuffleModes: [QueueShuffleMode] = []
        var observedRepeatModes: [QueueRepeatMode] = []
        let cancellable = facade.objectWillChange.sink {
            observedShuffleModes.append(queueManager.shuffleMode)
            observedRepeatModes.append(queueManager.repeatMode)
        }

        queueManager.shuffleMode = .random
        queueManager.repeatMode = .one

        XCTAssertEqual(observedShuffleModes, [.random, .random])
        XCTAssertEqual(observedRepeatModes, [.none, .one])
        withExtendedLifetime(cancellable) {}
    }

    func testUpdatePlaybackRatePersistsAndUpdatesEngine() async {
        let store = AudioPlaybackSettingsStore(defaults: makeAudioEngineFacadeDefaults())
        let facade = AudioEngineFacade(
            sessionManager: AudioSessionManager(),
            formatDetectionManager: AudioFormatDetectionManager(),
            stateManager: PlaybackStateManager(),
            queueManager: AudioQueueManager(),
            validator: BitPerfectValidator(),
            monitor: AudioMonitor(),
            playbackSettingsStore: store,
        )

        let engine = MockAudioEngineService()
        facade.setCurrentEngine(engine)
        var playbackRatesAtInvalidation: [Double] = []
        let cancellable = facade.objectWillChange.sink {
            playbackRatesAtInvalidation.append(facade.playbackRate)
        }

        await facade.updatePlaybackRate(1.25)

        XCTAssertEqual(facade.playbackRate, 1.25, accuracy: 0.0001)
        let storedPlaybackRate = await store.playbackRate()
        XCTAssertEqual(storedPlaybackRate, 1.25, accuracy: 0.0001)
        XCTAssertEqual(engine.playbackRates.last, 1.25)
        XCTAssertEqual(playbackRatesAtInvalidation.last ?? -1, 1.25, accuracy: 0.0001)
        withExtendedLifetime(cancellable) {}
    }

    func testUpdateReplayGainAppliesToEngine() async {
        let store = AudioPlaybackSettingsStore(defaults: makeAudioEngineFacadeDefaults())
        let facade = AudioEngineFacade(
            sessionManager: AudioSessionManager(),
            formatDetectionManager: AudioFormatDetectionManager(),
            stateManager: PlaybackStateManager(),
            queueManager: AudioQueueManager(),
            validator: BitPerfectValidator(),
            monitor: AudioMonitor(),
            playbackSettingsStore: store,
        )

        let engine = MockAudioEngineService()
        facade.setCurrentEngine(engine)
        await Task.yield()
        var replayGainModesAtInvalidation: [ReplayGainMode] = []
        let cancellable = facade.objectWillChange.sink {
            replayGainModesAtInvalidation.append(facade.replayGainMode)
        }

        let tempURL = URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent("test.flac")
        let track = Track(url: tempURL, title: "Test", artist: "Tester", album: "Album", audioFormat: "FLAC", duration: 180)
        track.replayGainTrack = -6.0
        facade.setCurrentTrack(track)

        await facade.updateReplayGainMode(.track)

        XCTAssertEqual(facade.replayGainMode, .track)
        let storedReplayGainMode = await store.replayGainMode()
        XCTAssertEqual(storedReplayGainMode, .track)
        XCTAssertEqual(engine.configurations.last?.replayGainMode, .track)
        XCTAssertEqual(replayGainModesAtInvalidation.last, .track)
        if let lastGain = engine.replayGains.last {
            XCTAssertEqual(lastGain, -6.0 as Float, accuracy: 0.0001 as Float)
        } else {
            XCTFail("Expected replay gain value to be recorded")
        }
        withExtendedLifetime(cancellable) {}
    }

    func testUpdateCrossfadePersistsAndConfiguresActiveEngine() async {
        let store = AudioPlaybackSettingsStore(defaults: makeAudioEngineFacadeDefaults("crossfade-update"))
        let facade = AudioEngineFacade(
            playbackSettingsStore: store,
        )
        let engine = MockAudioEngineService()
        facade.setCurrentEngine(engine)
        await Task.yield()
        var crossfadeDurationsAtInvalidation: [TimeInterval] = []
        let cancellable = facade.objectWillChange.sink {
            crossfadeDurationsAtInvalidation.append(facade.crossfadeDuration)
        }

        await facade.updateCrossfadeDuration(5)

        let storedCrossfadeDuration = await store.crossfadeDuration()
        XCTAssertEqual(facade.crossfadeDuration, 5, accuracy: 0.0001)
        XCTAssertEqual(storedCrossfadeDuration, 5, accuracy: 0.0001)
        XCTAssertEqual(engine.configurations.last?.crossfadeDuration ?? -1, 5, accuracy: 0.0001)
        XCTAssertEqual(crossfadeDurationsAtInvalidation.last ?? -1, 5, accuracy: 0.0001)
        withExtendedLifetime(cancellable) {}
    }

    func testUpdateGaplessPersistsAndConfiguresActiveEngine() async {
        let store = AudioPlaybackSettingsStore(defaults: makeAudioEngineFacadeDefaults("gapless-update"))
        let facade = AudioEngineFacade(
            playbackSettingsStore: store,
        )
        let engine = MockAudioEngineService()
        facade.setCurrentEngine(engine)
        await Task.yield()
        var gaplessValuesAtInvalidation: [Bool] = []
        let cancellable = facade.objectWillChange.sink {
            gaplessValuesAtInvalidation.append(facade.isGaplessEnabled)
        }

        await facade.updateGaplessEnabled(false)

        let storedGaplessEnabled = await store.isGaplessEnabled()
        XCTAssertFalse(facade.isGaplessEnabled)
        XCTAssertFalse(storedGaplessEnabled)
        XCTAssertEqual(engine.configurations.last?.enableGapless, false)
        XCTAssertEqual(gaplessValuesAtInvalidation.last, false)
        withExtendedLifetime(cancellable) {}
    }

    func testUpdateOutputSampleRatePolicyPersistsAndConfiguresActiveEngine() async {
        let store = AudioPlaybackSettingsStore(defaults: makeAudioEngineFacadeDefaults("output-rate-update"))
        let facade = AudioEngineFacade(
            playbackSettingsStore: store,
        )
        let engine = MockAudioEngineService()
        facade.setCurrentEngine(engine)
        await Task.yield()
        var policiesAtInvalidation: [OutputSampleRatePolicy] = []
        let cancellable = facade.objectWillChange.sink {
            policiesAtInvalidation.append(facade.outputSampleRatePolicy)
        }
        XCTAssertEqual(facade.outputSampleRatePolicy, .matchSource)
        XCTAssertEqual(facade.fixedOutputSampleRate, 44_100)

        await facade.updateOutputSampleRatePolicy(.fixed)
        await facade.updateFixedOutputSampleRate(96_000)
        // Settings offers only the listed rates; anything else is ignored.
        await facade.updateFixedOutputSampleRate(12_345)

        let storedPolicy = await store.outputSampleRatePolicy()
        let storedRate = await store.fixedOutputSampleRate()
        XCTAssertEqual(facade.outputSampleRatePolicy, .fixed)
        XCTAssertEqual(facade.fixedOutputSampleRate, 96_000)
        XCTAssertEqual(storedPolicy, .fixed)
        XCTAssertEqual(storedRate, 96_000)
        XCTAssertEqual(engine.configurations.last?.heldOutputSampleRate, 96_000)
        XCTAssertEqual(policiesAtInvalidation.last, .fixed)
        withExtendedLifetime(cancellable) {}
    }

    func testRefreshDiagnosticsUpdatesStatus() async {
        let store = AudioPlaybackSettingsStore(defaults: makeAudioEngineFacadeDefaults())
        let facade = AudioEngineFacade(
            sessionManager: AudioSessionManager(),
            formatDetectionManager: AudioFormatDetectionManager(),
            stateManager: PlaybackStateManager(),
            queueManager: AudioQueueManager(),
            validator: BitPerfectValidator(),
            monitor: AudioMonitor(),
            playbackSettingsStore: store,
        )

        let url = URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent("diagnostics-test.flac")
        let track = Track(url: url, title: "Diagnostics", artist: "Tester", album: "Album", audioFormat: "FLAC", duration: 120)
        let info = AudioFileInfo(
            url: url,
            format: .flac,
            duration: 120,
            bitDepth: 16,
            sampleRate: 44100,
            channels: 2,
            fileSize: 1024,
        )

        // Only the current track's measurement publishes.
        facade.setCurrentTrack(track)
        await facade.refreshDiagnostics(for: track, formatInfo: info)

        XCTAssertEqual(facade.diagnosticsStatus.track?.title, track.title)
        XCTAssertNotNil(facade.diagnosticsStatus.metrics)
    }

    /// P-SET-01: settings changes must compose in memory and in a newly opened store.
    func testSettingsComposeAcrossRepeatedIndependentUpdates() async {
        await forAll(cases: 20, { rng in
            (0 ..< 8).map { _ in
                (PerformanceMode.allCases.pick(using: &rng), Double(Int.random(in: 0 ... 8, using: &rng)),
                 Bool.random(using: &rng), Bool.random(using: &rng))
            }
        }) { updates in
            let suite = "SettingsProperties.\(UUID().uuidString)"
            defer { UserDefaults(suiteName: suite)?.removePersistentDomain(forName: suite) }
            let facade = AudioEngineFacade(
                stateManager: PlaybackStateManager(), queueManager: AudioQueueManager(queueStateSuiteName: suite),
                monitor: AudioMonitor(), playbackSettingsStore: AudioPlaybackSettingsStore(suiteName: suite),
                runtimeMonitoringEnabled: false
            )
            for (mode, duration, modeFirst, gapless) in updates {
                if modeFirst { await facade.updatePerformanceMode(mode) }
                await facade.updateCrossfadeDuration(duration)
                await facade.updateGaplessEnabled(gapless)
                if !modeFirst { await facade.updatePerformanceMode(mode) }
                let restored = await AudioPlaybackSettingsStore(suiteName: suite).configuration(merging: .default)
                try require(facade.isGaplessEnabled == gapless && restored.enableGapless == gapless, "lost gapless setting")
                try require(facade.performanceMode == mode && facade.crossfadeDuration == duration, "lost an update in memory")
                try require(restored.performanceMode == mode && restored.crossfadeDuration == duration, "lost a persisted update")
            }
            await facade.shutdown()
        }
    }

    func testPerformanceModeUpdateAppliesTheCurrentConfigurationAndPersists() async {
        let suiteName = "AudioEngineFacadeSettingsTests.performance-mode.\(UUID().uuidString)"
        defer { UserDefaults(suiteName: suiteName)?.removePersistentDomain(forName: suiteName) }
        let store = AudioPlaybackSettingsStore(suiteName: suiteName)
        let facade = AudioEngineFacade(
            stateManager: PlaybackStateManager(),
            queueManager: AudioQueueManager(),
            monitor: AudioMonitor(),
            playbackSettingsStore: store,
        )

        await facade.updatePerformanceMode(.quality)
        await facade.updateCrossfadeDuration(4)

        XCTAssertEqual(facade.performanceMode, .quality)
        XCTAssertEqual(facade.crossfadeDuration, 4, "neither update overwrote the other")
        let restored = await AudioPlaybackSettingsStore(suiteName: suiteName).configuration(merging: .default)
        XCTAssertEqual(restored.performanceMode, .quality)
        XCTAssertEqual(restored.crossfadeDuration, 4)
    }

    func testPlayNextTriggersCrossfadeWithConfiguredParameters() async throws {
        let store = AudioPlaybackSettingsStore(defaults: makeAudioEngineFacadeDefaults("crossfade"))
        let queueManager = AudioQueueManager()
        let stateManager = PlaybackStateManager()
        let configuration = AudioEngineConfiguration(crossfadeDuration: 3.5, playbackRate: 1.15)
        let facade = AudioEngineFacade(
            configuration: configuration,
            sessionManager: AudioSessionManager(),
            formatDetectionManager: AudioFormatDetectionManager(),
            stateManager: stateManager,
            queueManager: queueManager,
            validator: BitPerfectValidator(),
            monitor: AudioMonitor(),
            playbackSettingsStore: store,
        )

        let engine = MockAudioEngineService()
        facade.setCurrentEngine(engine)

        let baseURL = URL(fileURLWithPath: NSTemporaryDirectory())
        let firstURL = baseURL.appendingPathComponent("crossfade-first.flac")
        // Crossfade validates its target before the engine is touched, so the
        // incoming track must be a readable file.
        let secondURL = try makePCMTestAudioFile(fileExtension: "wav", testCase: self)

        let firstTrack = LegacyTrack(id: UUID(), title: "First", artist: "Artist", album: "Album", url: firstURL, duration: 180, audioFormat: "FLAC")
        let secondTrack = LegacyTrack(id: UUID(), title: "Second", artist: "Artist", album: "Album", url: secondURL, duration: 200, audioFormat: "WAV")

        queueManager.enqueue(tracks: [firstTrack, secondTrack])
        queueManager.setCurrentTrack(firstTrack)

        let uiTrack = Track(url: firstURL, title: "First", artist: "Artist", album: "Album", audioFormat: "FLAC", duration: 180)
        facade.setCurrentTrack(uiTrack)
        stateManager.forceUpdateState(.playing(currentTime: 0, duration: 180))

        try await facade.playNext()

        let call = engine.crossfadeCalls.last
        XCTAssertNotNil(call)
        if let call {
            XCTAssertEqual(call.url, secondURL)
            XCTAssertEqual(call.duration, configuration.crossfadeDuration, accuracy: 0.0001)
            XCTAssertEqual(call.playbackRate, configuration.playbackRate, accuracy: 0.0001)
            XCTAssertEqual(call.gainDB, 0, accuracy: 0.0001)
        }
    }

    func testReplayGainDefaultsToZeroWhenMetadataMissing() async {
        let store = AudioPlaybackSettingsStore(defaults: makeAudioEngineFacadeDefaults())
        let facade = AudioEngineFacade(
            sessionManager: AudioSessionManager(),
            formatDetectionManager: AudioFormatDetectionManager(),
            stateManager: PlaybackStateManager(),
            queueManager: AudioQueueManager(),
            validator: BitPerfectValidator(),
            monitor: AudioMonitor(),
            playbackSettingsStore: store,
        )

        let engine = MockAudioEngineService()
        facade.setCurrentEngine(engine)

        let url = URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent("replaygain-default.flac")
        let track = Track(url: url, title: "No Gain", artist: "Tester", album: "Album", audioFormat: "FLAC", duration: 100)
        facade.setCurrentTrack(track)

        await facade.updateReplayGainMode(.track)

        if let lastGain = engine.replayGains.last {
            XCTAssertEqual(lastGain, 0 as Float, accuracy: 0.0001 as Float)
        } else {
            XCTFail("Expected replay gain value to be recorded")
        }
    }

    func testRaiseQuietTracksAndHeadroomDefaultOff() async {
        let store = AudioPlaybackSettingsStore(defaults: makeAudioEngineFacadeDefaults("gain-defaults"))
        let facade = AudioEngineFacade(playbackSettingsStore: store)

        XCTAssertFalse(facade.isPositiveGainEnabled)
        XCTAssertFalse(facade.isHeadroomEnabled)
        let storedPositiveGain = await store.isPositiveGainEnabled()
        let storedHeadroom = await store.isHeadroomEnabled()
        XCTAssertFalse(storedPositiveGain)
        XCTAssertFalse(storedHeadroom)
    }

    func testRaiseQuietTracksPersistsAndReplansTheCurrentTrack() async {
        let store = AudioPlaybackSettingsStore(defaults: makeAudioEngineFacadeDefaults("positive-gain"))
        let facade = AudioEngineFacade(
            sessionManager: AudioSessionManager(),
            formatDetectionManager: AudioFormatDetectionManager(),
            stateManager: PlaybackStateManager(),
            queueManager: AudioQueueManager(),
            validator: BitPerfectValidator(),
            monitor: AudioMonitor(),
            playbackSettingsStore: store,
        )
        let engine = MockAudioEngineService()
        facade.setCurrentEngine(engine)
        let url = URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent("positive-gain.flac")
        let track = Track(url: url, title: "Quiet", artist: "Tester", album: "Album", audioFormat: "FLAC", duration: 100)
        track.replayGainTrack = 4.5
        facade.setCurrentTrack(track)
        await facade.updateReplayGainMode(.track)
        XCTAssertEqual(engine.gainStages.last?.limit, .positiveGainOff)

        await facade.updatePositiveGainEnabled(true)

        XCTAssertTrue(facade.isPositiveGainEnabled)
        let stored = await store.isPositiveGainEnabled()
        XCTAssertTrue(stored)
        // The mock engine cannot boost, so the re-plan reports why it stays at unity.
        XCTAssertEqual(engine.gainStages.last?.limit, .unsupported(.engine))
        XCTAssertEqual(engine.gainStages.last?.isUnity, true)

        await facade.updatePositiveGainEnabled(false)
        XCTAssertFalse(facade.isPositiveGainEnabled)
        XCTAssertEqual(engine.gainStages.last?.limit, .positiveGainOff)
    }

    func testHeadroomPersistsAndReplansWithTheEqualizer() async {
        let store = AudioPlaybackSettingsStore(defaults: makeAudioEngineFacadeDefaults("headroom"))
        let facade = AudioEngineFacade(
            sessionManager: AudioSessionManager(),
            formatDetectionManager: AudioFormatDetectionManager(),
            stateManager: PlaybackStateManager(),
            queueManager: AudioQueueManager(),
            validator: BitPerfectValidator(),
            monitor: AudioMonitor(),
            playbackSettingsStore: store,
        )
        let engine = MockAudioEngineService(supportsEqualizer: true)
        facade.setCurrentEngine(engine)
        let url = URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent("headroom.flac")
        let track = Track(url: url, title: "Track", artist: "Tester", album: "Album", audioFormat: "FLAC", duration: 100)
        facade.setCurrentTrack(track)

        await facade.updateHeadroomEnabled(true)

        XCTAssertTrue(facade.isHeadroomEnabled)
        let stored = await store.isHeadroomEnabled()
        XCTAssertTrue(stored)
        XCTAssertEqual(engine.configurations.last?.headroomEnabled, true, "the engine chooses its transition curve from it")
        XCTAssertEqual(engine.gainStages.last?.isUnity, true, "headroom alone leaves a unity path untouched")

        var equalizer = EqualizerConfiguration.default
        equalizer.isEnabled = true
        await facade.applyEQ(equalizer)
        XCTAssertEqual(engine.gainStages.last?.trimDB, -3, "EQ engages the headroom")

        equalizer.isEnabled = false
        await facade.applyEQ(equalizer)
        XCTAssertEqual(engine.gainStages.last?.isUnity, true)

        await facade.updateHeadroomEnabled(false)
        XCTAssertFalse(facade.isHeadroomEnabled)
        XCTAssertEqual(engine.configurations.last?.headroomEnabled, false)
    }

    func testEqualizerChangeWithDefaultSettingsDoesNotTouchTheGainStage() async {
        let store = AudioPlaybackSettingsStore(defaults: makeAudioEngineFacadeDefaults("eq-default-gain"))
        let facade = AudioEngineFacade(
            sessionManager: AudioSessionManager(),
            formatDetectionManager: AudioFormatDetectionManager(),
            stateManager: PlaybackStateManager(),
            queueManager: AudioQueueManager(),
            validator: BitPerfectValidator(),
            monitor: AudioMonitor(),
            playbackSettingsStore: store,
        )
        let engine = MockAudioEngineService(supportsEqualizer: true)
        facade.setCurrentEngine(engine)
        let url = URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent("eq-default-gain.flac")
        let track = Track(url: url, title: "Track", artist: "Tester", album: "Album", audioFormat: "FLAC", duration: 100)
        track.replayGainTrack = -2
        facade.setCurrentTrack(track)
        await facade.updateReplayGainMode(.track)
        let before = engine.gainStages

        var equalizer = EqualizerConfiguration.default
        equalizer.isEnabled = true
        await facade.applyEQ(equalizer)

        XCTAssertEqual(engine.gainStages, before)
    }
}

@MainActor
private final class MockAudioEngineService: AudioEngineService {
    var playbackRates: [Double] = []
    var gainStages: [GainStagePlan] = []
    /// The requests the applied plans were resolved from.
    var replayGains: [Float] { gainStages.map(\.requestedDB) }
    var crossfadeCalls: [(url: URL, duration: TimeInterval, playbackRate: Double, gainDB: Float)] = []
    var configurations: [AudioEngineConfiguration] = []
    var equalizerConfigurations: [EqualizerConfiguration] = []
    private let supportsEqualizer: Bool

    init(supportsEqualizer: Bool = false) {
        self.supportsEqualizer = supportsEqualizer
    }

    var currentTime: TimeInterval { get async { 0 } }
    var duration: TimeInterval { get async { 0 } }
    var isPlaying: Bool { get async { false } }
    var volume: Float { get async { 1 } }
    var audioFormat: AudioFormat? { get async { .flac } }

    func load(url _: URL) async throws {}
    func play() async throws {}
    func pause() async {}
    func stop() async {}
    func seek(to _: TimeInterval) async throws {}
    func setVolume(_: Float) async {}
    func configure(with configuration: AudioEngineConfiguration) async throws {
        configurations.append(configuration)
    }
    func prepareNext(url _: URL) async {}
    func invalidatePreparedTransition() async {}
    func crossfade(to url: URL, duration: TimeInterval, playbackRate: Double, gainStage: GainStagePlan) async throws {
        crossfadeCalls.append((url, duration, playbackRate, gainStage.requestedDB))
        await setPlaybackRate(playbackRate)
        await applyGainStage(gainStage)
    }

    var metricsAvailability: AudioMetricsAvailability { .available }
    func availableMetrics() async -> AudioMetrics? { AudioMetrics.empty }
    func collectMetrics() async {}

    func setPlaybackRate(_ rate: Double) async {
        playbackRates.append(rate)
    }

    func applyGainStage(_ plan: GainStagePlan) async {
        gainStages.append(plan)
    }

    var supportsEQ: Bool {
        get async { supportsEqualizer }
    }

    func applyEQ(_ configuration: EqualizerConfiguration) async throws {
        equalizerConfigurations.append(configuration)
    }
}

private func makeAudioEngineFacadeDefaults(_ suffix: String = "shared") -> UserDefaults {
    let name = "AudioEngineFacadeSettingsTests.\(suffix)"
    if let defaults = UserDefaults(suiteName: name) {
        defaults.removePersistentDomain(forName: name)
        return defaults
    }

    let fallback = UserDefaults.standard
    fallback.removePersistentDomain(forName: name)
    return fallback
}
