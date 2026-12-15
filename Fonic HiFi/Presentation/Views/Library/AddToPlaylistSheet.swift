//
//  AddToPlaylistSheet.swift
//  Fonic HiFi
//
//  Adds tracks to an existing static playlist or to a new one. The playlist
//  store owns every write; this sheet only reflects the results.
//

import OSLog
import SwiftData
import SwiftUI

/// The tracks an Add to Playlist sheet adds. Hosts present the sheet with
/// `.sheet(item:)`.
struct AddToPlaylistRequest: Identifiable, Hashable {
    let id = UUID()
    let trackIDs: [UUID]
}

private struct LibraryPlaylistsDidChangeKey: EnvironmentKey {
    static let defaultValue: (@MainActor () -> Void)? = nil
}

extension EnvironmentValues {
    /// Set by the Library so a playlist change made anywhere below it refreshes
    /// the Library's playlist list without reloading the page on screen.
    var libraryPlaylistsDidChange: (@MainActor () -> Void)? {
        get { self[LibraryPlaylistsDidChangeKey.self] }
        set { self[LibraryPlaylistsDidChangeKey.self] = newValue }
    }
}

/// In-flight and completed additions for one sheet.
@MainActor
final class AddToPlaylistModel: ObservableObject {
    @Published private(set) var pendingPlaylistID: UUID?
    @Published private(set) var addedPlaylistIDs: Set<UUID> = []
    /// Increments after each successful addition; drives the success haptic.
    @Published private(set) var completedAdditions = 0
    @Published var failure: PlaylistEditorAlert?

    private let logger = Log.logger(.library)

    var isWorking: Bool { pendingPlaylistID != nil }

    /// Adds `trackIDs` through `store`. Returns `false`, and records a failure
    /// to show, when the store is unavailable or rejects the change.
    @discardableResult
    func add(
        _ trackIDs: [UUID],
        toPlaylist playlistID: UUID,
        using store: (any PlaylistMutationStore)?
    ) async -> Bool {
        guard pendingPlaylistID == nil, !trackIDs.isEmpty else { return false }
        guard let store else {
            failure = PlaylistEditorAlert(message: String(localized: "Playlist storage is unavailable."))
            return false
        }

        pendingPlaylistID = playlistID
        defer { pendingPlaylistID = nil }
        do {
            // The snapshot call returns only the playlist, not the whole library.
            _ = try await store.addTracks(trackIDs, toPlaylist: playlistID)
            addedPlaylistIDs.insert(playlistID)
            completedAdditions += 1
            return true
        } catch {
            logger.error("Adding tracks to a playlist failed: \(error.localizedDescription, privacy: .private)")
            failure = PlaylistEditorAlert(
                message: (error as? LocalizedError)?.errorDescription ?? error.localizedDescription
            )
            return false
        }
    }
}

/// Lists the static playlists (smart playlists fill themselves) and adds the
/// requested tracks to the one the listener picks, or to a new playlist.
@MainActor
struct AddToPlaylistSheet: View {
    let trackIDs: [UUID]

    @Environment(\.dismiss) private var dismiss
    @Environment(\.dataManager) private var dataManager
    @Environment(\.locale) private var locale
    @Environment(\.libraryPlaylistsDidChange) private var playlistsDidChange
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Query(sort: \Playlist.name) private var playlists: [Playlist]
    @StateObject private var model = AddToPlaylistModel()
    @State private var showingCreatePlaylist = false

    init(trackIDs: [UUID]) {
        self.trackIDs = trackIDs
    }

    private var staticPlaylists: [Playlist] {
        playlists.filter { $0.type == .static }
    }

    private var canEdit: Bool {
        dataManager?.mutationPolicy == .normal
    }

