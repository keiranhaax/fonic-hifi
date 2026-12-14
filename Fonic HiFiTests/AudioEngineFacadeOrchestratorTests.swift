import AVFAudio
import Combine
import Foundation
import Testing

@testable import Fonic_HiFi

@Suite("AudioEngineFacade Orchestrator Tests")
struct AudioEngineFacadeOrchestratorTests {
    @Test("Initializes with default dependencies")
    @MainActor
    func initializesWithDefaults() async throws {
        let facade = AudioEngineFacade()

        #expect(facade.isReady == false)
        #expect(facade.showMiniPlayer == false)
        #expect(facade.currentTrack == nil)
    }

    @Test("Retains custom dependency instances")
    @MainActor
    func retainsCustomDependencies() async throws {
        let sessionManager = AudioSessionManager()
        let formatManager = AudioFormatDetectionManager()
        let stateManager = PlaybackStateManager()
        let queueManager = AudioQueueManager()
        let validator = BitPerfectValidator()
        let monitor = FacadeMonitorStub()
        let settings = AudioPlaybackSettingsStore(defaults: makeFacadeDefaults("custom"))
        let uiState = AudioUIState()

        let facade = AudioEngineFacade(
            sessionManager: sessionManager,
            formatDetectionManager: formatManager,
            stateManager: stateManager,
            queueManager: queueManager,
            validator: validator,
            monitor: monitor,
            playbackSettingsStore: settings,
            uiStateStore: uiState
        )

        #expect(facade.sessionManager === sessionManager)
        #expect(facade.formatDetectionManager === formatManager)
        #expect(facade.stateManager === stateManager)
        #expect(facade.queueManager === queueManager)
    }

    @Test("Switching engines reattaches monitor to latest engine")
    @MainActor
    func switchingEnginesReattachesMonitor() async throws {
        let monitor = FacadeMonitorStub()
        let facade = AudioEngineFacade(
            stateManager: PlaybackStateManager(),
            queueManager: AudioQueueManager(),
            monitor: monitor
        )

        let first = FacadeEngineStub()
        let second = FacadeEngineStub()

        facade.setCurrentEngine(first, type: .avAudioEngine, format: .wav)
        facade.setCurrentEngine(second, type: .audioKitEngine, format: .flac)

        try await Task.sleep(for: .milliseconds(100))

        #expect(monitor.attachedEngines.count >= 2)
        #expect(monitor.attachedEngines.last as? FacadeEngineStub === second)
    }

    @Test("Stop delegates to current engine and updates state")
    @MainActor
    func stopDelegatesToEngine() async throws {
        let facade = AudioEngineFacade(
            stateManager: PlaybackStateManager(enableTransitionValidation: false),
            queueManager: AudioQueueManager(),
            monitor: FacadeMonitorStub()
        )
        let engine = FacadeEngineStub(isPlayingValue: true)
        facade.setCurrentEngine(engine, type: .avAudioEngine, format: .wav)

        try await Task.sleep(for: .milliseconds(50))
        await facade.stop()

        #expect(engine.stopCallCount >= 1)
        #expect(facade.currentState == .stopped)
    }

    @Test("Explicit stop releases audio focus exactly once")
    @MainActor
    func explicitStopDeactivatesSessionOnce() async throws {
        let sessionManager = AudioSessionManager(notificationCenter: NotificationCenter())
        let facade = AudioEngineFacade(
            sessionManager: sessionManager,
            monitor: FacadeMonitorStub(),
            runtimeMonitoringEnabled: false
        )

        try await facade.initialize()
        try await sessionManager.activateAudioSession()
        await facade.stop()

        #expect(sessionManager.deactivationTransitionCount == 1)
        await facade.shutdown()
        #expect(sessionManager.deactivationTransitionCount == 1)
    }

    @Test("Pause keeps audio focus; Next with nothing after it ends playback and releases it")
    @MainActor
    func pauseKeepsSessionActiveAndQueueEndReleasesIt() async throws {
        let sessionManager = AudioSessionManager(notificationCenter: NotificationCenter())
        let facade = AudioEngineFacade(
            sessionManager: sessionManager,
            monitor: FacadeMonitorStub(),
            runtimeMonitoringEnabled: false
        )

        try await facade.initialize()
        try await sessionManager.activateAudioSession()
        await facade.pause()
        #expect(sessionManager.deactivationTransitionCount == 0)

        // Navigation between queued tracks keeping focus is covered by
        // PlaybackTransportRecoveryTests.manualNextAtEndOfQueueKeepsSurface.
        try? await facade.playNext()

        #expect(sessionManager.deactivationTransitionCount == 1)
        await facade.shutdown()
    }

    @Test("setCurrentTrack propagates without revealing playback UI")
    @MainActor
    func setCurrentTrackPropagatesUiState() async throws {
        let uiState = AudioUIState()
        let facade = AudioEngineFacade(
            stateManager: PlaybackStateManager(),
            queueManager: AudioQueueManager(),
            monitor: FacadeMonitorStub(),
            uiStateStore: uiState
        )
        let track = makeTrack(name: "ui-track")

        facade.setCurrentTrack(track)

        #expect(uiState.currentTrack?.id == track.id)
        #expect(uiState.showMiniPlayer == false)

        facade.setCurrentTrack(nil)
        #expect(uiState.currentTrack == nil)
        #expect(uiState.showMiniPlayer == false)
        #expect(uiState.diagnosticsStatus.track == nil)
        #expect(uiState.diagnosticsStatus.validationResult == nil)
        #expect(uiState.diagnosticsStatus.device == nil)
        #expect(uiState.diagnosticsStatus.dacInfo == nil)
        #expect(uiState.diagnosticsStatus.metrics == nil)
    }

    @Test("Diagnostics refresh publishes the facade-composed signal path")
    @MainActor
    func diagnosticsRefreshPublishesSignalPath() async {
        let monitor = FacadeMonitorStub()
        let uiState = AudioUIState()
        let facade = AudioEngineFacade(
            stateManager: PlaybackStateManager(),
            queueManager: AudioQueueManager(),
            monitor: monitor,
            uiStateStore: uiState
        )
        let evidence = AudioEngineFormatEvidence(
            isTrackLoaded: true,
            loadedSampleRate: 96_000,
            loadedChannelCount: 2,
            engineOutputSampleRate: 96_000,
            engineOutputChannelCount: 2,
            hasEngineProcessing: false
        )
        let engine = FacadeEngineStub(formatEvidence: evidence)
        facade.setCurrentEngine(engine, type: .avAudioEngine, format: .flac)
        let track = makeTrack(name: "signal-path")
        let sourceFormat = AudioFileInfo(
            url: track.url,
            format: .flac,
            duration: 120,
            bitDepth: 24,
            sampleRate: 96_000,
            channels: 2,
            fileSize: 1,
            codec: "FLAC"
        )

        // Only the current track's measurement publishes.
        facade.setCurrentTrack(track)
        await facade.refreshDiagnostics(for: track, formatInfo: sourceFormat)

        #expect(uiState.diagnosticsStatus.signalPath?.source.codec == "FLAC")
        #expect(uiState.diagnosticsStatus.signalPath?.engineIdentifier == AudioEngineType.avAudioEngine.rawValue)
        #expect(uiState.diagnosticsStatus.signalPath?.loadedFormat?.sampleRate == 96_000)
        #expect(uiState.diagnosticsStatus.signalPath?.trackID == track.id)
        #expect(facade.diagnosticsStatus.signalPath == uiState.diagnosticsStatus.signalPath)
    }

