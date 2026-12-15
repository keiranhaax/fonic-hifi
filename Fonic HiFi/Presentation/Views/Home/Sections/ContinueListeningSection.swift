// Fonic HiFi/Presentation/Views/Home/Sections/ContinueListeningSection.swift
import SwiftUI

/// Displays tracks with incomplete listening sessions
@MainActor
struct ContinueListeningSection: View {
    let tracks: [Track]
    var positions: [UUID: TimeInterval] = [:]
    let onPlay: (Track) -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: DesignTokens.Spacing.medium) {
            HomeSectionHeader(title: "Continue Listening")

            VStack(spacing: DesignTokens.Spacing.small) {
                ForEach(tracks.prefix(3)) { track in
                    ContinueListeningRow(track: track, position: positions[track.id]) {
                        onPlay(track)
                    }
                }
            }
            .padding(.horizontal, DesignTokens.Spacing.large)
        }
    }
}

/// Individual row for a continue listening track
private struct ContinueListeningRow: View {
    let track: Track
    let position: TimeInterval?
    let onTap: () -> Void
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize

    var body: some View {
        Button(action: onTap) {
            HStack(spacing: DesignTokens.Spacing.medium) {
                LazyArtworkView(track: track, size: 56, cornerRadius: DesignTokens.CornerRadius.small)

                VStack(alignment: .leading, spacing: 2) {
                    Text(track.title)
                        .font(.body)
                        .fontWeight(.medium)
                        .lineLimit(dynamicTypeSize.isAccessibilitySize ? nil : 1)

                    Text(track.artist)
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                        .lineLimit(dynamicTypeSize.isAccessibilitySize ? nil : 1)
                }

                Spacer()
                if let position {
                    Text(Duration.seconds(position), format: .time(pattern: .minuteSecond))
                        .monospacedDigit()
                        .font(.caption)
                        .foregroundStyle(.secondary)
                } else {
                    Text("From start")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }

                Image(systemName: "play.circle.fill")
                    .font(.title2)
                    .foregroundStyle(.primary)
            }
            .padding(DesignTokens.Spacing.medium)
            .homeCardSurface()
        }
        .buttonStyle(PlaybackPressStyle(pressedScale: 0.985))
        .contextMenu { TrackActionsMenu(track: TrackActionTarget(track)) }
        .accessibilityLabel("Play \(track.title) by \(track.artist)")
        .accessibilityValue(position.map { Duration.seconds($0).formatted(.units(width: .wide)) } ?? String(localized: "From start"))
    }
}

#Preview {
    ContinueListeningSection(
        tracks: [],
        onPlay: { _ in }
    )
}
