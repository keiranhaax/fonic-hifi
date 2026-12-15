//
//  AVAudioEngineAdapter.swift
//  Fonic HiFi
//
//  Created by Keiran on 5/27/25.
//

import AVFoundation
import Foundation
import OSLog
import Synchronization
#if canImport(Mach)
    import Mach
#endif

/// Main-actor callback used by the owning diagnostics surface when route
/// recovery cannot be completed. The adapter passes only a stable event kind
/// and privacy-safe detail; it never forwards URLs or localized error text.
public typealias ConfigurationRecoveryFailureHandler = @MainActor (
    PlaybackHealthEvent.Kind,
    String?
) -> Void

public struct ProcessMetricsSnapshot: Sendable, Equatable {
    public let cpuUsage: Float?
    public let residentMemoryBytes: Int64?

    public init(cpuUsage: Float?, residentMemoryBytes: Int64?) {
        self.cpuUsage = cpuUsage
        self.residentMemoryBytes = residentMemoryBytes
    }
}

/// Narrow boundary for process-level measurements used by engine diagnostics.
public protocol ProcessMetricsProviding: Sendable {
    func currentProcessMetrics() -> ProcessMetricsSnapshot
}

public struct MachProcessMetricsProvider: ProcessMetricsProviding {
    public init() {}

    public func currentProcessMetrics() -> ProcessMetricsSnapshot {
        #if canImport(Mach)
        var info = mach_task_basic_info()
        var count = mach_msg_type_number_t(MemoryLayout<mach_task_basic_info>.size) / 4
        let result = withUnsafeMutablePointer(to: &info) {
            $0.withMemoryRebound(to: integer_t.self, capacity: Int(count)) {
                task_info(
                    mach_task_self_,
                    task_flavor_t(MACH_TASK_BASIC_INFO),
                    $0,
                    &count
                )
            }
        }

        if result == KERN_SUCCESS {
            return ProcessMetricsSnapshot(
                cpuUsage: nil,
                residentMemoryBytes: Int64(info.resident_size)
            )
        }
        #endif

        return ProcessMetricsSnapshot(cpuUsage: nil, residentMemoryBytes: nil)
    }
}

/// Counts forward gaps in the render timeline delivered to the output tap.
/// A gap means main-mixer frames were never rendered, the observable signature
/// of a dropped render cycle. Player starvation renders silence without a gap
/// and is not visible here. Lock-free so the tap block never blocks, logs, or
/// allocates.
final class RenderDiscontinuityCounter: Sendable {
    private static let unknownSampleTime = AVAudioFramePosition.min

    private let count = Atomic<Int>(0)
    private let expectedSampleTime = Atomic<AVAudioFramePosition>(RenderDiscontinuityCounter.unknownSampleTime)
    private let isRecording: Atomic<Bool>

    /// - Parameter isRecording: whether buffers are recorded. The output tap
    ///   also runs for the over counter while processing is active, and
    ///   discontinuities are reported only while runtime monitoring is.
    init(isRecording: Bool = true) {
        self.isRecording = Atomic(isRecording)
    }

    /// Start or stop recording. Buffers skipped while stopped leave the
    /// expected position stale, so recording restarts on a fresh timeline.
    func setRecording(_ recording: Bool) {
        if recording, !isRecording.load(ordering: .relaxed) {
            resetTimeline()
        }
        isRecording.store(recording, ordering: .relaxed)
    }

    /// Record one tap buffer that starts at `sampleTime` on the render timeline.
    func record(sampleTime: AVAudioFramePosition, frameLength: AVAudioFramePosition) {
        guard isRecording.load(ordering: .relaxed) else { return }
        let expected = expectedSampleTime.load(ordering: .relaxed)
        if expected != Self.unknownSampleTime, sampleTime > expected {
            count.wrappingAdd(1, ordering: .relaxed)
        }
        expectedSampleTime.store(sampleTime &+ frameLength, ordering: .relaxed)
    }

    /// Forget the expected position, e.g. when an engine start re-bases the
    /// render timeline, so the next buffer cannot be misread as a gap.
    func resetTimeline() {
        expectedSampleTime.store(Self.unknownSampleTime, ordering: .relaxed)
    }

    func reset() {
        count.store(0, ordering: .relaxed)
        resetTimeline()
    }

    var value: Int {
        count.load(ordering: .relaxed)
    }
}

/// Native graph formats exposed only to the focused adapter regression tests.
/// The production graph remains owned by `AVAudioEngineAdapter`.
struct AudioChainFormatsForTesting {
    let primaryTimePitchInput: AVAudioFormat
    let primaryLimiterInput: AVAudioFormat
    let primaryGainInput: AVAudioFormat
    let secondaryTimePitchInput: AVAudioFormat
    let secondaryLimiterInput: AVAudioFormat
    let secondaryGainInput: AVAudioFormat
    let submixPrimaryInput: AVAudioFormat
    let submixSecondaryInput: AVAudioFormat
    let eqInput: AVAudioFormat
}

struct AudioNodeConnectionForTesting: Equatable {
    let destination: ObjectIdentifier
    let bus: Int
}

struct AudioChainTopologyForTesting {
    let primaryPlayerNode: ObjectIdentifier
    let primaryTimePitchNode: ObjectIdentifier
    let primaryLimiterNode: ObjectIdentifier
    let primaryGainNode: ObjectIdentifier
    let secondaryPlayerNode: ObjectIdentifier
    let secondaryTimePitchNode: ObjectIdentifier
    let secondaryLimiterNode: ObjectIdentifier
    let secondaryGainNode: ObjectIdentifier
    let submixNode: ObjectIdentifier
    let eqNode: ObjectIdentifier
    let mainMixerNode: ObjectIdentifier

    let primaryPlayerOutputs: [AudioNodeConnectionForTesting]
    let primaryTimePitchOutputs: [AudioNodeConnectionForTesting]
    let primaryLimiterOutputs: [AudioNodeConnectionForTesting]
    let primaryGainOutputs: [AudioNodeConnectionForTesting]
    let secondaryPlayerOutputs: [AudioNodeConnectionForTesting]
    let secondaryTimePitchOutputs: [AudioNodeConnectionForTesting]
    let secondaryLimiterOutputs: [AudioNodeConnectionForTesting]
    let secondaryGainOutputs: [AudioNodeConnectionForTesting]
    let submixOutputs: [AudioNodeConnectionForTesting]
    let eqOutputs: [AudioNodeConnectionForTesting]
}

/// One chain's peak limiter as its node reports it, for the focused adapter
/// regression tests.
struct PeakLimiterStateForTesting: Equatable {
    let isBypassed: Bool
    let attackTime: AUValue
    let releaseTime: AUValue
    let maximumReleaseTime: AUValue
    let preGainDB: AUValue
}

/// AVAudioEngine-based implementation of AudioEngineService for standard audio formats
@MainActor
public final class AVAudioEngineAdapter: NSObject, AudioEngineService {
    // MARK: - Properties

    /// The underlying AVAudioEngine
    private let engine = AVAudioEngine()

    /// Primary player node for audio playback
    private let primaryPlayerNode = AVAudioPlayerNode()

    /// Secondary player node for gapless playback
    private let secondaryPlayerNode = AVAudioPlayerNode()

    /// Primary time pitch node for playback rate adjustment
    private let primaryTimePitchNode = AVAudioUnitTimePitch()

    /// Secondary time pitch node for gapless playback
    private let secondaryTimePitchNode = AVAudioUnitTimePitch()

    /// Independent per-chain gain stages. ReplayGain and crossfade ramps must
    /// not share the master submix volume, otherwise one chain can attenuate
    /// the other while both are rendered.
    private let primaryGainNode = AVAudioMixerNode()
    private let secondaryGainNode = AVAudioMixerNode()

    /// Per-chain peak limiters between time-pitch and the gain node. Each one
    /// stays connected and bypassed, a measured sample-identical passthrough
    /// with no delay, unless its chain's track is boosted.
    private let primaryLimiterNode = PeakLimiter.makeNode()
    private let secondaryLimiterNode = PeakLimiter.makeNode()

    /// The boost each chain's limiter renders, in dB; 0 keeps it bypassed.
    /// A node can lag this while an engagement change waits for its chain to
    /// fall silent.
    private var primaryLimiterBoostDB: Float = 0
    private var secondaryLimiterBoostDB: Float = 0
    /// Lookahead clears per chain, which the focused tests observe.
    private var limiterResetCounts = (primary: 0, secondary: 0)
    #if DEBUG
        private var hasLoggedLimiterConfiguration = false
        private var hasLoggedEngagedLimiter = false
    #endif

    /// 10-band parametric equalizer
    private let eqNode = AVAudioUnitEQ(numberOfBands: EqualizerConfiguration.engineBandCount)

    /// Submix node for combining both player chains before EQ
    private let submixNode = AVAudioMixerNode()

    /// Current EQ configuration
    private var eqConfiguration = EqualizerConfiguration.default

    /// Whether EQ processing is enabled
    public private(set) var isEQEnabled = false

    /// Whether the EQ node is currently in the audio graph
    private var isEQInGraph = true

    /// One format is used by every processing stage between the player nodes
    /// and the main mixer. The main mixer remains the single SRC boundary to
    /// the hardware output format.
    private var activeChainFormat: AVAudioFormat?

    /// Tracks which player is currently active (true = primary)
    private var isPrimaryActive = true

    /// Whether a next track has been prepared for gapless playback
    public private(set) var hasNextPrepared = false

    /// Current playback rate (1.0 = normal speed)
    public private(set) var currentPlaybackRate: Double = 1.0

    /// Current audio file being played
    private var audioFile: AVAudioFile?

    /// Total number of frames in the current file
    private var totalFrames: AVAudioFramePosition = 0

    /// Absolute source frame where the active player's current schedule begins.
    ///
    /// `AVAudioPlayerNode.playerTime(forNodeTime:)` reports time relative to the
    /// scheduled segment, so a seek must retain its source-frame base.
    private var scheduledStartFrame: AVAudioFramePosition = 0 {
        // A new schedule base invalidates a position observed on the old one.
        didSet { lastRenderedPlaybackFrame = nil }
    }

    /// Last absolute source frame read from the rendering player.
    /// AVAudioEngine stops before it reports a configuration change or
    /// interruption, after which the player has no render time; transport
    /// falls back to this observation rather than to the schedule's start.
    private var lastRenderedPlaybackFrame: AVAudioFramePosition?

    private struct PreparedGaplessTransition {
        let url: URL
        let file: AVAudioFile
        let sourceGeneration: UUID
        let nextGeneration: UUID
        let nextPlayerIsPrimary: Bool
        let boundaryHostTime: UInt64
        /// When the armed chain starts: the boundary less the overlap, shifted
        /// by the two chains' latency difference.
        let startHostTime: UInt64
        /// Seconds before the boundary at which the armed chain starts and
        /// the overlap ramp runs; zero for a plain gapless boundary.
        let overlap: TimeInterval
        /// Gain stage of the incoming track, applied to the armed chain.
        let targetGainStage: GainStagePlan
    }

    private var playbackGeneration: UUID?
    private var preparedTransition: PreparedGaplessTransition?
    private var unconsumedPreparedURL: URL?
    /// Generation of an armed incoming chain that finished before the source
    /// boundary committed it.
    private var earlyCompletedIncomingGeneration: UUID?

    /// The plan the active chain renders: what `applyGainStage` received,
    /// less any boost this graph cannot render.
    private var activeGainStage: GainStagePlan = .unity
    /// The headroom setting. While it is on, the crossfade and the overlap
    /// ramp weight the chains with the amplitude-safe curve, so the mix
    /// never exceeds the louder chain; while it is off, with equal power.
    private var headroomEnabled = false
    private var crossfadeTask: Task<Void, Error>?
    private var crossfadeGeneration: UUID?
    private var crossfadeSourceGeneration: UUID?
    private var crossfadeTargetGeneration: UUID?
    private var crossfadeTargetFile: AVAudioFile?
    private var crossfadeTargetGainStage: GainStagePlan = .unity
    private var crossfadeTargetCompleted = false
    private var crossfadeSleeper: @MainActor (Swift.Duration) async throws -> Void = {
        try await Task.sleep(for: $0)
    }

