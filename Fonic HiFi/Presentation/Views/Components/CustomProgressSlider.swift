//
//  CustomProgressSlider.swift
//  Fonic HiFi
//
//  Custom progress slider matching Apple Music's design:
//  - Track 6pt high, 10pt while scrubbing, so it holds its own beside the
//    system volume slider
//  - Circular thumb, visible at rest (12pt), expands on drag (18pt)
//  - Full 44pt touch target for HIG compliance
//  - Relative scrubbing: touching the bar never seeks. A horizontal drag moves
//    the progress by its translation, and a mostly vertical drag is left to
//    swipe-to-dismiss and scrolling.
//

import SwiftUI
import UIKit

@MainActor
struct CustomProgressSlider: View {
    @Binding var progress: Double
    /// `true` when scrubbing starts, `false` when it ends and the new
    /// progress should be committed.
    let onEditingChanged: (Bool) -> Void
    var abLoopState: ABLoopState?
    var duration: TimeInterval?
    var animationEnabled = true
    /// Called instead of `onEditingChanged(false)` when the system cancels a
    /// scrub. The progress is already restored to where the scrub started.
    var onEditingCancelled: (() -> Void)?
    /// Color of the A-B loop region and its markers.
    var loopTint: Color = .orange

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.locale) private var locale
    /// Off when nothing loaded can seek; the bar then shows its position only.
    @Environment(\.isEnabled) private var isEnabled

    @State private var scrub: Scrub?
    private var isDragging: Bool { scrub != nil }
    @State private var trackWidth: CGFloat = 1 // Avoid division by zero
    /// Haptic trigger, advanced when a scrub picks the thumb up and when it
    /// lets go. A scrub the system cancels stays silent.
    @State private var scrubFeedbackTrigger = 0

    /// Seconds moved by one VoiceOver adjustment when the duration is known.
    static let accessibilityStepSeconds: TimeInterval = 10
    /// Fraction moved by one VoiceOver adjustment when the duration is unknown.
    static let accessibilityFallbackStep = 0.05

    private static let thumbDiameter: CGFloat = 18

    private var trackHeight: CGFloat {
        isDragging ? 10 : 6
    }

    private var dragAnimation: Animation? {
        animationEnabled && !reduceMotion ? DesignTokens.Animation.recovery : nil
    }

    var body: some View {
        ZStack(alignment: .leading) {
            // Track background
            Capsule()
                .fill(Color.white.opacity(0.3))
                .frame(height: trackHeight)
                .animation(dragAnimation, value: isDragging)

            // A-B Loop region highlight
            if let loopState = abLoopState,
               let duration,
               duration > 0,
               let pointA = loopState.pointA {
                let aProgress = pointA / duration
                let bProgress = loopState.pointB.map { $0 / duration } ?? progress

                // Highlighted region
                Capsule()
                    .fill(loopTint.opacity(0.4))
                    .frame(
                        width: max(0, trackWidth * (bProgress - aProgress)),
                        height: trackHeight
                    )
                    .offset(x: trackWidth * aProgress)
                    .animation(dragAnimation, value: isDragging)
                    .transition(.opacity)
            }

            // Filled track
            Capsule()
                .fill(Color.white)
                .frame(height: trackHeight)
                .animation(dragAnimation, value: isDragging)
                .frame(width: max(0, trackWidth * progress))

            // Thumb - always visible, expands on drag
            Circle()
                .fill(Color.white)
                .frame(width: Self.thumbDiameter, height: Self.thumbDiameter)
                .scaleEffect(isDragging ? 1 : 2.0 / 3)
                .animation(dragAnimation, value: isDragging)
                .offset(x: max(0, trackWidth - Self.thumbDiameter) * progress)

            // A-B Loop markers
            if let loopState = abLoopState,
               let duration,
               duration > 0 {
                // Point A marker
                if let pointA = loopState.pointA {
                    let aProgress = pointA / duration
                    Rectangle()
                        .fill(loopTint)
                        .frame(width: 2, height: trackHeight + 6)
                        .offset(x: trackWidth * aProgress - 1)
                        .animation(dragAnimation, value: isDragging)
                        .transition(.opacity)
                }

                // Point B marker
                if let pointB = loopState.pointB {
                    let bProgress = pointB / duration
                    Rectangle()
                        .fill(loopTint)
                        .frame(width: 2, height: trackHeight + 6)
                        .offset(x: trackWidth * bProgress - 1)
                        .animation(dragAnimation, value: isDragging)
                        .transition(.opacity)
                }
            }
        }
        // The loop region and its markers fade in and out from here: an
        // animation on a marker cannot animate that marker's own insertion.
        .animation(dragAnimation, value: abLoopState)
        .opacity(isEnabled ? 1 : 0.6)
        .frame(height: 44, alignment: .center) // Full touch target
        .contentShape(Rectangle())
        .onGeometryChange(for: CGFloat.self) { proxy in
            proxy.size.width
        } action: { width in
            trackWidth = width
        }
        .gesture(HorizontalScrubGesture(onPhase: handleScrub))
        .overlay(alignment: .bottom) {
            if let scrub {
                let hint: LocalizedStringKey = scrub.isFine ? "Fine scrubbing" : "Slide up for fine scrubbing"
                Text(hint)
                    .font(.caption.weight(.semibold))
                    .multilineTextAlignment(.center)
                    .fixedSize(horizontal: false, vertical: true)
                    .foregroundStyle(.white)
                    .padding(.horizontal, 10)
                    .padding(.vertical, 4)
                    .background(.black, in: Capsule())
                    .offset(y: -46)
                    .allowsHitTesting(false)
                    .accessibilityHidden(true)
            }
        }
        .hapticFeedback(.impact(weight: .light), trigger: scrubFeedbackTrigger)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("Playback progress")
        .accessibilityValue(Self.accessibilityValue(
            progress: progress,
            duration: duration,
            loop: abLoopState,
            locale: locale
        ))
        .accessibilityAdjustableAction { direction in
            guard isEnabled else { return }
            let steps: Int
            switch direction {
            case .increment: steps = 1
            case .decrement: steps = -1
            @unknown default: return
            }
            adjust(steps: steps, seconds: Self.accessibilityStepSeconds)
        }
        .accessibilityAction(named: "Seek back 1 second") {
            adjust(steps: -1, seconds: 1)
        }
        .accessibilityAction(named: "Seek forward 1 second") {
            adjust(steps: 1, seconds: 1)
        }
    }

    private func adjust(steps: Int, seconds: TimeInterval) {
        guard isEnabled, !isDragging else { return }
        onEditingChanged(true)
        progress = Self.adjustedProgress(progress, steps: steps, duration: duration, seconds: seconds)
        onEditingChanged(false)
    }

    struct Scrub {
        let start: Double
        private(set) var isFine = false
        private var previousX: CGFloat = 0

        init(start: Double) {
            self.start = start
        }

        /// Change the gain only for new movement. A small gap between entering
        /// and leaving precision mode prevents chatter near the boundary.
        mutating func update(progress: Double, translation: CGPoint, trackWidth: CGFloat) -> Double {
            guard translation.x.isFinite, translation.y.isFinite else { return progress }
            isFine = translation.y <= (isFine ? -32 : -48)
            let delta = translation.x - previousX
            previousX = translation.x
            return CustomProgressSlider.scrubbedProgress(
                from: progress, translation: isFine ? delta / 4 : delta, trackWidth: trackWidth
            )
        }
    }

    private func handleScrub(_ phase: HorizontalScrubGesture.Phase) {
        switch phase {
        case let .changed(translation):
            guard isEnabled || isDragging else { return }
            if !isDragging {
                scrubFeedbackTrigger += 1
                onEditingChanged(true)
            }
            var current = scrub ?? Scrub(start: progress)
            progress = current.update(progress: progress, translation: translation, trackWidth: trackWidth)
            scrub = current
        case .ended:
            guard isDragging else { return }
            scrub = nil
            scrubFeedbackTrigger += 1
            onEditingChanged(false)
        case .cancelled:
            guard let start = scrub?.start else { return }
            scrub = nil
            progress = start
            if let onEditingCancelled {
                onEditingCancelled()
            } else {
                onEditingChanged(false)
            }
        }
    }

    // MARK: - Scrubbing and Accessibility Values

    /// Whether a drag that starts on the bar is a scrub: its movement so far
    /// is mostly horizontal or, before any movement registers, its velocity
    /// is. Anything else is left to swipe-to-dismiss and scrolling.
    static func beginsScrub(translation: CGPoint, velocity: CGPoint) -> Bool {
        if translation != .zero {
            return abs(translation.x) > abs(translation.y)
        }
        return abs(velocity.x) > abs(velocity.y)
    }

    /// Progress after dragging `translation` points from `start` along a
    /// track `trackWidth` points wide, clamped to the track.
    nonisolated static func scrubbedProgress(from start: Double, translation: CGFloat, trackWidth: CGFloat) -> Double {
        guard trackWidth > 0, translation.isFinite else { return clamped(start) }
        return clamped(start + Double(translation / trackWidth))
    }

    /// Progress after `steps` VoiceOver adjustments: a fixed number of
    /// seconds each when the duration is known, otherwise a fixed fraction.
    static func adjustedProgress(
        _ progress: Double, steps: Int, duration: TimeInterval?, seconds: TimeInterval = accessibilityStepSeconds
    ) -> Double {
        let step = if let duration, duration.isFinite, duration > 0 {
            seconds / duration
        } else {
            accessibilityFallbackStep
        }
        return clamped(progress + step * Double(steps))
    }

    /// Spoken position, such as "1 minute, 5 seconds of 4 minutes". Falls
    /// back to a percentage while the duration is unknown.
    static func accessibilityValue(
        progress: Double,
        duration: TimeInterval?,
        loop: ABLoopState? = nil,
        locale: Locale = .current,
        bundle: Bundle = .main
    ) -> String {
        let position = clamped(progress)
        guard let duration, LocalizedFormatters.playbackSeconds(duration) > 0 else {
            let percent = Int(position * 100)
            return String(
                localized: "\(percent) percent",
                bundle: bundle,
                locale: locale,
                comment: "VoiceOver value for playback progress when the track length is unknown"
            )
        }

        let style = Duration.UnitsFormatStyle(
            allowedUnits: [.hours, .minutes, .seconds],
            width: .wide
        ).locale(locale)
        // Whole seconds like the visible time labels; the small tolerance keeps
        // a 10-second step from reading as 9 after floating-point rounding.
        let elapsed = Duration.seconds(Int((position * duration + 0.001).rounded(.down))).formatted(style)
        let total = Duration.seconds(Int(duration)).formatted(style)
        let value = String(
            localized: "\(elapsed) of \(total)",
            bundle: bundle,
            locale: locale,
            comment: "VoiceOver value for playback progress: elapsed time of total time"
        )
        guard let loopDescription = loopAccessibilityDescription(loop, style: style, locale: locale, bundle: bundle) else {
            return value
        }
        return "\(value), \(loopDescription)"
    }

    /// The A-B loop the bar marks, such as "loop from 1 minute, 5 seconds to
    /// 2 minutes, 10 seconds", or only its start while B is not set yet.
    private static func loopAccessibilityDescription(
        _ loop: ABLoopState?,
        style: Duration.UnitsFormatStyle,
        locale: Locale,
        bundle: Bundle
    ) -> String? {
        guard let loop, let pointA = loop.pointA, pointA.isFinite else { return nil }
        let start = Duration.seconds(Int(LocalizedFormatters.playbackSeconds(pointA))).formatted(style)
        guard let pointB = loop.pointB, pointB.isFinite else {
            return String(
                localized: "loop starts at \(start)",
                bundle: bundle,
                locale: locale,
                comment: "VoiceOver addition to playback progress while only loop point A is set"
            )
        }
        let end = Duration.seconds(Int(LocalizedFormatters.playbackSeconds(pointB))).formatted(style)
        return String(
            localized: "loop from \(start) to \(end)",
            bundle: bundle,
            locale: locale,
            comment: "VoiceOver addition to playback progress for an A-B loop"
        )
    }

    nonisolated private static func clamped(_ value: Double) -> Double {
        guard value.isFinite else { return 0 }
        return min(1, max(0, value))
    }
}

