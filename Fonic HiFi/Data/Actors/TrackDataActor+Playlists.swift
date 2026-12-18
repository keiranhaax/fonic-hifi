//
//  TrackDataActor+Playlists.swift
//  Fonic HiFi
//

import Foundation
import SwiftData

struct PlaylistTrackSnapshot: Identifiable, Equatable, Sendable {
    let id: UUID
    let title: String
    let artist: String
    let album: String
    let duration: TimeInterval
}

struct PlaylistMutationSnapshot: Equatable, Sendable {
    let id: UUID
    let name: String
    let playlistDescription: String?
    let isSmart: Bool
    let tracks: [PlaylistTrackSnapshot]
}

struct PlaylistEditorState: Equatable, Sendable {
    let playlist: PlaylistMutationSnapshot
    let libraryTracks: [PlaylistTrackSnapshot]

    var availableTracks: [PlaylistTrackSnapshot] {
        let existingIDs = Set(playlist.tracks.map(\.id))
        return libraryTracks.filter { !existingIDs.contains($0.id) }
    }
}

private struct SmartPlaylistTrackMatch {
    let id: UUID
    let dateAdded: Date
    let dateModified: Date
    let title: String
    let artist: String
    let album: String
    let duration: TimeInterval
    let playCount: Int
    let rating: Int
    let sampleRate: Double
}

protocol PlaylistMutationStore: Sendable {
    func createPlaylist(
        name: String,
        description: String?,
        isSmart: Bool
    ) async throws -> PlaylistMutationSnapshot

    func playlistEditorState(playlistID: UUID) async throws -> PlaylistEditorState

    /// Renames a static or smart playlist. The name is trimmed and must not be empty.
    func renamePlaylist(playlistID: UUID, to name: String) async throws -> PlaylistMutationSnapshot

    /// Deletes the playlist itself. Its tracks stay in the library.
    func deletePlaylist(playlistID: UUID) async throws

    /// The playlist and its ordered tracks, without the library list.
    func playlistSnapshot(playlistID: UUID) async throws -> PlaylistMutationSnapshot

    /// The library tracks a picker offers, by title then artist. Load it when
    /// the picker opens rather than after every mutation.
    func playlistCandidateTracks() async throws -> [PlaylistTrackSnapshot]

    /// Adds tracks and returns only the playlist.
    func addTracks(_ trackIDs: [UUID], toPlaylist playlistID: UUID) async throws -> PlaylistMutationSnapshot

    /// Removes tracks and returns only the playlist.
    func removeTracks(_ trackIDs: [UUID], fromPlaylist playlistID: UUID) async throws -> PlaylistMutationSnapshot

    /// Moves `trackIDs`, in their current playlist order, to sit just before
    /// `anchorTrackID`, or at the end when it is nil. Rows are named by ID, so
    /// a removal that lands between the user's gesture and the save cannot
    /// make the move hit the wrong row. Throws `invalidMove` when a named
    /// track is no longer in the playlist.
    func moveTracks(
        _ trackIDs: [UUID],
        inPlaylist playlistID: UUID,
        before anchorTrackID: UUID?
    ) async throws -> PlaylistMutationSnapshot

    // The editor-state variants below also reload the picker's library list.
    // They remain for existing callers.

    func addTracks(
        trackIDs: [UUID],
        toPlaylist playlistID: UUID
    ) async throws -> PlaylistEditorState

    func removeTracks(
        trackIDs: [UUID],
        fromPlaylist playlistID: UUID
    ) async throws -> PlaylistEditorState

    func movePlaylistTracks(
        playlistID: UUID,
        fromOffsets: [Int],
        toOffset: Int
    ) async throws -> PlaylistEditorState
}

extension TrackDataActor: PlaylistMutationStore {
    func createPlaylist(
        name: String,
        description: String?,
        isSmart: Bool
    ) async throws -> PlaylistMutationSnapshot {
        try requireMutationAllowed()
        let normalizedName = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !normalizedName.isEmpty else {
            throw PlaylistMutationError.emptyName
        }

        let normalizedDescription = description?
            .trimmingCharacters(in: .whitespacesAndNewlines)
        let playlist = Playlist(
            name: normalizedName,
            playlistDescription: normalizedDescription?.isEmpty == true ? nil : normalizedDescription,
            type: isSmart ? .smart : .static
        )
        modelContext.insert(playlist)

        try savePlaylistMutation(operation: "create")
        return makePlaylistSnapshot(playlist)
    }

