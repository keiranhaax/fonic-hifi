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
    /// playlist, their loudness analyses and enrichment state, and any album
    /// or artist left without tracks together with its enrichment state. Only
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

        let mediaURLs = removedIDs.compactMap { id in tracksByID[id].map { (id, $0.url) } }

        let removal: TrackRecordRemoval
        do {
            removal = try modelContext.deleteTrackRecords(tracks, now: Date())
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
            albums=\(removal.pruned.albumIDs.count, privacy: .public) \
            artists=\(removal.pruned.artistIDs.count, privacy: .public) \
            retainedFiles=\(retainedFileTrackIDs.count, privacy: .public)
            """
        )
        return LibraryRemovalResult(
            removedTrackIDs: removedIDs,
            missingTrackIDs: missingIDs,
            updatedPlaylistIDs: removal.updatedPlaylistIDs,
            removedAlbumIDs: removal.pruned.albumIDs,
            removedArtistIDs: removal.pruned.artistIDs,
            retainedFileTrackIDs: retainedFileTrackIDs
        )
    }

    /// Deletes every album without tracks and every artist without tracks or
    /// albums, with their enrichment state. Used once to clear rows left
    /// behind before removals pruned them.
    ///
    /// Works through albums, then artists, in batches of `batchSize`. Each
    /// batch is checked against the store with one query per check, deleted
    /// and saved without suspending, and the sweep yields between batches so
    /// other calls on this actor are not held up on a large library. Because a
    /// batch is checked just before it is deleted, a track linked by a call
    /// that ran in between is respected.
    func sweepEmptyAlbumsAndArtists(batchSize: Int = 200) async throws -> EmptyCollectionPruneResult {
        try requireMutationAllowed()
        let effectiveBatchSize = max(1, batchSize)
        let context = ModelContext(modelContainer)
        context.autosaveEnabled = false
        var result = EmptyCollectionPruneResult()

        var albumDescriptor = FetchDescriptor<Album>(sortBy: [SortDescriptor(\.id)])
        albumDescriptor.propertiesToFetch = [\Album.id]
        let albumIDs = try context.fetch(albumDescriptor).map(\.id)
        for start in stride(from: 0, to: albumIDs.count, by: effectiveBatchSize) {
            await Task.yield()
            try Task.checkCancellation()
            let batch = Array(albumIDs[start ..< min(start + effectiveBatchSize, albumIDs.count)])
            result.albumIDs += try context.rollingBackOnError {
                let removed = try context.deleteAlbumsWithoutTracks(batch)
                if context.hasChanges { try context.saveOrRollback() }
                return removed
            }
        }

        // Artists come second, so an artist whose only albums were just
        // deleted qualifies.
        var artistDescriptor = FetchDescriptor<Artist>(sortBy: [SortDescriptor(\.id)])
        artistDescriptor.propertiesToFetch = [\Artist.id]
        let artistIDs = try context.fetch(artistDescriptor).map(\.id)
        for start in stride(from: 0, to: artistIDs.count, by: effectiveBatchSize) {
            await Task.yield()
            try Task.checkCancellation()
            let batch = Array(artistIDs[start ..< min(start + effectiveBatchSize, artistIDs.count)])
            result.artistIDs += try context.rollingBackOnError {
                let removed = try context.deleteArtistsWithoutTracksOrAlbums(batch)
                if context.hasChanges { try context.saveOrRollback() }
                return removed
            }
        }
        return result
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
                let stillReferenced = try modelContext.containsAny(
                    #Predicate<Track> { $0.url == sharedURL || $0.url == storedURL },
                    loading: \Track.id
                )
                guard !stillReferenced else { continue }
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

/// What `ModelContext.deleteTrackRecords` changed besides the tracks.
struct TrackRecordRemoval {
    var updatedPlaylistIDs: [UUID] = []
    var pruned = EmptyCollectionPruneResult()
}

extension ModelContext {
    /// Deletes track records with everything that refers to them: their IDs
    /// in playlists, their loudness analyses, their enrichment state, and
    /// albums and artists left empty. Never touches media files. The caller
    /// saves.
    func deleteTrackRecords(_ tracks: [Track], now: Date) throws -> TrackRecordRemoval {
        guard !tracks.isEmpty else { return TrackRecordRemoval() }
        let trackIDs = tracks.map(\.id)
        let trackIDSet = Set(trackIDs)
        let candidates = EmptyCollectionCandidates(tracks: tracks)
        var removal = TrackRecordRemoval()
        removal.updatedPlaylistIDs = try removePlaylistMembership(of: trackIDSet, now: now)
        for analysis in try fetch(
            FetchDescriptor<TrackLoudnessAnalysis>(predicate: #Predicate { trackIDs.contains($0.trackID) })
        ) {
            delete(analysis)
        }
        // Enrichment provenance is kept per track under "track:<id>".
        let enrichmentKeys = trackIDs.map { "track:" + $0.uuidString }
        for state in try fetch(
            FetchDescriptor<MetadataEnrichmentState>(predicate: #Predicate { enrichmentKeys.contains($0.key) })
        ) {
            delete(state)
        }
        for track in tracks {
            delete(track)
        }
        removal.pruned = try pruneEmptyAlbumsAndArtists(
            albumIDs: candidates.albumIDs,
            artistIDs: candidates.artistIDs,
            excludingTrackIDs: trackIDSet
        )
        return removal
    }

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
    /// is kept for that track, as is an artist that a remaining track names as
    /// its album artist.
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
            let hasLinkedTrack = try containsAny(#Predicate<Track> { track in
                track.albumRelation?.id == albumID && !excludedTrackIDs.contains(track.id)
            }, loading: \Track.id)
            guard !hasLinkedTrack else { continue }
            let title = album.title
            let hasUnlinkedTrack = try containsAny(#Predicate<Track> { track in
                track.albumRelation == nil && track.album == title && !excludedTrackIDs.contains(track.id)
            }, loading: \Track.id)
            guard !hasUnlinkedTrack else { continue }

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
            let hasLinkedTrack = try containsAny(#Predicate<Track> { track in
                track.artistRelation?.id == artistID && !excludedTrackIDs.contains(track.id)
            }, loading: \Track.id)
            guard !hasLinkedTrack else { continue }
            let hasLinkedAlbum = try containsAny(#Predicate<Album> { album in
                album.artistRelation?.id == artistID && !removedAlbumIDs.contains(album.id)
            }, loading: \Album.id)
            guard !hasLinkedAlbum else { continue }
            let name = artist.name
            let hasNamingTrack = try containsAny(#Predicate<Track> { track in
                !excludedTrackIDs.contains(track.id) &&
                    ((track.artistRelation == nil && track.artist == name) || track.albumArtist == name)
            }, loading: \Track.id)
            guard !hasNamingTrack else { continue }

            try deleteEnrichmentState(key: "artist:" + artistID.uuidString)
            delete(artist)
            result.artistIDs.append(artistID)
        }
        return result
    }

    /// Deletes the albums in `albumIDs` that no track links to or names by
    /// title, with their enrichment state. One query per check covers the
    /// whole batch. Used by the one-time sweep on a context without pending
    /// changes.
    func deleteAlbumsWithoutTracks(_ albumIDs: [UUID]) throws -> [UUID] {
        guard !albumIDs.isEmpty else { return [] }
        let albums = try fetch(FetchDescriptor<Album>(predicate: #Predicate { albumIDs.contains($0.id) }))
        var linkedDescriptor = FetchDescriptor<Track>(predicate: #Predicate { track in
            if let album = track.albumRelation { albumIDs.contains(album.id) } else { false }
        })
        linkedDescriptor.propertiesToFetch = [\Track.id, \Track.albumRelation]
        let linkedAlbumIDs = Set(try fetch(linkedDescriptor).compactMap { $0.albumRelation?.id })
        let titles = albums.map(\.title)
        var namingDescriptor = FetchDescriptor<Track>(predicate: #Predicate { track in
            track.albumRelation == nil && titles.contains(track.album)
        })
        namingDescriptor.propertiesToFetch = [\Track.id, \Track.album]
        let namedTitles = Set(try fetch(namingDescriptor).map(\.album))

        var removed: [UUID] = []
        for album in albums.sorted(by: { $0.id.uuidString < $1.id.uuidString })
            where !linkedAlbumIDs.contains(album.id) && !namedTitles.contains(album.title) {
            try deleteEnrichmentState(key: "album:" + album.id.uuidString)
            delete(album)
            removed.append(album.id)
        }
        return removed
    }

    /// Deletes the artists in `artistIDs` that no track or album links to and
    /// no track names as its artist (when unlinked) or album artist, with their
    /// enrichment state. One query per check covers the whole batch.
    func deleteArtistsWithoutTracksOrAlbums(_ artistIDs: [UUID]) throws -> [UUID] {
        guard !artistIDs.isEmpty else { return [] }
        let artists = try fetch(FetchDescriptor<Artist>(predicate: #Predicate { artistIDs.contains($0.id) }))
        var trackDescriptor = FetchDescriptor<Track>(predicate: #Predicate { track in
            if let artist = track.artistRelation { artistIDs.contains(artist.id) } else { false }
        })
        trackDescriptor.propertiesToFetch = [\Track.id, \Track.artistRelation]
        var linkedArtistIDs = Set(try fetch(trackDescriptor).compactMap { $0.artistRelation?.id })
        var albumDescriptor = FetchDescriptor<Album>(predicate: #Predicate { album in
            if let artist = album.artistRelation { artistIDs.contains(artist.id) } else { false }
        })
        albumDescriptor.propertiesToFetch = [\Album.id, \Album.artistRelation]
        linkedArtistIDs.formUnion(try fetch(albumDescriptor).compactMap { $0.artistRelation?.id })
        let names = artists.map(\.name)
        var unlinkedDescriptor = FetchDescriptor<Track>(predicate: #Predicate { track in
            track.artistRelation == nil && names.contains(track.artist)
        })
        unlinkedDescriptor.propertiesToFetch = [\Track.id, \Track.artist]
        var namedArtists = Set(try fetch(unlinkedDescriptor).map(\.artist))
        var albumArtistDescriptor = FetchDescriptor<Track>(predicate: #Predicate { track in
            if let albumArtist = track.albumArtist { names.contains(albumArtist) } else { false }
        })
        albumArtistDescriptor.propertiesToFetch = [\Track.id, \Track.albumArtist]
        namedArtists.formUnion(try fetch(albumArtistDescriptor).compactMap(\.albumArtist))

        var removed: [UUID] = []
        for artist in artists.sorted(by: { $0.id.uuidString < $1.id.uuidString })
            where !linkedArtistIDs.contains(artist.id) && !namedArtists.contains(artist.name) {
            try deleteEnrichmentState(key: "artist:" + artist.id.uuidString)
            delete(artist)
            removed.append(artist.id)
        }
        return removed
    }

    /// Whether any row matches. This decides deletes, so it fetches rather
    /// than counts and sets no fetch limit: after a failed save and rollback
    /// fetchCount can keep counting the discarded rows, and with pending
    /// relationship changes a limit of 1 can be filled by a stored row that is
    /// moving away while the row that stays goes unseen. Only `idKeyPath`
    /// loads.
    func containsAny<Model: PersistentModel>(
        _ predicate: Predicate<Model>,
        loading idKeyPath: PartialKeyPath<Model>
    ) throws -> Bool {
        var descriptor = FetchDescriptor<Model>(predicate: predicate)
        descriptor.propertiesToFetch = [idKeyPath]
        return try !fetch(descriptor).isEmpty
    }

    private func deleteEnrichmentState(key: String) throws {
        for state in try fetch(FetchDescriptor<MetadataEnrichmentState>(predicate: #Predicate { $0.key == key })) {
            delete(state)
        }
    }
}
