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

/// The page color behind album and artist detail screens: black in dark mode,
/// the system background in light mode.
enum CollectionCanvas {
    static func color(for colorScheme: ColorScheme) -> Color {
        colorScheme == .dark ? .black : Color(uiColor: .systemBackground)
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
    @Environment(\.albumArtworkPreviews) private var albumPreviews
    @Environment(\.artworkRevision) private var artworkRevision
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @StateObject private var presentation = ArtworkPresentation()

    private var displayedImage: UIImage? {
        if let image = presentation.artwork?.image { return image }
        guard case let .album(id) = source else { return nil }
        return albumPreviews?.image(for: id, revision: artworkRevision)
    }

    var body: some View {
        GeometryReader { geometry in
            ZStack {
                if let image = displayedImage {
                    // Keyed by the loaded cover, so a first cover fades in over
                    // the placeholder and a replacement crossfades.
                    Image(uiImage: image)
                        .resizable()
                        .scaledToFill()
                        .id(ObjectIdentifier(image))
                        .transition(.opacity)
                } else {
                    Rectangle().fill(.quaternary)
                    Image(systemName: "music.note")
                        .font(.largeTitle)
                        .foregroundStyle(.secondary)
                }
            }
            .animation(
                reduceMotion ? nil : .easeOut(duration: DesignTokens.Animation.standardFadeDuration),
                value: presentation.artwork?.id
            )
            .frame(width: geometry.size.width, height: geometry.size.height)
            .clipped()
            .overlay(alignment: .bottom) {
                LinearGradient(stops: fadeStops, startPoint: .top, endPoint: .bottom)
                    .frame(height: fadeHeight(heroHeight: geometry.size.height))
                    .opacity(expansion)
            }
            // The expanded hero runs under the status bar, whose clock and
            // indicators follow the appearance, not the cover: a short band
            // of the page color keeps them legible on any artwork.
            .overlay(alignment: .top) {
                LinearGradient(
                    colors: [canvas.opacity(0.55), canvas.opacity(0)],
                    startPoint: .top,
                    endPoint: .bottom
                )
                .frame(height: Self.statusBandHeight)
                .opacity(expansion)
                .allowsHitTesting(false)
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
            if !Task.isCancelled, presentation.artwork == nil, case let .album(id) = source {
                albumPreviews?.update(nil, for: id, revision: artworkRevision)
            }
        }
    }

    private var canvas: Color { CollectionCanvas.color(for: colorScheme) }

    /// How far the status-bar band reaches down the hero.
    static let statusBandHeight: CGFloat = 110

    /// The hero's lower fade into the page, tuned here only. Dark mode runs a
    /// long fade over the lower half (dark into black shows no haze). Light
    /// mode uses a shorter ramp, because a long fade from a dark cover to white
    /// passes through grey and reads as haze, then holds solid canvas under the
    /// title so the cover's own printed text cannot show through it.
    private var fadeStops: [Gradient.Stop] {
        if colorScheme == .dark {
            return [
                .init(color: .clear, location: 0),
                .init(color: canvas.opacity(0.9), location: 0.5),
                .init(color: canvas, location: 0.75),
            ]
        }
        return [
            .init(color: .clear, location: 0),
            .init(color: canvas.opacity(0.9), location: 0.55),
            .init(color: canvas, location: 0.62),
            .init(color: canvas, location: 1),
        ]
    }

    private func fadeHeight(heroHeight: CGFloat) -> CGFloat {
        heroHeight * (colorScheme == .dark ? 0.5 : 0.32)
    }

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
    /// When set, the title reports whether it has scrolled under the bar whose
    /// bottom edge (in global coordinates) this is.
    var barBottom: CGFloat?
    var onTitleCollapse: (Bool) -> Void = { _ in }
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.verticalSizeClass) private var verticalSizeClass
    @State private var showsNotes = false
    @State private var collapsedNotesHeight: CGFloat = 0
    @State private var fullNotesHeight: CGFloat = 0

    var body: some View {
        AlbumHeaderLayout(expansion: effectiveExpansion, isCompactHeight: verticalSizeClass == .compact) {
            CollectionArtwork(source: .album(albumID), expansion: effectiveExpansion)
                .scrollTransition(
                    topLeading: reduceMotion || dynamicTypeSize.isAccessibilitySize ? .identity : .interactive,
                    bottomTrailing: .identity,
                    axis: .vertical
                ) { cover, phase in
                    cover.scaleEffect(phase.isIdentity ? 1 : 0.96, anchor: .bottom)
                }
                .accessibilityHidden(false)
                .accessibilityElement(children: .ignore)
                .accessibilityLabel("Album artwork")
                .accessibilityIdentifier("AlbumHeroArtwork")
            VStack(alignment: .leading, spacing: 6) {
                Text(title)
                    .font(.title2.bold())
                    .fixedSize(horizontal: false, vertical: true)
                    .accessibilityAddTraits(.isHeader)
                    .reportsTitleCollapse(barBottom: barBottom, onTitleCollapse)
                Text(artist).font(.headline).foregroundStyle(.secondary)
                Text(summary).font(.subheadline).foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                if let notes, !notes.isEmpty {
                    VStack(alignment: .leading, spacing: 0) {
                        Text(notes)
                            .font(.subheadline)
                            .foregroundStyle(.secondary)
                            .lineLimit(showsNotes ? nil : 2)
                            .background(alignment: .topLeading) { notesMeasure(notes) }
                        // A note that already fits in two lines has nothing to expand.
                        if showsNotes || fullNotesHeight > collapsedNotesHeight + 0.5 {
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
                    }
                    .padding(.top, 6)
                }
            }
        }
    }

    /// Accessibility sizes always stack the cover over the text, which needs
    /// the full width. A phone in landscape (compact height) keeps the compact
    /// side-by-side layout, so a cover as tall as the screen is wide cannot
    /// push the title and Play off screen. Portrait is unchanged.
    private var effectiveExpansion: CGFloat {
        if dynamicTypeSize.isAccessibilitySize { return 1 }
        if verticalSizeClass == .compact { return 0 }
        return expansion
    }

    /// Two hidden copies of the notes at the shown width: one held to the
    /// collapsed two lines, one at full length. Their heights differ only when
    /// the collapsed text is truncated.
    private func notesMeasure(_ notes: String) -> some View {
        ZStack(alignment: .topLeading) {
            Text(notes)
                .lineLimit(2)
                .fixedSize(horizontal: false, vertical: true)
                .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { collapsedNotesHeight = $0 }
            Text(notes)
                .fixedSize(horizontal: false, vertical: true)
                .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { fullNotesHeight = $0 }
        }
        .font(.subheadline)
        .hidden()
        .accessibilityHidden(true)
    }
}

private struct AlbumHeaderLayout: Layout {
    var expansion: CGFloat
    /// A phone in landscape: a smaller cover under a shorter bar, so Play and
    /// Shuffle sit above the mini player instead of under it.
    var isCompactHeight = false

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
        let compactSize = min(isCompactHeight ? 112 : 180, width * 0.38)
        let compactTop: CGFloat = isCompactHeight ? 44 : 64
        let artworkSize = compactSize + (width - compactSize) * progress
        let artworkTop = compactTop * (1 - progress)
        let metadataX = inset + (compactSize + 16) * (1 - progress)
        let metadataWidth = max(1, width - inset - metadataX)
        let metadata = subviews[1].sizeThatFits(ProposedViewSize(width: metadataWidth, height: nil))
        let compactY = compactTop + max(0, (compactSize - metadata.height) / 2)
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
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    /// Play and Shuffle start playback, so they tick like a track row does.
    @State private var playbackTaps = 0

    var body: some View {
        let layout = dynamicTypeSize.isAccessibilitySize
            ? AnyLayout(VStackLayout(spacing: 12))
            : AnyLayout(HStackLayout(spacing: 12))
        layout {
            Button {
                playbackTaps += 1
                play()
            } label: {
                Label("Play", systemImage: "play.fill")
                    .frame(maxWidth: .infinity, minHeight: 32)
                    .modifier(PlayCapsuleLabelColor())
            }
            .buttonStyle(.borderedProminent)
            .accessibilityIdentifier(playIdentifier)
            Button {
                playbackTaps += 1
                shuffle()
            } label: {
                Label("Shuffle", systemImage: "shuffle").frame(maxWidth: .infinity, minHeight: 32)
            }
            .buttonStyle(.bordered)
            .accessibilityIdentifier(shuffleIdentifier)
        }
        .buttonBorderShape(.capsule)
        .labelStyle(PlaybackButtonLabelStyle())
        .disabled(isEmpty)
        // Play and Shuffle fade to enabled when the tracks arrive.
        .animation(reduceMotion ? nil : .snappy, value: isEmpty)
        .hapticFeedback(.impact(weight: .light), trigger: playbackTaps)
    }
}

/// The filled Play capsule's label: white on the light-mode accent, black on
/// the brighter dark-mode accent, where white is only about 3:1. A disabled
/// button keeps the system's disabled label color.
private struct PlayCapsuleLabelColor: ViewModifier {
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.isEnabled) private var isEnabled

    @ViewBuilder
    func body(content: Content) -> some View {
        if isEnabled {
            content.foregroundStyle(colorScheme == .dark ? Color.black : Color.white)
        } else {
            content
        }
    }
}

/// Keeps each glyph in its button's own label color. Inside a List the default
/// label style tints icons with the accent, which hides Play's glyph on its
/// accent fill.
private struct PlaybackButtonLabelStyle: LabelStyle {
    func makeBody(configuration: Configuration) -> some View {
        HStack(spacing: DesignTokens.Spacing.small) {
            configuration.icon
            configuration.title
        }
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
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    @Environment(\.themePalette) private var theme
    /// The number column grows with the text size, like the numbers in it.
    @ScaledMetric(relativeTo: .subheadline) private var numberWidth: CGFloat = CollectionTrackRowMetrics.numberWidth
    /// A tap that plays the row ticks, as track rows in Library and Search do.
    @State private var playTaps = 0

    var body: some View {
        let isAccessibilitySize = dynamicTypeSize.isAccessibilitySize
        // Accessibility sizes stack the duration under the title so the title
        // gets the row's width, and the More button sits at the top.
        HStack(alignment: isAccessibilitySize ? .top : .center, spacing: 4) {
            Button {
                playTaps += 1
                play()
            } label: {
                HStack(
                    alignment: isAccessibilitySize ? .firstTextBaseline : .center,
                    spacing: CollectionTrackRowMetrics.numberSpacing
                ) {
                    ZStack {
                        if isCurrent {
                            // A waveform in both states: it moves while playing
                            // (unless Reduce Motion is on) and rests when paused.
                            Image(systemName: "waveform")
                                .symbolEffect(.variableColor.iterative, isActive: isPlaying && !reduceMotion)
                                .foregroundStyle(.tint)
                                .transition(.opacity)
                        } else {
                            // Three digits shrink slightly rather than truncate.
                            Text(number > 0 ? String(number) : "–")
                                .monospacedDigit()
                                .lineLimit(1)
                                .minimumScaleFactor(0.7)
                                .foregroundStyle(.secondary)
                                .transition(.opacity)
                        }
                    }
                    .font(.subheadline)
                    .frame(width: numberWidth)
                    if isAccessibilitySize {
                        VStack(alignment: .leading, spacing: 2) {
                            Text(title).font(.body).multilineTextAlignment(.leading)
                            durationText
                        }
                        Spacer(minLength: 0)
                    } else {
                        Text(title).font(.body).multilineTextAlignment(.leading)
                        Spacer(minLength: 8)
                        durationText
                    }
                }
                .frame(minHeight: 48)
                .contentShape(Rectangle())
            }
            .buttonStyle(PlaybackPressStyle(pressedScale: 0.985))
            .contextMenu(menuItems: menu)
            .accessibilityLabel("Play \(title)")
            .accessibilityValue(isCurrent ? (isPlaying ? "Playing" : "Paused") : "")
            Menu(content: menu) {
                // An explicit color: a hierarchical style here would resolve against the menu's tint.
                Image(systemName: "ellipsis")
                    .foregroundStyle(Color.secondary)
                    .frame(width: 44, height: 44)
                    .contentShape(.rect)
            }
            .accessibilityLabel("More actions for \(title)")
        }
        .padding(.leading, CollectionTrackRowMetrics.leadingPadding)
        .padding(.trailing, 4)
        // The current-row tint `TrackRowView` uses; the marker and the tint fade together.
        .background(
            isCurrent ? theme.subtle : Color.clear,
            in: .rect(cornerRadius: DesignTokens.CornerRadius.small)
        )
        .animation(
            reduceMotion ? nil : .easeOut(duration: DesignTokens.Animation.quickFadeDuration),
            value: isCurrent
        )
        .hapticFeedback(.impact(weight: .light), trigger: playTaps)
    }

    private var durationText: some View {
        Text(duration).font(.subheadline.monospacedDigit()).foregroundStyle(.secondary)
    }
}

/// Shared by the row and the divider between rows, so the divider starts at
/// the title's leading edge at every text size.
enum CollectionTrackRowMetrics {
    static let leadingPadding: CGFloat = 12
    static let numberWidth: CGFloat = 26
    static let numberSpacing: CGFloat = 12
}

/// The divider between two `CollectionTrackRow`s.
struct CollectionTrackDivider: View {
    @ScaledMetric(relativeTo: .subheadline) private var numberWidth: CGFloat = CollectionTrackRowMetrics.numberWidth

