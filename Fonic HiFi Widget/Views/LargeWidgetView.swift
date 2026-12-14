//
//  LargeWidgetView.swift
//  Fonic HiFi Widget
//
//  Created by Claude on 11/26/25.
//

import AppIntents
import SwiftUI
import WidgetKit

/// Large widget view showing full now playing and up-next queue
/// Displays up to 4 upcoming tracks
/// Adapts for StandBy mode with enlarged content for distance viewing
struct LargeWidgetView: View {
    @Environment(\.showsWidgetContainerBackground) private var showsBackground
    @Environment(\.widgetRenderingMode) private var renderingMode
    @Environment(\.locale) private var locale

    let entry: NowPlayingEntry

    /// StandBy mode detection - when background is hidden
    private var isStandByMode: Bool { !showsBackground }

    /// Adaptive sizes for StandBy mode
    private var sizes: StandBySizes { StandBySizes(showsBackground: showsBackground) }
    private var fonts: StandByFont { StandByFont(showsBackground: showsBackground) }
    private var colors: StandByColors { StandByColors(renderingMode: renderingMode) }

    var body: some View {
        VStack(spacing: sizes.spacing + 4) {
            // Now playing section
            nowPlayingSection

            Divider()
                .opacity(renderingMode == .vibrant ? 0.5 : 1.0)

            // Up next section
            upNextSection
        }
        .padding(isStandByMode ? 16 : 12)
        .widgetURL(URL(string: "fonichifi://nowplaying"))
    }

    // MARK: - Now Playing Section

