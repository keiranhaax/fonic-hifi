//
//  PlaylistListView.swift
//  Fonic HiFi
//
//  Created by Claude on 5/28/25.
//

import Combine
import SwiftData
import SwiftUI

/// Playlist detail view
struct PlaylistDetailView: View {
    let playlist: Playlist
    let showsDismissButton: Bool

    @Environment(\.dismiss) private var dismiss
    @Environment(\.dataManager) private var dataManager
    @Environment(\.locale) private var locale
    @EnvironmentObject private var audioEngine: AudioEngineFacade
    @State private var smartTracks: [Track] = []
    @State private var isLoadingSmartPlaylist: Bool
    @State private var smartPlaylistError: String?
    @State private var observedLibraryRevision: UInt64 = 0
    @State private var reloadToken = UUID()
    @State private var orderCache = DerivedValueCache<OrderKey, [Track]>()

    /// What the shown order of a static playlist depends on. The view
    /// observes the facade, so without this the playlist was rebuilt and
    /// re-sorted (and a random order reshuffled) on every playback event.
    private struct OrderKey: Equatable {
        let trackIds: [UUID]
        let sortOrder: PlaylistSortOrder
        let libraryRevision: UInt64
        let members: [UUID]
        let values: [TrackSortValue]
    }

    init(playlist: Playlist, showsDismissButton: Bool = false) {
        self.playlist = playlist
        self.showsDismissButton = showsDismissButton
        _isLoadingSmartPlaylist = State(initialValue: playlist.isSmart)
        _smartPlaylistError = State(initialValue: nil)
    }

