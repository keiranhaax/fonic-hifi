//
//  AudioKitEngineAdapter.swift
//  Fonic HiFi
//
//  Created by Claude on 5/30/25.
//

@preconcurrency import AudioKit
import AVFoundation
import Foundation
import OSLog

/// AudioKit-based implementation of AudioEngineService with native scheduling
@MainActor
public final class AudioKitEngineAdapter: NSObject, AudioEngineService {
    // MARK: - AudioKit Components

    private let engine = AudioEngine()
    private let primaryPlayer = AudioPlayer()
    private let secondaryPlayer = AudioPlayer()
    private let primaryPitch: TimePitch
    private let secondaryPitch: TimePitch
    private let mixer = Mixer()

    private var activePlayer: AudioPlayer
    private var inactivePlayer: AudioPlayer
    private var activePitch: TimePitch
    private var inactivePitch: TimePitch

    // MARK: - State Management

    private var currentFile: AVAudioFile?
    private var inactiveFile: AVAudioFile?
    private var pendingNextURL: URL?

    /// Completion handler for when playback finishes
    private var completionHandler: (() -> Void)?
    private enum PlayerSlot: Sendable, Equatable {
        case primary
        case secondary
    }

    private var playbackGeneration: UUID?
    private var pendingCompletion: (generation: UUID, slot: PlayerSlot)?

    private var _isPlaying = false
    private var _currentTime: TimeInterval = 0
    private var _duration: TimeInterval = 0
    private var _volume: Float = 1.0

    private var crossfadeTask: Task<Void, Error>?
    private var crossfadeGeneration: UUID?
    /// Gain stage of the incoming chain while a crossfade owns both players.
    /// The outgoing chain keeps `activeGainStage` until the transition commits.
    private var crossfadeTargetGainStage: GainStagePlan?
    private var crossfadeSleeper: @MainActor (Swift.Duration) async throws -> Void = {
        try await Task.sleep(for: $0)
    }
    /// Identity of the transport fade in progress. A play, pause, seek, load,
    /// stop, or crossfade replaces it, which stops the superseded ramp.
    private var transportFadeGeneration: UUID?
    private var transportFadeSleeper: @MainActor (Swift.Duration) async throws -> Void = {
        try await Task.sleep(for: $0)
    }
    /// Weight of the transport fade on the active chain: 0 after a faded
    /// pause, 1 while playing. Folded into the player volume with the gain.
    private var transportFadeWeight: AUValue = 1
    private var currentPlaybackRate: Double = 1.0
    /// The plan the active chain renders: what `applyGainStage` received,
    /// less the boost this engine cannot render.
    private var activeGainStage: GainStagePlan = .unity

    /// Crossfade weights for each chain. User volume, per-chain ReplayGain
    /// and these weights are folded into each player's own volume; the shared
    /// mixer stays at unity so one chain's gain never moves the other's level.
    private var activeChainWeight: AUValue = 1
    private var inactiveChainWeight: AUValue = 0

    /// Last position read from a rendering player. AVAudioEngine stops before
    /// it reports a configuration change or interruption, after which the
    /// player has no render time; transport falls back to this observation.
    private var lastRenderedPlaybackTime: TimeInterval?

    private struct ConfigurationRecoverySnapshot {
        let time: TimeInterval
        var wasPlaying: Bool
    }

    /// Coalesces configuration-change bursts before restarting the graph.
    private var configurationRecoveryScheduler: EngineConfigurationChangeRecoveryScheduler?

    /// Observer for route or hardware changes that stop the underlying engine.
    private var configurationChangeObserver: NSObjectProtocol?

    private let configurationRecoveryFailureHandler: ConfigurationRecoveryFailureHandler?

    /// Transport captured when the engine reported a configuration change,
    /// before the debounce. Pause and play update its playing intent.
    private var pendingConfigurationRecovery: ConfigurationRecoverySnapshot?

    // MARK: - AudioEngineService Properties

    public var currentTime: TimeInterval {
        get async {
            transportPosition()
        }
    }
    public var duration: TimeInterval { get async { _duration } }
    public var isPlaying: Bool { get async { _isPlaying } }
    public var volume: Float { get async { _volume } }