    func playlistEditorState(playlistID: UUID) async throws -> PlaylistEditorState {
        let playlist = try resolvePlaylist(with: playlistID)
        return try await makePlaylistEditorState(makePlaylistSnapshot(playlist))
    }

    func renamePlaylist(playlistID: UUID, to name: String) async throws -> PlaylistMutationSnapshot {
        try requireMutationAllowed()
        let normalizedName = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !normalizedName.isEmpty else {
            throw PlaylistMutationError.emptyName
        }
        let playlist = try resolvePlaylist(with: playlistID)
        guard playlist.name != normalizedName else {
            return makePlaylistSnapshot(playlist)
        }

        playlist.name = normalizedName
        playlist.dateModified = Date()
        try savePlaylistMutation(operation: "rename playlist")
        return makePlaylistSnapshot(playlist)
    }

    func deletePlaylist(playlistID: UUID) async throws {
        try requireMutationAllowed()
        let playlist = try resolvePlaylist(with: playlistID)
        // Membership is a nullify relationship, so the tracks stay in the library.
        modelContext.delete(playlist)
        try savePlaylistMutation(operation: "delete playlist")
    }

    func playlistSnapshot(playlistID: UUID) async throws -> PlaylistMutationSnapshot {
        makePlaylistSnapshot(try resolvePlaylist(with: playlistID))
    }

    func playlistCandidateTracks() async throws -> [PlaylistTrackSnapshot] {
        // Five columns on a throwaway context: no artwork, and nothing kept in
        // the actor's long-lived context.
        let context = ModelContext(modelContainer)
        context.autosaveEnabled = false
        var descriptor = FetchDescriptor<Track>(
            sortBy: [
                SortDescriptor(\Track.title),
                SortDescriptor(\Track.artist),
            ]
        )
        descriptor.propertiesToFetch = [\Track.id, \Track.title, \Track.artist, \Track.album, \Track.duration]
        do {
            return try context.fetch(descriptor).map(makeTrackSnapshot)
        } catch {
            throw PlaylistMutationError.persistenceFailure(
                operation: "load library tracks",
                reason: error.localizedDescription
            )
        }
    }

    func addTracks(_ trackIDs: [UUID], toPlaylist playlistID: UUID) async throws -> PlaylistMutationSnapshot {
        try requireMutationAllowed()
        let playlist = try resolveStaticPlaylist(with: playlistID)
        let requestedIDs = trackIDs.reduce(into: [UUID]()) { result, trackID in
            if !result.contains(trackID) {
                result.append(trackID)
            }
        }

        guard !requestedIDs.isEmpty else {
            return makePlaylistSnapshot(playlist)
        }

        let tracks = try resolveTracks(with: requestedIDs)
        let tracksByID = Dictionary(uniqueKeysWithValues: tracks.map { ($0.id, $0) })
        if let missingID = requestedIDs.first(where: { tracksByID[$0] == nil }) {
            throw PlaylistMutationError.trackNotFound(missingID)
        }
        var didChange = false

        for trackID in requestedIDs {
            guard let track = tracksByID[trackID] else {
                throw PlaylistMutationError.trackNotFound(trackID)
            }
            if !playlist.trackIds.contains(trackID) {
                playlist.trackIds.append(trackID)
                didChange = true
            }
            if !playlist.tracks.contains(where: { $0.id == trackID }) {
                playlist.tracks.append(track)
                didChange = true
            }
        }

        guard didChange else {
            return makePlaylistSnapshot(playlist)
        }
        playlist.dateModified = Date()

        try savePlaylistMutation(operation: "add tracks")
        return makePlaylistSnapshot(playlist)
    }

