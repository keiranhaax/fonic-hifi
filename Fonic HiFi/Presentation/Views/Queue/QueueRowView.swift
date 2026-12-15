//
//  QueueRowView.swift
//  Fonic HiFi
//
//  Row view for displaying a track in the queue.
//

import SwiftUI

enum QueueRowPlaybackState {
    case playing
    case paused
    case upNext

    var title: String {
        switch self {
        case .playing: String(localized: "Playing")
        case .paused: String(localized: "Paused")
        case .upNext: String(localized: "Up Next")
        }
    }

    var isCurrent: Bool { self != .upNext }
}

struct QueueRowView: View {
    let track: AudioTrack
    let state: QueueRowPlaybackState
    var onTap: (() -> Void)?

    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.themePalette) private var theme
    @Environment(\.colorScheme) private var colorScheme

    /// Now Playing presents the queue dark even in light appearance, where
    /// the palette's own accent is tuned for a white background. The status
    /// is small text, so it takes the 4.5:1 text accent.
    private var statusAccent: Color {
        colorScheme == .dark ? theme.accentTextOnDarkSurface : theme.legibleAccentText
    }

    var body: some View {
        Button(action: { onTap?() }) {
            HStack(alignment: .center, spacing: DesignTokens.Spacing.medium) {
                LazyArtworkView(
                    trackId: track.id,
                    size: state.isCurrent ? 64 : 44,
                    cornerRadius: DesignTokens.CornerRadius.small
                )
                .accessibilityHidden(true)

                VStack(alignment: .leading, spacing: DesignTokens.Spacing.xSmall) {
                    Text(track.title)
                        .font(.body.weight(state.isCurrent ? .semibold : .regular))
                        .lineLimit(dynamicTypeSize.isAccessibilitySize ? nil : 2)

                    Text(track.artist)
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                        .lineLimit(dynamicTypeSize.isAccessibilitySize ? nil : 2)

                    if state.isCurrent {
                        Label {
                            Text(state.title)
                        } icon: {
                            // A live waveform marks the playing row. It holds
                            // still when paused and with Reduce Motion.
                            Image(systemName: state == .playing ? "waveform" : "pause.fill")
                                .symbolEffect(
                                    .variableColor.iterative.dimInactiveLayers,
                                    isActive: state == .playing && !reduceMotion
                                )
                        }
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(statusAccent)
                        .contentTransition(reduceMotion ? .identity : .symbolEffect(.replace))
                        .animation(
                            reduceMotion ? nil : .easeInOut(duration: DesignTokens.Animation.quickFadeDuration),
                            value: state
                        )
                    }
                }
                .fixedSize(horizontal: false, vertical: true)
                .frame(maxWidth: .infinity, alignment: .leading)
            }
            .padding(.vertical, DesignTokens.Spacing.xSmall)
            .contentShape(.rect)
        }
        .buttonStyle(PlaybackPressStyle(pressedScale: 0.985))
        .frame(minHeight: 44)
        .contentShape([.interaction, .accessibility], .rect)
        .accessibilityLabel(Text(track.title))
        .accessibilityValue(Text("\(track.artist), \(state.title)"))
        .accessibilityHint(onTap == nil ? Text(verbatim: "") : Text("Starts playback"))
    }
}

#Preview {
    List {
        QueueRowView(
            track: AudioTrack(
                title: "Sample Track",
                artist: "Sample Artist",
                album: "Sample Album",
                url: URL(fileURLWithPath: "/sample.mp3"),
                duration: 180,
                audioFormat: "MP3"
            ),
            state: .playing
        )
        QueueRowView(
            track: AudioTrack(
                title: "Another Track",
                artist: "Another Artist",
                album: "Another Album",
                url: URL(fileURLWithPath: "/another.mp3"),
                duration: 240,
                audioFormat: "FLAC"
            ),
            state: .upNext
        )
    }
}
