import SwiftUI

/// Library keeps repository loading and delegates playback to its existing owner.
@MainActor
struct AlbumDetailView: View {
    let album: AlbumEntity
    @ObservedObject var viewModel: LibraryViewModel
    /// Plays the given tracks in order from the track with the given ID.
    let onPlayTracks: ([TrackEntity], UUID) -> Void
    let onPlayAlbum: ([TrackEntity], Bool) -> Void

    @Environment(\.locale) private var locale
    @Environment(\.artworkRevision) private var artworkRevision
    @Environment(\.dataManager) private var dataManager
    @State private var refreshedAlbum: AlbumEntity?
    @Environment(\.colorScheme) private var colorScheme
    @EnvironmentObject private var audioEngine: AudioEngineFacade
    @State private var loadState: LoadState = .loading
    @State private var retryGeneration = 0
    @State private var relatedAlbums: [AlbumEntity] = []
    @State private var relatedFailed = false
    @State private var relatedRetry = 0
    @State private var selectedAlbum: AlbumEntity?
    @State private var playlistRequest: AddToPlaylistRequest?
    @State private var libraryChanges = 0

    private enum LoadState {
        case loading
        case loaded([TrackEntity])
        case empty
        case failed(String)
    }

    private struct LoadTaskID: Hashable {
        let albumID: UUID
        let retryGeneration: Int
        let artworkRevision: UInt64
        let libraryChanges: Int
    }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 20) {
                AlbumHeroHeader(
                    albumID: album.id, title: album.title, artist: album.albumArtist,
                    summary: summary, notes: (refreshedAlbum ?? album).notes
                )
                VStack(alignment: .leading, spacing: 28) {
                    CollectionPlaybackButtons(
                        isEmpty: loadedTracks.isEmpty,
                        play: { onPlayAlbum(loadedTracks, false) },
                        shuffle: { onPlayAlbum(loadedTracks, true) }
                    )
                    trackContent
                    CollectionAlbumShelf(albums: relatedAlbums.map { CollectionAlbumInfo(album: $0, locale: locale) }) { id in
                        selectedAlbum = relatedAlbums.first { $0.id == id }
                    }
                    if relatedFailed {
                        Button("Retry related albums") { relatedRetry &+= 1 }.frame(minHeight: 44)
                    }
                    CollectionCredits(credits: CollectionCredit.grouped(
                        artist: album.albumArtist, producer: (refreshedAlbum ?? album).producer, composers: loadedTracks.compactMap(\.composer)
                    ))
                    if let label = (refreshedAlbum ?? album).label { Text(label).font(.footnote).foregroundStyle(.secondary) }
                }
                .padding(.horizontal, 16)
                .padding(.bottom, 32)
            }
        }
        .accessibilityIdentifier("AlbumDetailScroll")
        .background(colorScheme == .dark ? Color.black : Color(uiColor: .systemBackground))
        .ignoresSafeArea(.container, edges: .top)
        // The title stays set for back buttons and the bar's identity; the
        // hero header already shows it, so the bar does not repeat it.
        .navigationTitle(album.title)
        .navigationBarTitleDisplayMode(.inline)
        .toolbarBackground(.hidden, for: .navigationBar)
        .toolbar(removing: .title)
        .sheet(item: $playlistRequest) { request in
            AddToPlaylistSheet(trackIDs: request.trackIDs)
        }
        .task(id: LoadTaskID(
            albumID: album.id, retryGeneration: retryGeneration,
            artworkRevision: artworkRevision, libraryChanges: libraryChanges
        )) {
            await loadTracks()
        }
        .task(id: LoadTaskID(
            albumID: album.id, retryGeneration: relatedRetry,
            artworkRevision: artworkRevision, libraryChanges: libraryChanges
        )) {
            do {
                let albums = try await viewModel.albums(by: album.albumArtist)
                guard !Task.isCancelled else { return }
                relatedAlbums = albums.filter { $0.id != album.id }
                relatedFailed = false
            } catch is CancellationError {
                return
            } catch {
                guard !Task.isCancelled else { return }
                relatedFailed = true
            }
        }
        .countingLibraryChanges($libraryChanges)
        .navigationDestination(item: $selectedAlbum) { album in
            AlbumDetailView(album: album, viewModel: viewModel, onPlayTracks: onPlayTracks, onPlayAlbum: onPlayAlbum)
        }
    }

    private var loadedTracks: [TrackEntity] {
        if case let .loaded(tracks) = loadState { return tracks }
        return []
    }

    private var summary: String {
        let album = refreshedAlbum ?? album
        let duration = loadedTracks.isEmpty ? album.totalDuration : loadedTracks.reduce(0) { $0 + $1.duration }
        return [
            album.year.map(String.init), album.releaseType,
            LocalizedFormatters.trackCount(loadedTracks.isEmpty ? album.trackCount : loadedTracks.count, locale: locale),
            duration.map { Duration.seconds($0).formatted(.units(allowed: [.hours, .minutes], width: .abbreviated)) },
        ].compactMap { $0 }.joined(separator: " · ")
    }

    @ViewBuilder private var trackContent: some View {
        switch loadState {
        case .loading:
            ProgressView("Loading tracks…").frame(maxWidth: .infinity, minHeight: 120)
        case let .loaded(tracks):
            LazyVStack(spacing: 0) {
                ForEach(Array(tracks.enumerated()), id: \.element.id) { index, track in
                    CollectionTrackRow(
                        number: track.trackNumber ?? index + 1, title: track.title, duration: track.formattedDuration,
                        isCurrent: audioEngine.currentTrack?.id == track.id, isPlaying: audioEngine.isPlaying,
                        play: { onPlayTracks(tracks, track.id) }
                    ) {
                        Button("Play Next", systemImage: "text.line.first.and.arrowtriangle.forward") {
                            audioEngine.enqueueNext(track.asTrackRepresentation())
                        }
                        Button("Add to Queue", systemImage: "text.badge.plus") { audioEngine.enqueue([track.asTrackRepresentation()]) }
                        Button("Add to Playlist…", systemImage: "music.note.list") {
                            playlistRequest = AddToPlaylistRequest(trackIDs: [track.id])
                        }
                        .disabled(dataManager?.mutationPolicy != .normal)
                    }
                    if index < tracks.count - 1 { Divider().padding(.leading, 50) }
                }
            }
        case .empty:
            ContentUnavailableView("No Tracks", systemImage: "music.note", description: Text("This album does not contain any playable tracks."))
        case let .failed(message):
            ContentUnavailableView {
                Label("Unable to Load Tracks", systemImage: "exclamationmark.triangle")
            } description: {
                Text(message)
            } actions: {
                Button("Try Again") { retryGeneration &+= 1 }.buttonStyle(.borderedProminent)
            }
        }
    }

    /// A reload of tracks already on screen (new artwork or a library change)
    /// replaces them in place; only a first load or a retry after a failure
    /// shows the spinner. A failed reload keeps what is shown.
    private func loadTracks() async {
        let isReload = switch loadState {
        case .loaded, .empty: true
        case .loading, .failed: false
        }
        if !isReload {
            loadState = .loading
        }
        do {
            if isReload || artworkRevision > 0 {
                let updated = try await viewModel.albumDetails(id: album.id)
                try Task.checkCancellation()
                refreshedAlbum = updated
            }
            let tracks = try await viewModel.albumTracks(albumId: album.id)
            guard !Task.isCancelled else { return }
            loadState = tracks.isEmpty ? .empty : .loaded(tracks)
        } catch is CancellationError {
            return
        } catch {
            guard !Task.isCancelled else { return }
            guard !isReload else {
                Log.logger(.library).error("Album could not be refreshed: \(error.localizedDescription, privacy: .private)")
                return
            }
            loadState = .failed(error.localizedDescription)
        }
    }
}