// MARK: - Horizontal Scrub Gesture

/// A one-finger pan that begins only for mostly horizontal movement. A
/// vertical swipe that starts on the bar fails this gesture, so the zoom
/// transition's swipe-down dismissal and surrounding scroll views keep it.
private struct HorizontalScrubGesture: UIGestureRecognizerRepresentable {
    enum Phase {
        case changed(translation: CGPoint)
        case ended
        case cancelled
    }

    let onPhase: (Phase) -> Void

    func makeCoordinator(converter _: CoordinateSpaceConverter) -> Coordinator {
        Coordinator()
    }

    func makeUIGestureRecognizer(context: Context) -> UIPanGestureRecognizer {
        let recognizer = UIPanGestureRecognizer()
        recognizer.maximumNumberOfTouches = 1
        recognizer.delegate = context.coordinator
        return recognizer
    }

    func handleUIGestureRecognizerAction(_ recognizer: UIPanGestureRecognizer, context: Context) {
        switch recognizer.state {
        case .began, .changed, .ended:
            // UIKit can deliver the last movement with the release.
            if let translation = context.converter.localTranslation {
                onPhase(.changed(translation: translation))
            }
            if recognizer.state == .ended { onPhase(.ended) }
        case .cancelled, .failed:
            onPhase(.cancelled)
        default:
            break
        }
    }