    /// Main-actor task that waits for an armed overlap window to open and
    /// then runs the transition ramp across it.
    private var overlapRampTask: Task<Void, Never>?
    /// Generation of the armed transition whose overlap ramp has taken its
    /// first step (`overlapRampOwnsChainGains`).
    private var overlapRampGeneration: UUID?
    private var overlapSleeper: @MainActor (Swift.Duration) async throws -> Void = {
        try await Task.sleep(for: $0)
    }

    /// Identity of the transport fade in progress. A play, pause, seek, load,
    /// stop, or crossfade replaces it, which stops the superseded ramp.
    private var transportFadeGeneration: UUID?
    /// The generation of the latest pause fade: a limiter change waits behind
    /// it and supersedes any other fade.
    private var pauseFadeGeneration: UUID?
    private var transportFadeSleeper: @MainActor (Swift.Duration) async throws -> Void = {
        try await Task.sleep(for: $0)
    }

    /// Starts the engine; a test replaces it to make the start fail.
    private var engineStarter: @MainActor (AVAudioEngine) throws -> Void = {
        try $0.start()
    }

    /// Formats the processing chain refuses to connect; set only by tests.
    private var rejectsChainFormatForTesting: ((AVAudioFormat) -> Bool)?

    /// True when pause() suspended a node that still owns its unrendered schedule.
    /// A resume must not schedule the file again because doing so appends a second
    /// copy of the track behind the paused segment.
    private var isSuspendedWithPendingSchedule = false

    /// Absolute source frame observed at pause while the node's render clock
    /// catches up after resume. This is an observation floor only; it never
    /// changes the scheduled segment or playback generation.
    private var suspendedPlaybackFrame: AVAudioFramePosition?

    // Progress updates are handled by AudioEngineFacade's ProgressTimerManager
    // No local timer needed

    /// Current playback state
    private var playbackState: PlaybackState = .idle

    private let processMetricsProvider: any ProcessMetricsProviding

    private let logger = Log.logger(.audioEngine)

    /// Completion handler for when playback finishes
    private var completionHandler: (() -> Void)?

    /// Performance metrics collector
    private let renderDiscontinuities = RenderDiscontinuityCounter(isRecording: false)

    /// Samples above full scale at the main mixer's output for the sounding
    /// track. Reset at load and at transition commit, not on seek.
    private let outputOvers = OutputOverCounter()

    /// Whether runtime diagnostics monitoring is active. The output tap is
    /// installed while this is true or processing is active, and a track is
    /// loaded (`updateOutputTap()`).
    private var isRuntimeMonitoringActive = false

    /// Coalesces configuration-change bursts before restarting the graph.
    private var configurationRecoveryScheduler: EngineConfigurationChangeRecoveryScheduler?

    /// Observer for route or hardware changes that stop this engine.
    private var configurationChangeObserver: NSObjectProtocol?

    private let configurationRecoveryFailureHandler: ConfigurationRecoveryFailureHandler?
    private var pendingConfigurationRecoveryFrame: AVAudioFramePosition?
    private var pendingConfigurationRecoveryWasPlaying: Bool?
    private var outputTapInstalled = false

    // MARK: - Initialization

    public init(
        processMetricsProvider: any ProcessMetricsProviding = MachProcessMetricsProvider(),
        configurationRecoveryFailureHandler: ConfigurationRecoveryFailureHandler? = nil
    ) throws {
        self.processMetricsProvider = processMetricsProvider
        self.configurationRecoveryFailureHandler = configurationRecoveryFailureHandler
        super.init()
        configurationRecoveryScheduler = EngineConfigurationChangeRecoveryScheduler { [weak self] in
            self?.recoverAfterConfigurationChange()
        }
        try setupEngine()
        observeConfigurationChanges()
    }

    // MARK: - AudioEngineService Implementation

    public var currentTime: TimeInterval {
        get async {
            guard let file = audioFile else { return 0 }

            let absoluteFrame = currentAbsolutePlaybackFrame()
            let visibleFrame: AVAudioFramePosition
            if let suspendedPlaybackFrame {
                // With no schedule at all (a failed rebuild) the recorded
                // frame is the position itself, not a floor to catch up to.
                if !isSuspendedWithPendingSchedule,
                   playbackGeneration != nil,
                   absoluteFrame >= suspendedPlaybackFrame {
                    self.suspendedPlaybackFrame = nil
                    visibleFrame = absoluteFrame
                } else {
                    visibleFrame = suspendedPlaybackFrame
                }
            } else {
                visibleFrame = absoluteFrame
            }

            return Double(visibleFrame) / file.processingFormat.sampleRate
        }
    }

    private func currentAbsolutePlaybackFrame() -> AVAudioFramePosition {
        guard audioFile != nil else { return 0 }

        let activePlayer = isPrimaryActive ? primaryPlayerNode : secondaryPlayerNode
        guard let renderTime = activePlayer.lastRenderTime,
              let playerTime = activePlayer.playerTime(forNodeTime: renderTime)
        else {
            // No render time: the schedule has not started rendering, or the
            // engine stopped under the player.
            return lastRenderedPlaybackFrame ?? Self.absolutePlaybackFrame(
                scheduledStartFrame: scheduledStartFrame,
                nodeSampleTime: 0,
                totalFrames: totalFrames
            )
        }

        let frame = Self.absolutePlaybackFrame(
            scheduledStartFrame: scheduledStartFrame,
            nodeSampleTime: playerTime.sampleTime,
            totalFrames: totalFrames
        )
        lastRenderedPlaybackFrame = frame
        return frame
    }

    public var duration: TimeInterval {
        get async {
            guard let file = audioFile else { return 0 }
            return Double(file.length) / file.processingFormat.sampleRate
        }
    }

    public var isPlaying: Bool {
        get async {
            let activePlayer = isPrimaryActive ? primaryPlayerNode : secondaryPlayerNode
            return activePlayer.isPlaying
        }
    }

    public var volume: Float {
        get async {
            primaryPlayerNode.volume
        }
    }

    public var audioFormat: AudioFormat? {
        get async {
            guard let url = audioFile?.url else { return nil }
            return AudioFormat.from(url: url) ?? .unknown
        }
    }

    public var isBitPerfect: Bool {
        get async {
            // Check if sample rates match and no processing is applied
            guard let file = audioFile else { return false }
            let outputFormat = engine.outputNode.outputFormat(forBus: 0)

            // The rendered plan is graded, not the request: a positive request
            // that renders at unity leaves the samples unchanged.
            return file.processingFormat.sampleRate == outputFormat.sampleRate &&
                primaryPlayerNode.volume == 1.0 &&
                activeGainStage.isUnity &&
                !hasAudioProcessing()
        }
    }

    public func playbackFormatEvidence() async -> AudioEngineFormatEvidence? {
        let outputFormat = engine.outputNode.outputFormat(forBus: 0)
        return AudioEngineFormatEvidence(
            isTrackLoaded: audioFile != nil,
            loadedSampleRate: audioFile?.processingFormat.sampleRate,
            loadedChannelCount: audioFile.map { Int($0.processingFormat.channelCount) },
            engineOutputSampleRate: outputFormat.sampleRate > 0 ? outputFormat.sampleRate : nil,
            engineOutputChannelCount: outputFormat.channelCount > 0 ? Int(outputFormat.channelCount) : nil,
            hasEngineProcessing: hasAudioProcessing(),
            appliedGainDB: activeGainStage.appliedDB,
            limiterEngaged: activeGainStage.limiterEngaged,
            headroomDB: activeGainStage.headroomDB,
            gainLimit: activeGainStage.limit,
            crossfadeActive: crossfadeGeneration != nil || overlapRampOwnsChainGains,
            outputOvers: audioFile == nil ? nil : outputOvers.summary(isCounting: outputTapInstalled)
        )
    }

    public func load(url: URL) async throws {
        await unloadTrack()
        renderDiscontinuities.reset()
        isSuspendedWithPendingSchedule = false
        suspendedPlaybackFrame = nil
        pendingConfigurationRecoveryFrame = nil
        pendingConfigurationRecoveryWasPlaying = nil

        // Only a file that cannot be opened is the track's fault; queue
        // navigation steps over a track that fails this way.
        let file: AVAudioFile
        do {
            file = try AVAudioFile(forReading: url)
        } catch {
            updateOutputTap()
            throw AudioError.decodingFailed(reason: error.localizedDescription)
        }
        audioFile = file

        // Store total frames for duration calculation
        totalFrames = file.length
        scheduledStartFrame = 0

        do {
            try reconnectPlayerNodesIfNeeded(for: file.processingFormat)
        } catch is ProcessingGraphUnavailable {
            updateOutputTap()
            throw AudioError.engineInitializationFailed(reason: "The processing graph could not be rebuilt")
        } catch {
            // The graph rejected this file's processing format and still
            // carries the previous one: the track's fault, so queue
            // navigation steps over it.
            updateOutputTap()
            let format = file.processingFormat
            throw AudioError.unsupportedFormat("\(Int(format.sampleRate)) Hz, \(format.channelCount) channels")
        }

        do {
            // Connect player node if needed
            if !engine.isRunning {
                try startEngine()
            }
        } catch {
            // The graph carries the file's format; the engine did not start.
            // That is not the track's fault, so it must not mark a healthy
            // track unplayable.
            updateOutputTap()
            throw AudioError.engineInitializationFailed(reason: error.localizedDescription)
        }
        beginOutputTrack()

        playbackState = .idle
    }

    public func play() async throws {
        guard let file = audioFile else {
            throw AudioError.fileNotFound(URL(fileURLWithPath: ""))
        }

        let activePlayer = isPrimaryActive ? primaryPlayerNode : secondaryPlayerNode

        // A play that lands during a pause fade (a fast pause/play tap)
        // supersedes the pause: the node never stopped, so bring the gain
        // back instead of scheduling the file a second time.
        if transportFadeGeneration != nil, activePlayer.isPlaying {
            // A limiter change that waited behind the superseded pause lands
            // now, under its own fade from the current level.
            if activeLimiterAwaitsChange {
                transportFadeGeneration = nil
                if await applyLimiterBoost(limiterBoostDB(primary: isPrimaryActive)) {
                    return
                }
            }
            let generation = UUID()
            transportFadeGeneration = generation
            await rampActiveGain(to: linearGain(for: activeGainStage), generation: generation)
            if transportFadeGeneration == generation {
                transportFadeGeneration = nil
            }
            return
        }

        // Audio session is managed by AudioSessionManager, not here

        // The graph stopped under a captured or suspended transport: a route or
        // hardware change whose debounced rebuild has not run yet, an
        // interruption, or a failed rebuild, which leaves a recorded position
        // with no schedule. The stop discarded the player's schedule, so
        // rebuild from the recorded position now instead of resuming an empty
        // node or restarting the track.
        if pendingConfigurationRecoveryWasPlaying != nil
            || (suspendedPlaybackFrame != nil && (!engine.isRunning || playbackGeneration == nil)) {
            pendingConfigurationRecoveryWasPlaying = true
            configurationRecoveryScheduler?.cancel()
            let fadeGeneration = UUID()
            transportFadeGeneration = fadeGeneration
            activeGainNode.outputVolume = 0
            do {
                try performConfigurationRecovery()
            } catch {
                transportFadeGeneration = nil
                throw error
            }
            await rampActiveGain(to: linearGain(for: activeGainStage), generation: fadeGeneration)
            if transportFadeGeneration == fadeGeneration {
                transportFadeGeneration = nil
            }
            return
        }

        // Start playback
        if !engine.isRunning {
            try startEngine()
        }

        // A paused player still owns the unrendered remainder of its schedule.
        // Re-scheduling here would append another copy of the current file and
        // reset any source-frame base established by a seek.
        if isSuspendedWithPendingSchedule,
           playbackGeneration != nil,
           scheduledStartFrame <= totalFrames {
            // Paused at the end (a seek there): nothing remains to render, so
            // resuming finishes the track as a natural completion does.
            guard scheduledStartFrame < totalFrames else {
                settleAtTrackEnd(wasPlaying: true)
                return
            }
            // Resume fades the chain back in from the silence the pause left.
            let fadeGeneration = UUID()
            transportFadeGeneration = fadeGeneration
            activeGainNode.outputVolume = 0
            try activePlayer.playAudio()
            isSuspendedWithPendingSchedule = false
            playbackState = await .playing(currentTime: currentTime, duration: duration)
            await rampActiveGain(to: linearGain(for: activeGainStage), generation: fadeGeneration)
            if transportFadeGeneration == fadeGeneration {
                transportFadeGeneration = nil
            }
            return
        }

        let generation = UUID()
        playbackGeneration = generation
        crossfadeTask?.cancel()
        crossfadeTask = nil
        crossfadeGeneration = nil
        transportFadeGeneration = nil
        invalidateArmedInactivePlayer()
        isSuspendedWithPendingSchedule = false
        suspendedPlaybackFrame = nil
        scheduledStartFrame = 0
        activeGainNode.outputVolume = linearGain(for: activeGainStage)
        inactiveGainNode.outputVolume = 0
        activePlayer.scheduleFile(
            file,
            at: nil,
            completionCallbackType: .dataPlayedBack,
            completionHandler: Self.makeCompletionCallback(owner: self, generation: generation)
        )

        try activePlayer.playAudio()

        playbackState = await .playing(currentTime: currentTime, duration: duration)

        // Progress timer is managed by AudioEngineFacade
        renderDiscontinuities.reset()
    }

