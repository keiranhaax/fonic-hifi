//
//  TrackDataActor+LibraryRemoval.swift
//  Fonic HiFi
//

import Foundation
import OSLog
import SwiftData

private let libraryRemovalLogger = Log.logger(.dataTrackActor)

/// What a library removal changed, as Sendable identifiers, so callers can
/// update the queue, the widget and open lists without refetching.
public struct LibraryRemovalResult: Equatable, Sendable {
    /// Tracks whose records were removed, in the order they were requested.
    public let removedTrackIDs: [UUID]
    /// Requested tracks that no longer existed when the removal ran.
    public let missingTrackIDs: [UUID]
    /// Playlists that lost at least one of the removed tracks.
    public let updatedPlaylistIDs: [UUID]
    /// Albums and artists deleted because their last track left.
    public let removedAlbumIDs: [UUID]
    public let removedArtistIDs: [UUID]
    /// Removed tracks whose managed media file could not be deleted. Their
    /// records are gone; the files stay in the library folder.
    public let retainedFileTrackIDs: [UUID]

    public init(
        removedTrackIDs: [UUID] = [],
        missingTrackIDs: [UUID] = [],
        updatedPlaylistIDs: [UUID] = [],
        removedAlbumIDs: [UUID] = [],
        removedArtistIDs: [UUID] = [],
        retainedFileTrackIDs: [UUID] = []
    ) {
        self.removedTrackIDs = removedTrackIDs
        self.missingTrackIDs = missingTrackIDs
        self.updatedPlaylistIDs = updatedPlaylistIDs
        self.removedAlbumIDs = removedAlbumIDs
        self.removedArtistIDs = removedArtistIDs
        self.retainedFileTrackIDs = retainedFileTrackIDs
    }
}

/// Albums and artists deleted by `ModelContext.pruneEmptyAlbumsAndArtists`.
struct EmptyCollectionPruneResult: Equatable, Sendable {
    var albumIDs: [UUID] = []
    var artistIDs: [UUID] = []

    var isEmpty: Bool { albumIDs.isEmpty && artistIDs.isEmpty }
}

