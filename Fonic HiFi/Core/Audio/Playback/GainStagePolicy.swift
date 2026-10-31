import Foundation

/// How one track's requested gain is rendered. Resolved once per track
/// instance by `PlaybackController` and carried unchanged to validation, the
/// transition planner, the engine, and the engine's evidence.
public struct GainStagePlan: Sendable, Equatable {
    /// Why the applied gain is below the request, or which rule bounds it.
    public enum Limit: Sendable, Equatable {
        /// Nothing reduced the request.
        case none
        /// Raise Quiet Tracks is off: a positive request renders at 0 dB.
        case positiveGainOff
        /// The engine cannot boost, or the file has more than two channels.
        case unsupported(GainStageUnsupportedReason)
        /// Capped so the measured true peak stays at or below 0 dBTP.
        case truePeak(dBTP: Float)
        /// The peak is not measured: the boost goes through the limiter and
        /// is capped at `capDB`.
        case unknownPeak(capDB: Float)
        /// The overall boost cap.
        case maximum
    }

    /// The tag or loudness-derived request, 0 when it was not finite.
    public let requestedDB: Float
    /// Normalization gain after the policy, before headroom.
    public let appliedDB: Float
    /// 0, or the headroom stage's attenuation.
    public let headroomDB: Float
    /// At least 0: the limiter's Pre-Gain. 0 leaves the limiter bypassed.
    public let boostDB: Float
    /// At most 0: the chain gain node (attenuation plus headroom).
    public let trimDB: Float
    public let limit: Limit

    /// Values outside the stage's ranges are clamped, and non-finite values
    /// read as 0, so no plan can carry a boost through the trim or a cut
    /// through the limiter.
    public init(
        requestedDB: Float,
        appliedDB: Float,
        headroomDB: Float,
        boostDB: Float,
        trimDB: Float,
        limit: Limit
    ) {
        self.requestedDB = requestedDB.isFinite ? requestedDB : 0
        self.appliedDB = appliedDB.isFinite ? appliedDB : 0
        self.headroomDB = headroomDB.isFinite ? min(0, headroomDB) : 0
        self.boostDB = boostDB.isFinite ? max(0, boostDB) : 0
        self.trimDB = trimDB.isFinite ? min(0, trimDB) : 0
        self.limit = limit
    }

    public static let unity = GainStagePlan(
        requestedDB: 0,
        appliedDB: 0,
        headroomDB: 0,
        boostDB: 0,
        trimDB: 0,
        limit: .none
    )

    /// The limiter is in the signal: the plan amplifies.
    public var limiterEngaged: Bool {
        boostDB >= .ulpOfOne
    }

    /// Neither stage changes samples.
    public var isUnity: Bool {
        !limiterEngaged && abs(trimDB) < .ulpOfOne
    }

    /// The plan an engine without a limiter renders: the trim alone. A plan
    /// without boost is returned unchanged. A boosted plan's trim is either
    /// 0 or its headroom, so what remains of it is headroom, and its
    /// normalization is reported as not rendered.
    public func withoutBoost(_ reason: GainStageUnsupportedReason) -> GainStagePlan {
        guard limiterEngaged else { return self }
        return GainStagePlan(
            requestedDB: requestedDB,
            appliedDB: 0,
            headroomDB: trimDB,
            boostDB: 0,
            trimDB: trimDB,
            limit: .unsupported(reason)
        )
    }
}

/// Why a plan cannot boost: the engine has no limiter, or the file's layout
/// has more channels than the limiter is known to handle.
public enum GainStageUnsupportedReason: Sendable, Equatable {
    case engine
    case channelLayout
}

/// The single gain rule. Attenuation is never capped; positive gain needs the
/// Raise Quiet Tracks setting, an engine that can boost, and at most two
/// channels, and is then capped by the measured true peak or, without one,
/// by `unknownPeakBoostCapDB` through the limiter. Headroom engages only while
/// something else changes samples.
enum GainStagePolicy {
    /// Same bound as `PlaybackController.clampedLoudnessGain`.
    static let maximumBoostDB: Float = 12
    /// Decision 2026-10-27: tracks without a true-peak measurement are raised
    /// at most this far, through the limiter.
    static let unknownPeakBoostCapDB: Float = 6
    static let headroomDB: Float = -3
    static let truePeakCeilingDBTP: Float = 0
    /// Channel layouts the limiter is known to handle.
    static let maximumBoostChannelCount = 2

    struct Context: Sendable, Equatable {
        let positiveGainEnabled: Bool
        let engineSupportsBoost: Bool
        /// `nil` when not yet known; the engine enforces the limit when it
        /// renders the plan.
        let channelCount: Int?
        let headroomEnabled: Bool
        let equalizerEnabled: Bool
        let playbackRate: Double
    }

    static func plan(requestedDB: Float, truePeakDBTP: Float?, context: Context) -> GainStagePlan {
        let request = requestedDB.isFinite ? requestedDB : 0
        let truePeak = truePeakDBTP.flatMap { $0.isFinite ? $0 : nil }
        let (applied, limit) = appliedGain(for: request, truePeakDBTP: truePeak, context: context)

        let isProcessing = abs(applied) >= .ulpOfOne || context.equalizerEnabled || context.playbackRate != 1
        let headroom = context.headroomEnabled && isProcessing ? headroomDB : 0

        let boost: Float
        let trim: Float
        if applied <= 0 || truePeak != nil {
            // Peak-safe: nothing is amplified, or the cap keeps a boosted
            // track's true peak at or below the headroom. Either way the
            // chain renders one net value, so a limiter engaged only to
            // amplify never reduces anything.
            let net = applied + headroom
            boost = max(0, net)
            trim = min(0, net)
        } else {
            // Unknown peak: the limiter holds the boosted signal at full
            // scale and the headroom follows it, so the ceiling is the
            // headroom whatever the track does.
            boost = applied
            trim = headroom
        }

        return GainStagePlan(
            requestedDB: request,
            appliedDB: applied,
            headroomDB: headroom,
            boostDB: boost,
            trimDB: trim,
            limit: limit
        )
    }

    private static func appliedGain(
        for request: Float,
        truePeakDBTP: Float?,
        context: Context
    ) -> (applied: Float, limit: GainStagePlan.Limit) {
        guard request > 0 else { return (request, .none) }
        guard context.positiveGainEnabled else { return (0, .positiveGainOff) }
        guard context.engineSupportsBoost else { return (0, .unsupported(.engine)) }
        if let channelCount = context.channelCount, channelCount > maximumBoostChannelCount {
            return (0, .unsupported(.channelLayout))
        }

        guard let truePeakDBTP else {
            return (min(request, unknownPeakBoostCapDB), .unknownPeak(capDB: unknownPeakBoostCapDB))
        }
        // A master already above the ceiling is not raised, and not lowered
        // either: the cap applies only to boosts.
        let room = max(0, truePeakCeilingDBTP - truePeakDBTP)
        if room < min(request, maximumBoostDB) {
            return (room, .truePeak(dBTP: truePeakDBTP))
        }
        if request > maximumBoostDB {
            return (maximumBoostDB, .maximum)
        }
        return (request, .none)
    }
}