    var body: some View {
        Divider().padding(
            .leading,
            CollectionTrackRowMetrics.leadingPadding + numberWidth + CollectionTrackRowMetrics.numberSpacing
        )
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
            .background(.quaternary.opacity(0.5), in: .rect(cornerRadius: DesignTokens.CornerRadius.large))
            .overlay {
                RoundedRectangle(cornerRadius: DesignTokens.CornerRadius.large).strokeBorder(.primary.opacity(0.06))
            }
        }
        .buttonStyle(PlaybackPressStyle(pressedScale: 0.985))
        .accessibilityLabel("Open album \(album.title) by \(album.artist)")
    }
}

struct CollectionSectionLabel: View {
    let title: LocalizedStringResource
    var body: some View {
        Text(title)
            .font(.title3.weight(.semibold))
            .foregroundStyle(.primary)
            .accessibilityAddTraits(.isHeader)
    }
}

/// Each shelf has its own source space, even when several pages list the same album.
struct RelatedAlbumSelection<Value: Hashable>: Hashable {
    let album: Value
    let namespace: Namespace.ID
}

struct CollectionAlbumShelf: View {
    let albums: [CollectionAlbumInfo]
    let select: (UUID, Namespace.ID) -> Void
    @Namespace private var zoomNamespace
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize

