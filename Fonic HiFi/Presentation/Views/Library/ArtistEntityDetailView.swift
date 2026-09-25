import SwiftUI

@MainActor
struct ArtistEntityDetailView: View {
    let artist: ArtistEntity
    @ObservedObject var viewModel: LibraryViewModel
    let onPlayTrack: (TrackEntity) -> Void
    let onPlayAlbum: ([TrackEntity], Bool) -> Void
    @Environment(\.dismiss) private var dismiss
    @Environment(\.locale) private var locale
    @Environment(\.artworkRevision) private var artworkRevision
    @State private var refreshedArtist: ArtistEntity?
    @EnvironmentObject private var audioEngine: AudioEngineFacade
    @State private var albums: [AlbumEntity] = []
    @State private var tracks: [TrackEntity] = []
    @State private var isLoading = true
    @State private var loadError: String?
    @State private var retryGeneration = 0
    @State private var selectedAlbum: AlbumEntity?

    var body: some View {
        NavigationStack {
            Group {
                if isLoading {
                    ProgressView("Loading artist…").frame(maxWidth: .infinity, maxHeight: .infinity)
                } else if let loadError {
                    ContentUnavailableView {
                        Label("Unable to Load Artist", systemImage: "exclamationmark.triangle")
                    } description: {
                        Text(loadError)
                    } actions: {
                        Button("Try Again") { retryGeneration &+= 1 }
                    }
                } else {
                    ArtistDetailContent(
                        artistID: artist.id, name: artist.name,
                        summary: "\(LocalizedFormatters.albumCount(albums.count, locale: locale)) · \(LocalizedFormatters.trackCount(tracks.count, locale: locale))",
                        biography: (refreshedArtist ?? artist).biography,
                        albums: albums.map { CollectionAlbumInfo(album: $0, locale: locale) },
                        selectAlbum: { id in selectedAlbum = albums.first { $0.id == id } }
                    ) {
                        trackList
                    }
                }
            }
            .navigationTitle("Artist")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar { ToolbarItem(placement: .topBarTrailing) { Button("Done") { dismiss() } } }
            .navigationDestination(item: $selectedAlbum) { album in
                AlbumDetailView(album: album, viewModel: viewModel, onPlayTrack: onPlayTrack, onPlayAlbum: onPlayAlbum)
            }
            .task(id: "\(retryGeneration):\(artworkRevision)") { await load() }
        }
        .presentationDragIndicator(.visible)
    }

    private var trackList: some View {
        LazyVStack(spacing: 0) {
            if tracks.isEmpty { ContentUnavailableView("No Tracks", systemImage: "music.note") }
            ForEach(Array(tracks.enumerated()), id: \.element.id) { index, track in
                CollectionTrackRow(
                    number: index + 1, title: track.title, duration: track.formattedDuration,
                    isCurrent: audioEngine.currentTrack?.id == track.id, isPlaying: audioEngine.isPlaying,
                    play: { onPlayTrack(track) }
                ) {
                    Button("Play Next", systemImage: "text.line.first.and.arrowtriangle.forward") { audioEngine.enqueueNext(track.asTrackRepresentation()) }
                    Button("Add to Queue", systemImage: "text.badge.plus") { audioEngine.enqueue([track.asTrackRepresentation()]) }
                }
                if index < tracks.count - 1 { Divider().padding(.leading, 50) }
            }
        }
    }

    private func load() async {
        isLoading = true
        loadError = nil
        do {
            if artworkRevision > 0 {
                let updated = try await viewModel.artistDetails(id: artist.id)
                try Task.checkCancellation()
                refreshedArtist = updated
            }
            async let fetchedAlbums = viewModel.albums(by: artist.name)
            async let fetchedTracks = viewModel.tracks(by: artist.name)
            let result = try await (fetchedAlbums, fetchedTracks)
            guard !Task.isCancelled else { return }
            albums = result.0
            tracks = result.1
            isLoading = false
        } catch is CancellationError {
            return
        } catch {
            guard !Task.isCancelled else { return }
            loadError = error.localizedDescription
            isLoading = false
        }
    }
}