    public func pause() async {
        cancelCrossfade(rearmSourceCompletion: true)
        cancelOverlapRamp()
        // Fade the chain out before the node stops rendering, so the pause
        // lands on silence. A play, seek, load, stop, or crossfade during the
        // fade supersedes the pause, which then stands down.
        let fadeGeneration = UUID()
        transportFadeGeneration = fadeGeneration
        pauseFadeGeneration = fadeGeneration
        let faded = await rampActiveGain(to: 0, generation: fadeGeneration)
        guard faded, transportFadeGeneration == fadeGeneration else { return }
        transportFadeGeneration = nil
        let activePlayer = isPrimaryActive ? primaryPlayerNode : secondaryPlayerNode
        let hasPendingSchedule = audioFile != nil && playbackGeneration != nil
        // While a configuration recovery is pending the stopped player has no
        // render time; the captured position is authoritative.
        let pausedFrame = suspendedPlaybackFrame ?? pendingConfigurationRecoveryFrame ?? currentAbsolutePlaybackFrame()
        isSuspendedWithPendingSchedule = hasPendingSchedule
        if hasPendingSchedule {
            suspendedPlaybackFrame = pausedFrame
        } else if audioFile == nil {
            suspendedPlaybackFrame = nil
        }
        // A loaded file with no schedule keeps any recorded frame: after a
        // failed rebuild it is the position the next play() rebuilds from.
        // A pause that lands between a configuration change and its debounced
        // recovery (for example route loss) must not be resumed by that rebuild.
        if pendingConfigurationRecoveryWasPlaying != nil {
            pendingConfigurationRecoveryWasPlaying = false
        }
        invalidateArmedInactivePlayer()
        activePlayer.pause()
        applyLimiterState(primary: isPrimaryActive, reset: false)
        updateOutputTap()
        playbackState = await .paused(currentTime: currentTime, duration: duration)
        // Progress timer is managed by AudioEngineFacade
    }

    public func stop() async {
        await unloadTrack()
        engine.stop()
        updateOutputTap()
        renderDiscontinuities.reset()
        outputOvers.reset()
    }

    private func unloadTrack() async {
        cancelCrossfade(rearmSourceCompletion: false)
        transportFadeGeneration = nil
        // Stop both players
        primaryPlayerNode.stop()
        secondaryPlayerNode.stop()
        playbackState = .stopped
        // Progress timer is managed by AudioEngineFacade

        // Reset position and gapless state
        audioFile = nil
        totalFrames = 0
        scheduledStartFrame = 0
        preparedTransition = nil
        unconsumedPreparedURL = nil
        playbackGeneration = nil
        hasNextPrepared = false
        isPrimaryActive = true
        activeGainStage = .unity
        primaryGainNode.outputVolume = 1
        secondaryGainNode.outputVolume = 0
        bypassLimiters()
        isSuspendedWithPendingSchedule = false
        suspendedPlaybackFrame = nil
        pendingConfigurationRecoveryFrame = nil
        pendingConfigurationRecoveryWasPlaying = nil
    }

    public func seek(to time: TimeInterval) async throws {
        transportFadeGeneration = nil
        guard let file = audioFile else {
            throw AudioError.invalidSeekPosition(time)
        }

        cancelCrossfade(rearmSourceCompletion: false)
        let activePlayer = isPrimaryActive ? primaryPlayerNode : secondaryPlayerNode
        let wasPlaying = activePlayer.isPlaying

        // Calculate frame position
        let sampleRate = file.processingFormat.sampleRate
        let fileDuration = Double(file.length) / sampleRate
        guard sampleRate > 0,
              !time.isNaN,
              time >= 0
        else {
            throw AudioError.invalidSeekPosition(time)
        }
        // A seek to or past the end (a scrubber dragged fully right, or
        // +infinity) finishes the track rather than being rejected, as the
        // AudioKit adapter does.
        let framePosition = time < fileDuration ? AVAudioFramePosition(time * sampleRate) : file.length
        guard framePosition >= 0 else {
            throw AudioError.invalidSeekPosition(time)
        }

        // Stop current playback only after validation so a rejected seek does
        // not destroy the currently scheduled segment.
        activePlayer.stop()
        let inactivePlayer = isPrimaryActive ? secondaryPlayerNode : primaryPlayerNode
        inactivePlayer.stop()
        reapplyLimiterState()
        updateOutputTap()
        preparedTransition = nil
        unconsumedPreparedURL = nil
        hasNextPrepared = false
        isSuspendedWithPendingSchedule = false
        suspendedPlaybackFrame = nil
        // The seek target supersedes a position captured for a pending
        // configuration recovery.
        pendingConfigurationRecoveryFrame = nil

        guard framePosition < file.length else {
            activeGainNode.outputVolume = linearGain(for: activeGainStage)
            inactiveGainNode.outputVolume = 0
            settleAtTrackEnd(wasPlaying: wasPlaying)
            return
        }

        // Create new segment
        let framesToPlay = file.length - framePosition

        // Schedule segment
        let generation = UUID()
        playbackGeneration = generation
        scheduledStartFrame = framePosition
        activeGainNode.outputVolume = linearGain(for: activeGainStage)
        inactiveGainNode.outputVolume = 0
        activePlayer.scheduleSegment(
            file,
            startingFrame: framePosition,
            // A file longer than the frame count type holds plays only to the clamp.
            frameCount: AVAudioFrameCount(clamping: framesToPlay),
            at: nil,
            completionCallbackType: .dataPlayedBack,
            completionHandler: Self.makeCompletionCallback(owner: self, generation: generation)
        )

        // Resume if was playing
        if wasPlaying {
            try activePlayer.playAudio()
        } else {
            isSuspendedWithPendingSchedule = true
            suspendedPlaybackFrame = framePosition
        }
    }

    public func setVolume(_ volume: Float) async {
        // Apply volume to both players
        let clampedVolume = max(0.0, min(1.0, volume))
        primaryPlayerNode.volume = clampedVolume
        secondaryPlayerNode.volume = clampedVolume
    }

    /// The engine-level configuration is not rendered here: rate, gain, EQ
    /// and transitions arrive through their own calls. Only the headroom
    /// setting is kept, because it chooses the transitions' curve.
    public func configure(with configuration: AudioEngineConfiguration) async throws {
        headroomEnabled = configuration.headroomEnabled
    }

    /// Arms a gapless boundary at unity: without a plan for the next track,
    /// the current track's would boost or trim the wrong one.
    public func prepareNext(url: URL) async {
        await armTransition(url: url, overlap: 0, gainStage: .unity)
    }

    public func scheduleTransition(to url: URL, overlap: TimeInterval, gainStage: GainStagePlan) async {
        await armTransition(url: url, overlap: overlap, gainStage: gainStage)
    }

    /// Arm the inactive chain to start at the render boundary (gapless) or
    /// `overlap` seconds before it. With an overlap the armed chain starts
    /// silent and a main-actor ramp fades the two chains across the window
    /// (`TransitionPlanner.transitionWeights`); the source's completion then
    /// commits the chain swap exactly as a gapless boundary does.
    private func armTransition(url: URL, overlap: TimeInterval, gainStage: GainStagePlan) async {
        cancelOverlapRamp()
        // Get the inactive player for gapless preparation
        let inactivePlayer = isPrimaryActive ? secondaryPlayerNode : primaryPlayerNode

        // Arming never starts the engine: a stale arm after stop(), or one
        // that lands while a configuration change has stopped the graph, must
        // not restart an idle engine. With no render time the next track is
        // only prepared; load, play and recovery own the restart.
        do {
            // Load the next file
            let file = try AVAudioFile(forReading: url)

            inactivePlayer.stop()
            hasNextPrepared = true
            let targetGainStage = renderableGainStage(gainStage, for: file)
            configureIncomingLimiter(boostDB: targetGainStage.boostDB, for: file)

            guard let sourceFile = audioFile,
                  let sourceGeneration = playbackGeneration,
                  let renderTime = (isPrimaryActive ? primaryPlayerNode : secondaryPlayerNode).lastRenderTime,
                  let playerTime = (isPrimaryActive ? primaryPlayerNode : secondaryPlayerNode)
                    .playerTime(forNodeTime: renderTime)
            else {
                logger.debug(
                    "Prepared next track without render-boundary scheduling; normal transition fallback remains active"
                )
                return
            }

            guard !formatsDiffer(sourceFile.processingFormat, file.processingFormat) else {
                logger.info(
                    "Prepared next track uses a different processing format; using an honest non-gapless fallback"
                )
                return
            }

            let currentSourceFrame = Self.absolutePlaybackFrame(
                scheduledStartFrame: scheduledStartFrame,
                nodeSampleTime: playerTime.sampleTime,
                totalFrames: sourceFile.length
            )
            let remainingFrames = max(0, sourceFile.length - currentSourceFrame)
            let delay = Self.gaplessBoundaryDelay(
                remainingFrames: remainingFrames,
                sampleRate: sourceFile.processingFormat.sampleRate,
                playbackRate: currentPlaybackRate
            )
            let overlapSeconds = Self.armedOverlap(
                requested: overlap,
                sourceRemaining: delay,
                incomingDuration: Self.gaplessBoundaryDelay(
                    remainingFrames: file.length,
                    sampleRate: file.processingFormat.sampleRate,
                    playbackRate: currentPlaybackRate
                )
            )
            guard let startDelay = latencyAlignedStartDelay(delay - overlapSeconds) else { return }
            let boundaryHostTime = renderTime.hostTime &+ AVAudioTime.hostTime(forSeconds: delay)
            let startHostTime = renderTime.hostTime &+ AVAudioTime.hostTime(forSeconds: startDelay)
            let nextGeneration = UUID()

            inactivePlayer.scheduleFile(
                file,
                at: nil,
                completionCallbackType: .dataPlayedBack,
                completionHandler: Self.makeCompletionCallback(
                    owner: self,
                    generation: nextGeneration
                )
            )
            inactiveGainNode.outputVolume = overlapSeconds > 0 ? 0 : linearGain(for: targetGainStage)
            try inactivePlayer.playAudio(at: AVAudioTime(hostTime: startHostTime))

            preparedTransition = PreparedGaplessTransition(
                url: url,
                file: file,
                sourceGeneration: sourceGeneration,
                nextGeneration: nextGeneration,
                nextPlayerIsPrimary: !isPrimaryActive,
                boundaryHostTime: boundaryHostTime,
                startHostTime: startHostTime,
                overlap: overlapSeconds,
                targetGainStage: targetGainStage
            )
            if overlapSeconds > 0 {
                startOverlapRamp(generation: nextGeneration, startDelay: startDelay, duration: overlapSeconds)
            }
            logger.debug(
                """
                Armed next track: overlap=\(overlapSeconds, privacy: .public) \
                file=\(url.lastPathComponent, privacy: .private(mask: .hash))
                """
            )
        } catch {
            logger.error("Failed to prepare next track: \(error.localizedDescription, privacy: .private)")
            preparedTransition = nil
            hasNextPrepared = false
        }
    }

