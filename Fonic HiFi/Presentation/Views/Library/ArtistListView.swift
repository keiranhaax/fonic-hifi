//
//  ArtistListView.swift
//  Fonic HiFi
//
//  Created by Claude on 5/28/25.
//

import SwiftData
import SwiftUI

/// Home and Search retain their scoped SwiftData queries and playback callbacks.
struct ArtistDetailView: View {
    let artist: Artist
    var onTrackTap: ((Track) -> Void)?
    var onPlay: (([Track], Int) -> Void)?
    var onShuffle: (([Track]) -> Void)?
    @Environment(\.dismiss) private var dismiss
    @Environment(\.locale) private var locale
    @Environment(\.dataManager) private var dataManager
    @EnvironmentObject private var audioEngine: AudioEngineFacade
    @Query private var albums: [Album]
    @Query private var tracks: [Track]
    @Query private var storedArtists: [Artist]
    @State private var selectedAlbum: Album?

    init(
        artist: Artist, onTrackTap: ((Track) -> Void)? = nil,
        onPlay: (([Track], Int) -> Void)? = nil, onShuffle: (([Track]) -> Void)? = nil
    ) {
        self.artist = artist
        self.onTrackTap = onTrackTap
        self.onPlay = onPlay
        self.onShuffle = onShuffle
        let name = artist.name
        let artistID = artist.id
        _storedArtists = Query(filter: #Predicate<Artist> { $0.id == artistID })
        _albums = Query(
            filter: #Predicate<Album> { $0.albumArtist == name || $0.artistRelation?.name == name },
            sort: [SortDescriptor(\Album.year, order: .reverse), SortDescriptor(\Album.title)]
        )
        _tracks = Query(
            filter: #Predicate<Track> { track in
                track.artist == name || track.albumArtist == name ||
                    track.artistRelation?.name == name ||
                    track.albumRelation?.artistRelation?.name == name
            },
            sort: [SortDescriptor(\Track.title)]
        )
    }

    var body: some View {
        NavigationStack {
            ArtistDetailContent(
                artistID: artist.id, name: artist.name,
                summary: "\(LocalizedFormatters.albumCount(albums.count, locale: locale)) · \(LocalizedFormatters.trackCount(tracks.count, locale: locale))",
                biography: artist.biography,
                albums: albums.map { CollectionAlbumInfo(album: $0, locale: locale) },
                selectAlbum: { id in selectedAlbum = albums.first { $0.id == id } },
                // No Play or Shuffle for an artist with no tracks, as on the Library's artist page.
                onPlay: tracks.isEmpty ? nil : onPlay.map { play in { play(tracks, tracks.firstIndex(where: \.isAvailable) ?? 0) } },
                onShuffle: tracks.isEmpty ? nil : onShuffle.map { shuffle in { shuffle(tracks) } }
            ) {
                LazyVStack(spacing: 0) {
                    if tracks.isEmpty { ContentUnavailableView("No Tracks", systemImage: "music.note") }
                    ForEach(Array(tracks.enumerated()), id: \.element.id) { index, track in
                        CollectionTrackRow(
                            number: index + 1, title: track.title, duration: track.formattedDuration,
                            isCurrent: audioEngine.currentTrack?.id == track.id, isPlaying: audioEngine.isPlaying,
                            play: { playTrack(track) }
                        ) {
                            TrackActionsMenu(track: TrackActionTarget(track))
                        }
                        if index < tracks.count - 1 { CollectionTrackDivider() }
                    }
                }
            }
            .toolbar {
                ToolbarItem(placement: .confirmationAction) { Button("Done") { dismiss() } }
            }
            .sheet(item: $selectedAlbum) { album in
                AlbumSheetView(album: album, onPlay: onPlay, onShuffle: onShuffle)
            }
            .trackActionsHost()
        }
        .sheetFeedback()
        .presentationDragIndicator(.visible)
        // The library prunes an artist with nothing left; the sheet closes
        // rather than showing an artist with no tracks.
        .onChange(of: storedArtists.isEmpty) { _, isGone in
            if isGone { dismiss() }
        }
    }

    /// Playback stays in context: the artist's tracks play from the tapped one,
    /// keeping the shuffle mode, and the mini player reflects the new track.
    private func playTrack(_ track: Track) {
        if let onTrackTap {
            onTrackTap(track)
            return
        }
        let collection = tracks
        guard let index = collection.firstIndex(where: { $0.id == track.id }) else { return }
        let shuffled = audioEngine.queueManager.shuffleMode.isActive
        Task {
            do {
                try await audioEngine.playCollection(collection, startIndex: index, shuffled: shuffled)
            } catch is CancellationError {
                return
            } catch {
                audioEngine.reportPlaybackControlError(error)
            }
        }
    }
}
