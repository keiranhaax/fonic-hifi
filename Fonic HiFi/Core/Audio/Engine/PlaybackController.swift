//
//  PlaybackController.swift
//  Fonic HiFi
//
//  Extracted playback operations from the facade for Phase 2C modularisation.
//

import Foundation
import MediaPlayer
import OSLog
import UIKit

public typealias PlaybackArtworkDataProvider = @MainActor @Sendable (UUID) async -> Data?

@MainActor
protocol PlaybackQueueHandling: AnyObject {
    func play(track: Track, queueEntry: AudioTrack?) async throws
    func crossfade(to audioTrack: AudioTrack, displayTrack: Track) async throws
    func crossfade(
        to audioTrack: AudioTrack, displayTrack: Track, commit: @MainActor () throws -> Void
    ) async throws
    func stop() async
    /// Ends playback because the queue has no further item, keeping the last
    /// track as a stopped, position-zero surface that play can restart.
    func finishQueuePlayback() async
    func prepareUpcomingTrackForCurrentPlayback() async
    /// Whether natural completion should start the configured crossfade
    /// rather than adopt what the engine has armed.
    var shouldCrossfadeAtCompletion: Bool { get }
}

/// Snapshot overloads keep queue orchestration on Sendable values. The
/// compatibility defaults are intentionally limited to the protocol boundary;
/// the concrete controller overrides them without creating a detached model.
@MainActor
extension PlaybackQueueHandling {
    func play(snapshot: PlayableTrackSnapshot, queueEntry: AudioTrack?) async throws {
        try await play(track: snapshot.makeDisplayTrack(), queueEntry: queueEntry)
    }

    func crossfade(
        to snapshot: PlayableTrackSnapshot, queueEntry: AudioTrack?,
        commit: @MainActor () throws -> Void = {}
    ) async throws {
        try await crossfade(
            to: queueEntry ?? snapshot.audioTrack,
            displayTrack: snapshot.makeDisplayTrack(),
            commit: commit
        )
    }

    func crossfade(
        to audioTrack: AudioTrack, displayTrack: Track, commit: @MainActor () throws -> Void
    ) async throws {
        try await crossfade(to: audioTrack, displayTrack: displayTrack)
        try commit()
    }

    func prepareUpcomingTrackForCurrentPlayback() async {}
}

@MainActor
final class PlaybackController {
    typealias DiagnosticsHandler = @MainActor (Track, AudioFileInfo?) async -> Void
    /// Receives the transport generation the completing track belonged to.
    typealias TrackCompletionHandler = @MainActor (_ completedTransport: UInt64) async -> Void
    typealias LoopCheckHandler = @MainActor (TimeInterval) -> TimeInterval?

    /// Foreground cadence keeps the visible progress and A-B loop boundary
    /// responsive.
    static let foregroundProgressPollInterval: TimeInterval = 0.1
    /// Cadence while the app is not active and no A-B loop needs a precise
    /// boundary. Now Playing extrapolates elapsed time from its rate, so a
    /// slower poll only reduces wakeups.
    static let backgroundProgressPollInterval: TimeInterval = 1.0

    /// The successor handed to the engine for a gapless transition, keyed by
    /// the track that owned playback when it was prepared.
    private struct PreparedSuccessor: Equatable {
        let ownerID: UUID
        let nextID: UUID
        /// The handover the engine was armed with.
        let transition: TransitionPlan
        /// The plan the successor's chain was armed with. Adoption keeps it
        /// only when re-planning would flip the limiter on the sounding chain.
        let gainStage: ResolvedGainStage
        /// Seconds the incoming chain starts before the boundary; 0 when gapless.
        let overlap: TimeInterval
        /// Whether the owner's chain rendered through its limiter: the engine
        /// aligned the incoming start to that chain's latency.
        let ownerLimiterEngaged: Bool
        /// The owner's engine duration and position, the clock and the rate
        /// when the successor was armed: the engine scheduled the incoming
        /// chain against them.
        let ownerDuration: TimeInterval
        let ownerPosition: TimeInterval
        let armedAt: Date
        let playbackRate: Double
        /// Whether the engine was asked to arm the handover. With Gapless off
        /// a boundary with no overlap is recorded unscheduled: the next track
        /// starts normally at completion, never through a crossfade.
        let scheduled: Bool
    }

    /// A plan with the inputs it was resolved from, so an EQ change can
    /// re-derive its headroom without re-resolving the request.
    private struct ResolvedGainStage: Equatable {
        let plan: GainStagePlan
        let truePeakDBTP: Float?
        let context: GainStagePolicy.Context

        /// The same request and true peak under another EQ or headroom
        /// state: only the headroom predicate can move.
        func rederivingHeadroom(equalizerEnabled: Bool, headroomEnabled: Bool) -> ResolvedGainStage {
            let context = GainStagePolicy.Context(
                positiveGainEnabled: context.positiveGainEnabled,
                engineSupportsBoost: context.engineSupportsBoost,
                channelCount: context.channelCount,
                headroomEnabled: headroomEnabled,
                equalizerEnabled: equalizerEnabled,
                playbackRate: context.playbackRate
            )
            return ResolvedGainStage(
                plan: GainStagePolicy.plan(requestedDB: plan.requestedDB, truePeakDBTP: truePeakDBTP, context: context),
                truePeakDBTP: truePeakDBTP,
                context: context
            )
        }
    }

    /// The gain stage resolved for the track instance owning transport.
    private struct ActiveGainStage: Equatable {
        let trackID: UUID
        let resolved: ResolvedGainStage

        var plan: GainStagePlan { resolved.plan }
    }

    /// Margin around an armed handover inside which re-arming could reach an
    /// incoming chain that is already audible.
    static let rearmSafetyMargin: TimeInterval = 1

    private let sessionManager: any AudioSessionService
    private let formatDetectionManager: any FormatDetectionService
    private let validator: any BitPerfectValidatorService
    private let stateManager: PlaybackStateManager
    private let queueManager: AudioQueueManager
    private let engineManager: AudioEngineManager
    private let progressTimer: ProgressTimerManager
    private let uiState: AudioUIState
    private let diagnosticsHandler: DiagnosticsHandler
    private let artworkDataProvider: PlaybackArtworkDataProvider?
    private let nowProvider: @Sendable () -> Date
    private let nowPlayingSyncInterval: TimeInterval
    private var lastNowPlayingSyncDate: Date?
    private var nowPlayingMetadataGeneration: UInt64 = 0
    private var nowPlayingArtworkCache: [UUID: MPMediaItemArtwork] = [:]
    /// Artwork cache keys ordered from least to most recently used.
    private var nowPlayingArtworkRecency: [UUID] = []
    private let maxNowPlayingArtworkCacheEntries: Int
    /// Output request negotiated for the track currently owning transport.
    /// Route changes re-negotiate it without re-detecting or replacing the
    /// track, and a stop clears it so focus/session teardown cannot renegotiate.
    private var activeOutputRequest: OutputRequest?
    /// The session state last verified for the track owning transport. Read
    /// by diagnostics snapshots; never a measurement of the engine graph.
    private(set) var lastOutputNegotiation: OutputNegotiationResult?
    private let negotiator: any OutputNegotiating
    /// On-device loudness analyses, wired once the library store exists.
    private var loudnessProfileProvider: (any LoudnessProfileProviding)?
    /// The analysis of the track owning transport, fetched when it starts so
    /// every later gain resolution for it (resume, settings change, recovery)
    /// sees the same value.
    private var activeLoudnessProfile: TrackLoudnessProfile?
    /// Channel count of the track owning transport, when its format was
    /// detected; the policy refuses boost above two channels.
    private var activeChannelCount: Int?
    /// Fixed once the track renders; only `reapplyPlaybackParameters()` and
    /// media-services recovery re-plan it.
    private var activeGainStage: ActiveGainStage?
    private var crossfadeGeneration: UUID?
    /// The transport the in-flight crossfade's target takes at commit; only
    /// a completion carrying it is held for the commit.
    private var crossfadeTargetTransport: UInt64?
    private var pendingCrossfadeCompletion = false
    private var preparedSuccessor: PreparedSuccessor?
    private var preparationRefreshGeneration: UInt64 = 0
    /// Orders successor arming, which runs from play, resume, seek, selection
    /// and the queue refresh chain without being serialized with them. Each
    /// arming takes the next value; a command that drops the successor
    /// advances it, so an arming that resumes after either is stale.
    private var armingGeneration: UInt64 = 0
    /// Advances whenever transport changes owner: a start or crossfade the
    /// engine committed to, a pause, a stop, or a recovery. A natural completion
    /// belongs to the value it saw; a later one means it is obsolete.
    private(set) var transportGeneration: UInt64 = 0
    /// Source of unique transport generations; a crossfade takes its
    /// target's value before the fade, so the target's completion handler
    /// can carry it.
    private var transportGenerationCounter: UInt64 = 0
    private var isApplicationActive = true
    private var isLoopMonitoringActive = false

    /// Callback invoked when a track finishes playing naturally (not stopped by user)
    var onTrackComplete: TrackCompletionHandler?