    func removeTracks(_ trackIDs: [UUID], fromPlaylist playlistID: UUID) async throws -> PlaylistMutationSnapshot {
        try requireMutationAllowed()
        let playlist = try resolveStaticPlaylist(with: playlistID)
        let removedIDs = Set(trackIDs)
        guard !removedIDs.isEmpty, playlist.trackIds.contains(where: removedIDs.contains) else {
            return makePlaylistSnapshot(playlist)
        }

        playlist.trackIds.removeAll(where: removedIDs.contains)
        playlist.tracks.removeAll { removedIDs.contains($0.id) }
        playlist.dateModified = Date()

        try savePlaylistMutation(operation: "remove tracks")
        return makePlaylistSnapshot(playlist)
    }

    func moveTracks(
        _ trackIDs: [UUID],
        inPlaylist playlistID: UUID,
        before anchorTrackID: UUID?
    ) async throws -> PlaylistMutationSnapshot {
        try requireMutationAllowed()
        let playlist = try resolveStaticPlaylist(with: playlistID)
        let movedIDs = Set(trackIDs)
        guard !movedIDs.isEmpty else {
            return makePlaylistSnapshot(playlist)
        }
        let current = playlist.trackIds
        let anchorIndex: Int
        if let anchorTrackID {
            guard let index = current.firstIndex(of: anchorTrackID) else {
                throw PlaylistMutationError.invalidMove
            }
            anchorIndex = index
        } else {
            anchorIndex = current.endIndex
        }
        guard movedIDs.allSatisfy(current.contains) else {
            throw PlaylistMutationError.invalidMove
        }

        // The same result as SwiftUI's move(fromOffsets:toOffset:) with the
        // destination at the anchor's position.
        let moved = current.filter(movedIDs.contains)
        let before = current[..<anchorIndex].filter { !movedIDs.contains($0) }
        let after = current[anchorIndex...].filter { !movedIDs.contains($0) }
        let reordered = before + moved + after
        guard reordered != current else {
            return makePlaylistSnapshot(playlist)
        }

        playlist.trackIds = reordered
        playlist.dateModified = Date()
        try savePlaylistMutation(operation: "reorder tracks")
        return makePlaylistSnapshot(playlist)
    }

    func smartPlaylistTrackIDs(playlistID: UUID) throws -> [UUID] {
        let playlist = try resolvePlaylist(with: playlistID)
        guard playlist.isSmart else { return playlist.trackIds }

        let now = Date()
        let rules = playlist.smartFilters
        var matches: [SmartPlaylistTrackMatch] = []

        // Only the columns rules and sort orders read, on a throwaway context,
        // so the scan never loads artwork or fills the actor's context.
        let context = ModelContext(modelContainer)
        context.autosaveEnabled = false
        var descriptor = FetchDescriptor<Track>(
            sortBy: [SortDescriptor(\Track.dateAdded, order: .reverse)]
        )
        descriptor.propertiesToFetch = [
            \Track.id, \Track.dateAdded, \Track.dateModified, \Track.title, \Track.artist, \Track.album,
            \Track.genre, \Track.year, \Track.duration, \Track.playCount, \Track.rating, \Track.lastPlayed,
            \Track.audioFormat, \Track.sampleRate, \Track.bitDepth, \Track.isLossless, \Track.isFavorite,
            \Track.fileSize,
        ]
        do {
            try Task.checkCancellation()
            try context.enumerate(descriptor, batchSize: 500) { track in
                try Task.checkCancellation()
                guard matchesSmartFilters(track: track, rules: rules, now: now) else { return }
                matches.append(SmartPlaylistTrackMatch(
                    id: track.id,
                    dateAdded: track.dateAdded,
                    dateModified: track.dateModified,
                    title: track.title,
                    artist: track.artist,
                    album: track.album,
                    duration: track.duration,
                    playCount: track.playCount,
                    rating: track.rating ?? 0,
                    sampleRate: track.sampleRate
                ))
            }
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            throw PlaylistMutationError.persistenceFailure(
                operation: "load smart playlist",
                reason: error.localizedDescription
            )
        }

        let ordered = sortSmartPlaylistMatches(matches, order: playlist.sortOrder)
        if let maxTracks = playlist.maxTracks, maxTracks > 0 {
            return ordered.prefix(maxTracks).map(\.id)
        }
        return ordered.map(\.id)
    }

    func addTracks(
        trackIDs: [UUID],
        toPlaylist playlistID: UUID
    ) async throws -> PlaylistEditorState {
        let playlist = try await addTracks(trackIDs, toPlaylist: playlistID)
        return try await makePlaylistEditorState(playlist)
    }

