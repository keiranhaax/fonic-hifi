import SwiftUI

struct ArtistDetailContent<TracksContent: View>: View {
    let artistID: UUID
    let name: String
    let summary: String
    let biography: String?
    let albums: [CollectionAlbumInfo]
    let selectAlbum: (UUID) -> Void
    /// Play and Shuffle appear only when the presenter supplies both actions.
    let onPlay: (() -> Void)?
    let onShuffle: (() -> Void)?
    let tracks: () -> TracksContent
    @State private var showsTracks = false
    @State private var barBottom: CGFloat = 0
    @State private var isTitleCollapsed = false
    @ScaledMetric(relativeTo: .largeTitle) private var nameSize = 50
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.verticalSizeClass) private var verticalSizeClass

    init(
        artistID: UUID,
        name: String,
        summary: String,
        biography: String?,
        albums: [CollectionAlbumInfo],
        selectAlbum: @escaping (UUID) -> Void,
        onPlay: (() -> Void)? = nil,
        onShuffle: (() -> Void)? = nil,
        @ViewBuilder tracks: @escaping () -> TracksContent
    ) {
        self.artistID = artistID
        self.name = name
        self.summary = summary
        self.biography = biography
        self.albums = albums
        self.selectAlbum = selectAlbum
        self.onPlay = onPlay
        self.onShuffle = onShuffle
        self.tracks = tracks
    }

    var body: some View {
        GeometryReader { geometry in
            ScrollView {
                VStack(alignment: .leading, spacing: 24) {
                    VStack(alignment: .leading, spacing: 0) {
                        CollectionArtwork(source: .artist(artistID))
                            .frame(height: heroHeight(in: geometry.size))
                        VStack(alignment: .leading, spacing: 4) {
                            Text(name)
                                .font(.system(size: nameSize, weight: .bold))
                                .fixedSize(horizontal: false, vertical: true)
                                .accessibilityAddTraits(.isHeader)
                                .reportsTitleCollapse(barBottom: barBottom) { isTitleCollapsed = $0 }
                            Text(summary).font(.subheadline).foregroundStyle(.secondary)
                        }
                        .padding(.horizontal, 20)
                        .padding(.top, -44)
                    }
                    VStack(alignment: .leading, spacing: 28) {
                        if let onPlay, let onShuffle {
                            CollectionPlaybackButtons(
                                isEmpty: false,
                                play: onPlay,
                                shuffle: onShuffle,
                                playIdentifier: "PlayArtist",
                                shuffleIdentifier: "ShuffleArtist"
                            )
                        }
                        Picker("View Mode", selection: $showsTracks) {
                            Text("Albums").tag(false)
                            Text("All Tracks").tag(true)
                        }
                        .pickerStyle(.segmented)
                        .hapticFeedback(.selection, trigger: showsTracks)
                        if showsTracks {
                            tracks()
                                .transition(.opacity)
                        } else if let latest = albums.first {
                            VStack(alignment: .leading, spacing: 10) {
                                CollectionSectionLabel(title: "Latest Release")
                                CollectionAlbumRow(album: latest) { selectAlbum(latest.id) }
                            }
                            .transition(.opacity)
                            if albums.count > 1 {
                                VStack(alignment: .leading, spacing: 10) {
                                    CollectionSectionLabel(title: "Albums")
                                    ForEach(albums.dropFirst()) { album in
                                        CollectionAlbumRow(album: album) { selectAlbum(album.id) }
                                    }
                                }
                                .transition(.opacity)
                            }
                        } else {
                            ContentUnavailableView("No Albums", systemImage: "square.stack")
                                .transition(.opacity)
                        }
                        if let biography, !biography.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                            VStack(alignment: .leading, spacing: 12) {
                                CollectionSectionLabel(title: "About")
                                Text(biography)
                                    .font(.subheadline)
                                    .foregroundStyle(.secondary)
                                    .textSelection(.enabled)
                            }
                        }
                    }
                    .padding(.horizontal, 16)
                    .padding(.bottom, 32)
                    // Albums and All Tracks fade into each other.
                    .animation(reduceMotion ? nil : .snappy, value: showsTracks)
                }
            }
            .accessibilityIdentifier("ArtistDetailScroll")
            .collapsedBarScrollEdge(isCollapsed: isTitleCollapsed)
            .background(CollectionCanvas.color(for: colorScheme))
            .ignoresSafeArea(.container, edges: .top)
            .readsBarBottom { barBottom = $0 }
            .collapsedBarBackdrop(isCollapsed: isTitleCollapsed, canvas: CollectionCanvas.color(for: colorScheme))
        }
        // The title stays set for the back button and the bar's identity. While
        // the hero shows the name, the bar is clear and empty; once the name
        // scrolls under the bar, the bar gets its background and the name.
        .navigationTitle("Artist")
        .navigationBarTitleDisplayMode(.inline)
        .toolbarBackground(isTitleCollapsed ? .automatic : .hidden, for: .navigationBar)
        .collapsingBarTitle(name, isVisible: isTitleCollapsed)
    }

    /// Portrait keeps the tall hero. A phone in landscape (compact height)
    /// caps it to half the visible height, so the name, Play and the Albums
    /// picker stay above the mini player.
    private func heroHeight(in size: CGSize) -> CGFloat {
        let portraitHeight = size.width * 1.08
        guard verticalSizeClass == .compact else { return portraitHeight }
        return min(portraitHeight, size.height * 0.5)
    }
}