    public func invalidatePreparedTransition() async {
        invalidateArmedInactivePlayer()
    }

    /// The armed handover's overlap. An arm falls back to the normal
    /// transition, and this reads `nil`, when the source has not started or
    /// has no render time to place the boundary against, or when the next
    /// track's processing format differs.
    public var armedTransitionOverlap: TimeInterval? {
        get async { preparedTransition?.overlap }
    }

    public func consumePreparedTransition(to url: URL) async -> PreparedTrackTransition {
        guard unconsumedPreparedURL == url, audioFile?.url == url else {
            return .none
        }
        unconsumedPreparedURL = nil
        return .renderBoundary
    }

    public var metricsAvailability: AudioMetricsAvailability {
        .partial
    }

    /// AVAudioEngine exposes route/format/latency and, while runtime
    /// monitoring is active, render-timeline discontinuities observed by the
    /// main-mixer tap (reported as underruns). It does not expose decoder
    /// latency, buffer fill, dropped frames, player starvation, or process CPU.
    public func availableMetrics() async -> AudioMetrics? {
        let processMetrics = processMetricsProvider.currentProcessMetrics()
        guard let cpuUsage = processMetrics.cpuUsage,
              let residentMemoryBytes = processMetrics.residentMemoryBytes else {
            // A partial process provider cannot support the full snapshot
            // contract. Returning nil keeps EngineMetricsCollector from
            // turning unavailable values into fabricated zeros.
            return nil
        }
        let outputFormat = engine.outputNode.outputFormat(forBus: 0)
        let streamDescription = outputFormat.streamDescription.pointee
        let sampleRate = outputFormat.sampleRate
        let channelCount = Int(outputFormat.channelCount)
        let bitDepth = Int(streamDescription.mBitsPerChannel)
        let bufferSize = Int(audioSessionBufferFrames(sampleRate: sampleRate))
        let renderLatency = AVAudioSession.sharedInstance().outputLatency

        return AudioMetrics(
            engineMetricsAvailability: .partial,
            cpuUsage: cpuUsage,
            memoryUsage: residentMemoryBytes,
            bufferUnderruns: renderDiscontinuities.value,
            decodingLatency: 0,
            bufferFillLevel: 0,
            droppedFrames: 0,
            renderLatency: renderLatency,
            timestamp: Date(),
            sampleRate: sampleRate,
            bitDepth: bitDepth,
            channelCount: channelCount,
            engineType: AudioEngineType.avAudioEngine.rawValue,
            audioFormat: audioFile?.url.pathExtension.lowercased() ?? "unknown",
            isBitPerfect: await isBitPerfect,
            bufferSize: bufferSize
        )
    }

    // MARK: - Private Methods

    private func setupEngine() throws {
        // Attach primary chain nodes
        engine.attach(primaryPlayerNode)
        engine.attach(primaryTimePitchNode)

        // Attach secondary chain nodes for gapless playback
        engine.attach(secondaryPlayerNode)
        engine.attach(secondaryTimePitchNode)

        engine.attach(primaryLimiterNode)
        engine.attach(secondaryLimiterNode)
        engine.attach(primaryGainNode)
        engine.attach(secondaryGainNode)
        updateTimePitchBypass()

        // Attach EQ and submix nodes
        engine.attach(submixNode)
        engine.attach(eqNode)

        // Connect chains to mixer
        let format = engine.outputNode.outputFormat(forBus: 0)

        // Keep one initial format constant for both gapless chains and the
        // output topology. The first loaded file will replace this format
        // with its processing format before it is scheduled.
        try connectProcessingChain(format: format)
        activeChainFormat = format
        primaryGainNode.outputVolume = 1
        secondaryGainNode.outputVolume = 0

        // Configure EQ bands with standard frequencies
        configureEQBands()
    }

    /// Insert EQ node into the audio graph
    private func insertEQIntoGraph() throws {
        guard !isEQInGraph else { return }
        let format = activeChainFormat ?? engine.outputNode.outputFormat(forBus: 0)
        engine.disconnectNodeOutput(submixNode)
        do {
            try engine.connectNode(submixNode, to: eqNode, format: format)
            try engine.connectNode(eqNode, to: engine.mainMixerNode, format: format)
        } catch {
            engine.disconnectNodeOutput(submixNode)
            engine.disconnectNodeOutput(eqNode)
            do {
                try engine.connectNode(submixNode, to: engine.mainMixerNode, format: format)
            } catch {
                logger.fault(
                    "Failed to restore EQ bypass graph: \(error.localizedDescription, privacy: .private)"
                )
            }
            throw error
        }
        isEQInGraph = true
        logger.debug("EQ node inserted into audio graph")
    }

    /// Remove EQ node from the audio graph for true bit-perfect bypass
    private func removeEQFromGraph() throws {
        guard isEQInGraph else { return }
        let format = activeChainFormat ?? engine.outputNode.outputFormat(forBus: 0)
        engine.disconnectNodeOutput(submixNode)
        engine.disconnectNodeOutput(eqNode)
        do {
            try engine.connectNode(submixNode, to: engine.mainMixerNode, format: format)
        } catch {
            engine.disconnectNodeOutput(submixNode)
            do {
                try engine.connectNode(submixNode, to: eqNode, format: format)
                try engine.connectNode(eqNode, to: engine.mainMixerNode, format: format)
            } catch {
                logger.fault(
                    "Failed to restore EQ processing graph: \(error.localizedDescription, privacy: .private)"
                )
            }
            throw error
        }
        isEQInGraph = false
        logger.debug("EQ node removed from audio graph for bit-perfect bypass")
    }

    /// Configure EQ bands with standard audiophile frequencies
    /// Uses shelf filters for edge bands (32 Hz, 16 kHz) for smoother response
    private func configureEQBands() {
        let frequencies: [Float] = [32, 64, 125, 250, 500, 1000, 2000, 4000, 8000, 16000]

        for (index, freq) in frequencies.enumerated() {
            eqNode.bands[index].frequency = freq
            eqNode.bands[index].bandwidth = 1.0
            eqNode.bands[index].gain = 0
            eqNode.bands[index].bypass = true // Start bypassed (EQ disabled)

            // Shelf filters on the edge bands; the preamp model reads the same mapping
            eqNode.bands[index].filterType = EqualizerConfiguration.bandShape(at: index).filterType
        }
    }

    private func startEngine() throws {
        if !engine.isRunning {
            try engineStarter(engine)
            renderDiscontinuities.resetTimeline()
            #if DEBUG
                logLimiterConfigurationOnce()
            #endif
        }
    }

    /// Stop and clear any future render scheduled on the inactive gapless node.
    /// This is required before a fresh schedule and whenever playback pauses;
    /// an absolute host-time schedule is not cancelled by pausing the active
    /// node alone.
    private func invalidateArmedInactivePlayer() {
        let hadOverlap = (preparedTransition?.overlap ?? 0) > 0
        cancelOverlapRamp()
        let inactivePlayer = isPrimaryActive ? secondaryPlayerNode : primaryPlayerNode
        inactivePlayer.stop()
        inactivePlayer.volume = primaryPlayerNode.volume
        inactiveGainNode.outputVolume = 0
        if hadOverlap, transportFadeGeneration == nil {
            activeGainNode.outputVolume = linearGain(for: activeGainStage)
        }
        preparedTransition = nil
        unconsumedPreparedURL = nil
        hasNextPrepared = false
    }

    private func observeConfigurationChanges() {
        let engineIdentifier = ObjectIdentifier(engine)
        configurationChangeObserver = NotificationCenter.default.addObserver(
            forName: .AVAudioEngineConfigurationChange,
            object: engine,
            queue: nil
        ) { [weak self, engineIdentifier] notification in
            guard Self.isConfigurationChangeForEngine(
                notification,
                engineIdentifier: engineIdentifier
            ) else {
                return
            }

            Task { @MainActor [weak self] in
                guard let self else { return }
                // Capture transport before the debounce gives the route a
                // chance to invalidate player render time. The scheduler only
                // coalesces the subsequent graph rebuild.
                self.captureConfigurationChangeTransport()
                self.configurationRecoveryScheduler?.schedule()
            }
        }
    }

    /// Record the transport the engine was in when it stopped. The first
    /// capture of a notification burst is kept; later ones would only observe
    /// the already stopped graph. A seek drops the captured position but not
    /// the playing intent, so a later notification does not capture again.
    // Internal for deterministic contract tests.
    func captureConfigurationChangeTransport() {
        guard audioFile != nil, pendingConfigurationRecoveryWasPlaying == nil else { return }
        pendingConfigurationRecoveryFrame = currentAbsolutePlaybackFrame()
        pendingConfigurationRecoveryWasPlaying = playbackState.isPlaying
    }

    nonisolated static func isConfigurationChangeForEngine(
        _ notification: Notification,
        engineIdentifier: ObjectIdentifier
    ) -> Bool {
        guard let notificationObject = notification.object as AnyObject? else {
            return false
        }
        return ObjectIdentifier(notificationObject) == engineIdentifier
    }

    /// Restart the existing graph after AVAudioEngine stopped for a hardware
    /// or route configuration change. Capture the source frame before touching
    /// the graph, then install one fresh generation for only the unrendered
    /// remainder. Route and interruption intent remain owned by StateCoordinator.
    // Internal for deterministic contract tests; production notifications
    // still enter through the debounced observer above.
    func recoverAfterConfigurationChange() {
        // A failure has already been reported through the recovery handler.
        try? performConfigurationRecovery()
    }

    private func performConfigurationRecovery() throws {
        guard let file = audioFile else { return }

        let wasPlaying = pendingConfigurationRecoveryWasPlaying ?? playbackState.isPlaying
        let capturedFrame = min(
            max(
                0,
                pendingConfigurationRecoveryFrame
                    ?? suspendedPlaybackFrame
                    ?? currentAbsolutePlaybackFrame()
            ),
            totalFrames
        )
        pendingConfigurationRecoveryFrame = nil
        pendingConfigurationRecoveryWasPlaying = nil
        let remainingFrames = totalFrames - capturedFrame
        let recoveryGeneration = UUID()

        do {
            // A crossfade or an armed overlap cannot survive the restart. As
            // with pause or seek, the source keeps ownership, a crossfade
            // reports cancellation, and the source chain returns to its gain.
            cancelCrossfade(rearmSourceCompletion: false)
            invalidateArmedInactivePlayer()
            primaryPlayerNode.stop()
            secondaryPlayerNode.stop()

            // The hardware format may have changed under the main mixer; the
            // output tap is reinstalled against the restarted graph.
            removeOutputTap()
            try reconnectPlayerNodesIfNeeded(for: file.processingFormat)
            engine.prepare()
            try startEngine()
            reapplyLimiterState()
            updateOutputTap()

            guard remainingFrames > 0 else {
                logger.info("AVAudioEngine configuration recovery reached track end")
                // Nothing remains to render. Playing transport delivers the
                // finish that the engine stop may have discarded, so the queue
                // can advance; paused transport stays paused at the end.
                settleAtTrackEnd(wasPlaying: wasPlaying)
                return
            }

            let activePlayer = isPrimaryActive ? primaryPlayerNode : secondaryPlayerNode
            playbackGeneration = recoveryGeneration
            scheduledStartFrame = capturedFrame
            suspendedPlaybackFrame = capturedFrame
            isSuspendedWithPendingSchedule = !wasPlaying
            activePlayer.scheduleSegment(
                file,
                startingFrame: capturedFrame,
                // A file longer than the frame count type holds plays only to the clamp.
                frameCount: AVAudioFrameCount(clamping: remainingFrames),
                at: nil,
                completionCallbackType: .dataPlayedBack,
                completionHandler: Self.makeCompletionCallback(
                    owner: self,
                    generation: recoveryGeneration
                )
            )

            if wasPlaying {
                try activePlayer.playAudio()
                isSuspendedWithPendingSchedule = false
            }

            let recoveredTime = Double(capturedFrame) / file.processingFormat.sampleRate
            let recoveredDuration = Double(totalFrames) / file.processingFormat.sampleRate
            playbackState = wasPlaying
                ? .playing(currentTime: recoveredTime, duration: recoveredDuration)
                : .paused(currentTime: recoveredTime, duration: recoveredDuration)
            logger.info("Recovered AVAudioEngine after configuration change")
        } catch {
            playbackGeneration = nil
            isSuspendedWithPendingSchedule = false
            suspendedPlaybackFrame = capturedFrame
            playbackState = .paused(
                currentTime: Double(capturedFrame) / file.processingFormat.sampleRate,
                duration: Double(totalFrames) / file.processingFormat.sampleRate
            )
            let detail = "reason=\(String(describing: type(of: error)))"
            configurationRecoveryFailureHandler?(
                .audioEngineConfigurationRecoveryFailed,
                detail
            )
            logger.error(
                "Failed to recover AVAudioEngine after configuration change: \(error.localizedDescription, privacy: .private)"
            )
            throw error
        }
    }

