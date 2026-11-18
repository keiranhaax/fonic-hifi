//
//  PlaylistEditorView.swift
//  Fonic HiFi
//

import OSLog
import SwiftUI

/// A static playlist from the Library: play it, play from any track, and
/// remove, reorder, or add tracks in Edit mode.
struct PlaylistEditorView: View {
    @StateObject private var viewModel: PlaylistEditorViewModel
    @EnvironmentObject private var audioEngine: AudioEngineFacade
    @Environment(\.dataManager) private var dataManager
    @Environment(\.libraryPlaylistsDidChange) private var playlistsDidChange
    @Environment(\.dismiss) private var dismiss
    @State private var showingTrackPicker = false
    @State private var renaming: PlaylistManagementTarget?
    @State private var deleting: PlaylistManagementTarget?
    private let fallbackTitle: String

    private let logger = Log.logger(.library)

    init(playlist: PlaylistEntity, store: any PlaylistMutationStore) {
        _viewModel = StateObject(
            wrappedValue: PlaylistEditorViewModel(
                playlistID: playlist.id,
                store: store
            )
        )
        fallbackTitle = playlist.name
    }

    var body: some View {
        Group {
            if let playlist = viewModel.playlist {
                playlistContent(playlist)
            } else if viewModel.isLoading {
                ProgressView("Loading playlist…")
            } else {
                ContentUnavailableView(
                    "Playlist Unavailable",
                    systemImage: "music.note.list",
                    description: Text("The playlist could not be loaded.")
                )
            }
        }
        .navigationTitle(viewModel.playlist?.name ?? fallbackTitle)
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            if let playlist = viewModel.playlist, !playlist.isSmart {
                ToolbarItemGroup(placement: .primaryAction) {
                    if !playlist.tracks.isEmpty {
                        EditButton()
                    }

                    Button {
                        showingTrackPicker = true
                    } label: {
                        Label("Add Tracks", systemImage: "plus")
                    }
                    .disabled(viewModel.isSaving)

                    Menu {
                        PlaylistManagementMenuItems(
                            target: PlaylistManagementTarget(id: playlist.id, name: playlist.name),
                            isEnabled: dataManager?.mutationPolicy == .normal && !viewModel.isSaving,
                            renaming: $renaming,
                            deleting: $deleting
                        )
                    } label: {
                        Label("Playlist Options", systemImage: "ellipsis")
                    }
                    .accessibilityIdentifier("PlaylistOptionsMenu")
                }
            }
        }
        .playlistManagement(
            renaming: $renaming,
            deleting: $deleting,
            onRenamed: { _ in
                Task { await viewModel.reload() }
            },
            onDeleted: { _ in
                dismiss()
            }
        )
        .sheet(isPresented: $showingTrackPicker) {
            PlaylistTrackPickerView(
                tracks: viewModel.availableTracks,
                isLoading: viewModel.candidates == nil && viewModel.candidateLoadFailure == nil,
                loadFailure: viewModel.candidateLoadFailure,
                isSaving: viewModel.isSaving,
                failure: $viewModel.alert,
                onRetry: { await viewModel.loadCandidates() }
            ) { trackIDs in
                await viewModel.addTracks(trackIDs)
            }
            .task {
                await viewModel.loadCandidates()
            }
        }
        // The picker shows its own failures while it is up.
        .alert(
            "Unable to Update Playlist",
            isPresented: Binding(
                get: { viewModel.alert != nil && !showingTrackPicker },
                set: { if !$0 { viewModel.alert = nil } }
            ),
            presenting: viewModel.alert
        ) { _ in
            Button("OK", role: .cancel) {}
        } message: { alert in
            Text(alert.message)
        }
        .onChange(of: viewModel.savedChangeCount) {
            playlistsDidChange?()
        }
        .task {
            await viewModel.load()
        }
    }

    private func playlistContent(_ playlist: PlaylistMutationSnapshot) -> some View {
        List {
            Section {
                VStack(spacing: DesignTokens.Spacing.large) {
                    PlaylistEditorHeader(playlist: playlist)
                        .frame(maxWidth: .infinity)

                    if !playlist.isSmart {
                        CollectionPlaybackButtons(
                            isEmpty: playlist.tracks.isEmpty,
                            play: { play(playlist, startingAt: nil, shuffled: false) },
                            shuffle: { play(playlist, startingAt: nil, shuffled: true) },
                            playIdentifier: "PlayPlaylist",
                            shuffleIdentifier: "ShufflePlaylist"
                        )
                    }
                }
                .padding(.bottom, DesignTokens.Spacing.small)
                .listRowBackground(Color.clear)
            }

            if playlist.isSmart {
                ContentUnavailableView(
                    "Smart Playlist",
                    systemImage: "sparkles",
                    description: Text("Its tracks are managed automatically by playlist rules.")
                )
            } else if playlist.tracks.isEmpty {
                ContentUnavailableView(
                    "Empty Playlist",
                    systemImage: "music.note",
                    description: Text("Use Add Tracks to choose music from your library.")
                )
            } else {
                Section("Tracks") {
                    ForEach(playlist.tracks) { track in
                        PlaylistEditorTrackRow(
                            track: track,
                            isCurrent: audioEngine.currentTrack?.id == track.id,
                            isPlaying: audioEngine.isPlaying
                        ) {
                            play(playlist, startingAt: track.id, shuffled: false)
                        }
                    }
                    .onDelete { offsets in
                        Task {
                            await viewModel.removeTracks(at: offsets)
                        }
                    }
                    .onMove { offsets, destination in
                        Task {
                            await viewModel.moveTracks(
                                fromOffsets: offsets,
                                toOffset: destination
                            )
                        }
                    }
                }
            }
        }
        .listStyle(.insetGrouped)
        .overlay {
            if viewModel.isSaving {
                ProgressView()
                    .padding()
                    .glassSurface(cornerRadius: DesignTokens.CornerRadius.medium)
            }
        }
    }

    /// Plays the playlist in its saved order, from `trackID` when the listener
    /// tapped a row. Playback goes through the facade; the mini player takes
    /// over while the listener stays on this screen.
    private func play(_ playlist: PlaylistMutationSnapshot, startingAt trackID: UUID?, shuffled: Bool) {
        guard let dataManager else {
            audioEngine.reportPlaybackControlError(PlaylistPlaybackFailure.libraryUnavailable)
            return
        }
        do {
            let tracks = try dataManager.fetchTracks(by: playlist.tracks.map(\.id))
            PlaylistPlayback.start(
                tracks,
                request: PlaylistPlaybackRequest(startTrackID: trackID, shuffled: shuffled),
                audioEngine: audioEngine
            )
        } catch {
            logger.error("Playlist tracks could not be loaded for playback: \(error.localizedDescription, privacy: .private)")
            audioEngine.reportPlaybackControlError(error)
        }
    }
}