    var body: some View {
        // Accessibility sizes widen the cards so whole words fit the width.
        let isAccessibilitySize = dynamicTypeSize.isAccessibilitySize
        let cardWidth: CGFloat = isAccessibilitySize ? 168 : 112
        if let first = albums.first {
            VStack(alignment: .leading, spacing: 12) {
                CollectionSectionLabel(title: "More by \(first.artist)")
                ScrollView(.horizontal, showsIndicators: false) {
                    LazyHStack(alignment: .top, spacing: 12) {
                        ForEach(Array(albums.enumerated()), id: \.element.id) { index, album in
                            Button { select(album.id, zoomNamespace) } label: {
                                VStack(alignment: .leading, spacing: 6) {
                                    LazyArtworkView(albumId: album.id, size: cardWidth, cornerRadius: 10)
                                        .modifier(AlbumCoverMotion(axis: .horizontal))
                                        .matchedTransitionSource(id: album.id, in: zoomNamespace)
                                    Text(album.title).font(.subheadline).lineLimit(isAccessibilitySize ? 3 : 2)
                                }
                                .frame(width: cardWidth, alignment: .leading)
                            }
                            .buttonStyle(PlaybackPressStyle(pressedScale: 0.97))
                            .accessibilityLabel("Open album \(album.title) by \(album.artist)")
                            .id(index)
                        }
                    }
                    .scrollTargetLayout()
                }
                .scrollTargetBehavior(.viewAligned)
                .modifier(AlbumScrollFeedback())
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
                .background(.quaternary.opacity(0.4), in: .rect(cornerRadius: DesignTokens.CornerRadius.large))
            }
        }
    }
}

// MARK: - Collapsing bar title

extension View {
    /// Reports whether this header title has scrolled up under the navigation
    /// bar, whose bottom edge is `barBottom` in global coordinates. The value
    /// is a Bool, so `onChange` runs only when the title crosses that edge,
    /// never on every scroll frame. A nil `barBottom` turns tracking off.
    /// It counts as under the bar once half of it is, so a large title does
    /// not slide fully beneath the bar's buttons before the bar takes over.
    func reportsTitleCollapse(barBottom: CGFloat?, _ onChange: @escaping (Bool) -> Void) -> some View {
        onGeometryChange(for: Bool.self) { proxy in
            guard let barBottom else { return false }
            return proxy.frame(in: .global).midY <= barBottom
        } action: { isCollapsed in
            onChange(isCollapsed)
        }
    }

