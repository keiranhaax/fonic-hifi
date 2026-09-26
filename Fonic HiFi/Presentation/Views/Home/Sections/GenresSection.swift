//
//  GenresSection.swift
//  Fonic HiFi
//
//  Horizontal scrolling genre pills section
//

import SwiftData
import SwiftUI

@MainActor
struct GenresSection: View {
    let genres: [String]
    let onGenreTap: (String) -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HomeSectionHeader(title: "Browse by Genre")

            // Pills are content, so they use a bordered style rather than glass.
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 12) {
                    ForEach(genres, id: \.self) { genre in
                        Button(genre) {
                            onGenreTap(genre)
                        }
                        .accessibilityHint("Shows tracks in this genre")
                    }
                }
                .buttonStyle(.bordered)
                .buttonBorderShape(.capsule)
                .controlSize(.large)
                .padding(.horizontal)
            }
        }
    }
}

@MainActor
struct GenreTracksView: View {
    let genre: String
    let onPlay: ([Track], Int) -> Void
    let onShuffle: ([Track]) -> Void

    @Environment(\.dismiss) private var dismiss
    @Query private var tracks: [Track]

    init(
        genre: String,
        onPlay: @escaping ([Track], Int) -> Void,
        onShuffle: @escaping ([Track]) -> Void
    ) {
        self.genre = genre
        self.onPlay = onPlay
        self.onShuffle = onShuffle

        let selectedGenre = genre
        _tracks = Query(
            filter: #Predicate<Track> { track in
                track.genre == selectedGenre
            },
            sort: [SortDescriptor(\Track.title)]
        )
    }

    var body: some View {
        NavigationStack {
            TrackListView(tracks: tracks, searchText: .constant(""))
                .safeAreaBar(edge: .top) {
                    CollectionPlaybackButtons(
                        isEmpty: tracks.isEmpty,
                        play: { onPlay(tracks, 0) },
                        shuffle: { onShuffle(tracks) }
                    )
                    .padding(.horizontal, DesignTokens.Spacing.large)
                    .padding(.vertical, DesignTokens.Spacing.small)
                }
                .navigationTitle(genre)
                .navigationBarTitleDisplayMode(.inline)
                .toolbar {
                    ToolbarItem(placement: .confirmationAction) {
                        Button("Done") {
                            dismiss()
                        }
                    }
                }
        }
        .presentationDetents([.medium, .large])
        .presentationDragIndicator(.visible)
    }
}

#Preview {
    GenresSection(
        genres: ["Rock", "Jazz", "Electronic", "Classical", "Hip-Hop"],
        onGenreTap: { _ in }
    )
}
