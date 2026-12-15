@testable import Fonic_HiFi
import SwiftUI
import XCTest

@MainActor
final class NowPlayingFormattingTests: XCTestCase {
    private let english = Locale(identifier: "en_US")
    private let french = Locale(identifier: "fr_FR")

    // MARK: - Playback Speed

    func testMenuTitlesCarryTheirCurrentValue() {
        XCTAssertEqual(
            NowPlayingContent.menuTitle("Playback Speed", value: "1.25×", locale: english),
            "Playback Speed · 1.25×"
        )
    }

    func testOverflowBadgePrefersTheRunningTimerThenAChangedSpeed() {
        XCTAssertEqual(
            NowPlayingContent.overflowBadge(sleepTimerRemainingSeconds: 12 * 60, speed: 1.5, locale: english),
            "12m"
        )
        XCTAssertEqual(
            NowPlayingContent.overflowBadge(sleepTimerRemainingSeconds: nil, speed: 1.25, locale: english),
            "1.25×"
        )
        XCTAssertNil(NowPlayingContent.overflowBadge(sleepTimerRemainingSeconds: nil, speed: 1.0, locale: english))
    }

    func testCoverSwipeRequiresLeftwardIntentAndAReleaseOnTheSameEntry() {
        let entry = UUID()
        let track = UUID()
        var swipe = CoverSwipe(entryID: entry, trackID: track, width: 400, translation: CGPoint(x: -112, y: 4))
        func accepts(_ velocity: CGPoint = .zero) -> Bool {
            swipe.shouldAdvance(velocity: velocity, entryID: entry, trackID: track, hasNext: true)
        }
        XCTAssertTrue(accepts())
        XCTAssertEqual(swipe.progress, 1)
        XCTAssertFalse(accepts(CGPoint(x: 420, y: 0)), "Reversing cancels a long drag")
        XCTAssertFalse(swipe.shouldAdvance(velocity: .zero, entryID: UUID(), trackID: track, hasNext: true))
        XCTAssertFalse(swipe.shouldAdvance(velocity: .zero, entryID: entry, trackID: UUID(), hasNext: true))
        XCTAssertFalse(swipe.shouldAdvance(velocity: .zero, entryID: entry, trackID: track, hasNext: false))
        swipe.translation = CGPoint(x: -40, y: 0)
        XCTAssertFalse(accepts())
        XCTAssertTrue(accepts(CGPoint(x: -900, y: 0)))
        swipe.translation = CGPoint(x: -15, y: 0)
        XCTAssertFalse(accepts(CGPoint(x: -900, y: 0)))
        swipe.translation = CGPoint(x: -112, y: 120)
        XCTAssertFalse(accepts())
        swipe.translation = CGPoint(x: 120, y: 0)
        XCTAssertFalse(accepts())
        XCTAssertFalse(CoverSwipe.begins(translation: .zero, velocity: CGPoint(x: 0, y: 800)))
        XCTAssertTrue(CoverSwipe.begins(translation: .zero, velocity: CGPoint(x: -800, y: 5)))
    }

    func testHeaderDragClosesOnlyOnAMostlyVerticalDownwardPull() {
        XCTAssertTrue(NowPlayingContent.headerDragDismisses(
            translation: CGSize(width: 4, height: 90), predictedEnd: CGSize(width: 4, height: 90)
        ))
        XCTAssertTrue(NowPlayingContent.headerDragDismisses(
            translation: CGSize(width: 0, height: 30), predictedEnd: CGSize(width: 0, height: 200)
        ), "A short fling counts")
        XCTAssertFalse(NowPlayingContent.headerDragDismisses(
            translation: CGSize(width: 0, height: 30), predictedEnd: CGSize(width: 0, height: 40)
        ))
        XCTAssertFalse(NowPlayingContent.headerDragDismisses(
            translation: CGSize(width: 120, height: 90), predictedEnd: CGSize(width: 200, height: 150)
        ), "A sideways drag is not a pull down")
        XCTAssertFalse(NowPlayingContent.headerDragDismisses(
            translation: CGSize(width: 0, height: -90), predictedEnd: CGSize(width: 0, height: -200)
        ))
    }