    public var audioFormat: AudioFormat? {
        get async {
            guard let url = currentFile?.url else { return nil }
            return AudioFormat.from(url: url) ?? .unknown
        }
    }

    public var isBitPerfect: Bool {
        get async {
            // Unified engine contract: loaded track, no engine-side processing,
            // unity volume, and no detectable file-to-output rate conversion.
            // Performance mode is a preference, not signal-path evidence.
            guard let file = currentFile else { return false }
            let outputSampleRate = engine.avEngine.outputNode.outputFormat(forBus: 0).sampleRate
            // A non-zero request reads as processing even when it renders at
            // unity, as it did before gain plans existed.
            return file.processingFormat.sampleRate == outputSampleRate &&
                currentPlaybackRate == 1 &&
                abs(activeGainStage.requestedDB) < .ulpOfOne &&
                activeGainStage.isUnity &&
                _volume == 1
        }
    }

    public func playbackFormatEvidence() async -> AudioEngineFormatEvidence? {
        let outputFormat = engine.avEngine.outputNode.outputFormat(forBus: 0)
        return AudioEngineFormatEvidence(
            isTrackLoaded: currentFile != nil,
            loadedSampleRate: currentFile?.processingFormat.sampleRate,
            loadedChannelCount: currentFile.map { Int($0.processingFormat.channelCount) },
            engineOutputSampleRate: outputFormat.sampleRate > 0 ? outputFormat.sampleRate : nil,
            engineOutputChannelCount: outputFormat.channelCount > 0 ? Int(outputFormat.channelCount) : nil,
            hasEngineProcessing: currentPlaybackRate != 1 || !activeGainStage.isUnity,
            appliedGainDB: activeGainStage.appliedDB,
            limiterEngaged: activeGainStage.limiterEngaged,
            headroomDB: activeGainStage.headroomDB,
            gainLimit: activeGainStage.limit,
            crossfadeActive: crossfadeGeneration != nil
        )
    }

    // MARK: - Initialization

    public private(set) var isInitialized: Bool = false

    public init(configurationRecoveryFailureHandler: ConfigurationRecoveryFailureHandler? = nil) {
        primaryPitch = TimePitch(primaryPlayer)
        secondaryPitch = TimePitch(secondaryPlayer)
        activePlayer = primaryPlayer
        inactivePlayer = secondaryPlayer
        activePitch = primaryPitch
        inactivePitch = secondaryPitch
        self.configurationRecoveryFailureHandler = configurationRecoveryFailureHandler
        super.init()
        configurationRecoveryScheduler = EngineConfigurationChangeRecoveryScheduler { [weak self] in
            self?.recoverAfterConfigurationChange()
        }
        do {
            try setupAudioKitEngine()
        } catch {
            Log.logger(.audioEngine).error("AudioKit initialization failed: \(error.localizedDescription, privacy: .private)")
        }
        updateTimePitchBypass(rate: currentPlaybackRate)
        observeConfigurationChanges()
    }

    public func checkInitialization() throws {
        guard isInitialized else {
            throw AudioError.engineInitializationFailed(
                reason: "AudioKit engine failed to initialize. Audio system may not be available.",
            )
        }
    }

    @MainActor deinit {
        configurationRecoveryScheduler?.cancel()
        if let configurationChangeObserver {
            NotificationCenter.default.removeObserver(configurationChangeObserver)
        }
        cleanup()
    }

    // MARK: - AudioEngineService Implementation

    public func load(url: URL) async throws {
        try checkInitialization()

        cancelPendingConfigurationRecovery()
        cancelCrossfade(rearmSourceCompletion: false)
        invalidatePlaybackCompletion()
        activePlayer.stop()
        inactivePlayer.stop()
        _isPlaying = false
        transportFadeGeneration = nil
        transportFadeWeight = 1

        do {
            let avFile = try AVAudioFile(forReading: url)
            currentFile = avFile
            inactiveFile = nil
            pendingNextURL = nil
            try activePlayer.load(file: avFile)
            _duration = Double(avFile.length) / avFile.fileFormat.sampleRate
            setTransportPosition(0)
        } catch {
            throw AudioError.decodingFailed(reason: "Failed to load file: \(error.localizedDescription)")
        }
    }