    @Test("Opening the signal path re-measures the current track, and only that track")
    @MainActor
    func signalPathRefreshRemeasuresOnlyTheCurrentTrack() async throws {
        let uiState = AudioUIState()
        let facade = AudioEngineFacade(
            stateManager: PlaybackStateManager(),
            queueManager: AudioQueueManager(),
            monitor: FacadeMonitorStub(),
            uiStateStore: uiState
        )
        func evidence(overs: Int) -> AudioEngineFormatEvidence {
            AudioEngineFormatEvidence(
                isTrackLoaded: true,
                loadedSampleRate: 44_100,
                loadedChannelCount: 2,
                engineOutputSampleRate: 44_100,
                engineOutputChannelCount: 2,
                hasEngineProcessing: true,
                outputOvers: OutputOverSummary(sampleCount: overs, peakDBFS: overs > 0 ? 0.5 : -6, isCounting: true)
            )
        }
        let engine = FacadeEngineStub(formatEvidence: evidence(overs: 0))
        facade.setCurrentEngine(engine, type: .avAudioEngine, format: .wav)
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("SignalPathRefresh-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let track = try makeToneTrack(in: directory)

        facade.setCurrentTrack(track)
        engine.formatEvidence = evidence(overs: 4)
        await facade.refreshCurrentSignalPath()
        #expect(uiState.diagnosticsStatus.signalPath == nil, "Nothing is published before playback measured a path")

        engine.formatEvidence = evidence(overs: 0)
        await facade.refreshDiagnostics(for: track)
        #expect(uiState.diagnosticsStatus.signalPath?.outputOvers?.sampleCount == 0)

        engine.formatEvidence = evidence(overs: 4)
        await facade.refreshCurrentSignalPath()
        #expect(uiState.diagnosticsStatus.signalPath?.outputOvers?.sampleCount == 4)
        #expect(facade.diagnosticsStatus.signalPath == uiState.diagnosticsStatus.signalPath)

        facade.setCurrentTrack(makeTrack(name: "next-track"))
        engine.formatEvidence = evidence(overs: 9)
        await facade.refreshCurrentSignalPath()
        #expect(
            uiState.diagnosticsStatus.signalPath?.outputOvers?.sampleCount != 9,
            "Another track's diagnostics are never re-measured for the new one"
        )
    }