    /// Reads the bottom edge of the navigation bar in global coordinates: the
    /// top of a clear probe behind this view. The probe keeps to the safe
    /// area even where this view extends under the bar, so its top is the
    /// bar's bottom edge. Safe-area insets are not used: a view reports the
    /// band beyond its own frame, which counted the bar twice inside the safe
    /// area and gave 0 for a view that reaches the screen edge.
    func readsBarBottom(_ onChange: @escaping (CGFloat) -> Void) -> some View {
        background(alignment: .top) {
            Color.clear
                .onGeometryChange(for: CGFloat.self) { proxy in
                    proxy.frame(in: .global).minY.rounded()
                } action: { barBottom in
                    onChange(barBottom)
                }
        }
    }

    /// Fades `title` into the navigation bar once the header that shows it has
    /// scrolled away, and keeps the bar title empty while the header is on
    /// screen. The navigation title itself stays set for the back stack.
    func collapsingBarTitle(_ title: String, isVisible: Bool) -> some View {
        modifier(CollapsingBarTitle(title: title, isVisible: isVisible))
    }

    /// Gives the scroll view a hard top edge while the bar shows its collapsed
    /// title at accessibility text sizes, where large scrolled text ghosts
    /// through the soft edge effect. Otherwise the system default stays, so a
    /// hero under the clear bar is never covered by a hard band.
    func collapsedBarScrollEdge(isCollapsed: Bool) -> some View {
        modifier(CollapsedBarScrollEdge(isCollapsed: isCollapsed))
    }
}

extension View {
    /// An opaque band behind the navigation bar while the bar shows its
    /// collapsed title at accessibility text sizes, so large scrolled text
    /// cannot show through the bar. Apply it where this view's top is the
    /// bar's bottom edge (outside any `ignoresSafeArea`, like
    /// `readsBarBottom`): a zero-height view there whose background extends
    /// up under the bar. Fully transparent in every other state; only its
    /// opacity changes, so the screen keeps its identity and scroll position.
    func collapsedBarBackdrop(isCollapsed: Bool, canvas: Color) -> some View {
        modifier(CollapsedBarBackdrop(isCollapsed: isCollapsed, canvas: canvas))
    }
}

private struct CollapsedBarBackdrop: ViewModifier {
    let isCollapsed: Bool
    let canvas: Color
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize

