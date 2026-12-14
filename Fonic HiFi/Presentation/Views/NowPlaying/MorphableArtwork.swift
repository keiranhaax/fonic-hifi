//
//  MorphableArtwork.swift
//  Fonic HiFi
//
//  Shared artwork component used by both mini player and expanded NowPlayingView.
//  The system zoom transition (matchedTransitionSource/navigationTransition)
//  owns the morph between the two placements; matchedGeometryEffect cannot
//  pair views across the fullScreenCover boundary and only causes artifacts.
//

import SwiftUI
import UIKit

/// One loaded cover supplies both the sharp sleeve and its blurred continuation.
@MainActor
struct MorphableArtwork: View {
    enum Style {
        case compact
        case sleeve
        case immersive
    }

    let size: CGFloat
    var style: Style = .compact
    var animation: Animation?
    /// Immersive style only: how far the tinted backdrop reaches below the top
    /// of the cover, which itself stays a `size` square.
    var canvasHeight: CGFloat?

    @EnvironmentObject private var audioService: AudioEngineFacade
    @Environment(\.artworkService) private var artworkService
    @Environment(\.artworkRevision) private var artworkRevision
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency
    @StateObject private var presentation = ArtworkPresentation()
    /// True until this view's first load starts. Only then may it borrow the
    /// mini player's cover; later, its own load decides, so one cover never
    /// fades in twice.
    @State private var awaitsFirstLoad = true

    private var cornerRadius: CGFloat {
        switch style {
        case .compact: size / 4
        case .sleeve: DesignTokens.CornerRadius.medium
        case .immersive: 0
        }
    }

    /// The request the cover belongs to: the current track at the current
    /// artwork revision.
    private var artworkKey: String {
        "\(audioService.currentTrack?.id.uuidString ?? "none"):\(artworkRevision)"
    }

    /// The loaded cover, or before this view's first load, the mini player's
    /// cover for the same request. Now Playing then starts with the cover the
    /// mini player shows instead of the placeholder during the zoom.
    private var displayedArtwork: ArtworkPresentation.Artwork? {
        presentation.artwork ?? (awaitsFirstLoad ? MiniPlayerCover.artwork(for: artworkKey) : nil)
    }

    var body: some View {
        ZStack {
            if let artwork = displayedArtwork {
                artworkContent(artwork.image)
                    .id(artwork.id)
                    .transition(coverTransition)
            } else {
                placeholderArtwork
                    .mask {
                        if style == .immersive {
                            immersiveCoverFade
                        } else {
                            Color.black
                        }
                    }
                    .transition(.opacity)
            }
        }
        .frame(width: size, height: size)
        .animation(animation, value: displayedArtwork?.id)
        .background(alignment: .top) {
            if style == .sleeve, !reduceTransparency {
                ZStack {
                    if let artwork = displayedArtwork {
                        backdrop(artwork.image)
                            .id(artwork.id)
                            .transition(.opacity)
                    }
                }
                .animation(animation?.speed(0.8), value: displayedArtwork?.id)
                .allowsHitTesting(false)
                .accessibilityHidden(true)
            } else if style == .immersive {
                immersiveBackdrop
            }
        }
        .task(id: artworkKey) {
            let key = artworkKey
            // Take over the cover the mini player already decoded, so the load
            // below finds it current and keeps it instead of fading to a copy.
            if let shared = MiniPlayerCover.artwork(for: key) {
                presentation.adopt(shared)
            }
            awaitsFirstLoad = false
            let trackID = audioService.currentTrack?.id
            let fallback = audioService.currentTrack?.artwork
            await presentation.load {
                guard let trackID else { return nil }
                return await artworkService?.artwork(for: trackID) ?? fallback
            }
            guard !Task.isCancelled, style == .compact else { return }
            MiniPlayerCover.publish(presentation, for: key)
        }
    }

    private var coverTransition: AnyTransition {
        guard style == .sleeve, animation != nil else { return .opacity }
        return .asymmetric(
            insertion: .opacity.combined(with: .offset(y: 8)),
            removal: .opacity.combined(with: .offset(y: -8))
        )
    }

    @ViewBuilder
    private func artworkContent(_ image: UIImage) -> some View {
        if style == .immersive {
            immersiveCover(image)
        } else {
            cover(image)
        }
    }

