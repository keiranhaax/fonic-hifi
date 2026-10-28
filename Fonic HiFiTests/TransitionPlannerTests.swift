@testable import Fonic_HiFi
import Foundation
import XCTest

final class TransitionPlannerTests: XCTestCase {
    func testOffAndCrossfadeModesIgnoreAnalyses() {
        let outgoing = makeEndpoint(profile: makeProfile(fadeOutSeconds: 6, fadeInSeconds: 0))
        let incoming = makeEndpoint(profile: makeProfile(fadeOutSeconds: 0, fadeInSeconds: 4))

        XCTAssertEqual(TransitionPlanner.plan(from: outgoing, to: incoming, mode: .off, crossfadeDuration: 3), .gapless)
        XCTAssertEqual(
            TransitionPlanner.plan(from: outgoing, to: incoming, mode: .crossfade, crossfadeDuration: 3),
            .crossfade(duration: 3)
        )
        XCTAssertEqual(
            TransitionPlanner.plan(from: outgoing, to: incoming, mode: .crossfade, crossfadeDuration: 0),
            .gapless
        )
    }

    func testAlbumConsecutiveTracksStayGapless() {
        let outgoing = makeEndpoint(album: "Album", disc: 1, number: 3, profile: makeProfile(fadeOutSeconds: 6, fadeInSeconds: 0))
        let incoming = makeEndpoint(album: "Album", disc: 1, number: 4, profile: makeProfile(fadeOutSeconds: 0, fadeInSeconds: 4))
        XCTAssertEqual(TransitionPlanner.plan(from: outgoing, to: incoming, mode: .smart, crossfadeDuration: 3), .gapless)

        let otherDisc = makeEndpoint(album: "Album", disc: 2, number: 4, profile: incoming.profile)
        XCTAssertNotEqual(TransitionPlanner.plan(from: outgoing, to: otherDisc, mode: .smart, crossfadeDuration: 3), .gapless)
        let skipped = makeEndpoint(album: "Album", disc: 1, number: 5, profile: incoming.profile)
        XCTAssertNotEqual(TransitionPlanner.plan(from: outgoing, to: skipped, mode: .smart, crossfadeDuration: 3), .gapless)
        let unnumbered = makeEndpoint(album: "Album", disc: 1, number: nil, profile: incoming.profile)
        XCTAssertNotEqual(TransitionPlanner.plan(from: outgoing, to: unnumbered, mode: .smart, crossfadeDuration: 3), .gapless)
    }

    func testMissingAnalysisFallsBackToTheConfiguredCrossfade() {
        let analyzed = makeEndpoint(profile: makeProfile(fadeOutSeconds: 6, fadeInSeconds: 0))
        let unanalyzed = makeEndpoint(profile: nil)

        XCTAssertEqual(
            TransitionPlanner.plan(from: analyzed, to: unanalyzed, mode: .smart, crossfadeDuration: 2),
            .crossfade(duration: 2)
        )
        XCTAssertEqual(
            TransitionPlanner.plan(from: unanalyzed, to: analyzed, mode: .smart, crossfadeDuration: 0),
            .gapless
        )
    }

    func testLongFadeOutIntoQuietIntroOverlapsUpToTheCap() {
        let outgoing = makeEndpoint(profile: makeProfile(fadeOutSeconds: 9, fadeInSeconds: 0))
        let incoming = makeEndpoint(profile: makeProfile(fadeOutSeconds: 0, fadeInSeconds: 4))

        XCTAssertEqual(
            TransitionPlanner.plan(from: outgoing, to: incoming, mode: .smart, crossfadeDuration: 0),
            .overlap(seconds: 13)
        )

        let longer = makeEndpoint(profile: makeProfile(fadeOutSeconds: 12, fadeInSeconds: 0))
        XCTAssertEqual(
            TransitionPlanner.plan(from: longer, to: incoming, mode: .smart, crossfadeDuration: 0),
            .overlap(seconds: TransitionPlanner.maximumOverlap)
        )
    }

    func testHardEdgesPlayGapless() {
        let outgoing = makeEndpoint(profile: makeProfile(fadeOutSeconds: 0, fadeInSeconds: 0))
        let incoming = makeEndpoint(profile: makeProfile(fadeOutSeconds: 0, fadeInSeconds: 0))

        XCTAssertEqual(
            TransitionPlanner.plan(from: outgoing, to: incoming, mode: .smart, crossfadeDuration: 4),
            .gapless
        )
    }