    /// Callback to check if A-B loop should trigger. Returns seek target if loop needed.
    var loopCheckHandler: LoopCheckHandler?

    private let logger = Log.logger(.playbackController)

    init(
        sessionManager: any AudioSessionService,
        formatDetectionManager: any FormatDetectionService,
        validator: any BitPerfectValidatorService,
        stateManager: PlaybackStateManager,
        queueManager: AudioQueueManager,
        engineManager: AudioEngineManager,
        progressTimer: ProgressTimerManager,
        uiState: AudioUIState,
        diagnosticsHandler: @escaping DiagnosticsHandler,
        artworkDataProvider: PlaybackArtworkDataProvider? = nil,
        negotiator: (any OutputNegotiating)? = nil,
        nowProvider: @escaping @Sendable () -> Date = Date.init,
        nowPlayingSyncInterval: TimeInterval = 5.0,
        nowPlayingArtworkCacheLimit: Int = 32,
    ) {
        self.sessionManager = sessionManager
        self.formatDetectionManager = formatDetectionManager
        self.validator = validator
        self.stateManager = stateManager
        self.queueManager = queueManager
        self.engineManager = engineManager
        self.progressTimer = progressTimer
        self.uiState = uiState
        self.diagnosticsHandler = diagnosticsHandler
        self.artworkDataProvider = artworkDataProvider
        self.negotiator = negotiator ?? OutputNegotiator(sessionManager: sessionManager)
        self.nowProvider = nowProvider
        self.nowPlayingSyncInterval = max(0, nowPlayingSyncInterval)
        maxNowPlayingArtworkCacheEntries = max(1, nowPlayingArtworkCacheLimit)
    }

    // MARK: - Progress Cadence

    /// Poll cadence for the current activity: fast while the app is active or
    /// an A-B loop needs its boundary checked, slower otherwise.
    var progressPollInterval: TimeInterval {
        isApplicationActive || isLoopMonitoringActive
            ? Self.foregroundProgressPollInterval
            : Self.backgroundProgressPollInterval
    }

    func setLoudnessProfileProvider(_ provider: any LoudnessProfileProviding) {
        loudnessProfileProvider = provider
    }

    func setApplicationActive(_ isActive: Bool) {
        guard isApplicationActive != isActive else { return }
        isApplicationActive = isActive
        progressTimer.updatePollInterval(progressPollInterval)
        updateProgressContinuityThreshold()
    }

    func setLoopMonitoringActive(_ isActive: Bool) {
        guard isLoopMonitoringActive != isActive else { return }
        isLoopMonitoringActive = isActive
        progressTimer.updatePollInterval(progressPollInterval)
        updateProgressContinuityThreshold()
    }

    /// A progress tick advances about `playbackRate * pollInterval`; twice
    /// that (and never less than the 1x default) still counts as continuous,
    /// so a background tick at 2x is not treated as a seek that rewrites and
    /// reloads the widget every second.
    static func progressContinuityThreshold(playbackRate: Double, pollInterval: TimeInterval) -> TimeInterval {
        let rate = playbackRate.isFinite && playbackRate > 0 ? playbackRate : 1
        let interval = pollInterval.isFinite && pollInterval > 0 ? pollInterval : foregroundProgressPollInterval
        return max(PlaybackStateChange.defaultContinuityThreshold, 2 * rate * interval)
    }

    private func updateProgressContinuityThreshold() {
        stateManager.continuousProgressThreshold = Self.progressContinuityThreshold(
            playbackRate: engineManager.configuration.playbackRate,
            pollInterval: progressPollInterval
        )
    }

    // MARK: - Playback Commands

    func play(
        track: Track,
        queueEntry: AudioTrack? = nil
    ) async throws {
        _ = try await play(track: track, queueEntry: queueEntry, initialPosition: nil)
    }

    func play(
        track: Track,
        queueEntry: AudioTrack?,
        initialPosition: TimeInterval?
    ) async throws -> TimeInterval? {
        let snapshot = if let queueEntry {
            PlayableTrackSnapshot(track: track, queueEntry: queueEntry)
        } else {
            PlayableTrackSnapshot(track: track)
        }
        return try await play(
            snapshot: snapshot,
            queueEntry: queueEntry,
            initialPosition: initialPosition
        )
    }

    /// Plays an immutable snapshot. Queue/UI state is published only after the
    /// engine has loaded and started successfully; callers commit queue index
    /// changes after this method returns.
    func play(
        snapshot: PlayableTrackSnapshot,
        queueEntry: AudioTrack? = nil
    ) async throws {
        _ = try await play(snapshot: snapshot, queueEntry: queueEntry, initialPosition: nil)
    }

    func play(
        snapshot: PlayableTrackSnapshot,
        queueEntry: AudioTrack?,
        initialPosition: TimeInterval?
    ) async throws -> TimeInterval? {
        let audioTrack = queueEntry ?? snapshot.audioTrack
        crossfadeGeneration = nil
        pendingCrossfadeCompletion = false
        let previousState = stateManager.currentState
        let previousTrack = uiState.currentTrack
        let previousOutputRequest = activeOutputRequest
        let previousNegotiation = lastOutputNegotiation
        let previousLoudnessProfile = activeLoudnessProfile
        let previousChannelCount = activeChannelCount
        var requestedOutput = false
        // Everything before the engine is touched (format detection and
        // session activation) leaves the current transport audible. A failure
        // there keeps the prior playback; after it, the engine is stopped.
        var engineTouched = false
        // Set once the engine renders, or is about to load, the new track:
        // the prior track can no longer resume. From then on a cancellation
        // (pause, seek, a newer request) lets the start finish, and the
        // cancelling command applies to the started track.
        var transportCommitted = false
        var armedSuccessor: PreparedSuccessor?
        var activeEngine: AudioEngineService?

        do {
            let info = try await formatDetectionManager.detectFormat(at: audioTrack.url)
            try Task.checkCancellation()
            let request = outputRequest(for: info)
            requestedOutput = true
            await negotiator.prepare(request)
            try Task.checkCancellation()
            try await sessionManager.activateAudioSession()
            try Task.checkCancellation()
            logger.info("Detected format for playback: \(info.format.displayName, privacy: .public)")

            engineTouched = true
            armedSuccessor = preparedSuccessor
            dropPreparedSuccessor()
            let preparedEngine = engineManager.currentEngine
            // A deferred engine switch is applied by `ensureEngine`, so the
            // old engine's preparation is not adopted.
            let preparedTransition = if let preparedEngine, !engineManager.hasPendingEngineSwitch {
                await preparedEngine.consumePreparedTransition(to: audioTrack.url)
            } else {
                PreparedTrackTransition.none
            }
            let adoptedPreparedTransition = preparedTransition.wasAdopted
            let engine: AudioEngineService
            if adoptedPreparedTransition, let preparedEngine {
                engine = preparedEngine
                if preparedTransition == .preloadedFallback {
                    logger.info(
                        "Adopted preloaded track with a stop/start fallback; no render-boundary gapless claim"
                    )
                }
                // The engine already renders the adopted track.
                transportCommitted = true
                transportGeneration = nextTransportGeneration()
            } else {
                engine = try await engineManager.ensureEngine(for: info)
                if !Self.isSameEngine(engine, preparedEngine) {
                    // A replacement engine: the prior one no longer renders.
                    transportCommitted = true
                    transportGeneration = nextTransportGeneration()
                }
            }
            activeEngine = engine
            if !transportCommitted { try Task.checkCancellation() }

            // Verify what the session gave before anything is loaded. An
            // adopted gapless transition already renders at this rate, so it
            // takes the session as it is instead of waiting out settle windows.
            let negotiation = await negotiator.verify(request, allowSettling: !adoptedPreparedTransition)
            lastOutputNegotiation = negotiation
            if !transportCommitted { try Task.checkCancellation() }

            activeLoudnessProfile = await loudnessProfile(for: audioTrack.id)
            activeChannelCount = info.channels > 0 ? Int(info.channels) : nil
            if !transportCommitted { try Task.checkCancellation() }
            // The plan validated here is the plan applied below, so the
            // eligibility verdict and the rendered chain cannot disagree. An
            // adopted transition keeps the plan its chain was armed with only
            // when the fresh plan would flip the limiter on the now sounding
            // chain; otherwise the fresh plan applies.
            let freshGainStage = resolveGainStage(
                for: audioTrack, profile: activeLoudnessProfile, engine: engine, channelCount: activeChannelCount
            )
            let gainStage = if adoptedPreparedTransition,
                               let armedSuccessor,
                               armedSuccessor.nextID == audioTrack.id,
                               armedSuccessor.gainStage.plan.limiterEngaged != freshGainStage.plan.limiterEngaged {
                armedSuccessor.gainStage
            } else {
                freshGainStage
            }
            if engineManager.configuration.performanceMode == .quality {
                let validation = await validator.validateBitPerfectPlayback(
                    sourceFormat: info,
                    outputDevice: nil,
                    context: await engineManager.bitPerfectEligibilityContext(
                        pendingGain: gainStage.plan,
                        negotiation: negotiation
                    )
                )
                if !transportCommitted { try Task.checkCancellation() }
                if !validation.isValid {
                    logger.warning("Bit-perfect eligibility check failed: \(validation.mismatchReason?.userFriendlyDescription ?? "Unknown", privacy: .private)")
                }
            }

            // Loading replaces what the engine renders: the start commits here.
            if !transportCommitted {
                transportCommitted = true
                transportGeneration = nextTransportGeneration()
            }
            stateManager.forceUpdateState(.loading())

            if !adoptedPreparedTransition {
                try await engine.load(url: audioTrack.url)
            }
            activeGainStage = ActiveGainStage(trackID: audioTrack.id, resolved: gainStage)
            await applyPlaybackParameters(engine: engine, gainStage: gainStage.plan)

            // Set completion handler for auto-advance, bound to this start.
            engine.setCompletionHandler(Self.makeCompletionHandler(owner: self, transport: transportGeneration))

            if !adoptedPreparedTransition {
                try await engine.play()
            }

            let startingTime: TimeInterval
            var appliedInitialPosition: TimeInterval?
            if let initialPosition,
               initialPosition.isFinite,
               info.duration.isFinite,
               info.duration > 0,
               initialPosition > 0,
               initialPosition < info.duration {
                try await engine.seek(to: initialPosition)
                startingTime = initialPosition
                appliedInitialPosition = initialPosition
            } else if adoptedPreparedTransition {
                // An armed overlap started the track before the boundary; it
                // is already that far in when it is adopted.
                let enginePosition = await engine.currentTime
                startingTime = enginePosition.isFinite ? max(0, enginePosition) : 0
            } else {
                startingTime = 0
            }

            activeOutputRequest = request

            let displayTrack = snapshot.makeDisplayTrack()
            uiState.setCurrentTrack(displayTrack)
            stateManager.forceUpdateState(.playing(currentTime: startingTime, duration: info.duration))
            await updateNowPlayingInfo(
                track: displayTrack,
                duration: info.duration,
                currentTime: startingTime
            )

            startProgressTracking(engine: engine)
            await diagnosticsHandler(displayTrack, info)
            await prepareUpcomingTrack(engine: engine, after: audioTrack.id)
            return appliedInitialPosition
        } catch {
            guard engineTouched else {
                await keepPriorTransportAfterUntouchedFailure(
                    reasserting: requestedOutput ? previousOutputRequest : nil
                )
                throw error
            }
            if !transportCommitted, error is CancellationError {
                // Cancelled before the engine changed what it renders: the
                // prior track is still loaded and audible, with its armed
                // successor. Keep it, as for an untouched failure.
                preparedSuccessor = armedSuccessor
                lastOutputNegotiation = previousNegotiation
                activeLoudnessProfile = previousLoudnessProfile
                activeChannelCount = previousChannelCount
                await keepPriorTransportAfterUntouchedFailure(reasserting: previousOutputRequest)
                throw error
            }

            progressTimer.stop()
            activeOutputRequest = nil
            dropPreparedSuccessor()
            activeGainStage = nil
            if let engine = activeEngine ?? engineManager.currentEngine {
                await engine.stop()
            }

            // Keep the prior library/queue selection, but surface one coherent
            // stopped/error state rather than leaving loading attached to a
            // stopped engine.
            uiState.setCurrentTrack(previousTrack)
            let playbackError = error as? AudioError
                ?? AudioError.playbackFailed(reason: "Playback could not be started")
            stateManager.forceUpdateState(
                .error(playbackError, lastKnownTime: previousState.currentTime)
            )
            throw error
        }
    }

