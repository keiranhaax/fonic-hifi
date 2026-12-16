//
//  AudioEngineFacade.swift
//  Fonic HiFi
//
//  Created by Claude on 5/27/2025.
//

import Accessibility
import AVFoundation
import Combine
import Foundation
import MediaPlayer
import Observation
import OSLog
import UIKit

/// High-level facade that composes the modular audio subsystems introduced in Phase 2C.
/// Responsibilities:
///  - Wire audio session, queue, diagnostics, and playback state managers
///  - Delegate engine lifecycle to `AudioEngineManager`
///  - Forward playback commands through `PlaybackController`
///  - Surface UI-facing state via `AudioUIState`
@MainActor
public final class AudioEngineFacade: ObservableObject {
    // MARK: - Core Services

    public let sessionManager: AudioSessionManager
    public let formatDetectionManager: AudioFormatDetectionManager
    public let engineFactory: AudioEngineFactory
    public let stateManager: PlaybackStateManager
    public let queueManager: AudioQueueManager
    public let validator: BitPerfectValidator
    public let monitor: any AudioPerformanceMonitoring & PlaybackHealthEventLogging
    public let playbackSettingsStore: AudioPlaybackSettingsStore
    public let sleepTimerManager: SleepTimerManager
    public let progressStore: PlaybackProgressStore

    private let playbackRateSubject = PassthroughSubject<Double, Never>()
    public var playbackRatePublisher: AnyPublisher<Double, Never> {
        playbackRateSubject.eraseToAnyPublisher()
    }

    /// Listening session tracking service
    private var sessionService: ListeningSessionService?

    // MARK: - Derived Read-Only State

    public var currentState: PlaybackState { stateCoordinator.currentState }
    public var queueState: QueueState { stateCoordinator.queueState }
    public var isPlaying: Bool { currentState.isPlaying }
    public var playbackProgress: Double { currentState.progress ?? 0.0 }
    public var currentTime: TimeInterval { currentState.currentTime ?? 0.0 }
    public var duration: TimeInterval { currentState.duration ?? 0.0 }

    public var performanceMode: PerformanceMode {
        engineManager.configuration.performanceMode
    }

    public var crossfadeDuration: TimeInterval { engineManager.configuration.crossfadeDuration }
    public var transitionMode: TransitionMode { engineManager.configuration.transitionMode }
    public var outputSampleRatePolicy: OutputSampleRatePolicy { engineManager.configuration.outputSampleRatePolicy }
    public var fixedOutputSampleRate: Double { engineManager.configuration.fixedOutputSampleRate }
    public var replayGainMode: ReplayGainMode { engineManager.configuration.replayGainMode }
    public var playbackRate: Double { engineManager.configuration.playbackRate }
    public var isGaplessEnabled: Bool { engineManager.configuration.enableGapless }
    public var isPositiveGainEnabled: Bool { engineManager.configuration.positiveGainEnabled }
    public var isHeadroomEnabled: Bool { engineManager.configuration.headroomEnabled }

    public private(set) var isReady: Bool = false
    public private(set) var restoredTrackAtLaunch = false

    // MARK: - UI State Proxies

    @Published public private(set) var currentTrack: Track?
    @Published public private(set) var showMiniPlayer: Bool = false
    @Published public private(set) var diagnosticsStatus: DiagnosticsStatus = .empty
    @Published public private(set) var playbackError: PlaybackErrorPresentation?
    @Published public private(set) var equalizerConfiguration: EqualizerConfiguration = .default
    @Published public private(set) var equalizerApplicationResult: EqualizerApplicationResult = .waitingForEngine
    @Published public var abLoopState = ABLoopState()

    public var lastPlaybackErrorMessage: String? { playbackError?.message }

    /// Recent playback-health events recorded for the diagnostics panel (oldest first).
    public var playbackHealthEvents: [PlaybackHealthEvent] {
        monitor.playbackHealthEvents
    }

    private struct PendingRestoredPosition {
        let trackID: UUID
        let position: TimeInterval
    }

    /// Position restored for the persisted track only. Selecting another track
    /// must never inherit this value.
    private var pendingRestoredPosition: PendingRestoredPosition?

    /// Refresh downloaded artwork without loading a track or disturbing playback.
    func refreshLibraryArtwork() async {
        await playbackController.refreshNowPlayingMetadata(refreshArtwork: true)
    }

    // MARK: - Components

    private let progressTimer = ProgressTimerManager()
    private let uiStateStore: AudioUIState
    private let engineManager: AudioEngineManager
    private let artworkDataProvider: PlaybackArtworkDataProvider?
    private lazy var playbackController: PlaybackController = .init(
        sessionManager: sessionManager,
        formatDetectionManager: formatDetectionManager,
        validator: validator,
        stateManager: stateManager,
        queueManager: queueManager,
        engineManager: engineManager,
        progressTimer: progressTimer,
        uiState: uiStateStore,
        diagnosticsHandler: { [weak self] track, info in
            guard let self else { return }
            await refreshDiagnostics(for: track, formatInfo: info)
        },
        artworkDataProvider: artworkDataProvider,
    )

    private lazy var queueCoordinator: QueueCoordinator = .init(
        queueManager: queueManager,
        stateManager: stateManager,
        engineManager: engineManager,
        playbackController: playbackController,
    )

    private lazy var stateCoordinator: StateCoordinator = .init(
        stateManager: stateManager,
        queueManager: queueManager,
        sessionManager: sessionManager,
        uiStateStore: uiStateStore,
        facade: self,
    )

    private var cancellables = Set<AnyCancellable>()
    private let logger = Log.logger(.audioEngineFacade)
    private var isInitialized = false
    private var initializationTask: Task<Void, Error>?
    private var initializationAttemptID: UUID?
    private var lifecycleID = UUID()
    private var shutdownTask: Task<Void, Never>?
    private var playbackRequestTask: Task<Void, Error>?
    private var playbackRequestID: UUID?
    private var userStartGeneration: UInt = 0
    var hasPendingPlaybackStart: Bool { playbackRequestTask != nil }
    /// Whether the request in flight is a natural-completion advance, which
    /// pause, seek and remote Stop wait for instead of cancelling.
    private var playbackRequestIsNaturalAdvance = false
    /// Queue additions that arrive after initialization started and before it
    /// restored the saved queue; `nil` when none are being held. They are
    /// applied after the restore, so they follow the restored entries as an
    /// addition made while the queue loads does, instead of making the
    /// restore skip and their save replace the stored queue.
    private var queueAdditionsAwaitingRestore: [@MainActor () -> Void]?
    private var lastObservedQueueState: QueueState?
    private var lastObservedTrackID: UUID?
    /// Latest queue-driven gapless reconciliation. Each refresh waits for the
    /// previous one, and shutdown cancels the chain.
    private var preparedTransitionRefreshTask: Task<Void, Never>?
    /// Pending debounced re-measurement of the signal path after a setting
    /// or route change; a newer change replaces it and shutdown cancels it.
    private var diagnosticsRefreshTask: Task<Void, Never>?
    /// Orders diagnostics measurements: only the latest one may publish.
    private var diagnosticsMeasurementGeneration: UInt64 = 0
    /// Delay that coalesces a burst of changes (slider drags, route
    /// renegotiation) into one re-measurement.
    static let diagnosticsRefreshDebounce: Duration = .milliseconds(300)
    /// Debounce sleep; a deterministic test seam.
    var diagnosticsRefreshSleeper: @MainActor (Duration) async throws -> Void = { duration in
        try await Task.sleep(for: duration)
    }
    private var lastHandledPreference: String?
    private var preferenceObserver: NSKeyValueObservation?
    private let applicationNotificationCenter: NotificationCenter
    private static let runtimeMonitoringDefaultsKey = "audioRuntimeMonitoringEnabled"
    /// Previous restarts the current track instead of moving back once more
    /// than this much of it has played.
    static let previousTrackRestartThreshold: TimeInterval = 3
    private let runtimeMonitoringEnabledOverride: Bool?

    var isRuntimeMonitoringEnabled: Bool {
        if let runtimeMonitoringEnabledOverride {
            return runtimeMonitoringEnabledOverride
        }
        if UserDefaults.standard.object(forKey: Self.runtimeMonitoringDefaultsKey) != nil {
            return UserDefaults.standard.bool(forKey: Self.runtimeMonitoringDefaultsKey)
        }
        #if DEBUG
            return true
        #else
            return false
        #endif
    }

    // MARK: - Initialization

