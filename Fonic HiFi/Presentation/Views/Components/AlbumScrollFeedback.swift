import SwiftUI

/// One selection per leading album or row, with no catch-up burst after a fling.
struct AlbumScrollSteps {
    private var leading: Int?
    private var isUserScroll = false
    private var lastTick: ContinuousClock.Instant?
    private(set) var tick = 0

    mutating func changePhase(to phase: ScrollPhase) {
        if phase == .interacting {
            isUserScroll = true
        } else if phase != .decelerating {
            isUserScroll = false
        }
    }

    mutating func update(visible: [Int], now: ContinuousClock.Instant = .now) {
        let next = visible.min()
        let previous = leading
        leading = next
        guard isUserScroll, let next, let previous, next != previous else { return }
        if let lastTick, now - lastTick < .milliseconds(80) { return }
        lastTick = now
        tick &+= 1
    }
}

struct AlbumScrollFeedback: ViewModifier {
    @State private var steps = AlbumScrollSteps()

    func body(content: Content) -> some View {
        content
            .onScrollPhaseChange { _, phase in steps.changePhase(to: phase) }
            .onScrollTargetVisibilityChange(idType: Int.self, threshold: 0.5) { visible in
                steps.update(visible: visible)
            }
            .onDisappear { steps.changePhase(to: .idle) }
            .hapticFeedback(.selection, trigger: steps.tick)
    }
}

struct AlbumCoverMotion: ViewModifier {
    let axis: Axis
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    func body(content: Content) -> some View {
        let horizontal = axis == .horizontal
        content.scrollTransition(reduceMotion ? .identity : .interactive, axis: axis) { cover, phase in
            cover
                .rotation3DEffect(
                    .degrees(phase.value * (horizontal ? -16 : 8)),
                    axis: (x: horizontal ? 0 : 1, y: horizontal ? 1 : 0, z: 0),
                    perspective: 0.45
                )
                .scaleEffect(phase.isIdentity ? 1 : (horizontal ? 0.93 : 0.97))
        }
    }
}