    /// The failed request never reached the engine: the previous item is
    /// still loaded (and audible if it was playing), and its state was never
    /// replaced. Re-assert its source rate and progress tracking so state,
    /// engine, and route negotiation stay coherent. Callers still receive the
    /// error to report it.
    private func keepPriorTransportAfterUntouchedFailure(
        reasserting request: OutputRequest?
    ) async {
        if let request, request.sampleRate > 0, request.sampleRate.isFinite {
            await negotiator.prepare(request)
        }
        if stateManager.currentState.isPlaying,
           !progressTimer.isRunning,
           let engine = engineManager.currentEngine {
            startProgressTracking(engine: engine)
        }
    }

    func resume() async throws {
        guard let engine = engineManager.currentEngine else {
            throw AudioError.engineInitializationFailed(reason: "Engine not ready")
        }

        try await sessionManager.activateAudioSession()
        try Task.checkCancellation()

        if let track = uiState.currentTrack {
            await applyPlaybackParameters(engine: engine, gainStage: gainStage(for: track, engine: engine))
            try Task.checkCancellation()
        }

        // A short tail can finish during the fade, before .playing is published.
        engine.setCompletionHandler(Self.makeCompletionHandler(owner: self, transport: transportGeneration))
        try await engine.play()

        // The engine is audible again. Publish that even if this request was
        // cancelled meanwhile: the command that cancelled it applies next, to
        // a transport whose state matches the engine.
        let currentTime = await engine.currentTime
        let duration = await engine.duration
        publishTransportState(.playing(currentTime: currentTime, duration: duration))

        if let track = uiState.currentTrack {
            await updateNowPlayingInfo(track: track, duration: duration, currentTime: currentTime)
            await prepareUpcomingTrack(engine: engine, after: track.id)
            await diagnosticsHandler(track, nil)
        }

        startProgressTracking(engine: engine)
    }

    func pause() async {
        crossfadeGeneration = nil
        pendingCrossfadeCompletion = false
        guard let engine = engineManager.currentEngine else {
            logger.warning("Cannot pause: engine not ready")
            return
        }

        progressTimer.stop()
        // Pausing drops the engine's armed successor; resume re-prepares it.
        dropPreparedSuccessor()
        await engine.pause()

        // A resume, seek, or load that landed during the engine's pause fade
        // superseded this pause: the engine kept playing and that command
        // owns the transport state. Keep progress tracking alive for it.
        if await engine.isPlaying {
            logger.info("Pause superseded during the engine's fade; transport stays playing")
            if !progressTimer.isRunning {
                startProgressTracking(engine: engine)
            }
            return
        }

        // A queued finish from the suspended schedule cannot start a new track.
        transportGeneration = nextTransportGeneration()
        let currentTime = await engine.currentTime
        let duration = await engine.duration
        stateManager.updateState(.paused(currentTime: currentTime, duration: duration))
        if let track = uiState.currentTrack {
            await updateNowPlayingInfo(track: track, duration: duration, currentTime: currentTime, playbackRate: 0)
        }
    }

    func stop() async {
        crossfadeGeneration = nil
        pendingCrossfadeCompletion = false
        dropPreparedSuccessor()
        activeGainStage = nil
        transportGeneration = nextTransportGeneration()
        progressTimer.stop()

        if let engine = engineManager.currentEngine {
            await engine.stop()
        }

        stateManager.updateState(.stopped)
        uiState.reset()
        activeOutputRequest = nil
        await sessionManager.clearNowPlayingInfo()
        lastNowPlayingSyncDate = nil
    }

    /// Stops transport at the end of the queue without tearing down the
    /// playback surface: the last track stays displayed (and in Now Playing)
    /// as stopped at position zero, and resuming reloads it from the start.
    /// Audio-session release remains the caller's terminal decision.
    func finishQueuePlayback() async {
        await stopKeepingSurface(at: 0)
    }

    /// Stops transport without tearing down the playback surface: the track
    /// stays displayed, and in Now Playing as stopped at `position`.
    /// Resuming reloads it; where it resumes is the caller's to record.
    func stopKeepingSurface(at position: TimeInterval) async {
        guard let track = uiState.currentTrack else {
            await stop()
            return
        }

        let duration = stateManager.currentState.duration ?? track.duration
        crossfadeGeneration = nil
        pendingCrossfadeCompletion = false
        dropPreparedSuccessor()
        transportGeneration = nextTransportGeneration()
        progressTimer.stop()

        if let engine = engineManager.currentEngine {
            await engine.stop()
        }

        activeOutputRequest = nil
        // Stopped is the engine's truth even from idle (a restored launch
        // surface that was never loaded), so it must not be rejected.
        publishTransportState(.stopped)
        await updateNowPlayingInfo(
            track: track,
            duration: duration,
            currentTime: max(0, position),
            playbackRate: 0
        )
    }

