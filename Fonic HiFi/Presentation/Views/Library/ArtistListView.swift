//
//  ArtistListView.swift
//  Fonic HiFi
//
//  Created by Claude on 5/28/25.
//

import SwiftData
import SwiftUI

/// List view for artists
struct ArtistListView: View {
    let artists: [Artist]
    @Binding var searchText: String

    @State private var sortOrder = ArtistSortOrder.name
    @State private var selectedArtist: Artist?

    enum ArtistSortOrder: String, CaseIterable {
        case name = "Name"
        case trackCount = "Track Count"
        case albumCount = "Album Count"
    }

    var sortedArtists: [Artist] {
        artists.sorted { artist1, artist2 in
            switch sortOrder {
            case .name:
                artist1.name < artist2.name
            case .trackCount:
                artist1.trackCount > artist2.trackCount
            case .albumCount:
                artist1.albumCount > artist2.albumCount
            }
        }
    }

    var body: some View {
        VStack(spacing: 0) {
            // Sort options
            HStack {
                Text("Sort by:")
                    .font(.caption)
                    .foregroundColor(.secondary)

                Picker("Sort", selection: $sortOrder) {
                    ForEach(ArtistSortOrder.allCases, id: \.self) { order in
                        Text(order.rawValue).tag(order)
                    }
                }
                .pickerStyle(.menu)
                .font(.caption)

                Spacer()

                Text("\(artists.count) artists")
                    .font(.caption)
                    .foregroundColor(.secondary)
            }
            .padding(.horizontal)
            .padding(.vertical, 8)

            List(sortedArtists) { artist in
                Button {
                    selectedArtist = artist
                } label: {
                    ArtistRowView(artist: artist)
                }
                    .buttonStyle(.plain)
                    .accessibilityElement(children: .combine)
                    .accessibilityLabel("Open artist \(artist.name)")
                    .listRowInsets(EdgeInsets(top: 8, leading: 16, bottom: 8, trailing: 16))
            }
            .listStyle(.plain)
        }
        .sheet(item: $selectedArtist) { artist in
            ArtistDetailView(artist: artist)
        }
    }
}

/// Individual artist row
struct ArtistRowView: View {
    let artist: Artist

    var body: some View {
        HStack(spacing: 12) {
            LazyArtworkView(artistId: artist.id, size: 50, cornerRadius: 25)

            // Artist info
            VStack(alignment: .leading, spacing: 4) {
                Text(artist.name)
                    .font(.body)
                    .lineLimit(1)

                HStack(spacing: 8) {
                    if artist.albumCount > 0 {
                        Label("\(artist.albumCount)", systemImage: "square.stack")
                            .font(.caption)
                            .foregroundColor(.secondary)
                    }

                    Label("\(artist.trackCount)", systemImage: "music.note")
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

/// Home and Search retain their scoped SwiftData queries and playback callbacks.
struct ArtistDetailView: View {
    let artist: Artist
    var onTrackTap: ((Track) -> Void)?
    var onPlay: (([Track], Int) -> Void)?
    var onShuffle: (([Track]) -> Void)?
    @Environment(\.dismiss) private var dismiss
    @Environment(\.locale) private var locale
    @EnvironmentObject private var audioEngine: AudioEngineFacade
    @Environment(\.showingNowPlaying) private var showingNowPlaying
    @Query private var albums: [Album]
    @Query private var tracks: [Track]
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
                selectAlbum: { id in selectedAlbum = albums.first { $0.id == id } }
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
                        }
                        if index < tracks.count - 1 { Divider().padding(.leading, 50) }
                    }
                }
            }
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) { Button("Done") { dismiss() } }
            }
            .sheet(item: $selectedAlbum) { album in
                AlbumSheetView(album: album, onTrackTap: playTrack, onPlay: onPlay, onShuffle: onShuffle)
            }
        }
        .presentationDragIndicator(.visible)
    }

    private func playTrack(_ track: Track) {
        if let onTrackTap {
            onTrackTap(track)
        } else {
            Task {
                do {
                    try await audioEngine.play(track: track)
                    showingNowPlaying.wrappedValue = true
                } catch {
                    audioEngine.reportPlaybackControlError(error)
                }
            }
        }
    }
}

#Preview {
    ArtistListView(artists: [], searchText: .constant(""))
}