    @Test("EQ and rate changes re-measure the current track's signal path once they settle")
    @MainActor
    func settingChangesRemeasureTheSignalPath() async throws {
        let uiState = AudioUIState()
        let facade = AudioEngineFacade(
            stateManager: PlaybackStateManager(),
            queueManager: AudioQueueManager(),
            monitor: FacadeMonitorStub(),
            playbackSettingsStore: AudioPlaybackSettingsStore(defaults: makeFacadeDefaults("diagnostics-refresh")),
            uiStateStore: uiState
        )
        facade.diagnosticsRefreshSleeper = { _ in }
        func evidence(processing: Bool) -> AudioEngineFormatEvidence {
            AudioEngineFormatEvidence(
                isTrackLoaded: true,
                loadedSampleRate: 44_100,
                loadedChannelCount: 2,
                engineOutputSampleRate: 44_100,
                engineOutputChannelCount: 2,
                hasEngineProcessing: processing
            )
        }
        let engine = FacadeEngineStub(formatEvidence: evidence(processing: false))
        facade.setCurrentEngine(engine, type: .avAudioEngine, format: .wav)
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("DiagnosticsRefresh-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let track = try makeToneTrack(in: directory)
        facade.setCurrentTrack(track)
        await facade.refreshDiagnostics(for: track)
        #expect(uiState.diagnosticsStatus.signalPath?.processing.engineProcessingActive == false)

        // The engine now processes (a rate other than 1x); the published
        // verdict follows without a track change or the sheet opening.
        engine.formatEvidence = evidence(processing: true)
        await facade.updatePlaybackRate(1.5)
        await facade.settleDiagnosticsRefresh()
        #expect(uiState.diagnosticsStatus.signalPath?.processing.engineProcessingActive == true)

        engine.formatEvidence = evidence(processing: false)
        await facade.updatePlaybackRate(1.0)
        await facade.settleDiagnosticsRefresh()
        #expect(uiState.diagnosticsStatus.signalPath?.processing.engineProcessingActive == false)

        engine.formatEvidence = evidence(processing: true)
        await facade.applyEQ(EqualizerConfiguration.default)
        await facade.settleDiagnosticsRefresh()
        #expect(uiState.diagnosticsStatus.signalPath?.processing.engineProcessingActive == true)
        #expect(facade.diagnosticsStatus == uiState.diagnosticsStatus)
    }

    @Test("An Add to Queue that lands before initialization restores the saved queue follows the restored entries")
    @MainActor
    func queueAdditionBeforeRestoreMergesWithTheSavedQueue() async throws {
        let suiteName = "QueueAdditionBeforeRestore.\(UUID().uuidString)"
        defer { UserDefaults(suiteName: suiteName)?.removePersistentDomain(forName: suiteName) }
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("QueueAdditionBeforeRestore-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: root) }
        var tracks: [Track] = []
        for index in 0 ..< 3 {
            let directory = root.appendingPathComponent("\(index)", isDirectory: true)
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            tracks.append(try makeToneTrack(in: directory))
        }
        // The previous session saved [0, 1] with 0 selected.
        let previousSession = AudioQueueManager(queueStateSuiteName: suiteName)
        previousSession.replaceQueue(with: tracks[0 ... 1].map { $0.toAudioTrack() }, startIndex: 0)
        await previousSession.saveState(playbackPosition: 0)
        await previousSession.flushPendingPersistence()

        let facade = AudioEngineFacade(
            sessionManager: AudioSessionManager(notificationCenter: NotificationCenter()),
            queueManager: AudioQueueManager(queueStateSuiteName: suiteName),
            monitor: FacadeMonitorStub(),
            playbackSettingsStore: AudioPlaybackSettingsStore(defaults: makeFacadeDefaults("queue-before-restore")),
            runtimeMonitoringEnabled: false
        )
        let initialization = Task { @MainActor in try await facade.initialize() }
        for _ in 0 ..< 5 {
            await Task.yield()
        }
        // Add to Queue before initialization reaches the restore.
        facade.enqueue([tracks[2]])
        try await initialization.value

        #expect(facade.queueManager.tracks.map(\.id) == tracks.map(\.id))
        #expect(facade.queueManager.currentTrack?.id == tracks[0].id, "the saved selection stands")
        await facade.shutdown()
    }

    @Test("The suspension save completes even when the scene task that asked for it is cancelled")
    @MainActor
    func suspensionSaveSurvivesCallerCancellation() async throws {
        let suiteName = "SuspensionSave.\(UUID().uuidString)"
        defer { UserDefaults(suiteName: suiteName)?.removePersistentDomain(forName: suiteName) }
        let queueManager = AudioQueueManager(queueStateSuiteName: suiteName)
        let stateManager = PlaybackStateManager()
        let facade = AudioEngineFacade(
            stateManager: stateManager,
            queueManager: queueManager,
            monitor: FacadeMonitorStub()
        )
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("SuspensionSave-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let track = try makeToneTrack(in: directory)
        queueManager.replaceQueue(with: [track.toAudioTrack()], startIndex: 0)
        facade.setCurrentEngine(FacadeEngineStub(currentTimeValue: 42), type: .avAudioEngine, format: .wav)
        stateManager.forceUpdateState(.playing(currentTime: 42, duration: 120))

        // The scene returns to the foreground before the save task runs.
        let suspension = Task { @MainActor in await facade.persistQueueStateForSuspension() }
        suspension.cancel()
        await suspension.value

        let restored = AudioQueueManager(queueStateSuiteName: suiteName)
        #expect(await restored.restoreState())
        #expect(restored.queueState.lastPlaybackPosition == 42)
    }

    @Test("A-B loop points are taken at the engine's position, not the debounced published time")
    @MainActor
    func loopPointsUseTheEnginePosition() async {
        let stateManager = PlaybackStateManager(enableTransitionValidation: false)
        let facade = AudioEngineFacade(
            stateManager: stateManager,
            queueManager: AudioQueueManager(),
            monitor: FacadeMonitorStub()
        )
        let engine = FacadeEngineStub(currentTimeValue: 12.34, durationValue: 120, isPlayingValue: true)
        facade.setCurrentEngine(engine, type: .avAudioEngine, format: .flac)
        // The published time trails the engine.
        stateManager.forceUpdateState(.playing(currentTime: 12.1, duration: 120))

        await facade.setLoopPointA()
        engine.currentTimeValue = 20.5
        await facade.setLoopPointB()

        #expect(facade.abLoopState.pointA == 12.34)
        #expect(facade.abLoopState.pointB == 20.5)
        #expect(facade.abLoopState.isEnabled)
    }

    @Test("A diagnostics snapshot for a track that is no longer current is not published")
    @MainActor
    func staleDiagnosticsSnapshotIsDropped() async throws {
        let uiState = AudioUIState()
        let facade = AudioEngineFacade(
            stateManager: PlaybackStateManager(),
            queueManager: AudioQueueManager(),
            monitor: FacadeMonitorStub(),
            uiStateStore: uiState
        )
        func evidence(overs: Int) -> AudioEngineFormatEvidence {
            AudioEngineFormatEvidence(
                isTrackLoaded: true,
                loadedSampleRate: 44_100,
                loadedChannelCount: 2,
                engineOutputSampleRate: 44_100,
                engineOutputChannelCount: 2,
                hasEngineProcessing: true,
                outputOvers: OutputOverSummary(sampleCount: overs, peakDBFS: -6, isCounting: true)
            )
        }
        let engine = FacadeEngineStub(formatEvidence: evidence(overs: 0))
        facade.setCurrentEngine(engine, type: .avAudioEngine, format: .wav)
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("StaleDiagnostics-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let previous = try makeToneTrack(in: directory)
        facade.setCurrentTrack(previous)
        await facade.refreshDiagnostics(for: previous)
        #expect(uiState.diagnosticsStatus.track?.id == previous.id)

        let current = makeTrack(name: "now-current")
        facade.setCurrentTrack(current)
        engine.formatEvidence = evidence(overs: 7)
        // A measurement started for the previous track finishes late.
        await facade.refreshDiagnostics(for: previous)

        #expect(uiState.diagnosticsStatus.signalPath?.outputOvers?.sampleCount == 0)
        #expect(facade.diagnosticsStatus == uiState.diagnosticsStatus)
    }

    @Test("Playback health events invalidate the facade for live UI updates")
    @MainActor
    func playbackHealthEventsInvalidateFacade() async {
        let monitor = FacadeMonitorStub()
        let facade = AudioEngineFacade(monitor: monitor)
        var didPublishChange = false
        let cancellable = facade.objectWillChange.sink {
            didPublishChange = true
        }

        monitor.recordPlaybackHealthEvent(.mediaServicesResetDetected)
        await Task.yield()

        #expect(didPublishChange)
        #expect(facade.playbackHealthEvents.map(\.kind) == [.mediaServicesResetDetected])
        withExtendedLifetime(cancellable) {}
    }

    @Test("Continuous progress invalidates only the progress store")
    @MainActor
    func continuousProgressInvalidatesOnlyProgressStore() {
        let stateManager = PlaybackStateManager(enableTransitionValidation: false)
        let facade = AudioEngineFacade(
            stateManager: stateManager,
            monitor: FacadeMonitorStub()
        )
        stateManager.forceUpdateState(.playing(currentTime: 10, duration: 120))

        var facadeChanges = 0
        var progressChanges = 0
        let facadeCancellable = facade.objectWillChange.sink { facadeChanges += 1 }
        let progressCancellable = facade.progressStore.objectWillChange.sink { progressChanges += 1 }

        stateManager.forceUpdateState(.playing(currentTime: 11, duration: 120))

        #expect(facadeChanges == 0)
        #expect(progressChanges == 1)
        #expect(facade.progressStore.currentState == .playing(currentTime: 11, duration: 120))
        withExtendedLifetime((facadeCancellable, progressCancellable)) {}
    }

    @Test("Structural playback changes still invalidate the facade")
    @MainActor
    func structuralPlaybackChangesInvalidateFacade() {
        let stateManager = PlaybackStateManager(
            initialState: .playing(currentTime: 10, duration: 120),
            enableTransitionValidation: false
        )
        let facade = AudioEngineFacade(
            stateManager: stateManager,
            monitor: FacadeMonitorStub()
        )
        var facadeChanges = 0
        let cancellable = facade.objectWillChange.sink { facadeChanges += 1 }

        stateManager.forceUpdateState(.paused(currentTime: 10, duration: 120))
        stateManager.forceUpdateState(.playing(currentTime: 10, duration: 120))
        stateManager.forceUpdateState(.loading())
        stateManager.forceUpdateState(.error(.playbackFailed(reason: "test"), lastKnownTime: 10))
        stateManager.forceUpdateState(.playing(currentTime: 11, duration: 180))
        stateManager.forceUpdateState(.playing(currentTime: 2, duration: 180))

        #expect(facadeChanges == 6)
        withExtendedLifetime(cancellable) {}
    }

    @Test("Playback rate publisher emits the applied rate")
    @MainActor
    func playbackRatePublisherEmitsAppliedRate() async {
        let facade = AudioEngineFacade(
            monitor: FacadeMonitorStub(),
            playbackSettingsStore: AudioPlaybackSettingsStore(
                defaults: makeFacadeDefaults("rate-publisher")
            )
        )
        var rates: [Double] = []
        let cancellable = facade.playbackRatePublisher.sink { rates.append($0) }

        await facade.updatePlaybackRate(2.0)

        #expect(rates == [2.0])
        #expect(facade.playbackRate == 2.0)
        withExtendedLifetime(cancellable) {}
    }

    @Test("Restoring a persisted track reveals the launch mini player")
    @MainActor
    func restoringPersistedTrackRevealsMiniPlayer() async throws {
        let uiState = AudioUIState()
        let track = makeTrack(name: "restored-track")

        uiState.restorePersistedTrack(track)

        #expect(uiState.currentTrack?.id == track.id)
        #expect(uiState.showMiniPlayer)

        uiState.restorePersistedTrack(nil)
        #expect(uiState.currentTrack == nil)
        #expect(uiState.showMiniPlayer == false)
    }

    @Test("Restoring a recent library track creates a playable launch queue")
    @MainActor
    func restoringRecentLibraryTrackCreatesLaunchQueue() throws {
        let queueManager = AudioQueueManager()
        let uiState = AudioUIState()
        let facade = AudioEngineFacade(
            stateManager: PlaybackStateManager(),
            queueManager: queueManager,
            monitor: FacadeMonitorStub(),
            uiStateStore: uiState
        )
        let audioURL = try makeValidPCMTestAudioFile(name: "recent-library-track")
        let track = Track(
            url: audioURL,
            title: "recent-library-track",
            artist: "Artist",
            album: "Album",
            audioFormat: "CAF",
            duration: 0.25
        )
        defer { try? FileManager.default.removeItem(at: track.url) }

        let didRestore = facade.restoreLaunchTrack(track)

        #expect(didRestore)
        #expect(queueManager.currentTrack?.id == track.id)
        #expect(uiState.currentTrack?.id == track.id)
        #expect(uiState.showMiniPlayer)
        #expect(facade.restoredTrackAtLaunch)
    }

    @Test("Persisted queue restoration marks the launch track and shutdown clears it")
    @MainActor
    func persistedQueueRestorationMarksLaunchTrack() async throws {
        let suiteName = "AudioEngineFacadeOrchestratorTests.queue-restore.\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }
        let audioURL = try makeValidPCMTestAudioFile(
            name: "persisted-launch-\(UUID().uuidString)",
            fileExtension: "wav"
        )
        defer { try? FileManager.default.removeItem(at: audioURL) }
        let track = Track(
            url: audioURL,
            title: "Persisted Launch",
            artist: "Artist",
            album: "Album",
            audioFormat: "WAV",
            duration: 0.25
        )
        try QueueState(
            tracks: [track.toAudioTrack()],
            currentIndex: 0,
            lastPlaybackPosition: 0.1
        ).save(to: defaults)
        let facade = AudioEngineFacade(
            configuration: .default.with(performanceMode: .efficiency),
            queueManager: AudioQueueManager(queueStateSuiteName: suiteName),
            monitor: FacadeMonitorStub(),
            playbackSettingsStore: AudioPlaybackSettingsStore(suiteName: suiteName),
            runtimeMonitoringEnabled: false
        )

        try await facade.initialize()
        #expect(facade.restoredTrackAtLaunch)

        await facade.shutdown()
        #expect(facade.restoredTrackAtLaunch == false)
    }

    @Test("Restored position uses detected duration and is consumed after resume")
    @MainActor
    func restoredPositionUsesDetectedDuration() async throws {
        let suiteName = "AudioEngineFacadeOrchestratorTests.position.\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }
        let audioURL = try makeValidPCMTestAudioFile(
            name: "restored-position-\(UUID().uuidString)",
            fileExtension: "wav"
        )
        defer { try? FileManager.default.removeItem(at: audioURL) }
        let track = Track(
            url: audioURL,
            title: "Restored Position",
            artist: "Artist",
            album: "Album",
            audioFormat: "WAV",
            duration: 0
        )
        try QueueState(
            tracks: [track.toAudioTrack()],
            currentIndex: 0,
            lastPlaybackPosition: 0.1
        ).save(to: defaults)
        let stateManager = PlaybackStateManager(enableTransitionValidation: false)
        let facade = AudioEngineFacade(
            configuration: .default.with(performanceMode: .efficiency),
            stateManager: stateManager,
            queueManager: AudioQueueManager(queueStateSuiteName: suiteName),
            monitor: FacadeMonitorStub(),
            playbackSettingsStore: AudioPlaybackSettingsStore(suiteName: suiteName),
            runtimeMonitoringEnabled: false
        )
        let engine = FacadeEngineStub(durationValue: 0.25)

        try await facade.initialize()
        facade.setCurrentEngine(engine, type: .avAudioEngine, format: .wav)
        try await facade.resume()

        #expect(engine.seekPositions == [0.1])
        #expect(stateManager.currentState.currentTime == 0.1)
        #expect(facade.restoredTrackAtLaunch == false)
        await facade.shutdown()
    }

    @Test("Selecting another track never inherits a restored position")
    @MainActor
    func anotherTrackDoesNotInheritRestoredPosition() async throws {
        let suiteName = "AudioEngineFacadeOrchestratorTests.cross-track.\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }
        let firstURL = try makeValidPCMTestAudioFile(name: "restored-A", fileExtension: "wav")
        let secondURL = try makeValidPCMTestAudioFile(name: "selected-B", fileExtension: "wav")
        defer {
            try? FileManager.default.removeItem(at: firstURL)
            try? FileManager.default.removeItem(at: secondURL)
        }
        let first = Track(
            url: firstURL, title: "A", artist: "Artist", album: "Album", audioFormat: "WAV", duration: 0.25
        )
        let second = Track(
            url: secondURL, title: "B", artist: "Artist", album: "Album", audioFormat: "WAV", duration: 0.25
        )
        try QueueState(
            tracks: [first.toAudioTrack()],
            currentIndex: 0,
            lastPlaybackPosition: 0.1
        ).save(to: defaults)
        let facade = AudioEngineFacade(
            configuration: .default.with(performanceMode: .efficiency),
            queueManager: AudioQueueManager(queueStateSuiteName: suiteName),
            monitor: FacadeMonitorStub(),
            playbackSettingsStore: AudioPlaybackSettingsStore(suiteName: suiteName),
            runtimeMonitoringEnabled: false
        )
        let engine = FacadeEngineStub(durationValue: 0.25)

        try await facade.initialize()
        facade.setCurrentEngine(engine, type: .avAudioEngine, format: .wav)
        try await facade.play(track: second)

        #expect(engine.seekPositions.isEmpty)
        #expect(facade.currentTrack?.id == second.id)
        #expect(facade.restoredTrackAtLaunch == false)
        await facade.shutdown()
    }

    @Test("Same-track playback failure preserves the restored position")
    @MainActor
    func sameTrackFailurePreservesRestoredPosition() async throws {
        let suiteName = "AudioEngineFacadeOrchestratorTests.retry-position.\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }
        let audioURL = try makeValidPCMTestAudioFile(name: "retry-position", fileExtension: "wav")
        defer { try? FileManager.default.removeItem(at: audioURL) }
        let track = Track(
            url: audioURL, title: "Retry", artist: "Artist", album: "Album", audioFormat: "WAV", duration: 0.25
        )
        try QueueState(
            tracks: [track.toAudioTrack()],
            currentIndex: 0,
            lastPlaybackPosition: 0.1
        ).save(to: defaults)
        let stateManager = PlaybackStateManager(enableTransitionValidation: false)
        let facade = AudioEngineFacade(
            configuration: .default.with(performanceMode: .efficiency),
            stateManager: stateManager,
            queueManager: AudioQueueManager(queueStateSuiteName: suiteName),
            monitor: FacadeMonitorStub(),
            playbackSettingsStore: AudioPlaybackSettingsStore(suiteName: suiteName),
            runtimeMonitoringEnabled: false
        )
        let engine = FacadeEngineStub(durationValue: 0.25)
        engine.playError = AudioError.playbackFailed(reason: "Injected failure")

        try await facade.initialize()
        facade.setCurrentEngine(engine, type: .avAudioEngine, format: .wav)
        await #expect(throws: (any Error).self) {
            try await facade.resume()
        }

        engine.playError = nil
        stateManager.forceUpdateState(.idle)
        try await facade.resume()

        #expect(engine.seekPositions == [0.1])
        await facade.shutdown()
    }

    @Test("Rebasing a recent library track preserves its complete display metadata")
    @MainActor
    func rebasingRecentLibraryTrackPreservesMetadata() throws {
        let fileManager = FileManager.default
        let documentsDirectory = try #require(
            fileManager.urls(for: .documentDirectory, in: .userDomainMask).first
        )
        let relativeDirectory = "Restore-\(UUID().uuidString)"
        let currentDirectory = documentsDirectory
            .appendingPathComponent("Music", isDirectory: true)
            .appendingPathComponent(relativeDirectory, isDirectory: true)
        try fileManager.createDirectory(at: currentDirectory, withIntermediateDirectories: true)
        defer { try? fileManager.removeItem(at: currentDirectory) }

        let sourceURL = try makeValidPCMTestAudioFile(name: "rebased-\(UUID().uuidString)")
        let availableURL = currentDirectory.appendingPathComponent("Song.caf")
        try fileManager.moveItem(at: sourceURL, to: availableURL)
        let staleURL = URL(
            fileURLWithPath: "/private/var/mobile/Containers/Data/Application/OLD/Documents/Music/"
                + relativeDirectory + "/Song.caf"
        )
        let track = Track(
            url: staleURL,
            title: "Metadata Track",
            artist: "Artist",
            album: "Album",
            audioFormat: "CAF",
            duration: 0.25,
            sampleRate: 96_000,
            bitDepth: 24,
            channels: 2,
            isLossless: true
        )
        track.genre = "Electronic"
        track.bitrate = 2_304

        let queueManager = AudioQueueManager()
        let uiState = AudioUIState()
        let facade = AudioEngineFacade(
            stateManager: PlaybackStateManager(),
            queueManager: queueManager,
            monitor: FacadeMonitorStub(),
            uiStateStore: uiState
        )

        let didRestore = facade.restoreLaunchTrack(track)

        #expect(didRestore)
        #expect(queueManager.currentTrack?.url == availableURL.standardizedFileURL)
        #expect(uiState.currentTrack === track)
        #expect(uiState.currentTrack?.sampleRate == 96_000)
        #expect(uiState.currentTrack?.bitDepth == 24)
        #expect(uiState.currentTrack?.genre == "Electronic")
        #expect(uiState.currentTrack?.bitrate == 2_304)
    }

    @Test("Launch fallback preserves an unavailable queue until playback commits it")
    @MainActor
    func launchFallbackDefersPersistenceUntilPlayback() async throws {
        let suiteName = "AudioEngineFacadeOrchestratorTests.fallback.\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }
        let unavailableTrack = LegacyTrack(
            title: "Unavailable Queue Track",
            artist: "Artist",
            album: "Album",
            url: URL(fileURLWithPath: "/unavailable/\(UUID().uuidString).caf"),
            duration: 120,
            format: .wav
        )
        try QueueState(tracks: [unavailableTrack], currentIndex: 0).save(to: defaults)

        let fallbackURL = try makeValidPCMTestAudioFile(name: "fallback-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: fallbackURL) }
        let fallbackTrack = Track(
            url: fallbackURL,
            title: "Recent Track",
            artist: "Artist",
            album: "Album",
            audioFormat: "CAF",
            duration: 0.25
        )
        let queueManager = AudioQueueManager(queueStateSuiteName: suiteName)
        let facade = AudioEngineFacade(
            stateManager: PlaybackStateManager(),
            queueManager: queueManager,
            monitor: FacadeMonitorStub(),
            uiStateStore: AudioUIState()
        )

        #expect(facade.restoreLaunchTrack(fallbackTrack))
        await queueManager.flushPendingPersistence()
        #expect(QueueState.load(from: defaults)?.currentTrack?.id == unavailableTrack.id)

        queueManager.commitRestoredFallbackIfNeeded()
        await queueManager.flushPendingPersistence()
        #expect(QueueState.load(from: defaults)?.currentTrack?.id == fallbackTrack.id)
    }

    @Test("Media-services reset before readiness records only the detection event")
    @MainActor
    func mediaServicesResetBeforeReadinessRecordsDetectionOnly() async {
        let monitor = FacadeMonitorStub()
        let facade = AudioEngineFacade(
            stateManager: PlaybackStateManager(),
            queueManager: AudioQueueManager(),
            monitor: monitor,
            runtimeMonitoringEnabled: false
        )

        await facade.audioSessionMediaServicesWereReset()

        #expect(monitor.playbackHealthEvents.map(\.kind) == [.mediaServicesResetDetected])
        #expect(facade.playbackHealthEvents.map(\.kind) == [.mediaServicesResetDetected])
    }

    @Test("Media-services reset recovery preserves the paused position and records the outcome")
    @MainActor
    func mediaServicesResetRecoveryPreservesPositionAndRecordsEvents() async throws {
        let suiteName = "AudioEngineFacadeOrchestratorTests.reset.\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let monitor = FacadeMonitorStub()
        let queueManager = AudioQueueManager(queueStateSuiteName: suiteName)
        let facade = AudioEngineFacade(
            configuration: .default.with(performanceMode: .efficiency),
            engineFactory: AudioEngineFactory(preferences: defaults),
            stateManager: PlaybackStateManager(),
            queueManager: queueManager,
            monitor: monitor,
            playbackSettingsStore: AudioPlaybackSettingsStore(suiteName: suiteName),
            runtimeMonitoringEnabled: false
        )

        let audioURL = try makeValidPCMTestAudioFile(
            name: "reset-recovery-\(UUID().uuidString)",
            fileExtension: "wav"
        )
        defer { try? FileManager.default.removeItem(at: audioURL) }
        let track = Track(
            url: audioURL,
            title: "reset-recovery",
            artist: "Artist",
            album: "Album",
            audioFormat: "WAV",
            duration: 0.25
        )

        try await facade.initialize()
        #expect(facade.restoreLaunchTrack(track))
        await queueManager.saveState(playbackPosition: 0.2)

        await facade.audioSessionMediaServicesWereReset()

        #expect(monitor.playbackHealthEvents.map(\.kind) == [
            .mediaServicesResetDetected,
            .mediaServicesResetRecoverySucceeded,
        ])
        #expect(monitor.playbackHealthEvents.last?.detail == "position=0.200")
        #expect(facade.currentState == .paused(currentTime: 0.2, duration: 0.25))

        await facade.shutdown()
        await facade.sessionManager.disableRemoteCommands()
    }

    @Test("getCurrentMetrics delegates to monitor")
    @MainActor
    func getCurrentMetricsDelegatesToMonitor() async throws {
        let monitor = FacadeMonitorStub()
        monitor.currentMetrics = AudioMetrics(
            cpuUsage: 12,
            memoryUsage: 1_024,
            bufferUnderruns: 0,
            decodingLatency: 0.01,
            bufferFillLevel: 0.8,
            droppedFrames: 0,
            renderLatency: 0.01
        )
        let facade = AudioEngineFacade(
            stateManager: PlaybackStateManager(),
            queueManager: AudioQueueManager(),
            monitor: monitor
        )

        let metrics = await facade.getCurrentMetrics()

        #expect(metrics.cpuUsage == 12)
        #expect(monitor.getCurrentMetricsCallCount == 1)
    }

    @Test("Concurrent initialization callers share one attempt")
    @MainActor
    func concurrentInitializationCallersShareOneAttempt() async throws {
        let monitor = FacadeMonitorStub()
        monitor.suspendStartMonitoring()
        let facade = AudioEngineFacade(
            monitor: monitor,
            runtimeMonitoringEnabled: true
        )

        let firstInitialization = Task { @MainActor in
            try await facade.initialize()
        }
        await monitor.waitUntilStartMonitoringBegins()

        let secondInitialization = Task { @MainActor in
            try await facade.initialize()
        }
        await Task.yield()

        #expect(monitor.startMonitoringIntervals.count == 1)

        monitor.resumeStartMonitoring()
        try await firstInitialization.value
        try await secondInitialization.value

        #expect(facade.isReady)
        #expect(monitor.startMonitoringIntervals.count == 1)

        await facade.shutdown()
    }

    @Test("Shutdown cancels initialization and leaves retryable state")
    @MainActor
    func shutdownCancelsInitializationAndLeavesRetryableState() async throws {
        let monitor = FacadeMonitorStub()
        monitor.suspendStartMonitoring()
        let facade = AudioEngineFacade(
            monitor: monitor,
            runtimeMonitoringEnabled: true
        )

        let initialization = Task { @MainActor in
            try await facade.initialize()
        }
        await monitor.waitUntilStartMonitoringBegins()

        await facade.shutdown()
        monitor.resumeStartMonitoring()

        await #expect(throws: CancellationError.self) {
            try await initialization.value
        }
        #expect(facade.isReady == false)

        monitor.allowStartMonitoring()
        try await facade.initialize()

        #expect(facade.isReady)
        #expect(monitor.startMonitoringIntervals.count == 2)

        await facade.shutdown()
    }

