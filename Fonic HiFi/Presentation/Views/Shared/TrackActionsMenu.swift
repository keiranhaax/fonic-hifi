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

private struct TrackActionsHost: ViewModifier {
    @State private var playlistRequest: AddToPlaylistRequest?
    @State private var detailItem: TrackDetailItem?

    func body(content: Content) -> some View {
        content
            .environment(\.trackActionsPresenter, TrackActionsPresenter(
                addToPlaylist: { trackIDs in playlistRequest = AddToPlaylistRequest(trackIDs: trackIDs) },
                showInfo: { details in detailItem = TrackDetailItem(details: details) }
            ))
            .sheet(item: $playlistRequest) { request in
                AddToPlaylistSheet(trackIDs: request.trackIDs)
            }
            .sheet(item: $detailItem) { item in
                TrackDetailView(details: item.details)
            }
    }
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
/// Queue, Add to Playlist, Track Info. Use it as a context menu (or inside a
/// row's More menu) and put `trackActionsHost()` above the rows.
///
/// - Parameter track: The track, from `TrackActionTarget(_:)`.
///
/// Items that change the library are disabled in recovery mode, and items
/// a missing host would present are disabled rather than hidden.
@MainActor
struct TrackActionsMenu: View {
    let track: TrackActionTarget

    @EnvironmentObject private var audioEngine: AudioEngineFacade
    @Environment(\.dataManager) private var dataManager
    @Environment(\.trackActionsPresenter) private var presenter

    init(track: TrackActionTarget) {
        self.track = track
    }

    private var canEditLibrary: Bool {
        dataManager?.mutationPolicy == .normal
    }

    var body: some View {
        Button("Play Next", systemImage: "text.line.first.and.arrowtriangle.forward") {
            audioEngine.enqueueNext(track.queueTrack())
        }
        Button("Add to Queue", systemImage: "text.badge.plus") {
            audioEngine.enqueue([track.queueTrack()])
        }

        Divider()

        Button("Add to Playlist…", systemImage: "music.note.list") {
            presenter?.addToPlaylist([track.id])
        }
        .disabled(presenter == nil || !canEditLibrary)
        Button("Track Info", systemImage: "info.circle") {
            presenter?.showInfo(track.details())
        }
        .disabled(presenter == nil)
    }
}