    /// Leave the transport at the end of the track with nothing scheduled.
    /// Playing transport finishes as a natural completion does. Paused
    /// transport keeps an empty schedule under its own generation, so it stays
    /// paused at the end and the next play() finishes the track instead of
    /// replaying it.
    private func settleAtTrackEnd(wasPlaying: Bool) {
        scheduledStartFrame = totalFrames
        if wasPlaying {
            isSuspendedWithPendingSchedule = false
            suspendedPlaybackFrame = nil
            playbackGeneration = nil
            playbackState = .stopped
            completionHandler?()
        } else {
            playbackGeneration = UUID()
            isSuspendedWithPendingSchedule = true
            suspendedPlaybackFrame = totalFrames
        }
    }

    private func reconnectPlayerNodesIfNeeded(for fileFormat: AVAudioFormat) throws {
        let requiresReconnect = activeChainFormat.map {
            formatsDiffer($0, fileFormat)
        } ?? true

        guard requiresReconnect else { return }

        let wasRunning = engine.isRunning
        if wasRunning {
            engine.stop()
        }

        let previousFormat = activeChainFormat
        disconnectProcessingChain()
        do {
            try connectProcessingChain(format: fileFormat)
            activeChainFormat = fileFormat
            applyEQPreamp()
        } catch {
            // A graph rebuild must not leave playback disconnected. Restore
            // the previous topology before surfacing the original failure.
            disconnectProcessingChain()
            var restoredPreviousFormat = false
            if let previousFormat {
                do {
                    try connectProcessingChain(format: previousFormat)
                    activeChainFormat = previousFormat
                    restoredPreviousFormat = true
                } catch {
                    logger.fault(
                        "Failed to roll back AVAudioEngine processing graph: \(error.localizedDescription, privacy: .private)"
                    )
                }
            }
            if wasRunning {
                try? startEngine()
            }
            // A graph that still carries the previous format rejected this
            // one; a graph that carries none is the engine's failure.
            guard restoredPreviousFormat else { throw ProcessingGraphUnavailable() }
            throw error
        }

        logger.debug(
            """
            Reconnected player nodes for file format:
            sampleRate=\(fileFormat.sampleRate, privacy: .public)
            channels=\(fileFormat.channelCount, privacy: .public)
            """
        )
        // Callers start the engine afterwards, so a start failure is never
        // mistaken for a format the graph rejected.
        reapplyLimiterState()
    }

    /// The processing graph could not be connected at any format.
    private struct ProcessingGraphUnavailable: Error {}

    /// Thrown by the test-only format rejection.
    private struct ChainFormatRejectedForTesting: Error {}

    /// Connect every processing stage using one explicit chain format. The
    /// main mixer performs the only sample-rate conversion to hardware.
    private func connectProcessingChain(format: AVAudioFormat) throws {
        if let rejectsChainFormatForTesting, rejectsChainFormatForTesting(format) {
            throw ChainFormatRejectedForTesting()
        }
        try engine.connectNode(primaryPlayerNode, to: primaryTimePitchNode, format: format)
        try engine.connectNode(primaryTimePitchNode, to: primaryLimiterNode, format: format)
        try engine.connectNode(primaryLimiterNode, to: primaryGainNode, format: format)
        try engine.connectNode(primaryGainNode, to: submixNode, format: format)

        try engine.connectNode(secondaryPlayerNode, to: secondaryTimePitchNode, format: format)
        try engine.connectNode(secondaryTimePitchNode, to: secondaryLimiterNode, format: format)
        try engine.connectNode(secondaryLimiterNode, to: secondaryGainNode, format: format)
        try engine.connectNode(secondaryGainNode, to: submixNode, format: format)

        if isEQInGraph {
            try engine.connectNode(submixNode, to: eqNode, format: format)
            try engine.connectNode(eqNode, to: engine.mainMixerNode, format: format)
        } else {
            try engine.connectNode(submixNode, to: engine.mainMixerNode, format: format)
        }
    }

    /// Disconnect the full graph before reconnecting it at a new processing
    /// format. Taps on the main mixer are unaffected by these output edges.
    private func disconnectProcessingChain() {
        engine.disconnectNodeOutput(primaryPlayerNode)
        engine.disconnectNodeOutput(primaryTimePitchNode)
        engine.disconnectNodeOutput(primaryLimiterNode)
        engine.disconnectNodeOutput(primaryGainNode)
        engine.disconnectNodeOutput(secondaryPlayerNode)
        engine.disconnectNodeOutput(secondaryTimePitchNode)
        engine.disconnectNodeOutput(secondaryLimiterNode)
        engine.disconnectNodeOutput(secondaryGainNode)
        engine.disconnectNodeOutput(submixNode)
        engine.disconnectNodeOutput(eqNode)
    }

    private func formatsDiffer(_ lhs: AVAudioFormat, _ rhs: AVAudioFormat) -> Bool {
        lhs.sampleRate != rhs.sampleRate ||
            lhs.channelCount != rhs.channelCount ||
            lhs.commonFormat != rhs.commonFormat ||
            lhs.isInterleaved != rhs.isInterleaved
    }

    var activeChainFormatForTesting: AVAudioFormat? {
        activeChainFormat
    }

    /// Linear main-mixer volume, which carries the EQ preamp.
    var mainMixerOutputVolumeForTesting: Float {
        engine.mainMixerNode.outputVolume
    }

    var processingChainFormatsForTesting: AudioChainFormatsForTesting {
        AudioChainFormatsForTesting(
            primaryTimePitchInput: primaryTimePitchNode.inputFormat(forBus: 0),
            primaryLimiterInput: primaryLimiterNode.inputFormat(forBus: 0),
            primaryGainInput: primaryGainNode.inputFormat(forBus: 0),
            secondaryTimePitchInput: secondaryTimePitchNode.inputFormat(forBus: 0),
            secondaryLimiterInput: secondaryLimiterNode.inputFormat(forBus: 0),
            secondaryGainInput: secondaryGainNode.inputFormat(forBus: 0),
            submixPrimaryInput: submixNode.inputFormat(forBus: 0),
            submixSecondaryInput: submixNode.inputFormat(forBus: 1),
            eqInput: eqNode.inputFormat(forBus: 0)
        )
    }

    var processingChainTopologyForTesting: AudioChainTopologyForTesting {
        AudioChainTopologyForTesting(
            primaryPlayerNode: ObjectIdentifier(primaryPlayerNode),
            primaryTimePitchNode: ObjectIdentifier(primaryTimePitchNode),
            primaryLimiterNode: ObjectIdentifier(primaryLimiterNode),
            primaryGainNode: ObjectIdentifier(primaryGainNode),
            secondaryPlayerNode: ObjectIdentifier(secondaryPlayerNode),
            secondaryTimePitchNode: ObjectIdentifier(secondaryTimePitchNode),
            secondaryLimiterNode: ObjectIdentifier(secondaryLimiterNode),
            secondaryGainNode: ObjectIdentifier(secondaryGainNode),
            submixNode: ObjectIdentifier(submixNode),
            eqNode: ObjectIdentifier(eqNode),
            mainMixerNode: ObjectIdentifier(engine.mainMixerNode),
            primaryPlayerOutputs: outputConnectionsForTesting(from: primaryPlayerNode),
            primaryTimePitchOutputs: outputConnectionsForTesting(from: primaryTimePitchNode),
            primaryLimiterOutputs: outputConnectionsForTesting(from: primaryLimiterNode),
            primaryGainOutputs: outputConnectionsForTesting(from: primaryGainNode),
            secondaryPlayerOutputs: outputConnectionsForTesting(from: secondaryPlayerNode),
            secondaryTimePitchOutputs: outputConnectionsForTesting(from: secondaryTimePitchNode),
            secondaryLimiterOutputs: outputConnectionsForTesting(from: secondaryLimiterNode),
            secondaryGainOutputs: outputConnectionsForTesting(from: secondaryGainNode),
            submixOutputs: outputConnectionsForTesting(from: submixNode),
            eqOutputs: outputConnectionsForTesting(from: eqNode)
        )
    }

    private func outputConnectionsForTesting(
        from node: AVAudioNode
    ) -> [AudioNodeConnectionForTesting] {
        engine.outputConnectionPoints(for: node, outputBus: 0).compactMap { point in
            guard let destination = point.node else { return nil }
            return AudioNodeConnectionForTesting(
                destination: ObjectIdentifier(destination),
                bus: Int(point.bus)
            )
        }
    }

    private func hasAudioProcessing() -> Bool {
        // Check if any effects or processing nodes are active
        // Time pitch node is active if rate is not 1.0
        // EQ and either gain/crossfade stage are active processing paths.
        !limiterNode(primary: isPrimaryActive).bypass ||
            currentPlaybackRate != 1.0 ||
            isEQEnabled ||
            !activeGainStage.isUnity ||
            crossfadeGeneration != nil ||
            overlapRampOwnsChainGains
    }

    // Progress timer functionality moved to AudioEngineFacade's ProgressTimerManager
    // This eliminates race conditions and centralizes progress updates

    /// Monitoring is off by default in Release. It installs the output tap
    /// even on the unprocessed path, and turns discontinuity recording on.
    public func setRuntimeMonitoringActive(_ isActive: Bool) {
        isRuntimeMonitoringActive = isActive
        updateOutputTap()
    }

    /// The one decision for the main-mixer output tap. The tap runs while a
    /// track is loaded and either monitoring or processing is active, so the
    /// unprocessed path in Release stays tap-free. Re-evaluated wherever
    /// either can change: gain, EQ, playback rate, crossfade start, finish
    /// and cancel, transition commit, monitoring, load, and stop.
    private func updateOutputTap() {
        renderDiscontinuities.setRecording(isRuntimeMonitoringActive)
        if audioFile != nil, isRuntimeMonitoringActive || hasAudioProcessing() {
            installOutputTap()
        } else {
            removeOutputTap()
        }
    }

    /// A new track is sounding (load or a committed transition): its overs
    /// count from zero. A seek continues the same track's count.
    private func beginOutputTrack() {
        outputOvers.reset()
        updateOutputTap()
    }

    private func installOutputTap() {
        guard !outputTapInstalled else { return }
        let format = engine.mainMixerNode.outputFormat(forBus: 0)
        renderDiscontinuities.resetTimeline()

        do {
            try engine.mainMixerNode.installAudioTap(
                onBus: 0,
                bufferSize: 1024,
                format: format,
                tapProvider: Self.makeOutputTap(
                    discontinuities: renderDiscontinuities,
                    overs: outputOvers
                )
            )
            outputTapInstalled = true
        } catch {
            logger.warning(
                "Output tap is unavailable; overs and discontinuities are not counted: \(error.localizedDescription, privacy: .private)"
            )
        }
    }

    private func removeOutputTap() {
        guard outputTapInstalled else { return }
        engine.mainMixerNode.removeTap(onBus: 0)
        outputTapInstalled = false
    }

    var isOutputTapInstalledForTesting: Bool {
        outputTapInstalled
    }

    func recordOutputBufferForTesting(_ buffer: AVReadOnlyAudioPCMBuffer) {
        outputOvers.record(buffer)
    }

    var isEngineRunningForTesting: Bool {
        engine.isRunning
    }