    var body: some View {
        NavigationStack {
            List {
                Section {
                    Button {
                        showingCreatePlaylist = true
                    } label: {
                        Label("New Playlist…", systemImage: "plus")
                    }
                    .disabled(!canEdit || model.isWorking)
                    .accessibilityIdentifier("AddToPlaylistNewPlaylist")
                }

                if staticPlaylists.isEmpty {
                    ContentUnavailableView(
                        "No Playlists",
                        systemImage: "music.note.list",
                        description: Text("Create a playlist to add music to it.")
                    )
                    .listRowBackground(Color.clear)
                } else {
                    Section("Playlists") {
                        ForEach(staticPlaylists) { playlist in
                            playlistRow(playlist)
                        }
                    }
                }
            }
            .navigationTitle("Add to Playlist")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                if model.addedPlaylistIDs.isEmpty {
                    ToolbarItem(placement: .cancellationAction) {
                        Button("Cancel") { dismiss() }
                            .disabled(model.isWorking)
                    }
                } else {
                    ToolbarItem(placement: .confirmationAction) {
                        Button("Done") { dismiss() }
                            .disabled(model.isWorking)
                    }
                }
            }
        }
        .sheet(isPresented: $showingCreatePlaylist) {
            CreatePlaylistView { playlist in
                playlistsDidChange?()
                dataManager?.invalidateLibrary()
                add(toPlaylist: playlist.id, named: playlist.name)
            }
        }
        .alert(
            "Unable to Add to Playlist",
            isPresented: Binding(
                get: { model.failure != nil },
                set: { if !$0 { model.failure = nil } }
            ),
            presenting: model.failure
        ) { _ in
            Button("OK", role: .cancel) {}
        } message: { failure in
            Text(failure.message)
        }
        .hapticFeedback(.success, trigger: model.completedAdditions)
        .interactiveDismissDisabled(model.isWorking)
        .playlistFailureFeedback(model.failure)
    }

    private func playlistRow(_ playlist: Playlist) -> some View {
        let isPending = model.pendingPlaylistID == playlist.id
        let wasAdded = model.addedPlaylistIDs.contains(playlist.id)
        let alreadyContains = trackIDs.allSatisfy { playlist.trackIds.contains($0) }
        let trackCount = LocalizedFormatters.trackCount(playlist.trackIds.count, locale: locale)

        return Button {
            add(toPlaylist: playlist.id, named: playlist.name)
        } label: {
            HStack(spacing: 12) {
                PlaylistArtworkTile(size: 44)
                VStack(alignment: .leading, spacing: 2) {
                    Text(playlist.name)
                        .foregroundStyle(.primary)
                    Text(verbatim: trackCount)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                Spacer(minLength: 8)
                // The spinner gives way to the checkmark, which scales in.
                ZStack {
                    if isPending {
                        ProgressView()
                            .transition(.opacity)
                    } else if wasAdded || alreadyContains {
                        Image(systemName: "checkmark")
                            .font(.body.weight(.semibold))
                            .foregroundStyle(.tint)
                            .transition(.scale.combined(with: .opacity))
                    }
                }
                .animation(reduceMotion ? nil : .snappy, value: isPending)
                .animation(reduceMotion ? nil : .snappy, value: wasAdded)
            }
            .contentShape(Rectangle())
        }
        .disabled(!canEdit || model.isWorking || wasAdded || alreadyContains)
        .accessibilityLabel(Text(verbatim: playlist.name))
        .accessibilityValue(rowStatus(wasAdded: wasAdded, alreadyContains: alreadyContains, trackCount: trackCount))
        .accessibilityHint(wasAdded || alreadyContains ? "" : String(localized: "Adds to this playlist"))
    }

    private func rowStatus(wasAdded: Bool, alreadyContains: Bool, trackCount: String) -> String {
        if wasAdded {
            String(localized: "Added")
        } else if alreadyContains {
            String(localized: "Already in this playlist")
        } else {
            trackCount
        }
    }

    private func add(toPlaylist playlistID: UUID, named name: String) {
        Task {
            guard await model.add(trackIDs, toPlaylist: playlistID, using: dataManager?.trackDataActor) else { return }
            playlistsDidChange?()
            dataManager?.invalidateLibrary()
            AccessibilityNotification.Announcement(String(localized: "Added to \(name)")).post()
        }
    }
}

/// The tinted tile that stands in for playlist artwork.
struct PlaylistArtworkTile: View {
    let size: CGFloat
    var cornerRadius: CGFloat = DesignTokens.CornerRadius.small

    var body: some View {
        RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
            .fill(.tint.opacity(0.2))
            .frame(width: size, height: size)
            .overlay {
                Image(systemName: "music.note.list")
                    .font(.system(size: max(12, min(size * 0.4, 48))))
                    .foregroundStyle(.tint)
            }
            .accessibilityHidden(true)
    }
}
