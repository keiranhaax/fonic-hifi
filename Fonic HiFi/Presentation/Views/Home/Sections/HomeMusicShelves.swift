import SwiftUI

@MainActor
struct HomeTrackShelf: View {
    let title: LocalizedStringKey
    let tracks: [Track]
    let onTrackTap: (Track) -> Void
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize

    var body: some View {
        VStack(alignment: .leading, spacing: DesignTokens.Spacing.medium) {
            Text(title)
                .font(.headline)
                .padding(.horizontal, DesignTokens.Spacing.large)
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(alignment: .top, spacing: DesignTokens.Spacing.medium) {
                    ForEach(tracks) { track in
                        Button { onTrackTap(track) } label: {
                            VStack(alignment: .leading, spacing: DesignTokens.Spacing.xSmall) {
                                Color.clear
                                    .aspectRatio(1, contentMode: .fit)
                                    .background { HomeCardArtwork(track: track) }
                                    .clipShape(.rect(cornerRadius: DesignTokens.CornerRadius.medium))
                                Text(track.title)
                                    .font(.subheadline.weight(.medium))
                                    .foregroundStyle(.primary)
                                    .lineLimit(dynamicTypeSize.isAccessibilitySize ? nil : 2)
                                Text(track.artist)
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                                    .lineLimit(dynamicTypeSize.isAccessibilitySize ? nil : 1)
                            }
                            .fixedSize(horizontal: false, vertical: true)
                            .frame(maxWidth: .infinity, alignment: .leading)
                        }
                        .buttonStyle(PlaybackPressStyle(pressedScale: 0.98))
                        .accessibilityLabel("Play \(track.title) by \(track.artist)")
                        .containerRelativeFrame(.horizontal, count: dynamicTypeSize.isAccessibilitySize ? 1 : 3, spacing: DesignTokens.Spacing.medium)
                    }
                }
            }
            .contentMargins(.horizontal, DesignTokens.Spacing.large, for: .scrollContent)
            .accessibilityIdentifier("HomeRecentTrackCarousel")
        }
    }
}

struct HomeCollection: Identifiable {
    let id: String
    let title: LocalizedStringKey
    let subtitle: LocalizedStringKey
    let tracks: [Track]
}

@MainActor
struct HomeCollectionsSection: View {
    let collections: [HomeCollection]
    let onPlay: ([Track]) -> Void
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize

    var body: some View {
        VStack(alignment: .leading, spacing: DesignTokens.Spacing.medium) {
            Text("Made for You")
                .font(.headline)
                .padding(.horizontal, DesignTokens.Spacing.large)
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(alignment: .top, spacing: DesignTokens.Spacing.small) {
                    ForEach(collections) { collection in
                        if let cover = collection.tracks.first {
                            Button { onPlay(collection.tracks) } label: {
                                collectionCard(collection, cover: cover)
                            }
                            .buttonStyle(PlaybackPressStyle(pressedScale: 0.98))
                            .accessibilityLabel(Text("Play \(Text(collection.title))"))
                            .accessibilityHint(Text(collection.subtitle))
                            .containerRelativeFrame(.horizontal, count: dynamicTypeSize.isAccessibilitySize ? 1 : 3, spacing: DesignTokens.Spacing.small)
                        }
                    }
                }
            }
            .contentMargins(.horizontal, DesignTokens.Spacing.large, for: .scrollContent)
        }
    }

    private func collectionCard(_ collection: HomeCollection, cover: Track) -> some View {
        VStack(alignment: .leading, spacing: DesignTokens.Spacing.xSmall) {
            Spacer(minLength: 48)
            Text(collection.title)
                .font(.subheadline.weight(.semibold))
            Text(collection.subtitle)
                .font(.caption2)
                .foregroundStyle(.white.opacity(0.85))
        }
        .fixedSize(horizontal: false, vertical: true)
        .padding(DesignTokens.Spacing.medium)
        .frame(maxWidth: .infinity, alignment: .bottomLeading)
        .frame(minHeight: dynamicTypeSize.isAccessibilitySize ? nil : 132)
        .foregroundStyle(.white)
        .background {
            HomeCardArtwork(track: cover)
            LinearGradient(colors: [.clear, .black.opacity(0.85)], startPoint: .top, endPoint: .bottom)
        }
        .clipShape(.rect(cornerRadius: DesignTokens.CornerRadius.medium))
        .overlay {
            RoundedRectangle(cornerRadius: DesignTokens.CornerRadius.medium)
                .strokeBorder(.white.opacity(0.12), lineWidth: 1)
        }
        .accessibilityElement(children: .ignore)
    }
}