    public func play() async throws {
        try checkInitialization()
        guard currentFile != nil else {
            throw AudioError.playbackFailed(reason: "No file loaded")
        }

        // A play that lands during a pause fade (a fast pause/play tap)
        // supersedes the pause: the player never stopped, so bring the chain
        // back instead of restarting it.
        if transportFadeGeneration != nil, _isPlaying {
            let generation = UUID()
            transportFadeGeneration = generation
            await rampTransportFade(to: 1, generation: generation)
            if transportFadeGeneration == generation {
                transportFadeGeneration = nil
            }
            return
        }

        if pendingConfigurationRecovery != nil {
            // The graph stopped for a route or hardware change and the
            // debounced rebuild has not run yet. Rebuild now from the captured
            // position instead of resuming a schedule the stop discarded.
            pendingConfigurationRecovery?.wasPlaying = true
            configurationRecoveryScheduler?.cancel()
            try performConfigurationRecovery()
            return
        }

        // Restart the engine if it stopped (for example after an audio
        // session interruption); AudioKit players cannot start otherwise.
        let resumePosition = transportPosition()
        let engineWasRunning = engine.avEngine.isRunning
        try restartEngineIfNeeded()
        if !engineWasRunning, activePlayer.status != .stopped {
            // An engine stop discards the player's schedule. Reschedule from
            // the recorded position rather than resuming an empty node.
            activePlayer.stop()
            activePlayer.editStartTime = resumePosition
            setTransportPosition(resumePosition)
        }

        // A chain left silent by a faded pause fades back in; a fresh start
        // plays at its gain from the first frame.
        let resumesFromFade = transportFadeWeight < 1
        let fadeGeneration = UUID()
        transportFadeGeneration = fadeGeneration
        applyPlaybackRate(currentPlaybackRate)
        applyChainVolumes()
        armPlaybackCompletion(for: activePlayerSlot)
        activePlayer.play()
        _isPlaying = true
        if resumesFromFade {
            await rampTransportFade(to: 1, generation: fadeGeneration)
        }
        if transportFadeGeneration == fadeGeneration {
            transportFadeGeneration = nil
        }
    }

    public func pause() async {
        cancelCrossfade(rearmSourceCompletion: false)
        // Fade the chain out before the player stops, so the pause lands on
        // silence. A play, seek, load, stop, or crossfade during the fade
        // supersedes the pause, which then stands down.
        let fadeGeneration = UUID()
        transportFadeGeneration = fadeGeneration
        let faded = await rampTransportFade(to: 0, generation: fadeGeneration)
        guard faded, transportFadeGeneration == fadeGeneration else { return }
        transportFadeGeneration = nil
        // While a configuration recovery is pending the stopped player has no
        // render time; the captured position is authoritative and the rebuild
        // must not resume playback the user paused.
        setTransportPosition(pendingConfigurationRecovery?.time ?? transportPosition())
        pendingConfigurationRecovery?.wasPlaying = false
        invalidatePlaybackCompletion()
        activePlayer.pause()
        inactivePlayer.pause()
        _isPlaying = false
    }

    public func stop() async {
        cancelPendingConfigurationRecovery()
        cancelCrossfade(rearmSourceCompletion: false)
        transportFadeGeneration = nil
        transportFadeWeight = 1
        invalidatePlaybackCompletion()
        activePlayer.stop()
        inactivePlayer.stop()
        // A stopped player schedules from its edit start on the next play(),
        // so stop returns it to the beginning along with the reported time.
        activePlayer.editStartTime = 0
        engine.stop()
        _isPlaying = false
        setTransportPosition(0)
    }

    public func seek(to time: TimeInterval) async throws {
        // NaN names no position; the native adapter rejects it too. Checked
        // first, so a rejected seek leaves the transport untouched.
        guard !time.isNaN else {
            throw AudioError.invalidSeekPosition(time)
        }
        transportFadeGeneration = nil
        guard currentFile != nil else {
            throw AudioError.playbackFailed(reason: "No file loaded")
        }

        let wasPlaying = _isPlaying
        if wasPlaying {
            // A seek that supersedes a pause or resume fade keeps playing, so
            // the chain returns to its full level rather than staying where
            // the superseded fade left it.
            transportFadeWeight = 1
            applyChainVolumes()
            // Only an audible seek needs a running engine.
            try restartEngineIfNeeded()
        }
        cancelPendingConfigurationRecovery()

        let targetTime = min(max(0, time), _duration)
        cancelCrossfade(rearmSourceCompletion: false)
        invalidatePlaybackCompletion()
        activePlayer.stop()
        setTransportPosition(targetTime)

        guard targetTime < _duration else {
            _isPlaying = false
            if wasPlaying {
                completionHandler?()
            }
            return
        }

        if wasPlaying {
            armPlaybackCompletion(for: activePlayerSlot)
            activePlayer.play(from: targetTime)
            _isPlaying = true
        } else {
            // A stopped AudioKit player reports its edit start as the current
            // time and schedules from it on the next play(), so a paused seek
            // positions the player without rendering any audio.
            activePlayer.editStartTime = targetTime
        }
    }

