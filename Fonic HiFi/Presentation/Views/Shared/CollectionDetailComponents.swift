import SwiftUI

/// Presentation-only values; loading, persistence, and playback stay with their existing owners.
struct CollectionAlbumInfo: Identifiable {
    let id: UUID
    let title: String
    let artist: String
    let summary: String
    let notes: String?

    init(album: Album, locale: Locale) {
        id = album.id
        title = album.title
        artist = album.albumArtist
        summary = [album.year.map(String.init), LocalizedFormatters.trackCount(album.tracks.count, locale: locale)]
            .compactMap { $0 }.joined(separator: " · ")
        notes = album.notes
    }

    init(album: AlbumEntity, locale: Locale) {
        id = album.id
        title = album.title
        artist = album.albumArtist
        summary = [album.year.map(String.init), LocalizedFormatters.trackCount(album.trackCount, locale: locale)]
            .compactMap { $0 }.joined(separator: " · ")
        notes = album.notes
    }
}

@MainActor
struct CollectionArtwork: View {
    enum Source: Hashable {
        case album(UUID)
        case artist(UUID)
    }

    let source: Source
    var expansion: CGFloat = 1
    @Environment(\.artworkService) private var artworkService
    @Environment(\.artworkRevision) private var artworkRevision
    @Environment(\.colorScheme) private var colorScheme
    @StateObject private var presentation = ArtworkPresentation()

    var body: some View {
        GeometryReader { geometry in
            ZStack {
                if let image = presentation.artwork?.image {
                    Image(uiImage: image)
                        .resizable()
                        .scaledToFill()
                } else {
                    Rectangle().fill(.quaternary)
                    Image(systemName: "music.note")
                        .font(.largeTitle)
                        .foregroundStyle(.secondary)
                }
            }
            .frame(width: geometry.size.width, height: geometry.size.height)
            .clipped()
            .overlay(alignment: .bottom) {
                LinearGradient(
                    stops: [.init(color: .clear, location: 0), .init(color: canvas.opacity(0.65), location: 0.55), .init(color: canvas, location: 1)],
                    startPoint: .top, endPoint: .bottom
                )
                .frame(height: geometry.size.height * 0.38)
                .opacity(expansion)
            }
            .clipShape(.rect(cornerRadius: 14 * (1 - expansion)))
        }
        .accessibilityHidden(true)
        .task(id: LoadID(source: source, revision: artworkRevision)) {
            await presentation.load {
                switch source {
                case let .album(id): await artworkService?.albumArtwork(for: id)
                case let .artist(id): await artworkService?.artistArtwork(for: id)
                }
            }
        }
    }

    private var canvas: Color { colorScheme == .dark ? .black : Color(uiColor: .systemBackground) }

    private struct LoadID: Equatable {
        let source: Source
        let revision: UInt64
    }
}

/// One artwork remains mounted while its frame and the metadata placement change.
struct AlbumHeroHeader: View {
    let albumID: UUID
    let title: String
    let artist: String
    let summary: String
    let notes: String?
    var expansion: CGFloat = 1
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var showsNotes = false

    var body: some View {
        AlbumHeaderLayout(expansion: effectiveExpansion) {
            CollectionArtwork(source: .album(albumID), expansion: effectiveExpansion)
                .accessibilityHidden(false)
                .accessibilityElement(children: .ignore)
                .accessibilityLabel("Album artwork")
                .accessibilityIdentifier("AlbumHeroArtwork")
            VStack(alignment: .leading, spacing: 6) {
                Text(title)
                    .font(.title2.bold())
                    .fixedSize(horizontal: false, vertical: true)
                    .accessibilityAddTraits(.isHeader)
                Text(artist).font(.headline).foregroundStyle(.secondary)
                Text(summary).font(.subheadline).foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                if let notes, !notes.isEmpty {
                    VStack(alignment: .leading, spacing: 0) {
                        Text(notes)
                            .font(.subheadline)
                            .foregroundStyle(.secondary)
                            .lineLimit(showsNotes ? nil : 2)
                        Button(showsNotes ? "Less" : "More") {
                            withAnimation(reduceMotion ? nil : .smooth(duration: 0.25)) {
                                showsNotes.toggle()
                            }
                        }
                        .font(.subheadline)
                        .underline()
                        .frame(minHeight: 44)
                        .accessibilityLabel(showsNotes ? "Show less album description" : "Show full album description")
                    }
                    .padding(.top, 6)
                }
            }
        }
    }