    /// The engine failed to restart after a configuration change while
    /// transport showed playing, and renders nothing. Leave "playing" for an
    /// error state that keeps the position, so Play reloads the track there
    /// (a full start renegotiates the new route). A paused transport is left
    /// alone: the listener heard nothing stop, and resuming surfaces any
    /// failure that remains. A failure that a later command already overcame
    /// (the engine plays again) is stale. Returns whether transport changed.
    ///
    /// The error state is published before anything else is awaited, so a
    /// start or resume from then on sees it and reloads with a fresh start
    /// (a new transport and completion handler). Returns whether the failed
    /// transport still owns playback afterwards; a reload that began while the
    /// engine was being silenced owns it otherwise.
    @discardableResult
    func handleEngineConfigurationRecoveryFailure() async -> Bool {
        guard stateManager.currentState.isPlaying, let engine = engineManager.currentEngine else { return false }
        let transport = transportGeneration
        // The position comes from the engine before anything pauses it; a
        // pause may not keep the frame.
        let enginePosition = await engine.currentTime
        guard !(await engine.isPlaying),
              transport == transportGeneration,
              stateManager.currentState.isPlaying,
              Self.isSameEngine(engine, engineManager.currentEngine)
        else {
            return false
        }
        let statePosition = stateManager.currentState.currentTime
        let duration = stateManager.currentState.duration
        let position = enginePosition.isFinite && enginePosition > 0 ? enginePosition : statePosition
        crossfadeGeneration = nil
        pendingCrossfadeCompletion = false
        dropPreparedSuccessor()
        let failedTransport = nextTransportGeneration()
        transportGeneration = failedTransport
        progressTimer.stop()
        stateManager.forceUpdateState(.error(
            .playbackFailed(reason: "Audio engine could not restart after a configuration change"),
            lastKnownTime: position
        ))
        // Nothing may render under the error state, even if the graph comes
        // back on its own.
        await engine.pause()
        guard transportGeneration == failedTransport else { return false }
        if let track = uiState.currentTrack {
            await updateNowPlayingInfo(
                track: track,
                duration: duration ?? track.duration,
                currentTime: position ?? 0,
                playbackRate: 0
            )
        }
        return transportGeneration == failedTransport
    }

    /// Re-negotiate the active output request after the system changes
    /// output hardware. This intentionally does not activate or deactivate
    /// the session and is a no-op when no track owns transport.
    func renegotiateOutput() async {
        guard let activeRequest = activeOutputRequest,
              activeRequest.sampleRate > 0,
              activeRequest.sampleRate.isFinite
        else {
            return
        }
        // The sample-rate policy may have changed since the track started;
        // the new route gets the current one.
        let request = activeRequest.with(fixedSampleRate: engineManager.configuration.heldOutputSampleRate)
        activeOutputRequest = request
        await negotiator.prepare(request)
        lastOutputNegotiation = await negotiator.verify(request)
    }

    /// The output request for a source under the current sample-rate policy.
    private func outputRequest(for info: AudioFileInfo) -> OutputRequest {
        OutputRequest(
            info: info,
            performanceMode: engineManager.configuration.performanceMode,
            fixedSampleRate: engineManager.configuration.heldOutputSampleRate
        )
    }

    /// Real teardown only: hands back the session values negotiation changed.
    func releaseOutputNegotiation() async {
        await negotiator.release()
    }

    func seek(to time: TimeInterval) async throws {
        crossfadeGeneration = nil
        pendingCrossfadeCompletion = false
        guard let engine = engineManager.currentEngine else {
            throw AudioError.engineInitializationFailed(reason: "Engine not ready")
        }

        let currentState = stateManager.currentState
        guard currentState.canSeek else {
            throw AudioError.playbackFailed(reason: "Cannot seek in current state")
        }

        let currentTime = await engine.currentTime
        let duration = await engine.duration
        stateManager.updateState(.seeking(targetTime: time, currentTime: currentTime))
        // Engines drop an armed gapless successor when they reschedule.
        dropPreparedSuccessor()

        do {
            try await engine.seek(to: time)
            if case .seeking = stateManager.currentState {
                if currentState.isPlaying {
                    stateManager.updateState(.playing(currentTime: time, duration: duration))
                } else {
                    stateManager.updateState(.paused(currentTime: time, duration: duration))
                }
            } else {
                // A pause landed while the engine was seeking; keep that
                // transport decision and only move its position.
                stateManager.updateTime(time, duration: duration)
            }
            let isPlayingAfterSeek = stateManager.currentState.isPlaying
            if let track = uiState.currentTrack {
                let playbackRate: Float = isPlayingAfterSeek ? Float(engineManager.configuration.playbackRate) : 0
                await updateNowPlayingInfo(track: track, duration: duration, currentTime: time, playbackRate: playbackRate)
            }
            // Paused transport re-prepares on resume; playing transport needs
            // its successor re-armed from the new position now.
            if stateManager.currentState.isPlaying,
               crossfadeGeneration == nil,
               let ownerID = uiState.currentTrack?.id {
                await prepareUpcomingTrack(engine: engine, after: ownerID)
            }
        } catch {
            if currentState.isPlaying {
                stateManager.updateState(.playing(currentTime: currentTime, duration: duration))
            } else {
                stateManager.updateState(.paused(currentTime: currentTime, duration: duration))
            }
            throw error
        }
    }

    func setVolume(_ volume: Float) async {
        guard let engine = engineManager.currentEngine else {
            logger.warning("Cannot set volume: engine not ready")
            return
        }

        await engine.setVolume(max(0.0, min(1.0, volume)))
    }

    func crossfade(to audioTrack: AudioTrack, displayTrack: Track) async throws {
        try await crossfade(to: audioTrack, displayTrack: displayTrack, commit: {})
    }

    func crossfade(
        to audioTrack: AudioTrack, displayTrack: Track, commit: @MainActor () throws -> Void
    ) async throws {
        try await crossfade(
            to: PlayableTrackSnapshot(track: displayTrack, queueEntry: audioTrack),
            queueEntry: audioTrack,
            commit: commit
        )
    }

    func crossfade(
        to snapshot: PlayableTrackSnapshot, queueEntry: AudioTrack?,
        commit: @MainActor () throws -> Void = {}
    ) async throws {
        let audioTrack = queueEntry ?? snapshot.audioTrack
        // Without an engine, or with a switch deferred to the next load, the
        // target starts through `play`, which creates the engine it needs.
        guard let engine = engineManager.currentEngine, !engineManager.hasPendingEngineSwitch else {
            try await startInsteadOfCrossfade(snapshot: snapshot, queueEntry: audioTrack, commit: commit)
            return
        }

        // Validate the target before the engine is touched, as `play` does: an
        // unreadable or missing file keeps the current track audible and throws
        // a detection error that queue navigation can mark as unplayable.
        let info = try await formatDetectionManager.detectFormat(at: audioTrack.url)
        try Task.checkCancellation()
        let targetRequest = outputRequest(for: info)
        if let activeOutputRequest, Self.needsOutputNegotiation(from: activeOutputRequest, to: targetRequest) {
            // A crossfade keeps the session as it is; another rate or channel
            // count needs the output negotiation only a start runs.
            try await startInsteadOfCrossfade(snapshot: snapshot, queueEntry: audioTrack, commit: commit)
            return
        }

        let generation = UUID()
        crossfadeGeneration = generation
        pendingCrossfadeCompletion = false
        let hadArmedSuccessor = preparedSuccessor?.scheduled == true
        dropPreparedSuccessor()
        let previousState = stateManager.currentState
        let previousTrack = uiState.currentTrack
        let targetTransport = nextTransportGeneration()
        crossfadeTargetTransport = targetTransport
        do {
            let profile = await loudnessProfile(for: audioTrack.id)
            guard crossfadeGeneration == generation else { throw CancellationError() }
            let channelCount = info.channels > 0 ? Int(info.channels) : (snapshot.channels > 0 ? snapshot.channels : nil)
            let gainStage = resolveGainStage(for: audioTrack, profile: profile, engine: engine, channelCount: channelCount)
            activeLoudnessProfile = profile
            if hadArmedSuccessor {
                // The crossfade takes the inactive chain; an armed handover and
                // its overlap ramp must not keep writing to it.
                await engine.invalidatePreparedTransition()
                guard crossfadeGeneration == generation else { throw CancellationError() }
            }
            // During the fade the engine reports only the target's completion
            // (it can end inside the fade), so the handler carries the
            // transport the target takes at commit.
            engine.setCompletionHandler(Self.makeCompletionHandler(owner: self, transport: targetTransport))
            try await engine.crossfade(
                to: audioTrack.url,
                duration: engineManager.configuration.crossfadeDuration,
                playbackRate: engineManager.configuration.playbackRate,
                gainStage: gainStage.plan,
            )
            guard crossfadeGeneration == generation else { throw CancellationError() }
            transportGeneration = targetTransport
            activeChannelCount = channelCount
            activeGainStage = ActiveGainStage(trackID: audioTrack.id, resolved: gainStage)
            // The adapter has committed. Queue identity must commit before any
            // metadata await can deliver the target's natural completion.
            try commit()

            let displayTrack = snapshot.makeDisplayTrack()
            if targetRequest.sampleRate > 0, targetRequest.sampleRate.isFinite {
                // A crossfade does not re-prepare the session; it reports the
                // session as it is, graded against the target's detected format,
                // so diagnostics describe the target track.
                activeOutputRequest = targetRequest
                lastOutputNegotiation = await negotiator.verify(targetRequest, allowSettling: false)
                guard crossfadeGeneration == generation else { throw CancellationError() }
            }
            uiState.setCurrentTrack(displayTrack)
            let time = await engine.currentTime
            guard crossfadeGeneration == generation else { throw CancellationError() }
            stateManager.forceUpdateState(.playing(currentTime: time, duration: audioTrack.duration))
            await updateNowPlayingInfo(
                track: displayTrack, duration: audioTrack.duration, currentTime: time, committedTransition: true
            )
            guard crossfadeGeneration == generation else { throw CancellationError() }
            startProgressTracking(engine: engine)
            await diagnosticsHandler(displayTrack, info)
            guard crossfadeGeneration == generation else { throw CancellationError() }
            crossfadeGeneration = nil
            if pendingCrossfadeCompletion {
                pendingCrossfadeCompletion = false
                let transport = transportGeneration
                Task { @MainActor [weak self] in
                    guard let self, self.uiState.currentTrack?.id == displayTrack.id,
                          self.stateManager.currentState.isPlaying else { return }
                    await self.handleTrackCompletion(transport: transport)
                }
            } else {
                // The target owns transport now; arm its successor as a start does.
                await prepareUpcomingTrack(engine: engine, after: audioTrack.id)
            }
        } catch {
            if transportGeneration != targetTransport {
                // Not committed: the source keeps transport, and its completion.
                engine.setCompletionHandler(Self.makeCompletionHandler(owner: self, transport: transportGeneration))
            }
            guard crossfadeGeneration == generation else { throw error }
            crossfadeGeneration = nil
            pendingCrossfadeCompletion = false
            // Cancellation before adapter commit retains the source. Pause,
            // seek or the newer playback request owns the next state change.
            if error is CancellationError { throw error }
            progressTimer.stop()
            await engine.stop()
            uiState.setCurrentTrack(previousTrack)
            let playbackError = error as? AudioError
                ?? AudioError.playbackFailed(reason: "Crossfade could not be started")
            stateManager.forceUpdateState(
                .error(playbackError, lastKnownTime: previousState.currentTime)
            )
            throw error
        }
    }