/// Starts playlist playback through the facade and reports failures there.
@MainActor
enum PlaylistPlayback {
    static func start(
        _ tracks: [Track],
        request: PlaylistPlaybackRequest,
        audioEngine: AudioEngineFacade
    ) {
        let startIndex: Int
        do {
            startIndex = try request.startIndex(in: tracks.map(\.id))
        } catch {
            audioEngine.reportPlaybackControlError(error)
            return
        }

        Task {
            do {
                try await audioEngine.playCollection(tracks, startIndex: startIndex, shuffled: request.shuffled)
            } catch is CancellationError {
                // A newer playback request owns the transport.
                return
            } catch {
                Log.logger(.library).error("Failed to play playlist: \(error.localizedDescription, privacy: .private)")
                audioEngine.reportPlaybackControlError(error)
            }
        }
    }
}

private struct PlaylistEditorHeader: View {
    let playlist: PlaylistMutationSnapshot
    @Environment(\.locale) private var locale

    var body: some View {
        VStack(spacing: 12) {
            Group {
                if playlist.isSmart {
                    RoundedRectangle(cornerRadius: 16)
                        .fill(Color.purple.opacity(0.25))
                        .frame(width: 112, height: 112)
                        .overlay {
                            Image(systemName: "gearshape.fill")
                                .font(.system(size: 42, weight: .semibold))
                                .foregroundStyle(Color.purple)
                        }
                } else {
                    PlaylistArtworkTile(size: 112, cornerRadius: 16)
                }
            }
            .accessibilityHidden(true)

            Text(playlist.name)
                .font(.title3)
                .fontWeight(.semibold)
                .multilineTextAlignment(.center)

            if let description = playlist.playlistDescription, !description.isEmpty {
                Text(description)
                    .font(.body)
                    .foregroundStyle(.secondary)
                    .multilineTextAlignment(.center)
            }

            Label {
                Text(verbatim: LocalizedFormatters.trackCount(playlist.tracks.count, locale: locale))
            } icon: {
                Image(systemName: "music.note")
            }
            .font(.caption)
            .foregroundStyle(.secondary)
        }
        .padding(.vertical)
    }
}

/// A playlist track that plays the playlist from here. In Edit mode taps are
/// ignored so rows can be deleted and reordered.
private struct PlaylistEditorTrackRow: View {
    let track: PlaylistTrackSnapshot
    let isCurrent: Bool
    let isPlaying: Bool
    let play: () -> Void

    @Environment(\.editMode) private var editMode
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    private var isEditing: Bool {
        editMode?.wrappedValue.isEditing == true
    }

    var body: some View {
        Button(action: play) {
            HStack(spacing: 12) {
                LazyArtworkView(trackId: track.id, size: 44, cornerRadius: 6)
                    .accessibilityHidden(true)

                VStack(alignment: .leading, spacing: 3) {
                    Text(track.title)
                        .font(.body)
                        .foregroundStyle(.primary)
                        .lineLimit(2)

                    Text(track.artist)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }

                Spacer(minLength: 8)

                if isCurrent {
                    Image(systemName: "waveform")
                        .symbolEffect(.variableColor.iterative, isActive: isPlaying && !reduceMotion)
                        .foregroundStyle(.tint)
                        .accessibilityHidden(true)
                }
            }
            .frame(minHeight: 44, alignment: .leading)
            .contentShape(Rectangle())
        }
        .allowsHitTesting(!isEditing)
        .accessibilityLabel("Play \(track.title) by \(track.artist)")
        .accessibilityValue(isCurrent ? (isPlaying ? "Playing" : "Paused") : "")
    }
}