    public func setVolume(_ volume: Float) async {
        _volume = max(0.0, min(1.0, volume))
        applyChainVolumes()
    }

    /// The engine-level configuration is not rendered here: rate, gain and
    /// transitions arrive through their own calls.
    public func configure(with _: AudioEngineConfiguration) async throws {}

    public func scheduleTransition(to url: URL, overlap: TimeInterval, gainStage _: GainStagePlan) async {
        if overlap > 0 {
            Log.logger(.audioEngine).info(
                "An overlap of \(overlap, privacy: .public)s is not rendered by this engine; preparing the stop/start fallback"
            )
        }
        await prepareNext(url: url)
    }

    public func prepareNext(url: URL) async {
        inactivePlayer.stop()
        inactivePlayer.volume = 0
        inactiveFile = nil
        pendingNextURL = nil

        do {
            let file = try AVAudioFile(forReading: url)
            if let currentFile {
                let currentSampleRate = currentFile.processingFormat.sampleRate
                let nextSampleRate = file.processingFormat.sampleRate
                guard currentSampleRate == nextSampleRate else {
                    Log.logger(.audioEngine).info(
                        "Skipping prepared transition across sample-rate change current=\(currentSampleRate, privacy: .public) next=\(nextSampleRate, privacy: .public)"
                    )
                    return
                }
            }

            try inactivePlayer.load(file: file)
            inactiveFile = file
            pendingNextURL = url
        } catch {
            Log.logger(.audioEngine).warning(
                "Unable to prepare next track: \(error.localizedDescription, privacy: .private)"
            )
        }
    }

    /// Cancel any transition and discard the inactive prepared track without
    /// disturbing the currently audible source player.
    public func invalidatePreparedTransition() async {
        cancelCrossfade(rearmSourceCompletion: true)
        inactivePlayer.stop()
        inactivePlayer.volume = 0
        inactiveFile = nil
        pendingNextURL = nil
    }

    public func consumePreparedTransition(to url: URL) async -> PreparedTrackTransition {
        guard pendingNextURL == url, let preparedFile = inactiveFile else {
            return .none
        }

        do {
            try restartEngineIfNeeded()
        } catch {
            return .none
        }

        cancelPendingConfigurationRecovery()
        invalidatePlaybackCompletion()
        activePlayer.stop()
        swap(&activePlayer, &inactivePlayer)
        swap(&activePitch, &inactivePitch)
        currentFile = preparedFile
        inactiveFile = nil
        pendingNextURL = nil
        _duration = Double(preparedFile.length) / preparedFile.fileFormat.sampleRate
        setTransportPosition(0)
        applyPlaybackRate(currentPlaybackRate)
        activeChainWeight = 1
        inactiveChainWeight = 0
        applyChainVolumes()
        armPlaybackCompletion(for: activePlayerSlot)
        activePlayer.play()
        _isPlaying = true
        return .preloadedFallback
    }

    public func setPlaybackRate(_ rate: Double) async {
        currentPlaybackRate = rate
        applyPlaybackRate(rate)
    }

    public func applyGainStage(_ plan: GainStagePlan) async {
        activeGainStage = plan.withoutBoost(.engine)
        applyChainVolumes()
    }

    /// AudioKit's chains have no limiter, so the policy plans no boost here.
    public var supportsPositiveGain: Bool {
        false
    }

    public var supportsEQ: Bool {
        get async { false }
    }

