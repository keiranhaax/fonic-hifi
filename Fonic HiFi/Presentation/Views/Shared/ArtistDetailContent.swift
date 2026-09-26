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
    @ScaledMetric(relativeTo: .largeTitle) private var nameSize = 50
    @Environment(\.colorScheme) private var colorScheme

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
                            .frame(height: geometry.size.width * 1.08)
                        VStack(alignment: .leading, spacing: 4) {
                            Text(name)
                                .font(.system(size: nameSize, weight: .bold))
                                .fixedSize(horizontal: false, vertical: true)
                                .accessibilityAddTraits(.isHeader)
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
                        if showsTracks {
                            tracks()
                        } else if let latest = albums.first {
                            VStack(alignment: .leading, spacing: 10) {
                                CollectionSectionLabel(title: "Latest Release")
                                CollectionAlbumRow(album: latest) { selectAlbum(latest.id) }
                            }
                            if albums.count > 1 {
                                VStack(alignment: .leading, spacing: 10) {
                                    CollectionSectionLabel(title: "Albums")
                                    ForEach(albums.dropFirst()) { album in
                                        CollectionAlbumRow(album: album) { selectAlbum(album.id) }
                                    }
                                }
                            }
                        } else {
                            ContentUnavailableView("No Albums", systemImage: "square.stack")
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
                }
            }
            .accessibilityIdentifier("ArtistDetailScroll")
            .background(colorScheme == .dark ? Color.black : Color(uiColor: .systemBackground))
            .ignoresSafeArea(.container, edges: .top)
        }
        // The title stays set for the back button and the bar's identity; the
        // hero name already shows it, so the bar does not repeat it.
        .navigationTitle("Artist")
        .navigationBarTitleDisplayMode(.inline)
        .toolbarBackground(.hidden, for: .navigationBar)
        .toolbar(removing: .title)
    }
}