    func testSpeedShowsUpToTwoFractionDigits() {
        let labels = NowPlayingContent.playbackSpeedOptions.map {
            NowPlayingContent.formatSpeed($0, locale: english)
        }

        XCTAssertEqual(labels, ["0.5×", "0.75×", "1×", "1.25×", "1.5×", "1.75×", "2×"])
    }

    func testSpeedUsesLocaleDecimalSeparator() {
        XCTAssertEqual(NowPlayingContent.formatSpeed(1.25, locale: french), "1,25×")
        XCTAssertEqual(NowPlayingContent.formatSpeed(0.75, locale: french), "0,75×")
    }

    // MARK: - Sleep Timer Badge

    func testTimerBadgeRoundsTheFinalMinuteUp() {
        XCTAssertEqual(NowPlayingContent.formatTimerBadge(1, locale: english), "1m")
        XCTAssertEqual(NowPlayingContent.formatTimerBadge(59, locale: english), "1m")
        XCTAssertEqual(NowPlayingContent.formatTimerBadge(60, locale: english), "1m")
        XCTAssertEqual(NowPlayingContent.formatTimerBadge(61, locale: english), "2m")
        XCTAssertEqual(NowPlayingContent.formatTimerBadge(29 * 60 + 1, locale: english), "30m")
    }

    func testTimerBadgeKeepsMinutesPastTheHour() {
        XCTAssertEqual(NowPlayingContent.formatTimerBadge(60 * 60, locale: english), "1h")
        XCTAssertEqual(NowPlayingContent.formatTimerBadge(90 * 60, locale: english), "1h 30m")
        XCTAssertEqual(NowPlayingContent.formatTimerBadge(89 * 60 + 30, locale: english), "1h 30m")
        XCTAssertEqual(NowPlayingContent.formatTimerBadge(125 * 60, locale: english), "2h 5m")
    }

    func testTimerBadgeNeverGoesNegative() {
        XCTAssertEqual(NowPlayingContent.formatTimerBadge(0, locale: english), "0m")
        XCTAssertEqual(NowPlayingContent.formatTimerBadge(-30, locale: english), "0m")
    }

    func testSleepTimerPresetsUseLocalizedDurations() {
        let titles = SleepTimerSheet.presetMinutes.map {
            SleepTimerSheet.presetTitle(minutes: $0, locale: english)
        }

        XCTAssertEqual(
            titles,
            ["5 minutes", "10 minutes", "15 minutes", "30 minutes", "45 minutes", "1 hour"]
        )
        // French separates the number and unit with a no-break space.
        XCTAssertEqual(
            SleepTimerSheet.presetTitle(minutes: 60, locale: french)
                .replacingOccurrences(of: "\u{00A0}", with: " ")
                .replacingOccurrences(of: "\u{202F}", with: " "),
            "1 heure"
        )
    }

    // MARK: - Progress Slider

    func testProgressValueSpeaksElapsedOfTotalTime() {
        XCTAssertEqual(
            CustomProgressSlider.accessibilityValue(progress: 0.5, duration: 130, locale: english),
            "1 minute, 5 seconds of 2 minutes, 10 seconds"
        )
        XCTAssertEqual(
            CustomProgressSlider.accessibilityValue(progress: 0.25, duration: 240, locale: english),
            "1 minute of 4 minutes"
        )
        XCTAssertEqual(
            CustomProgressSlider.accessibilityValue(progress: 0, duration: 240, locale: english),
            "0 seconds of 4 minutes"
        )
    }

