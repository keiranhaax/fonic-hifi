import SwiftUI

/// Recent additions presented as an artwork-led, manually paged spotlight.
/// Shows every track it is given; `HomeRecentAdditions` decides how many.
@MainActor
struct RecentlyAddedSection: View {
    let tracks: [Track]
    let onTrackTap: (Track) -> Void
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    @Environment(\.verticalSizeClass) private var verticalSizeClass

    var body: some View {
        Group {
            if dynamicTypeSize.isAccessibilitySize {
                VStack(spacing: DesignTokens.Spacing.medium) {
                    ForEach(tracks) { track in
                        featuredButton(track)
                    }
                }
            } else {
                TabView {
                    ForEach(tracks) { track in
                        featuredButton(track)
                    }
                }
                .tabViewStyle(.page(indexDisplayMode: tracks.count > 1 ? .always : .never))
                // Landscape artwork leaves room for the shelves in the reference.
                // A phone in landscape gets a wider banner, so the title and
                // Play stay above the tab bar instead of below the fold.
                .aspectRatio(verticalSizeClass == .compact ? 2.8 : 1.6, contentMode: .fit)
            }
        }
        .padding(.horizontal, DesignTokens.Spacing.large)
    }

    private func featuredButton(_ track: Track) -> some View {
        Button { onTrackTap(track) } label: {
            HomeFeatureCard(
                track: track,
                eyebrow: "Recently Added",
                title: track.title,
                subtitle: track.artist,
                reservesPageIndicator: tracks.count > 1 && !dynamicTypeSize.isAccessibilitySize
            )
        }
        .buttonStyle(PlaybackPressStyle(pressedScale: 0.985))
        .contextMenu { TrackActionsMenu(track: TrackActionTarget(track)) }
        .accessibilityLabel("Play \(track.title) by \(track.artist)")
        .accessibilityIdentifier(track.id == tracks.first?.id ? "HomeFeaturedTrack" : "HomeFeaturedAddition")
    }
}

/// Shared visual treatment for a featured track or a real local collection.
struct HomeFeatureCard: View {
    let track: Track
    let eyebrow: LocalizedStringKey
    let title: String
    let subtitle: String
    var isGeneratedOnDevice = false
    var reservesPageIndicator = false
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize

    var body: some View {
        VStack(alignment: .leading, spacing: DesignTokens.Spacing.small) {
            Spacer(minLength: DesignTokens.Spacing.large)
            Text(eyebrow)
                .font(.caption.weight(.medium))
                .foregroundStyle(.white.opacity(0.85))
            Text(title)
                .font(.title2.bold())
                .lineLimit(dynamicTypeSize.isAccessibilitySize ? nil : 2)
            Text(subtitle)
                .font(.subheadline)
                .foregroundStyle(.white.opacity(0.85))
                .lineLimit(dynamicTypeSize.isAccessibilitySize ? nil : 2)
            if isGeneratedOnDevice {
                Label {
                    Text(
                        "Generated on device",
                        comment: "Marks Home recommendations chosen or described by the on-device model"
                    )
                } icon: {
                    Image(systemName: "sparkles")
                }
                .font(.caption.weight(.medium))
                .foregroundStyle(.white.opacity(0.85))
            }
            Image(systemName: "play.fill")
                .font(.system(size: 20, weight: .semibold))
                .frame(width: 48, height: 48)
                // The card scrolls with the content, so the glyph sits on a
                // plain fill; glass stays on the bars and floating controls.
                .background(.white.opacity(0.2), in: .circle)
                .padding(.top, DesignTokens.Spacing.small)
        }
        .padding(DesignTokens.Spacing.large)
        .padding(.bottom, reservesPageIndicator ? DesignTokens.Spacing.large : 0)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .bottomLeading)
        .foregroundStyle(.white)
        .background {
            HomeCardArtwork(track: track)
            if dynamicTypeSize.isAccessibilitySize {
                Color.black.opacity(0.65)
            } else {
                // Dark where the text sits, at the bottom, and clear above
                // it, so a patterned cover stays vivid without competing
                // with the title.
                LinearGradient(
                    stops: [
                        .init(color: .black.opacity(0.1), location: 0),
                        .init(color: .black.opacity(0.45), location: 0.4),
                        .init(color: .black.opacity(0.85), location: 1),
                    ],
                    startPoint: .top,
                    endPoint: .bottom
                )
            }
        }
        .clipShape(.rect(cornerRadius: DesignTokens.CornerRadius.xLarge))
        .overlay {
            RoundedRectangle(cornerRadius: DesignTokens.CornerRadius.xLarge)
                .strokeBorder(.white.opacity(0.16), lineWidth: 1)
        }
        .contentShape(.rect(cornerRadius: DesignTokens.CornerRadius.xLarge))
        .accessibilityElement(children: .ignore)
    }
}

struct HomeCardArtwork: View {
    let track: Track

    var body: some View {
        GeometryReader { canvas in
            LazyArtworkView(track: track, size: max(canvas.size.width, canvas.size.height), cornerRadius: 0)
                .frame(width: canvas.size.width, height: canvas.size.height)
                .clipped()
        }
        // Shows through the translucent placeholder of a track without a
        // cover: one stable color per album, so such cards are told apart.
        .background(Self.placeholderTints[Self.placeholderTintIndex(
            album: track.album,
            artist: track.albumArtist.flatMap { $0.isEmpty ? nil : $0 } ?? track.artist
        )])
        .accessibilityHidden(true)
    }

    static let placeholderTints: [Color] = [
        DesignTokens.Settings.terracotta,
        DesignTokens.Settings.slate,
        DesignTokens.Settings.sage,
        DesignTokens.Settings.amber,
        DesignTokens.Settings.warmGrey,
    ]

    /// A stable index into `placeholderTints` for an album: FNV-1a over its
    /// normalized name and artist, the same on every launch, unlike `hashValue`.
    static func placeholderTintIndex(album: String, artist: String) -> Int {
        let key = "\(album)\u{1F}\(artist)"
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .lowercased()
        var hash: UInt64 = 0xcbf2_9ce4_8422_2325
        for byte in key.utf8 {
            hash ^= UInt64(byte)
            hash = hash &* 0x0000_0100_0000_01b3
        }
        return Int(hash % UInt64(placeholderTints.count))
    }
}