    @Test("Latest playback request wins while the delayed request cannot commit")
    @MainActor
    func latestPlaybackRequestWins() async throws {
        let clock = ControlledTestClock()
        let facade = AudioEngineFacade(
            monitor: FacadeMonitorStub(),
            runtimeMonitoringEnabled: false
        )
        var committedRequests: [String] = []

        let delayedRequest = Task { @MainActor in
            try await facade.performLatestPlaybackRequest {
                try await clock.sleep(for: .seconds(10))
                committedRequests.append("A")
            }
        }
        try await clock.waitUntilSleeperCount()

        let latestRequest = Task { @MainActor in
            try await facade.performLatestPlaybackRequest {
                committedRequests.append("B")
            }
        }

        try await latestRequest.value
        try await delayedRequest.value

        #expect(committedRequests == ["B"])
        #expect(facade.playbackError == nil)
    }

    @Test("Caller cancellation remains observable when no newer playback request supersedes it")
    @MainActor
    func callerCancellationRemainsObservable() async throws {
        let clock = ControlledTestClock()
        let facade = AudioEngineFacade(
            monitor: FacadeMonitorStub(),
            runtimeMonitoringEnabled: false
        )

        let request = Task { @MainActor in
            try await facade.performLatestPlaybackRequest {
                try await clock.sleep(for: .seconds(10))
            }
        }
        try await clock.waitUntilSleeperCount()
        request.cancel()

        await #expect(throws: CancellationError.self) {
            try await request.value
        }
        #expect(facade.playbackError == nil)
    }

    @Test("Playback control errors publish user-visible message")
    @MainActor
    func playbackControlErrorsPublishMessage() async throws {
        let facade = AudioEngineFacade()

        facade.reportPlaybackControlError(AudioError.queueEmpty)

        #expect(facade.lastPlaybackErrorMessage == AudioError.queueEmpty.errorDescription)
    }

    @Test("Latest playback error replaces previous message")
    @MainActor
    func latestPlaybackErrorReplacesPreviousMessage() async throws {
        let facade = AudioEngineFacade()
        let firstError = AudioError.queueEmpty
        let secondError = AudioError.playbackFailed(reason: "Second failure")

        facade.reportPlaybackControlError(firstError)
        facade.reportPlaybackControlError(secondError)

        #expect(facade.lastPlaybackErrorMessage == secondError.errorDescription)
    }

    @Test("Repeated playback error reuses the visible presentation")
    @MainActor
    func repeatedPlaybackErrorReusesVisiblePresentation() async throws {
        let facade = AudioEngineFacade()
        let error = AudioError.queueEmpty

        facade.reportPlaybackControlError(error)
        let firstPresentation = try #require(facade.playbackError)
        facade.reportPlaybackControlError(error)

        #expect(facade.playbackError?.id == firstPresentation.id)
        #expect(facade.playbackError?.message == error.errorDescription)
    }

    @Test("Only the current playback error presentation can dismiss itself")
    @MainActor
    func onlyCurrentPlaybackErrorCanDismissItself() async throws {
        let facade = AudioEngineFacade()

        facade.reportPlaybackControlError(AudioError.queueEmpty)
        let supersededID = try #require(facade.playbackError?.id)
        facade.reportPlaybackControlError(AudioError.playbackFailed(reason: "Current failure"))
        let currentID = try #require(facade.playbackError?.id)

        facade.dismissPlaybackControlError(id: supersededID)
        #expect(facade.playbackError?.id == currentID)

        facade.dismissPlaybackControlError(id: currentID)
        #expect(facade.playbackError == nil)
        #expect(facade.lastPlaybackErrorMessage == nil)
    }

    @Test("Playback error presentation disables animation for Reduce Motion")
    @MainActor
    func playbackErrorPresentationDisablesAnimationForReduceMotion() async throws {
        #expect(PlaybackErrorBanner.presentationAnimation(reduceMotion: true) == nil)
        #expect(PlaybackErrorBanner.presentationAnimation(reduceMotion: false) != nil)
    }

    @Test("A playback error haptic follows a new error and never a cleared one")
    @MainActor
    func playbackErrorHapticFollowsNewErrorsOnly() async throws {
        let first = UUID()
        let second = UUID()

        #expect(PlaybackErrorBanner.isNewError(previous: nil, current: first))
        #expect(PlaybackErrorBanner.isNewError(previous: first, current: second))
        #expect(!PlaybackErrorBanner.isNewError(previous: first, current: nil))
        #expect(!PlaybackErrorBanner.isNewError(previous: first, current: first))
    }

    @Test("Removing a library track drops its queue entries and keeps the current one")
    @MainActor
    func removingAnUpcomingLibraryTrackKeepsTheCurrentTrack() async throws {
        let queueManager = AudioQueueManager()
        let facade = AudioEngineFacade(
            stateManager: PlaybackStateManager(enableTransitionValidation: false),
            queueManager: queueManager,
            monitor: FacadeMonitorStub()
        )
        let first = makeTrack(name: "removal-first")
        let second = makeTrack(name: "removal-second")
        facade.replaceQueue(with: [first, second], startIndex: 0)
        facade.setCurrentTrack(first)

        await facade.removeLibraryTracks([second.id])

        #expect(queueManager.tracks.map(\.id) == [first.id])
        #expect(facade.currentTrack?.id == first.id)
    }

    @Test("Removing the playing library track moves playback to the next entry")
    @MainActor
    func removingThePlayingLibraryTrackPlaysTheNextEntry() async throws {
        let suiteName = "RemovePlayingLibraryTrack.\(UUID().uuidString)"
        defer { UserDefaults(suiteName: suiteName)?.removePersistentDomain(forName: suiteName) }
        let firstURL = try makeValidPCMTestAudioFile(name: "remove-playing-A", fileExtension: "wav")
        let secondURL = try makeValidPCMTestAudioFile(name: "remove-playing-B", fileExtension: "wav")
        defer {
            try? FileManager.default.removeItem(at: firstURL)
            try? FileManager.default.removeItem(at: secondURL)
        }
        let first = Track(url: firstURL, title: "A", artist: "Artist", album: "Album", audioFormat: "WAV", duration: 0.25)
        let second = Track(url: secondURL, title: "B", artist: "Artist", album: "Album", audioFormat: "WAV", duration: 0.25)
        let queueManager = AudioQueueManager(queueStateSuiteName: suiteName)
        let facade = AudioEngineFacade(
            configuration: .default.with(performanceMode: .efficiency),
            stateManager: PlaybackStateManager(enableTransitionValidation: false),
            queueManager: queueManager,
            monitor: FacadeMonitorStub(),
            playbackSettingsStore: AudioPlaybackSettingsStore(suiteName: suiteName),
            runtimeMonitoringEnabled: false
        )
        try await facade.initialize()
        facade.setCurrentEngine(FacadeEngineStub(durationValue: 0.25), type: .avAudioEngine, format: .wav)
        try await facade.playCollection([first, second], startIndex: 0, shuffled: false)
        #expect(facade.isPlaying)
        #expect(facade.currentTrack?.id == first.id)

        await facade.removeLibraryTracks([first.id])

        #expect(facade.currentTrack?.id == second.id)
        #expect(facade.isPlaying, "Playback continues on the next entry")
        #expect(queueManager.tracks.map(\.id) == [second.id])
        #expect(!queueManager.history.contains { $0.id == first.id })
        await facade.shutdown()
    }

    @Test("A track started while library tracks are removed keeps the queue and the surface")
    @MainActor
    func removingLibraryTracksLeavesATrackStartedDuringTheStopAlone() async throws {
        let suiteName = "RemoveLibraryTrackDuringStart.\(UUID().uuidString)"
        defer { UserDefaults(suiteName: suiteName)?.removePersistentDomain(forName: suiteName) }
        let urls = try ["removed", "started", "following"].map {
            try makeValidPCMTestAudioFile(name: "remove-during-start-\($0)", fileExtension: "wav")
        }
        defer { urls.forEach { try? FileManager.default.removeItem(at: $0) } }
        let removed = Track(url: urls[0], title: "Removed", artist: "Artist", album: "Album", audioFormat: "WAV", duration: 0.25)
        let started = Track(url: urls[1], title: "Started", artist: "Artist", album: "Album", audioFormat: "WAV", duration: 0.25)
        let following = Track(url: urls[2], title: "Following", artist: "Artist", album: "Album", audioFormat: "WAV", duration: 0.25)
        let persister = HeldQueueSavePersister()
        let queueManager = AudioQueueManager(queueStatePersister: persister)
        let facade = AudioEngineFacade(
            configuration: .default.with(performanceMode: .efficiency),
            stateManager: PlaybackStateManager(enableTransitionValidation: false),
            queueManager: queueManager,
            monitor: FacadeMonitorStub(),
            playbackSettingsStore: AudioPlaybackSettingsStore(suiteName: suiteName),
            runtimeMonitoringEnabled: false
        )
        try await facade.initialize()
        facade.setCurrentEngine(FacadeEngineStub(durationValue: 0.25), type: .avAudioEngine, format: .wav)
        try await facade.playCollection([removed], startIndex: 0, shuffled: false)
        #expect(facade.isPlaying)

        // Nothing follows the removed track, so the removal stops playback.
        // The stop is held where it saves the queue, after the engine stopped.
        persister.holdNextSave()
        let removal = Task { await facade.removeLibraryTracks([removed.id]) }
        defer { persister.releaseHeldSave() }
        await persister.waitUntilASaveIsHeld()
        #expect(!facade.isPlaying)

        // The listener starts another list before the removal finishes.
        try await facade.playCollection([started, following], startIndex: 0, shuffled: false)
        let startedEntryID = try #require(queueManager.currentTrack?.entryID)
        #expect(facade.currentTrack?.id == started.id)

        persister.releaseHeldSave()
        await removal.value

        #expect(queueManager.currentTrack?.entryID == startedEntryID, "The queue stays on the track that started")
        #expect(facade.currentTrack?.id == started.id, "The playback surface keeps showing it")
        #expect(queueManager.tracks.map(\.id) == [started.id, following.id])
        await facade.shutdown()
    }

    @Test("Removing the paused current library track shows the next entry, paused")
    @MainActor
    func removingThePausedCurrentLibraryTrackPresentsTheNextEntry() async throws {
        let queueManager = AudioQueueManager()
        let facade = AudioEngineFacade(
            stateManager: PlaybackStateManager(enableTransitionValidation: false),
            queueManager: queueManager,
            monitor: FacadeMonitorStub()
        )
        let first = makeTrack(name: "removal-current")
        let second = makeTrack(name: "removal-following")
        facade.replaceQueue(with: [first, second], startIndex: 0)
        facade.setCurrentTrack(first)

        await facade.removeLibraryTracks([first.id])

        #expect(queueManager.tracks.map(\.id) == [second.id])
        #expect(queueManager.currentTrack?.id == second.id)
        #expect(facade.currentTrack?.id == second.id)
        #expect(!facade.isPlaying)

        await facade.removeLibraryTracks([second.id])
        #expect(queueManager.tracks.isEmpty)
        #expect(facade.currentTrack == nil)
    }

    @Test("Remote command failures are surfaced by facade")
    @MainActor
    func remoteCommandFailuresAreSurfaced() async throws {
        let stateManager = PlaybackStateManager(enableTransitionValidation: false)
        let queueManager = AudioQueueManager()
        let facade = AudioEngineFacade(
            stateManager: stateManager,
            queueManager: queueManager,
            monitor: FacadeMonitorStub()
        )

        await facade.audioSessionDidReceiveCommand(.seek(to: 15))

        #expect(facade.lastPlaybackErrorMessage != nil)
    }

    @MainActor
    private func makeTrack(name: String) -> Track {
        let url = URL(fileURLWithPath: NSTemporaryDirectory())
            .appendingPathComponent(name)
            .appendingPathExtension("flac")
        return Track(
            url: url,
            title: name,
            artist: "Artist",
            album: "Album",
            audioFormat: "FLAC",
            duration: 120
        )
    }

    /// A real WAV file, so format detection can measure the source.
    private func makeToneTrack(in directory: URL) throws -> Track {
        let url = directory.appendingPathComponent("tone.wav")
        let format = try #require(AVAudioFormat(standardFormatWithSampleRate: 44_100, channels: 2))
        let buffer = try #require(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 4_410))
        buffer.frameLength = 4_410
        let channels = try #require(buffer.floatChannelData)
        for frame in 0 ..< 4_410 {
            let sample = sinf(2 * .pi * Float(frame) / 100) * 0.1
            channels[0][frame] = sample
            channels[1][frame] = sample
        }
        let file = try AVAudioFile(forWriting: url, settings: format.settings)
        try file.write(from: buffer)
        file.close()
        return Track(
            url: url,
            title: "tone",
            artist: "Artist",
            album: "Album",
            audioFormat: "WAV",
            duration: 0.1
        )
    }

    private func makeFacadeDefaults(_ suffix: String) -> UserDefaults {
        let suiteName = "AudioEngineFacadeOrchestratorTests.\(suffix)"
        if let defaults = UserDefaults(suiteName: suiteName) {
            defaults.removePersistentDomain(forName: suiteName)
            return defaults
        }

        let fallback = UserDefaults.standard
        fallback.removePersistentDomain(forName: suiteName)
        return fallback
    }

    @MainActor
    private func makeValidPCMTestAudioFile(name: String, fileExtension: String = "caf") throws -> URL {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent(name)
            .appendingPathExtension(fileExtension)
        let format = try #require(
            AVAudioFormat(standardFormatWithSampleRate: 44_100, channels: 2)
        )
        let buffer = try #require(
            AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 11_025)
        )
        buffer.frameLength = 11_025
        let file = try AVAudioFile(forWriting: url, settings: format.settings)
        try file.write(from: buffer)
        return url
    }
}

