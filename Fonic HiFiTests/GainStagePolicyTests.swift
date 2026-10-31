@testable import Fonic_HiFi
import Foundation
import Testing

extension GainStagePolicy.Context {
    /// Raise Quiet Tracks and headroom off (the defaults), EQ off, 1.0x.
    static let defaultSettings = Self.make()

    static func make(
        positiveGainEnabled: Bool = false,
        engineSupportsBoost: Bool = true,
        channelCount: Int? = 2,
        headroomEnabled: Bool = false,
        equalizerEnabled: Bool = false,
        playbackRate: Double = 1
    ) -> Self {
        Self(
            positiveGainEnabled: positiveGainEnabled,
            engineSupportsBoost: engineSupportsBoost,
            channelCount: channelCount,
            headroomEnabled: headroomEnabled,
            equalizerEnabled: equalizerEnabled,
            playbackRate: playbackRate
        )
    }
}

extension GainStagePlan {
    /// The plan the controller resolves for a request under the default
    /// settings: the attenuation-only gain stage engines rendered before gain
    /// plans existed.
    static func defaultSettings(requestedDB: Float) -> GainStagePlan {
        GainStagePolicy.plan(requestedDB: requestedDB, truePeakDBTP: nil, context: .defaultSettings)
    }
}

@Suite("Gain stage policy")
struct GainStagePolicyTests {
    private let raise = GainStagePolicy.Context.make(positiveGainEnabled: true)
    private let raiseWithHeadroom = GainStagePolicy.Context.make(positiveGainEnabled: true, headroomEnabled: true)

    // MARK: - The design table (§4.2), one row per test

    @Test("attenuation passes through with the limiter bypassed, whatever the peak")
    func attenuationPassesThrough() {
        for truePeak: Float? in [nil, -9, 0.8] {
            for context in [GainStagePolicy.Context.defaultSettings, raise] {
                let plan = GainStagePolicy.plan(requestedDB: -4.2, truePeakDBTP: truePeak, context: context)
                #expect(plan.appliedDB == -4.2)
                #expect(plan.headroomDB == 0)
                #expect(plan.trimDB == -4.2)
                #expect(plan.boostDB == 0)
                #expect(plan.limiterEngaged == false)
                #expect(plan.limit == .none)
            }
        }
    }

    @Test("attenuation with headroom adds the headroom to the trim")
    func attenuationWithHeadroom() {
        let plan = GainStagePolicy.plan(requestedDB: -4.2, truePeakDBTP: -9, context: .make(headroomEnabled: true))
        #expect(plan.appliedDB == -4.2)
        #expect(plan.headroomDB == -3)
        #expect(abs(plan.trimDB - -7.2) < 0.0001)
        #expect(plan.boostDB == 0)
    }

    @Test("a positive request with Raise Quiet Tracks off renders at unity, as the old gain stage did")
    func positiveGainOffIsUnity() {
        for truePeak: Float? in [nil, -9] {
            let plan = GainStagePolicy.plan(requestedDB: 4.5, truePeakDBTP: truePeak, context: .defaultSettings)
            #expect(plan.requestedDB == 4.5)
            #expect(plan.appliedDB == 0)
            #expect(plan.isUnity)
            #expect(plan.limit == .positiveGainOff)
        }
    }

    @Test("a measured peak with room passes the request through the limiter, which never limits")
    func measuredPeakWithRoom() {
        let plan = GainStagePolicy.plan(requestedDB: 4.5, truePeakDBTP: -9, context: raise)
        #expect(plan.appliedDB == 4.5)
        #expect(plan.boostDB == 4.5)
        #expect(plan.trimDB == 0)
        #expect(plan.limiterEngaged)
        #expect(plan.limit == .none)
    }

    @Test("a measured peak caps the boost at the true-peak ceiling")
    func measuredPeakCapsTheBoost() {
        let plan = GainStagePolicy.plan(requestedDB: 4.5, truePeakDBTP: -2, context: raise)
        #expect(plan.appliedDB == 2)
        #expect(plan.boostDB == 2)
        #expect(plan.limit == .truePeak(dBTP: -2))
    }

    @Test("a track already above 0 dBTP is neither raised nor lowered")
    func peakAboveCeilingIsUnity() {
        let plan = GainStagePolicy.plan(requestedDB: 4.5, truePeakDBTP: 0.8, context: raise)
        #expect(plan.appliedDB == 0)
        #expect(plan.isUnity)
        #expect(plan.limit == .truePeak(dBTP: 0.8))

        // The cap applies only to boosts: an attenuation of such a track is
        // not deepened by its peak.
        let attenuated = GainStagePolicy.plan(requestedDB: -2, truePeakDBTP: 0.8, context: raise)
        #expect(attenuated.appliedDB == -2)
        #expect(attenuated.trimDB == -2)
    }

    @Test("a measured peak folds boost and headroom into one net value")
    func measuredPeakFoldsHeadroom() {
        let plan = GainStagePolicy.plan(requestedDB: 4.5, truePeakDBTP: -9, context: raiseWithHeadroom)
        #expect(plan.appliedDB == 4.5)
        #expect(plan.headroomDB == -3)
        #expect(plan.boostDB == 1.5)
        #expect(plan.trimDB == 0)
    }