/// Searchable, multi-select track picker. Nothing is saved until the explicit
/// Add confirmation, which adds every selected track in one change.
private struct PlaylistTrackPickerView: View {
    let tracks: [PlaylistTrackSnapshot]
    /// The library list is still loading; nothing is known to be missing yet.
    let isLoading: Bool
    /// Why the library list did not load.
    let loadFailure: String?
    let isSaving: Bool
    @Binding var failure: PlaylistEditorAlert?
    let onRetry: () async -> Void
    let onAdd: ([UUID]) async -> Bool

    @Environment(\.dismiss) private var dismiss
    @Environment(\.locale) private var locale
    @State private var searchText = ""
    @State private var selection = Set<UUID>()
    @State private var filterCache = DerivedValueCache<FilterKey, [PlaylistTrackSnapshot]>()

    private struct FilterKey: Equatable {
        let query: String
        let tracks: [PlaylistTrackSnapshot]
    }

    /// Filtered once per query or track change; selecting rows re-runs the
    /// body but not the library-wide filter.
    private var visibleTracks: [PlaylistTrackSnapshot] {
        filterCache.value(for: FilterKey(query: searchText, tracks: tracks)) {
            PlaylistTrackPickerPresentation.tracks(tracks, matching: searchText)
        }
    }

    var body: some View {
        let visibleTracks = visibleTracks
        return NavigationStack {
            Group {
                if let loadFailure {
                    ContentUnavailableView {
                        Label("Unable to Load Tracks", systemImage: "exclamationmark.triangle")
                    } description: {
                        Text(loadFailure)
                    } actions: {
                        Button("Try Again") {
                            Task { await onRetry() }
                        }
                        .buttonStyle(.borderedProminent)
                    }
                } else if isLoading {
                    ProgressView("Loading tracks…")
                } else if tracks.isEmpty {
                    ContentUnavailableView(
                        "No Tracks to Add",
                        systemImage: "checkmark.circle",
                        description: Text("Every library track is already in this playlist.")
                    )
                } else if visibleTracks.isEmpty {
                    ContentUnavailableView.search(text: searchText)
                } else {
                    List(visibleTracks, selection: $selection) { track in
                        PlaylistTrackPickerRow(track: track)
                    }
                    .environment(\.editMode, .constant(.active))
                }
            }
            .searchable(
                text: $searchText,
                placement: .navigationBarDrawer(displayMode: .always),
                prompt: Text("Search Tracks")
            )
            .navigationTitle("Add Tracks")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") {
                        dismiss()
                    }
                }

                ToolbarItem(placement: .confirmationAction) {
                    Button("Add (\(selection.count))", action: addSelection)
                        .disabled(selection.isEmpty || isSaving)
                        .accessibilityLabel(
                            Text("Add \(LocalizedFormatters.trackCount(selection.count, locale: locale))")
                        )
                        .accessibilityIdentifier("PlaylistTrackPickerAdd")
                }
            }
        }
        .interactiveDismissDisabled(isSaving)
        .alert(
            "Unable to Update Playlist",
            isPresented: Binding(
                get: { failure != nil },
                set: { if !$0 { failure = nil } }
            ),
            presenting: failure
        ) { _ in
            Button("OK", role: .cancel) {}
        } message: { failure in
            Text(failure.message)
        }
    }

    private func addSelection() {
        let trackIDs = PlaylistTrackPickerPresentation.orderedSelection(selection, in: tracks)
        guard !trackIDs.isEmpty else { return }
        Task {
            if await onAdd(trackIDs) {
                dismiss()
            }
        }
    }
}

private struct PlaylistTrackPickerRow: View {
    let track: PlaylistTrackSnapshot
    @Environment(\.locale) private var locale

    var body: some View {
        HStack(spacing: 12) {
            LazyArtworkView(trackId: track.id, size: 40, cornerRadius: 6)
                .accessibilityHidden(true)

            VStack(alignment: .leading, spacing: 2) {
                Text(track.title)
                    .font(.body)
                    .lineLimit(2)

                Text(verbatim: LocalizedFormatters.artistAlbum(
                    artist: track.artist,
                    album: track.album,
                    locale: locale
                ))
                .font(.caption)
                .foregroundStyle(.secondary)
                .lineLimit(1)
            }

            Spacer(minLength: 8)

            Text(Duration.seconds(max(0, track.duration.isFinite ? track.duration : 0)), format: .time(pattern: .minuteSecond))
                .font(.caption)
                .foregroundStyle(.secondary)
                .monospacedDigit()
        }
        .frame(minHeight: 44)
        .accessibilityElement(children: .combine)
    }
}