    func testEligibilityBesideThePillBelongsToTheTrackOnScreen() {
        let current = UUID()
        let previous = UUID()

        XCTAssertEqual(
            NowPlayingContent.signalPathEligibility(.eligible, measuredFor: current, currentTrackID: current),
            .eligible
        )
        XCTAssertEqual(
            NowPlayingContent.signalPathEligibility(.eligible, measuredFor: previous, currentTrackID: current),
            .unavailable,
            "A verdict left from the previous track must not show after a track change"
        )
        XCTAssertEqual(
            NowPlayingContent.signalPathEligibility(.ineligible, measuredFor: nil, currentTrackID: current),
            .unavailable
        )
        XCTAssertEqual(
            NowPlayingContent.signalPathEligibility(.eligible, measuredFor: current, currentTrackID: nil),
            .unavailable
        )
    }

    func testProgressValueNamesTheABLoop() {
        XCTAssertEqual(
            CustomProgressSlider.accessibilityValue(
                progress: 0.5,
                duration: 240,
                loop: ABLoopState(isEnabled: true, pointA: 65, pointB: 130),
                locale: english
            ),
            "2 minutes of 4 minutes, loop from 1 minute, 5 seconds to 2 minutes, 10 seconds"
        )
        XCTAssertEqual(
            CustomProgressSlider.accessibilityValue(
                progress: 0.5,
                duration: 240,
                loop: ABLoopState(pointA: 30),
                locale: english
            ),
            "2 minutes of 4 minutes, loop starts at 30 seconds"
        )
        XCTAssertEqual(
            CustomProgressSlider.accessibilityValue(progress: 0.5, duration: 240, loop: ABLoopState(), locale: english),
            "2 minutes of 4 minutes"
        )
    }

    func testProgressValueFallsBackToPercentWithoutDuration() {
        for duration in [nil, 0, -1, .nan, .infinity] as [TimeInterval?] {
            XCTAssertEqual(
                CustomProgressSlider.accessibilityValue(progress: 0.42, duration: duration, locale: english),
                "42 percent"
            )
        }
    }

    func testVoiceOverStepsMoveByTenSecondsWhenDurationIsKnown() {
        let duration: TimeInterval = 240
        let start = 60 / duration

        let forward = CustomProgressSlider.adjustedProgress(start, steps: 1, duration: duration)
        let back = CustomProgressSlider.adjustedProgress(start, steps: -1, duration: duration)

        XCTAssertEqual(forward * duration, 70, accuracy: 0.0001)
        XCTAssertEqual(back * duration, 50, accuracy: 0.0001)
        XCTAssertEqual(
            CustomProgressSlider.accessibilityValue(progress: forward, duration: duration, locale: english),
            "1 minute, 10 seconds of 4 minutes"
        )
    }

    func testVoiceOverStepsStayInsideTheTrack() {
        XCTAssertEqual(CustomProgressSlider.adjustedProgress(0.99, steps: 1, duration: 60), 1)
        XCTAssertEqual(CustomProgressSlider.adjustedProgress(0.01, steps: -1, duration: 60), 0)
        XCTAssertEqual(CustomProgressSlider.adjustedProgress(0.5, steps: 1, duration: nil), 0.55, accuracy: 0.0001)
    }

    func testScrubbingIsRelativeToTheProgressAtDragStart() {
        // A drag moves by its own length, wherever on the bar it started.
        XCTAssertEqual(
            CustomProgressSlider.scrubbedProgress(from: 0.1, translation: 45, trackWidth: 100),
            0.55,
            accuracy: 0.0001
        )
        XCTAssertEqual(
            CustomProgressSlider.scrubbedProgress(from: 0.6, translation: -30, trackWidth: 200),
            0.45,
            accuracy: 0.0001
        )
        XCTAssertEqual(CustomProgressSlider.scrubbedProgress(from: 0.3, translation: 0, trackWidth: 100), 0.3)
    }

