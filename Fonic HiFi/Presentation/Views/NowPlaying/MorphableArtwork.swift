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
    var canvasHeight: CGFloat?

    @EnvironmentObject private var audioService: AudioEngineFacade
    @Environment(\.artworkService) private var artworkService
    @Environment(\.artworkRevision) private var artworkRevision
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency
    @StateObject private var presentation = ArtworkPresentation()

    private var cornerRadius: CGFloat {
        switch style {
        case .compact: size / 4
        case .sleeve: DesignTokens.CornerRadius.medium
        case .immersive: 0
        }
    }

    var body: some View {
        ZStack {
            if let artwork = presentation.artwork {
                artworkContent(artwork.image)
                    .id(artwork.id)
                    .transition(coverTransition)
            } else {
                placeholderArtwork
                    .frame(height: style == .immersive ? (canvasHeight ?? size) * 0.66 : nil)
                    .mask {
                        if style == .immersive {
                            LinearGradient(
                                stops: [
                                    .init(color: .black, location: 0.7),
                                    .init(color: .clear, location: 1),
                                ],
                                startPoint: .top,
                                endPoint: .bottom
                            )
                        } else {
                            Color.black
                        }
                    }
                    .frame(maxHeight: style == .immersive ? .infinity : nil, alignment: .top)
                    .transition(.opacity)
            }
        }
        .frame(width: size, height: canvasHeight ?? size)
        .animation(animation, value: presentation.artwork?.id)
        .background(alignment: .top) {
            if style == .sleeve, !reduceTransparency {
                ZStack {
                    if let artwork = presentation.artwork {
                        backdrop(artwork.image)
                            .id(artwork.id)
                            .transition(.opacity)
                    }
                }
                .animation(animation?.speed(0.8), value: presentation.artwork?.id)
                .allowsHitTesting(false)
                .accessibilityHidden(true)
            }
        }
        .task(id: "\(audioService.currentTrack?.id.uuidString ?? "none"):\(artworkRevision)") {
            let trackID = audioService.currentTrack?.id
            let fallback = audioService.currentTrack?.artwork
            await presentation.load {
                guard let trackID else { return nil }
                return await artworkService?.artwork(for: trackID) ?? fallback
            }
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

    private func immersiveCover(_ image: UIImage) -> some View {
        let height = canvasHeight ?? size
        return ZStack(alignment: .top) {
            Color.black
            if !reduceTransparency {
                Image(uiImage: image)
                    .resizable()
                    .scaledToFill()
                    .frame(width: size, height: height)
                    .clipped()
                    .blur(radius: 32)
                    .overlay(.black.opacity(0.65))
            }

            Image(uiImage: image)
                .resizable()
                .scaledToFill()
                .frame(width: size, height: height * 0.66)
                .clipped()
                .mask {
                    LinearGradient(
                        stops: [
                            .init(color: .black, location: 0),
                            .init(color: .black, location: 0.6),
                            .init(color: .clear, location: 0.9),
                        ],
                        startPoint: .top,
                        endPoint: .bottom
                    )
                }

            // Protect the header over bright covers without adding another glass surface.
            LinearGradient(
                colors: [.black.opacity(0.8), .clear],
                startPoint: .top,
                endPoint: .bottom
            )
            .frame(height: height * 0.28)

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
                    Image(systemName: "music.note")
                        .font(.system(size: max(1, size * 0.4)))
                        .foregroundStyle(.white.opacity(0.6))
                }
            }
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