extension TrackDataActor {
    /// Removes tracks from the library. Call this only for an explicit user
    /// request: it deletes the managed media files.
    ///
    /// One transaction removes the track records, their IDs from every
    /// playlist, their loudness analyses, and any album or artist left without
    /// tracks together with that album's or artist's enrichment state. Only
    /// after that save succeeds are the managed copies under Documents/Music
    /// deleted, so a failed save never leaves a record without its file. Files
    /// outside the managed folder, or still referenced by another record, are
    /// never touched. Listening history is kept.
    public func removeTracksFromLibrary(
        trackIDs: [UUID],
        documentsDirectory: URL? = nil
    ) throws -> LibraryRemovalResult {
        try requireMutationAllowed()
        var seen = Set<UUID>()
        let requestedIDs = trackIDs.filter { seen.insert($0).inserted }
        guard !requestedIDs.isEmpty else { return LibraryRemovalResult() }

        let tracks: [Track]
        do {
            tracks = try modelContext.fetch(
                FetchDescriptor<Track>(predicate: #Predicate { requestedIDs.contains($0.id) })
            )
        } catch {
            throw TrackDataError.fetchFailed(error)
        }
        let tracksByID = Dictionary(tracks.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        let removedIDs = requestedIDs.filter { tracksByID[$0] != nil }
        let missingIDs = requestedIDs.filter { tracksByID[$0] == nil }
        guard !removedIDs.isEmpty else {
            return LibraryRemovalResult(missingTrackIDs: missingIDs)
        }

        let removedSet = Set(removedIDs)
        let mediaURLs = removedIDs.compactMap { id in tracksByID[id].map { (id, $0.url) } }
        let candidates = EmptyCollectionCandidates(tracks: tracks)

        let updatedPlaylistIDs: [UUID]
        let pruned: EmptyCollectionPruneResult
        do {
            updatedPlaylistIDs = try modelContext.removePlaylistMembership(of: removedSet, now: Date())
            for analysis in try modelContext.fetch(
                FetchDescriptor<TrackLoudnessAnalysis>(predicate: #Predicate { removedIDs.contains($0.trackID) })
            ) {
                modelContext.delete(analysis)
            }
            for track in tracks {
                modelContext.delete(track)
            }
            pruned = try modelContext.pruneEmptyAlbumsAndArtists(
                albumIDs: candidates.albumIDs,
                artistIDs: candidates.artistIDs,
                excludingTrackIDs: removedSet
            )
            try modelContext.saveOrRollback()
        } catch {
            modelContext.rollback()
            libraryRemovalLogger.error("Failed to remove tracks from the library: \(error.localizedDescription, privacy: .private)")
            throw TrackDataError.deleteFailed(error)
        }

        let retainedFileTrackIDs = deleteManagedMedia(mediaURLs, documentsDirectory: documentsDirectory)
        libraryRemovalLogger.info(
            """
            Removed tracks from the library \
            tracks=\(removedIDs.count, privacy: .public) \
            albums=\(pruned.albumIDs.count, privacy: .public) \
            artists=\(pruned.artistIDs.count, privacy: .public) \
            retainedFiles=\(retainedFileTrackIDs.count, privacy: .public)
            """
        )
        return LibraryRemovalResult(
            removedTrackIDs: removedIDs,
            missingTrackIDs: missingIDs,
            updatedPlaylistIDs: updatedPlaylistIDs,
            removedAlbumIDs: pruned.albumIDs,
            removedArtistIDs: pruned.artistIDs,
            retainedFileTrackIDs: retainedFileTrackIDs
        )
    }

    /// Deletes the managed copies of removed tracks. Returns the tracks whose
    /// file is still present afterwards.
    private func deleteManagedMedia(_ media: [(UUID, URL)], documentsDirectory: URL?) -> [UUID] {
        let fileManager = FileManager.default
        guard let documents = documentsDirectory
            ?? fileManager.urls(for: .documentDirectory, in: .userDomainMask).first
        else {
            return []
        }
        let managedRoot = FileSystemService.managedMediaRoot(for: documents)
        var retained: [UUID] = []
        for (trackID, storedURL) in media {
            let fileURL = (ManagedMediaURLResolver.resolveAvailableURL(storedURL, documentsDirectory: documents) ?? storedURL)
                .standardizedFileURL
            guard fileURL.isFileURL,
                  FileSystemService.isLibraryManaged(fileURL, under: documents),
                  fileURL.resolvingSymlinksInPath() != managedRoot.resolvingSymlinksInPath(),
                  (try? fileURL.resourceValues(forKeys: [.isRegularFileKey]))?.isRegularFile == true
            else {
                continue
            }
            do {
                let sharedURL = fileURL
                let stillReferenced = try modelContext.fetchCount(
                    FetchDescriptor<Track>(predicate: #Predicate { $0.url == sharedURL || $0.url == storedURL })
                )
                guard stillReferenced == 0 else { continue }
                try fileManager.removeItem(at: fileURL)
            } catch {
                retained.append(trackID)
                libraryRemovalLogger.error("Could not delete a removed track's media file: \(error.localizedDescription, privacy: .private)")
            }
        }
        return retained
    }
}

/// The albums and artists that may become empty when `tracks` leave them.
struct EmptyCollectionCandidates {
    var albumIDs: Set<UUID> = []
    var artistIDs: Set<UUID> = []

    init() {}

    init(tracks: [Track]) {
        for track in tracks {
            insert(track)
        }
    }

    mutating func insert(_ track: Track) {
        if let album = track.albumRelation {
            albumIDs.insert(album.id)
            if let albumArtist = album.artistRelation {
                artistIDs.insert(albumArtist.id)
            }
        }
        if let artist = track.artistRelation {
            artistIDs.insert(artist.id)
        }
    }
}

extension ModelContext {
    /// Removes `trackIDs` from every playlist's ordered IDs and membership.
    /// Returns the playlists that changed.
    func removePlaylistMembership(of trackIDs: Set<UUID>, now: Date) throws -> [UUID] {
        guard !trackIDs.isEmpty else { return [] }
        var updated: [UUID] = []
        for playlist in try fetch(FetchDescriptor<Playlist>(sortBy: [SortDescriptor(\.id)])) {
            let hadOrderedID = playlist.trackIds.contains(where: trackIDs.contains)
            let hadMember = playlist.tracks.contains { trackIDs.contains($0.id) }
            guard hadOrderedID || hadMember else { continue }
            playlist.trackIds.removeAll(where: trackIDs.contains)
            playlist.tracks.removeAll { trackIDs.contains($0.id) }
            playlist.dateModified = now
            updated.append(playlist.id)
        }
        return updated
    }

    /// Deletes each candidate album with no remaining track, then each
    /// candidate artist (including the deleted albums' artists) with no
    /// remaining track or album, together with their enrichment state. Runs in
    /// the caller's transaction: pending deletes and relationship changes in
    /// this context count, and `excludedTrackIDs` are treated as gone. An
    /// album or artist still named by a track that predates relationship links
    /// is kept for that track.
    func pruneEmptyAlbumsAndArtists(
        albumIDs: Set<UUID>,
        artistIDs: Set<UUID>,
        excludingTrackIDs excludedTrackIDs: Set<UUID> = []
    ) throws -> EmptyCollectionPruneResult {
        var result = EmptyCollectionPruneResult()
        var artistCandidates = artistIDs
        let excludedTrackIDs = Array(excludedTrackIDs)

        for albumID in albumIDs.sorted(by: { $0.uuidString < $1.uuidString }) {
            var albumDescriptor = FetchDescriptor<Album>(predicate: #Predicate { $0.id == albumID })
            albumDescriptor.fetchLimit = 1
            guard let album = try fetch(albumDescriptor).first else { continue }
            let linkedTracks = try fetchCount(FetchDescriptor<Track>(predicate: #Predicate { track in
                track.albumRelation?.id == albumID && !excludedTrackIDs.contains(track.id)
            }))
            guard linkedTracks == 0 else { continue }
            let title = album.title
            let unlinkedTracks = try fetchCount(FetchDescriptor<Track>(predicate: #Predicate { track in
                track.albumRelation == nil && track.album == title && !excludedTrackIDs.contains(track.id)
            }))
            guard unlinkedTracks == 0 else { continue }

            if let artistID = album.artistRelation?.id {
                artistCandidates.insert(artistID)
            }
            try deleteEnrichmentState(key: "album:" + albumID.uuidString)
            delete(album)
            result.albumIDs.append(albumID)
        }

        let removedAlbumIDs = result.albumIDs
        for artistID in artistCandidates.sorted(by: { $0.uuidString < $1.uuidString }) {
            var artistDescriptor = FetchDescriptor<Artist>(predicate: #Predicate { $0.id == artistID })
            artistDescriptor.fetchLimit = 1
            guard let artist = try fetch(artistDescriptor).first else { continue }
            let linkedTracks = try fetchCount(FetchDescriptor<Track>(predicate: #Predicate { track in
                track.artistRelation?.id == artistID && !excludedTrackIDs.contains(track.id)
            }))
            guard linkedTracks == 0 else { continue }
            let linkedAlbums = try fetchCount(FetchDescriptor<Album>(predicate: #Predicate { album in
                album.artistRelation?.id == artistID && !removedAlbumIDs.contains(album.id)
            }))
            guard linkedAlbums == 0 else { continue }
            let name = artist.name
            let unlinkedTracks = try fetchCount(FetchDescriptor<Track>(predicate: #Predicate { track in
                track.artistRelation == nil && track.artist == name && !excludedTrackIDs.contains(track.id)
            }))
            guard unlinkedTracks == 0 else { continue }

            try deleteEnrichmentState(key: "artist:" + artistID.uuidString)
            delete(artist)
            result.artistIDs.append(artistID)
        }
        return result
    }

    private func deleteEnrichmentState(key: String) throws {
        for state in try fetch(FetchDescriptor<MetadataEnrichmentState>(predicate: #Predicate { $0.key == key })) {
            delete(state)
        }
    }
}
