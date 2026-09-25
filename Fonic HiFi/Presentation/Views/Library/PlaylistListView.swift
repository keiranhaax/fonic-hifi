//
//  PlaylistListView.swift
//  Fonic HiFi
//
//  Created by Claude on 5/28/25.
//

import Combine
import SwiftData
import SwiftUI

/// List view for playlists
struct PlaylistListView: View {
    let playlists: [Playlist]
    @Binding var searchText: String
    @Binding var showingCreatePlaylist: Bool

    @State private var selectedPlaylist: Playlist?

    var filteredPlaylists: [Playlist] {
        if searchText.isEmpty {
            playlists
        } else {
            playlists.filter {
                $0.name.localizedCaseInsensitiveContains(searchText)
            }
        }
    }

    var body: some View {
        Group {
            if playlists.isEmpty {
                EmptyPlaylistView(showingCreatePlaylist: $showingCreatePlaylist)
            } else {
                List(filteredPlaylists) { playlist in
                    Button {
                        selectedPlaylist = playlist
                    } label: {
                        PlaylistRowView(playlist: playlist)
                    }
                        .buttonStyle(.plain)
                        .accessibilityElement(children: .combine)
                        .accessibilityLabel("Open playlist \(playlist.name)")
                        .listRowInsets(EdgeInsets(top: 8, leading: 16, bottom: 8, trailing: 16))
                }
                .listStyle(.plain)
            }
        }
        .sheet(item: $selectedPlaylist) { playlist in
            NavigationStack {
                PlaylistDetailView(playlist: playlist, showsDismissButton: true)
            }
        }
        .sheet(isPresented: $showingCreatePlaylist) {
            CreatePlaylistView()
        }
    }
}

/// Empty playlists state
struct EmptyPlaylistView: View {
    @Binding var showingCreatePlaylist: Bool

    var body: some View {
        VStack {
            Spacer()

            VStack(spacing: 20) {
                Image(systemName: "music.note.list")
                    .font(.system(size: 60))
                    .foregroundColor(.secondary)

                Text("No Playlists")
                    .font(.title2)
                    .fontWeight(.semibold)

                Text("Create playlists to organize your music")
                    .font(.body)
                    .foregroundColor(.secondary)
                    .multilineTextAlignment(.center)
                    .padding(.horizontal)
            }

            Spacer()
        }
    }
}

/// Individual playlist row
struct PlaylistRowView: View {
    let playlist: Playlist

    var body: some View {
        HStack(spacing: 12) {
            // Playlist icon
            RoundedRectangle(cornerRadius: 8)
                .fill(playlist.isSmart ? Color.purple.opacity(0.3) : Color.accentColor.opacity(0.3))
                .frame(width: 50, height: 50)
                .overlay(
                    Image(systemName: playlist.isSmart ? "gearshape.fill" : "music.note.list")
                        .foregroundColor(playlist.isSmart ? .purple : .accentColor),
                )

            // Playlist info
            VStack(alignment: .leading, spacing: 4) {
                Text(playlist.name)
                    .font(.body)
                    .lineLimit(1)

                HStack(spacing: 4) {
                    if playlist.isSmart {
                        Text("Smart Playlist")
                            .font(.caption2)
                            .foregroundColor(.purple)
                            .padding(.horizontal, 6)
                            .padding(.vertical, 2)
                            .background(Color.purple.opacity(0.2))
                            .cornerRadius(4)
                    }

                    Text("\(playlist.trackCount) tracks")
                        .font(.caption)
                        .foregroundColor(.secondary)
                }
            }

            Spacer()

            Image(systemName: "chevron.right")
                .font(.caption)
                .foregroundColor(.secondary)
        }
        .contentShape(Rectangle())
    }
}

/// Playlist detail view
struct PlaylistDetailView: View {
    let playlist: Playlist
    let showsDismissButton: Bool

    @Environment(\.dismiss) private var dismiss
    @Environment(\.dataManager) private var dataManager
    @State private var smartTracks: [Track] = []
    @State private var isLoadingSmartPlaylist: Bool
    @State private var smartPlaylistError: String?
    @State private var observedLibraryRevision: UInt64 = 0
    @State private var reloadToken = UUID()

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
            let lookup = Dictionary(uniqueKeysWithValues: playlist.tracks.map { ($0.id, $0) })
            let ordered = playlist.trackIds.compactMap { lookup[$0] }
            return sortTracks(ordered, preserveManualOrder: true)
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
                headerContent(trackCount: tracks.count, duration: durationText)
                    .frame(maxWidth: .infinity)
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
                        TrackRowView(track: track)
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
                ToolbarItem(placement: .primaryAction) {
                    Button("Done") {
                        dismiss()
                    }
                }
            }
        }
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

    private func loadSmartPlaylistTracks() async {
        guard playlist.isSmart else { return }
        guard let dataManager else {
            smartTracks = []
            isLoadingSmartPlaylist = false
            smartPlaylistError = "The music library is unavailable."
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

                Label("\(trackCount) tracks", systemImage: "music.note")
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

/// Create playlist view
struct CreatePlaylistView: View {
    @Environment(\.dismiss) private var dismiss
    @Environment(\.dataManager) private var dataManager

    @State private var playlistName = ""
    @State private var playlistDescription = ""
    @State private var isSmartPlaylist = false
    @State private var isSaving = false
    @State private var alert: PlaylistEditorAlert?

    let onCreated: (PlaylistMutationSnapshot) -> Void

    init(onCreated: @escaping (PlaylistMutationSnapshot) -> Void = { _ in }) {
        self.onCreated = onCreated
    }

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    TextField("Playlist Name", text: $playlistName)
                    TextField("Description (optional)", text: $playlistDescription, axis: .vertical)
                        .lineLimit(3 ... 6)
                }

                Section {
                    Toggle("Smart Playlist", isOn: $isSmartPlaylist)
                        .tint(.purple)

                    if isSmartPlaylist {
                        Text("Smart playlists automatically update based on rules you define")
                            .font(.caption)
                            .foregroundColor(.secondary)
                    }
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

                ToolbarItem(placement: .primaryAction) {
                    Button("Create") {
                        Task {
                            await createPlaylist()
                        }
                    }
                    .disabled(
                        playlistName.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ||
                            isSaving
                    )
                }
            }
        }
        .interactiveDismissDisabled(isSaving)
        .alert(item: $alert) { alert in
            Alert(
                title: Text("Unable to Create Playlist"),
                message: Text(alert.message),
                dismissButton: .default(Text("OK"))
            )
        }
    }

    @MainActor
    private func createPlaylist() async {
        guard let trackDataActor = dataManager?.trackDataActor else {
            alert = PlaylistEditorAlert(message: "Playlist storage is unavailable.")
            return
        }

        isSaving = true
        defer { isSaving = false }

        do {
            let playlist = try await trackDataActor.createPlaylist(
                name: playlistName,
                description: playlistDescription,
                isSmart: isSmartPlaylist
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
    PlaylistListView(playlists: [], searchText: .constant(""), showingCreatePlaylist: .constant(false))
}