    private var effectiveExpansion: CGFloat { dynamicTypeSize.isAccessibilitySize ? 1 : expansion }
}

private struct AlbumHeaderLayout: Layout {
    var expansion: CGFloat

    var animatableData: CGFloat {
        get { expansion }
        set { expansion = newValue }
    }

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        let width = proposal.width ?? 390
        let frames = frames(width: width, subviews: subviews)
        return CGSize(width: width, height: max(frames.0.maxY, frames.1.maxY) + 16)
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        guard subviews.count == 2 else { return }
        let frames = frames(width: bounds.width, subviews: subviews)
        for (view, frame) in zip(subviews, [frames.0, frames.1]) {
            view.place(at: CGPoint(x: bounds.minX + frame.minX, y: bounds.minY + frame.minY), proposal: ProposedViewSize(frame.size))
        }
    }

    private func frames(width: CGFloat, subviews: Subviews) -> (CGRect, CGRect) {
        guard subviews.count == 2 else { return (.zero, .zero) }
        let progress = min(1, max(0, expansion))
        let inset: CGFloat = 20
        let compactSize = min(180, width * 0.38)
        let artworkSize = compactSize + (width - compactSize) * progress
        let artworkTop = 64 * (1 - progress)
        let metadataX = inset + (compactSize + 16) * (1 - progress)
        let metadataWidth = max(1, width - inset - metadataX)
        let metadata = subviews[1].sizeThatFits(ProposedViewSize(width: metadataWidth, height: nil))
        let compactY = 64 + max(0, (compactSize - metadata.height) / 2)
        let metadataY = compactY + (width - 28 - compactY) * progress
        return (
            CGRect(x: inset * (1 - progress), y: artworkTop, width: artworkSize, height: artworkSize),
            CGRect(x: metadataX, y: metadataY, width: metadataWidth, height: metadata.height)
        )
    }
}

/// Play and Shuffle for a collection. These sit in scrolling content, so they
/// use standard bordered styles in the app tint rather than glass.
struct CollectionPlaybackButtons: View {
    let isEmpty: Bool
    let play: () -> Void
    let shuffle: () -> Void
    var playIdentifier = "PlayAlbum"
    var shuffleIdentifier = "ShuffleAlbum"
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize

    var body: some View {
        let layout = dynamicTypeSize.isAccessibilitySize
            ? AnyLayout(VStackLayout(spacing: 12))
            : AnyLayout(HStackLayout(spacing: 12))
        layout {
            Button(action: play) {
                Label("Play", systemImage: "play.fill").frame(maxWidth: .infinity, minHeight: 32)
            }
            .buttonStyle(.borderedProminent)
            .accessibilityIdentifier(playIdentifier)
            Button(action: shuffle) {
                Label("Shuffle", systemImage: "shuffle").frame(maxWidth: .infinity, minHeight: 32)
            }
            .buttonStyle(.bordered)
            .accessibilityIdentifier(shuffleIdentifier)
        }
        .buttonBorderShape(.capsule)
        .disabled(isEmpty)
    }
}

/// A numbered collection row. The menu content appears both behind the
/// trailing More button and on long-press, so every caller gets the same actions.
struct CollectionTrackRow<MenuContent: View>: View {
    let number: Int
    let title: String
    let duration: String
    let isCurrent: Bool
    let isPlaying: Bool
    let play: () -> Void
    @ViewBuilder let menu: () -> MenuContent
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        HStack(spacing: 4) {
            Button(action: play) {
                HStack(spacing: 12) {
                    Group {
                        if isCurrent {
                            // A waveform in both states: it moves while playing
                            // (unless Reduce Motion is on) and rests when paused.
                            Image(systemName: "waveform")
                                .symbolEffect(.variableColor.iterative, isActive: isPlaying && !reduceMotion)
                                .foregroundStyle(.tint)
                        } else {
                            Text(number > 0 ? String(number) : "–").foregroundStyle(.secondary)
                        }
                    }
                    .font(.subheadline)
                    .frame(width: 26)
                    Text(title).font(.body).multilineTextAlignment(.leading)
                    Spacer(minLength: 8)
                    Text(duration).font(.subheadline.monospacedDigit()).foregroundStyle(.secondary)
                }
                .frame(minHeight: 48)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .contextMenu(menuItems: menu)
            .accessibilityLabel("Play \(title)")
            .accessibilityValue(isCurrent ? (isPlaying ? "Playing" : "Paused") : "")
            Menu(content: menu) {
                Image(systemName: "ellipsis")
                    .frame(width: 44, height: 44)
                    .background(.quaternary, in: Circle().inset(by: 8))
            }
            .accessibilityLabel("More actions for \(title)")
        }
        .padding(.leading, 12)
        .padding(.trailing, 4)
    }
}