private final class FacadeMonitorStub: AudioPerformanceMonitoring, PlaybackHealthEventLogging {
    var metricsPublisher: AnyPublisher<AudioMetrics, Never> { Empty(completeImmediately: false).eraseToAnyPublisher() }
    var currentMetrics: AudioMetrics = .empty
    var attachedEngines: [AudioEngineService] = []
    var getCurrentMetricsCallCount = 0
    private(set) var playbackHealthEvents: [PlaybackHealthEvent] = []
    private let playbackHealthEventsSubject = CurrentValueSubject<[PlaybackHealthEvent], Never>([])

    var playbackHealthEventsPublisher: AnyPublisher<[PlaybackHealthEvent], Never> {
        playbackHealthEventsSubject.eraseToAnyPublisher()
    }

    func recordPlaybackHealthEvent(_ kind: PlaybackHealthEvent.Kind, detail: String?) {
        playbackHealthEvents.append(
            PlaybackHealthEvent(kind: kind, timestamp: Date(), detail: detail)
        )
        playbackHealthEventsSubject.send(playbackHealthEvents)
    }
    private(set) var updateIntervals: [TimeInterval] = []
    private(set) var startMonitoringIntervals: [TimeInterval] = []
    private(set) var stopMonitoringCallCount = 0
    private(set) var detachCallCount = 0
    private var shouldSuspendStartMonitoring = false
    private var suspendedStartMonitoringContinuation: CheckedContinuation<Void, Never>?
    private var startMonitoringObservers: [CheckedContinuation<Void, Never>] = []
    private var suspendedStartMonitoringWasCancelled = false

