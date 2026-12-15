import SwiftUI

struct MetadataEnrichmentReviewView: View {
    @ObservedObject var service: MetadataEnrichmentService
    let enabled: Bool
    /// False until this screen's first refresh has returned. Until then an
    /// empty list means "not loaded yet", not "nothing to review".
    @State private var hasLoaded = false
    @State private var pendingRejection: MetadataEnrichmentService.ReviewItem?
    @State private var removingDownloads = false

    var body: some View {
        List {
            Section {
                Text("""
                Check the artist and edition before accepting a match. Existing information and embedded artwork are preserved.
                Removing downloads keeps any values you edited afterward.
                """)
                    .font(.callout)
            } footer: {
                if let reason = unavailableActionsReason {
                    Text(reason)
                }
            }
            if service.isRunning {
                ProgressView("Checking artwork and details…")
            }
            if !service.status.isEmpty { Text(service.status).font(.caption).foregroundStyle(.secondary) }
            if service.reviewItems.isEmpty {
                if hasLoaded {
                    ContentUnavailableView(
                        "Nothing to Review",
                        systemImage: "photo.on.rectangle",
                        description: Text("Artists and albums appear here once your library has artist and album names to look up.")
                    )
                } else {
                    ProgressView()
                        .frame(maxWidth: .infinity)
                }
            } else {
                if !service.reviewItems.contains(where: { $0.group == .needsReview }) {
                    Section(groupTitle(.needsReview)) {
                        Text("No matches are waiting for review.")
                            .foregroundStyle(.secondary)
                    }
                }
                let groupStarts = groupStartIDs
                ForEach(service.reviewItems) { item in
                    Section {
                        rows(for: item)
                    } header: {
                        if let group = groupStarts[item.id] {
                            Text(groupTitle(group))
                        }
                    }
                }
            }
            Section("Sources") {
                if let url = URL(string: "https://music.apple.com/") { Link("Apple Music — catalog details and artwork", destination: url) }
                if let url = URL(string: "https://www.theaudiodb.com/docs_terms_of_use.php") { Link("TheAudioDB — data and artwork", destination: url) }
                if let url = URL(string: "https://musicbrainz.org/doc/About/Data_License") { Link("MusicBrainz — core metadata (CC0)", destination: url) }
                if let url = URL(string: "https://musicbrainz.org/doc/Cover_Art_Archive") { Link("Cover Art Archive — artwork rights", destination: url) }
                Text("Images remain subject to their owners’ rights. Source attribution is retained with downloads.")
                    .font(.caption).foregroundStyle(.secondary)
            }
        }
        .navigationTitle("Artwork & Details")
        .confirmationDialog(
            removingDownloads ? "Remove downloaded details?" : "Reject this match?",
            isPresented: Binding(get: { pendingRejection != nil }, set: { if !$0 { pendingRejection = nil } }),
            titleVisibility: .visible,
            presenting: pendingRejection
        ) { item in
            Button(removingDownloads ? "Remove Downloaded Details" : "Reject This Match", role: .destructive) {
                let remove = removingDownloads
                Task { await service.reject(item, removeDownloads: remove) }
            }
            .disabled(service.isRunning)
        } message: { _ in
            if removingDownloads {
                Text("Downloaded details will be removed. Later edits stay. These matches won’t be suggested again.")
            } else {
                Text("This match won’t be suggested again.")
            }
        }
        .task {
            await service.refreshReviewItems()
            hasLoaded = true
        }
    }

    @ViewBuilder
    private func rows(for item: MetadataEnrichmentService.ReviewItem) -> some View {
        Text(item.target.kind == .artist ? item.target.artist : item.target.title).font(.headline)
        if item.target.kind == .album { Text(item.target.artist).foregroundStyle(.secondary) }
        if let candidate = item.candidate {
            Text("Suggested match").font(.caption).foregroundStyle(.secondary)
            Text(candidate.record[item.target.kind == .artist ? "strArtist" : "strAlbum"] ?? "")
            if item.target.kind == .album, let artist = candidate.record["strArtist"] { Text(artist).font(.subheadline) }
            if let year = candidate.record.integer("intYearReleased") { Text(String(year)).font(.caption) }
            if let country = candidate.record["strCountry"] { Text(country).font(.caption) }
            if let label = candidate.record["strLabel"] { Text(label).font(.caption) }
            if let url = candidate.sourceURL { Link("View source on \(candidate.source)", destination: url) }
            Button("Use This Match") { Task { await service.confirm(item) } }
                .disabled(!enabled || service.isRunning)
            Button("Reject This Match", role: .destructive) {
                removingDownloads = false
                pendingRejection = item
            }
            .disabled(service.isRunning)
        } else if item.target.downloadedSources.isEmpty {
            Text("No accepted download. A reliable match may need more identifying information.")
                .font(.caption).foregroundStyle(.secondary)
        }
        if !item.target.downloadedSources.isEmpty {
            Text("Sources: \(Set(item.target.downloadedSources.values).sorted().joined(separator: ", "))")
                .font(.caption).foregroundStyle(.secondary)
            Button("Remove Downloaded Details", role: .destructive) {
                removingDownloads = true
                pendingRejection = item
            }
            .disabled(service.isRunning)
        }
        Button("Check Again") { service.retry(item.target) }
            .disabled(!enabled || service.isRunning)
    }

    /// Why accepting and checking again are greyed out, when they are.
    private var unavailableActionsReason: LocalizedStringKey? {
        if !enabled {
            return "Turn on “Automatically find artwork & details” in Settings to accept matches or check again."
        }
        if service.isRunning {
            return "You can accept matches and check again when the current check finishes."
        }
        return nil
    }

    /// The first item of each group carries the group's heading.
    private var groupStartIDs: [String: MetadataReviewGroup] {
        var seen: Set<MetadataReviewGroup> = []
        var starts: [String: MetadataReviewGroup] = [:]
        for item in service.reviewItems where seen.insert(item.group).inserted {
            starts[item.id] = item.group
        }
        return starts
    }

    private func groupTitle(_ group: MetadataReviewGroup) -> LocalizedStringKey {
        switch group {
        case .needsReview: "Needs Review"
        case .downloaded: "Downloaded Details"
        case .unmatched: "No Match Yet"
        }
    }
}