    /// Starts a crossfade's target through `play` when it cannot fade, then
    /// commits it. If the queue rejects the commit, the started track is
    /// stopped, as a direct start's is, so it never plays uncommitted; a
    /// superseded commit leaves transport to the newer request.
    private func startInsteadOfCrossfade(
        snapshot: PlayableTrackSnapshot,
        queueEntry: AudioTrack,
        commit: @MainActor () throws -> Void
    ) async throws {
        try await play(snapshot: snapshot, queueEntry: queueEntry)
        do {
            try commit()
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            await stop()
            throw error
        }
    }

    /// Rebuild playback after AVFoundation resets media services.
    ///
    /// The replacement engine is loaded and positioned but intentionally left
    /// paused. This prevents an unsolicited resume while preserving the user's
    /// track and elapsed time in both app state and Now Playing.
    func recoverAfterMediaServicesReset(
        track: Track,
        queueEntry: AudioTrack?,
        info: AudioFileInfo,
        preservedPosition: TimeInterval
    ) async throws {
        progressTimer.stop()
        dropPreparedSuccessor()
        transportGeneration = nextTransportGeneration()

        let request = outputRequest(for: info)
        await negotiator.prepare(request)
        let engine = try await engineManager.rebuildEngineAfterMediaServicesReset(for: info)
        let audioTrack = queueEntry ?? track.toAudioTrack()
        let duration = info.duration > 0 ? info.duration : audioTrack.duration
        let position = min(max(0, preservedPosition), max(0, duration))

        try await engine.load(url: audioTrack.url)
        lastOutputNegotiation = await negotiator.verify(request)
        activeLoudnessProfile = await loudnessProfile(for: audioTrack.id)
        activeChannelCount = info.channels > 0 ? Int(info.channels) : nil
        // The replacement engine is planned for afresh: its boost support
        // may differ from the engine it replaces.
        let gainStage = resolveGainStage(for: audioTrack, profile: activeLoudnessProfile, engine: engine, channelCount: activeChannelCount)
        activeGainStage = ActiveGainStage(trackID: audioTrack.id, resolved: gainStage)
        await applyPlaybackParameters(engine: engine, gainStage: gainStage.plan)
        engine.setCompletionHandler(Self.makeCompletionHandler(owner: self, transport: transportGeneration))

        if position > 0 {
            try await engine.seek(to: position)
        }
        await engine.pause()

        uiState.setCurrentTrack(track)
        activeOutputRequest = request
        stateManager.forceUpdateState(.paused(currentTime: position, duration: duration))
        await updateNowPlayingInfo(
            track: track,
            duration: duration,
            currentTime: position,
            playbackRate: 0
        )
        // The rebuilt engine stays paused; resume arms its successor, as after
        // any pause.
    }

    // MARK: - Helpers

    /// Whether moving from `current` to `target` changes what the session
    /// is asked for: the requested rate (the source rate, or the held fixed
    /// rate) or the channel count.
    static func needsOutputNegotiation(from current: OutputRequest, to target: OutputRequest) -> Bool {
        current.requestedSampleRate != target.requestedSampleRate || current.channelCount != target.channelCount
    }

    private static func isSameEngine(_ lhs: AudioEngineService?, _ rhs: AudioEngineService?) -> Bool {
        guard let lhs, let rhs else { return false }
        return (lhs as AnyObject) === (rhs as AnyObject)
    }

    /// The handler carries the transport generation of the start that
    /// installed it, so a completion is attributed to the track the engine
    /// was rendering, not to whatever owns transport by the time it is
    /// handled.
    private nonisolated static func makeCompletionHandler(
        owner: PlaybackController,
        transport: UInt64
    ) -> () -> Void {
        { [weak owner] in
            Task { @MainActor [weak owner] in
                await owner?.handleTrackCompletion(transport: transport)
            }
        }
    }

    private func applyPlaybackParameters(engine: AudioEngineService, gainStage: GainStagePlan) async {
        await engine.setPlaybackRate(engineManager.configuration.playbackRate)
        updateProgressContinuityThreshold()
        await engine.applyGainStage(gainStage)
    }

    /// The plan of the track instance owning transport, resolved now when
    /// that track has none yet.
    private func gainStage(for track: any TrackProtocol, engine: AudioEngineService) -> GainStagePlan {
        if let activeGainStage, activeGainStage.trackID == track.id {
            return activeGainStage.plan
        }
        return replanActiveGainStage(for: track, engine: engine)
    }

    @discardableResult
    private func replanActiveGainStage(for track: any TrackProtocol, engine: AudioEngineService) -> GainStagePlan {
        let resolved = resolveGainStage(
            for: track, profile: activeLoudnessProfile, engine: engine, channelCount: activeChannelCount
        )
        activeGainStage = ActiveGainStage(trackID: track.id, resolved: resolved)
        return resolved.plan
    }

    /// Resolve how `track` is rendered under the current settings, EQ state,
    /// playback rate and engine. `channelCount` is `nil` when the format is
    /// not known yet; the engine then enforces the channel limit itself.
    private func resolveGainStage(
        for track: any TrackProtocol,
        profile: TrackLoudnessProfile?,
        engine: AudioEngineService?,
        channelCount: Int?
    ) -> ResolvedGainStage {
        let configuration = engineManager.configuration
        let trackProfile = profile.flatMap { $0.trackID == track.id ? $0 : nil }
        let truePeak = trackProfile?.truePeakDBTP.flatMap { $0.isFinite ? $0 : nil }
        let context = GainStagePolicy.Context(
            positiveGainEnabled: configuration.positiveGainEnabled,
            engineSupportsBoost: engine?.supportsPositiveGain ?? false,
            channelCount: channelCount,
            headroomEnabled: configuration.headroomEnabled,
            equalizerEnabled: engineManager.equalizerConfiguration.isEnabled,
            playbackRate: configuration.playbackRate
        )
        return ResolvedGainStage(
            plan: GainStagePolicy.plan(
                requestedDB: replayGainValue(for: track, mode: configuration.replayGainMode, profile: trackProfile),
                truePeakDBTP: truePeak,
                context: context
            ),
            truePeakDBTP: truePeak,
            context: context
        )
    }

    private func replayGainValue(
        for track: any TrackProtocol,
        mode: ReplayGainMode,
        profile: TrackLoudnessProfile?
    ) -> Float {
        switch mode {
        case .off:
            0
        case .track:
            track.replayGainTrack ?? loudnessDerivedGain(for: track, profile: profile) ?? 0
        case .album:
            // Album mode keeps its tag-only behavior: a true album loudness
            // needs gating across the whole album, which no analysis does yet.
            track.replayGainAlbum ?? track.replayGainTrack ?? 0
        }
    }

    /// Gain that brings an untagged track's integrated loudness to the
    /// transition target, when an on-device analysis exists for it. Clamped to
    /// the range tags are trusted over; positive gain is still bounded by
    /// `GainStagePolicy`.
    private func loudnessDerivedGain(for track: any TrackProtocol, profile: TrackLoudnessProfile?) -> Float? {
        guard let profile,
              profile.trackID == track.id,
              profile.integratedLoudnessLUFS.isFinite,
              profile.integratedLoudnessLUFS > LoudnessRamps.silenceLUFS
        else {
            return nil
        }
        return Self.clampedLoudnessGain(TransitionPlanner.targetLUFS - profile.integratedLoudnessLUFS)
    }

