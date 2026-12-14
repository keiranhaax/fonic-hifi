//
//  GenresSection.swift
//  Fonic HiFi
//
//  Horizontal scrolling genre pills section
//

import Combine
import OSLog
import SwiftUI

@MainActor
struct GenresSection: View {
    let genres: [String]
    let onGenreTap: (String) -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: DesignTokens.Spacing.medium) {
            HomeSectionHeader(title: "Browse by Genre")

            // Pills are content, so they sit on the Home card fill rather than
            // glass, and navigate, so their text is primary rather than accented.
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: DesignTokens.Spacing.medium) {
                    ForEach(genres, id: \.self) { genre in
                        Button {
                            onGenreTap(genre)
                        } label: {
                            Text(genre)
                                .font(.subheadline.weight(.semibold))
                                .foregroundStyle(.primary)
                                .padding(.horizontal, DesignTokens.Spacing.large)
                                .padding(.vertical, DesignTokens.Spacing.small)
                                .frame(minWidth: 44, minHeight: 44)
                                .background(.fill.tertiary, in: .capsule)
                                .contentShape(.capsule)
                        }
                        .buttonStyle(PlaybackPressStyle(pressedScale: 0.97))
                        .accessibilityHint("Shows tracks in this genre")
                    }
                }
                .padding(.horizontal, DesignTokens.Spacing.large)
            }
        }
    }
}

/// One genre's tracks, paged through the library repository like the
/// Library tab, so a large genre never loads as live models on the main actor.
@MainActor
struct GenreTracksView: View {
    let genre: String

    @Environment(\.dismiss) private var dismiss
    @Environment(\.libraryRepository) private var libraryRepository
    @Environment(\.dataManager) private var dataManager

    var body: some View {
        NavigationStack {
            Group {
                if let repository = libraryRepository ?? dataManager?.makeLibraryRepository() {
                    GenreTrackList(model: GenreTrackListModel(genre: genre, repository: repository))
                } else {
                    ContentUnavailableView(
                        "Genre Unavailable",
                        systemImage: "music.note.list",
                        description: Text("Your library isn't available right now.")
                    )
                }
            }
            .navigationTitle(genre)
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("Done") {
                        dismiss()
                    }
                }
            }
        }
        .sheetFeedback()
        .presentationDetents([.medium, .large])
        .presentationDragIndicator(.visible)
    }
}

@MainActor
private struct GenreTrackList: View {
    @StateObject private var model: GenreTrackListModel
    @EnvironmentObject private var audioEngine: AudioEngineFacade
    @Environment(\.dataManager) private var dataManager
    @Environment(\.artworkService) private var artworkService
    @Environment(\.locale) private var locale
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var detailTrack: TrackEntity?

    private let logger = Log.logger(.library)

    init(model: @autoclosure @escaping () -> GenreTrackListModel) {
        _model = StateObject(wrappedValue: model())
    }

    var body: some View {
        content
            // A newly loaded order fades in as a fresh list at the top.
            .animation(
                reduceMotion ? nil : .easeOut(duration: DesignTokens.Animation.quickFadeDuration),
                value: model.loadedSort
            )
            .hapticFeedback(.selection, trigger: model.loadedSort)
            // TrackRowView's shared menu presents Add to Playlist, Track Info
            // and removal through this host, inside the sheet.
            .trackActionsHost()
            .safeAreaBar(edge: .top) {
                header
            }
            .task {
                await model.reload()
            }
            // An import, removal or edit elsewhere refreshes the open sheet,
            // keeping every loaded page; bursts collapse into one reload.
            .onReceive(libraryRevisionPublisher) { _ in
                model.scheduleRefresh()
            }
            .sheet(item: $detailTrack) { track in
                TrackDetailView(track: track)
            }
            .alert(
                "Couldn't Sort Tracks",
                isPresented: Binding(
                    get: { model.sortChangeFailed },
                    set: { if !$0 { model.acknowledgeSortFailure() } }
                )
            ) {
                Button("OK", role: .cancel) {}
            } message: {
                Text("The list still shows the previous order. Try again.")
            }
    }