    var isMonitoring: Bool { get async { !startMonitoringIntervals.isEmpty && stopMonitoringCallCount == 0 } }

    func startMonitoring(updateInterval: TimeInterval) async {
        startMonitoringIntervals.append(updateInterval)

        let observers = startMonitoringObservers
        startMonitoringObservers.removeAll()
        observers.forEach { $0.resume() }

        guard shouldSuspendStartMonitoring else { return }

        await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                if suspendedStartMonitoringWasCancelled || Task.isCancelled {
                    continuation.resume()
                } else {
                    suspendedStartMonitoringContinuation = continuation
                }
            }
        } onCancel: {
            Task { @MainActor [weak self] in
                self?.cancelSuspendedStartMonitoring()
            }
        }
    }

    func stopMonitoring() async {
        stopMonitoringCallCount += 1
    }

    func updateMonitoringInterval(_ interval: TimeInterval) async {
        updateIntervals.append(interval)
    }

    func getCurrentMetrics() async -> AudioMetrics {
        getCurrentMetricsCallCount += 1
        return currentMetrics
    }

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

    func attachToEngine(_ engine: AudioEngineService) async {
        attachedEngines.append(engine)
    }

    func detachFromEngine() async {
        detachCallCount += 1
    }

    func suspendStartMonitoring() {
        shouldSuspendStartMonitoring = true
        suspendedStartMonitoringWasCancelled = false
    }

    func allowStartMonitoring() {
        shouldSuspendStartMonitoring = false
        suspendedStartMonitoringWasCancelled = false
        resumeStartMonitoring()
    }

    func waitUntilStartMonitoringBegins() async {
        if !startMonitoringIntervals.isEmpty {
            return
        }

        await withCheckedContinuation { continuation in
            startMonitoringObservers.append(continuation)
        }
    }

    func resumeStartMonitoring() {
        let continuation = suspendedStartMonitoringContinuation
        suspendedStartMonitoringContinuation = nil
        continuation?.resume()
    }

    private func cancelSuspendedStartMonitoring() {
        suspendedStartMonitoringWasCancelled = true
        resumeStartMonitoring()
    }

    var currentEngine: AudioEngineService? { get async { attachedEngines.last } }

    func startProfiling(duration _: TimeInterval?) async {}
    func stopProfiling() async {}
    var isProfiling: Bool { get async { false } }

}