    static func clampedLoudnessGain(_ gainDB: Float) -> Float {
        max(-24, min(12, gainDB))
    }

    private func loudnessProfile(for trackID: UUID) async -> TrackLoudnessProfile? {
        guard let loudnessProfileProvider else { return nil }
        return await loudnessProfileProvider.loudnessProfile(forTrack: trackID)
    }

    /// Preparation arms the engine for the successor whenever gapless is on:
    /// a render boundary with transitions off or the crossfade slider at
    /// zero, the configured crossfade as an overlap in crossfade mode, and
    /// the per-pair plan under smart transitions (the configured crossfade
    /// as an overlap when an analysis is missing). A configured crossfade is
    /// armed only on an engine that renders overlaps; on AudioKit, whose
    /// scheduled transition is a stop/start fallback, completion starts it.
    ///
    /// The Gapless toggle governs render-boundary arming (and AudioKit's
    /// preload fallback). An overlap the engine renders, a crossfade or a
    /// smart handover, is armed whether or not it is on: Settings promises
    /// that those modes overlap, and with nothing armed the fade would start
    /// from silence after the outgoing track ended.
    private var isSuccessorPreparationEligible: Bool {
        let configuration = engineManager.configuration
        // A deferred engine switch applies at the next load; an armed
        // successor would carry the old engine across the boundary.
        guard !engineManager.hasPendingEngineSwitch else { return false }
        let rendersOverlap = engineManager.currentEngineRendersOverlap
        switch configuration.transitionMode {
        case .off:
            return configuration.enableGapless
        case .crossfade:
            return configuration.crossfadeDuration > 0 ? rendersOverlap : configuration.enableGapless
        case .smart:
            // Every pair is planned: an overlap arms when the engine renders
            // it (or Gapless allows AudioKit's preload), and a gapless pair
            // with Gapless off is recorded as a normal start.
            return true
        }
    }

    /// Whether a handover with `overlap` may be armed: always when the
    /// engine renders the overlap, otherwise only with Gapless on.
    private func mayArm(overlap: TimeInterval) -> Bool {
        engineManager.configuration.enableGapless || (overlap > 0 && engineManager.currentEngineRendersOverlap)
    }

    /// Natural completion crossfades only when nothing is armed for it: a
    /// configured crossfade (crossfade mode, or a smart plan that fell back
    /// to it because an analysis was missing) on an engine that renders no
    /// overlap.
    var shouldCrossfadeAtCompletion: Bool {
        let configuration = engineManager.configuration
        switch configuration.transitionMode {
        case .off:
            return false
        case .crossfade, .smart:
            return preparedSuccessor == nil && configuration.crossfadeDuration > 0
        }
    }

    /// Arms the engine with the successor of `trackID` (by default the
    /// queue's current track) while transport plays on `engine`. After its
    /// awaits it re-checks that it is still the latest arming and that the
    /// engine, transport and successor are unchanged; a stale arming neither
    /// schedules nor publishes, and a paused or stopped engine is never armed.
    private func prepareUpcomingTrack(
        engine: AudioEngineService,
        after trackID: UUID? = nil
    ) async {
        armingGeneration &+= 1
        let generation = armingGeneration
        guard isSuccessorPreparationEligible,
              stateManager.currentState.isPlaying,
              Self.isSameEngine(engine, engineManager.currentEngine),
              let ownerID = trackID ?? queueManager.currentTrack?.id,
              let nextTrack = queueManager.peekNextAfterCompletion(after: ownerID)
        else {
            preparedSuccessor = nil
            return
        }

        let transition = await transitionPlan(from: ownerID, to: nextTrack, engine: engine)
        let overlap: TimeInterval
        switch transition.plan {
        case let .crossfade(duration) where engineManager.currentEngineRendersOverlap:
            // Crossfade mode, or a smart plan that fell back to the configured
            // crossfade for want of an analysis: the pair overlaps across the
            // duration before the boundary, so the fade-out and fade-in sound
            // together.
            overlap = duration
        case .crossfade:
            // AudioKit renders no overlap: completion starts the configured
            // crossfade; nothing is armed.
            preparedSuccessor = nil
            return
        case .gapless:
            overlap = 0
        case let .overlap(seconds):
            overlap = seconds
        }
        // Gapless off leaves a boundary with no overlap to a normal start,
        // recorded unscheduled so completion does not crossfade. An overlap the
        // engine does not render then falls back to the completion crossfade.
        let schedules = mayArm(overlap: overlap)
        guard schedules || overlap == 0 else {
            preparedSuccessor = nil
            return
        }
        let ownerDuration = await engine.duration
        let ownerPosition = await engine.currentTime
        guard isArmingCurrent(generation, engine: engine, ownerID: ownerID, nextID: nextTrack.id) else { return }
        // The clock and the rate the engine schedules against, read together.
        let armedAt = nowProvider()
        let armedRate = engineManager.configuration.playbackRate
        var armedOverlap = overlap
        if schedules {
            await engine.scheduleTransition(to: nextTrack.url, overlap: overlap, gainStage: transition.nextGainStage.plan)
            if engineManager.currentEngineRendersOverlap {
                // Record what the engine really armed. It declines, for example,
                // before the source has rendered or across a format change.
                if let armed = await engine.armedTransitionOverlap {
                    armedOverlap = armed
                } else if overlap > 0 {
                    guard isArmingCurrent(generation, engine: engine, ownerID: ownerID, nextID: nextTrack.id) else {
                        return
                    }
                    // Not armed: completion runs the configured crossfade
                    // instead of cutting to the next track.
                    logger.info("The engine did not arm the overlap; completion will crossfade")
                    preparedSuccessor = nil
                    return
                }
                // A declined gapless boundary starts normally at completion.
            }
        }
        guard isArmingCurrent(generation, engine: engine, ownerID: ownerID, nextID: nextTrack.id) else { return }
        preparedSuccessor = PreparedSuccessor(
            ownerID: ownerID,
            nextID: nextTrack.id,
            transition: transition.plan,
            gainStage: transition.nextGainStage,
            overlap: armedOverlap,
            ownerLimiterEngaged: ownerLimiterEngaged(ownerID),
            ownerDuration: ownerDuration,
            ownerPosition: ownerPosition,
            armedAt: armedAt,
            playbackRate: armedRate,
            scheduled: schedules
        )
    }

    private func isArmingCurrent(
        _ generation: UInt64,
        engine: AudioEngineService,
        ownerID: UUID,
        nextID: UUID
    ) -> Bool {
        generation == armingGeneration
            && crossfadeGeneration == nil
            && stateManager.currentState.isPlaying
            && Self.isSameEngine(engine, engineManager.currentEngine)
            && queueManager.peekNextAfterCompletion(after: ownerID)?.id == nextID
    }

    private func nextTransportGeneration() -> UInt64 {
        transportGenerationCounter &+= 1
        return transportGenerationCounter
    }

    /// Forgets the armed successor and makes any arming in flight stale.
    private func dropPreparedSuccessor() {
        preparedSuccessor = nil
        armingGeneration &+= 1
    }

    /// Plan the handover from the track owning transport to `next`, with the
    /// plan each will play at, so the engine can be armed with both. The
    /// planner sees each plan's normalization gain; headroom is a playback
    /// offset, not normalization, so it stays out of the handover level.
    private func transitionPlan(
        from ownerID: UUID,
        to next: AudioTrack,
        engine: AudioEngineService
    ) async -> (plan: TransitionPlan, nextGainStage: ResolvedGainStage) {
        let configuration = engineManager.configuration
        // `play` arms the successor before the queue commits the new current
        // track, so the owner may not be `currentTrack` yet.
        let current = queueManager.ownerEntry(forTrackID: ownerID)
        let currentProfile: TrackLoudnessProfile? = if let active = activeLoudnessProfile, active.trackID == ownerID {
            active
        } else {
            await loudnessProfile(for: ownerID)
        }
        let nextProfile = await loudnessProfile(for: next.id)
        let currentGainStage: GainStagePlan = if let activeGainStage, activeGainStage.trackID == ownerID {
            activeGainStage.plan
        } else if let current {
            resolveGainStage(for: current, profile: currentProfile, engine: engine, channelCount: nil).plan
        } else {
            .unity
        }
        // The successor's format is not detected yet; the engine enforces the
        // channel limit when it arms the chain.
        let nextGainStage = resolveGainStage(for: next, profile: nextProfile, engine: engine, channelCount: nil)
        let plan = TransitionPlanner.plan(
            from: TransitionPlanner.Endpoint(
                albumKey: current.flatMap(Self.albumKey(for:)),
                discNumber: current?.discNumber,
                trackNumber: current?.trackNumber,
                profile: currentProfile,
                gainDB: currentGainStage.appliedDB
            ),
            to: TransitionPlanner.Endpoint(
                albumKey: Self.albumKey(for: next),
                discNumber: next.discNumber,
                trackNumber: next.trackNumber,
                profile: nextProfile,
                gainDB: nextGainStage.plan.appliedDB
            ),
            mode: configuration.transitionMode,
            crossfadeDuration: configuration.crossfadeDuration
        )
        return (plan, nextGainStage)
    }

