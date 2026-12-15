//
//  PlaylistEditorView.swift
//  Fonic HiFi
//

import Combine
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
    @Environment(\.editMode) private var editMode
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.verticalSizeClass) private var verticalSizeClass
    @State private var rowTaps = 0
    @State private var menuTracks: [UUID: Track] = [:]
    @State private var showingTrackPicker = false
    @State private var renaming: PlaylistManagementTarget?
    @State private var deleting: PlaylistManagementTarget?
    @State private var barBottom: CGFloat = 0
    @State private var isTitleCollapsed = false
    @State private var ownLibraryRevision: UInt64?
    private let fallbackTitle: String

    private let logger = Log.logger(.library)

    /// Recovery mode opens the store read-only; every save would fail there.
    private var canEdit: Bool {
        dataManager?.mutationPolicy == .normal
    }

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
        // The header shows the name; the bar takes it over once the header
        // title scrolls under it, and whenever there is no header.
        .collapsingBarTitle(
            viewModel.playlist?.name ?? fallbackTitle,
            isVisible: isTitleCollapsed || viewModel.playlist == nil
        )
        .toolbar {
            if let playlist = viewModel.playlist, !playlist.isSmart {
                // Plain bar actions match the neutral back button; Done, the
                // confirming state of Edit, keeps the app tint.
                ToolbarItemGroup(placement: .primaryAction) {
                    if !playlist.tracks.isEmpty {
                        EditButton()
                            .tint(editMode?.wrappedValue.isEditing == true ? nil : Color.primary)
                            .disabled(!canEdit)
                    }

                    Button {
                        showingTrackPicker = true
                    } label: {
                        Label("Add Tracks", systemImage: "plus")
                    }
                    .tint(Color.primary)
                    .disabled(viewModel.isSaving || !canEdit)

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
                    .tint(Color.primary)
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
        .playlistFailureFeedback(viewModel.alert)
        .onChange(of: viewModel.savedChangeCount) {
            playlistsDidChange?()
        }
        // A change made elsewhere (Now Playing, Search, a removal) reloads the
        // snapshot; a save returns the newest snapshot itself.
        .onReceive(libraryRevisionPublisher) { revision in
            guard revision != ownLibraryRevision, !viewModel.isSaving else { return }
            Task { await viewModel.reload() }
        }
        .onChange(of: viewModel.isPlaylistRemoved) { _, isRemoved in
            if isRemoved { dismiss() }
        }
        // Edit hides once the last track is removed, so editing ends with it;
        // tracks added later do not come back with delete controls showing.
        .onChange(of: viewModel.playlist?.tracks.isEmpty == true) { _, isEmpty in
            if isEmpty { editMode?.wrappedValue = .inactive }
        }
        .task {
            // Search and Home read playlist contents through the library
            // revision. The bump is this editor's own, so it skips the reload.
            viewModel.onSavedChange = { [dataManager] in
                guard let dataManager else { return }
                ownLibraryRevision = dataManager.libraryRevision &+ 1
                dataManager.invalidateLibrary()
            }
            await viewModel.load()
        }
    }

    private var libraryRevisionPublisher: AnyPublisher<UInt64, Never> {
        guard let dataManager else {
            return Empty().eraseToAnyPublisher()
        }
        // Later changes only: the first value would repeat the initial load.
        return dataManager.$libraryRevision.dropFirst().eraseToAnyPublisher()
    }

    private func playlistContent(_ playlist: PlaylistMutationSnapshot) -> some View {
        List {
            Section {
                VStack(spacing: DesignTokens.Spacing.large) {
                    header(for: playlist)
                        .padding(.vertical, verticalSizeClass == .compact ? 0 : DesignTokens.Spacing.large)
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
                            rowTaps += 1
                            play(playlist, startingAt: track.id, shuffled: audioEngine.queueManager.shuffleMode.isActive)
                        }
                        .contextMenu {
                            if editMode?.wrappedValue.isEditing != true,
                               let item = menuTracks[track.id] {
                                TrackActionsMenu(track: TrackActionTarget(item), allowsLibraryRemoval: false)
                            }
                        }
                    }
                    .onDelete(perform: canEdit ? { offsets in
                        Task {
                            await viewModel.removeTracks(at: offsets)
                        }
                    } : nil)
                    .onMove(perform: canEdit ? { offsets, destination in
                        Task {
                            await viewModel.moveTracks(
                                fromOffsets: offsets,
                                toOffset: destination
                            )
                        }
                    } : nil)
                }
            }
        }
        .listStyle(.insetGrouped)
        .task(id: playlist.tracks) {
            do {
                let tracks = try dataManager?.fetchTracks(by: playlist.tracks.map(\.id)) ?? []
                menuTracks = Dictionary(tracks.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
            } catch {
                menuTracks = [:]
                viewModel.alert = PlaylistEditorAlert(message: error.localizedDescription)
            }
        }
        // Added and removed rows move in and out; a reorder is left to the list.
        .animation(reduceMotion ? nil : .snappy, value: playlist.tracks.count)
        .hapticFeedback(.impact(weight: .light), trigger: rowTaps)
        .hapticFeedback(.selection, trigger: viewModel.savedMoveCount)
        .hapticFeedback(.success, trigger: viewModel.savedChangeCount - viewModel.savedMoveCount)
        .collapsedBarScrollEdge(isCollapsed: isTitleCollapsed)
        .readsBarBottom { barBottom = $0 }
        .collapsedBarBackdrop(isCollapsed: isTitleCollapsed, canvas: Color(uiColor: .systemGroupedBackground))
        .overlay {
            if viewModel.isSaving {
                ProgressView()
                    .padding()
                    .glassSurface(cornerRadius: DesignTokens.CornerRadius.medium)
            }
        }
    }

    private func header(for playlist: PlaylistMutationSnapshot) -> some View {
        let duration: TimeInterval = playlist.tracks.reduce(0) { $0 + $1.duration }
        let coverTrackIDs = PlaylistCoverArtwork.coverTrackIDs(
            playlist.tracks,
            id: { $0.id },
            album: { $0.album },
            albumArtist: { $0.artist }
        )
        return PlaylistHeader(
            name: playlist.name,
            description: playlist.playlistDescription,
            isSmart: playlist.isSmart,
            trackCount: playlist.tracks.count,
            duration: duration,
            coverTrackIDs: coverTrackIDs,
            barBottom: barBottom,
            onTitleCollapse: { isTitleCollapsed = $0 }
        )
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
            startIndex = try request.startIndex(
                in: tracks.map(\.id),
                unavailableIDs: Set(tracks.filter { !$0.isAvailable }.map(\.id))
            )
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

/// A playlist track that plays the playlist from here. In Edit mode taps are
/// ignored so rows can be deleted and reordered.
private struct PlaylistEditorTrackRow: View {
    let track: PlaylistTrackSnapshot
    let isCurrent: Bool
    let isPlaying: Bool
    let play: () -> Void

    @Environment(\.editMode) private var editMode
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.themePalette) private var theme

    private var isEditing: Bool {
        editMode?.wrappedValue.isEditing == true
    }

    var body: some View {
        Button(action: play) {
            HStack(spacing: 12) {
                LazyArtworkView(trackId: track.id, size: 44, cornerRadius: 6)
                    .accessibilityHidden(true)

                // The current track here: primary title, secondary artist, and
                // a small accent waveform leading the second line.
                VStack(alignment: .leading, spacing: 3) {
                    Text(track.title)
                        .font(.body)
                        .foregroundStyle(.primary)
                        .lineLimit(2)

                    HStack(spacing: 6) {
                        if isCurrent {
                            Image(systemName: "waveform")
                                .font(.caption)
                                .symbolEffect(.variableColor.iterative, isActive: isPlaying && !reduceMotion)
                                .foregroundStyle(.tint)
                                .accessibilityHidden(true)
                                .transition(.opacity)
                        }
                        Text(track.artist)
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                    }
                    .animation(
                        reduceMotion ? nil : .easeOut(duration: DesignTokens.Animation.quickFadeDuration),
                        value: isCurrent
                    )
                }

                Spacer(minLength: 8)
            }
            .frame(minHeight: 44, alignment: .leading)
            .contentShape(Rectangle())
        }
        // A custom style keeps the List from tinting the label with the accent.
        .buttonStyle(PlaybackPressStyle(pressedScale: 0.985))
        .allowsHitTesting(!isEditing)
        .listRowBackground(isCurrent ? currentRowBackground : nil)
        .accessibilityLabel("Play \(track.title) by \(track.artist)")
        .accessibilityValue(isCurrent ? (isPlaying ? "Playing" : "Paused") : "")
    }

    /// The current-row tint `TrackRowView` uses, over the grouped list's own row color.
    private var currentRowBackground: some View {
        ZStack {
            Color(uiColor: .secondarySystemGroupedBackground)
            theme.subtle
        }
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
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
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
                    List(selection: $selection) {
                        Section {
                            ForEach(visibleTracks) { track in
                                PlaylistTrackPickerRow(track: track)
                                    .tag(track.id)
                            }
                        } header: {
                            Text("Tracks are added in library order.")
                        }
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
                    Button("Cancel") { dismiss() }
                        .disabled(isSaving)
                }

                ToolbarItem(placement: .confirmationAction) {
                    Button("Add (\(selection.count))", action: addSelection)
                        .monospacedDigit()
                        .contentTransition(.numericText(value: Double(selection.count)))
                        .animation(reduceMotion ? nil : .snappy, value: selection.count)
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
