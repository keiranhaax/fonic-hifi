import SwiftUI

/// A stationary content backdrop; system glass remains responsible for navigation.
@MainActor
struct HomeArtworkBackground: View {
    @EnvironmentObject private var audioEngine: AudioEngineFacade
    @Environment(\.artworkService) private var artworkService
    @Environment(\.artworkRevision) private var artworkRevision
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency
    @AppStorage(AppPreferenceKey.artworkTheming) private var themingEnabled = true
    @AppStorage(AppPreferenceKey.artworkThemingInLightMode) private var lightModeTheming = true
    @AppStorage(AppPreferenceKey.nowPlayingAnimations) private var animationEnabled = true
    @StateObject private var presentation = ArtworkPresentation()

    private var showsArtwork: Bool {
        themingEnabled && !reduceTransparency && (colorScheme == .dark || lightModeTheming)
    }

    var body: some View {
        GeometryReader { canvas in
            let base = Color(uiColor: .systemBackground)
            ZStack {
                base
                if showsArtwork, let artwork = presentation.artwork {
                    Image(uiImage: artwork.image)
                        .resizable()
                        .scaledToFill()
                        .frame(width: canvas.size.width, height: canvas.size.height)
                        .clipped()
                        .blur(radius: 48)
                        .scaleEffect(1.15)
                        .id(artwork.id)
                        .transition(.opacity)
                    LinearGradient(
                        stops: [
                            .init(color: base.opacity(colorScheme == .dark ? 0.55 : 0.82), location: 0),
                            .init(color: base.opacity(0.72), location: 0.45),
                            .init(color: base.opacity(0.96), location: 0.85),
                            .init(color: base, location: 1),
                        ],
                        startPoint: .top,
                        endPoint: .bottom
                    )
                }
            }
            .frame(width: canvas.size.width, height: canvas.size.height)
            .clipped()
            .animation(
                reduceMotion || !animationEnabled ? nil : .easeInOut(duration: DesignTokens.Animation.backdropDuration),
                value: presentation.artwork?.id
            )
        }
        .ignoresSafeArea()
        .allowsHitTesting(false)
        .accessibilityHidden(true)
        // Keyed on the artwork revision too, as the player's cover is, so
        // downloaded artwork replaces the backdrop of the track it belongs to.
        .task(id: "\(audioEngine.currentTrack?.id.uuidString ?? "none"):\(artworkRevision)") {
            let trackID = audioEngine.currentTrack?.id
            let fallback = audioEngine.currentTrack?.artwork
            await presentation.load {
                guard let trackID else { return nil }
                return await artworkService?.artwork(for: trackID) ?? fallback
            }
        }
    }
}
