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

    @State private var isDragging = false
    @State private var dragStartProgress: Double?
    @State private var trackWidth: CGFloat = 1 // Avoid division by zero
    /// Haptic trigger, advanced when a scrub picks the thumb up and when it
    /// lets go. A scrub the system cancels stays silent.
    @State private var scrubFeedbackTrigger = 0

    /// Seconds moved by one VoiceOver adjustment when the duration is known.
    static let accessibilityStepSeconds: TimeInterval = 10
    /// Fraction moved by one VoiceOver adjustment when the duration is unknown.
    static let accessibilityFallbackStep = 0.05

    private var thumbSize: CGFloat {
        isDragging ? 18 : 12
    }

    private var trackHeight: CGFloat {
        isDragging ? 10 : 6
    }

    private var dragAnimation: Animation? {
        animationEnabled && !reduceMotion
            ? .spring(
                response: DesignTokens.Animation.collapseSpringResponse,
                dampingFraction: DesignTokens.Animation.collapseSpringDamping
            )
            : nil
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
                .frame(width: max(0, trackWidth * progress), height: trackHeight)
                .animation(dragAnimation, value: isDragging)

            // Thumb - always visible, expands on drag
            Circle()
                .fill(Color.white)
                .frame(width: thumbSize, height: thumbSize)
                .offset(x: thumbOffset)
                .animation(dragAnimation, value: isDragging)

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
            progress = Self.adjustedProgress(progress, steps: steps, duration: duration)
            onEditingChanged(true)
            onEditingChanged(false)
        }
    }

    private var thumbOffset: CGFloat {
        // Calculate offset so thumb center follows progress
        // At progress 0: thumb left edge at 0 (center at thumbSize/2)
        // At progress 1: thumb right edge at trackWidth (center at trackWidth - thumbSize/2)
        let availableTrackLength = trackWidth - thumbSize
        return availableTrackLength * progress
    }

    private func handleScrub(_ phase: HorizontalScrubGesture.Phase) {
        switch phase {
        case let .changed(translation):
            guard isEnabled || dragStartProgress != nil else { return }
            let start: Double
            if let dragStartProgress {
                start = dragStartProgress
            } else {
                start = progress
                dragStartProgress = start
                isDragging = true
                scrubFeedbackTrigger += 1
                onEditingChanged(true)
            }
            progress = Self.scrubbedProgress(from: start, translation: translation, trackWidth: trackWidth)
        case .ended:
            guard dragStartProgress != nil else { return }
            dragStartProgress = nil
            isDragging = false
            scrubFeedbackTrigger += 1
            onEditingChanged(false)
        case .cancelled:
            guard let start = dragStartProgress else { return }
            dragStartProgress = nil
            isDragging = false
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
    static func scrubbedProgress(from start: Double, translation: CGFloat, trackWidth: CGFloat) -> Double {
        guard trackWidth > 0, translation.isFinite else { return clamped(start) }
        return clamped(start + Double(translation / trackWidth))
    }

    /// Progress after `steps` VoiceOver adjustments: a fixed number of
    /// seconds each when the duration is known, otherwise a fixed fraction.
    static func adjustedProgress(_ progress: Double, steps: Int, duration: TimeInterval?) -> Double {
        let step = if let duration, duration.isFinite, duration > 0 {
            accessibilityStepSeconds / duration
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
        guard let duration, duration.isFinite, duration > 0 else {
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
        let start = Duration.seconds(Int(max(0, pointA))).formatted(style)
        guard let pointB = loop.pointB, pointB.isFinite else {
            return String(
                localized: "loop starts at \(start)",
                bundle: bundle,
                locale: locale,
                comment: "VoiceOver addition to playback progress while only loop point A is set"
            )
        }
        let end = Duration.seconds(Int(max(0, pointB))).formatted(style)
        return String(
            localized: "loop from \(start) to \(end)",
            bundle: bundle,
            locale: locale,
            comment: "VoiceOver addition to playback progress for an A-B loop"
        )
    }

    private static func clamped(_ value: Double) -> Double {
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
        /// Horizontal translation in points since the touch went down.
        case changed(translation: CGFloat)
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
        case .began, .changed:
            onPhase(.changed(translation: context.converter.localTranslation?.x ?? 0))
        case .ended:
            onPhase(.ended)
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
