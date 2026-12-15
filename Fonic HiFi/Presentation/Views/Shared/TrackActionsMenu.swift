import OSLog
import SwiftUI

/// The one track a `TrackActionsMenu` acts on. Build it from a library
/// snapshot (`TrackEntity`) or a SwiftData `Track`.
struct TrackActionTarget {
    let id: UUID
    let title: String
    let isFavorite: Bool
    /// The track Play Next and Add to Queue put in the queue.
    let queueTrack: @MainActor () -> Track
    /// What Track Info shows.
    let details: @MainActor () -> TrackDetailPresentation
}

extension TrackActionTarget {
    init(_ track: TrackEntity) {
        id = track.id
        title = track.title
        isFavorite = track.isFavorite
        queueTrack = { track.asTrackRepresentation() }
        details = { TrackDetailPresentation(track: track) }
    }

    @MainActor
    init(_ track: Track) {
        id = track.id
        title = track.title
        isFavorite = track.isFavorite
        queueTrack = { track }
        details = { TrackDetailPresentation(track: track) }
    }
}

/// What a `trackActionsHost()` presents for the menus below it.
struct TrackActionsPresenter {
    let addToPlaylist: @MainActor ([UUID]) -> Void
    let showInfo: @MainActor (TrackDetailPresentation) -> Void
    let confirmRemoval: @MainActor (_ trackID: UUID, _ title: String) -> Void
}

private struct TrackActionsPresenterKey: EnvironmentKey {
    static let defaultValue: TrackActionsPresenter? = nil
}

extension EnvironmentValues {
    /// Set by `trackActionsHost()`. Menus present sheets through it instead of
    /// hosting their own, which a list reload that replaces the row would dismiss.
    var trackActionsPresenter: TrackActionsPresenter? {
        get { self[TrackActionsPresenterKey.self] }
        set { self[TrackActionsPresenterKey.self] = newValue }
    }
}

private struct TrackDetailItem: Identifiable {
    let id = UUID()
    let details: TrackDetailPresentation
}

private struct TrackRemovalItem: Identifiable, Equatable {
    let id: UUID
    let title: String
}

private struct TrackActionsHost: ViewModifier {
    @EnvironmentObject private var audioEngine: AudioEngineFacade
    @Environment(\.dataManager) private var dataManager
    @Environment(\.queueFeedback) private var queueFeedback
    @State private var playlistRequest: AddToPlaylistRequest?
    @State private var detailItem: TrackDetailItem?
    @State private var removal: TrackRemovalItem?
    @State private var failure: PlaylistEditorAlert?

    func body(content: Content) -> some View {
        content
            .environment(\.trackActionsPresenter, TrackActionsPresenter(
                addToPlaylist: { trackIDs in playlistRequest = AddToPlaylistRequest(trackIDs: trackIDs) },
                showInfo: { details in detailItem = TrackDetailItem(details: details) },
                confirmRemoval: { id, title in removal = TrackRemovalItem(id: id, title: title) }
            ))
            .sheet(item: $playlistRequest) { request in
                AddToPlaylistSheet(trackIDs: request.trackIDs)
            }
            .sheet(item: $detailItem) { item in
                TrackDetailView(details: item.details)
            }
            .confirmationDialog(
                removal.map { Text("Remove “\($0.title)” from your library?") } ?? Text("Remove from Library?"),
                isPresented: Binding(get: { removal != nil }, set: { if !$0 { removal = nil } }),
                titleVisibility: .visible,
                presenting: removal
            ) { item in
                Button("Remove from Library", role: .destructive) { remove(item) }
            } message: { _ in
                Text(TrackRemovalCopy.message)
            }
            .alert(
                "Unable to Remove Track",
                isPresented: Binding(get: { failure != nil }, set: { if !$0 { failure = nil } }),
                presenting: failure
            ) { _ in
                Button("OK", role: .cancel) {}
            } message: { failure in
                Text(failure.message)
            }
    }

    /// The data layer deletes the records, playlist entries, emptied albums
    /// and artists, and the app's own copy of the file; the facade then
    /// takes the track out of the queue and off the playback surface. A file
    /// that stays is reported through the root feedback center, because the
    /// sheet this host sits in closes when its last track is removed.
    private func remove(_ item: TrackRemovalItem) {
        guard let dataManager else {
            failure = PlaylistEditorAlert(message: String(localized: "Your music library is unavailable."))
            return
        }
        Task { @MainActor in
            do {
                let result = try await dataManager.removeTracksFromLibrary(trackIDs: [item.id])
                await audioEngine.removeLibraryTracks(Set(result.removedTrackIDs + result.missingTrackIDs))
                if !result.retainedFileTrackIDs.isEmpty { queueFeedback?.post(.fileNotDeleted, subject: item.title) }
            } catch {
                Log.logger(.library).error("Removing a track failed: \(error.localizedDescription, privacy: .private)")
                failure = PlaylistEditorAlert(
                    message: (error as? LocalizedError)?.errorDescription ?? error.localizedDescription
                )
            }
        }
    }
}