    @MainActor
    final class Coordinator: NSObject, UIGestureRecognizerDelegate {
        func gestureRecognizerShouldBegin(_ gestureRecognizer: UIGestureRecognizer) -> Bool {
            guard let pan = gestureRecognizer as? UIPanGestureRecognizer else { return true }
            return CustomProgressSlider.beginsScrub(
                translation: pan.translation(in: pan.view),
                velocity: pan.velocity(in: pan.view)
            )
        }

        /// Scrolling and swipe-to-dismiss pans wait for this gesture to fail,
        /// which it does as soon as the movement reads as vertical, so a
        /// horizontal scrub is never taken over by them.
        func gestureRecognizer(
            _: UIGestureRecognizer,
            shouldBeRequiredToFailBy otherGestureRecognizer: UIGestureRecognizer
        ) -> Bool {
            otherGestureRecognizer is UIPanGestureRecognizer
        }
    }
}

// MARK: - Preview

#Preview {
    @Previewable @State var progress = 0.5

    VStack(spacing: 40) {
        CustomProgressSlider(progress: $progress, onEditingChanged: { _ in }, duration: 240)
            .padding(.horizontal, 24)

        Text("Progress: \(Int(progress * 100))%")
            .foregroundStyle(.white)
    }
    .padding()
    .background(Color.black)
}
