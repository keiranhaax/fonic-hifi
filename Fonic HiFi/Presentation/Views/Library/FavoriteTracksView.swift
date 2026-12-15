import SwiftUI

/// The listener's favorite tracks, pushed from the Library. Rows play the
/// whole list from the tapped track and carry the shared track menu, so a
/// track removed from Favorites leaves the list when it refreshes.
@MainActor
struct FavoriteTracksView: View {
    @StateObject private var model: FavoriteTracksModel
    @EnvironmentObject private var audioEngine: AudioEngineFacade
    @Environment(\.artworkService) private var artworkService
    @Environment(\.trackActionsPresenter) private var presenter
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var libraryChanges = 0
    /// Counts row taps, so each one ticks at once while the list is fetched.
    @State private var trackPlayTaps = 0

    init(dataManager: DataManager) {
        _model = StateObject(wrappedValue: FavoriteTracksModel { page, pageSize in
            try await dataManager.getFavoriteTracks(page: page, pageSize: pageSize, sort: .recentlyAdded)
        })
    }

    var body: some View {
        List {
            // Play and Shuffle belong to a list with tracks; the loading and
            // empty states stand alone.
            if !model.tracks.isEmpty {
                Section {
                    CollectionPlaybackButtons(
                        isEmpty: model.tracks.isEmpty,
                        play: { play(startingAt: nil, shuffled: false) },
                        shuffle: { play(startingAt: nil, shuffled: true) },
                        playIdentifier: "PlayFavorites",
                        shuffleIdentifier: "ShuffleFavorites"
                    )
                    .listRowBackground(Color.clear)
                    .listRowSeparator(.hidden)
                }
            }

            ForEach(Array(model.tracks.enumerated()), id: \.element.id) { index, track in
                TrackEntityRow(
                    track: track,
                    playback: TrackRowPlaybackState(
                        isCurrent: audioEngine.currentTrack?.id == track.id,
                        isPlaying: audioEngine.isPlaying
                    ),
                    onPlay: {
                        trackPlayTaps += 1
                        play(startingAt: track.id, shuffled: audioEngine.queueManager.shuffleMode.isActive)
                    },
                    onInfo: { presenter?.showInfo(TrackDetailPresentation(track: track)) },
                    showsAvailability: true
                )
                .contextMenu {
                    TrackActionsMenu(track: TrackActionTarget(track))
                }
                .onAppear {
                    Task { await model.loadNextPageIfNeeded(currentIndex: index) }
                }
            }

            // A failed refresh or next page under rows that are still shown.
            if !model.tracks.isEmpty, let failure = model.failure {
                LoadMoreFailureRow(message: failure) {
                    Task { await model.retry() }
                }
            }
        }
        .listStyle(.plain)
        // A track that leaves Favorites slides out instead of vanishing.
        .animation(reduceMotion ? nil : .snappy, value: model.tracks.map(\.id))
        .hapticFeedback(.impact(weight: .light), trigger: trackPlayTaps)
        .overlay {
            if !model.hasLoaded {
                ProgressView("Loading favorites…")
            } else if model.tracks.isEmpty {
                if let failure = model.failure {
                    ContentUnavailableView {
                        Label("Unable to Load Favorites", systemImage: "exclamationmark.triangle")
                    } description: {
                        Text(failure)
                    } actions: {
                        Button("Try Again") { Task { await model.refresh() } }
                    }
                } else {
                    ContentUnavailableView(
                        "No Favorites",
                        systemImage: "heart",
                        description: Text("Choose Add to Favorites in a track's menu to collect it here.")
                    )
                }
            }
        }
        .navigationTitle("Favorites")
        .navigationBarTitleDisplayMode(.inline)
        // Every library change, including a favorite set from any menu,
        // refreshes the list in place.
        .countingLibraryChanges($libraryChanges)
        .task(id: libraryChanges) {
            await model.refresh()
        }
    }

    private func play(startingAt trackID: UUID?, shuffled: Bool) {
        Task {
            let tracks: [TrackEntity]
            do {
                tracks = try await model.allForPlayback()
            } catch is CancellationError {
                return
            } catch {
                audioEngine.reportPlaybackControlError(error)
                return
            }
            LibraryCollectionPlayback.play(
                tracks,
                request: PlaylistPlaybackRequest(startTrackID: trackID, shuffled: shuffled),
                audioEngine: audioEngine,
                artworkService: artworkService
            )
        }
    }
}

/// The Favorites entry at the top of the Library's playlists.
struct FavoritesEntryRow: View {
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize

    var body: some View {
        HStack(spacing: 12) {
            RoundedRectangle(cornerRadius: DesignTokens.CornerRadius.small, style: .continuous)
                .fill(.pink.opacity(0.2))
                .frame(width: 48, height: 48)
                .overlay {
                    Image(systemName: "heart.fill")
                        .font(.system(size: 24))
                        .foregroundStyle(.pink)
                }
                .accessibilityHidden(true)
            Text("Favorites")
                .font(.body)
            Spacer()
            Image(systemName: "chevron.forward")
                .font(.footnote.weight(.semibold))
                .foregroundStyle(.tertiary)
                .accessibilityHidden(true)
        }
        // Matches the playlist rows below it; only accessibility sizes add room.
        .padding(.vertical, dynamicTypeSize.isAccessibilitySize ? 6 : 0)
        .contentShape(.rect)
    }
}
