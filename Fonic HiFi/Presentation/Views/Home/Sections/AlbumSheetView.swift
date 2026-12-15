//
//  AlbumSheetView.swift
//  Fonic HiFi
//
//  Full Liquid Glass sheet for album playback and track browsing from Home.
//

import Foundation
import SwiftData
import SwiftUI

@MainActor
struct AlbumSheetView: View {
    let album: Album
    let onPlay: (([Track], Int) -> Void)?
    let onShuffle: (([Track]) -> Void)?
    @Environment(\.dismiss) private var dismiss
    @State private var path: [RelatedAlbumSelection<Album>] = []
    @State private var selectedDetent: PresentationDetent = .fraction(0.67)

    init(album: Album, onPlay: (([Track], Int) -> Void)? = nil, onShuffle: (([Track]) -> Void)? = nil) {
        self.album = album
        self.onPlay = onPlay
        self.onShuffle = onShuffle
    }

    var body: some View {
        GeometryReader { geometry in
            let progress = expansion(in: geometry)
            NavigationStack(path: $path) {
                page(album, progress: progress)
                    .navigationDestination(for: RelatedAlbumSelection<Album>.self) { selection in
                        page(selection.album, progress: progress)
                            .navigationTransition(.zoom(sourceID: selection.album.id, in: selection.namespace))
                    }
            }
            .sheetFeedback()
        }
        .presentationDetents([.fraction(0.67), .large], selection: $selectedDetent)
        .presentationDragIndicator(.visible)
        .presentationContentInteraction(.resizes)
    }

    private func page(_ item: Album, progress: CGFloat) -> some View {
        AlbumSheetPage(album: item, onPlay: onPlay, onShuffle: onShuffle, progress: progress, openAlbum: openAlbum, close: { dismiss() })
    }

    private func openAlbum(_ related: Album, namespace: Namespace.ID) {
        if related.id == album.id {
            path.removeAll()
        } else if let index = path.firstIndex(where: { $0.album.id == related.id }) {
            path.removeSubrange((index + 1)...)
        } else {
            path.append(RelatedAlbumSelection(album: related, namespace: namespace))
        }
    }

    private func expansion(in geometry: GeometryProxy) -> CGFloat {
        let bottom = geometry.frame(in: .global).maxY
        let compactHeight = bottom * 0.67
        let fullHeight = bottom - max(geometry.safeAreaInsets.top, 54)
        return min(1, max(0, (geometry.size.height - compactHeight) / max(1, fullHeight - compactHeight)))
    }

    static func trackPredicate(for album: Album) -> Predicate<Track> {
        AlbumSheetPage.trackPredicate(for: album)
    }
}

private struct AlbumSheetPage: View {
    let album: Album
    let onPlay: (([Track], Int) -> Void)?
    let onShuffle: (([Track]) -> Void)?

    @Environment(\.dismiss) private var dismiss
    @Query private var tracks: [Track]
    @Query private var storedAlbums: [Album]
    @State private var barBottom: CGFloat = 0
    @State private var isTitleCollapsed = false
    let progress: CGFloat
    let openAlbum: (Album, Namespace.ID) -> Void
    let close: () -> Void

