//
//  TrackListView.swift
//  Fonic HiFi
//
//  Created by Claude on 5/28/25.
//

import SwiftData
import SwiftUI

/// List view for tracks
@MainActor
struct TrackListView: View {
    let tracks: [Track]
    @Binding var searchText: String

    @Environment(\.locale) private var locale
    @State private var sortOrder = TrackSortOrder.title
    @State private var selectedTrack: Track?
    @State private var sortCache = DerivedValueCache<SortKey, [Track]>()

    private struct SortKey: Equatable {
        let order: TrackSortOrder
        let tracks: [Track]
        let values: [TrackSortValue]
    }

    enum TrackSortOrder: String, CaseIterable {
        case title = "Title"
        case artist = "Artist"
        case album = "Album"
        case dateAdded = "Date Added"
        case duration = "Duration"

        var title: LocalizedStringResource {
            switch self {
            case .title: "Title"
            case .artist: "Artist"
            case .album: "Album"
            case .dateAdded: "Date Added"
            case .duration: "Duration"
            }
        }
    }

    /// Sorted once per change of the tracks, their sorted-on values or the
    /// order, not on every body pass.
    var sortedTracks: [Track] {
        let key = SortKey(order: sortOrder, tracks: tracks, values: tracks.map { Self.sortValue(of: $0, by: sortOrder) })
        return sortCache.value(for: key) { Self.sorted(tracks, by: sortOrder) }
    }

    static func sortValue(of track: Track, by order: TrackSortOrder) -> TrackSortValue {
        switch order {
        case .title: .text(track.title)
        case .artist: .text(track.artist)
        case .album: .text(track.album)
        case .dateAdded: .date(track.dateAdded)
        case .duration: .number(track.duration)
        }
    }

    static func sorted(_ tracks: [Track], by sortOrder: TrackSortOrder) -> [Track] {
        tracks.sorted { track1, track2 in
            switch sortOrder {
            case .title:
                track1.title.localizedStandardCompare(track2.title) == .orderedAscending
            case .artist:
                track1.artist.localizedStandardCompare(track2.artist) == .orderedAscending
            case .album:
                track1.album.localizedStandardCompare(track2.album) == .orderedAscending
            case .dateAdded:
                track1.dateAdded > track2.dateAdded
            case .duration:
                track1.duration < track2.duration
            }
        }
    }

    var body: some View {
        List(sortedTracks) { track in
            HStack(spacing: 8) {
                TrackRowView(track: track)

                Button {
                    selectedTrack = track
                } label: {
                    Image(systemName: "info.circle")
                        .frame(width: 44, height: 44)
                        // A plain button hit-tests only the glyph without this.
                        .contentShape(.rect)
                }
                .buttonStyle(.plain)
                .accessibilityLabel("Track information for \(track.title)")
            }
            .listRowInsets(EdgeInsets(top: 8, leading: 16, bottom: 8, trailing: 16))
        }
        .listStyle(.plain)
        // The sort bar insets the list, so rows scroll under it with the
        // system scroll edge effect instead of ending at a hard edge.
        .safeAreaBar(edge: .top) {
            sortBar
        }
        .sheet(item: $selectedTrack) { track in
            TrackDetailView(track: track)
        }
        .trackActionsHost()
    }

    private var sortBar: some View {
        HStack {
            Text("Sort by:")
                .font(.caption)
                .foregroundStyle(.secondary)

            Picker("Sort", selection: $sortOrder) {
                ForEach(TrackSortOrder.allCases, id: \.self) { order in
                    Text(order.title).tag(order)
                }
            }
            .pickerStyle(.menu)
            .font(.caption)

            Spacer()

            Text(verbatim: LocalizedFormatters.trackCount(tracks.count, locale: locale))
                .font(.caption)
                .foregroundStyle(.secondary)
        }
        .padding(.horizontal)
        .padding(.vertical, DesignTokens.Spacing.small)
    }
}

/// Catalog and technical details for one track, read from either the
/// persisted model or its transport snapshot.
struct TrackDetailPresentation: Equatable {
    let id: UUID
    let title: String
    let artist: String
    let album: String
    let genre: String?
    let year: Int?
    let format: String
    let duration: String
    let sampleRate: Double
    let bitDepth: Int
    let channels: Int
    let bitrate: Int?
    let fileSize: String

    init(track: Track) {
        id = track.id
        title = track.title
        artist = track.artist
        album = track.album
        genre = track.genre
        year = track.year
        format = track.audioFormat
        duration = track.formattedDuration
        sampleRate = track.sampleRate
        bitDepth = track.bitDepth
        channels = track.channels
        bitrate = track.bitrate
        fileSize = track.formattedFileSize
    }

    init(track: TrackEntity) {
        id = track.id
        title = track.title
        artist = track.artist
        album = track.album
        genre = track.genre
        year = track.year
        format = track.audioFormat
        duration = track.formattedDuration
        sampleRate = track.sampleRate
        bitDepth = track.bitDepth
        channels = track.channels
        bitrate = track.bitrate
        fileSize = track.formattedFileSize
    }

    func sampleRateText(locale: Locale) -> String {
        LocalizedFormatters.sampleRate(sampleRate, locale: locale)
    }

    var bitDepthText: String {
        String(localized: "\(bitDepth)-bit")
    }

    var channelsText: String {
        switch channels {
        case 1: String(localized: "Mono")
        case 2: String(localized: "Stereo")
        default: String(localized: "\(channels) channels")
        }
    }

    var bitrateText: String? {
        // The library stores bits per second, and 0 where the bitrate is unknown.
        guard let bitrate, bitrate > 0 else { return nil }
        return String(localized: "\((bitrate + 500) / 1000) kbps")
    }
}

/// Track details, presented as a sheet from the Library, Now Playing, and the
/// genre list.
struct TrackDetailView: View {
    private let details: TrackDetailPresentation
    @Environment(\.dismiss) private var dismiss
    @Environment(\.locale) private var locale

    init(track: Track) {
        details = TrackDetailPresentation(track: track)
    }

    init(track: TrackEntity) {
        details = TrackDetailPresentation(track: track)
    }

    init(details: TrackDetailPresentation) {
        self.details = details
    }

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    LazyArtworkView(trackId: details.id, size: 220, cornerRadius: 12)
                        .frame(maxWidth: .infinity)
                        .accessibilityHidden(true)
                }
                .listRowBackground(Color.clear)

                Section("Info") {
                    LabeledContent("Title", value: details.title)
                    LabeledContent("Artist", value: details.artist)
                    LabeledContent("Album", value: details.album)
                    if let genre = details.genre {
                        LabeledContent("Genre", value: genre)
                    }
                    if let year = details.year {
                        LabeledContent("Year", value: String(year))
                    }
                }

                Section("Technical Details") {
                    LabeledContent("Format", value: details.format)
                    LabeledContent("Duration", value: details.duration)
                    LabeledContent("Sample Rate", value: details.sampleRateText(locale: locale))
                    LabeledContent("Bit Depth", value: details.bitDepthText)
                    LabeledContent("Channels", value: details.channelsText)
                    if let bitrate = details.bitrateText {
                        LabeledContent("Bitrate", value: bitrate)
                    }
                    LabeledContent("File Size", value: details.fileSize)
                }
            }
            .navigationTitle("Track Details")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("Done") {
                        dismiss()
                    }
                }
            }
        }
    }
}

#Preview {
    TrackListView(tracks: [], searchText: .constant(""))
}