    /// Album identity available on the transport entry: the title, unless
    /// it is the placeholder for untagged files.
    static func albumKey(for track: AudioTrack) -> String? {
        let album = track.album.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !album.isEmpty, album.caseInsensitiveCompare("Unknown Album") != .orderedSame else { return nil }
        return album.lowercased()
    }

    func prepareUpcomingTrackForCurrentPlayback() async {
        guard let engine = engineManager.currentEngine,
              let currentTrack = queueManager.currentTrack
        else {
            return
        }
        await prepareUpcomingTrack(engine: engine, after: currentTrack.id)
    }

    /// The successor the engine should hold right now, or `nil` when no
    /// gapless preparation is valid (ineligible, not playing, or no next).
    private func desiredPreparedSuccessor() -> (ownerID: UUID, nextID: UUID)? {
        guard isSuccessorPreparationEligible,
              crossfadeGeneration == nil,
              stateManager.currentState.isPlaying,
              let ownerID = uiState.currentTrack?.id,
              let nextTrack = queueManager.peekNextAfterCompletion(after: ownerID)
        else {
            return nil
        }
        return (ownerID, nextTrack.id)
    }

    /// Reconciles the engine's armed gapless successor after the queue or the
    /// gapless/crossfade eligibility changed.
    ///
    /// A preparation that already matches the current successor is kept, so
    /// a queue notification delivered after a navigation commit cannot wipe
    /// the successor that playback just prepared. Otherwise the stale
    /// preparation is invalidated and, while playback owns a playing track,
    /// re-armed in the same MainActor pass. A newer refresh supersedes an
    /// older one that is still awaiting its invalidation. `replanning`
    /// re-arms even a matching successor, because its plan changed.
    func refreshPreparedTransition(replanning: Bool = false) async {
        preparationRefreshGeneration &+= 1
        let generation = preparationRefreshGeneration
        // An in-flight crossfade owns the inactive player.
        guard crossfadeGeneration == nil,
              let engine = engineManager.currentEngine
        else {
            return
        }

        if !replanning,
           let desired = desiredPreparedSuccessor(),
           let preparedSuccessor,
           desired.ownerID == preparedSuccessor.ownerID,
           desired.nextID == preparedSuccessor.nextID,
           mayArm(overlap: preparedSuccessor.overlap) == preparedSuccessor.scheduled {
            return
        }

        dropPreparedSuccessor()
        await engine.invalidatePreparedTransition()

        guard generation == preparationRefreshGeneration,
              let desired = desiredPreparedSuccessor(),
              let currentEngine = engineManager.currentEngine
        else {
            return
        }
        await prepareUpcomingTrack(engine: currentEngine, after: desired.ownerID)
    }

    /// Reconciles the armed successor after the transition mode or the
    /// crossfade duration changed: a stale or ineligible preparation is
    /// dropped, and a kept one is re-armed when its handover changed and it
    /// is certainly still silent.
    func refreshPreparedTransitionAfterTransitionChange() async {
        await refreshPreparedTransition()
        await rearmPreparedSuccessorIfReplanned()
    }

    private func startProgressTracking(engine: AudioEngineService) {
        updateProgressContinuityThreshold()
        progressTimer.start(pollInterval: progressPollInterval) { [weak self] in
            guard let self else { return }
            await refreshPlaybackProgress(engine: engine)
        }
    }

    /// Publishes a transport state the engine already reached. The engine is
    /// the source of truth here, so a transition the validator would reject
    /// (for example from a stale intermediate state) is logged and forced
    /// rather than silently leaving the UI on the old state.
    private func publishTransportState(_ state: PlaybackState) {
        guard !stateManager.updateState(state) else { return }
        logger.warning(
            "Forcing transport state after rejected transition: \(self.stateManager.currentState, privacy: .private) -> \(state, privacy: .private)"
        )
        stateManager.forceUpdateState(state)
    }

    /// Refresh one playback progress cycle.
    ///
    /// Kept as a deterministic unit-test seam because timer scheduling is not
    /// part of the seek/A-B behavior being verified.
    func refreshPlaybackProgress(engine: AudioEngineService) async {
        guard stateManager.currentState.isPlaying else { return }

        async let currentTime = engine.currentTime
        async let duration = engine.duration
        let (time, total) = await (currentTime, duration)
        // A tick that was already running when transport stopped or paused
        // must not publish a stale position or Now Playing rate afterwards.
        guard !Task.isCancelled, stateManager.currentState.isPlaying else { return }
        stateManager.updateTime(time, duration: total)

        var elapsedTime = time
        var forceNowPlayingUpdate = false
        if let seekTarget = loopCheckHandler?(time) {
            do {
                try await engine.seek(to: seekTarget)
                // The engine dropped its armed successor when it rescheduled;
                // it is re-armed once the loop is cleared.
                dropPreparedSuccessor()
                stateManager.updateTime(seekTarget, duration: total)
                elapsedTime = seekTarget
                forceNowPlayingUpdate = true
            } catch is CancellationError {
                return
            } catch {
                guard !Task.isCancelled else { return }
                let playbackError = Self.loopSeekPlaybackError(from: error)
                logger.error(
                    "A-B loop seek failed: \(String(describing: error), privacy: .private)"
                )
                progressTimer.stop()
                stateManager.handleEngineError(playbackError, currentTime: time)
                return
            }
        }

        await updateNowPlayingElapsedTimeIfNeeded(
            currentTime: elapsedTime,
            force: forceNowPlayingUpdate
        )
    }

    private static func loopSeekPlaybackError(from error: any Error) -> AudioError {
        if let audioError = error as? AudioError {
            return audioError
        }
        return .playbackFailed(reason: "A-B loop seek failed")
    }

    private func updateNowPlayingElapsedTimeIfNeeded(
        currentTime: TimeInterval,
        force: Bool = false
    ) async {
        let now = nowProvider()
        if !force,
           let lastNowPlayingSyncDate,
           nowPlayingSyncInterval > 0,
           now.timeIntervalSince(lastNowPlayingSyncDate) < nowPlayingSyncInterval {
            return
        }

        var nowPlayingInfo = MPNowPlayingInfoCenter.default().nowPlayingInfo ?? [:]
        nowPlayingInfo[MPNowPlayingInfoPropertyElapsedPlaybackTime] = currentTime
        nowPlayingInfo[MPNowPlayingInfoPropertyPlaybackRate] = Float(engineManager.configuration.playbackRate)
        await sessionManager.updateNowPlayingInfo(nowPlayingInfo)
        lastNowPlayingSyncDate = now
    }

    private func updateNowPlayingInfo(
        track: Track,
        duration: TimeInterval,
        currentTime: TimeInterval = 0,
        playbackRate: Float? = nil,
        committedTransition: Bool = false
    ) async {
        nowPlayingMetadataGeneration &+= 1
        let metadataGeneration = nowPlayingMetadataGeneration
        var nowPlayingInfo = track.toNowPlayingInfo(
            currentTime: currentTime,
            playbackRate: playbackRate ?? Float(engineManager.configuration.playbackRate),
            artwork: nil,
        )
        nowPlayingInfo[MPMediaItemPropertyPlaybackDuration] = duration
        if committedTransition {
            // The adapter and queue already own this track. Publish its identity
            // even if cancellation interrupts the optional artwork fetch below.
            nowPlayingInfo[MPMediaItemPropertyArtwork] = cachedNowPlayingArtwork(for: track.id)
            await sessionManager.updateNowPlayingInfo(nowPlayingInfo)
            lastNowPlayingSyncDate = nowProvider()
        }
        if let artwork = await nowPlayingArtwork(for: track) {
            nowPlayingInfo[MPMediaItemPropertyArtwork] = artwork
        }

        guard metadataGeneration == nowPlayingMetadataGeneration,
              uiState.currentTrack?.id == track.id,
              !Task.isCancelled else { return }
        await sessionManager.updateNowPlayingInfo(nowPlayingInfo)
        lastNowPlayingSyncDate = nowProvider()
    }

    private func nowPlayingArtwork(for track: Track) async -> MPMediaItemArtwork? {
        if let cached = cachedNowPlayingArtwork(for: track.id) {
            return cached
        }
        let data = await artworkDataProvider?(track.id) ?? track.artwork
        guard let data else { return nil }
        // `UIImage(data:)` decodes lazily; the render happens later in the
        // artwork's request handler, so there is no decode to move off the
        // main actor here.
        guard let image = UIImage(data: data), !Task.isCancelled else { return nil }

        let artwork = Self.makeNowPlayingArtwork(image: image)
        storeNowPlayingArtwork(artwork, for: track.id)
        return artwork
    }

    private func cachedNowPlayingArtwork(for trackID: UUID) -> MPMediaItemArtwork? {
        guard let artwork = nowPlayingArtworkCache[trackID] else { return nil }
        markNowPlayingArtworkUsed(trackID)
        return artwork
    }