    init(
        album: Album,
        onPlay: (([Track], Int) -> Void)? = nil,
        onShuffle: (([Track]) -> Void)? = nil,
        progress: CGFloat,
        openAlbum: @escaping (Album, Namespace.ID) -> Void,
        close: @escaping () -> Void
    ) {
        self.progress = progress
        self.openAlbum = openAlbum
        self.close = close
        self.album = album
        self.onPlay = onPlay
        self.onShuffle = onShuffle

        let albumID = album.id
        _storedAlbums = Query(filter: #Predicate<Album> { $0.id == albumID })
        _tracks = Query(
            filter: Self.trackPredicate(for: album),
            sort: [
                SortDescriptor(\Track.discNumber),
                SortDescriptor(\Track.trackNumber)
            ]
        )
    }

    /// Matches the durable album relationship first. The scalar branch keeps
    /// pre-backfill rows visible using the same trimmed album/artist values and
    /// the metadata fallback (track artist when album artist is missing).
    static func trackPredicate(for album: Album) -> Predicate<Track> {
        let albumID = album.id
        let albumTitle = album.title.trimmingCharacters(in: .whitespacesAndNewlines)
        let albumArtist = album.albumArtist.trimmingCharacters(in: .whitespacesAndNewlines)

        let relationshipPredicate = #Predicate<Track> { track in
            track.albumRelation?.id == albumID
        }
        let albumArtistPredicate = #Predicate<Track> { track in
            track.albumRelation == nil &&
                track.album == albumTitle &&
                track.albumArtist == albumArtist
        }
        let trackArtistFallbackPredicate = #Predicate<Track> { track in
            track.albumRelation == nil &&
                track.album == albumTitle &&
                track.albumArtist == nil &&
                track.artist == albumArtist
        }

        return Predicate(any: [
            relationshipPredicate,
            albumArtistPredicate,
            trackArtistFallbackPredicate,
        ])
    }

    @EnvironmentObject private var audioEngine: AudioEngineFacade
    @Environment(\.locale) private var locale
    @Environment(\.colorScheme) private var colorScheme

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 20) {
                AlbumHeroHeader(
                    albumID: album.id, title: album.title, artist: album.albumArtist,
                    summary: summary, notes: album.notes, expansion: progress,
                    barBottom: barBottom, onTitleCollapse: { isTitleCollapsed = $0 }
                )
                VStack(alignment: .leading, spacing: 28) {
                    CollectionPlaybackButtons(isEmpty: tracks.isEmpty, play: play, shuffle: shuffle)
                    tracksSection
                    RelatedAlbumsSection(album: album, openAlbum: openAlbum)
                    CollectionCredits(credits: credits)
                    if let label = album.label {
                        Text(label).font(.footnote).foregroundStyle(.secondary)
                    }
                }
                .padding(.horizontal, DesignTokens.Spacing.large)
                .padding(.bottom, DesignTokens.Spacing.section)
            }
        }
        .accessibilityIdentifier("AlbumDetailScroll")
        .background {
            CollectionCanvas.color(for: colorScheme).opacity(progress)
        }
        .ignoresSafeArea(.container, edges: .top)
        .readsBarBottom { barBottom = $0 }
        .collapsedBarScrollEdge(isCollapsed: isTitleCollapsed)
        .collapsedBarBackdrop(isCollapsed: isTitleCollapsed, canvas: CollectionCanvas.color(for: colorScheme))
        .navigationTitle(album.title)
        .navigationBarTitleDisplayMode(.inline)
        .toolbarBackground(isTitleCollapsed ? .visible : .hidden, for: .navigationBar)
        .collapsingBarTitle(album.title, isVisible: isTitleCollapsed)
        .toolbar {
            ToolbarItem(placement: .confirmationAction) {
                Button("Done", action: close)
            }
        }
        .trackActionsHost()
        // The library prunes an album whose last track was removed; its sheet
        // closes rather than showing an album with no tracks.
        .onChange(of: storedAlbums.isEmpty) { _, isGone in
            if isGone { dismiss() }
        }
    }

    private var summary: String {
        [
            album.year.map(String.init),
            album.releaseType == .unknown ? nil : album.releaseType.rawValue,
            LocalizedFormatters.trackCount(tracks.count, locale: locale),
            Duration.seconds(tracks.reduce(0) { $0 + $1.duration }).formatted(.units(allowed: [.hours, .minutes], width: .abbreviated)),
        ].compactMap { $0 }.joined(separator: " · ")
    }

    private var credits: [CollectionCredit] {
        CollectionCredit.grouped(
            artist: album.albumArtist, producer: album.producer,
            composers: tracks.compactMap(\.composer)
        )
    }

    private func play() {
        guard !tracks.isEmpty else { return }
        // An automatic start skips files known to be unavailable; with none
        // available the first track starts and reports the failure.
        let startIndex = tracks.firstIndex(where: \.isAvailable) ?? 0
        if let onPlay { onPlay(tracks, startIndex) } else { startCollection(at: startIndex, shuffled: false) }
    }

    private func shuffle() {
        guard let startIndex = tracks.indices.filter({ tracks[$0].isAvailable }).randomElement()
            ?? tracks.indices.randomElement() else { return }
        if let onShuffle { onShuffle(tracks) } else { startCollection(at: startIndex, shuffled: true) }
    }

    /// Fallback when the presenter supplies no collection callbacks: Play
    /// turns shuffle off, Shuffle turns it on with the chosen track first. The
    /// facade replaces the queue only once the chosen track has started;
    /// playback stays in context with the mini player.
    private func startCollection(at startIndex: Int, shuffled: Bool) {
        let collection = tracks
        Task {
            do {
                try await audioEngine.playCollection(collection, startIndex: startIndex, shuffled: shuffled)
            } catch is CancellationError {
                return
            } catch {
                audioEngine.reportPlaybackControlError(error)
            }
        }
    }

    /// A row plays the album from that track, keeping the listener's shuffle
    /// choice, so the rest of the album follows it.
    private func playFromRow(at index: Int) {
        guard tracks.indices.contains(index) else { return }
        startCollection(at: index, shuffled: audioEngine.queueManager.shuffleMode.isActive)
    }

    private var tracksSection: some View {
        LazyVStack(spacing: 0) {
            if tracks.isEmpty {
                ContentUnavailableView("No Tracks", systemImage: "music.note", description: Text("This album has no playable tracks."))
            }
            ForEach(Array(tracks.enumerated()), id: \.element.id) { index, track in
                CollectionTrackRow(
                    number: track.trackNumber ?? index + 1,
                    title: track.title, duration: track.formattedDuration,
                    isCurrent: audioEngine.currentTrack?.id == track.id,
                    isPlaying: audioEngine.isPlaying,
                    play: { playFromRow(at: index) }
                ) {
                    TrackActionsMenu(track: TrackActionTarget(track))
                }
                if index < tracks.count - 1 {
                    CollectionTrackDivider()
                }
            }
        }
        .background(.quaternary.opacity(0.4), in: .rect(cornerRadius: DesignTokens.CornerRadius.large))
        // Keeps the current row's tint inside the card's corners.
        .clipShape(.rect(cornerRadius: DesignTokens.CornerRadius.large))
    }
}

@MainActor
private struct RelatedAlbumsSection: View {
    @Query private var albums: [Album]
    @Environment(\.locale) private var locale
    let openAlbum: (Album, Namespace.ID) -> Void

    init(album: Album, openAlbum: @escaping (Album, Namespace.ID) -> Void) {
        let artist = album.albumArtist
        let albumID = album.id
        _albums = Query(
            filter: #Predicate<Album> { $0.albumArtist == artist && $0.id != albumID },
            sort: [SortDescriptor(\Album.year, order: .reverse), SortDescriptor(\Album.title)]
        )
        self.openAlbum = openAlbum
    }

    var body: some View {
        CollectionAlbumShelf(albums: albums.map { CollectionAlbumInfo(album: $0, locale: locale) }) { id, namespace in
            if let related = albums.first(where: { $0.id == id }) { openAlbum(related, namespace) }
        }
    }
}