    private var playlistTracks: [Track] {
        if playlist.isSmart {
            return smartTracks
        } else {
            guard !playlist.trackIds.isEmpty else { return [] }
            let members = playlist.tracks
            let key = OrderKey(
                trackIds: playlist.trackIds,
                sortOrder: playlist.sortOrder,
                libraryRevision: observedLibraryRevision,
                members: members.map(\.id),
                values: members.compactMap { Self.sortValue(of: $0, by: playlist.sortOrder) }
            )
            return orderCache.value(for: key) {
                let lookup = Dictionary(members.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
                let ordered = playlist.trackIds.compactMap { lookup[$0] }
                return sortTracks(ordered, preserveManualOrder: true)
            }
        }
    }

    private static func sortValue(of track: Track, by order: PlaylistSortOrder) -> TrackSortValue? {
        switch order {
        case .manual, .random: nil
        case .dateAdded: .date(track.dateAdded)
        case .dateModified: .date(track.dateModified)
        case .title: .text(track.title)
        case .artist: .text(track.artist)
        case .album: .text(track.album)
        case .duration: .number(track.duration)
        case .playCount: .number(Double(track.playCount))
        case .rating: .number(Double(track.rating ?? 0))
        case .sampleRate: .number(track.sampleRate)
        }
    }

    private var smartPlaylistLoadKey: SmartPlaylistLoadKey {
        SmartPlaylistLoadKey(
            playlistID: playlist.id,
            dateModified: playlist.dateModified,
            libraryRevision: observedLibraryRevision,
            reloadToken: reloadToken
        )
    }

    var body: some View {
        let tracks = playlistTracks
        let durationText = formattedDuration(for: tracks)

        return List {
            Section {
                VStack(spacing: DesignTokens.Spacing.large) {
                    headerContent(trackCount: tracks.count, duration: durationText)
                        .frame(maxWidth: .infinity)

                    CollectionPlaybackButtons(
                        isEmpty: tracks.isEmpty,
                        play: { play(tracks, startingAt: nil, shuffled: false) },
                        shuffle: { play(tracks, startingAt: nil, shuffled: true) },
                        playIdentifier: "PlayPlaylist",
                        shuffleIdentifier: "ShufflePlaylist"
                    )
                    .padding(.horizontal)
                }
                .padding(.vertical)
            }
            .listRowBackground(Color.clear)
            .listRowInsets(EdgeInsets())

            if playlist.isSmart, isLoadingSmartPlaylist {
                Section {
                    ProgressView("Loading Smart Playlist…")
                        .frame(maxWidth: .infinity, alignment: .center)
                        .padding(.vertical, 32)
                }
            } else if let smartPlaylistError {
                Section {
                    ContentUnavailableView {
                        Label("Unable to Load Playlist", systemImage: "exclamationmark.triangle")
                    } description: {
                        Text(smartPlaylistError)
                    } actions: {
                        Button("Try Again") {
                            reloadToken = UUID()
                        }
                    }
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 24)
                }
            } else if tracks.isEmpty {
                Section {
                    emptyState
                        .frame(maxWidth: .infinity, alignment: .center)
                        .padding(.vertical, 32)
                }
            } else {
                Section {
                    ForEach(tracks) { track in
                        TrackRowView(track: track) {
                            play(tracks, startingAt: track.id, shuffled: false)
                        }
                        .listRowInsets(EdgeInsets(top: 8, leading: 16, bottom: 8, trailing: 16))
                    }
                }
            }
        }
        .listStyle(.insetGrouped)
        .navigationTitle(playlist.name)
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            if showsDismissButton {
                ToolbarItem(placement: .confirmationAction) {
                    Button("Done") {
                        dismiss()
                    }
                }
            }
        }
        .addToPlaylistSheetHost()
        .task(id: smartPlaylistLoadKey) {
            await loadSmartPlaylistTracks()
        }
        .onReceive(libraryRevisionPublisher) { revision in
            observedLibraryRevision = revision
        }
    }

    private var libraryRevisionPublisher: AnyPublisher<UInt64, Never> {
        guard let dataManager else {
            return Just(0).eraseToAnyPublisher()
        }
        return dataManager.$libraryRevision.eraseToAnyPublisher()
    }

    /// Plays the playlist in its shown order, from the chosen track when there
    /// is one, and stays on this screen while the mini player takes over.
    private func play(_ tracks: [Track], startingAt trackID: UUID?, shuffled: Bool) {
        PlaylistPlayback.start(
            tracks,
            request: PlaylistPlaybackRequest(startTrackID: trackID, shuffled: shuffled),
            audioEngine: audioEngine
        )
    }

    private func loadSmartPlaylistTracks() async {
        guard playlist.isSmart else { return }
        guard let dataManager else {
            smartTracks = []
            isLoadingSmartPlaylist = false
            smartPlaylistError = String(localized: "The music library is unavailable.")
            return
        }

        isLoadingSmartPlaylist = true
        smartPlaylistError = nil
        do {
            let ids = try await dataManager.trackDataActor.smartPlaylistTrackIDs(playlistID: playlist.id)
            try Task.checkCancellation()
            smartTracks = try dataManager.fetchTracks(by: ids)
            isLoadingSmartPlaylist = false
        } catch is CancellationError {
            return
        } catch {
            smartTracks = []
            isLoadingSmartPlaylist = false
            smartPlaylistError = error.localizedDescription
        }
    }

    private func headerContent(trackCount: Int, duration: String?) -> some View {
        VStack(spacing: 12) {
            RoundedRectangle(cornerRadius: 12)
                .fill(playlist.isSmart ? Color.purple.opacity(0.25) : Color.accentColor.opacity(0.25))
                .frame(width: 96, height: 96)
                .overlay(
                    Image(systemName: playlist.isSmart ? "gearshape.fill" : "music.note.list")
                        .font(.system(size: 36, weight: .semibold))
                        .foregroundStyle(playlist.isSmart ? Color.purple : Color.accentColor),
                )
                .accessibilityHidden(true)

            Text(playlist.name)
                .font(.title3)
                .fontWeight(.semibold)

            if let description = playlist.playlistDescription, !description.isEmpty {
                Text(description)
                    .font(.body)
                    .foregroundStyle(.secondary)
                    .multilineTextAlignment(.center)
                    .padding(.horizontal)
            }

            HStack(spacing: 12) {
                if playlist.isSmart {
                    Label("Smart Playlist", systemImage: "sparkles")
                        .font(.caption)
                        .foregroundStyle(Color.purple)
                }

                Label {
                    Text(verbatim: LocalizedFormatters.trackCount(trackCount, locale: locale))
                } icon: {
                    Image(systemName: "music.note")
                }
                .font(.caption)
                .foregroundStyle(.secondary)

                if let duration {
                    Label(duration, systemImage: "clock")
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                }
            }
        }
    }

    private func formattedDuration(for tracks: [Track]) -> String? {
        let totalDuration = tracks.reduce(0) { $0 + $1.duration }
        guard totalDuration > 0 else { return nil }
        let formatter = DateComponentsFormatter()
        formatter.allowedUnits = totalDuration >= 3600 ? [.hour, .minute] : [.minute, .second]
        formatter.unitsStyle = .abbreviated
        return formatter.string(from: totalDuration)
    }

    private var emptyState: some View {
        VStack(spacing: 12) {
            Image(systemName: playlist.isSmart ? "sparkles" : "music.note")
                .font(.system(size: 40))
                .foregroundStyle(.secondary)

            Text(playlist.isSmart ? "No matching tracks yet" : "Empty playlist")
                .font(.body)
                .foregroundStyle(.secondary)

            if playlist.isSmart {
                Text("Adjust your rules or add more music to see results.")
                    .font(.caption)
                    .foregroundStyle(.tertiary)
            } else {
                Text("Add tracks from the library to populate this playlist.")
                    .font(.caption)
                    .foregroundStyle(.tertiary)
            }
        }
        .multilineTextAlignment(.center)
        .padding(.horizontal)
    }

    private func sortTracks(_ tracks: [Track], preserveManualOrder: Bool) -> [Track] {
        switch playlist.sortOrder {
        case .manual:
            preserveManualOrder ? tracks : tracks
        case .dateAdded:
            tracks.sorted { $0.dateAdded > $1.dateAdded }
        case .dateModified:
            tracks.sorted { $0.dateModified > $1.dateModified }
        case .title:
            tracks.sorted { $0.title.localizedCaseInsensitiveCompare($1.title) == .orderedAscending }
        case .artist:
            tracks.sorted { $0.artist.localizedCaseInsensitiveCompare($1.artist) == .orderedAscending }
        case .album:
            tracks.sorted { $0.album.localizedCaseInsensitiveCompare($1.album) == .orderedAscending }
        case .duration:
            tracks.sorted { $0.duration > $1.duration }
        case .playCount:
            tracks.sorted { $0.playCount > $1.playCount }
        case .rating:
            tracks.sorted { ($0.rating ?? 0) > ($1.rating ?? 0) }
        case .sampleRate:
            tracks.sorted { $0.sampleRate > $1.sampleRate }
        case .random:
            tracks.shuffled()
        }
    }

}