    /// The whole cover, filling a square as wide as the player. Its bottom
    /// dissolves into the backdrop through a mask rather than a color overlay,
    /// so there is no seam.
    private func immersiveCover(_ image: UIImage) -> some View {
        Image(uiImage: image)
            .resizable()
            .scaledToFill()
            .frame(width: size, height: size)
            .clipped()
            .mask { immersiveCoverFade }
    }

    /// Opaque down to 83% of the cover's height, then fading out.
    private var immersiveCoverFade: LinearGradient {
        LinearGradient(
            stops: [
                .init(color: .black, location: 0.83),
                .init(color: .black.opacity(0.45), location: 0.92),
                .init(color: .clear, location: 1),
            ],
            startPoint: .top,
            endPoint: .bottom
        )
    }

    /// The tinted surface behind the immersive cover, from the cover's top
    /// edge down the whole player: the blurred cover, darkened and fading to
    /// black. It starts behind the cover, so the cover's dissolving edge meets
    /// the same tint.
    private var immersiveBackdrop: some View {
        let height = canvasHeight ?? size
        return ZStack(alignment: .top) {
            Color.black
            if !reduceTransparency, let artwork = displayedArtwork {
                Image(uiImage: artwork.image)
                    .resizable()
                    .scaledToFill()
                    .frame(width: size, height: height)
                    .clipped()
                    .blur(radius: 32)
                    .overlay(.black.opacity(0.65))
                    .id(artwork.id)
                    .transition(.opacity)
            }

            LinearGradient(
                stops: [
                    .init(color: .clear, location: 0.65),
                    .init(color: .black, location: 1),
                ],
                startPoint: .top,
                endPoint: .bottom
            )
        }
        .frame(width: size, height: height)
        .clipped()
        .animation(animation, value: displayedArtwork?.id)
        .allowsHitTesting(false)
        .accessibilityHidden(true)
    }

    private func cover(_ image: UIImage) -> some View {
        Image(uiImage: image)
            .resizable()
            .aspectRatio(contentMode: style == .sleeve ? .fit : .fill)
            .frame(width: size, height: size)
            .background(.black)
            .clipShape(.rect(cornerRadius: cornerRadius))
    }

    private func backdrop(_ image: UIImage) -> some View {
        // Content atmosphere, not a substitute for the system glass chrome.
        Image(uiImage: image)
            .resizable()
            .scaledToFill()
            .frame(width: size, height: size + 120)
            .clipped()
            .blur(radius: 32)
            .mask {
                LinearGradient(
                    stops: [
                        .init(color: .clear, location: 0.3),
                        .init(color: .black, location: 0.6),
                        .init(color: .black.opacity(0.65), location: 0.8),
                        .init(color: .clear, location: 1),
                    ],
                    startPoint: .top,
                    endPoint: .bottom
                )
            }
            .opacity(0.45)
    }

    private var placeholderArtwork: some View {
        RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
            .fill(
                LinearGradient(
                    colors: [Color.gray.opacity(0.4), Color.gray.opacity(0.2)],
                    startPoint: .topLeading,
                    endPoint: .bottomTrailing
                )
            )
            .overlay {
                if size.isFinite, size > 0 {
                    // Decorative; the artwork's owner names it.
                    Image(systemName: "music.note")
                        .font(.system(size: max(1, size * 0.4)))
                        .foregroundStyle(.white.opacity(0.6))
                        .accessibilityHidden(true)
                }
            }
    }
}

/// The mini player's artwork presentation and the request its cover answers.
/// Held weakly, so the cover is released with the mini player.
@MainActor
private enum MiniPlayerCover {
    private static weak var presentation: ArtworkPresentation?
    private static var key: String?

    static func publish(_ presentation: ArtworkPresentation, for key: String) {
        self.presentation = presentation
        self.key = key
    }

    /// The mini player's cover when it answers `key`; `nil` when it shows
    /// another track or revision, or the track has no artwork.
    static func artwork(for key: String) -> ArtworkPresentation.Artwork? {
        guard self.key == key else { return nil }
        return presentation?.artwork
    }
}

// MARK: - Preview

#Preview("Mini Size") {
    @Previewable @State var audioService = AudioEngineFacade()

    MorphableArtwork(size: 30)
        .audioEngine(audioService)
        .padding()
        .background(Color.black)
}

#Preview("Expanded Size") {
    @Previewable @State var audioService = AudioEngineFacade()

    MorphableArtwork(size: 360, style: .sleeve)
        .audioEngine(audioService)
        .padding()
        .background(Color.black)
}
