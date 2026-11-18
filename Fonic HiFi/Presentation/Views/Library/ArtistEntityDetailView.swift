import SwiftUI

/// An artist pushed onto the Library's navigation stack. Albums push onto the
/// same stack; playback goes through the Library's callbacks.
@MainActor
struct ArtistEntityDetailView: View {
    let artist: ArtistEntity
    @ObservedObject var viewModel: LibraryViewModel
    /// Plays the given tracks in order from the track with the given ID.
    let onPlayTracks: ([TrackEntity], UUID) -> Void
    let onPlayAlbum: ([TrackEntity], Bool) -> Void
    @Environment(\.locale) private var locale
    @Environment(\.artworkRevision) private var artworkRevision
    @Environment(\.dataManager) private var dataManager
    @State private var refreshedArtist: ArtistEntity?
    @EnvironmentObject private var audioEngine: AudioEngineFacade
    @State private var albums: [AlbumEntity] = []
    @State private var tracks: [TrackEntity] = []
    @State private var isLoading = true
    @State private var loadError: String?
    @State private var retryGeneration = 0
    @State private var selectedAlbum: AlbumEntity?
    @State private var playlistRequest: AddToPlaylistRequest?
    @State private var libraryChanges = 0

    var body: some View {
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
                    selectAlbum: { id in selectedAlbum = albums.first { $0.id == id } },
                    onPlay: tracks.isEmpty ? nil : { onPlayAlbum(tracks, false) },
                    onShuffle: tracks.isEmpty ? nil : { onPlayAlbum(tracks, true) }
                ) {
                    trackList
                }
            }
        }
        .navigationTitle("Artist")
        .navigationBarTitleDisplayMode(.inline)
        .navigationDestination(item: $selectedAlbum) { album in
            AlbumDetailView(album: album, viewModel: viewModel, onPlayTracks: onPlayTracks, onPlayAlbum: onPlayAlbum)
        }
        .sheet(item: $playlistRequest) { request in
            AddToPlaylistSheet(trackIDs: request.trackIDs)
        }
        .task(id: "\(retryGeneration):\(artworkRevision):\(libraryChanges)") { await load() }
        .countingLibraryChanges($libraryChanges)
    }

    private var trackList: some View {
        LazyVStack(spacing: 0) {
            if tracks.isEmpty { ContentUnavailableView("No Tracks", systemImage: "music.note") }
            ForEach(Array(tracks.enumerated()), id: \.element.id) { index, track in
                CollectionTrackRow(
                    number: index + 1, title: track.title, duration: track.formattedDuration,
                    isCurrent: audioEngine.currentTrack?.id == track.id, isPlaying: audioEngine.isPlaying,
                    play: { onPlayTracks(tracks, track.id) }
                ) {
                    Button("Play Next", systemImage: "text.line.first.and.arrowtriangle.forward") { audioEngine.enqueueNext(track.asTrackRepresentation()) }
                    Button("Add to Queue", systemImage: "text.badge.plus") { audioEngine.enqueue([track.asTrackRepresentation()]) }
                    Button("Add to Playlist…", systemImage: "music.note.list") {
                        playlistRequest = AddToPlaylistRequest(trackIDs: [track.id])
                    }
                    .disabled(dataManager?.mutationPolicy != .normal)
                }
                if index < tracks.count - 1 { Divider().padding(.leading, 50) }
            }
        }
    }

    /// A reload of an artist already on screen (new artwork or a library
    /// change) replaces its albums and tracks in place, keeping the scroll
    /// position and the Albums or All Tracks choice. Only a first load or a
    /// retry after a failure shows the spinner; a failed reload keeps what is shown.
    private func load() async {
        let isReload = !isLoading && loadError == nil
        if !isReload {
            isLoading = true
            loadError = nil
        }
        do {
            if isReload || artworkRevision > 0 {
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
            guard !isReload else {
                Log.logger(.library).error("Artist could not be refreshed: \(error.localizedDescription, privacy: .private)")
                return
            }
            loadError = error.localizedDescription
            isLoading = false
        }
    }
}
