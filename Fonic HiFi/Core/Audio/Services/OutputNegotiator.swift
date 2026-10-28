import AVFoundation
import Foundation
import OSLog

/// Requested output contract for one track start.
public struct OutputRequest: Sendable, Equatable {
    /// Upper bound for integer-multiple rate attempts.
    public static let maximumSampleRate: Double = 192_000

    /// The source rate. The outcome is graded against it, so a session held
    /// at another rate still reports the resampling.
    public let sampleRate: Double
    public let channelCount: Int
    public let bitDepth: Int
    public let performanceMode: PerformanceMode
    /// The rate the fixed output policy holds across tracks; `nil` requests
    /// the source rate.
    public let fixedSampleRate: Double?

    public init(
        sampleRate: Double,
        channelCount: Int,
        bitDepth: Int,
        performanceMode: PerformanceMode,
        fixedSampleRate: Double? = nil
    ) {
        self.sampleRate = sampleRate
        self.channelCount = channelCount
        self.bitDepth = bitDepth
        self.performanceMode = performanceMode
        self.fixedSampleRate = fixedSampleRate.flatMap { $0.isFinite && $0 > 0 ? $0 : nil }
    }

    public init(info: AudioFileInfo, performanceMode: PerformanceMode, fixedSampleRate: Double? = nil) {
        self.init(
            sampleRate: info.sampleRate,
            channelCount: Int(info.channels),
            bitDepth: Int(info.bitDepth),
            performanceMode: performanceMode,
            fixedSampleRate: fixedSampleRate
        )
    }

    /// The same source under another sample-rate policy.
    public func with(fixedSampleRate: Double?) -> OutputRequest {
        OutputRequest(
            sampleRate: sampleRate,
            channelCount: channelCount,
            bitDepth: bitDepth,
            performanceMode: performanceMode,
            fixedSampleRate: fixedSampleRate
        )
    }

    /// The rate asked of the session: the fixed rate when one is held,
    /// otherwise the source rate.
    public var requestedSampleRate: Double {
        fixedSampleRate ?? sampleRate
    }

    /// Preferred I/O buffer duration: the performance mode's frame count at
    /// the requested rate.
    public var ioBufferDuration: TimeInterval {
        let rate = requestedSampleRate
        guard rate.isFinite, rate > 0 else { return 0 }
        return Double(AVAudioEngineConfig.optimalBufferSize(for: performanceMode)) / rate
    }

    /// Rates to request, in order. A fixed rate is the only candidate: the
    /// policy exists to keep the route's clock from changing between tracks.
    /// Otherwise the source rate, then its integer multiples up to
    /// `maximumSampleRate`. The 44.1 kHz family never maps to the 48 kHz
    /// family; a route that supports neither keeps its own rate. The
    /// negotiator's attempt limit decides how many of these are tried.
    public var sampleRateCandidates: [Double] {
        if let fixedSampleRate { return [fixedSampleRate] }
        guard sampleRate.isFinite, sampleRate > 0 else { return [] }
        var candidates = [sampleRate]
        var multiple = sampleRate * 2
        while multiple <= Self.maximumSampleRate {
            candidates.append(multiple)
            multiple *= 2
        }
        return candidates
    }
}

/// What the session reported after negotiation.
public struct OutputNegotiationResult: Sendable, Equatable {
    public enum Outcome: Sendable, Equatable {
        /// The session runs at the requested rate with enough channels.
        case matched
        /// The session settled at another rate; the system resamples.
        case resampled(sessionRate: Double)
        /// The session offers fewer channels than the source carries.
        case channelsReduced(sessionChannels: Int)
        /// The session was inactive or reported no usable format.
        case unverified(reason: String)
    }

    public let outcome: Outcome
    public let sessionSampleRate: Double
    public let sessionChannels: Int
    public let ioBufferDuration: TimeInterval
    public let otherAudioPlaying: Bool
    /// Settle windows waited, bounded by the negotiator's attempt limit.
    public let attempts: Int
    public let settledAfter: TimeInterval
    public let failureReasons: [BitPerfectFailureReason]

    public init(
        outcome: Outcome,
        sessionSampleRate: Double,
        sessionChannels: Int,
        ioBufferDuration: TimeInterval,
        otherAudioPlaying: Bool,
        attempts: Int,
        settledAfter: TimeInterval,
        failureReasons: [BitPerfectFailureReason]
    ) {
        self.outcome = outcome
        self.sessionSampleRate = sessionSampleRate
        self.sessionChannels = sessionChannels
        self.ioBufferDuration = ioBufferDuration
        self.otherAudioPlaying = otherAudioPlaying
        self.attempts = attempts
        self.settledAfter = settledAfter
        self.failureReasons = failureReasons
    }

