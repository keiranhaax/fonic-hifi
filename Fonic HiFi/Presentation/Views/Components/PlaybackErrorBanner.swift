import SwiftUI

struct PlaybackErrorBanner: View {
    let error: PlaybackErrorPresentation
    let accessibilityIdentifier: String
    let dismiss: () -> Void

    static func presentationAnimation(reduceMotion: Bool) -> Animation? {
        reduceMotion ? nil : .easeInOut(duration: DesignTokens.Animation.quickFadeDuration)
    }

    static func presentationTransition(reduceMotion: Bool) -> AnyTransition {
        reduceMotion ? .opacity : .move(edge: .top).combined(with: .opacity)
    }

    /// Whether a change of the shown error is a new error to feel: one that
    /// appeared or replaced another, never one that was cleared.
    static func isNewError(previous: UUID?, current: UUID?) -> Bool {
        current != nil && current != previous
    }

    var body: some View {
        HStack(spacing: DesignTokens.Spacing.small) {
            // Multicolor draws a yellow triangle with a dark mark, which reads
            // on light and dark glass; a plain yellow circle did not on light.
            Image(systemName: "exclamationmark.triangle.fill")
                .symbolRenderingMode(.multicolor)
                .accessibilityHidden(true)

            Text(error.message)
                .font(.footnote)
                .multilineTextAlignment(.leading)
                .foregroundStyle(.primary)
                .fixedSize(horizontal: false, vertical: true)

            Spacer(minLength: 0)

            Button(action: dismiss) {
                Image(systemName: "xmark")
                    .font(.body.weight(.semibold))
                    .foregroundStyle(.secondary)
                    .frame(minWidth: 44, minHeight: 44)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel("Dismiss playback error")
        }
        .padding(.horizontal, DesignTokens.Spacing.medium)
        .padding(.vertical, DesignTokens.Spacing.xSmall)
        .glassSurface(cornerRadius: DesignTokens.CornerRadius.xLarge)
        .padding(.horizontal, DesignTokens.Spacing.large)
        .padding(.top, DesignTokens.Spacing.small)
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier(accessibilityIdentifier)
    }
}

private struct PlaybackErrorOverlayModifier: ViewModifier {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    let error: PlaybackErrorPresentation?
    let accessibilityIdentifier: String
    let dismiss: (UUID) -> Void

    func body(content: Content) -> some View {
        content
            .overlay(alignment: .top) {
                if let error {
                    PlaybackErrorBanner(
                        error: error,
                        accessibilityIdentifier: accessibilityIdentifier,
                        dismiss: { dismiss(error.id) }
                    )
                    .transition(PlaybackErrorBanner.presentationTransition(reduceMotion: reduceMotion))
                }
            }
            .animation(
                PlaybackErrorBanner.presentationAnimation(reduceMotion: reduceMotion),
                value: error?.id
            )
    }
}

/// The same banner in a top safe-area inset: it takes its own room, and
/// content that follows the safe area sits below it instead of under it.
private struct PlaybackErrorInsetModifier: ViewModifier {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    let error: PlaybackErrorPresentation?
    let accessibilityIdentifier: String
    let dismiss: (UUID) -> Void

    func body(content: Content) -> some View {
        content
            .safeAreaInset(edge: .top, spacing: 0) {
                if let error {
                    PlaybackErrorBanner(
                        error: error,
                        accessibilityIdentifier: accessibilityIdentifier,
                        dismiss: { dismiss(error.id) }
                    )
                    // The content below starts at the inset's edge.
                    .padding(.bottom, DesignTokens.Spacing.small)
                    .transition(PlaybackErrorBanner.presentationTransition(reduceMotion: reduceMotion))
                }
            }
            .animation(
                PlaybackErrorBanner.presentationAnimation(reduceMotion: reduceMotion),
                value: error?.id
            )
    }
}

/// The same banner stacked above the content in one column, for the root
/// view: the content, and the navigation bars in it, start below the banner.
private struct PlaybackErrorStackModifier: ViewModifier {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    let error: PlaybackErrorPresentation?
    let accessibilityIdentifier: String
    let dismiss: (UUID) -> Void

    func body(content: Content) -> some View {
        VStack(spacing: 0) {
            if let error {
                PlaybackErrorBanner(
                    error: error,
                    accessibilityIdentifier: accessibilityIdentifier,
                    dismiss: { dismiss(error.id) }
                )
                .padding(.bottom, DesignTokens.Spacing.small)
                .transition(PlaybackErrorBanner.presentationTransition(reduceMotion: reduceMotion))
            }
            content
        }
        .animation(
            PlaybackErrorBanner.presentationAnimation(reduceMotion: reduceMotion),
            value: error?.id
        )
    }
}

/// One error haptic for each new playback error, gated by the Haptic
/// Feedback setting. The banners stay silent, because several can show the
/// same error at once (the root view, Now Playing, the queue sheet).
private struct PlaybackErrorHapticModifier: ViewModifier {
    let errorID: UUID?
    @State private var newErrors = 0

    func body(content: Content) -> some View {
        content
            .hapticFeedback(.error, trigger: newErrors)
            .onChange(of: errorID) { previous, current in
                if PlaybackErrorBanner.isNewError(previous: previous, current: current) {
                    newErrors &+= 1
                }
            }
    }
}

extension View {
    /// Plays one error haptic when a playback error appears or replaces
    /// another, and none when it clears. Attach it once, on the root view,
    /// which outlives every banner that shows the error.
    func playbackErrorHaptic(for error: PlaybackErrorPresentation?) -> some View {
        modifier(PlaybackErrorHapticModifier(errorID: error?.id))
    }

    /// Shows a playback error in a top safe-area inset, so content that
    /// follows the safe area sits below the banner instead of under it.
    /// `playbackErrorOverlay` floats over the content instead.
    func playbackErrorInset(
        _ error: PlaybackErrorPresentation?,
        accessibilityIdentifier: String,
        dismiss: @escaping (UUID) -> Void
    ) -> some View {
        modifier(
            PlaybackErrorInsetModifier(
                error: error,
                accessibilityIdentifier: accessibilityIdentifier,
                dismiss: dismiss
            )
        )
    }

    /// Shows a playback error above the content in one column. Used at the
    /// root, where a safe-area inset did not keep the tabs' navigation bars
    /// below the banner.
    func playbackErrorStack(
        _ error: PlaybackErrorPresentation?,
        accessibilityIdentifier: String,
        dismiss: @escaping (UUID) -> Void
    ) -> some View {
        modifier(
            PlaybackErrorStackModifier(
                error: error,
                accessibilityIdentifier: accessibilityIdentifier,
                dismiss: dismiss
            )
        )
    }

    func playbackErrorOverlay(
        _ error: PlaybackErrorPresentation?,
        accessibilityIdentifier: String,
        dismiss: @escaping (UUID) -> Void
    ) -> some View {
        modifier(
            PlaybackErrorOverlayModifier(
                error: error,
                accessibilityIdentifier: accessibilityIdentifier,
                dismiss: dismiss
            )
        )
    }
}