    /// Least-recently-used eviction. The inserted entry and the track that
    /// currently owns the surface are never evicted, so the lock screen cannot
    /// lose the cover it is showing.
    private func storeNowPlayingArtwork(_ artwork: MPMediaItemArtwork, for trackID: UUID) {
        nowPlayingArtworkCache[trackID] = artwork
        markNowPlayingArtworkUsed(trackID)

        let protectedIDs = Set([trackID, uiState.currentTrack?.id].compactMap { $0 })
        var index = nowPlayingArtworkRecency.startIndex
        while nowPlayingArtworkCache.count > maxNowPlayingArtworkCacheEntries,
              index < nowPlayingArtworkRecency.endIndex {
            let candidate = nowPlayingArtworkRecency[index]
            guard !protectedIDs.contains(candidate) else {
                index += 1
                continue
            }
            nowPlayingArtworkRecency.remove(at: index)
            nowPlayingArtworkCache.removeValue(forKey: candidate)
        }
    }

    private func markNowPlayingArtworkUsed(_ trackID: UUID) {
        nowPlayingArtworkRecency.removeAll { $0 == trackID }
        nowPlayingArtworkRecency.append(trackID)
    }

    private func removeNowPlayingArtwork(for trackID: UUID) {
        nowPlayingArtworkCache.removeValue(forKey: trackID)
        nowPlayingArtworkRecency.removeAll { $0 == trackID }
    }

    /// Builds lock-screen artwork whose request handler MediaPlayer invokes on
    /// its own serial queue (MPNowPlayingInfoCenter/accessQueue). The handler
    /// must stay non-isolated: inheriting this class's @MainActor isolation
    /// traps there under Swift 6 runtime checks.
    nonisolated static func makeNowPlayingArtwork(image: UIImage) -> MPMediaItemArtwork {
        MPMediaItemArtwork(boundsSize: image.size) { @Sendable requestedSize in
            guard requestedSize.width > 0, requestedSize.height > 0 else { return image }
            let renderer = UIGraphicsImageRenderer(size: requestedSize)
            return renderer.image { _ in
                image.draw(in: CGRect(origin: .zero, size: requestedSize))
            }
        }
    }

    /// Handle track completion - called when engine finishes playing naturally
    private func handleTrackCompletion(transport: UInt64) async {
        if crossfadeGeneration != nil {
            // Only the crossfade target's completion waits for its commit. One
            // from the outgoing track, queued just before the skip, would
            // otherwise be replayed as the target's and skip it.
            if transport == crossfadeTargetTransport {
                pendingCrossfadeCompletion = true
            } else {
                logger.info("Ignored the outgoing track's completion during a crossfade")
            }
            return
        }
        // A start, stop or recovery since this track's start owns transport;
        // its progress and state must not be touched.
        guard transport == transportGeneration else {
            logger.info("Ignored the completion of a track that no longer owns transport")
            return
        }
        logger.info("Track completed naturally")
        progressTimer.stop()

        // Invoke the completion callback (set by facade for auto-advance)
        if let onTrackComplete {
            await onTrackComplete(transport)
        } else {
            // No callback set - just stop
            stateManager.updateState(.stopped)
        }
    }

    /// Re-plans the gain stage of the track owning transport after a
    /// setting that feeds the policy changed (Replay Gain mode, rate, EQ,
    /// Raise Quiet Tracks, headroom), and re-arms the successor when its plan
    /// or handover changed with it.
    func reapplyPlaybackParameters() async {
        guard let engine = engineManager.currentEngine else { return }
        if let track = uiState.currentTrack {
            let plan = replanActiveGainStage(for: track, engine: engine)
            await applyPlaybackParameters(engine: engine, gainStage: plan)
        }
        await rearmPreparedSuccessorIfReplanned()
    }

    /// EQ feeds only the headroom predicate, so an EQ change never
    /// re-resolves the request: with headroom off it moves nothing, and with
    /// headroom on the active plan's own request and true peak are re-planned
    /// under the new EQ state. A rendering crossfade, or an armed handover
    /// that may already be sounding, is left alone; the next track is planned
    /// with the new EQ state when it starts.
    func reapplyGainStageAfterEqualizerChange() async {
        guard engineManager.configuration.headroomEnabled,
              crossfadeGeneration == nil,
              let engine = engineManager.currentEngine,
              let track = uiState.currentTrack,
              let active = activeGainStage, active.trackID == track.id
        else {
            return
        }
        if let prepared = preparedSuccessor, await armedTransitionMayBeSounding(prepared, engine: engine) {
            return
        }
        guard crossfadeGeneration == nil, activeGainStage == active else { return }
        let rederived = active.resolved.rederivingHeadroom(
            equalizerEnabled: engineManager.equalizerConfiguration.isEnabled,
            headroomEnabled: engineManager.configuration.headroomEnabled
        )
        guard rederived.plan != active.plan else { return }
        activeGainStage = ActiveGainStage(trackID: track.id, resolved: rederived)
        await engine.applyGainStage(rederived.plan)
        await rearmPreparedSuccessorIfReplanned()
    }

    /// Re-arms the successor when a setting changed what it would render
    /// (its trim or boost), whether the owner's limiter is engaged (the armed
    /// start is aligned to the owner chain's latency), the handover itself,
    /// or the playback rate, and only while its chain is certainly still
    /// silent. The engine schedules
    /// the incoming chain against the clock at the rate it was armed with,
    /// so a rate change moves the real boundary away from that schedule. A
    /// new request or limit that renders the same keeps the armed chain, and
    /// adoption re-plans it anyway.
    private func rearmPreparedSuccessorIfReplanned() async {
        if engineManager.hasPendingEngineSwitch, preparedSuccessor != nil {
            // A switch deferred by this change: drop the old engine's successor.
            await refreshPreparedTransition()
            return
        }
        guard let prepared = preparedSuccessor,
              crossfadeGeneration == nil,
              let engine = engineManager.currentEngine,
              let next = queueManager.peekNextAfterCompletion(after: prepared.ownerID),
              next.id == prepared.nextID
        else {
            return
        }
        let replanned = await transitionPlan(from: prepared.ownerID, to: next, engine: engine)
        guard replanned.plan != prepared.transition
            || !Self.rendersAlike(replanned.nextGainStage.plan, prepared.gainStage.plan)
            || ownerLimiterEngaged(prepared.ownerID) != prepared.ownerLimiterEngaged
            || prepared.playbackRate != engineManager.configuration.playbackRate,
            preparedSuccessor == prepared
        else {
            return
        }
        guard !(await armedTransitionMayBeSounding(prepared, engine: engine)),
              preparedSuccessor == prepared
        else {
            return
        }
        await refreshPreparedTransition(replanning: true)
    }

    /// Whether the plan of `ownerID`, while it owns transport, engages the
    /// limiter on its chain.
    private func ownerLimiterEngaged(_ ownerID: UUID) -> Bool {
        guard let activeGainStage, activeGainStage.trackID == ownerID else { return false }
        return activeGainStage.plan.limiterEngaged
    }

    private static func rendersAlike(_ lhs: GainStagePlan, _ rhs: GainStagePlan) -> Bool {
        lhs.trimDB == rhs.trimDB && lhs.boostDB == rhs.boostDB
    }

    /// Whether the armed handover may already be sounding or have committed:
    /// inside its overlap window or the margin before a gapless boundary,
    /// past it, or with the engine already rendering another file. Errs
    /// toward `true`: a successor left armed is re-planned at adoption.
    private func armedTransitionMayBeSounding(
        _ prepared: PreparedSuccessor,
        engine: AudioEngineService
    ) async -> Bool {
        let window = prepared.overlap + Self.rearmSafetyMargin
        // The engine scheduled the incoming chain against the clock when it
        // was armed, so elapsed time alone can place the window.
        let armedRate = prepared.playbackRate > 0 ? prepared.playbackRate : 1
        let remainingAtArm = (prepared.ownerDuration - prepared.ownerPosition) / armedRate
        if remainingAtArm - nowProvider().timeIntervalSince(prepared.armedAt) <= window {
            return true
        }
        let duration = await engine.duration
        let position = await engine.currentTime
        // Another duration, or a position behind where arming saw the owner,
        // means the boundary committed and the engine renders the successor.
        guard abs(duration - prepared.ownerDuration) < 0.001,
              position + Self.rearmSafetyMargin >= prepared.ownerPosition
        else {
            return true
        }
        let rate = engineManager.configuration.playbackRate > 0 ? engineManager.configuration.playbackRate : 1
        return (duration - position) / rate <= window
    }

    func refreshNowPlayingMetadata(refreshArtwork: Bool = false) async {
        if refreshArtwork, let id = uiState.currentTrack?.id {
            removeNowPlayingArtwork(for: id)
        }
        guard let engine = engineManager.currentEngine,
              let track = uiState.currentTrack else { return }

        async let currentTime = engine.currentTime
        async let duration = engine.duration
        let (time, total) = await (currentTime, duration)

        await updateNowPlayingInfo(
            track: track, duration: total, currentTime: time,
            playbackRate: stateManager.currentState.isPlaying ? Float(engineManager.configuration.playbackRate) : 0
        )
    }
}

@MainActor
extension PlaybackController: PlaybackQueueHandling {}