    @Test("a small measured boost under headroom nets to an attenuation, with the limiter bypassed")
    func measuredPeakNetAttenuation() {
        let plan = GainStagePolicy.plan(requestedDB: 2, truePeakDBTP: -9, context: raiseWithHeadroom)
        #expect(plan.appliedDB == 2)
        #expect(plan.boostDB == 0)
        #expect(plan.trimDB == -1)
        #expect(plan.limiterEngaged == false)
    }

    @Test("an unknown peak is raised at most 6 dB through the limiter")
    func unknownPeakIsCapped() {
        let plan = GainStagePolicy.plan(requestedDB: 9, truePeakDBTP: nil, context: raise)
        #expect(plan.appliedDB == 6)
        #expect(plan.boostDB == 6)
        #expect(plan.trimDB == 0)
        #expect(plan.limit == .unknownPeak(capDB: 6))
    }

    @Test("an unknown peak keeps the headroom after the limiter")
    func unknownPeakKeepsHeadroomAfterTheLimiter() {
        let plan = GainStagePolicy.plan(requestedDB: 9, truePeakDBTP: nil, context: raiseWithHeadroom)
        #expect(plan.appliedDB == 6)
        #expect(plan.boostDB == 6)
        #expect(plan.trimDB == -3)
        #expect(plan.headroomDB == -3)
    }

    @Test("an engine without boost or a layout over two channels keeps a positive request at unity")
    func unsupportedBoostIsUnity() {
        let engine = GainStagePolicy.plan(
            requestedDB: 4.5,
            truePeakDBTP: -9,
            context: .make(positiveGainEnabled: true, engineSupportsBoost: false)
        )
        #expect(engine.appliedDB == 0)
        #expect(engine.isUnity)
        #expect(engine.limit == .unsupported(.engine))

        let surround = GainStagePolicy.plan(
            requestedDB: 4.5,
            truePeakDBTP: -9,
            context: .make(positiveGainEnabled: true, channelCount: 6)
        )
        #expect(surround.appliedDB == 0)
        #expect(surround.isUnity)
        #expect(surround.limit == .unsupported(.channelLayout))

        // Before the format is known the plan boosts; the engine enforces the
        // channel limit when it renders it.
        let unknownLayout = GainStagePolicy.plan(
            requestedDB: 4.5,
            truePeakDBTP: -9,
            context: .make(positiveGainEnabled: true, channelCount: nil)
        )
        #expect(unknownLayout.boostDB == 4.5)
    }

    @Test("a 0 dB request under EQ with headroom renders the headroom alone")
    func zeroRequestWithEqualizerHeadroom() {
        let plan = GainStagePolicy.plan(
            requestedDB: 0,
            truePeakDBTP: nil,
            context: .make(headroomEnabled: true, equalizerEnabled: true)
        )
        #expect(plan.appliedDB == 0)
        #expect(plan.headroomDB == -3)
        #expect(plan.trimDB == -3)
        #expect(plan.boostDB == 0)
    }

    // MARK: - Edge cases

    @Test("non-finite requests read as 0 dB", arguments: [Float.nan, .infinity, -.infinity])
    func nonFiniteRequestsAreUnity(request: Float) {
        for context in [GainStagePolicy.Context.defaultSettings, raiseWithHeadroom] {
            let plan = GainStagePolicy.plan(requestedDB: request, truePeakDBTP: -9, context: context)
            #expect(plan.requestedDB == 0)
            #expect(plan.appliedDB == 0)
            #expect(plan.isUnity)
            #expect(plan == plan, "a plan equals itself, so armed successors compare")
        }
    }

    @Test("a non-finite true peak reads as unknown", arguments: [Float.nan, .infinity, -.infinity])
    func nonFiniteTruePeakIsUnknown(truePeak: Float) {
        let plan = GainStagePolicy.plan(requestedDB: 9, truePeakDBTP: truePeak, context: raise)
        #expect(plan.limit == .unknownPeak(capDB: 6))
        #expect(plan.appliedDB == 6)
        #expect(plan.boostDB == 6)
        #expect(plan.trimDB == 0, "an unknown peak is never folded into one net gain")
    }

    @Test("a +15 dB tag is capped at 6 dB with an unknown peak and 12 dB with room")
    func fifteenDecibelTag() {
        let unknown = GainStagePolicy.plan(requestedDB: 15, truePeakDBTP: nil, context: raise)
        #expect(unknown.appliedDB == 6)
        #expect(unknown.limit == .unknownPeak(capDB: 6))

        let measured = GainStagePolicy.plan(requestedDB: 15, truePeakDBTP: -20, context: raise)
        #expect(measured.appliedDB == 12)
        #expect(measured.boostDB == 12)
        #expect(measured.limit == .maximum)

        let peakBound = GainStagePolicy.plan(requestedDB: 15, truePeakDBTP: -10, context: raise)
        #expect(peakBound.appliedDB == 10)
        #expect(peakBound.limit == .truePeak(dBTP: -10))
    }

