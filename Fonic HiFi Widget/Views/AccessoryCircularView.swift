//
//  AccessoryCircularView.swift
//  Fonic HiFi Widget
//
//  Created by Claude on 11/26/25.
//

import AppIntents
import SwiftUI
import WidgetKit

/// Circular Lock Screen widget showing progress ring and play/pause indicator
/// Widget family: `.accessoryCircular` [Verified-Apple]
/// Adapts for StandBy mode with thicker strokes for visibility
struct AccessoryCircularView: View {
    @Environment(\.showsWidgetContainerBackground) private var showsBackground
    @Environment(\.widgetRenderingMode) private var renderingMode

    let entry: NowPlayingEntry

    /// StandBy mode detection - when background is hidden
    private var isStandByMode: Bool { !showsBackground }

    /// Adaptive stroke width for StandBy visibility
    private var strokeWidth: CGFloat { isStandByMode ? 5 : 3 }

    /// Adaptive icon size for StandBy visibility
    private var iconSize: CGFloat { isStandByMode ? 24 : 18 }

    var body: some View {
        ZStack {
            if entry.hasContent {
                // Advances on its own while playing; no timeline reload per update
                WidgetProgressRing(progress: entry.playbackProgress, lineWidth: strokeWidth)
            } else {
                // Empty progress ring
                Circle()
                    .stroke(lineWidth: strokeWidth)
                    .opacity(0.3)
            }

            // Center content - play/pause icon
            centerContent
        }
        // One element: the ring's progress plus the spoken playback state.
        .accessibilityElement(children: .combine)
        .widgetURL(URL(string: "fonichifi://nowplaying"))
    }

    private var centerContent: some View {
        Group {
            if entry.hasContent {
                // Play/pause indicator with app icon style
                // The glyph shows what is happening, not what a tap does, so
                // the state is spoken explicitly.
                Image(systemName: entry.isPlaying ? "waveform" : "play.fill")
                    .font(.system(size: iconSize, weight: .medium))
                    .symbolEffect(.variableColor, isActive: entry.isPlaying)
                    .accessibilityLabel(entry.isPlaying ? Text("Playing") : Text("Paused"))
            } else {
                // No content - show app icon style
                Image(systemName: "waveform")
                    .font(.system(size: iconSize, weight: .medium))
                    .opacity(0.5)
                    .accessibilityLabel(Text("Nothing playing"))
            }
        }
    }
}

// MARK: - Preview

#Preview("Accessory Circular", as: .accessoryCircular) {
    NowPlayingWidget()
} timeline: {
    NowPlayingEntry.preview
    NowPlayingEntry.placeholder
}