/// Favorite changes for a track, wherever they start.
@MainActor
enum TrackFavorites {
    /// Sets the library flag with the explicit set operation, then the same
    /// flag on every queued and history entry and on the track on the
    /// playback surface, which carry the value from when they were queued.
    /// The library revision bump refreshes lists that show favorites.
    /// - Returns: The saved favorite state.
    @discardableResult
    static func set(
        _ isFavorite: Bool,
        trackID: UUID,
        dataManager: DataManager,
        audioEngine: AudioEngineFacade
    ) async throws -> Bool {
        let stored = try await dataManager.trackDataActor.setFavorite(trackUUID: trackID, isFavorite: isFavorite)
        audioEngine.updateQueuedFavorite(stored, forTrackID: trackID)
        if let current = audioEngine.currentTrack, current.id == trackID {
            current.isFavorite = stored
        }
        dataManager.invalidateLibrary()
        return stored
    }

    /// Sets the favorite and tells the listener how it went, where queue
    /// changes are confirmed: "Added to Favorites" or "Removed from
    /// Favorites" once it is saved, "Couldn't Update Favorite" when it is
    /// not, which includes a library that is unavailable. A favorite is a
    /// library change, so its failure is not a playback error.
    static func setAndConfirm(
        _ isFavorite: Bool,
        trackID: UUID,
        title: String,
        dataManager: DataManager?,
        audioEngine: AudioEngineFacade,
        feedback: QueueFeedbackCenter?
    ) async {
        guard let dataManager else {
            feedback?.post(.favoriteFailed, subject: title)
            return
        }
        do {
            let stored = try await set(isFavorite, trackID: trackID, dataManager: dataManager, audioEngine: audioEngine)
            feedback?.post(stored ? .favorited : .unfavorited, subject: title)
        } catch {
            Log.logger(.library).error("Favorite change failed: \(error.localizedDescription, privacy: .private)")
            feedback?.post(.favoriteFailed, subject: title)
        }
    }
}

/// What the removal confirmation tells the listener before anything is deleted.
enum TrackRemovalCopy {
    static let message: LocalizedStringResource = """
    It is also removed from your playlists. If Fonic HiFi keeps its own copy \
    of the file, that copy is deleted; files stored elsewhere stay where they are.
    """
}

extension View {
    /// Presents what `TrackActionsMenu` asks for (Add to Playlist, Track
    /// Info) for the rows below. Place it on a container that outlives its
    /// rows, inside the presentation (tab, sheet or navigation stack) the
    /// rows belong to; the nearest host wins.
    func trackActionsHost() -> some View {
        modifier(TrackActionsHost())
    }
}

/// The same actions for a track everywhere it is listed: Play Next, Add to
/// Queue, Add to Playlist, Add to or Remove from Favorites, Track Info,
/// Remove from Library. Use it as a
/// context menu (or inside a row's More menu) and put `trackActionsHost()`
/// above the rows.
///
/// - Parameter track: The track, from `TrackActionTarget(_:)`.
///
/// Items that change the library are disabled in recovery mode, and items
/// a missing host would present are disabled rather than hidden.
@MainActor
struct TrackActionsMenu: View {
    let track: TrackActionTarget
    let allowsLibraryRemoval: Bool

    @EnvironmentObject private var audioEngine: AudioEngineFacade
    @Environment(\.dataManager) private var dataManager
    @Environment(\.trackActionsPresenter) private var presenter
    @Environment(\.queueFeedback) private var queueFeedback

    init(track: TrackActionTarget, allowsLibraryRemoval: Bool = true) {
        self.track = track
        self.allowsLibraryRemoval = allowsLibraryRemoval
    }

    private var canEditLibrary: Bool {
        dataManager?.mutationPolicy == .normal
    }

    private func toggleFavorite() {
        let target = track
        Task { @MainActor in
            await TrackFavorites.setAndConfirm(
                !target.isFavorite,
                trackID: target.id,
                title: target.title,
                dataManager: dataManager,
                audioEngine: audioEngine,
                feedback: queueFeedback
            )
        }
    }

    var body: some View {
        Button("Play Next", systemImage: "text.line.first.and.arrowtriangle.forward") {
            QueueCommands.playNext(track.queueTrack(), audioEngine: audioEngine, feedback: queueFeedback)
        }
        Button("Add to Queue", systemImage: "text.badge.plus") {
            QueueCommands.addToQueue([track.queueTrack()], audioEngine: audioEngine, feedback: queueFeedback)
        }

        Divider()

        Button("Add to Playlist…", systemImage: "music.note.list") {
            presenter?.addToPlaylist([track.id])
        }
        .disabled(presenter == nil || !canEditLibrary)
        Button(
            track.isFavorite ? "Remove from Favorites" : "Add to Favorites",
            systemImage: track.isFavorite ? "heart.slash" : "heart"
        ) {
            toggleFavorite()
        }
        .disabled(!canEditLibrary)
        Button("Track Info", systemImage: "info.circle") {
            presenter?.showInfo(track.details())
        }
        .disabled(presenter == nil)

        if allowsLibraryRemoval {
            Divider()
            Button("Remove from Library…", systemImage: "trash", role: .destructive) {
                presenter?.confirmRemoval(track.id, track.title)
            }
            .disabled(presenter == nil || !canEditLibrary)
        }
    }
}