    public func crossfade(to url: URL, duration: TimeInterval, playbackRate: Double, gainStage: GainStagePlan) async throws {
        transportFadeGeneration = nil
        // A crossfade that supersedes a pause or resume fade starts from the
        // chain's full level, as the native adapter does, so the superseded
        // fade's weight does not carry over to the incoming chain.
        transportFadeWeight = 1
        applyChainVolumes()
        try Task.checkCancellation()
        try checkInitialization()
        cancelCrossfade(rearmSourceCompletion: true)
        // The incoming player cannot start on a stopped graph; surface that
        // instead of ramping into silence.
        try restartEngineIfNeeded()

        let nextFile: AVAudioFile = if pendingNextURL == url, let prepared = inactiveFile {
            prepared
        } else {
            try AVAudioFile(forReading: url)
        }

        try inactivePlayer.load(file: nextFile)
        inactiveFile = nextFile
        pendingNextURL = nil

        currentPlaybackRate = playbackRate
        applyPlaybackRate(playbackRate)
        // The outgoing chain keeps its own gain stage for the whole ramp; the
        // target's applies only to the incoming chain.
        crossfadeTargetGainStage = gainStage.withoutBoost(.engine)
        activeChainWeight = 1
        inactiveChainWeight = 0
        applyChainVolumes()

        armPlaybackCompletion(for: inactivePlayerSlot)
        inactivePlayer.play()
        _isPlaying = true
        let generation = UUID()
        crossfadeGeneration = generation

        if duration <= 0 {
            finishCrossfade(with: nextFile, generation: generation)
            return
        }

        let task = Task { @MainActor in
            try await performCrossfade(
                duration: duration,
                generation: generation
            )
        }
        crossfadeTask = task
        do {
            try await withTaskCancellationHandler {
                try await task.value
            } onCancel: {
                task.cancel()
            }
            try Task.checkCancellation()
            guard crossfadeGeneration == generation else { throw CancellationError() }
            finishCrossfade(with: nextFile, generation: generation)
        } catch {
            if crossfadeGeneration == generation {
                cancelCrossfade(rearmSourceCompletion: true)
            }
            throw error
        }
    }

    // MARK: - Private Methods

    private func setupAudioKitEngine() throws {
        mixer.addInput(primaryPitch)
        mixer.addInput(secondaryPitch)
        engine.output = mixer

        do {
            try engine.start()
            isInitialized = true
        } catch {
            isInitialized = false
            throw AudioError.engineInitializationFailed(
                reason: "AudioKit failed to start: \(error.localizedDescription)",
            )
        }
    }

    // MARK: - Engine State Management

    /// Restarts the AudioKit engine if it has stopped
    ///
    /// This is necessary after audio session interruptions (phone calls, Siri, etc.)
    /// because AVAudioEngine (which AudioKit wraps) automatically stops when interrupted.
    ///
    /// Per Apple documentation: "When the audio engine's I/O unit observes a change to the
    /// audio input or output hardware's channel count or sample rate, the audio engine stops,
    /// uninitializes itself, and issues a configuration change notification."
    ///
    /// - Throws: AudioError.engineInitializationFailed if restart fails
    private func restartEngineIfNeeded() throws {
        // Check if engine needs restart
        // Note: AudioKit's AudioEngine may not expose isRunning directly
        // We rely on isInitialized flag and attempt start if needed
        guard isInitialized else {
            Log.logger(.audioEngine).error("Engine not initialized - cannot restart")
            throw AudioError.engineInitializationFailed(
                reason: "AudioKit engine was never initialized",
            )
        }

        // Attempt to start the engine
        // If already running, AudioKit should handle this gracefully
        do {
            try engine.start()
            Log.logger(.audioEngine).debug("AudioKit engine start called (may already be running)")
        } catch {
            Log.logger(.audioEngine).error("Failed to restart AudioKit engine: \(error.localizedDescription, privacy: .private)")
            throw AudioError.engineInitializationFailed(
                reason: "Failed to restart AudioKit engine after interruption: \(error.localizedDescription)",
            )
        }
    }

    // MARK: - Configuration Change Recovery