private final class FacadeEngineStub: AudioEngineService {
    var currentTimeValue: TimeInterval
    var durationValue: TimeInterval
    var isPlayingValue: Bool
    var stopCallCount = 0
    var seekPositions: [TimeInterval] = []
    var playError: (any Error)?
    var formatEvidence: AudioEngineFormatEvidence?

    init(
        currentTimeValue: TimeInterval = 0,
        durationValue: TimeInterval = 120,
        isPlayingValue: Bool = false,
        formatEvidence: AudioEngineFormatEvidence? = nil
    ) {
        self.currentTimeValue = currentTimeValue
        self.durationValue = durationValue
        self.isPlayingValue = isPlayingValue
        self.formatEvidence = formatEvidence
    }

    var currentTime: TimeInterval { get async { currentTimeValue } }
    var duration: TimeInterval { get async { durationValue } }
    var isPlaying: Bool { get async { isPlayingValue } }
    var volume: Float { get async { 1.0 } }
    var audioFormat: AudioFormat? { get async { .flac } }
    func playbackFormatEvidence() async -> AudioEngineFormatEvidence? { formatEvidence }

    func load(url _: URL) async throws {}
    func play() async throws {
        if let playError { throw playError }
        isPlayingValue = true
    }
    func pause() async { isPlayingValue = false }
    func stop() async {
        stopCallCount += 1
        isPlayingValue = false
    }

