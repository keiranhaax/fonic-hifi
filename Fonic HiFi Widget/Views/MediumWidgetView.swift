//
//  MediumWidgetView.swift
//  Fonic HiFi Widget
//
//  Created by Claude on 11/26/25.
//

import AppIntents
import SwiftUI
import WidgetKit

/// Medium widget view showing artwork, track info, and playback controls
/// Displays one up-next track when available
/// Adapts for StandBy mode with enlarged content for distance viewing
struct MediumWidgetView: View {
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
        HStack(spacing: sizes.spacing + 4) {
            // Left side: Artwork
            WidgetArtworkView(artworkKey: entry.trackInfo.artworkKey, size: sizes.mediumArtwork)

            // Right side: Track info and controls
            VStack(alignment: .leading, spacing: isStandByMode ? 8 : 6) {
                if entry.hasContent {
                    trackInfoSection
                    progressSection
                    controlsSection
                        // The 44-point cells already space the glyphs from the
                        // progress labels, so cancel the stack spacing.
                        .padding(.top, -(isStandByMode ? 8 : 6))
                } else {
                    emptyStateView
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .padding(isStandByMode ? 16 : 12)
        .widgetURL(URL(string: "fonichifi://nowplaying"))
    }

    // MARK: - Track Info

    private var trackInfoSection: some View {
        VStack(alignment: .leading, spacing: 2) {
            HStack(spacing: 4) {
                Text(entry.trackInfo.title)
                    .font(fonts.subtitle)
                    .fontWeight(.semibold)
                    .lineLimit(1)

                // Quality badge (hidden in vibrant mode for cleaner look)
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
                .font(fonts.caption)
                .foregroundStyle(colors.secondary)
                .lineLimit(1)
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
        // than its glyph.
        HStack(spacing: 0) {
            // Previous: restarts the track when there is no previous item, as the
            // app and Lock Screen controls do, so it stays enabled.
            Button(intent: SkipPreviousIntent()) {
                WidgetControlGlyph(systemName: "backward.fill", size: sizes.controlIcon, color: colors.primary)
            }
            .buttonStyle(.plain)
            .accessibilityLabel(Text("Previous track"))

            Button(intent: PlayPauseIntent()) {
                WidgetControlGlyph(
                    systemName: entry.isPlaying ? "pause.fill" : "play.fill",
                    size: sizes.playPauseIcon,
                    color: colors.primary
                )
            }
            .buttonStyle(.plain)
            .accessibilityLabel(entry.isPlaying ? Text("Pause") : Text("Play"))

            Button(intent: SkipNextIntent()) {
                WidgetControlGlyph(
                    systemName: "forward.fill",
                    size: sizes.controlIcon,
                    color: entry.playbackState.hasNext ? colors.primary : colors.tertiary
                )
            }
            .buttonStyle(.plain)
            .disabled(!entry.playbackState.hasNext)
            .accessibilityLabel(Text("Next track"))
        }
    }

    // MARK: - Empty State

    private var emptyStateView: some View {
        VStack(alignment: .leading, spacing: sizes.spacing) {
            Text("Nothing Playing")
                .font(fonts.subtitle)
                .fontWeight(.semibold)

            Text("Open Fonic HiFi to play music")
                .font(fonts.caption)
                .foregroundStyle(colors.secondary)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .center)
    }
}

// MARK: - Preview

#Preview(as: .systemMedium) {
    NowPlayingWidget()
} timeline: {
    NowPlayingEntry.preview
    NowPlayingEntry.placeholder
}