    /// The session reported a usable format, matched or not.
    public var isVerified: Bool {
        if case .unverified = outcome { return false }
        return true
    }
}

/// Orders the session requests for one track start and reports what the
/// session actually gave, so eligibility rests on verified session state
/// rather than on a request that may have been ignored.
@MainActor
public protocol OutputNegotiating: AnyObject {
    /// Runs before `activateAudioSession()` so preferred values apply on
    /// activation. Idempotent; safe to repeat for a track the engine already
    /// armed.
    func prepare(_ request: OutputRequest) async

    /// Runs after activation. With `allowSettling`, waits out a bounded number
    /// of settle windows on routes whose clock can follow the request; without
    /// it, reports the session state as it is.
    func verify(_ request: OutputRequest, allowSettling: Bool) async -> OutputNegotiationResult

    /// Real teardown only: restores the I/O buffer duration captured by the
    /// first `prepare`.
    func release() async
}

public extension OutputNegotiating {
    func verify(_ request: OutputRequest) async -> OutputNegotiationResult {
        await verify(request, allowSettling: true)
    }
}

@MainActor
public final class OutputNegotiator: OutputNegotiating {
    public typealias Sleeper = @MainActor (TimeInterval) async throws -> Void

    public static let defaultSettleTimeout: TimeInterval = 0.5
    /// Two settle windows: the source rate, then its double. Each window
    /// delays the start of playback, and a route that refuses both rarely
    /// accepts 4x, so the default stops before the remaining candidates.
    public static let defaultMaxAttempts = 2

    /// Routes whose hardware clock can follow a rate request. Fixed-rate
    /// routes (speaker, Bluetooth, AirPlay, wired headphones) report their
    /// mismatch at once instead of waiting out settle windows on every start.
    public static let rateFollowingPortTypes: Set<String> = [
        AVAudioSession.Port.usbAudio.rawValue,
        AVAudioSession.Port.HDMI.rawValue,
        AVAudioSession.Port.displayPort.rawValue,
        AVAudioSession.Port.lineOut.rawValue,
    ]

    private let sessionManager: any AudioSessionService
    private let settleTimeout: TimeInterval
    private let maxAttempts: Int
    private let rateFollowingPortTypes: Set<String>
    private let sleeper: Sleeper
    private let clock = ContinuousClock()
    private var previousIOBufferDuration: TimeInterval?
    private let logger = Log.logger(.audioOutputNegotiation)

    public init(
        sessionManager: any AudioSessionService,
        settleTimeout: TimeInterval = OutputNegotiator.defaultSettleTimeout,
        maxAttempts: Int = OutputNegotiator.defaultMaxAttempts,
        rateFollowingPortTypes: Set<String> = OutputNegotiator.rateFollowingPortTypes,
        sleeper: @escaping Sleeper = { try await Task.sleep(for: .seconds($0)) }
    ) {
        self.sessionManager = sessionManager
        self.settleTimeout = max(0, settleTimeout)
        self.maxAttempts = max(0, maxAttempts)
        self.rateFollowingPortTypes = rateFollowingPortTypes
        self.sleeper = sleeper
    }

    public func prepare(_ request: OutputRequest) async {
        if previousIOBufferDuration == nil {
            previousIOBufferDuration = await sessionManager.currentIOBufferDuration
        }
        await sessionManager.setPreferredSampleRate(request.requestedSampleRate)
        await sessionManager.setPreferredIOBufferDuration(request.ioBufferDuration)
        await sessionManager.setPreferredOutputChannels(request.channelCount)
        logger.info(
            """
            Prepared output request:
            sampleRate=\(request.requestedSampleRate, privacy: .public)
            sourceSampleRate=\(request.sampleRate, privacy: .public)
            fixed=\(request.fixedSampleRate != nil, privacy: .public)
            channels=\(request.channelCount, privacy: .public)
            ioBufferDuration=\(request.ioBufferDuration, privacy: .public)
            """
        )
    }