    func seek(to time: TimeInterval) async throws {
        seekPositions.append(time)
        currentTimeValue = time
    }

    func setVolume(_: Float) async {}
    func setPlaybackRate(_: Double) async {}
    func applyGainStage(_: GainStagePlan) async {}
    func configure(with _: AudioEngineConfiguration) async throws {}
    func prepareNext(url _: URL) async {}
    func invalidatePreparedTransition() async {}
    func crossfade(to _: URL, duration _: TimeInterval, playbackRate _: Double, gainStage _: GainStagePlan) async throws {}
    var metricsAvailability: AudioMetricsAvailability { .available }
    func availableMetrics() async -> AudioMetrics? { .empty }
    func collectMetrics() async {}
}

/// Holds the next explicit queue save until the test releases it, so a test
/// can act while a stop is persisting the queue. Nothing is stored.
private final class HeldQueueSavePersister: QueueStatePersisting {
    private var holdsNextSave = false
    private var heldSave: CheckedContinuation<Void, Never>?
    private var holdWaiter: CheckedContinuation<Void, Never>?

    func holdNextSave() {
        holdsNextSave = true
    }

    /// Returns once a save is held. A save that never comes is recorded as an
    /// issue after ten seconds, so a broken test fails instead of hanging.
    func waitUntilASaveIsHeld() async {
        guard heldSave == nil else { return }
        let timeout = Task { [weak self] in
            guard (try? await Task.sleep(for: .seconds(10))) != nil, let self, let waiter = holdWaiter else { return }
            holdWaiter = nil
            Issue.record("No queue save arrived to hold")
            waiter.resume()
        }
        await withCheckedContinuation { continuation in
            holdWaiter = continuation
        }
        timeout.cancel()
    }

    func releaseHeldSave() {
        heldSave?.resume()
        heldSave = nil
    }

    func requestSave(_: QueueState) {}

    func save(_: QueueState) async {
        guard holdsNextSave else { return }
        holdsNextSave = false
        await withCheckedContinuation { continuation in
            heldSave = continuation
            holdWaiter?.resume()
            holdWaiter = nil
        }
    }

    func load() async -> QueueState? { nil }
    func clear() async {}
    func flush() async {}
}
