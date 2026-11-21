//
//  LiquidGlassMiniPlayer.swift
//  Fonic HiFi
//
//  Simplified mini player matching Apple Music's clean approach
//

import OSLog
import SwiftUI

/// Simplified Mini Player matching Apple Music's design
/// Compact layout with artwork, title/artist, and playback controls
@MainActor
struct LiquidGlassMiniPlayer: View {
    struct AccessoryPresentation: Equatable {
        let isInline: Bool

        var showsArtwork: Bool { !isInline }
        var showsArtist: Bool { !isInline }
        var showsNextButton: Bool { !isInline }
        var horizontalSpacing: CGFloat { isInline ? 8 : 15 }
        var infoSpacing: CGFloat { isInline ? 6 : 12 }
        var horizontalPadding: CGFloat { isInline ? 8 : 15 }
    }

    private let logger = Log.logger(.nowPlaying)
    @EnvironmentObject private var audioService: AudioEngineFacade
    @Environment(\.tabViewBottomAccessoryPlacement) private var accessoryPlacement
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize

    // Haptic triggers, advanced by the tap that performs each action.
    @State private var playPauseFeedbackTrigger = 0
    @State private var nextFeedbackTrigger = 0

    let onOpen: () -> Void

    static func accessoryPresentation(
        for placement: TabViewBottomAccessoryPlacement?
    ) -> AccessoryPresentation {
        AccessoryPresentation(isInline: placement == .inline)
    }

    private var presentation: AccessoryPresentation {
        Self.accessoryPresentation(for: accessoryPlacement)
    }

    var body: some View {
        HStack(spacing: presentation.horizontalSpacing) {
            Button(action: onOpen) {
                playerInfo
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .frame(minHeight: 44)
                    .contentShape(.rect)
            }
            .buttonStyle(.plain)
            .accessibilityElement(children: .combine)
            .accessibilityLabel("Open Now Playing")
            .accessibilityValue(nowPlayingAccessibilityValue)

            Spacer(minLength: 0)

            playPauseButton
                .padding(.trailing, presentation.isInline ? 0 : 10)

            if presentation.showsNextButton {
                nextButton
            }
        }
        .contentShape(.rect)
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("MiniPlayer")
        // Hierarchical styles keep the accessory's glass vibrancy.
        .foregroundStyle(.primary)
        .padding(.horizontal, presentation.horizontalPadding)
    }

    // MARK: - Player Info

    private var playerInfo: some View {
        HStack(spacing: presentation.infoSpacing) {
            if presentation.showsArtwork {
                MorphableArtwork(size: 30)
            }

            // Tight line spacing keeps both lines centered in the accessory.
            VStack(alignment: .leading, spacing: presentation.isInline ? 0 : 1) {
                Text(audioService.currentTrack?.title ?? String(localized: "Not Playing"))
                    .font(.callout)
                    .lineLimit(1)

                if presentation.showsArtist && !dynamicTypeSize.isAccessibilitySize {
                    Text(audioService.currentTrack?.artist ?? String(localized: "No Artist"))
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }
            }
            // Keep the native accessory legible within its system-owned height.
            // The Open Now Playing accessibility value exposes the full metadata.
            .dynamicTypeSize(...DynamicTypeSize.xxxLarge)
        }
    }

    private var nowPlayingAccessibilityValue: String {
        guard let track = audioService.currentTrack else { return String(localized: "Not playing") }
        return "\(track.title), \(track.artist)"
    }

    // MARK: - Controls

    // Transport feedback matches Now Playing: a medium impact for play/pause
    // and a light one for skipping.
    private var playPauseButton: some View {
        Button(action: togglePlayPause) {
            Image(systemName: audioService.isPlaying ? "pause.fill" : "play.fill")
                .font(.system(size: 20, weight: .semibold))
                .contentShape(.rect)
                .frame(width: 44, height: 44)
        }
        .buttonStyle(.plain)
        .disabled(audioService.currentTrack == nil)
        .opacity(audioService.currentTrack == nil ? 0.4 : 1.0)
        .hapticFeedback(.impact(weight: .medium), trigger: playPauseFeedbackTrigger)
        .accessibilityLabel(audioService.isPlaying ? "Pause" : "Play")
    }

    private var nextButton: some View {
        Button(action: playNext) {
            Image(systemName: "forward.fill")
                .font(.system(size: 20, weight: .semibold))
                .contentShape(.rect)
                .frame(width: 44, height: 44)
        }
        .buttonStyle(.plain)
        .disabled(audioService.currentTrack == nil)
        .opacity(audioService.currentTrack == nil ? 0.4 : 1.0)
        .hapticFeedback(.impact(weight: .light), trigger: nextFeedbackTrigger)
        .accessibilityLabel("Next Track")
    }

    // MARK: - Actions

    private func togglePlayPause() {
        playPauseFeedbackTrigger += 1
        Task { @MainActor in
            do {
                if audioService.isPlaying {
                    await audioService.pause()
                } else {
                    try await audioService.resume()
                }
            } catch {
                logger.error("Mini player toggle failed: \(error.localizedDescription, privacy: .private)")
                audioService.reportPlaybackControlError(error)
            }
        }
    }

    private func playNext() {
        nextFeedbackTrigger += 1
        Task { @MainActor in
            do {
                try await audioService.playNext()
            } catch {
                logger.error("Mini player next-track failed: \(error.localizedDescription, privacy: .private)")
                audioService.reportPlaybackControlError(error)
            }
        }
    }
}

// MARK: - Preview

#Preview {
    @Previewable @State var audioService = AudioEngineFacade()

    VStack {
        Spacer()
        LiquidGlassMiniPlayer(onOpen: {})
            .audioEngine(audioService)
            .padding()
    }
    .background(Color.black)
    .preferredColorScheme(.dark)
}