    /// Stops the engine the way a hardware or route change does before
    /// AVAudioEngine posts its configuration-change notification.
    func stopEngineForTesting() {
        engine.stop()
    }

    func setEngineStarterForTesting(_ starter: @escaping @MainActor (AVAudioEngine) throws -> Void) {
        engineStarter = starter
    }

    func setChainFormatRejectionForTesting(_ rejects: @escaping (AVAudioFormat) -> Bool) {
        rejectsChainFormatForTesting = rejects
    }

    /// AVAudioEngine allows one tap per bus, so this one tap feeds both
    /// counters: overs on every buffer, discontinuities while monitoring
    /// (the counter's recording gate). It never allocates, logs, or publishes
    /// state per buffer. Internal for the tap-placement contract test.
    nonisolated static func makeOutputTap(
        discontinuities: RenderDiscontinuityCounter,
        overs: OutputOverCounter
    ) -> @Sendable (AVReadOnlyAudioPCMBuffer, AVAudioTime) -> Void {
        { buffer, when in
            overs.record(buffer)
            guard when.isSampleTimeValid else {
                discontinuities.resetTimeline()
                return
            }
            discontinuities.record(
                sampleTime: when.sampleTime,
                frameLength: AVAudioFramePosition(buffer.frameLength)
            )
        }
    }

    static func gaplessBoundaryDelay(
        remainingFrames: AVAudioFramePosition,
        sampleRate: Double,
        playbackRate: Double
    ) -> TimeInterval {
        guard remainingFrames > 0, sampleRate > 0, playbackRate > 0 else {
            return 0
        }
        return Double(remainingFrames) / sampleRate / playbackRate
    }

    /// The overlap an armed transition renders: what was asked for, within the
    /// source's remaining time, and at most half the incoming track. The
    /// incoming chain then keeps at least as much again after the boundary,
    /// so its own completion arrives after the commit has handed it over.
    static func armedOverlap(
        requested: TimeInterval,
        sourceRemaining: TimeInterval,
        incomingDuration: TimeInterval
    ) -> TimeInterval {
        min(max(0, requested), max(0, sourceRemaining), max(0, incomingDuration) / 2)
    }

    static func absolutePlaybackFrame(
        scheduledStartFrame: AVAudioFramePosition,
        nodeSampleTime: AVAudioFramePosition,
        totalFrames: AVAudioFramePosition
    ) -> AVAudioFramePosition {
        guard totalFrames > 0 else { return 0 }

        let startFrame = min(max(0, scheduledStartFrame), totalFrames)
        let relativeFrame = max(0, nodeSampleTime)
        let (absoluteFrame, overflowed) = startFrame.addingReportingOverflow(relativeFrame)
        guard !overflowed else { return totalFrames }
        return min(absoluteFrame, totalFrames)
    }

    private func audioSessionBufferFrames(sampleRate: Double) -> AVAudioFrameCount {
        let duration = AVAudioSession.sharedInstance().ioBufferDuration
        return AVAudioFrameCount(max(duration * sampleRate, 0))
    }

    private var activeGainNode: AVAudioMixerNode {
        isPrimaryActive ? primaryGainNode : secondaryGainNode
    }

    private var inactiveGainNode: AVAudioMixerNode {
        isPrimaryActive ? secondaryGainNode : primaryGainNode
    }

    private func linearGain(for plan: GainStagePlan) -> Float {
        // AVAudioMixerNode outputVolume is a linear scalar in a documented
        // 0...1 range: the gain node renders the plan's trim, which is never
        // positive. Boost belongs to the chain's limiter.
        pow(10, plan.trimDB / 20)
    }

    /// The plan a chain renders for `file`: its limiter takes the boost,
    /// except for layouts wider than stereo, where the unit misbehaves and
    /// only the trim is rendered.
    private func renderableGainStage(_ plan: GainStagePlan, for file: AVAudioFile?) -> GainStagePlan {
        guard plan.limiterEngaged,
              let channelCount = file?.processingFormat.channelCount,
              channelCount > PeakLimiter.maximumBoostChannelCount
        else {
            return plan
        }
        return plan.withoutBoost(.channelLayout)
    }

    /// Each chain has a peak limiter that renders a plan's boost.
    public var supportsPositiveGain: Bool {
        true
    }

    // MARK: - Playback Rate

    /// Set the playback rate (0.5 to 2.0, where 1.0 is normal speed)
    public func setPlaybackRate(_ rate: Double) async {
        let clampedRate = max(0.5, min(2.0, rate))
        // Apply to both time pitch nodes for consistent gapless behavior
        primaryTimePitchNode.rate = Float(clampedRate)
        secondaryTimePitchNode.rate = Float(clampedRate)
        currentPlaybackRate = clampedRate
        updateTimePitchBypass()
        updateOutputTap()
    }

    /// At unity rate a time-pitch unit passes samples through unchanged, so
    /// bypassing it makes the graph agree with `hasAudioProcessing()`. The
    /// node stays attached: topology and gapless scheduling are untouched.
    private func updateTimePitchBypass() {
        let transparent = currentPlaybackRate == 1.0
        primaryTimePitchNode.bypass = transparent
        secondaryTimePitchNode.bypass = transparent
    }

    var timePitchBypassForTesting: (primary: Bool, secondary: Bool) {
        (primaryTimePitchNode.bypass, secondaryTimePitchNode.bypass)
    }

    public func applyGainStage(_ plan: GainStagePlan) async {
        activeGainStage = renderableGainStage(plan, for: audioFile)
        updateOutputTap()
        // An engagement change on a sounding chain fades the gain node itself
        // and ends at the new trim.
        let gainNodeFaded = await applyLimiterBoost(activeGainStage.boostDB)
        // The limiter's state is part of the tap rule.
        updateOutputTap()
        // A crossfade or an overlap ramp weights the chain and renders the
        // new plan at its next step.
        guard crossfadeGeneration == nil, !overlapRampOwnsChainGains, !gainNodeFaded else { return }
        activeGainNode.outputVolume = linearGain(for: activeGainStage)
    }

    /// Render a bounded transition on the two independent player chains,
    /// weighted by `TransitionPlanner.transitionWeights`. The transition UUID
    /// is separate from each player schedule generation, so a late callback
    /// from an abandoned target cannot commit queue state or replace the
    /// source track.
    public func crossfade(
        to url: URL,
        duration: TimeInterval,
        playbackRate: Double,
        gainStage: GainStagePlan
    ) async throws {
        try Task.checkCancellation()
        guard let sourceFile = audioFile else {
            try await load(url: url)
            await setPlaybackRate(playbackRate)
            await applyGainStage(gainStage)
            try await play()
            return
        }

        cancelCrossfade(rearmSourceCompletion: true)
        transportFadeGeneration = nil

        let targetFile = try AVAudioFile(forReading: url)
        guard !formatsDiffer(sourceFile.processingFormat, targetFile.processingFormat) else {
            // A crossfade between incompatible processing formats cannot be
            // rendered by this graph. Keep the transition honest and use the
            // established load/restart path instead.
            try await load(url: url)
            await setPlaybackRate(playbackRate)
            await applyGainStage(gainStage)
            try await play()
            return
        }

        let sourceGeneration = playbackGeneration
        let targetGeneration = UUID()
        let transitionGeneration = UUID()
        let inactivePlayer = isPrimaryActive ? secondaryPlayerNode : primaryPlayerNode

        inactivePlayer.stop()
        inactivePlayer.volume = primaryPlayerNode.volume
        inactiveGainNode.outputVolume = 0
        configureIncomingLimiter(boostDB: renderableGainStage(gainStage, for: targetFile).boostDB, for: targetFile)
        inactivePlayer.scheduleFile(
            targetFile,
            at: nil,
            completionCallbackType: .dataPlayedBack,
            completionHandler: Self.makeCompletionCallback(owner: self, generation: targetGeneration)
        )
        try inactivePlayer.playAudio()

        currentPlaybackRate = max(0.5, min(2.0, playbackRate))
        primaryTimePitchNode.rate = Float(currentPlaybackRate)
        secondaryTimePitchNode.rate = Float(currentPlaybackRate)
        updateTimePitchBypass()
        let targetGainStage = renderableGainStage(gainStage, for: targetFile)
        activeGainNode.outputVolume = linearGain(for: activeGainStage)
        inactiveGainNode.outputVolume = 0
        crossfadeSourceGeneration = sourceGeneration
        crossfadeTargetGeneration = targetGeneration
        crossfadeTargetFile = targetFile
        crossfadeTargetGainStage = targetGainStage
        crossfadeTargetCompleted = false
        crossfadeGeneration = transitionGeneration
        isSuspendedWithPendingSchedule = false
        suspendedPlaybackFrame = nil
        updateOutputTap()

        if duration <= 0 {
            finishCrossfade(generation: transitionGeneration)
            return
        }

        let boundedDuration = max(0, duration)
        let task = Task { @MainActor in
            try await performCrossfade(duration: boundedDuration, generation: transitionGeneration)
        }
        crossfadeTask = task
        do {
            try await withTaskCancellationHandler {
                try await task.value
            } onCancel: {
                task.cancel()
            }
            try Task.checkCancellation()
            guard crossfadeGeneration == transitionGeneration else { throw CancellationError() }
            finishCrossfade(generation: transitionGeneration)
        } catch {
            if crossfadeGeneration == transitionGeneration {
                cancelCrossfade(rearmSourceCompletion: true)
            }
            throw error
        }
    }

    private func performCrossfade(duration: TimeInterval, generation: UUID) async throws {
        let stepDuration = min(0.05, max(duration, 0.001))
        let steps = max(1, Int(ceil(duration / stepDuration)))

        for step in 1 ... steps {
            guard !Task.isCancelled, crossfadeGeneration == generation else {
                throw CancellationError()
            }

            let progress = min(1, Double(step) / Double(steps))
            let weights = TransitionPlanner.transitionWeights(progress: progress, amplitudeSafe: headroomEnabled)
            activeGainNode.outputVolume = linearGain(for: activeGainStage) * weights.source
            inactiveGainNode.outputVolume = linearGain(for: crossfadeTargetGainStage) * weights.target

            try await crossfadeSleeper(.milliseconds(Int(stepDuration * 1_000)))
        }
    }

    private func finishCrossfade(generation: UUID) {
        guard crossfadeGeneration == generation,
              let targetFile = crossfadeTargetFile,
              let targetGeneration = crossfadeTargetGeneration else { return }

        let sourcePlayer = isPrimaryActive ? primaryPlayerNode : secondaryPlayerNode
        sourcePlayer.stop()
        isPrimaryActive.toggle()
        audioFile = targetFile
        totalFrames = targetFile.length
        scheduledStartFrame = 0
        playbackGeneration = targetGeneration
        // A position captured for a pending configuration recovery belongs to
        // the outgoing file.
        pendingConfigurationRecoveryFrame = nil
        activeGainStage = crossfadeTargetGainStage
        activeGainNode.outputVolume = linearGain(for: activeGainStage)
        inactiveGainNode.outputVolume = 0
        preparedTransition = nil
        unconsumedPreparedURL = nil
        hasNextPrepared = false
        crossfadeTask = nil
        crossfadeGeneration = nil
        crossfadeSourceGeneration = nil
        crossfadeTargetGeneration = nil
        crossfadeTargetFile = nil
        crossfadeTargetGainStage = .unity
        beginOutputTrack()
        let targetCompleted = crossfadeTargetCompleted
        crossfadeTargetCompleted = false
        playbackState = .playing(
            currentTime: 0,
            duration: Double(targetFile.length) / targetFile.processingFormat.sampleRate
        )
        if targetCompleted {
            playbackState = .stopped
            playbackGeneration = nil
            completionHandler?()
        }
    }

    private func cancelCrossfade(rearmSourceCompletion: Bool) {
        guard crossfadeTask != nil || crossfadeGeneration != nil else { return }
        crossfadeTask?.cancel()
        crossfadeTask = nil
        crossfadeGeneration = nil
        crossfadeTargetFile = nil
        crossfadeSourceGeneration = nil
        crossfadeTargetGeneration = nil
        crossfadeTargetGainStage = .unity
        crossfadeTargetCompleted = false
        let inactivePlayer = isPrimaryActive ? secondaryPlayerNode : primaryPlayerNode
        inactivePlayer.stop()
        activeGainNode.outputVolume = linearGain(for: activeGainStage)
        inactiveGainNode.outputVolume = 0
        if !rearmSourceCompletion {
            playbackGeneration = nil
        }
        updateOutputTap()
    }