    @ViewBuilder
    private var content: some View {
        if model.tracks.isEmpty {
            switch model.phase {
            case .loading:
                ProgressView("Loading tracks…")
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            case .failed:
                ContentUnavailableView {
                    Label("Couldn't Load Tracks", systemImage: "exclamationmark.triangle")
                } description: {
                    Text("This genre couldn't be loaded. Try again.")
                } actions: {
                    Button("Try Again") {
                        Task { await model.reload() }
                    }
                    .buttonStyle(.borderedProminent)
                }
            case .loaded:
                ContentUnavailableView(
                    "No Tracks",
                    systemImage: "music.note",
                    description: Text("No tracks in your library have this genre.")
                )
            }
        } else {
            List {
                ForEach(Array(model.tracks.enumerated()), id: \.element.id) { index, track in
                    HStack(spacing: DesignTokens.Spacing.small) {
                        TrackRowView(track: track) { playFromRow(index) }

                        Button {
                            detailTrack = track
                        } label: {
                            Image(systemName: "info.circle")
                                .frame(width: 44, height: 44)
                        }
                        .buttonStyle(.plain)
                        .contentShape(.rect)
                        .accessibilityLabel("Track information for \(track.title)")
                    }
                    // A recovered refresh re-runs the check, so the rows on screen resume paging.
                    .task(id: model.refreshFailed) {
                        await model.loadMoreIfNeeded(currentIndex: index)
                    }
                }

                if model.isLoadingMore {
                    ProgressView("Loading more tracks…")
                        .frame(maxWidth: .infinity)
                } else if model.refreshFailed {
                    Button("Try Again") {
                        Task { await model.reload() }
                    }
                    .frame(minHeight: 44)
                } else if model.pageFailed {
                    Button("Load More Tracks") {
                        Task { await model.loadMoreIfNeeded(currentIndex: .max) }
                    }
                    .frame(minHeight: 44)
                }
            }
            .listStyle(.plain)
            // The rows of a new order replace the list, which starts at the
            // top again instead of keeping the old order's scroll offset.
            .id(model.loadedSort)
            .transition(.opacity)
        }
    }

    private var header: some View {
        VStack(spacing: DesignTokens.Spacing.small) {
            CollectionPlaybackButtons(
                isEmpty: model.tracks.isEmpty,
                play: { playGenre(shuffled: false) },
                shuffle: { playGenre(shuffled: true) }
            )

            HStack {
                Picker("Sort", selection: Binding(
                    get: { model.sort },
                    set: { option in Task { await model.reload(sort: option) } }
                )) {
                    ForEach(LibrarySortOption.options(for: .tracks), id: \.self) { option in
                        Text(GenreTrackListModel.sortTitle(option)).tag(option)
                    }
                }
                .pickerStyle(.menu)
                .font(.caption)

                Spacer()

                if let totalCount = model.totalCount {
                    Text(verbatim: LocalizedFormatters.trackCount(totalCount, locale: locale))
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .contentTransition(.numericText())
                        .animation(reduceMotion ? nil : .snappy, value: totalCount)
                }
            }
        }
        .padding(.horizontal, DesignTokens.Spacing.large)
        .padding(.vertical, DesignTokens.Spacing.small)
    }

    private var libraryRevisionPublisher: AnyPublisher<UInt64, Never> {
        guard let dataManager else { return Empty(completeImmediately: false).eraseToAnyPublisher() }
        return dataManager.$libraryRevision.dropFirst().eraseToAnyPublisher()
    }

    /// Play and Shuffle queue the whole genre, not only the loaded pages.
    private func playGenre(shuffled: Bool) {
        Task {
            do {
                let tracks = try await model.allTracks()
                // An automatic start skips files known to be unavailable; with
                // none available the pick falls back to the whole genre.
                let playable = tracks.indices.filter { tracks[$0].isAvailable }
                let candidates = playable.isEmpty ? Array(tracks.indices) : playable
                guard let startIndex = shuffled ? candidates.randomElement() : candidates.first else { return }
                let artwork = await artworkService?.artwork(for: tracks[startIndex].id)
                var collection = tracks.map { $0.asTrackRepresentation() }
                collection[startIndex] = tracks[startIndex].asTrackRepresentation(artwork: artwork)
                try await audioEngine.playCollection(collection, startIndex: startIndex, shuffled: shuffled)
            } catch is CancellationError {
                return
            } catch {
                logger.error("Genre playback failed: \(error.localizedDescription, privacy: .private)")
                audioEngine.reportPlaybackControlError(error)
            }
        }
    }

    /// A row plays the loaded list from that track, keeping the listener's
    /// shuffle choice.
    private func playFromRow(_ index: Int) {
        let visible = model.tracks
        guard visible.indices.contains(index) else { return }
        let shuffled = audioEngine.queueManager.shuffleMode.isActive
        Task {
            let artwork = await artworkService?.artwork(for: visible[index].id)
            guard let collection = TrackEntityCollectionPlayback.playableCollection(
                visible,
                startIndex: index,
                startArtwork: artwork
            ) else {
                logger.info("Unavailable track selection ignored")
                return
            }
            do {
                try await audioEngine.playCollection(collection, startIndex: index, shuffled: shuffled)
            } catch is CancellationError {
                return
            } catch {
                logger.error("Genre track playback failed: \(error.localizedDescription, privacy: .private)")
                audioEngine.reportPlaybackControlError(error)
            }
        }
    }
}

#Preview {
    GenresSection(
        genres: ["Rock", "Jazz", "Electronic", "Classical", "Hip-Hop"],
        onGenreTap: { _ in }
    )
}