    private func observeConfigurationChanges() {
        let avEngine = engine.avEngine
        let engineIdentifier = ObjectIdentifier(avEngine)
        configurationChangeObserver = NotificationCenter.default.addObserver(
            forName: .AVAudioEngineConfigurationChange,
            object: avEngine,
            queue: nil
        ) { [weak self, engineIdentifier] notification in
            guard AVAudioEngineAdapter.isConfigurationChangeForEngine(
                notification,
                engineIdentifier: engineIdentifier
            ) else {
                return
            }

            Task { @MainActor [weak self] in
                guard let self else { return }
                // Capture transport before the debounce; the scheduler only
                // coalesces the subsequent graph restart.
                self.captureConfigurationChangeTransport()
                self.configurationRecoveryScheduler?.schedule()
            }
        }
    }

    /// Record the transport the engine was in when it stopped. The first
    /// capture of a notification burst is kept; later ones would only observe
    /// the already stopped graph.
    // Internal for deterministic contract tests.
    func captureConfigurationChangeTransport() {
        guard currentFile != nil, pendingConfigurationRecovery == nil else { return }
        pendingConfigurationRecovery = ConfigurationRecoverySnapshot(
            time: transportPosition(),
            wasPlaying: _isPlaying
        )
    }

    /// Restart the AudioKit graph after AVAudioEngine stopped for a hardware or
    /// route configuration change, then resume from the captured position only
    /// if playback was active. Route and interruption intent remain owned by
    /// StateCoordinator; a failure is surfaced once and not retried.
    // Internal for deterministic contract tests; production notifications
    // still enter through the debounced observer above.
    func recoverAfterConfigurationChange() {
        // A failure has already been reported through the recovery handler.
        try? performConfigurationRecovery()
    }

    private func performConfigurationRecovery() throws {
        // Without a captured transport there is no stopped graph to rebuild:
        // a superseding command or an earlier rebuild already consumed it.
        guard let snapshot = pendingConfigurationRecovery else { return }
        pendingConfigurationRecovery = nil
        guard isInitialized, currentFile != nil else { return }

        let wasPlaying = snapshot.wasPlaying
        let capturedTime = min(max(0, snapshot.time), _duration)

        // A crossfade cannot survive the restart. As with pause or seek, the
        // source keeps ownership and the transition reports cancellation.
        cancelCrossfade(rearmSourceCompletion: false)
        invalidatePlaybackCompletion()
        activePlayer.stop()
        _isPlaying = false
        setTransportPosition(capturedTime)
        activePlayer.editStartTime = capturedTime

        do {
            try restartEngineIfNeeded()
        } catch {
            let detail = "reason=\(String(describing: type(of: error)))"
            configurationRecoveryFailureHandler?(
                .audioEngineConfigurationRecoveryFailed,
                detail
            )
            throw error
        }

        guard capturedTime < _duration else {
            // Nothing remains to render. Deliver the finish that the engine
            // stop may have discarded so the queue can advance.
            if wasPlaying {
                completionHandler?()
            }
            Log.logger(.audioEngine).info("AudioKit configuration recovery reached track end")
            return
        }

        if wasPlaying {
            armPlaybackCompletion(for: activePlayerSlot)
            activePlayer.play(from: capturedTime)
            _isPlaying = true
        }
        Log.logger(.audioEngine).info("Recovered AudioKit engine after configuration change")
    }

    /// A command that re-establishes the player schedule itself supersedes a
    /// pending rebuild and its captured transport.
    private func cancelPendingConfigurationRecovery() {
        configurationRecoveryScheduler?.cancel()
        pendingConfigurationRecovery = nil
    }

    // MARK: - Completion Handler

    /// Set a completion handler for when playback finishes
    public func setCompletionHandler(_ handler: @escaping () -> Void) {
        completionHandler = handler
    }

    private func cleanup() {
        crossfadeTask?.cancel()
        invalidatePlaybackCompletion()
        engine.stop()
    }

    private var activePlayerSlot: PlayerSlot {
        activePlayer === primaryPlayer ? .primary : .secondary
    }

    private var inactivePlayerSlot: PlayerSlot {
        inactivePlayer === primaryPlayer ? .primary : .secondary
    }

    private func armPlaybackCompletion(for slot: PlayerSlot) {
        invalidatePlaybackCompletion()
        let generation = UUID()
        playbackGeneration = generation

        let callback = Self.makeCompletionCallback(
            owner: self,
            generation: generation,
            slot: slot
        )

        switch slot {
        case .primary:
            primaryPlayer.completionHandler = callback
        case .secondary:
            secondaryPlayer.completionHandler = callback
        }
    }

