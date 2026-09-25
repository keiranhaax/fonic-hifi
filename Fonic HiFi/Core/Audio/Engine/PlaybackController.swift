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
    func prepareUpcomingTrackForCurrentPlayback() async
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
    typealias TrackCompletionHandler = @MainActor () async -> Void
    typealias LoopCheckHandler = @MainActor (TimeInterval) -> TimeInterval?

    private static let progressPollInterval: TimeInterval = 0.1

    private let sessionManager: any AudioSessionService
    private let formatDetectionManager: any FormatDetectionService
    private let validator: BitPerfectValidator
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
    private let maxNowPlayingArtworkCacheEntries = 32
    /// Source rate for the track currently owning transport. Route changes
    /// must re-assert this preference without re-detecting or replacing the
    /// track, and a stop clears it so focus/session teardown cannot renegotiate.
    private var activeSourceSampleRate: Double?
    private var crossfadeGeneration: UUID?
    private var pendingCrossfadeCompletion = false

    /// Callback invoked when a track finishes playing naturally (not stopped by user)
    var onTrackComplete: TrackCompletionHandler?

    /// Callback to check if A-B loop should trigger. Returns seek target if loop needed.
    var loopCheckHandler: LoopCheckHandler?

    private let logger = Log.logger(.playbackController)

    init(
        sessionManager: any AudioSessionService,
        formatDetectionManager: any FormatDetectionService,
        validator: BitPerfectValidator,
        stateManager: PlaybackStateManager,
        queueManager: AudioQueueManager,
        engineManager: AudioEngineManager,
        progressTimer: ProgressTimerManager,
        uiState: AudioUIState,
        diagnosticsHandler: @escaping DiagnosticsHandler,
        artworkDataProvider: PlaybackArtworkDataProvider? = nil,
        nowProvider: @escaping @Sendable () -> Date = Date.init,
        nowPlayingSyncInterval: TimeInterval = 5.0,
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
        self.nowProvider = nowProvider
        self.nowPlayingSyncInterval = max(0, nowPlayingSyncInterval)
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
        var activeEngine: AudioEngineService?

        do {
            let info = try await formatDetectionManager.detectFormat(at: audioTrack.url)
            try Task.checkCancellation()
            await sessionManager.setPreferredSampleRate(info.sampleRate)
            try Task.checkCancellation()
            try await sessionManager.activateAudioSession()
            try Task.checkCancellation()
            logger.info("Detected format for playback: \(info.format.displayName, privacy: .public)")

            let preparedEngine = engineManager.currentEngine
            let preparedTransition = if let preparedEngine {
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
            } else {
                engine = try await engineManager.ensureEngine(for: info)
            }
            activeEngine = engine
            try Task.checkCancellation()

            if engineManager.configuration.performanceMode == .quality {
                let validation = await validator.validateBitPerfectPlayback(
                    sourceFormat: info,
                    outputDevice: nil,
                    context: await engineManager.bitPerfectEligibilityContext()
                )
                try Task.checkCancellation()
                if !validation.isValid {
                    logger.warning("Bit-perfect eligibility check failed: \(validation.mismatchReason?.userFriendlyDescription ?? "Unknown", privacy: .private)")
                }
            }

            stateManager.forceUpdateState(.loading())

            if !adoptedPreparedTransition {
                try await engine.load(url: audioTrack.url)
                try Task.checkCancellation()
            }
            await applyPlaybackParameters(for: audioTrack, engine: engine)
            try Task.checkCancellation()

            // Set completion handler for auto-advance.
            engine.setCompletionHandler(Self.makeCompletionHandler(owner: self))

            if !adoptedPreparedTransition {
                try await engine.play()
                try Task.checkCancellation()
            }

            let startingTime: TimeInterval
            if let initialPosition,
               initialPosition.isFinite,
               info.duration.isFinite,
               info.duration > 0,
               initialPosition > 0,
               initialPosition < info.duration {
                try await engine.seek(to: initialPosition)
                try Task.checkCancellation()
                startingTime = initialPosition
            } else {
                startingTime = 0
            }

            activeSourceSampleRate = info.sampleRate

            let displayTrack = snapshot.makeDisplayTrack()
            uiState.setCurrentTrack(displayTrack)
            stateManager.forceUpdateState(.playing(currentTime: startingTime, duration: info.duration))
            await updateNowPlayingInfo(
                track: displayTrack,
                duration: info.duration,
                currentTime: startingTime
            )
            try Task.checkCancellation()

            startProgressTracking(engine: engine)
            await diagnosticsHandler(displayTrack, info)
            try Task.checkCancellation()
            await prepareUpcomingTrack(engine: engine, after: audioTrack.id)
            try Task.checkCancellation()
            return startingTime > 0 ? startingTime : nil
        } catch {
            progressTimer.stop()
            activeSourceSampleRate = nil
            if let activeEngine {
                await activeEngine.stop()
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

    func resume() async throws {
        guard let engine = engineManager.currentEngine else {
            throw AudioError.engineInitializationFailed(reason: "Engine not ready")
        }

        try await sessionManager.activateAudioSession()
        try Task.checkCancellation()

        if let track = uiState.currentTrack {
            await applyPlaybackParameters(for: track, engine: engine)
            try Task.checkCancellation()
        }

        try await engine.play()
        try Task.checkCancellation()

        let currentTime = await engine.currentTime
        try Task.checkCancellation()
        let duration = await engine.duration
        try Task.checkCancellation()
        stateManager.updateState(.playing(currentTime: currentTime, duration: duration))

        if let track = uiState.currentTrack {
            await updateNowPlayingInfo(track: track, duration: duration, currentTime: currentTime)
            try Task.checkCancellation()
            await prepareUpcomingTrack(engine: engine)
            try Task.checkCancellation()
            await diagnosticsHandler(track, nil)
            try Task.checkCancellation()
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
        await engine.pause()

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
        progressTimer.stop()

        if let engine = engineManager.currentEngine {
            await engine.stop()
        }

        stateManager.updateState(.stopped)
        uiState.reset()
        activeSourceSampleRate = nil
        await sessionManager.clearNowPlayingInfo()
        lastNowPlayingSyncDate = nil
    }

    /// Re-assert the source track's preferred sample rate after the system
    /// changes output hardware. This intentionally does not activate or
    /// deactivate the session and is a no-op when no track owns transport.
    func renegotiatePreferredSampleRate() async {
        guard let activeSourceSampleRate,
              activeSourceSampleRate > 0,
              activeSourceSampleRate.isFinite
        else {
            return
        }
        await sessionManager.setPreferredSampleRate(activeSourceSampleRate)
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

        do {
            try await engine.seek(to: time)
            if currentState.isPlaying {
                stateManager.updateState(.playing(currentTime: time, duration: duration))
            } else {
                stateManager.updateState(.paused(currentTime: time, duration: duration))
            }
            if let track = uiState.currentTrack {
                let playbackRate: Float = currentState.isPlaying ? Float(engineManager.configuration.playbackRate) : 0
                await updateNowPlayingInfo(track: track, duration: duration, currentTime: time, playbackRate: playbackRate)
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
        guard let engine = engineManager.currentEngine else {
            try await play(snapshot: snapshot, queueEntry: audioTrack)
            try commit()
            return
        }

        let generation = UUID()
        crossfadeGeneration = generation
        pendingCrossfadeCompletion = false
        let previousState = stateManager.currentState
        let previousTrack = uiState.currentTrack
        do {
            let gain = replayGainValue(for: audioTrack, mode: engineManager.configuration.replayGainMode)
            try await engine.crossfade(
                to: audioTrack.url,
                duration: engineManager.configuration.crossfadeDuration,
                playbackRate: engineManager.configuration.playbackRate,
                gainDB: gain,
            )
            guard crossfadeGeneration == generation else { throw CancellationError() }
            // The adapter has committed. Queue identity must commit before any
            // metadata await can deliver the target's natural completion.
            try commit()

            let displayTrack = snapshot.makeDisplayTrack()
            if snapshot.sampleRate > 0, snapshot.sampleRate.isFinite {
                activeSourceSampleRate = snapshot.sampleRate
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
            await diagnosticsHandler(displayTrack, nil)
            guard crossfadeGeneration == generation else { throw CancellationError() }
            crossfadeGeneration = nil
            if pendingCrossfadeCompletion {
                pendingCrossfadeCompletion = false
                Task { @MainActor [weak self] in
                    guard let self, self.uiState.currentTrack?.id == displayTrack.id,
                          self.stateManager.currentState.isPlaying else { return }
                    await self.handleTrackCompletion()
                }
            }
        } catch {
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

        let engine = try await engineManager.rebuildEngineAfterMediaServicesReset(for: info)
        let audioTrack = queueEntry ?? track.toAudioTrack()
        let duration = info.duration > 0 ? info.duration : audioTrack.duration
        let position = min(max(0, preservedPosition), max(0, duration))

        try await engine.load(url: audioTrack.url)
        await applyPlaybackParameters(for: audioTrack, engine: engine)
        engine.setCompletionHandler(Self.makeCompletionHandler(owner: self))

        if position > 0 {
            try await engine.seek(to: position)
        }
        await engine.pause()

        uiState.setCurrentTrack(track)
        activeSourceSampleRate = info.sampleRate
        stateManager.forceUpdateState(.paused(currentTime: position, duration: duration))
        await updateNowPlayingInfo(
            track: track,
            duration: duration,
            currentTime: position,
            playbackRate: 0
        )
        await prepareUpcomingTrack(engine: engine)
    }

    // MARK: - Helpers

    private nonisolated static func makeCompletionHandler(
        owner: PlaybackController
    ) -> () -> Void {
        { [weak owner] in
            Task { @MainActor [weak owner] in
                await owner?.handleTrackCompletion()
            }
        }
    }

    private func applyPlaybackParameters(for track: any TrackProtocol, engine: AudioEngineService) async {
        await engine.setPlaybackRate(engineManager.configuration.playbackRate)
        let gain = replayGainValue(for: track, mode: engineManager.configuration.replayGainMode)
        await engine.applyReplayGain(gain)
    }

    private func replayGainValue(for track: any TrackProtocol, mode: ReplayGainMode) -> Float {
        switch mode {
        case .off:
            0
        case .track:
            track.replayGainTrack ?? 0
        case .album:
            track.replayGainAlbum ?? track.replayGainTrack ?? 0
        }
    }

    private func prepareUpcomingTrack(
        engine: AudioEngineService,
        after trackID: UUID? = nil
    ) async {
        guard engineManager.configuration.enableGapless,
              engineManager.configuration.crossfadeDuration == 0,
              let nextTrack = nextQueueTrack(after: trackID)
        else {
            return
        }

        await engine.prepareNext(url: nextTrack.url)
    }

    private func nextQueueTrack(after trackID: UUID?) -> AudioTrack? {
        if let trackID {
            return queueManager.peekNextAfterCompletion(after: trackID)
        }
        return queueManager.peekNextAfterCompletion()
    }

    func prepareUpcomingTrackForCurrentPlayback() async {
        guard let engine = engineManager.currentEngine,
              let currentTrack = queueManager.currentTrack
        else {
            return
        }
        await prepareUpcomingTrack(engine: engine, after: currentTrack.id)
    }

    private func startProgressTracking(engine: AudioEngineService) {
        progressTimer.start(pollInterval: Self.progressPollInterval) { [weak self] in
            guard let self else { return }
            await refreshPlaybackProgress(engine: engine)
        }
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
        stateManager.updateTime(time, duration: total)

        var elapsedTime = time
        var forceNowPlayingUpdate = false
        if let seekTarget = loopCheckHandler?(time) {
            do {
                try await engine.seek(to: seekTarget)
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
            nowPlayingInfo[MPMediaItemPropertyArtwork] = nowPlayingArtworkCache[track.id]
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
        if let cached = nowPlayingArtworkCache[track.id] {
            return cached
        }
        let data = await artworkDataProvider?(track.id) ?? track.artwork
        guard let data else { return nil }
        let image = await Task.detached(priority: .utility) {
            UIImage(data: data)
        }.value
        guard let image, !Task.isCancelled else { return nil }

        let artwork = Self.makeNowPlayingArtwork(image: image)
        nowPlayingArtworkCache[track.id] = artwork
        if nowPlayingArtworkCache.count > maxNowPlayingArtworkCacheEntries,
           let oldestKey = nowPlayingArtworkCache.keys.first {
            nowPlayingArtworkCache.removeValue(forKey: oldestKey)
        }
        return artwork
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
    private func handleTrackCompletion() async {
        if crossfadeGeneration != nil {
            pendingCrossfadeCompletion = true
            return
        }
        logger.info("Track completed naturally")
        progressTimer.stop()

        // Invoke the completion callback (set by facade for auto-advance)
        if let onTrackComplete {
            await onTrackComplete()
        } else {
            // No callback set - just stop
            stateManager.updateState(.stopped)
        }
    }

    func reapplyPlaybackParameters() async {
        guard let engine = engineManager.currentEngine else { return }
        if let track = uiState.currentTrack {
            await applyPlaybackParameters(for: track, engine: engine)
        }
    }

    func refreshNowPlayingMetadata(refreshArtwork: Bool = false) async {
        if refreshArtwork, let id = uiState.currentTrack?.id {
            nowPlayingArtworkCache.removeValue(forKey: id)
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