private struct SmartPlaylistLoadKey: Hashable {
    let playlistID: UUID
    let dateModified: Date
    let libraryRevision: UInt64
    let reloadToken: UUID
}

/// Creates a static playlist. Smart playlists need a rule editor, so this
/// view does not offer them.
struct CreatePlaylistView: View {
    @Environment(\.dismiss) private var dismiss
    @Environment(\.dataManager) private var dataManager

    @State private var playlistName = ""
    @State private var playlistDescription = ""
    @State private var isSaving = false
    @State private var alert: PlaylistEditorAlert?

    let onCreated: (PlaylistMutationSnapshot) -> Void

    init(onCreated: @escaping (PlaylistMutationSnapshot) -> Void = { _ in }) {
        self.onCreated = onCreated
    }

    private var canCreate: Bool {
        !playlistName.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty && !isSaving
    }

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    TextField("Playlist Name", text: $playlistName)
                    TextField("Description (optional)", text: $playlistDescription, axis: .vertical)
                        .lineLimit(3 ... 6)
                }
            }
            .navigationTitle("New Playlist")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") {
                        dismiss()
                    }
                }

                ToolbarItem(placement: .confirmationAction) {
                    Button("Create") {
                        Task {
                            await createPlaylist()
                        }
                    }
                    .disabled(!canCreate)
                }
            }
        }
        .interactiveDismissDisabled(isSaving)
        .alert(
            "Unable to Create Playlist",
            isPresented: Binding(
                get: { alert != nil },
                set: { if !$0 { alert = nil } }
            ),
            presenting: alert
        ) { _ in
            Button("OK", role: .cancel) {}
        } message: { alert in
            Text(alert.message)
        }
    }

    @MainActor
    private func createPlaylist() async {
        guard let trackDataActor = dataManager?.trackDataActor else {
            alert = PlaylistEditorAlert(message: String(localized: "Playlist storage is unavailable."))
            return
        }

        isSaving = true
        defer { isSaving = false }

        do {
            let playlist = try await trackDataActor.createPlaylist(
                name: playlistName,
                description: playlistDescription,
                isSmart: false
            )
            onCreated(playlist)
            dismiss()
        } catch {
            alert = PlaylistEditorAlert(
                message: (error as? LocalizedError)?.errorDescription ?? error.localizedDescription
            )
        }
    }
}

#Preview {
    CreatePlaylistView()
}