    public init(
        configuration: AudioEngineConfiguration = .default,
        sessionManager: AudioSessionManager? = nil,
        formatDetectionManager: AudioFormatDetectionManager? = nil,
        engineFactory: AudioEngineFactory? = nil,
        stateManager: PlaybackStateManager? = nil,
        queueManager: AudioQueueManager? = nil,
        validator: BitPerfectValidator? = nil,
        monitor: (any AudioPerformanceMonitoring & PlaybackHealthEventLogging)? = nil,
        playbackSettingsStore: AudioPlaybackSettingsStore? = nil,
        uiStateStore: AudioUIState? = nil,
        runtimeMonitoringEnabled: Bool? = nil,
        sleepTimerManager: SleepTimerManager? = nil,
        artworkDataProvider: PlaybackArtworkDataProvider? = nil,
        applicationNotificationCenter: NotificationCenter = .default,
    ) {
        self.applicationNotificationCenter = applicationNotificationCenter
        self.sessionManager = sessionManager ?? AudioSessionManager()
        self.formatDetectionManager = formatDetectionManager ?? AudioFormatDetectionManager()
        self.stateManager = stateManager ?? PlaybackStateManager()
        self.queueManager = queueManager ?? AudioQueueManager()
        self.validator = validator ?? BitPerfectValidator()
        let selectedMonitor = monitor ?? AudioMonitor()
        self.monitor = selectedMonitor
        let recoveryFailureRelay = EngineRecoveryFailureRelay()
        if let engineFactory {
            self.engineFactory = engineFactory
        } else {
            self.engineFactory = AudioEngineFactory(
                configurationRecoveryFailureHandler: { [weak selectedMonitor] kind, detail in
                    selectedMonitor?.recordPlaybackHealthEvent(kind, detail: detail)
                    recoveryFailureRelay.reportFailure()
                }
            )
        }
        self.playbackSettingsStore = playbackSettingsStore ?? AudioPlaybackSettingsStore()
        self.sleepTimerManager = sleepTimerManager ?? SleepTimerManager()
        self.uiStateStore = uiStateStore ?? AudioUIState()
        progressStore = PlaybackProgressStore(initialState: self.stateManager.currentState)
        runtimeMonitoringEnabledOverride = runtimeMonitoringEnabled
        self.artworkDataProvider = artworkDataProvider
        engineManager = AudioEngineManager(
            configuration: configuration,
            engineFactory: self.engineFactory,
            monitor: self.monitor,
        )

        currentTrack = self.uiStateStore.currentTrack
        showMiniPlayer = self.uiStateStore.showMiniPlayer
        diagnosticsStatus = self.uiStateStore.diagnosticsStatus

        setupStateBindings()
        self.monitor.playbackHealthEventsPublisher
            .dropFirst()
            .sink { [weak self] _ in
                Task { @MainActor [weak self] in
                    self?.objectWillChange.send()
                }
            }
            .store(in: &cancellables)
        // Sleep-timer ticks are observed by the views that show the timer;
        // forwarding them here would re-render every facade observer each second.
        engineManager.equalizerApplicationResultHandler = { [weak self] result in
            self?.equalizerApplicationResult = result
        }
        _ = queueCoordinator
        _ = stateCoordinator

        // Wire up auto-advance when tracks complete
        playbackController.onTrackComplete = { [weak self] completedTransport in
            guard let self else { return }
            // `completedTransport` is the transport the completed track
            // belonged to. A user request still in flight (a selection that
            // was loading) is not superseded: the completion waits for it and
            // advances only if no start committed since that track's start.

            do {
                try await self.performLatestPlaybackRequest(naturalAdvance: true) {
                    guard self.playbackController.transportGeneration == completedTransport else {
                        self.logger.info("Dropped a completion: a newer start owns the transport")
                        return
                    }
                    _ = self.sessionService?.endSessionInBackground(
                        wasSkipped: false,
                        wasCompleted: true
                    )
                    let didAdvance: Bool
                    do {
                        didAdvance = try await self.queueCoordinator.playNextAfterCompletion()
                    } catch is CancellationError {
                        throw CancellationError()
                    } catch {
                        // The finished track cannot hand over. End playback
                        // on its stopped surface (one attempt, no retry loop)
                        // and let the outer handler surface the reason.
                        await self.playbackController.finishQueuePlayback()
                        await self.queueManager.saveState(playbackPosition: 0)
                        await self.releaseAudioSessionAfterPlaybackEnded()
                        throw error
                    }
                    // A started successor is committed; its session starts even
                    // if a newer command cancelled this request meanwhile.
                    guard didAdvance else {
                        // Queue exhaustion is a genuine end of playback. The
                        // coordinator already stopped the engine; release
                        // audio focus only on this terminal path. The ended
                        // queue resumes from the start, so a position an
                        // earlier pause saved must not survive suspension.
                        await self.queueManager.saveState(playbackPosition: 0)
                        await self.releaseAudioSessionAfterPlaybackEnded()
                        return
                    }
                    await self.startSessionForCurrentQueueTrack()
                    self.clearPlaybackErrorAfterSuccessfulStart()
                }
            } catch is CancellationError {
                // A newer playback command owns the transport.
            } catch {
                self.logger.error("Failed to auto-advance: \(error.localizedDescription, privacy: .private)")
                self.reportPlaybackControlError(error)
            }
        }

        // Wire up A-B loop checking
        playbackController.loopCheckHandler = { [weak self] currentTime in
            guard let self,
                  self.abLoopState.isEnabled,
                  let pointA = self.abLoopState.pointA,
                  let pointB = self.abLoopState.pointB,
                  currentTime >= pointB else { return nil }
            return pointA
        }

        self.sleepTimerManager.onComplete = { [weak self] in
            Task { @MainActor [weak self] in
                await self?.pause()
            }
        }
        self.sleepTimerManager.isPlaybackActive = { [weak self] in
            // Loading, seeking and buffering are about to play: a timer that
            // expires then must still stop playback.
            self?.stateManager.currentState.isPlayingOrStarting ?? false
        }
        self.sleepTimerManager.onVolumeChange = { [weak self] volume in
            Task { @MainActor [weak self] in
                guard let self else { return }
                await self.playbackController.setVolume(volume)
            }
        }

        recoveryFailureRelay.facade = self

        logger.info("AudioEngineFacade initialised with configuration: \(String(describing: configuration.performanceMode), privacy: .public)")
    }

    // MARK: - Session Tracking Configuration

    /// Configure listening session tracking with the data actor
    /// - Parameter dataActor: The TrackDataActor for persisting listening sessions
    public func configureSessionTracking(dataActor: TrackDataActor) {
        configureSessionTracking(service: ListeningSessionService(dataActor: dataActor))
    }

    /// Installs a prepared session service; tests use it to inject a recorder
    /// and clock.
    func configureSessionTracking(service: ListeningSessionService) {
        service.observePlaybackRate({ [weak self] in self?.playbackRate ?? 1 }, changes: playbackRatePublisher)
        sessionService = service
        logger.info("Session tracking configured")
    }

    /// Starts the session for the committed queue track. `startSession`
    /// records any still-active session as skipped, so the previous track's
    /// session ends only once a replacement actually owns playback.
    private func startSessionForCurrentQueueTrack() async {
        guard let track = queueManager.currentTrack else { return }
        let engineDuration = if let engine = engineManager.currentEngine {
            await engine.duration
        } else {
            0.0
        }
        let duration = engineDuration > 0 ? engineDuration : track.duration
        await sessionService?.startSession(trackId: track.id, duration: duration)
    }

    /// Continues the active session when the same track is reloaded (for
    /// example after an error), otherwise starts a new one.
    private func startOrContinueSession(
        for trackID: UUID,
        appliedRestoredPosition: TimeInterval?
    ) async throws {
        guard let sessionService else { return }
        if sessionService.activeSession?.trackId == trackID {
            sessionService.resumeSession()
        } else if let engine = engineManager.currentEngine {
            let duration = await engine.duration
            await sessionService.startSession(trackId: trackID, duration: duration)
        }
        if appliedRestoredPosition != nil {
            sessionService.recordSeek()
        }
    }

    /// A failed start can leave the engine stopped; stop accruing listening
    /// time for the track that is no longer audible.
    private func reconcileSessionAfterFailedStart() {
        guard !stateManager.currentState.isPlaying else { return }
        sessionService?.pauseSession()
    }

    private func releaseAudioSessionAfterPlaybackEnded() async {
        await playbackController.releaseOutputNegotiation()
        do {
            try await sessionManager.deactivateAudioSession()
        } catch {
            logger.error(
                "Failed to deactivate audio session at end of playback: \(error.localizedDescription, privacy: .private)"
            )
        }
    }

    // MARK: - Configuration Mutations

    /// Takes effect the next time output is negotiated, like the sample-rate
    /// policy. Applied from the configuration as it is now and persisted, as
    /// the other settings are.
    public func updatePerformanceMode(_ mode: PerformanceMode) async {
        let updated = engineManager.configuration.with(performanceMode: mode)
        await engineManager.updateConfiguration(updated)
        await playbackSettingsStore.setPerformanceMode(mode)
        objectWillChange.send()
    }

    public func updateCrossfadeDuration(_ duration: TimeInterval) async {
        let updated = engineManager.configuration.with(crossfadeDuration: duration)
        await engineManager.updateConfiguration(updated)
        await playbackSettingsStore.setCrossfadeDuration(duration)
        // The duration is the armed overlap in crossfade mode and decides
        // between a boundary and a completion crossfade otherwise.
        await playbackController.refreshPreparedTransitionAfterTransitionChange()
        scheduleDiagnosticsRefresh()
        objectWillChange.send()
    }

    public func updateTransitionMode(_ mode: TransitionMode) async {
        let updated = engineManager.configuration.with(transitionMode: mode)
        await engineManager.updateConfiguration(updated)
        await playbackSettingsStore.setTransitionMode(mode)
        // The mode decides whether completion is armed in the engine or
        // crossfaded; re-plan the successor under the new rule.
        await playbackController.refreshPreparedTransitionAfterTransitionChange()
        scheduleDiagnosticsRefresh()
        objectWillChange.send()
    }

    /// Takes effect the next time output is negotiated (a track start or a
    /// route change), not under the track already rendering.
    public func updateOutputSampleRatePolicy(_ policy: OutputSampleRatePolicy) async {
        let updated = engineManager.configuration.with(outputSampleRatePolicy: policy)
        await engineManager.updateConfiguration(updated)
        await playbackSettingsStore.setOutputSampleRatePolicy(policy)
        objectWillChange.send()
    }

