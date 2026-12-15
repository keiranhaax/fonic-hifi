import SwiftUI

/// Keep the transport and its button types out of the nested player layout.
/// Constructing every modified button in both fit candidates overflowed the
/// device stack during Swift metadata resolution in optimized builds.
struct NowPlayingTransport: View {
    let isPlaying: Bool
    let isPaused: Bool
    let hasNext: Bool
    let isShuffled: Bool
    let repeatMode: QueueRepeatMode
    let accent: Color
    let motionEnabled: Bool
    let previousFeedbackTrigger: Int
    let nextFeedbackTrigger: Int
    let toggleShuffle: () -> Void
    let playPrevious: () -> Void
    let togglePlayPause: () -> Void
    let playNext: () -> Void
    let cycleRepeatMode: () -> Void

    var body: some View {
        ViewThatFits(in: .horizontal) {
            HStack(spacing: DesignTokens.Spacing.small) {
                shuffleButton
                Spacer(minLength: 0)
                previousButton
                Spacer(minLength: 0)
                playPauseButton
                Spacer(minLength: 0)
                nextButton
                Spacer(minLength: 0)
                repeatButton
            }

            VStack(spacing: DesignTokens.Spacing.small) {
                HStack(spacing: DesignTokens.Spacing.section) {
                    previousButton
                    playPauseButton
                    nextButton
                }

                HStack(spacing: DesignTokens.Spacing.section) {
                    shuffleButton
                    repeatButton
                }
            }
        }
        .frame(maxWidth: .infinity, minHeight: 68)
    }

    private var shuffleButton: some View {
        TransportModeButton(systemName: "shuffle", isActive: isShuffled, motionEnabled: motionEnabled, action: toggleShuffle)
            .accessibilityLabel("Shuffle")
            .accessibilityValue(isShuffled ? "On" : "Off")
            .accessibilityIdentifier("ShuffleButton")
    }

    private var previousButton: some View {
        SkipButton(forward: false, trigger: previousFeedbackTrigger, motionEnabled: motionEnabled, action: playPrevious)
            .accessibilityLabel("Previous track")
    }

    private var playPauseButton: some View {
        PlayPauseButton(
            isPlaying: isPlaying, isPaused: isPaused, accent: accent,
            motionEnabled: motionEnabled, action: togglePlayPause
        )
    }

    private var nextButton: some View {
        SkipButton(forward: true, trigger: nextFeedbackTrigger, motionEnabled: motionEnabled, action: playNext)
            .disabled(!hasNext)
            .opacity(hasNext ? 1 : 0.4)
            .accessibilityLabel("Next track")
    }

    private var repeatButton: some View {
        TransportModeButton(
            systemName: repeatModeIcon, isActive: repeatMode != .none,
            motionEnabled: motionEnabled, action: cycleRepeatMode
        )
        .accessibilityLabel("Repeat")
        .accessibilityValue(repeatModeAccessibilityValue)
        .accessibilityIdentifier("RepeatButton")
    }

    private var repeatModeIcon: String {
        switch repeatMode {
        case .none: "repeat"
        case .all: "repeat"
        case .one: "repeat.1"
        }
    }

    private var repeatModeAccessibilityValue: String {
        switch repeatMode {
        case .none: String(localized: "Off", comment: "Repeat mode value: no repeat")
        case .all: String(localized: "All", comment: "Repeat mode value: repeat the queue")
        case .one: String(localized: "One", comment: "Repeat mode value: repeat the current track")
        }
    }
}

private struct SkipButton: View {
    let forward: Bool
    let trigger: Int
    let motionEnabled: Bool
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            Image(systemName: forward ? "forward.fill" : "backward.fill")
                .skipFeedback(forward: forward, trigger: trigger, enabled: motionEnabled)
                .font(.system(size: 28, weight: .medium))
                .foregroundStyle(.white)
                .frame(width: 44, height: 44)
                .contentShape(Rectangle())
        }
        .buttonStyle(PlaybackPressStyle(animated: motionEnabled))
    }
}

private struct PlayPauseButton: View {
    let isPlaying: Bool
    let isPaused: Bool
    let accent: Color
    let motionEnabled: Bool
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            ZStack {
                Circle()
                    .fill(accent)
                    .shadow(color: accent.opacity(0.3), radius: 6, x: 0, y: 2)
                Image(systemName: isPlaying ? "pause.fill" : "play.fill")
                    .font(.system(size: 24, weight: .bold, design: .rounded))
                    .foregroundStyle(ThemePalette.readableForeground(on: accent))
                    .contentTransition(motionEnabled ? .symbolEffect(.replace) : .identity)
                    .animation(motionEnabled ? DesignTokens.Animation.feedback : nil, value: isPaused)
            }
            .frame(width: 68, height: 68)
        }
        .buttonStyle(PlaybackPressStyle(animated: motionEnabled))
        .accessibilityLabel(isPlaying ? "Pause" : "Play")
        .accessibilityIdentifier("NowPlayingPlayPauseButton")
    }
}

private struct TransportModeButton: View {
    let systemName: String
    let isActive: Bool
    let motionEnabled: Bool
    let action: () -> Void
    @Environment(\.accessibilityDifferentiateWithoutColor) private var differentiateWithoutColor

    var body: some View {
        Button(action: action) { icon }
            .buttonStyle(PlaybackPressStyle(animated: motionEnabled))
    }

    private var icon: some View {
        let feedbackAnimation = motionEnabled ? DesignTokens.Animation.feedback : nil
        let visualState = NowPlayingContent.playbackModeVisualState(
            isActive: isActive,
            differentiateWithoutColor: differentiateWithoutColor
        )

        return ZStack(alignment: .topTrailing) {
            Image(systemName: systemName)
                .font(.system(size: 20, weight: .medium))
                .foregroundStyle(.white.opacity(isActive ? 1.0 : 0.6))
                .contentTransition(motionEnabled ? .symbolEffect(.replace) : .identity)

            if visualState.showsBadge {
                Image(systemName: "checkmark.circle.fill")
                    .font(.system(size: 10, weight: .bold))
                    .symbolRenderingMode(.palette)
                    .foregroundStyle(.black, .white)
                    .offset(x: 7, y: -7)
                    .accessibilityHidden(true)
                    .transition(.scale(scale: 0.4).combined(with: .opacity))
            }
        }
        .frame(width: 44, height: 44)
        .background {
            if visualState.showsOutline {
                Circle()
                    .strokeBorder(
                        .white.opacity(isActive ? 0.9 : 0.45),
                        lineWidth: visualState.outlineWidth
                    )
                    .padding(4)
                    .accessibilityHidden(true)
                    .transition(.opacity)
            }
        }
        .contentShape(Rectangle())
        // Turning a mode on or off animates its badge, outline and tint.
        // Repeat keeps all three between "all" and "one", where only the
        // glyph changes.
        .animation(feedbackAnimation, value: isActive)
        .animation(feedbackAnimation, value: systemName)
    }
}