    func testGainOffsetsMoveTheHandoverLevel() {
        // The outgoing fade-out crosses -16 LUFS 6 s before the end and -10
        // LUFS 12 s before the end. Attenuating it by 6 dB means its rendered
        // level reaches -16 where its raw level is -10: the overlap doubles.
        let outgoing = makeEndpoint(
            profile: TrackLoudnessProfile(
                trackID: UUID(),
                integratedLoudnessLUFS: -10,
                startRamp: [LoudnessRampPoint(seconds: 0, loudnessLUFS: -105)],
                endRamp: [
                    LoudnessRampPoint(seconds: 0, loudnessLUFS: -105),
                    LoudnessRampPoint(seconds: 6, loudnessLUFS: -16),
                    LoudnessRampPoint(seconds: 12, loudnessLUFS: -10),
                ],
                analyzedAt: Date(),
                sourceFileSize: 1,
                sourceDateModified: Date()
            )
        )
        let incoming = makeEndpoint(profile: makeProfile(fadeOutSeconds: 0, fadeInSeconds: 0))

        XCTAssertEqual(
            TransitionPlanner.plan(from: outgoing, to: incoming, mode: .smart, crossfadeDuration: 0),
            .overlap(seconds: 6)
        )
        let attenuated = TransitionPlanner.Endpoint(
            albumKey: nil, discNumber: nil, trackNumber: nil, profile: outgoing.profile, gainDB: -6
        )
        XCTAssertEqual(
            TransitionPlanner.plan(from: attenuated, to: incoming, mode: .smart, crossfadeDuration: 0),
            .overlap(seconds: 12)
        )
        let interpolated = TransitionPlanner.Endpoint(
            albumKey: nil, discNumber: nil, trackNumber: nil, profile: outgoing.profile, gainDB: -3
        )
        XCTAssertEqual(
            TransitionPlanner.plan(from: interpolated, to: incoming, mode: .smart, crossfadeDuration: 0),
            .overlap(seconds: 9)
        )
    }

    func testRampTimeInterpolatesAndClampsAtTheEnds() {
        let ramp = [
            LoudnessRampPoint(seconds: 0, loudnessLUFS: -105),
            LoudnessRampPoint(seconds: 2, loudnessLUFS: -30),
            LoudnessRampPoint(seconds: 6, loudnessLUFS: -20),
        ]
        XCTAssertEqual(LoudnessRamps.time(onRamp: ramp, reaching: -200), 0)
        XCTAssertEqual(LoudnessRamps.time(onRamp: ramp, reaching: -30), 2)
        XCTAssertEqual(LoudnessRamps.time(onRamp: ramp, reaching: -25), 4)
        XCTAssertEqual(LoudnessRamps.time(onRamp: ramp, reaching: -20), 6)
        XCTAssertEqual(LoudnessRamps.time(onRamp: ramp, reaching: -5), 6)
        XCTAssertNil(LoudnessRamps.time(onRamp: [], reaching: -16))
    }

    func testRampExtractionStampsStartsAtBlockStartAndEndsAtBlockEnd() throws {
        // 10 Hz momentary curve: 1 s of silence, then -20 LUFS, then the last
        // five blocks fall away.
        var curve = Array(repeating: -Float.infinity, count: 10)
        curve += Array(repeating: -20, count: 40)
        curve += [-24, -30, -40, -60, -90]
        let start = LoudnessRamps.startRamp(momentary: curve)
        XCTAssertEqual(start.first, LoudnessRampPoint(seconds: 0, loudnessLUFS: -105))
        XCTAssertEqual(start.last, LoudnessRampPoint(seconds: 1.0, loudnessLUFS: -21))
        XCTAssertEqual(start.count, 2, "every level up to -21 is first reached by the same block")

        // 55 blocks at a 100 ms hop span 5.8 s; the last one ends at the end.
        let duration: Float = 5.8
        let end = LoudnessRamps.endRamp(momentary: curve, duration: duration)
        XCTAssertEqual(end.first?.loudnessLUFS, -105)
        XCTAssertEqual(end.first?.seconds ?? -1, 0, accuracy: 0.001)
        let loudest = try XCTUnwrap(end.last)
        XCTAssertEqual(loudest.loudnessLUFS, -21)
        XCTAssertEqual(loudest.seconds, duration - (49 * 0.1 + 0.4), accuracy: 0.001)
        XCTAssertTrue(zip(end, end.dropFirst()).allSatisfy { $0.seconds <= $1.seconds && $0.loudnessLUFS < $1.loudnessLUFS })
    }

    // MARK: - Helpers

    private func makeEndpoint(
        album: String? = nil,
        disc: Int? = nil,
        number: Int? = nil,
        profile: TrackLoudnessProfile?
    ) -> TransitionPlanner.Endpoint {
        TransitionPlanner.Endpoint(albumKey: album, discNumber: disc, trackNumber: number, profile: profile, gainDB: 0)
    }

    /// A track at -14 LUFS whose fade-in reaches the target `fadeInSeconds`
    /// into the track and whose fade-out leaves it `fadeOutSeconds` before
    /// the end, with linear ramps below and above the target.
    private func makeProfile(fadeOutSeconds: Float, fadeInSeconds: Float) -> TrackLoudnessProfile {
        TrackLoudnessProfile(
            trackID: UUID(),
            integratedLoudnessLUFS: -14,
            startRamp: [
                LoudnessRampPoint(seconds: 0, loudnessLUFS: -105),
                LoudnessRampPoint(seconds: fadeInSeconds, loudnessLUFS: -16),
                LoudnessRampPoint(seconds: fadeInSeconds + 0.5, loudnessLUFS: -12),
            ],
            endRamp: [
                LoudnessRampPoint(seconds: 0, loudnessLUFS: -105),
                LoudnessRampPoint(seconds: fadeOutSeconds, loudnessLUFS: -16),
                LoudnessRampPoint(seconds: fadeOutSeconds + 0.5, loudnessLUFS: -12),
            ],
            analyzedAt: Date(),
            sourceFileSize: 1,
            sourceDateModified: Date()
        )
    }
}
