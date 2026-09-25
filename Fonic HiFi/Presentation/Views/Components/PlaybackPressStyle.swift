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
                allowsMotion
                    ? .spring(
                        response: DesignTokens.Animation.collapseSpringResponse,
                        dampingFraction: DesignTokens.Animation.collapseSpringDamping
                    )
                    : nil,
                value: configuration.isPressed
            )
    }
}