    // MARK: - Equalizer

    /// Whether this engine supports EQ processing
    public var supportsEQ: Bool {
        get async { true }
    }

    /// Apply an equalizer configuration to the audio output
    /// Uses true bypass (removes EQ node from graph) when disabled for bit-perfect playback
    public func applyEQ(_ configuration: EqualizerConfiguration) async throws {
        if configuration.isEnabled {
            // Ensure EQ is in the graph
            if !isEQInGraph {
                try insertEQIntoGraph()
            }

            eqConfiguration = configuration
            isEQEnabled = true
            for (index, band) in configuration.bands.enumerated() where index < EqualizerConfiguration.engineBandCount {
                eqNode.bands[index].frequency = band.frequency
                eqNode.bands[index].bandwidth = band.bandwidth
                eqNode.bands[index].gain = band.gain
                eqNode.bands[index].bypass = false
            }

            applyEQPreamp()
        } else {
            // Remove EQ from graph for true bit-perfect bypass
            if isEQInGraph {
                try removeEQFromGraph()
            }
            eqConfiguration = configuration
            isEQEnabled = false
            engine.mainMixerNode.outputVolume = 1.0  // Reset to unity
        }

        let enabledState = configuration.isEnabled ? "enabled" : "disabled"
        let presetName = LogPrivacy.truncated(configuration.presetName ?? "Custom", limit: 32)
        logger.debug("EQ \(enabledState, privacy: .public) with preset: \(presetName, privacy: .private)")
        updateOutputTap()
    }

    /// Scale the main mixer so the enabled EQ's combined curve peaks at or
    /// below 0 dB at the processing chain's sample rate. The chain rate changes
    /// with the loaded file, so a reconnect at a new format reapplies it.
    private func applyEQPreamp() {
        guard isEQEnabled else { return }
        let preamp = activeChainFormat.map { eqConfiguration.preampGain(sampleRate: $0.sampleRate) }
            ?? eqConfiguration.preampGain
        engine.mainMixerNode.outputVolume = pow(10, preamp / 20)
    }

    // MARK: - Completion Handler

    /// Set a completion handler for when playback finishes
    public func setCompletionHandler(_ handler: @escaping () -> Void) {
        completionHandler = handler
    }

    private func startOverlapRamp(generation: UUID, startDelay: TimeInterval, duration: TimeInterval) {
        overlapRampTask?.cancel()
        overlapRampTask = Task { @MainActor [weak self] in
            guard let self else { return }
            do {
                try await overlapSleeper(.milliseconds(Int((max(0, startDelay) * 1_000).rounded())))
            } catch {
                return
            }
            await performOverlapRamp(generation: generation, duration: duration)
        }
    }

    private func cancelOverlapRamp() {
        overlapRampTask?.cancel()
        overlapRampTask = nil
        guard overlapRampGeneration != nil else { return }
        overlapRampGeneration = nil
        updateOutputTap()
    }

    /// From its first step until its transition commits or is dropped, the
    /// overlap ramp owns both chains' gain, including the wait for the
    /// boundary after its last step: a full-gain write to the outgoing chain
    /// would sum with the incoming one above either.
    private var overlapRampOwnsChainGains: Bool {
        guard let overlapRampGeneration else { return false }
        return preparedTransition?.nextGeneration == overlapRampGeneration
    }

    /// Fade the two chains across the armed overlap. The ramp stands down the
    /// moment the armed transition is dropped or a transport fade starts, so
    /// no two ramps ever write the same gain node.
    private func performOverlapRamp(generation: UUID, duration: TimeInterval) async {
        let stepDuration = min(0.05, max(duration, 0.001))
        let steps = max(1, Int(ceil(duration / stepDuration)))
        for step in 1 ... steps {
            guard !Task.isCancelled,
                  let transition = preparedTransition,
                  transition.nextGeneration == generation,
                  transportFadeGeneration == nil
            else {
                if overlapRampGeneration == generation {
                    overlapRampGeneration = nil
                    updateOutputTap()
                }
                return
            }
            if overlapRampGeneration != generation {
                overlapRampGeneration = generation
                updateOutputTap()
            }
            let weights = TransitionPlanner.transitionWeights(
                progress: Double(step) / Double(steps),
                amplitudeSafe: headroomEnabled
            )
            activeGainNode.outputVolume = linearGain(for: activeGainStage) * weights.source
            inactiveGainNode.outputVolume = linearGain(for: transition.targetGainStage) * weights.target
            do {
                try await overlapSleeper(.milliseconds(Int(stepDuration * 1_000)))
            } catch {
                if overlapRampGeneration == generation {
                    overlapRampGeneration = nil
                    updateOutputTap()
                }
                return
            }
        }
    }

    var preparedOverlapForTesting: TimeInterval? {
        preparedTransition?.overlap
    }

    var armedStartHostTimeForTesting: UInt64? {
        preparedTransition?.startHostTime
    }

    func completeActiveChainForTesting() {
        guard let playbackGeneration else { return }
        handlePlaybackCompletion(generation: playbackGeneration)
    }

    /// Delivers the armed incoming chain's completion as if its file had
    /// rendered shorter than its reported length.
    func completeArmedIncomingChainForTesting() {
        guard let generation = preparedTransition?.nextGeneration else { return }
        handlePlaybackCompletion(generation: generation)
    }

    func setOverlapSleeperForTesting(
        _ sleeper: @escaping @MainActor (Swift.Duration) async throws -> Void
    ) {
        overlapSleeper = sleeper
    }

    /// Ramp the active chain's gain over a few main-actor steps. Returns
    /// `false` when the ramp was superseded (the fade generation moved on)
    /// or its task was cancelled; a cancelled ramp puts the gain back where
    /// it started, a superseded one leaves it to the superseding command.
    @discardableResult
    private func rampActiveGain(to target: Float, generation: UUID) async -> Bool {
        let start = activeGainNode.outputVolume
        guard start != target else { return true }
        for step in 1 ... TransportFade.steps {
            do {
                try await transportFadeSleeper(TransportFade.stepDuration)
            } catch {
                if transportFadeGeneration == generation {
                    activeGainNode.outputVolume = start
                }
                return false
            }
            guard transportFadeGeneration == generation else { return false }
            activeGainNode.outputVolume = TransportFade.value(
                from: start,
                to: target,
                progress: Float(step) / Float(TransportFade.steps)
            )
        }
        return true
    }

    func setTransportFadeSleeperForTesting(
        _ sleeper: @escaping @MainActor (Swift.Duration) async throws -> Void
    ) {
        transportFadeSleeper = sleeper
    }

    var chainVolumesForTesting: (primary: Float, secondary: Float) {
        (primaryGainNode.outputVolume, secondaryGainNode.outputVolume)
    }

    var currentFileURLForTesting: URL? { audioFile?.url }
    var activePlayerCountForTesting: Int {
        [primaryPlayerNode, secondaryPlayerNode].count(where: \.isPlaying)
    }

    func setCrossfadeSleeperForTesting(
        _ sleeper: @escaping @MainActor (Swift.Duration) async throws -> Void
    ) {
        crossfadeSleeper = sleeper
    }

    // MARK: - Peak Limiter

    /// Set the active chain's limiter boost, in dB; 0 or less bypasses it.
    /// Files with more than two channels are never boosted. An engagement
    /// change on a sounding chain is made at silence: the gain node fades out
    /// with the transport fade, the limiter toggles and resets, and the gain
    /// fades back to the active plan's trim. A Pre-Gain change that stays
    /// engaged is a plain level step. During a crossfade or a pause fade, or
    /// close to an armed handover's start, an engagement change waits for the
    /// chain's next silent point: a pause applies it once the node has
    /// stopped, and a commit retires the chain. Any other fade, an earlier
    /// change's included, is superseded, so the latest plan lands.
    /// Returns `true` when it faded the gain node, which then owns its level.
    private func applyLimiterBoost(_ boostDB: Float) async -> Bool {
        let primary = isPrimaryActive
        let boost = PeakLimiter.admittedBoost(boostDB, channelCount: audioFile?.processingFormat.channelCount)
        setLimiterBoostDB(boost, primary: primary)
        let node = limiterNode(primary: primary)
        let isEngaged = !node.bypass
        guard isEngaged != (boost > 0) else {
            if isEngaged {
                PeakLimiter.setPreGain(of: node, dB: boost)
            }
            return false
        }
        let activePlayer = primary ? primaryPlayerNode : secondaryPlayerNode
        guard activePlayer.isPlaying else {
            applyLimiterState(primary: primary, reset: true)
            return false
        }
        guard crossfadeGeneration == nil else { return false }
        // A fade of its own would supersede a pause in flight, which would
        // then never land; the pause applies the change at its silence.
        if let fade = transportFadeGeneration, fade == pauseFadeGeneration {
            return false
        }
        // An armed handover's start is aligned to this chain's latency, and
        // inside an overlap the ramp owns both chains' gains.
        guard !isArmedHandoverNear() else { return false }

        let armedHandover = preparedTransition?.nextGeneration
        let generation = UUID()
        transportFadeGeneration = generation
        guard await rampActiveGain(to: 0, generation: generation) else {
            if transportFadeGeneration == generation {
                transportFadeGeneration = nil
            }
            return true
        }
        // A different handover armed during the fade-out was aligned to the
        // chain as it still is. Near its start the change waits for the
        // commit; farther out the change lands and that handover is re-armed
        // against the new latency. A commit during the fade-out has retired
        // this chain, whose state then no longer matters.
        let armedDuringFade = preparedTransition.flatMap { $0.nextGeneration == armedHandover ? nil : $0 }
        if primary == isPrimaryActive, armedDuringFade == nil || !isArmedHandoverNear() {
            applyLimiterState(primary: primary, reset: true)
            if let armedDuringFade {
                invalidateArmedInactivePlayer()
                await armTransition(
                    url: armedDuringFade.url,
                    overlap: armedDuringFade.overlap,
                    gainStage: armedDuringFade.targetGainStage
                )
            }
        }
        await rampActiveGain(to: linearGain(for: activeGainStage), generation: generation)
        if transportFadeGeneration == generation {
            transportFadeGeneration = nil
        }
        return true
    }

    /// Configure the inactive chain's limiter for the track about to be
    /// scheduled on it. The chain is silent: its player has just stopped.
    private func configureIncomingLimiter(boostDB: Float, for file: AVAudioFile) {
        let primary = !isPrimaryActive
        let boost = PeakLimiter.admittedBoost(boostDB, channelCount: file.processingFormat.channelCount)
        setLimiterBoostDB(boost, primary: primary)
        applyLimiterState(primary: primary, reset: true)
    }

    /// Write one chain's boost to its limiter node, clearing the lookahead
    /// when engagement changes or `reset` is set. Call only while the chain is
    /// silent: toggling a sounding limiter drops or zero-fills its latency.
    private func applyLimiterState(primary: Bool, reset: Bool) {
        let node = limiterNode(primary: primary)
        let boost = limiterBoostDB(primary: primary)
        let bypass = boost <= 0
        PeakLimiter.setParameters(of: node, preGainDB: boost)
        if reset || node.bypass != bypass {
            node.reset()
            if primary {
                limiterResetCounts.primary += 1
            } else {
                limiterResetCounts.secondary += 1
            }
        }
        node.bypass = bypass
        #if DEBUG
            if !bypass, !hasLoggedEngagedLimiter {
                hasLoggedEngagedLimiter = true
                logLimiterConfiguration(node, chain: primary ? "primary" : "secondary")
            }
        #endif
    }

    /// Reassert both chains' limiter state and clear their lookahead, where
    /// both players are stopped: seek, a graph reconnect, and configuration
    /// recovery. The AU instances survive a rebuild, but their state is not
    /// relied on.
    private func reapplyLimiterState() {
        applyLimiterState(primary: true, reset: true)
        applyLimiterState(primary: false, reset: true)
    }