    func body(content: Content) -> some View {
        content.overlay(alignment: .top) {
            Color.clear
                .frame(height: 0)
                .background(canvas, ignoresSafeAreaEdges: .top)
                .opacity(isCollapsed && dynamicTypeSize.isAccessibilitySize ? 1 : 0)
                .allowsHitTesting(false)
                .accessibilityHidden(true)
        }
    }
}

private struct CollapsedBarScrollEdge: ViewModifier {
    let isCollapsed: Bool
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize

    func body(content: Content) -> some View {
        content.scrollEdgeEffectStyle(
            isCollapsed && dynamicTypeSize.isAccessibilitySize ? ScrollEdgeEffectStyle.hard : nil,
            for: .top
        )
    }
}

private struct CollapsingBarTitle: ViewModifier {
    let title: String
    let isVisible: Bool
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    func body(content: Content) -> some View {
        content
            .toolbar {
                ToolbarItem(placement: .principal) {
                    Text(title)
                        .font(.headline)
                        .lineLimit(1)
                        .opacity(isVisible ? 1 : 0)
                        .animation(
                            reduceMotion ? nil : .easeInOut(duration: DesignTokens.Animation.quickFadeDuration),
                            value: isVisible
                        )
                        // The header title is the one VoiceOver reads while it is on screen.
                        .accessibilityHidden(!isVisible)
                }
                .sharedBackgroundVisibility(.hidden)
            }
            .toolbar(removing: isVisible ? nil : ToolbarDefaultItemKind.title)
    }
}

// MARK: - Playlist header

/// The header of both playlist screens: cover, name, description and one
/// summary line in the album header's format ("12 tracks · 48 min").
struct PlaylistHeader: View {
    let name: String
    let description: String?
    let isSmart: Bool
    let trackCount: Int
    let duration: TimeInterval
    let coverTrackIDs: [UUID]
    var barBottom: CGFloat?
    var onTitleCollapse: (Bool) -> Void = { _ in }
    @Environment(\.locale) private var locale
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.verticalSizeClass) private var verticalSizeClass
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize

