import SwiftUI

/// Brief tactile feedback shared by playback controls and artwork play targets.
struct PlaybackPressStyle: ButtonStyle {
    var animated = true
    var pressedScale: CGFloat = 0.94
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    func makeBody(configuration: Configuration) -> some View {
        let allowsMotion = animated && !reduceMotion
        configuration.label
            .scaleEffect(allowsMotion && configuration.isPressed ? pressedScale : 1)
            .opacity(configuration.isPressed ? 0.8 : 1)
            .animation(
                allowsMotion ? DesignTokens.Animation.press : nil,
                value: configuration.isPressed
            )
    }
}

extension Image {
    /// Move only the glyph, keeping the control and its hit area stationary.
    @ViewBuilder
    func skipFeedback(forward: Bool, trigger: Int, enabled: Bool) -> some View {
        if enabled {
            keyframeAnimator(initialValue: CGFloat.zero, trigger: trigger) { content, offset in
                content.offset(x: offset)
            } keyframes: { _ in
                CubicKeyframe(forward ? 4 : -4, duration: 0.08)
                CubicKeyframe(0, duration: 0.14)
            }
        } else {
            self
        }
    }
}