    func removeTracks(
        trackIDs: [UUID],
        fromPlaylist playlistID: UUID
    ) async throws -> PlaylistEditorState {
        let playlist = try await removeTracks(trackIDs, fromPlaylist: playlistID)
        return try await makePlaylistEditorState(playlist)
    }

    func movePlaylistTracks(
        playlistID: UUID,
        fromOffsets: [Int],
        toOffset: Int
    ) async throws -> PlaylistEditorState {
        try requireMutationAllowed()
        let playlist = try resolveStaticPlaylist(with: playlistID)
        let offsets = Array(Set(fromOffsets)).sorted()

        guard !offsets.isEmpty else {
            return try await makePlaylistEditorState(makePlaylistSnapshot(playlist))
        }
        guard
            offsets.allSatisfy(playlist.trackIds.indices.contains),
            (0 ... playlist.trackIds.count).contains(toOffset)
        else {
            throw PlaylistMutationError.invalidMove
        }

        let movedIDs = offsets.map { playlist.trackIds[$0] }
        for offset in offsets.reversed() {
            playlist.trackIds.remove(at: offset)
        }

        let removedBeforeDestination = offsets.filter { $0 < toOffset }.count
        let insertionIndex = toOffset - removedBeforeDestination
        playlist.trackIds.insert(contentsOf: movedIDs, at: insertionIndex)
        playlist.dateModified = Date()

        try savePlaylistMutation(operation: "reorder tracks")
        return try await makePlaylistEditorState(makePlaylistSnapshot(playlist))
    }

    private func resolvePlaylist(with id: UUID) throws -> Playlist {
        var descriptor = FetchDescriptor<Playlist>(
            predicate: #Predicate<Playlist> { playlist in
                playlist.id == id
            }
        )
        descriptor.fetchLimit = 1