    var body: some View {
        // A phone in landscape: a small cover beside the text, so the header
        // leaves room for Play and the tracks above the mini player.
        if verticalSizeClass == .compact && !dynamicTypeSize.isAccessibilitySize {
            compactHeader
        } else {
            regularHeader
        }
    }

    private var compactHeader: some View {
        HStack(alignment: .center, spacing: 16) {
            PlaylistCoverArtwork(trackIDs: coverTrackIDs, isSmart: isSmart, size: 72, cornerRadius: 12)

            VStack(alignment: .leading, spacing: 4) {
                Text(name)
                    .font(.title3)
                    .fontWeight(.semibold)
                    .lineLimit(2)
                    .reportsTitleCollapse(barBottom: barBottom, onTitleCollapse)

                if let description, !description.isEmpty {
                    Text(description)
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                        .lineLimit(2)
                }

                if isSmart {
                    Label("Smart Playlist", systemImage: "sparkles")
                        .font(.caption)
                        .foregroundStyle(.tint)
                }
                summaryText
                    .multilineTextAlignment(.leading)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
    }

    private var summaryText: some View {
        Text(verbatim: summaryParts.joined(separator: " · "))
            .font(.subheadline)
            .foregroundStyle(.secondary)
            .contentTransition(.numericText())
            .animation(reduceMotion ? nil : .snappy, value: trackCount)
            .accessibilityLabel(Text(verbatim: summaryParts.joined(separator: ", ")))
    }

    private var regularHeader: some View {
        VStack(spacing: 12) {
            PlaylistCoverArtwork(trackIDs: coverTrackIDs, isSmart: isSmart, size: 112, cornerRadius: 16)

            Text(name)
                .font(.title3)
                .fontWeight(.semibold)
                .multilineTextAlignment(.center)
                .reportsTitleCollapse(barBottom: barBottom, onTitleCollapse)

            if let description, !description.isEmpty {
                Text(description)
                    .font(.body)
                    .foregroundStyle(.secondary)
                    .multilineTextAlignment(.center)
            }

            VStack(spacing: 4) {
                if isSmart {
                    Label("Smart Playlist", systemImage: "sparkles")
                        .font(.caption)
                        .foregroundStyle(.tint)
                }
                summaryText
                    .multilineTextAlignment(.center)
            }
        }
    }

    private var summaryParts: [String] {
        var parts = [LocalizedFormatters.trackCount(trackCount, locale: locale)]
        if duration.isFinite, duration >= 1 {
            let units: Set<Duration.UnitsFormatStyle.Unit> = duration >= 60 ? [.hours, .minutes] : [.seconds]
            parts.append(Duration.seconds(duration).formatted(.units(allowed: units, width: .abbreviated)))
        }
        return parts
    }
}

/// A playlist's cover: a 2x2 mosaic of the first four distinct album covers,
/// the first cover alone when there are fewer, and the glyph tile when the
/// playlist has no tracks.
struct PlaylistCoverArtwork: View {
    let trackIDs: [UUID]
    let isSmart: Bool
    let size: CGFloat
    let cornerRadius: CGFloat
    private let gutter: CGFloat = 2

    init(trackIDs: [UUID], isSmart: Bool, size: CGFloat, cornerRadius: CGFloat) {
        self.trackIDs = trackIDs
        self.isSmart = isSmart
        self.size = size
        self.cornerRadius = cornerRadius
    }

    var body: some View {
        Group {
            if trackIDs.count >= 4 {
                let cell = (size - gutter) / 2
                VStack(spacing: gutter) {
                    HStack(spacing: gutter) {
                        cover(at: 0, length: cell)
                        cover(at: 1, length: cell)
                    }
                    HStack(spacing: gutter) {
                        cover(at: 2, length: cell)
                        cover(at: 3, length: cell)
                    }
                }
                .frame(width: size, height: size)
                .clipShape(.rect(cornerRadius: cornerRadius, style: .continuous))
            } else if let first = trackIDs.first {
                LazyArtworkView(trackId: first, size: size, cornerRadius: cornerRadius)
            } else if isSmart {
                RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
                    .fill(.tint.opacity(0.2))
                    .frame(width: size, height: size)
                    .overlay {
                        Image(systemName: "gearshape.fill")
                            .font(.system(size: size * 0.375, weight: .semibold))
                            .foregroundStyle(.tint)
                    }
            } else {
                PlaylistArtworkTile(size: size, cornerRadius: cornerRadius)
            }
        }
        .accessibilityHidden(true)
    }

    private func cover(at index: Int, length: CGFloat) -> some View {
        LazyArtworkView(trackId: trackIDs[index], size: length, cornerRadius: 0)
    }

    /// The first track of each of the first four distinct albums, in the order
    /// shown. An album is its title and its artist, so albums that share a
    /// title stay apart. A track without an album name counts as its own cover.
    static func coverTrackIDs<Item>(
        _ tracks: [Item],
        id: (Item) -> UUID,
        album: (Item) -> String,
        albumArtist: (Item) -> String
    ) -> [UUID] {
        func normalized(_ text: String) -> String {
            text.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        }
        var seenAlbums = Set<[String]>()
        var ids: [UUID] = []
        for track in tracks {
            let albumName = normalized(album(track))
            let key = albumName.isEmpty ? [id(track).uuidString] : [albumName, normalized(albumArtist(track))]
            guard seenAlbums.insert(key).inserted else { continue }
            ids.append(id(track))
            if ids.count == 4 { break }
        }
        return ids
    }
}