    /// Takes effect the next time output is negotiated, like the policy.
    public func updateFixedOutputSampleRate(_ rate: Double) async {
        guard OutputSampleRatePolicy.fixedRateChoices.contains(rate) else { return }
        let updated = engineManager.configuration.with(fixedOutputSampleRate: rate)
        await engineManager.updateConfiguration(updated)
        await playbackSettingsStore.setFixedOutputSampleRate(rate)
        objectWillChange.send()
    }

    public func updateReplayGainMode(_ mode: ReplayGainMode) async {
        let updated = engineManager.configuration.with(replayGainMode: mode)
        await engineManager.updateConfiguration(updated)
        await playbackSettingsStore.setReplayGainMode(mode)
        await playbackController.reapplyPlaybackParameters()
        scheduleDiagnosticsRefresh()
        objectWillChange.send()
    }

    public func updatePlaybackRate(_ rate: Double) async {
        let previousRate = engineManager.configuration.playbackRate
        let updated = engineManager.configuration.with(playbackRate: rate)
        await engineManager.updateConfiguration(updated)
        await playbackSettingsStore.setPlaybackRate(rate)
        if let engine = engineManager.currentEngine {
            await engine.setPlaybackRate(rate)
        }
        await playbackController.reapplyPlaybackParameters()
        await playbackController.refreshNowPlayingMetadata()
        scheduleDiagnosticsRefresh()
        if playbackRate != previousRate {
            playbackRateSubject.send(playbackRate)
        }
        objectWillChange.send()
    }

    /// Raise Quiet Tracks. Re-plans the sounding track and the armed
    /// successor, whose plans depend on it.
    public func updatePositiveGainEnabled(_ enabled: Bool) async {
        let updated = engineManager.configuration.with(positiveGainEnabled: enabled)
        await engineManager.updateConfiguration(updated)
        await playbackSettingsStore.setPositiveGainEnabled(enabled)
        await playbackController.reapplyPlaybackParameters()
        scheduleDiagnosticsRefresh()
        objectWillChange.send()
    }

    /// Headroom. Re-plans the sounding track and the armed successor, whose
    /// plans depend on it.
    public func updateHeadroomEnabled(_ enabled: Bool) async {
        let updated = engineManager.configuration.with(headroomEnabled: enabled)
        await engineManager.updateConfiguration(updated)
        await playbackSettingsStore.setHeadroomEnabled(enabled)
        await playbackController.reapplyPlaybackParameters()
        scheduleDiagnosticsRefresh()
        objectWillChange.send()
    }

    public func updateGaplessEnabled(_ enabled: Bool) async {
        let updated = engineManager.configuration.with(enableGapless: enabled)
        await engineManager.updateConfiguration(updated)
        await playbackSettingsStore.setGaplessEnabled(enabled)
        await playbackController.refreshPreparedTransition()
        objectWillChange.send()
    }

    @discardableResult
    public func applyEQ(
        _ configuration: EqualizerConfiguration
    ) async -> EqualizerApplicationResult {
        equalizerConfiguration = configuration
        await playbackSettingsStore.setEqualizerConfiguration(configuration)
        let result = await engineManager.updateEqualizerConfiguration(configuration)
        equalizerApplicationResult = result
        // EQ feeds the headroom predicate of the gain plans.
        await playbackController.reapplyGainStageAfterEqualizerChange()
        // Enabling EQ on an engine without it defers a switch; the armed
        // successor must not carry the old engine past the boundary.
        await playbackController.refreshPreparedTransition()
        scheduleDiagnosticsRefresh()

        logger.debug(
            "Updated EQ configuration: \(LogPrivacy.truncated(configuration.presetName ?? "Custom", limit: 32), privacy: .private)"
        )
        return result
    }

    /// Reapply the stored EQ configuration (e.g., after engine switch)
    @discardableResult
    public func reapplyEQConfiguration() async -> EqualizerApplicationResult {
        let result = await engineManager.updateEqualizerConfiguration(equalizerConfiguration)
        equalizerApplicationResult = result
        return result
    }

    // MARK: - Lifecycle

    public func initialize() async throws {
        if let shutdownTask {
            await shutdownTask.value
        }

        try Task.checkCancellation()

        if isReady {
            return
        }

        if let initializationTask {
            try await initializationTask.value
            return
        }

        let attemptID = UUID()
        let initializationLifecycleID = lifecycleID
        // Hold queue additions until this attempt has restored the saved queue.
        if queueAdditionsAwaitingRestore == nil {
            queueAdditionsAwaitingRestore = []
        }
        let task = Task { @MainActor [weak self] in
            guard let self else { throw CancellationError() }
            try await performInitialization(lifecycleID: initializationLifecycleID)
        }
        initializationTask = task
        initializationAttemptID = attemptID

        defer {
            if initializationAttemptID == attemptID {
                initializationTask = nil
                initializationAttemptID = nil
                applyQueueAdditionsAwaitingRestore()
            }
        }

        try await task.value
    }

    /// Applies the queue additions held while the saved queue was restored
    /// (or could not be), in the order they arrived.
    private func applyQueueAdditionsAwaitingRestore() {
        guard let additions = queueAdditionsAwaitingRestore else { return }
        queueAdditionsAwaitingRestore = nil
        additions.forEach { $0() }
    }

    private func performInitialization(lifecycleID initializationLifecycleID: UUID) async throws {
        try ensureInitializationIsCurrent(initializationLifecycleID)

        guard !isInitialized else {
            logger.warning("AudioEngineFacade already initialised")
            isReady = true
            return
        }

        logger.info("Initialising AudioEngineFacade…")

        do {
            let persistedEqualizerConfiguration = await playbackSettingsStore.equalizerConfiguration()
            try ensureInitializationIsCurrent(initializationLifecycleID)
            equalizerConfiguration = persistedEqualizerConfiguration
            equalizerApplicationResult = await engineManager.updateEqualizerConfiguration(
                persistedEqualizerConfiguration
            )
            try ensureInitializationIsCurrent(initializationLifecycleID)

            let mergedConfiguration = await playbackSettingsStore.configuration(merging: engineManager.configuration)
            try ensureInitializationIsCurrent(initializationLifecycleID)
            await engineManager.updateConfiguration(mergedConfiguration)
            try ensureInitializationIsCurrent(initializationLifecycleID)

            try await sessionManager.configureAudioSession()
            try ensureInitializationIsCurrent(initializationLifecycleID)
            try await setupServiceIntegrations(lifecycleID: initializationLifecycleID)
            if isRuntimeMonitoringEnabled {
                await monitor.startMonitoring(updateInterval: 2.0)
                try ensureInitializationIsCurrent(initializationLifecycleID)
            } else {
                logger.info("Runtime audio monitoring is disabled")
            }
            await sessionManager.enableRemoteCommands()
            try ensureInitializationIsCurrent(initializationLifecycleID)

            if queueManager.queueState.isEmpty, await queueManager.restoreState() {
                logger.info("Restored persisted queue state")
                if let restoredTrack = queueManager.currentTrack {
                    // Restore the last track as the launch playback surface. It
                    // remains paused until the user resumes playback.
                    uiStateStore.restorePersistedTrack(
                        PlayableTrackSnapshot(audioTrack: restoredTrack).makeDisplayTrack()
                    )
                    restoredTrackAtLaunch = true

                    // Capture saved playback position for resume on first play
                    let savedPosition = queueManager.queueState.lastPlaybackPosition
                    if savedPosition > 0 {
                        pendingRestoredPosition = PendingRestoredPosition(
                            trackID: restoredTrack.id,
                            position: savedPosition
                        )
                        logger.info("Restored playback position: \(savedPosition, privacy: .public)s")
                    }
                }
            }
            applyQueueAdditionsAwaitingRestore()

            isInitialized = true
            isReady = true
            logger.info("AudioEngineFacade initialisation complete")
        } catch {
            if Task.isCancelled || initializationLifecycleID != lifecycleID {
                logger.info("AudioEngineFacade initialisation cancelled")
                throw CancellationError()
            }

            logger.error("AudioEngineFacade initialisation failed: \(error.localizedDescription, privacy: .private)")
            isReady = false
            throw AudioError.engineInitializationFailed(reason: error.localizedDescription)
        }
    }

    private func ensureReadyForPlayback() async throws {
        if !isReady {
            try await initialize()
        }

        guard isReady else {
            throw AudioError.engineInitializationFailed(reason: "Engine not ready")
        }
    }

    public func reportPlaybackControlError(_ error: Error) {
        guard !(error is CancellationError) else { return }

        let message = playbackErrorDescription(for: error)
        logger.error("Playback control failed: \(message, privacy: .private)")

        guard playbackError?.message != message else { return }

        playbackError = PlaybackErrorPresentation(id: UUID(), message: message)
        announcePlaybackControlError(message)
    }

    public func dismissPlaybackControlError(id: UUID) {
        guard playbackError?.id == id else { return }
        playbackError = nil
    }

    /// A later start that succeeded makes an earlier failure stale.
    private func clearPlaybackErrorAfterSuccessfulStart() {
        guard playbackError != nil else { return }
        playbackError = nil
    }

    private func playbackErrorDescription(for error: Error) -> String {
        if let localizedError = error as? LocalizedError,
           let description = localizedError.errorDescription,
           !description.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            return description
        }

        let description = error.localizedDescription.trimmingCharacters(in: .whitespacesAndNewlines)
        if !description.isEmpty {
            return description
        }