        do {
            guard let playlist = try modelContext.fetch(descriptor).first else {
                throw PlaylistMutationError.playlistNotFound(id)
            }
            return playlist
        } catch let error as PlaylistMutationError {
            throw error
        } catch {
            throw PlaylistMutationError.persistenceFailure(
                operation: "fetch playlist",
                reason: error.localizedDescription
            )
        }
    }

    private func resolveStaticPlaylist(with id: UUID) throws -> Playlist {
        let playlist = try resolvePlaylist(with: id)
        guard playlist.type == .static else {
            throw PlaylistMutationError.smartPlaylistIsReadOnly
        }
        return playlist
    }

    private func resolveTracks(with ids: [UUID], in context: ModelContext? = nil) throws -> [Track] {
        let descriptor = FetchDescriptor<Track>(
            predicate: #Predicate<Track> { track in
                ids.contains(track.id)
            }
        )

        do {
            return try (context ?? modelContext).fetch(descriptor)
        } catch {
            throw PlaylistMutationError.persistenceFailure(
                operation: "fetch tracks",
                reason: error.localizedDescription
            )
        }
    }

    private func sortSmartPlaylistMatches(
        _ matches: [SmartPlaylistTrackMatch],
        order: PlaylistSortOrder
    ) -> [SmartPlaylistTrackMatch] {
        switch order {
        case .manual:
            matches
        case .dateAdded:
            matches.sorted { $0.dateAdded > $1.dateAdded }
        case .dateModified:
            matches.sorted { $0.dateModified > $1.dateModified }
        case .title:
            matches.sorted { $0.title.localizedCaseInsensitiveCompare($1.title) == .orderedAscending }
        case .artist:
            matches.sorted { $0.artist.localizedCaseInsensitiveCompare($1.artist) == .orderedAscending }
        case .album:
            matches.sorted { $0.album.localizedCaseInsensitiveCompare($1.album) == .orderedAscending }
        case .duration:
            matches.sorted { $0.duration > $1.duration }
        case .playCount:
            matches.sorted { $0.playCount > $1.playCount }
        case .rating:
            matches.sorted { $0.rating > $1.rating }
        case .sampleRate:
            matches.sorted { $0.sampleRate > $1.sampleRate }
        case .random:
            matches.shuffled()
        }
    }

    private func matchesSmartFilters(
        track: Track,
        rules: [SmartPlaylistRule],
        now: Date
    ) -> Bool {
        guard !rules.isEmpty else { return true }
        var result = evaluate(rule: rules[0], for: track, now: now)

        for index in 1 ..< rules.count {
            let nextResult = evaluate(rule: rules[index], for: track, now: now)
            result = switch rules[index - 1].logicalOperator {
            case .and: result && nextResult
            case .or: result || nextResult
            }
        }
        return result
    }

    private func evaluate(rule: SmartPlaylistRule, for track: Track, now: Date) -> Bool {
        switch rule.field {
        case .title: evaluateString(track.title, rule: rule)
        case .artist: evaluateString(track.artist, rule: rule)
        case .album: evaluateString(track.album, rule: rule)
        case .genre: evaluateString(track.genre, rule: rule)
        case .year: evaluateNumeric(track.year.map(Double.init), rule: rule)
        case .duration: evaluateNumeric(track.duration, rule: rule)
        case .playCount: evaluateNumeric(Double(track.playCount), rule: rule)
        case .rating: evaluateNumeric(track.rating.map(Double.init), rule: rule)
        case .dateAdded: evaluateDate(track.dateAdded, rule: rule, now: now)
        case .lastPlayed: evaluateOptionalDate(track.lastPlayed, rule: rule, now: now)
        case .audioFormat: evaluateString(track.audioFormat, rule: rule)
        case .sampleRate: evaluateNumeric(track.sampleRate, rule: rule)
        case .bitDepth: evaluateNumeric(Double(track.bitDepth), rule: rule)
        case .isLossless: evaluateBool(track.isLossless, rule: rule)
        case .isFavorite: evaluateBool(track.isFavorite, rule: rule)
        case .fileSize: evaluateNumeric(Double(track.fileSize), rule: rule)
        }
    }

    private func evaluateString(_ actual: String?, rule: SmartPlaylistRule) -> Bool {
        guard let actual = actual?.lowercased() else {
            return rule.operator == .notEquals || rule.operator == .notContains
        }
        let value = rule.value.lowercased()
        return switch rule.operator {
        case .equals: actual == value
        case .notEquals: actual != value
        case .contains: actual.contains(value)
        case .notContains: !actual.contains(value)
        case .startsWith: actual.hasPrefix(value)
        case .endsWith: actual.hasSuffix(value)
        default: false
        }
    }

    private func evaluateNumeric(_ actual: Double, rule: SmartPlaylistRule) -> Bool {
        evaluateNumeric(Optional(actual), rule: rule)
    }

    private func evaluateNumeric(_ actual: Double?, rule: SmartPlaylistRule) -> Bool {
        guard let comparison = Double(rule.value) else { return false }
        guard let actual else { return rule.operator == .notEquals }
        return switch rule.operator {
        case .equals: actual == comparison
        case .notEquals: actual != comparison
        case .greaterThan: actual > comparison
        case .greaterThanOrEqual: actual >= comparison
        case .lessThan: actual < comparison
        case .lessThanOrEqual: actual <= comparison
        default: false
        }
    }

    private func evaluateBool(_ actual: Bool, rule: SmartPlaylistRule) -> Bool {
        switch rule.operator {
        case .isTrue: actual
        case .isFalse: !actual
        case .equals: actual == (rule.value.lowercased() == "true")
        case .notEquals: actual != (rule.value.lowercased() == "true")
        default: false
        }
    }

    private func evaluateDate(_ actual: Date, rule: SmartPlaylistRule, now: Date) -> Bool {
        guard let days = Double(rule.value) else { return false }
        let threshold = now.addingTimeInterval(-days * 86_400)
        return switch rule.operator {
        case .inTheLast: actual >= threshold
        case .notInTheLast: actual < threshold
        case .greaterThan: actual > threshold
        case .lessThan: actual < threshold
        default: false
        }
    }

    private func evaluateOptionalDate(_ actual: Date?, rule: SmartPlaylistRule, now: Date) -> Bool {
        guard let actual else {
            return rule.operator == .notEquals || rule.operator == .notInTheLast
        }
        return evaluateDate(actual, rule: rule, now: now)
    }

    private func makePlaylistEditorState(_ playlist: PlaylistMutationSnapshot) async throws -> PlaylistEditorState {
        PlaylistEditorState(playlist: playlist, libraryTracks: try await playlistCandidateTracks())
    }

    private func makePlaylistSnapshot(_ playlist: Playlist) -> PlaylistMutationSnapshot {
        let tracksByID = playlist.tracks.reduce(into: [UUID: Track]()) { result, track in
            result[track.id] = track
        }
        let orderedTracks = playlist.trackIds.compactMap { trackID in
            tracksByID[trackID].map(makeTrackSnapshot)
        }

        return PlaylistMutationSnapshot(
            id: playlist.id,
            name: playlist.name,
            playlistDescription: playlist.playlistDescription,
            isSmart: playlist.type == .smart,
            tracks: orderedTracks
        )
    }

    private func makeTrackSnapshot(_ track: Track) -> PlaylistTrackSnapshot {
        PlaylistTrackSnapshot(
            id: track.id,
            title: track.title,
            artist: track.artist,
            album: track.album,
            duration: track.duration
        )
    }

    private func savePlaylistMutation(operation: String, in context: ModelContext? = nil) throws {
        do {
            try (context ?? modelContext).saveOrRollback()
        } catch {
            throw PlaylistMutationError.persistenceFailure(
                operation: operation,
                reason: error.localizedDescription
            )
        }
    }
}