struct CollectionAlbumRow: View {
    let album: CollectionAlbumInfo
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            HStack(spacing: 14) {
                LazyArtworkView(albumId: album.id, size: 72, cornerRadius: 8)
                VStack(alignment: .leading, spacing: 6) {
                    Text(album.title).font(.headline).multilineTextAlignment(.leading)
                    Text(album.summary).font(.subheadline).foregroundStyle(.secondary)
                }
                Spacer(minLength: 0)
                Image(systemName: "chevron.right").foregroundStyle(.tertiary)
            }
            .padding(12)
            .background(.quaternary.opacity(0.5), in: .rect(cornerRadius: 16))
            .overlay { RoundedRectangle(cornerRadius: 16).strokeBorder(.primary.opacity(0.06)) }
        }
        .buttonStyle(.plain)
        .accessibilityLabel("Open album \(album.title) by \(album.artist)")
    }
}

struct CollectionSectionLabel: View {
    let title: LocalizedStringResource
    var body: some View {
        Text(title)
            .textCase(.uppercase)
            .font(.caption.weight(.medium))
            .tracking(2)
            .foregroundStyle(.secondary)
            .accessibilityAddTraits(.isHeader)
    }
}

struct CollectionAlbumShelf: View {
    let albums: [CollectionAlbumInfo]
    let select: (UUID) -> Void

    var body: some View {
        if let first = albums.first {
            VStack(alignment: .leading, spacing: 12) {
                CollectionSectionLabel(title: "More by \(first.artist)")
                ScrollView(.horizontal, showsIndicators: false) {
                    LazyHStack(alignment: .top, spacing: 12) {
                        ForEach(albums) { album in
                            Button { select(album.id) } label: {
                                VStack(alignment: .leading, spacing: 6) {
                                    LazyArtworkView(albumId: album.id, size: 112, cornerRadius: 10)
                                    Text(album.title).font(.subheadline).lineLimit(2)
                                }
                                .frame(width: 112, alignment: .leading)
                            }
                            .buttonStyle(.plain)
                            .accessibilityLabel("Open album \(album.title) by \(album.artist)")
                        }
                    }
                }
            }
        }
    }
}

struct CollectionCredit: Identifiable {
    let name: String
    var roles: [String]
    var id: String { name }

    static func grouped(artist: String, producer: String?, composers: [String]) -> [Self] {
        var credits: [Self] = []
        let entries = [(artist, String(localized: "Artist")), (producer ?? "", String(localized: "Producer"))]
            + composers.map { ($0, String(localized: "Composer")) }
        for (rawName, role) in entries {
            let name = rawName.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !name.isEmpty else { continue }
            if let index = credits.firstIndex(where: { $0.name == name }) {
                if !credits[index].roles.contains(role) { credits[index].roles.append(role) }
            } else {
                credits.append(Self(name: name, roles: [role]))
            }
        }
        return credits
    }
}

struct CollectionCredits: View {
    let credits: [CollectionCredit]

    var body: some View {
        if !credits.isEmpty {
            VStack(alignment: .leading, spacing: 12) {
                CollectionSectionLabel(title: "Credits")
                VStack(alignment: .leading, spacing: 16) {
                    ForEach(credits) { credit in
                        HStack(spacing: 16) {
                            Image(systemName: "person.3.fill").font(.title2).foregroundStyle(.secondary)
                            VStack(alignment: .leading, spacing: 4) {
                                Text(credit.name).font(.headline)
                                Text(credit.roles.joined(separator: ", ")).font(.subheadline).foregroundStyle(.secondary)
                            }
                        }
                        .accessibilityElement(children: .combine)
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(16)
                .background(.quaternary.opacity(0.4), in: .rect(cornerRadius: 16))
            }
        }
    }
}