    @Test("headroom engages only while something else changes samples")
    func headroomPredicatePerCause() {
        let idle = GainStagePolicy.plan(requestedDB: 0, truePeakDBTP: nil, context: .make(headroomEnabled: true))
        #expect(idle.headroomDB == 0)
        #expect(idle.isUnity, "headroom alone never processes a unity path")

        let gain = GainStagePolicy.plan(requestedDB: -1, truePeakDBTP: nil, context: .make(headroomEnabled: true))
        #expect(gain.headroomDB == -3)

        let equalizer = GainStagePolicy.plan(
            requestedDB: 0, truePeakDBTP: nil, context: .make(headroomEnabled: true, equalizerEnabled: true)
        )
        #expect(equalizer.headroomDB == -3)

        let rate = GainStagePolicy.plan(
            requestedDB: 0, truePeakDBTP: nil, context: .make(headroomEnabled: true, playbackRate: 1.25)
        )
        #expect(rate.headroomDB == -3)

        // A blocked positive request applies nothing, so it is no cause.
        let blocked = GainStagePolicy.plan(requestedDB: 4.5, truePeakDBTP: nil, context: .make(headroomEnabled: true))
        #expect(blocked.headroomDB == 0)
        #expect(blocked.isUnity)

        let off = GainStagePolicy.plan(
            requestedDB: -1, truePeakDBTP: nil, context: .make(equalizerEnabled: true, playbackRate: 1.25)
        )
        #expect(off.headroomDB == 0, "headroom off never engages")
    }

    @Test("a measured peak folds into one net gain; an unknown peak keeps boost and trim apart")
    func peakSafeVersusUnknownPeakSplit() {
        let measured = GainStagePolicy.plan(requestedDB: 5, truePeakDBTP: -9, context: raiseWithHeadroom)
        #expect(measured.boostDB == 2)
        #expect(measured.trimDB == 0)
        #expect(measured.boostDB + measured.trimDB == measured.appliedDB + measured.headroomDB)

        let unknown = GainStagePolicy.plan(requestedDB: 5, truePeakDBTP: nil, context: raiseWithHeadroom)
        #expect(unknown.boostDB == 5)
        #expect(unknown.trimDB == -3)
        #expect(unknown.limit == .unknownPeak(capDB: 6))
        #expect(unknown.boostDB + unknown.trimDB == unknown.appliedDB + unknown.headroomDB)
    }

    // MARK: - The retired `renderedGainDB(forRequested:)` rule

    @Test(
        "the default settings render today's unity ceiling",
        arguments: [
            (Float(-6), Float(-6)), (0, 0), (4.5, 0), (.nan, 0), (.infinity, 0), (-.infinity, 0),
        ]
    )
    func defaultSettingsRenderTheUnityCeiling(request: Float, rendered: Float) {
        let plan = GainStagePlan.defaultSettings(requestedDB: request)
        #expect(plan.appliedDB == rendered)
        #expect(plan.trimDB == rendered)
        #expect(plan.boostDB == 0)
        #expect(plan.headroomDB == 0)
    }

    // MARK: - Plans

    @Test("an engine without a limiter renders a boosted plan's trim and reports only headroom")
    func withoutBoostKeepsTheTrim() {
        let measured = GainStagePolicy.plan(requestedDB: 4.5, truePeakDBTP: -9, context: raiseWithHeadroom)
        let renderedMeasured = measured.withoutBoost(.engine)
        #expect(renderedMeasured.isUnity)
        #expect(renderedMeasured.appliedDB == 0)
        #expect(renderedMeasured.headroomDB == 0)
        #expect(renderedMeasured.limit == .unsupported(.engine))

        let unknown = GainStagePolicy.plan(requestedDB: 9, truePeakDBTP: nil, context: raiseWithHeadroom)
        let renderedUnknown = unknown.withoutBoost(.channelLayout)
        #expect(renderedUnknown.boostDB == 0)
        #expect(renderedUnknown.trimDB == -3)
        #expect(renderedUnknown.appliedDB == 0)
        #expect(renderedUnknown.headroomDB == -3)
        #expect(renderedUnknown.limit == .unsupported(.channelLayout))

        let attenuated = GainStagePolicy.plan(requestedDB: -4, truePeakDBTP: nil, context: raiseWithHeadroom)
        #expect(attenuated.withoutBoost(.engine) == attenuated, "a plan without boost is unchanged")
    }

    @Test("plan values are clamped to their stages")
    func planInitClampsStages() {
        let plan = GainStagePlan(requestedDB: .nan, appliedDB: 2, headroomDB: 1, boostDB: -1, trimDB: 2, limit: .none)
        #expect(plan.requestedDB == 0)
        #expect(plan.headroomDB == 0)
        #expect(plan.boostDB == 0)
        #expect(plan.trimDB == 0)
        #expect(GainStagePlan.unity.isUnity)
        #expect(GainStagePlan.unity.limiterEngaged == false)
    }
}