    public func verify(_ request: OutputRequest, allowSettling: Bool) async -> OutputNegotiationResult {
        let start = clock.now
        var attempts = 0
        var snapshot = await sessionManager.outputSnapshot()
        let candidates = request.sampleRateCandidates
        var requestedRate = request.requestedSampleRate

        while allowSettling,
              snapshot.isActive,
              attempts < maxAttempts,
              !candidates.isEmpty,
              !Self.rateMatches(snapshot.sampleRate, requestedRate),
              routeCanFollowRate(snapshot.routePortType) {
            // Attempt 1 repeats the requested rate so the route gets one
            // settle window; each later attempt requests the next integer
            // multiple, as far as `maxAttempts` allows. A fixed rate has no
            // multiples, so every window repeats it.
            requestedRate = candidates[min(attempts, candidates.count - 1)]
            attempts += 1
            await sessionManager.setPreferredSampleRate(requestedRate)
            do {
                try await sleeper(settleTimeout)
            } catch {
                return log(
                    Self.makeResult(
                        for: request,
                        snapshot: snapshot,
                        attempts: attempts,
                        settledAfter: elapsed(since: start),
                        unverifiedReason: "Negotiation cancelled"
                    )
                )
            }
            if Task.isCancelled {
                return log(
                    Self.makeResult(
                        for: request,
                        snapshot: snapshot,
                        attempts: attempts,
                        settledAfter: elapsed(since: start),
                        unverifiedReason: "Negotiation cancelled"
                    )
                )
            }
            snapshot = await sessionManager.outputSnapshot()
        }

        return log(
            Self.makeResult(
                for: request,
                snapshot: snapshot,
                attempts: attempts,
                settledAfter: elapsed(since: start)
            )
        )
    }

    public func release() async {
        guard let previousIOBufferDuration else { return }
        self.previousIOBufferDuration = nil
        await sessionManager.setPreferredIOBufferDuration(previousIOBufferDuration)
        logger.info(
            "Released output negotiation; restored I/O buffer duration \(previousIOBufferDuration, privacy: .public)"
        )
    }

    // MARK: - Helpers

    static func rateMatches(_ lhs: Double, _ rhs: Double) -> Bool {
        lhs.isFinite && rhs.isFinite && abs(lhs - rhs) < 0.5
    }

    private func routeCanFollowRate(_ portType: String?) -> Bool {
        guard let portType else { return true }
        return rateFollowingPortTypes.contains(portType)
    }

    private func elapsed(since start: ContinuousClock.Instant) -> TimeInterval {
        let components = (clock.now - start).components
        return Double(components.seconds) + Double(components.attoseconds) / 1e18
    }

    private func log(_ result: OutputNegotiationResult) -> OutputNegotiationResult {
        logger.info(
            """
            Output negotiation result:
            outcome=\(String(describing: result.outcome), privacy: .public)
            sessionSampleRate=\(result.sessionSampleRate, privacy: .public)
            sessionChannels=\(result.sessionChannels, privacy: .public)
            attempts=\(result.attempts, privacy: .public)
            settledAfter=\(result.settledAfter, privacy: .public)
            otherAudioPlaying=\(result.otherAudioPlaying, privacy: .public)
            """
        )
        return result
    }

    static func makeResult(
        for request: OutputRequest,
        snapshot: AudioSessionOutputSnapshot,
        attempts: Int,
        settledAfter: TimeInterval,
        unverifiedReason: String? = nil
    ) -> OutputNegotiationResult {
        var failureReasons: [BitPerfectFailureReason] = []
        let outcome: OutputNegotiationResult.Outcome
        if let unverifiedReason {
            outcome = .unverified(reason: unverifiedReason)
        } else if !snapshot.isActive {
            outcome = .unverified(reason: "Audio session is not active")
        } else if !(snapshot.sampleRate.isFinite && snapshot.sampleRate > 0) {
            outcome = .unverified(reason: "Audio session reported no sample rate")
        } else if !rateMatches(snapshot.sampleRate, request.sampleRate) {
            // Graded against the source rate, not the requested one: a
            // session held at a fixed rate still resamples other tracks.
            outcome = .resampled(sessionRate: snapshot.sampleRate)
            failureReasons.append(.sampleRateMismatch(source: request.sampleRate, output: snapshot.sampleRate))
        } else if snapshot.channels < request.channelCount {
            outcome = .channelsReduced(sessionChannels: snapshot.channels)
        } else {
            outcome = .matched
        }

        if snapshot.isActive, snapshot.channels > 0, snapshot.channels < request.channelCount {
            failureReasons.append(
                .channelMismatch(
                    source: UInt8(clamping: request.channelCount),
                    output: UInt8(clamping: snapshot.channels)
                )
            )
        }
        if snapshot.otherAudioPlaying {
            failureReasons.append(.exclusiveAccessBlocked(blockingApp: nil))
        }

        return OutputNegotiationResult(
            outcome: outcome,
            sessionSampleRate: snapshot.sampleRate,
            sessionChannels: snapshot.channels,
            ioBufferDuration: snapshot.ioBufferDuration,
            otherAudioPlaying: snapshot.otherAudioPlaying,
            attempts: attempts,
            settledAfter: settledAfter,
            failureReasons: failureReasons
        )
    }
}