        return "Playback failed. Please try again."
    }

    private func announcePlaybackControlError(_ message: String) {
        var announcement = AttributedString("Playback error: \(message)")
        announcement.accessibilitySpeechAnnouncementPriority = .high
        AccessibilityNotification.Announcement(announcement).post()
    }

    public func shutdown() async {
        if let shutdownTask {
            await shutdownTask.value
            return
        }

        let task = Task { @MainActor [weak self] in
            guard let self else { return }
            await performShutdown()
        }
        shutdownTask = task
        await task.value
    }

    private func performShutdown() async {
        logger.info("Shutting down AudioEngineFacade…")

        lifecycleID = UUID()
        isReady = false
        sleepTimerManager.cancel(restoreVolume: false)

        let pendingInitializationTask = initializationTask
        let pendingInitializationAttemptID = initializationAttemptID
        pendingInitializationTask?.cancel()
        if let pendingInitializationTask {
            _ = await pendingInitializationTask.result
        }
        if initializationAttemptID == pendingInitializationAttemptID {
            initializationTask = nil
            initializationAttemptID = nil
        }

        await cancelPlaybackRequestAndWait()
        let pendingPreparedTransitionRefresh = preparedTransitionRefreshTask
        preparedTransitionRefreshTask = nil
        pendingPreparedTransitionRefresh?.cancel()
        await pendingPreparedTransitionRefresh?.value
        diagnosticsRefreshTask?.cancel()
        diagnosticsRefreshTask = nil
        progressTimer.stop()
        await monitor.stopMonitoring()
        await sessionService?.endSession(
            wasSkipped: false,
            wasCompleted: false
        )
        await playbackController.stop()
        await engineManager.cleanupCurrentEngine()
        await playbackController.releaseOutputNegotiation()
        do {
            try await sessionManager.deactivateAudioSession()
        } catch {
            logger.error(
                "Failed to deactivate audio session during shutdown: \(error.localizedDescription, privacy: .private)"
            )
        }

        preferenceObserver?.invalidate()
        preferenceObserver = nil
        // Remove all MPRemoteCommandCenter targets while the facade still owns
        // the delegate; no late command can reach a torn-down coordinator.
        await sessionManager.disableRemoteCommands()
        sessionManager.delegate = nil
        cancellables.removeAll()
        isInitialized = false
        restoredTrackAtLaunch = false
        pendingRestoredPosition = nil
        playbackError = nil
        shutdownTask = nil

        logger.info("AudioEngineFacade shutdown complete")
    }

    // MARK: - Playback Control

    public func play(track: Track) async throws {
        try await play(track: track, startingAt: nil)
    }

    func play(track: Track, startingAt position: TimeInterval?) async throws {
        assertMainThread()
        restoredTrackAtLaunch = false
        try await performLatestPlaybackRequest {
            try await self.startSelectedTrack(track, position: position, commitQueue: nil)
        }
    }

    /// Starts a collection (album, playlist, search results, mix) at
    /// `startIndex`, in collection order or shuffled with the chosen track
    /// first. The queue and shuffle mode are replaced only after the chosen
    /// track has started, so a failed start leaves the previous queue matching
    /// the audio that is still playing.
    public func playCollection(_ tracks: [Track], startIndex: Int, shuffled: Bool) async throws {
        assertMainThread()
        guard tracks.indices.contains(startIndex) else {
            throw AudioError.playbackFailed(reason: "The selected track is not in the collection")
        }
        restoredTrackAtLaunch = false
        try await performLatestPlaybackRequest {
            try await self.startSelectedTrack(tracks[startIndex]) {
                self.queueCoordinator.setShuffleMode(shuffled ? .random : .off)
                self.queueCoordinator.replaceQueue(with: tracks, startIndex: startIndex)
            }
        }
    }

    /// Plays `track`, then commits it to the queue. `commitQueue` runs only
    /// after playback owns the track, before the selection is committed.
    private func startSelectedTrack(
        _ track: Track,
        position: TimeInterval? = nil,
        commitQueue: (@MainActor () -> Void)?
    ) async throws {
        try await ensureReadyForPlayback()
        try Task.checkCancellation()
        logger.info("Starting selected-track playback")
        let snapshot = PlayableTrackSnapshot(track: track)
        let restoredPosition = pendingRestoredPosition(for: snapshot.id) ?? position

        let appliedRestoredPosition: TimeInterval?
        do {
            appliedRestoredPosition = try await playbackController.play(
                snapshot: snapshot,
                queueEntry: nil,
                initialPosition: restoredPosition
            )
        } catch {
            reconcileSessionAfterFailedStart()
            throw error
        }

        // Playback owns the track now: commit it to the queue and start its
        // session even if a pause or newer request cancelled this one; that
        // command then applies to the committed track.
        commitQueue?()
        let wasAlreadyInQueue = queueManager.tracks.contains { $0.id == snapshot.id }
        guard queueManager.setCurrentTrack(snapshot.audioTrack) else {
            await playbackController.stop()
            throw AudioError.playbackFailed(reason: "Unable to commit selected track to queue")
        }
        queueCoordinator.markTrackPlayable(snapshot.id)
        if restoredPosition != nil {
            pendingRestoredPosition = nil
        }
        if !wasAlreadyInQueue || commitQueue != nil {
            await playbackController.prepareUpcomingTrackForCurrentPlayback()
        }

        if let engine = engineManager.currentEngine {
            let duration = await engine.duration
            await sessionService?.startSession(trackId: track.id, duration: duration)
            if appliedRestoredPosition != nil {
                sessionService?.recordSeek()
            }
        }
        clearPlaybackErrorAfterSuccessfulStart()
    }

    public func resume() async throws {
        try await resume(afterInterruption: false)
    }

    func resume(afterInterruption: Bool) async throws {
        assertMainThread()
        restoredTrackAtLaunch = false
        try await performLatestPlaybackRequest(interruptionResume: afterInterruption) {
            try await self.ensureReadyForPlayback()
            try Task.checkCancellation()

            // Idle/stopped (launch restore, end of queue), error (a failed
            // start stopped or unloaded the engine), or a discarded engine
            // (failed media-services recovery): nothing resumable is loaded,
            // so reload the current track. A state that still carries a
            // position (error, or paused after a failed recovery) resumes there.
            let state = self.stateManager.currentState
            if state.isIdle || state.isError || self.engineManager.currentEngine == nil {
                try await self.reloadCurrentTrack(resumingAt: state.currentTime)
                return
            }

            try await self.playbackController.resume()
            self.sessionService?.resumeSession()
            self.clearPlaybackErrorAfterSuccessfulStart()
        }
    }

    /// Loads the displayed track (or, after an explicit stop, the queue's
    /// current item) into the engine and starts it. A pending launch position
    /// for the same track wins over `fallbackPosition`.
    private func reloadCurrentTrack(resumingAt fallbackPosition: TimeInterval?) async throws {
        let track: Track
        if let displayedTrack = uiStateStore.currentTrack {
            track = displayedTrack
        } else if let queuedTrack = queueManager.currentTrack {
            track = PlayableTrackSnapshot(audioTrack: queuedTrack).makeDisplayTrack()
        } else {
            throw AudioError.queueEmpty
        }

        logger.info("Loading the current track before starting playback")
        let restoredPosition = pendingRestoredPosition(for: track.id)
        let queueEntry = queueManager.currentTrack.flatMap { $0.id == track.id ? $0 : nil }
        let appliedPosition: TimeInterval?
        do {
            appliedPosition = try await playbackController.play(
                track: track,
                queueEntry: queueEntry,
                initialPosition: restoredPosition ?? fallbackPosition
            )
        } catch {
            reconcileSessionAfterFailedStart()
            throw error
        }
        // The reloaded track owns playback; finish its bookkeeping.
        if restoredPosition != nil {
            pendingRestoredPosition = nil
        }
        queueCoordinator.markTrackPlayable(track.id)
        try await startOrContinueSession(for: track.id, appliedRestoredPosition: appliedPosition)
        queueManager.commitRestoredFallbackIfNeeded()
        clearPlaybackErrorAfterSuccessfulStart()
    }

    public func pause() async {
        await pause(forInterruption: false)
    }

    func pause(forInterruption: Bool) async {
        assertMainThread()
        if !forInterruption { stateCoordinator.requireUserStart() }
        guard isReady else { return }
        let generation = userStartGeneration
        await settlePlaybackRequestBeforeTransportCommand(through: generation)
        guard generation == userStartGeneration else { return }

        // After a stop or a failed start nothing is loaded; saving the
        // engine's zero position would overwrite the resumable one.
        guard stateManager.currentState.isActive else {
            sessionService?.pauseSession()
            return
        }

        // Silence first: the queue save validates and encodes the whole
        // queue, which must not delay the pause.
        sessionService?.pauseSession()
        await playbackController.pause()

        // Persist the position the pause settled on.
        if let engine = engineManager.currentEngine {
            let position = await engine.currentTime
            await queueManager.saveState(playbackPosition: position)
        }
    }

    public func stop() async {
        assertMainThread()
        stateCoordinator.requireUserStart()
        let generation = userStartGeneration
        await cancelPlaybackRequestAndWait()
        guard generation == userStartGeneration else { return }
        pendingRestoredPosition = nil

        await sessionService?.endSession(
            wasSkipped: false,
            wasCompleted: false
        )

        guard generation == userStartGeneration else { return }
        await playbackController.stop()
        guard generation == userStartGeneration else { return }

        // Persist after the audio has stopped; an explicit stop resumes from
        // the start.
        await queueManager.saveState(playbackPosition: 0)
        guard generation == userStartGeneration else { return }
        await playbackController.releaseOutputNegotiation()
        guard generation == userStartGeneration else { return }

        do {
            try await sessionManager.deactivateAudioSession()
        } catch {
            logger.error(
                "Failed to deactivate audio session after explicit stop: \(error.localizedDescription, privacy: .private)"
            )
        }
    }

    /// Remote Stop (an accessory or head unit): ends playback and releases
    /// audio focus like `stop()`, but keeps the track on screen and its
    /// position, so the next Play resumes where it stopped instead of
    /// clearing the surface and starting over.
    public func stopFromRemoteCommand() async {
        assertMainThread()
        stateCoordinator.requireUserStart()
        let generation = userStartGeneration
        await settlePlaybackRequestBeforeTransportCommand(through: generation)
        guard generation == userStartGeneration else { return }
        guard let track = uiStateStore.currentTrack else {
            await stop()
            return
        }

        // A launch-restored surface was never loaded; its position is the
        // pending restored one.
        let restoredPosition = pendingRestoredPosition.flatMap { $0.trackID == track.id ? $0.position : nil }
        let elapsed = await currentElapsedTime()
        guard generation == userStartGeneration else { return }
        let position = stateManager.currentState.isActive ? elapsed : (restoredPosition ?? elapsed)

        await sessionService?.endSession(wasSkipped: false, wasCompleted: false)
        guard generation == userStartGeneration else { return }
        await playbackController.stopKeepingSurface(at: position)
        guard generation == userStartGeneration else { return }
        if position > 0, position.isFinite {
            pendingRestoredPosition = PendingRestoredPosition(trackID: track.id, position: position)
        }
        await queueManager.saveState(playbackPosition: position)
        guard generation == userStartGeneration else { return }
        await playbackController.releaseOutputNegotiation()
        guard generation == userStartGeneration else { return }
        do {
            try await sessionManager.deactivateAudioSession()
        } catch {
            logger.error(
                "Failed to deactivate audio session after remote stop: \(error.localizedDescription, privacy: .private)"
            )
        }
    }

    /// Completes queue persistence before the app is suspended without changing playback state.
    /// The caller is the scene-phase task, which a quick return to the
    /// foreground cancels; the save runs in its own task so that cancellation
    /// cannot drop the last resume position.
    public func persistQueueStateForSuspension() async {
        assertMainThread()
        let save = Task { @MainActor [weak self] in
            guard let self else { return }
            // After a stop or a failed start nothing is loaded; the engine's
            // zero position would overwrite the resumable one.
            if self.stateManager.currentState.isActive, let engine = self.engineManager.currentEngine {
                let position = await engine.currentTime
                await self.queueManager.saveState(playbackPosition: position)
            } else {
                await self.queueManager.flushPendingPersistence()
            }
        }
        await save.value
    }

    public func seek(to time: TimeInterval) async throws {
        try await seek(to: time, expectedEntryID: nil, expectedTrackID: nil)
    }

    /// Seeks only while `expectedEntryID` is still the current queue entry
    /// and `expectedTrackID` is still the displayed track. The settle step can
    /// wait out a natural advance, and the seek would then land on the track
    /// that advance started instead of the one the caller scrubbed. The entry
    /// tells that advance apart when the same song is queued twice in a row;
    /// the displayed track changes before the queue commits its new entry, so
    /// it covers the window in between.
    public func seek(to time: TimeInterval, expectedEntryID: UUID?, expectedTrackID: UUID?) async throws {
        assertMainThread()
        let generation = userStartGeneration
        try await ensureReadyForPlayback()
        await settlePlaybackRequestBeforeTransportCommand(through: generation)
        guard generation == userStartGeneration else { return }
        if let expectedEntryID, queueManager.currentTrack?.entryID != expectedEntryID { return }
        if let expectedTrackID, uiStateStore.currentTrack?.id != expectedTrackID { return }
        stateCoordinator.cancelInterruptionResume()
        sessionService?.recordSeek()
        try await playbackController.seek(to: time)
    }

    public func setVolume(_ volume: Float) async {
        assertMainThread()
        guard isReady else { return }
        await playbackController.setVolume(volume)
        // Application volume below unity changes the eligibility verdict.
        scheduleDiagnosticsRefresh()
    }

    /// Wire the library's loudness analyses into playback once the store
    /// exists. Untagged tracks then normalize to the transition target and
    /// smart transitions can plan overlaps.
    public func setLoudnessProfileProvider(_ provider: any LoudnessProfileProviding) {
        playbackController.setLoudnessProfileProvider(provider)
    }

    /// An engine could not restart after a route or configuration change and
    /// stopped rendering, while transport still showed playing. Move transport
    /// to a resumable error state and tell the listener; Play reloads the
    /// track at its position.
    func handleEngineConfigurationRecoveryFailure() async {
        // A command in flight (a Play while paused, a resume) finishes first,
        // uncancelled: if it restarted the engine the failure is overcome, and
        // if it failed it reports its own error. Cancelling it would lose the
        // tap without a word.
        await waitForPlaybackRequestsInFlight()
        guard await playbackController.handleEngineConfigurationRecoveryFailure() else { return }
        sessionService?.pauseSession()
        reportPlaybackControlError(
            AudioError.playbackFailed(
                reason: String(localized: "The audio output changed and playback stopped. Press Play to resume.")
            )
        )
    }

    /// Narrow route-recovery forwarding seam for StateCoordinator. Keep the
    /// controller private while allowing the coordinator to re-negotiate the
    /// active output request on a MainActor-owned facade.
    func renegotiateOutputForRoute() async {
        await playbackController.renegotiateOutput()
    }

    /// Starts the sleep timer. It runs without a loaded engine too (a
    /// launch-restored, paused track): an engine created later starts at
    /// unity volume, which is then the fade's reference.
    @discardableResult
    public func startSleepTimer(seconds: Int, fadeOutDuration: Int) async -> Bool {
        assertMainThread()
        let currentVolume: Float = if let engine = engineManager.currentEngine {
            await engine.volume
        } else {
            1
        }
        sleepTimerManager.fadeOutDuration = min(max(0, fadeOutDuration), max(1, seconds))
        sleepTimerManager.start(seconds: seconds, currentVolume: currentVolume)
        return true
    }

    public func setCurrentEngine(_ engine: AudioEngineService, type: AudioEngineType? = nil, format: AudioFormat? = nil) {
        engineManager.overrideCurrentEngine(engine, type: type, format: format)
    }

    public func playNext() async throws {
        assertMainThread()
        clearLaunchRestoration()
        try await performLatestPlaybackRequest {
            try await self.ensureReadyForPlayback()
            try Task.checkCancellation()
            let didStartTrack = try await self.navigateQueue {
                try await self.queueCoordinator.playNext()
            }
            if !didStartTrack {
                // End of queue: the skipped track stopped without a successor.
                // This is the end of playback, so release audio focus as
                // natural completion does.
                await self.sessionService?.endSession(
                    wasSkipped: true,
                    wasCompleted: false
                )
                // A command that superseded this one while the session was
                // recorded owns the audio session now; releasing it would
                // deactivate what that command is starting.
                try Task.checkCancellation()
                await self.queueManager.saveState(playbackPosition: 0)
                await self.releaseAudioSessionAfterPlaybackEnded()
            }
        }
    }

    /// Moves to the previous queue item, or restarts the current track when
    /// more than `previousTrackRestartThreshold` has played or no playable
    /// previous item exists. Remote commands and UI share this path.
    public func playPrevious() async throws {
        assertMainThread()
        // A restored launch surface is idle, so its elapsed time lives only in
        // the pending restored position; read it before the command clears it.
        let restoredElapsed = pendingRestoredPosition.flatMap {
            $0.trackID == uiStateStore.currentTrack?.id ? $0.position : nil
        }
        clearLaunchRestoration()
        try await performLatestPlaybackRequest {
            try await self.ensureReadyForPlayback()
            try Task.checkCancellation()
            let elapsed = max(await self.currentElapsedTime(), restoredElapsed ?? 0)
            try Task.checkCancellation()
            guard elapsed <= Self.previousTrackRestartThreshold,
                  self.queueCoordinator.hasPlayablePrevious
            else {
                try await self.restartCurrentTrack()
                return
            }
            try await self.navigateQueue {
                try await self.queueCoordinator.playPrevious()
            }
        }
    }

    /// Runs a queue navigation and keeps listening sessions coherent: a
    /// started track gets a new session (which records the previous one as
    /// skipped), and a failed start stops accruing time if nothing is audible.
    @discardableResult
    private func navigateQueue(
        _ navigate: () async throws -> Bool
    ) async throws -> Bool {
        let didStartTrack: Bool
        do {
            didStartTrack = try await navigate()
        } catch {
            reconcileSessionAfterFailedStart()
            throw error
        }
        // A started track is committed; its session starts even if this
        // request was cancelled meanwhile.
        if didStartTrack {
            await startSessionForCurrentQueueTrack()
            clearPlaybackErrorAfterSuccessfulStart()
        }
        return didStartTrack
    }

    /// Restarting is a seek inside the current listening session, not a
    /// skip. Without a loaded item (stopped, idle, or error) the track is
    /// reloaded from the start.
    private func restartCurrentTrack() async throws {
        let state = stateManager.currentState
        if state.isIdle || state.isError || engineManager.currentEngine == nil {
            guard uiStateStore.currentTrack != nil || queueManager.currentTrack != nil else {
                logger.info("No current track to restart")
                return
            }
            try await reloadCurrentTrack(resumingAt: nil)
            return
        }

        sessionService?.recordSeek()
        try await playbackController.seek(to: 0)
    }

    private func currentElapsedTime() async -> TimeInterval {
        let state = stateManager.currentState
        if state.canSeek, let engine = engineManager.currentEngine {
            return await engine.currentTime
        }
        return state.currentTime ?? 0
    }

    /// Any explicit transport command replaces the restored launch surface.
    private func clearLaunchRestoration() {
        pendingRestoredPosition = nil
        restoredTrackAtLaunch = false
    }

    // MARK: - A-B Loop

    /// Sets point A at the engine's position. The published time trails the
    /// engine by up to the progress debounce, so a point taken from it lands
    /// early.
    public func setLoopPointA() async {
        let time = await currentElapsedTime()
        abLoopState.pointA = time
        Log.logger(.playback).info("Set loop point A at \(time, privacy: .public)")
    }

    /// Sets point B at the engine's position and enables a valid loop. A B at
    /// or before A cannot loop, so the pending A is dropped with it and the
    /// control returns to its first step instead of waiting for another B.
    public func setLoopPointB() async {
        let time = await currentElapsedTime()
        abLoopState.pointB = time
        abLoopState.isEnabled = abLoopState.isValid
        let enabled = abLoopState.isEnabled
        if !enabled {
            abLoopState.clear()
        }
        Log.logger(.playback).info("Set loop point B at \(time, privacy: .public), enabled: \(enabled, privacy: .public)")
    }

    public func clearLoop() {
        abLoopState.clear()
        Log.logger(.playback).info("Cleared A-B loop")
    }

    // MARK: - Queue Operations

    public func enqueue(_ tracks: [Track]) {
        guard queueAdditionsAwaitingRestore == nil else {
            queueAdditionsAwaitingRestore?.append { [weak self] in self?.enqueue(tracks) }
            return
        }
        queueCoordinator.enqueue(tracks)
        presentQueuedSelectionIfSurfaceIsEmpty()
    }

    public func enqueueNext(_ track: Track) {
        guard queueAdditionsAwaitingRestore == nil else {
            queueAdditionsAwaitingRestore?.append { [weak self] in self?.enqueueNext(track) }
            return
        }
        queueCoordinator.enqueueNext(track)
        presentQueuedSelectionIfSurfaceIsEmpty()
    }

    /// Queueing with nothing selected selects the first entry; with nothing
    /// on the playback surface, show it there, paused, so Play starts it.
    /// This starts no audio.
    private func presentQueuedSelectionIfSurfaceIsEmpty() {
        guard uiStateStore.currentTrack == nil, let entry = queueManager.currentTrack else { return }
        uiStateStore.restorePersistedTrack(PlayableTrackSnapshot(audioTrack: entry).makeDisplayTrack())
    }

    public func replaceQueue(with tracks: [Track], startIndex: Int? = nil) {
        stateCoordinator.cancelInterruptionResume()
        queueCoordinator.replaceQueue(with: tracks, startIndex: startIndex)
    }

    /// Call after a track's library favorite flag changes. Queued entries
    /// keep the flag from when they were queued, and this brings every entry
    /// of the track in step, so returning to it shows the stored value.
    public func updateQueuedFavorite(_ isFavorite: Bool, forTrackID trackID: UUID) {
        queueManager.setFavorite(isFavorite, forTrackID: trackID)
    }

    public func moveQueueItem(fromOffsets source: IndexSet, toOffset destination: Int) {
        queueCoordinator.moveItem(fromOffsets: source, toOffset: destination)
    }

    public func removeQueueItems(at offsets: IndexSet) {
        queueCoordinator.removeItem(at: offsets)
    }

    /// Takes tracks the library just removed out of the queue and history.
    /// When the current track is one of them, a track that was playing moves
    /// to the next entry; otherwise playback stops and the surface shows the
    /// entry that followed it, paused, or nothing when none is left.
    public func removeLibraryTracks(_ trackIDs: Set<UUID>) async {
        assertMainThread()
        guard !trackIDs.isEmpty else { return }
        func removeEntriesLeavingCurrent() -> Bool {
            queueManager.removeEntries(forTrackIDs: trackIDs)
                || uiStateStore.currentTrack.map { trackIDs.contains($0.id) } == true
        }
        guard removeEntriesLeavingCurrent() else { return }

        if isPlaying, let next = queueManager.peekNextManually(), !trackIDs.contains(next.id) {
            do {
                try await playNext()
            } catch is CancellationError {
                // A pause or seek cancels only the advance, so the removal goes on.
                if Task.isCancelled { return }
            } catch {
                reportPlaybackControlError(error)
            }
            // A start that superseded the advance selects its track only once it
            // has loaded; until then the removed entry is still the current one.
            await waitForPlaybackRequestsInFlight()
            guard removeEntriesLeavingCurrent() else { return }
        }

        let removedEntryID = queueManager.currentTrack?.entryID
        await stop()
        // stop() suspends; a track started meanwhile owns the cursor and the
        // surface now, so only the removed tracks' other entries go.
        let stillOnRemovedTrack = queueManager.currentTrack?.entryID == removedEntryID
            && uiStateStore.currentTrack.map { trackIDs.contains($0.id) } != false
        guard stillOnRemovedTrack else {
            queueManager.removeEntries(forTrackIDs: trackIDs)
            return
        }
        let following = queueManager.peekNextManually().flatMap { trackIDs.contains($0.id) ? nil : $0 }
        if let following {
            queueManager.setCurrentTrack(following)
        } else {
            queueManager.setCurrentIndex(nil)
        }
        queueManager.removeEntries(forTrackIDs: trackIDs)
        setCurrentTrack(nil)
        presentQueuedSelectionIfSurfaceIsEmpty()
    }

    /// Starts a queued item. Runs as the latest playback request, so a row
    /// tap during an in-flight skip supersedes it instead of racing it on the
    /// same engine.
    public func jumpToTrack(_ track: AudioTrack) async throws {
        assertMainThread()
        clearLaunchRestoration()
        try await performLatestPlaybackRequest {
            try await self.ensureReadyForPlayback()
            try Task.checkCancellation()
            try await self.navigateQueue {
                try await self.queueCoordinator.jumpToTrack(track)
                return true
            }
        }
    }

    public func setShuffleMode(_ mode: QueueShuffleMode) {
        queueCoordinator.setShuffleMode(mode)
    }

    public func setRepeatMode(_ mode: QueueRepeatMode) {
        queueCoordinator.setRepeatMode(mode)
    }

    // MARK: - Diagnostics & Monitoring

    public func validatePlaybackSetup() async -> BitPerfectValidationResult? {
        guard let track = uiStateStore.currentTrack else { return nil }
        do {
            let info = try await formatDetectionManager.detectFormat(at: track.url)
            return await validator.validateBitPerfectPlayback(
                sourceFormat: info,
                outputDevice: nil,
                context: await engineManager.bitPerfectEligibilityContext(
                    negotiation: playbackController.lastOutputNegotiation
                )
            )
        } catch {
            logger.error("Validation failed: \(error.localizedDescription, privacy: .private)")
            return nil
        }
    }

    public func getCurrentMetrics() async -> AudioMetrics {
        await monitor.getCurrentMetrics()
    }

    /// Measure and publish `track`'s diagnostics. Only the current track's
    /// latest measurement publishes: a snapshot finished after another track
    /// started, or overtaken by a newer measurement, is dropped.
    public func refreshDiagnostics(for track: Track, formatInfo: AudioFileInfo? = nil) async {
        diagnosticsMeasurementGeneration &+= 1
        let generation = diagnosticsMeasurementGeneration
        let status = await measureDiagnostics(for: track, formatInfo: formatInfo)
        guard generation == diagnosticsMeasurementGeneration,
              uiStateStore.currentTrack?.id == track.id
        else { return }
        uiStateStore.diagnosticsStatus = status
        diagnosticsStatus = status
    }

    /// Re-measure the current track's signal path once a burst of changes to
    /// what the eligibility verdict depends on (EQ, rate, gain, volume,
    /// crossfade, route) has settled, so the badge does not keep the verdict
    /// from track start.
    func scheduleDiagnosticsRefresh() {
        diagnosticsRefreshTask?.cancel()
        let sleeper = diagnosticsRefreshSleeper
        diagnosticsRefreshTask = Task { @MainActor [weak self] in
            do {
                try await sleeper(Self.diagnosticsRefreshDebounce)
            } catch {
                return
            }
            guard !Task.isCancelled, let self else { return }
            await self.refreshCurrentSignalPath()
        }
    }

    /// Waits for a scheduled re-measurement; a deterministic test seam.
    func settleDiagnosticsRefresh() async {
        await diagnosticsRefreshTask?.value
    }

    /// Re-measure the current track's signal path, for example when the
    /// signal path opens, so measured values such as the output over count
    /// are current rather than as of track start. Publishes only a complete
    /// signal path for a track that already has one and is still current
    /// when the measurement finishes; otherwise the published state stands.
    public func refreshCurrentSignalPath() async {
        guard let track = uiStateStore.currentTrack,
              uiStateStore.diagnosticsStatus.signalPath != nil,
              uiStateStore.diagnosticsStatus.track?.id == track.id
        else { return }
        diagnosticsMeasurementGeneration &+= 1
        let generation = diagnosticsMeasurementGeneration
        let status = await measureDiagnostics(for: track, formatInfo: nil)
        guard generation == diagnosticsMeasurementGeneration,
              status.signalPath != nil,
              uiStateStore.currentTrack?.id == track.id
        else { return }
        uiStateStore.diagnosticsStatus = status
        diagnosticsStatus = status
    }

    private func measureDiagnostics(for track: Track, formatInfo: AudioFileInfo?) async -> DiagnosticsStatus {
        do {
            let info: AudioFileInfo = if let formatInfo {
                formatInfo
            } else {
                try await formatDetectionManager.detectFormat(at: track.url)
            }
            let eligibilityContext = await engineManager.bitPerfectEligibilityContext(
                negotiation: playbackController.lastOutputNegotiation
            )
            let validation = await validator.validateBitPerfectPlayback(
                sourceFormat: info,
                outputDevice: nil,
                context: eligibilityContext
            )

            let devices = await validator.getAvailableDevicesWithCapabilities()
            let defaultDevice = devices.first(where: { $0.device.isDefault }) ?? devices.first
            var dacInfo: DACCompatibilityInfo?
            if let id = defaultDevice?.device.id {
                dacInfo = await validator.getDACCompatibility(for: id)
            }

            let metrics = await monitor.getCurrentMetrics()
            let updatedAt = Date()
            return DiagnosticsStatus(
                track: trackSummary(for: track),
                validationResult: validation,
                device: defaultDevice?.device,
                dacInfo: dacInfo,
                metrics: metrics,
                signalPath: SignalPathSnapshot(
                    sourceFormat: info,
                    context: eligibilityContext,
                    validationResult: validation,
                    device: defaultDevice?.device,
                    trackID: track.id,
                    updatedAt: updatedAt
                ),
                updatedAt: updatedAt,
            )
        } catch {
            let metrics = await monitor.getCurrentMetrics()
            logger.warning("Diagnostics refresh failed: \(error.localizedDescription, privacy: .private)")
            return DiagnosticsStatus(
                track: trackSummary(for: track),
                validationResult: nil,
                device: nil,
                dacInfo: nil,
                metrics: metrics,
                updatedAt: Date(),
            )
        }
    }

    // MARK: - UI Bridging

    public func setCurrentTrack(_ track: Track?) {
        if let pendingRestoredPosition, track?.id != pendingRestoredPosition.trackID {
            self.pendingRestoredPosition = nil
        }

        // Clear A-B loop on track change
        if track?.id != uiStateStore.currentTrack?.id {
            abLoopState.clear()
        }

        uiStateStore.setCurrentTrack(track)
        if track == nil {
            uiStateStore.diagnosticsStatus = .empty
        }
    }

    /// Restores a library track as the paused launch surface when queue
    /// persistence cannot provide a usable current item.
    @discardableResult
    public func restoreLaunchTrack(_ track: Track) -> Bool {
        guard queueManager.currentTrack == nil,
              let resolvedURL = ManagedMediaURLResolver.resolveAvailableURL(track.url)
        else {
            return false
        }

        var snapshot = PlayableTrackSnapshot(track: track)
        snapshot = PlayableTrackSnapshot(
            id: snapshot.id,
            resolvedURL: resolvedURL,
            replayGainTrack: snapshot.replayGainTrack,
            replayGainAlbum: snapshot.replayGainAlbum,
            isAvailable: snapshot.isAvailable,
            isFavorite: snapshot.isFavorite,
            title: snapshot.title,
            artist: snapshot.artist,
            album: snapshot.album,
            audioFormat: snapshot.audioFormat,
            duration: snapshot.duration,
            sampleRate: snapshot.sampleRate,
            bitDepth: snapshot.bitDepth,
            channels: snapshot.channels,
            isLossless: snapshot.isLossless
        )

        guard queueManager.restoreFallbackTrack(snapshot.audioTrack) else { return false }

        // Keep the library model as the presentation source so extended
        // metadata (genre, bitrate, artwork, and user fields) is not lost
        // while the queue receives only the Sendable snapshot currency.
        track.url = resolvedURL
        uiStateStore.restorePersistedTrack(track)
        restoredTrackAtLaunch = true
        return true
    }

    /// The saved position the displayed launch-restored track resumes from on
    /// the next play, or `nil` once it started or another track was chosen.
    /// Read-only, so Now Playing can show it instead of 0:00.
    public var pendingResumePosition: TimeInterval? {
        guard let pendingRestoredPosition,
              pendingRestoredPosition.trackID == currentTrack?.id,
              pendingRestoredPosition.position.isFinite,
              pendingRestoredPosition.position > 0
        else { return nil }
        return pendingRestoredPosition.position
    }

    // MARK: - Private Helpers

    private func pendingRestoredPosition(for trackID: UUID) -> TimeInterval? {
        guard let pendingRestoredPosition else { return nil }
        guard pendingRestoredPosition.trackID == trackID else {
            self.pendingRestoredPosition = nil
            return nil
        }
        guard pendingRestoredPosition.position.isFinite,
              pendingRestoredPosition.position > 0
        else {
            self.pendingRestoredPosition = nil
            return nil
        }

        logger.info(
            "Restoring selected track position: \(pendingRestoredPosition.position, privacy: .public)s"
        )
        return pendingRestoredPosition.position
    }

    private func setupStateBindings() {
        // PlaybackStateManager is MainActor-isolated, so forwarding directly
        // keeps pause/resume/seek/error transitions observable during run-loop
        // tracking instead of waiting for a deferred RunLoop hop.
        stateManager.statePublisher
            .sink { [weak self] change in
                self?.progressStore.update(change.nextState)
                if let id = self?.uiStateStore.currentTrack?.id,
                   change.nextState.isPlaying || change.nextState.isPaused,
                   change.from.duration != nil || change.from.currentTime != nil,
                   let position = change.nextState.currentTime {
                    self?.sessionService?.recordPosition(position, for: id)
                }
                guard !change.isContinuousProgressUpdate else { return }
                self?.objectWillChange.send()
            }
            .store(in: &cancellables)

        lastObservedTrackID = uiStateStore.currentTrack?.id
        uiStateStore.$currentTrack
            .sink { [weak self] track in
                guard let self else { return }
                // Every path that changes the audible track (navigation,
                // auto-advance, crossfade, selection, stop) publishes here, so
                // an A-B loop can never carry over to another track.
                if track?.id != self.lastObservedTrackID {
                    self.lastObservedTrackID = track?.id
                    self.clearLoopAfterTrackChange()
                }
                guard self.currentTrack !== track else { return }
                self.currentTrack = track
            }
            .store(in: &cancellables)

        $abLoopState
            .map(\.isEnabled)
            .removeDuplicates()
            .sink { [weak self] isEnabled in
                guard let self else { return }
                self.playbackController.setLoopMonitoringActive(isEnabled)
                // Loop seeks drop the armed gapless successor; re-arm it once
                // the loop no longer holds playback inside the track.
                if !isEnabled {
                    self.schedulePreparedTransitionRefresh()
                }
            }
            .store(in: &cancellables)

        playbackController.setApplicationActive(UIApplication.shared.applicationState == .active)
        applicationNotificationCenter
            .publisher(for: UIApplication.didBecomeActiveNotification)
            .sink { [weak self] _ in
                self?.playbackController.setApplicationActive(true)
            }
            .store(in: &cancellables)
        applicationNotificationCenter
            .publisher(for: UIApplication.willResignActiveNotification)
            .sink { [weak self] _ in
                self?.playbackController.setApplicationActive(false)
            }
            .store(in: &cancellables)

        uiStateStore.$showMiniPlayer
            .sink { [weak self] visible in
                guard let self, self.showMiniPlayer != visible else { return }
                self.showMiniPlayer = visible
            }
            .store(in: &cancellables)

        uiStateStore.$diagnosticsStatus
            .sink { [weak self] status in
                guard let self, self.diagnosticsStatus != status else { return }
                self.diagnosticsStatus = status
            }
            .store(in: &cancellables)

        lastObservedQueueState = queueManager.queueState
        queueManager.queueStatePublisher
            .sink { [weak self] state in
                guard let self else { return }
                self.objectWillChange.send()
                let previousState = self.lastObservedQueueState
                self.lastObservedQueueState = state
                let movedIntoPreviouslyPreparedTrack = state.currentTrack?.id == previousState?.nextTrack?.id
                let nextTrackChanged = state.nextTrack?.id != previousState?.nextTrack?.id
                guard nextTrackChanged, !movedIntoPreviouslyPreparedTrack else { return }
                self.schedulePreparedTransitionRefresh()
            }
            .store(in: &cancellables)
    }

    private func clearLoopAfterTrackChange() {
        guard abLoopState != ABLoopState() else { return }
        abLoopState.clear()
        Log.logger(.playback).info("Cleared A-B loop after track change")
    }

    /// Reconciles gapless preparation after a queue mutation. Invalidation and
    /// re-preparation run in one MainActor pass against the queue as it is
    /// when the refresh runs, so a notification from an earlier mutation (for
    /// example a Previous or jump commit) cannot strand the successor that
    /// playback prepared afterwards.
    private func schedulePreparedTransitionRefresh() {
        let previousRefresh = preparedTransitionRefreshTask
        preparedTransitionRefreshTask = Task { @MainActor [weak self] in
            await previousRefresh?.value
            guard !Task.isCancelled, let self else { return }
            await self.playbackController.refreshPreparedTransition()
        }
    }

    /// Waits for queued gapless reconciliation; a deterministic test seam.
    func settlePreparedTransitionRefresh() async {
        await preparedTransitionRefreshTask?.value
    }

    /// Current progress cadence policy; exposed for verification only.
    var progressPollInterval: TimeInterval {
        playbackController.progressPollInterval
    }

    private func ensureInitializationIsCurrent(_ initializationLifecycleID: UUID) throws {
        try Task.checkCancellation()
        guard initializationLifecycleID == lifecycleID else {
            throw CancellationError()
        }
    }

    /// Runs `operation` as the newest playback request. A user command
    /// supersedes (cancels) the request in flight and awaits it first. A
    /// natural-completion advance (`naturalAdvance`) only awaits it, and
    /// cancelling the advance still cancels it.
    func performLatestPlaybackRequest(
        naturalAdvance: Bool = false,
        interruptionResume: Bool = false,
        _ operation: @escaping @MainActor () async throws -> Void
    ) async throws {
        if !interruptionResume && !naturalAdvance {
            userStartGeneration &+= 1
            stateCoordinator.userRequestedPlayback()
        }
        let supersededTask = playbackRequestTask
        if !naturalAdvance {
            supersededTask?.cancel()
        }

        let requestID = UUID()
        let task = Task { @MainActor in
            if let supersededTask {
                await withTaskCancellationHandler {
                    _ = await supersededTask.result
                } onCancel: {
                    supersededTask.cancel()
                }
            }
            try Task.checkCancellation()
            try await operation()
            try Task.checkCancellation()
        }
        playbackRequestTask = task
        playbackRequestID = requestID
        playbackRequestIsNaturalAdvance = naturalAdvance

        defer {
            if playbackRequestID == requestID {
                playbackRequestTask = nil
                playbackRequestID = nil
                playbackRequestIsNaturalAdvance = false
            }
        }

        do {
            try await withTaskCancellationHandler {
                try await task.value
            } onCancel: {
                task.cancel()
            }
        } catch is CancellationError {
            // A newer playback command owns the state machine now. Supersession
            // is an expected control-flow event, not a user-facing failure.
            guard playbackRequestID != requestID else {
                throw CancellationError()
            }
        }
    }

    private func cancelPlaybackRequestAndWait() async {
        stateCoordinator.cancelInterruptionResume()
        guard let task = playbackRequestTask else { return }
        let requestID = playbackRequestID
        task.cancel()
        _ = await task.result
        if playbackRequestID == requestID {
            playbackRequestTask = nil
            playbackRequestID = nil
            playbackRequestIsNaturalAdvance = false
        }
    }

    /// Clears the way for a pause, seek or remote Stop. A user request in
    /// flight is cancelled. A natural-completion advance is awaited instead:
    /// by then the engine may already render the successor (an armed gapless
    /// boundary) or have finished the track, so cancelling the advance would
    /// leave the display, queue and saved position on the finished track and
    /// replay it. The command then applies to the track the advance started.
    ///
    /// It repeats until nothing is in flight, so an advance installed while it
    /// waited on a cancelled user request (the track ended meanwhile) is
    /// waited for too.
    private func settlePlaybackRequestBeforeTransportCommand(through generation: UInt) async {
        while let task = playbackRequestTask {
            // A command waiting for a previous start must leave a later Play alone.
            guard generation == userStartGeneration else { return }
            let requestID = playbackRequestID
            if !playbackRequestIsNaturalAdvance {
                task.cancel()
            }
            _ = await task.result
            if playbackRequestID == requestID {
                playbackRequestTask = nil
                playbackRequestID = nil
                playbackRequestIsNaturalAdvance = false
            }
        }
    }

    /// Waits, without cancelling, until no playback request is in flight.
    private func waitForPlaybackRequestsInFlight() async {
        while let task = playbackRequestTask {
            let requestID = playbackRequestID
            _ = await task.result
            if playbackRequestID == requestID {
                playbackRequestTask = nil
                playbackRequestID = nil
                playbackRequestIsNaturalAdvance = false
            }
        }
    }

    private func setupServiceIntegrations(lifecycleID initializationLifecycleID: UUID) async throws {
        if cancellables.isEmpty {
            setupStateBindings()
        }

        if let engine = engineManager.currentEngine {
            await monitor.attachToEngine(engine)
            try ensureInitializationIsCurrent(initializationLifecycleID)
        }
        sessionManager.delegate = self
        setupPreferenceMonitoring()
    }

    private func setupPreferenceMonitoring() {
        // Use KVO on SPECIFIC key - does NOT fire for volume, shuffle, repeat, etc.
        preferenceObserver = UserDefaults.standard.observe(
            \.preferredAudioEngine,
            options: [.new, .old]
        ) { [weak self] _, change in
            // Skip if value unchanged (redundant notification)
            guard change.oldValue != change.newValue else { return }

            Task { @MainActor [weak self] in
                await self?.handlePreferenceChange()
            }
        }
    }

    private func handlePreferenceChange() async {
        let preferred = UserDefaults.standard.string(forKey: "preferredAudioEngine") ?? "AVAudioEngine"

        // De-dup: skip if we already handled this preference value
        guard preferred != lastHandledPreference else { return }
        lastHandledPreference = preferred

        let current = engineManager.currentEngineType?.rawValue ?? "None"

        // No change needed if preference matches current engine
        guard preferred != current else { return }

        logger.info("Audio engine preference changed from \(current, privacy: .public) to \(preferred, privacy: .private)")

        if stateManager.currentState.isIdle {
            // Idle: safe to invalidate immediately
            engineManager.invalidateCurrentEngine()
        } else {
            // PLAYING/PAUSED: defer to next track load via manager flag, and
            // drop the old engine's armed successor so the switch applies at
            // the next boundary.
            engineManager.setPendingEngineSwitch()
            await playbackController.refreshPreparedTransition()
        }
    }

    private func trackSummary(for track: Track) -> TrackSummary {
        TrackSummary(
            id: track.id,
            title: track.title,
            artist: track.artist,
            album: track.album,
            format: track.audioFormat,
        )
    }

    private func assertMainThread(
        file: StaticString = #file,
        line: UInt = #line,
        function: StaticString = #function,
    ) {
        #if DEBUG
            assert(Thread.isMainThread, "\(function) must run on main thread. Called from \(file):\(line)")
        #endif
    }
}