    private var nowPlayingSection: some View {
        HStack(spacing: sizes.spacing + 4) {
            // Artwork
            WidgetArtworkView(artworkKey: entry.trackInfo.artworkKey, size: sizes.mediumArtwork)

            // Track info and controls
            VStack(alignment: .leading, spacing: isStandByMode ? 8 : 6) {
                if entry.hasContent {
                    // Track info
                    VStack(alignment: .leading, spacing: 2) {
                        HStack(spacing: 4) {
                            Text(entry.trackInfo.title)
                                .font(fonts.title)
                                .lineLimit(1)

                            // Quality badge (hidden in vibrant mode)
                            if let badge = entry.trackInfo.qualityBadge, renderingMode == .fullColor {
                                Text(badge)
                                    .font(fonts.badge)
                                    .padding(.horizontal, 4)
                                    .padding(.vertical, 2)
                                    .background(colors.accent.opacity(0.2))
                                    .foregroundStyle(colors.accent)
                                    .clipShape(Capsule())
                            }
                        }

                        Text(verbatim: LocalizedWidgetText.artistAlbum(
                            artist: entry.trackInfo.artist,
                            album: entry.trackInfo.album,
                            locale: locale
                        ))
                            .font(fonts.subtitle)
                            .foregroundStyle(colors.secondary)
                            .lineLimit(1)
                    }

                    // Progress bar
                    progressSection

                    // Controls. The 44-point cells already space the glyphs from
                    // the progress labels, so cancel the stack spacing.
                    controlsSection
                        .padding(.top, -(isStandByMode ? 8 : 6))
                } else {
                    emptyStateView
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
    }

    // MARK: - Progress

    private var progressSection: some View {
        VStack(spacing: 2) {
            // Advances on its own while playing; no timeline reload per update
            WidgetProgressBar(progress: entry.playbackProgress, tint: colors.primary)

            WidgetPlaybackTimeLabels(
                progress: entry.playbackProgress,
                font: fonts.time,
                color: colors.secondary
            )
        }
    }

    // MARK: - Controls

    private var controlsSection: some View {
        // Equal-width cells give each button a hit area of the whole cell rather
        // than its glyph. Beside the cover the column is only about 150 to 200
        // points wide (widget width minus system margins, padding, cover and
        // spacing), so the four buttons share it and the non-interactive repeat
        // indicator keeps its glyph width.
        HStack(spacing: 0) {
            Button(intent: ToggleShuffleIntent()) {
                WidgetToggleGlyph(
                    systemName: "shuffle",
                    size: toggleIconSize,
                    isOn: entry.playbackState.shuffleEnabled,
                    onColor: colors.accent,
                    offColor: colors.secondary
                )
            }
            .buttonStyle(.plain)
            .accessibilityLabel(Text("Shuffle"))
            .accessibilityValue(
                entry.playbackState.shuffleEnabled
                    ? Text("On", comment: "Shuffle state read by VoiceOver")
                    : Text("Off", comment: "Shuffle state read by VoiceOver")
            )

            // Previous: restarts the track when there is no previous item, as the
            // app and Lock Screen controls do, so it stays enabled.
            Button(intent: SkipPreviousIntent()) {
                WidgetControlGlyph(systemName: "backward.fill", size: sizes.controlIcon + 2, color: colors.primary)
            }
            .buttonStyle(.plain)
            .accessibilityLabel(Text("Previous track"))

            Button(intent: PlayPauseIntent()) {
                WidgetControlGlyph(
                    systemName: entry.isPlaying ? "pause.fill" : "play.fill",
                    size: sizes.playPauseIcon + 4,
                    color: colors.primary
                )
            }
            .buttonStyle(.plain)
            .accessibilityLabel(entry.isPlaying ? Text("Pause") : Text("Play"))

            Button(intent: SkipNextIntent()) {
                WidgetControlGlyph(
                    systemName: "forward.fill",
                    size: sizes.controlIcon + 2,
                    color: entry.playbackState.hasNext ? colors.primary : colors.tertiary
                )
            }
            .buttonStyle(.plain)
            .disabled(!entry.playbackState.hasNext)
            .accessibilityLabel(Text("Next track"))

            // Repeat mode indicator; the widget has no repeat intent.
            WidgetToggleGlyph(
                systemName: repeatIcon,
                size: toggleIconSize,
                isOn: entry.playbackState.repeatMode != "none",
                onColor: colors.accent,
                offColor: colors.secondary,
                fillsCell: false
            )
            .accessibilityElement(children: .ignore)
            .accessibilityLabel(Text("Repeat"))
            .accessibilityValue(repeatValue)
        }
    }

    private var toggleIconSize: CGFloat {
        isStandByMode ? 16 : 12
    }

    private var repeatIcon: String {
        switch entry.playbackState.repeatMode {
        case "one":
            return "repeat.1"
        default:
            return "repeat"
        }
    }

    private var repeatValue: Text {
        switch entry.playbackState.repeatMode {
        case "one":
            Text("One", comment: "Repeat mode read by VoiceOver: repeat the current track")
        case "all":
            Text("All", comment: "Repeat mode read by VoiceOver: repeat the queue")
        default:
            Text("Off", comment: "Repeat mode read by VoiceOver")
        }
    }

    // MARK: - Up Next Section

    private var upNextSection: some View {
        VStack(alignment: .leading, spacing: sizes.spacing) {
            Text("Up Next")
                .font(fonts.caption)
                .fontWeight(.semibold)
                .foregroundStyle(colors.secondary)
                .textCase(.uppercase)

            if entry.upNextTracks.isEmpty {
                Text("Queue is empty")
                    .font(fonts.caption)
                    .foregroundStyle(colors.secondary)
                    .padding(.vertical, 4)
            } else {
                // Show fewer tracks in StandBy mode for better readability
                let trackCount = isStandByMode ? 3 : 4
                // Rows are identified by position: the same song can be queued twice.
                ForEach(Array(entry.upNextTracks.prefix(trackCount).enumerated()), id: \.offset) { _, track in
                    upNextRow(for: track)
                }
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private func upNextRow(for track: WidgetTrackInfo) -> some View {
        HStack(spacing: sizes.spacing) {
            // Small artwork
            WidgetArtworkView(artworkKey: track.artworkKey, size: sizes.smallArtwork)

            // Track info
            VStack(alignment: .leading, spacing: 1) {
                Text(track.title)
                    .font(fonts.caption)
                    .fontWeight(.medium)
                    .lineLimit(1)

                Text(track.artist)
                    .font(fonts.caption2)
                    .foregroundStyle(colors.secondary)
                    .lineLimit(1)
            }

            Spacer()

            // Duration
            Text(track.formattedDuration)
                .font(fonts.caption2)
                .foregroundStyle(colors.secondary)
                .monospacedDigit()
        }
    }

    // MARK: - Empty State

    private var emptyStateView: some View {
        VStack(alignment: .leading, spacing: sizes.spacing) {
            Text("Nothing Playing")
                .font(fonts.title)

            Text("Open Fonic HiFi to play music")
                .font(fonts.subtitle)
                .foregroundStyle(colors.secondary)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .center)
    }
}

// MARK: - Preview

#Preview(as: .systemLarge) {
    NowPlayingWidget()
} timeline: {
    NowPlayingEntry.preview
    NowPlayingEntry.placeholder
}