    func testPrecisionScrubChangesOnlyNewHorizontalMovementAndKeepsCancelPosition() {
        var drag = CustomProgressSlider.Scrub(start: 0.25)
        var position = drag.start
        func move(_ x: CGFloat, _ y: CGFloat) {
            position = drag.update(progress: position, translation: CGPoint(x: x, y: y), trackWidth: 200)
        }
        move(50, 0)
        XCTAssertEqual(position, 0.5)
        move(50, -52)
        XCTAssertTrue(drag.isFine)
        XCTAssertEqual(position, 0.5)
        move(90, -42)
        XCTAssertEqual(position, 0.55, accuracy: 0.0001)
        move(90, -12)
        XCTAssertFalse(drag.isFine)
        XCTAssertEqual(position, 0.55, accuracy: 0.0001)
        move(80, 0)
        XCTAssertEqual(position, 0.5, accuracy: 0.0001)
        XCTAssertEqual(drag.start, 0.25)
    }

    func testScrubReversesImmediatelyAtTheEndAndIgnoresDuplicateRelease() {
        var drag = CustomProgressSlider.Scrub(start: 0.98)
        let end = drag.update(progress: drag.start, translation: CGPoint(x: 20, y: 0), trackWidth: 100)
        XCTAssertEqual(end, 1)
        let reversal = CGPoint(x: 16, y: 0)
        let position = drag.update(progress: end, translation: reversal, trackWidth: 100)
        XCTAssertEqual(position, 0.96, accuracy: 0.0001)
        XCTAssertEqual(drag.update(progress: position, translation: reversal, trackWidth: 100), position)
    }

    func testFineVoiceOverActionsSeekByOneSecondAndClampAtTheEdges() {
        XCTAssertEqual(CustomProgressSlider.adjustedProgress(0.25, steps: 1, duration: 100, seconds: 1), 0.26)
        XCTAssertEqual(CustomProgressSlider.adjustedProgress(0.25, steps: -1, duration: 100, seconds: 1), 0.24)
        XCTAssertEqual(CustomProgressSlider.adjustedProgress(0.99, steps: 1, duration: 8, seconds: 1), 1)
        XCTAssertEqual(CustomProgressSlider.adjustedProgress(0.01, steps: -1, duration: 8, seconds: 1), 0)
    }

    func testOnlyMostlyHorizontalDragsBeginScrubbing() {
        XCTAssertTrue(CustomProgressSlider.beginsScrub(translation: CGPoint(x: 12, y: 3), velocity: .zero))
        XCTAssertTrue(CustomProgressSlider.beginsScrub(translation: CGPoint(x: -12, y: 3), velocity: .zero))
        // Swipe-to-dismiss and scrolling keep vertical and diagonal drags.
        XCTAssertFalse(CustomProgressSlider.beginsScrub(translation: CGPoint(x: 3, y: 12), velocity: .zero))
        XCTAssertFalse(CustomProgressSlider.beginsScrub(translation: CGPoint(x: 8, y: -8), velocity: .zero))
        // Before movement registers, the velocity decides.
        XCTAssertTrue(CustomProgressSlider.beginsScrub(translation: .zero, velocity: CGPoint(x: 400, y: 50)))
        XCTAssertFalse(CustomProgressSlider.beginsScrub(translation: .zero, velocity: CGPoint(x: 50, y: 400)))
    }

    func testScrubbingClampsToTheTrackAndIgnoresInvalidGeometry() {
        XCTAssertEqual(CustomProgressSlider.scrubbedProgress(from: 0.9, translation: 50, trackWidth: 100), 1)
        XCTAssertEqual(CustomProgressSlider.scrubbedProgress(from: 0.1, translation: -50, trackWidth: 100), 0)
        XCTAssertEqual(CustomProgressSlider.scrubbedProgress(from: 0.4, translation: 20, trackWidth: 0), 0.4)
        XCTAssertEqual(CustomProgressSlider.scrubbedProgress(from: 0.4, translation: .nan, trackWidth: 100), 0.4)
    }
}