    private func invalidatePlaybackCompletion() {
        playbackGeneration = nil
        pendingCompletion = nil
        primaryPlayer.completionHandler = nil
        secondaryPlayer.completionHandler = nil
    }

    private nonisolated static func makeCompletionCallback(
        owner: AudioKitEngineAdapter,
        generation: UUID,
        slot: PlayerSlot
    ) -> AVAudioNodeCompletionHandler {
        { [weak owner] in
            Task { @MainActor [weak owner] in
                owner?.handlePlaybackCompletion(generation: generation, slot: slot)
            }
        }
    }

    private func handlePlaybackCompletion(generation: UUID, slot: PlayerSlot) {
        guard playbackGeneration == generation else { return }
        // AVAudioEngine stops, discarding player schedules, before it reports
        // a configuration change or interruption. A callback observed while
        // the graph is stopped is not a natural finish; recovery or the next
        // play() reschedules from the recorded position under a new generation.
        guard engine.avEngine.isRunning else { return }
        guard activePlayerSlot == slot else {
            pendingCompletion = (generation, slot)
            return
        }

        deliverPlaybackCompletion(generation: generation)
    }

    private func deliverPlaybackCompletion(generation: UUID) {
        guard playbackGeneration == generation else { return }
        invalidatePlaybackCompletion()
        setTransportPosition(_duration)
        _isPlaying = false
        completionHandler?()
    }

    private func applyPlaybackRate(_ rate: Double) {
        let value = AUValue(rate)
        activePitch.rate = value
        inactivePitch.rate = value
        updateTimePitchBypass(rate: rate)
    }

    /// At unity rate a time-pitch unit passes samples through unchanged, so
    /// bypassing it makes the graph agree with the processing evidence. The
    /// node stays connected; only the effect is switched off.
    private func updateTimePitchBypass(rate: Double) {
        if rate == 1 {
            primaryPitch.bypass()
            secondaryPitch.bypass()
        } else {
            primaryPitch.start()
            secondaryPitch.start()
        }
    }

    var timePitchBypassForTesting: (primary: Bool, secondary: Bool) {
        (!primaryPitch.isStarted, !secondaryPitch.isStarted)
    }

    /// Fold user volume, each chain's gain stage and the crossfade weights
    /// into the player volumes. Outside a crossfade the inactive weight is 0.
    private func applyChainVolumes() {
        activePlayer.volume = chainVolume(gainStage: activeGainStage, weight: activeChainWeight) * transportFadeWeight
        inactivePlayer.volume = chainVolume(
            gainStage: crossfadeTargetGainStage ?? activeGainStage,
            weight: inactiveChainWeight
        )
    }

    private func chainVolume(gainStage: GainStagePlan, weight: AUValue) -> AUValue {
        AUValue(_volume) * Self.linearGain(for: gainStage) * weight
    }

    /// Player volume is a linear scalar that AudioKit amplifies above 1. Keep
    /// it within unity, as `AVAudioEngineAdapter` does: the player renders
    /// the plan's trim, which is never positive.
    static func linearGain(for gainStage: GainStagePlan) -> AUValue {
        pow(10, gainStage.trimDB / 20)
    }

    /// Transport position. While playing it is read from the active player;
    /// once the engine has stopped under the player, the last rendered
    /// observation stands in for the unavailable render time.
    private func transportPosition() -> TimeInterval {
        guard _isPlaying else { return _currentTime }
        guard activePlayer.playerTime != nil else {
            return lastRenderedPlaybackTime ?? _currentTime
        }
        let time = activePlayer.currentTime
        lastRenderedPlaybackTime = time
        return time
    }

    private func setTransportPosition(_ time: TimeInterval) {
        _currentTime = time
        lastRenderedPlaybackTime = nil
    }