extension TrackDataActor: PlaylistDraftSaving {
    func createPopulatedPlaylist(
        name: String,
        description: String?,
        entries: [PlaylistDraftEntry]
    ) async throws(PlaylistDraftSaveError) -> PlaylistMutationSnapshot {
        do {
            try requireMutationAllowed()
        } catch {
            throw .readOnly
        }
        guard !Task.isCancelled else { throw .cancelled }
        let name = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !name.isEmpty else { throw .emptyName }
        guard !entries.isEmpty else { throw .emptyTracks }
        var seen = Set<UUID>()
        for entry in entries {
            guard seen.insert(entry.id).inserted else { throw .duplicateTrack(entry.id) }
        }

        // Re-read in a fresh writing context so an earlier registered model
        // cannot mask a deletion or availability change during review.
        let context = ModelContext(modelContainer)
        context.autosaveEnabled = false
        let ids = entries.map(\.id)
        var tracks: [UUID: Track] = [:]
        do {
            for track in try resolveTracks(with: ids, in: context) {
                guard tracks.updateValue(track, forKey: track.id) == nil else {
                    throw PlaylistDraftSaveError.duplicateTrack(track.id)
                }
            }
        } catch let error as PlaylistDraftSaveError {
            throw error
        } catch {
            throw .writeFailed
        }
        var ordered: [Track] = []
        for entry in entries {
            guard let track = tracks[entry.id] else { throw .missingTrack(entry.id) }
            if entry.origin == .picked, track.unavailableCheckCount != 0 {
                throw .pickedTrackUnavailable(entry.id)
            }
            ordered.append(track)
        }

        guard !Task.isCancelled else { throw .cancelled }
        let details = description?.trimmingCharacters(in: .whitespacesAndNewlines)
        let playlist = Playlist(name: name, playlistDescription: details?.isEmpty == true ? nil : details, type: .static)
        context.insert(playlist)
        playlist.trackIds = ids
        playlist.tracks = ordered
        do {
            try savePlaylistMutation(operation: "create", in: context)
        } catch {
            throw .writeFailed
        }
        return makePlaylistSnapshot(playlist)
    }
}

enum PlaylistMutationError: LocalizedError, Equatable, Sendable {
    case emptyName
    case playlistNotFound(UUID)
    case trackNotFound(UUID)
    case smartPlaylistIsReadOnly
    case invalidMove
    case persistenceFailure(operation: String, reason: String)

    var errorDescription: String? {
        switch self {
        case .emptyName:
            "Enter a playlist name."
        case .playlistNotFound:
            "The playlist is no longer available."
        case .trackNotFound:
            "One of the selected tracks is no longer available."
        case .smartPlaylistIsReadOnly:
            "Smart playlist contents are managed by their rules."
        case .invalidMove:
            "The playlist order changed before the move could be saved."
        case let .persistenceFailure(operation, reason):
            "Unable to \(operation): \(reason)"
        }
    }
}