// MARK: - AudioSessionDelegate

extension AudioEngineFacade: AudioSessionDelegate {
    public func audioSessionDidInterrupt(_ interruption: AudioInterruptionType) async {
        await stateCoordinator.handleSessionInterruption(interruption)
    }

    public func audioSessionRouteDidChange(_ change: AudioRouteChange) async {
        await stateCoordinator.handleRouteChange(change)
    }

    public func audioSessionDidReceiveCommand(_ command: RemoteCommand) async {
        await stateCoordinator.handleRemoteCommand(command)
    }

    public func audioSessionMediaServicesWereReset() async {
        monitor.recordPlaybackHealthEvent(.mediaServicesResetDetected)

        // Stop polling the invalidated engine, and let no playback request
        // in flight publish over the recovery: cancel it and wait. A start
        // that had already committed finishes first and is then recovered.
        progressTimer.stop()
        await cancelPlaybackRequestAndWait()
        progressTimer.stop()

        let preservedPosition = stateManager.currentState.currentTime
            ?? queueManager.queueState.lastPlaybackPosition

        // AVFoundation guarantees that pre-reset engine objects are invalid.
        // Drop the reference before any fallible recovery work so later commands
        // can never resume the stale object.
        await engineManager.discardEngineAfterMediaServicesReset()

        guard isReady,
              let track = uiStateStore.currentTrack else {
            return
        }

        let preservedDuration = stateManager.currentState.duration ?? track.duration
        stateManager.forceUpdateState(
            .paused(currentTime: preservedPosition, duration: preservedDuration)
        )
        await queueManager.saveState(playbackPosition: preservedPosition)
        sessionService?.pauseSession()

        let queueEntry = queueManager.currentTrack

        do {
            let info = try await formatDetectionManager.detectFormat(at: track.url)
            let recoveredPosition = min(
                max(0, preservedPosition),
                max(0, info.duration)
            )
            try await playbackController.recoverAfterMediaServicesReset(
                track: track,
                queueEntry: queueEntry,
                info: info,
                preservedPosition: recoveredPosition
            )
            await queueManager.saveState(playbackPosition: recoveredPosition)
            monitor.recordPlaybackHealthEvent(
                .mediaServicesResetRecoverySucceeded,
                detail: "position=\(String(format: "%.3f", recoveredPosition))"
            )
            logger.notice("Recovered paused playback after media-services reset")
        } catch {
            stateManager.forceUpdateState(
                .paused(currentTime: preservedPosition, duration: preservedDuration)
            )
            // Error descriptions can embed file paths; record the stable type
            // name only so the health timeline stays privacy-safe.
            monitor.recordPlaybackHealthEvent(
                .mediaServicesResetRecoveryFailed,
                detail: "reason=\(String(describing: type(of: error)))"
            )
            logger.error(
                "Failed to rebuild playback after media-services reset: \(error.localizedDescription, privacy: .private)"
            )
            reportPlaybackControlError(error)
        }
    }
}

// MARK: - Supporting Types

public struct PlaybackErrorPresentation: Identifiable, Equatable, Sendable {
    public let id: UUID
    public let message: String
}

/// Forwards an adapter's configuration-recovery failure to the facade. The
/// factory that hands the handler to every adapter is built before the
/// facade can refer to itself.
@MainActor
private final class EngineRecoveryFailureRelay {
    weak var facade: AudioEngineFacade?

    func reportFailure() {
        guard let facade else { return }
        Task { @MainActor in
            await facade.handleEngineConfigurationRecoveryFailure()
        }
    }
}