    private func finishCrossfade(
        with file: AVAudioFile,
        generation: UUID
    ) {
        guard crossfadeGeneration == generation else { return }
        activePlayer.stop()
        swap(&activePlayer, &inactivePlayer)
        swap(&activePitch, &inactivePitch)
        activeGainStage = crossfadeTargetGainStage ?? activeGainStage
        crossfadeTargetGainStage = nil
        activeChainWeight = 1
        inactiveChainWeight = 0
        applyChainVolumes()
        currentFile = file
        inactiveFile = nil
        _duration = Double(file.length) / file.fileFormat.sampleRate
        setTransportPosition(0)
        crossfadeTask = nil
        crossfadeGeneration = nil

        if let pendingCompletion,
           pendingCompletion.generation == playbackGeneration,
           pendingCompletion.slot == activePlayerSlot {
            deliverPlaybackCompletion(generation: pendingCompletion.generation)
        }
    }

    private func performCrossfade(
        duration: TimeInterval,
        generation: UUID
    ) async throws {
        let steps = max(1, Int(duration / 0.02))
        let interval = duration / Double(steps)

        for step in 1 ... steps {
            guard !Task.isCancelled, crossfadeGeneration == generation else {
                throw CancellationError()
            }
            let progress = AUValue(step) / AUValue(steps)
            activeChainWeight = 1 - progress
            inactiveChainWeight = progress
            applyChainVolumes()
            try await crossfadeSleeper(Swift.Duration.seconds(max(interval, 0)))
        }
    }

    private func cancelCrossfade(rearmSourceCompletion: Bool) {
        guard crossfadeTask != nil || crossfadeGeneration != nil else { return }

        crossfadeTask?.cancel()
        crossfadeTask = nil
        crossfadeGeneration = nil
        // The outgoing chain kept its own gain throughout the ramp, so
        // dropping the target's gain restores the source level exactly.
        crossfadeTargetGainStage = nil
        inactivePlayer.stop()
        activeChainWeight = 1
        inactiveChainWeight = 0
        applyChainVolumes()
        inactiveFile = nil
        pendingNextURL = nil
        pendingCompletion = nil

        if rearmSourceCompletion, _isPlaying {
            armPlaybackCompletion(for: activePlayerSlot)
        } else {
            invalidatePlaybackCompletion()
        }
    }

    /// Ramp the transport weight over a few main-actor steps. Returns `false`
    /// when superseded (the fade generation moved on) or cancelled; a
    /// cancelled ramp restores the starting weight.
    @discardableResult
    private func rampTransportFade(to target: AUValue, generation: UUID) async -> Bool {
        let start = transportFadeWeight
        guard start != target else { return true }
        for step in 1 ... TransportFade.steps {
            do {
                try await transportFadeSleeper(TransportFade.stepDuration)
            } catch {
                if transportFadeGeneration == generation {
                    transportFadeWeight = start
                    applyChainVolumes()
                }
                return false
            }
            guard transportFadeGeneration == generation else { return false }
            transportFadeWeight = TransportFade.value(
                from: start,
                to: target,
                progress: Float(step) / Float(TransportFade.steps)
            )
            applyChainVolumes()
        }
        return true
    }

    func setTransportFadeSleeperForTesting(
        _ sleeper: @escaping @MainActor (Swift.Duration) async throws -> Void
    ) {
        transportFadeSleeper = sleeper
    }

    var activePlayerCountForTesting: Int {
        [primaryPlayer, secondaryPlayer].count(where: \.isPlaying)
    }

    var currentFileURLForTesting: URL? {
        currentFile?.url
    }

    var playerVolumesForTesting: (active: AUValue, inactive: AUValue) {
        (activePlayer.volume, inactivePlayer.volume)
    }

    /// Linear gain each chain contributes to the output: its player volume
    /// scaled by the shared mixer both chains render through.
    var chainOutputGainsForTesting: (active: Float, inactive: Float) {
        (activePlayer.volume * mixer.volume, inactivePlayer.volume * mixer.volume)
    }

    /// True when the active player holds no schedule, so it cannot render.
    var isActivePlayerStoppedForTesting: Bool {
        activePlayer.status == .stopped
    }

    var isEngineRunningForTesting: Bool {
        engine.avEngine.isRunning
    }

    /// Stops the underlying engine the way a hardware or route change does
    /// before AVAudioEngine posts its configuration-change notification.
    func stopEngineForTesting() {
        engine.stop()
    }

    func setCrossfadeSleeperForTesting(
        _ sleeper: @escaping @MainActor (Swift.Duration) async throws -> Void
    ) {
        crossfadeSleeper = sleeper
    }

}
