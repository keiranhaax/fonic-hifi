import SwiftUI

struct ArtistDetailContent<TracksContent: View>: View {
    let artistID: UUID
    let name: String
    let summary: String
    let biography: String?
    let albums: [CollectionAlbumInfo]
    let selectAlbum: (UUID) -> Void
    @ViewBuilder let tracks: () -> TracksContent
    @State private var showsTracks = false
    @ScaledMetric(relativeTo: .largeTitle) private var nameSize = 50
    @Environment(\.colorScheme) private var colorScheme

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
        .navigationTitle("Artist")
        .navigationBarTitleDisplayMode(.inline)
        .toolbarBackground(.hidden, for: .navigationBar)
        .toolbar { ToolbarItem(placement: .principal) { Color.clear.frame(width: 1, height: 1) } }
    }
}
