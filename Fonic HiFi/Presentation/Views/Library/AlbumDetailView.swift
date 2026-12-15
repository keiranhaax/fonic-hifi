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
    @Environment(\.dismiss) private var dismiss
    @State private var refreshedAlbum: AlbumEntity?
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @EnvironmentObject private var audioEngine: AudioEngineFacade
    @State private var loadState: LoadState = .loading
    @State private var retryGeneration = 0
    @State private var relatedAlbums: [AlbumEntity] = []
    @State private var relatedFailed = false
    @State private var relatedRetry = 0
    @State private var selectedAlbum: RelatedAlbumSelection<AlbumEntity>?
    @State private var libraryChanges = 0
    @State private var barBottom: CGFloat = 0
    @State private var isTitleCollapsed = false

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
                    summary: summary, notes: (refreshedAlbum ?? album).notes,
                    barBottom: barBottom, onTitleCollapse: { isTitleCollapsed = $0 }
                )
                VStack(alignment: .leading, spacing: 28) {
                    CollectionPlaybackButtons(
                        isEmpty: loadedTracks.isEmpty,
                        play: { onPlayAlbum(loadedTracks, false) },
                        shuffle: { onPlayAlbum(loadedTracks, true) }
                    )
                    trackContent
                    CollectionAlbumShelf(albums: relatedAlbums.map { CollectionAlbumInfo(album: $0, locale: locale) }) { id, namespace in
                        if let related = relatedAlbums.first(where: { $0.id == id }) {
                            selectedAlbum = RelatedAlbumSelection(album: related, namespace: namespace)
                        }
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
        .collapsedBarScrollEdge(isCollapsed: isTitleCollapsed)
        .background(CollectionCanvas.color(for: colorScheme))
        .ignoresSafeArea(.container, edges: .top)
        .readsBarBottom { barBottom = $0 }
        .collapsedBarBackdrop(isCollapsed: isTitleCollapsed, canvas: CollectionCanvas.color(for: colorScheme))
        // The title stays set for back buttons and the bar's identity. While
        // the hero shows it, the bar is clear and empty; once the hero title
        // scrolls under the bar, the bar gets its background and the title.
        .navigationTitle(album.title)
        .navigationBarTitleDisplayMode(.inline)
        .toolbarBackground(isTitleCollapsed ? .automatic : .hidden, for: .navigationBar)
        .collapsingBarTitle(album.title, isVisible: isTitleCollapsed)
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
        .navigationDestination(item: $selectedAlbum) { selection in
            AlbumDetailView(album: selection.album, viewModel: viewModel, onPlayTracks: onPlayTracks, onPlayAlbum: onPlayAlbum)
                .navigationTransition(.zoom(sourceID: selection.album.id, in: selection.namespace))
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
            // The spinner sits where it always did and holds about the height
            // the rows will take, so the shelf and credits below do not jump.
            ProgressView("Loading tracks…")
                .padding(.top, 40)
                .frame(maxWidth: .infinity, minHeight: max(120, CGFloat(album.trackCount) * 48), alignment: .top)
                .transition(.opacity)
        case let .loaded(tracks):
            LazyVStack(spacing: 0) {
                ForEach(Array(tracks.enumerated()), id: \.element.id) { index, track in
                    CollectionTrackRow(
                        number: track.trackNumber ?? index + 1, title: track.title, duration: track.formattedDuration,
                        isCurrent: audioEngine.currentTrack?.id == track.id, isPlaying: audioEngine.isPlaying,
                        play: { onPlayTracks(tracks, track.id) }
                    ) {
                        TrackActionsMenu(track: TrackActionTarget(track))
                    }
                    if index < tracks.count - 1 { CollectionTrackDivider() }
                }
            }
            .transition(.opacity)
        case .empty:
            ContentUnavailableView("No Tracks", systemImage: "music.note", description: Text("This album does not contain any playable tracks."))
                .transition(.opacity)
        case let .failed(message):
            ContentUnavailableView {
                Label("Unable to Load Tracks", systemImage: "exclamationmark.triangle")
            } description: {
                Text(message)
            } actions: {
                Button("Try Again") { retryGeneration &+= 1 }.buttonStyle(.borderedProminent)
            }
            .transition(.opacity)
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
                // The library prunes an album whose last track was removed;
                // its page closes rather than showing a stale album.
                if updated == nil, isReload {
                    dismiss()
                    return
                }
                refreshedAlbum = updated
            }
            let tracks = try await viewModel.albumTracks(albumId: album.id)
            guard !Task.isCancelled else { return }
            let loaded: LoadState = tracks.isEmpty ? .empty : .loaded(tracks)
            if isReload {
                loadState = loaded
            } else {
                // The first rows fade in over the spinner; a reload swaps in place.
                withAnimation(reduceMotion ? nil : .smooth(duration: DesignTokens.Animation.quickFadeDuration)) {
                    loadState = loaded
                }
            }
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