    private func bypassLimiters() {
        primaryLimiterBoostDB = 0
        secondaryLimiterBoostDB = 0
        reapplyLimiterState()
    }

    /// Silence the chain a boundary just retired, unless its limiter was
    /// engaged: its lookahead then still holds the outgoing track's last
    /// samples, which must pass. Its player has finished, so the chain renders
    /// silence after them, and the next arm sets this gain again.
    private func releaseOutgoingChainGain() {
        guard limiterNode(primary: !isPrimaryActive).bypass else { return }
        inactiveGainNode.outputVolume = 0
    }

    /// Processing latency of one chain, in seconds: the sum over its nodes
    /// that are in the signal. A bypassed limiter still reports its attack
    /// time as latency, so bypass decides, not the property. Both chains share
    /// the time-pitch state, so it cancels between them.
    func chainLatency(primary: Bool) -> TimeInterval {
        let limiter = limiterNode(primary: primary)
        let timePitch = primary ? primaryTimePitchNode : secondaryTimePitchNode
        return (limiter.bypass ? 0 : limiter.latency) + (timePitch.bypass ? 0 : timePitch.latency)
    }

    /// The armed chain's start delay, shifted so its first sample leaves its
    /// chain as the active chain's last one does; AVAudioEngine does not align
    /// parallel branches of different latency. `nil`, after logging, when the
    /// shifted start has already passed, so the caller keeps the honest
    /// non-gapless fallback.
    private func latencyAlignedStartDelay(_ startDelay: TimeInterval) -> TimeInterval? {
        let aligned = Self.latencyAlignedStartDelay(
            startDelay,
            activeLatency: chainLatency(primary: isPrimaryActive),
            incomingLatency: chainLatency(primary: !isPrimaryActive)
        )
        if aligned == nil {
            logger.info("Limiter latency puts the prepared start in the past; using an honest non-gapless fallback")
        }
        return aligned
    }

    /// Whether an armed handover starts within `armedHandoverLimiterGuard`,
    /// or already has, so its incoming chain may be about to sound.
    private func isArmedHandoverNear() -> Bool {
        guard let transition = preparedTransition else { return false }
        let now = mach_absolute_time()
        guard transition.startHostTime > now else { return true }
        return AVAudioTime.seconds(forHostTime: transition.startHostTime - now) < Self.armedHandoverLimiterGuard
    }

    /// Wider than the controller's re-arm margin (one second before the
    /// incoming start) plus a limiter change's own fade, so a change made
    /// outside it is always followed by a re-arm against the new latency.
    static let armedHandoverLimiterGuard: TimeInterval = 2

    static func latencyAlignedStartDelay(
        _ startDelay: TimeInterval,
        activeLatency: TimeInterval,
        incomingLatency: TimeInterval
    ) -> TimeInterval? {
        // Equal latencies cancel exactly, leaving an unboosted boundary as it was.
        let aligned = startDelay + (activeLatency - incomingLatency)
        return aligned >= 0 ? aligned : nil
    }

    private func limiterNode(primary: Bool) -> AVAudioUnitEffect {
        primary ? primaryLimiterNode : secondaryLimiterNode
    }

    /// Whether the sounding chain's limiter disagrees with its stored boost,
    /// because a change is waiting for a silent point.
    private var activeLimiterAwaitsChange: Bool {
        limiterNode(primary: isPrimaryActive).bypass != (limiterBoostDB(primary: isPrimaryActive) <= 0)
    }

    private func limiterBoostDB(primary: Bool) -> Float {
        primary ? primaryLimiterBoostDB : secondaryLimiterBoostDB
    }

    private func setLimiterBoostDB(_ boostDB: Float, primary: Bool) {
        if primary {
            primaryLimiterBoostDB = boostDB
        } else {
            secondaryLimiterBoostDB = boostDB
        }
    }

    #if DEBUG
        /// For checking the unit on a device: each limiter's runtime parameter
        /// ranges and defaults, the values in use, and its reported latency and
        /// tail time. Logged once per chain after the first engine start
        /// initializes the units, and once more when a limiter first engages.
        private func logLimiterConfigurationOnce() {
            guard !hasLoggedLimiterConfiguration else { return }
            hasLoggedLimiterConfiguration = true
            logLimiterConfiguration(primaryLimiterNode, chain: "primary")
            logLimiterConfiguration(secondaryLimiterNode, chain: "secondary")
        }

        private func logLimiterConfiguration(_ node: AVAudioUnitEffect, chain: String) {
            let defaults = PeakLimiter.makeUnconfiguredNode()
            guard let attack = PeakLimiter.parameter(kLimiterParam_AttackTime, of: node),
                  let release = PeakLimiter.parameter(kLimiterParam_DecayTime, of: node),
                  let preGain = PeakLimiter.parameter(kLimiterParam_PreGain, of: node),
                  let defaultAttack = PeakLimiter.parameter(kLimiterParam_AttackTime, of: defaults)?.value,
                  let defaultRelease = PeakLimiter.parameter(kLimiterParam_DecayTime, of: defaults)?.value,
                  let defaultPreGain = PeakLimiter.parameter(kLimiterParam_PreGain, of: defaults)?.value
            else {
                logger.error("Peak limiter \(chain, privacy: .public): parameter tree unavailable")
                return
            }
            let tailTime = node.withAUAudioUnit { $0.tailTime }
            logger.info(
                """
                Peak limiter \(chain, privacy: .public): bypassed=\(node.bypass, privacy: .public) \
                latency_s=\(node.latency, privacy: .public) tail_s=\(tailTime, privacy: .public) \
                attack_s=\(attack.value, privacy: .public) \
                range=\(attack.minValue, privacy: .public)...\(attack.maxValue, privacy: .public) \
                default=\(defaultAttack, privacy: .public) \
                release_s=\(release.value, privacy: .public) \
                range=\(release.minValue, privacy: .public)...\(release.maxValue, privacy: .public) \
                default=\(defaultRelease, privacy: .public) \
                pre_gain_db=\(preGain.value, privacy: .public) \
                range=\(preGain.minValue, privacy: .public)...\(preGain.maxValue, privacy: .public) \
                default=\(defaultPreGain, privacy: .public)
                """
            )
        }
    #endif

    var limiterStatesForTesting: (primary: PeakLimiterStateForTesting, secondary: PeakLimiterStateForTesting) {
        (limiterStateForTesting(primaryLimiterNode), limiterStateForTesting(secondaryLimiterNode))
    }

    var limiterResetCountsForTesting: (primary: Int, secondary: Int) {
        limiterResetCounts
    }

    private func limiterStateForTesting(_ node: AVAudioUnitEffect) -> PeakLimiterStateForTesting {
        let release = PeakLimiter.parameter(kLimiterParam_DecayTime, of: node)
        return PeakLimiterStateForTesting(
            isBypassed: node.bypass,
            attackTime: PeakLimiter.parameter(kLimiterParam_AttackTime, of: node)?.value ?? .nan,
            releaseTime: release?.value ?? .nan,
            maximumReleaseTime: release?.maxValue ?? .nan,
            preGainDB: PeakLimiter.parameter(kLimiterParam_PreGain, of: node)?.value ?? .nan
        )
    }

    private nonisolated static func makeCompletionCallback(
        owner: AVAudioEngineAdapter,
        generation: UUID
    ) -> @Sendable (AVAudioPlayerNodeCompletionCallbackType) -> Void {
        { [weak owner] _ in
            Task { @MainActor [weak owner] in
                owner?.handlePlaybackCompletion(generation: generation)
            }
        }
    }

    private func handlePlaybackCompletion(generation: UUID) {
        // AVAudioEngine stops, discarding player schedules, before it reports
        // a configuration change or interruption. A callback observed while
        // the graph is stopped is not a natural finish; recovery or the next
        // play() reschedules from the recorded position under a new generation.
        guard engine.isRunning else { return }
        // A crossfade owns both schedules until the transition commits. The
        // source callback is intentionally ignored (it only marks the old
        // node complete), while a target callback cannot supersede the
        // transition generation or queue state.
        if crossfadeGeneration != nil {
            if generation == crossfadeSourceGeneration {
                return
            }
            if generation == crossfadeTargetGeneration {
                crossfadeTargetCompleted = true
                return
            }
        }
        // The armed incoming chain finished before the source boundary
        // committed it, which only a file shorter than its reported length
        // allows once the overlap is capped. Remember it for the boundary.
        if let transition = preparedTransition, generation == transition.nextGeneration {
            earlyCompletedIncomingGeneration = generation
            return
        }
        guard playbackGeneration == generation else { return }
        // The last buffer may finish during the pause fade or report back
        // after it. An armed handover still owns its boundary below.
        let pausing = transportFadeGeneration != nil && transportFadeGeneration == pauseFadeGeneration
        if isSuspendedWithPendingSchedule || (pausing && preparedTransition == nil) {
            if pausing {
                let player = isPrimaryActive ? primaryPlayerNode : secondaryPlayerNode
                player.pause()
            }
            settleAtTrackEnd(wasPlaying: false)
            return
        }
        suspendedPlaybackFrame = nil

        if let transition = preparedTransition,
           transition.sourceGeneration == generation {
            guard earlyCompletedIncomingGeneration == transition.nextGeneration else {
                commitPreparedTransition(transition)
                completionHandler?()
                return
            }
            // Adopting a chain with nothing left to render would leave
            // transport playing with no completion to come, and a second
            // completion now would land while this one is still being
            // adopted. Disarm it and finish the source as a plain
            // completion, so the next track starts through a normal load.
            invalidateArmedInactivePlayer()
        }

        playbackState = .stopped
        scheduledStartFrame = totalFrames
        playbackGeneration = nil
        completionHandler?()
    }

    private func commitPreparedTransition(_ transition: PreparedGaplessTransition) {
        let sourcePlayer = transition.nextPlayerIsPrimary
            ? secondaryPlayerNode
            : primaryPlayerNode
        sourcePlayer.stop()
        cancelOverlapRamp()
        isPrimaryActive = transition.nextPlayerIsPrimary
        activeGainStage = transition.targetGainStage
        activeGainNode.outputVolume = linearGain(for: activeGainStage)
        releaseOutgoingChainGain()
        audioFile = transition.file
        totalFrames = transition.file.length
        scheduledStartFrame = 0
        playbackGeneration = transition.nextGeneration
        preparedTransition = nil
        hasNextPrepared = false
        unconsumedPreparedURL = transition.url
        playbackState = .playing(currentTime: 0, duration: Double(transition.file.length) / transition.file.processingFormat.sampleRate)
        beginOutputTrack()
    }

    @MainActor deinit {
        crossfadeTask?.cancel()
        overlapRampTask?.cancel()
        configurationRecoveryScheduler?.cancel()
        removeOutputTap()
        engine.stop()
        if let configurationChangeObserver {
            NotificationCenter.default.removeObserver(configurationChangeObserver)
        }
    }
}

extension EQBandShape {
    /// The `AVAudioUnitEQ` filter type the preamp model describes for this shape.
    var filterType: AVAudioUnitEQFilterType {
        switch self {
        case .lowShelf: .lowShelf
        case .peaking: .parametric
        case .highShelf: .highShelf
        }
    }
}

/// MainActor-owned debounce scheduler for engine configuration recovery.
@MainActor
final class EngineConfigurationChangeRecoveryScheduler {
    private let recoveryDelay: Duration
    private let recoveryHandler: @MainActor () -> Void
    private var task: Task<Void, Never>?

    init(
        recoveryDelay: Duration = .milliseconds(100),
        recoveryHandler: @escaping @MainActor () -> Void
    ) {
        self.recoveryDelay = recoveryDelay
        self.recoveryHandler = recoveryHandler
    }

    func schedule() {
        task?.cancel()
        let recoveryDelay = self.recoveryDelay
        let recoveryHandler = self.recoveryHandler
        task = Task { @MainActor [recoveryDelay, recoveryHandler] in
            try? await Task.sleep(for: recoveryDelay)
            guard !Task.isCancelled else { return }
            recoveryHandler()
        }
    }

    func cancel() {
        task?.cancel()
        task = nil
    }

    deinit {
        task?.cancel()
    }
}
