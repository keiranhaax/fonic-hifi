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
    @State private var selectedAlbum: Album?
    @State private var playlistRequest: AddToPlaylistRequest?

    init(
        artist: Artist, onTrackTap: ((Track) -> Void)? = nil,
        onPlay: (([Track], Int) -> Void)? = nil, onShuffle: (([Track]) -> Void)? = nil
    ) {
        self.artist = artist
        self.onTrackTap = onTrackTap
        self.onPlay = onPlay
        self.onShuffle = onShuffle
        let name = artist.name
        _albums = Query(
            filter: #Predicate<Album> { $0.albumArtist == name },
            sort: [SortDescriptor(\Album.year, order: .reverse), SortDescriptor(\Album.title)]
        )
        _tracks = Query(
            filter: #Predicate<Track> { $0.artist == name || $0.albumArtist == name },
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
                onPlay: onPlay.map { play in { play(tracks, 0) } },
                onShuffle: onShuffle.map { shuffle in { shuffle(tracks) } }
            ) {
                LazyVStack(spacing: 0) {
                    if tracks.isEmpty { ContentUnavailableView("No Tracks", systemImage: "music.note") }
                    ForEach(Array(tracks.enumerated()), id: \.element.id) { index, track in
                        CollectionTrackRow(
                            number: index + 1, title: track.title, duration: track.formattedDuration,
                            isCurrent: audioEngine.currentTrack?.id == track.id, isPlaying: audioEngine.isPlaying,
                            play: { playTrack(track) }
                        ) {
                            Button("Play Next", systemImage: "text.line.first.and.arrowtriangle.forward") { audioEngine.enqueueNext(track) }
                            Button("Add to Queue", systemImage: "text.badge.plus") { audioEngine.enqueue([track]) }
                            Button("Add to Playlist…", systemImage: "music.note.list") {
                                playlistRequest = AddToPlaylistRequest(trackIDs: [track.id])
                            }
                            .disabled(dataManager?.mutationPolicy != .normal)
                        }
                        if index < tracks.count - 1 { Divider().padding(.leading, 50) }
                    }
                }
            }
            .toolbar {
                ToolbarItem(placement: .confirmationAction) { Button("Done") { dismiss() } }
            }
            .sheet(item: $selectedAlbum) { album in
                AlbumSheetView(album: album, onPlay: onPlay, onShuffle: onShuffle)
            }
            .sheet(item: $playlistRequest) { request in
                AddToPlaylistSheet(trackIDs: request.trackIDs)
            }
        }
        .presentationDragIndicator(.visible)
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
