import Foundation
import SwiftData

/// A track the coordinator should analyze: it has no analysis yet, or the
/// stored one no longer matches the file.
public struct LoudnessAnalysisCandidate: Sendable, Equatable {
    public let trackID: UUID
    public let url: URL
    public let fileSize: Int64
    public let dateModified: Date
    /// Where the next batch's scan resumes (see `pendingCandidates`).
    public let dateAdded: Date

    public init(trackID: UUID, url: URL, fileSize: Int64, dateModified: Date, dateAdded: Date) {
        self.trackID = trackID
        self.url = url
        self.fileSize = fileSize
        self.dateModified = dateModified
        self.dateAdded = dateAdded
    }
}

/// Owns every write to `TrackLoudnessAnalysis` and serves Sendable profiles,
/// except that `TrackDataActor.removeTracksFromLibrary` deletes a removed
/// track's row in the same transaction as the track. Analysis runs elsewhere;
/// only identifiers and value types cross into here.
@ModelActor
public actor LoudnessAnalysisStore: LoudnessProfileProviding {
    private var mutationPolicy: DataMutationPolicy = .normal

    public init(modelContainer: ModelContainer, mutationPolicy: DataMutationPolicy) {
        let modelContext = ModelContext(modelContainer)
        self.modelExecutor = DefaultSerialModelExecutor(modelContext: modelContext)
        self.modelContainer = modelContainer
        self.mutationPolicy = mutationPolicy
    }

    // MARK: - LoudnessProfileProviding

    public func loudnessProfile(forTrack id: UUID) async -> TrackLoudnessProfile? {
        (try? fetchRow(trackID: id))?.profile
    }

    // MARK: - Writes

    /// Stores the analysis, unless its track was removed from the library
    /// while it was being analyzed. Returns whether a row was written.
    @discardableResult
    public func save(_ profile: TrackLoudnessProfile) throws -> Bool {
        try requireMutationAllowed()
        let trackID = profile.trackID
        guard try modelContext.fetchCount(FetchDescriptor<Track>(predicate: #Predicate { $0.id == trackID })) > 0 else {
            return false
        }
        if let row = try fetchRow(trackID: profile.trackID) {
            row.apply(profile)
        } else {
            modelContext.insert(TrackLoudnessAnalysis(profile: profile))
        }
        try modelContext.saveOrRollback()
        return true
    }

    public func deleteProfile(forTrack id: UUID) throws {
        try requireMutationAllowed()
        guard let row = try fetchRow(trackID: id) else { return }
        modelContext.delete(row)
        try modelContext.saveOrRollback()
    }

    // MARK: - Reads

    public func analyzedCount() throws -> Int {
        try modelContext.fetchCount(FetchDescriptor<TrackLoudnessAnalysis>())
    }

    /// Tracks with no current analysis, oldest-added first, at most `limit`.
    ///
    /// `excludedTrackIDs` (the tracks that failed or were already attempted
    /// this session) never fill a batch, so unreadable files at the front
    /// cannot stop analysis. `cursor`, the previous batch's last
    /// `dateAdded`, lets each batch resume where the last one stopped instead
    /// of rescanning the library. Only the compared columns load, a page at a
    /// time on a throwaway context, with the analysis rows for that page only.
    public func pendingCandidates(
        limit: Int,
        excluding excludedTrackIDs: Set<UUID> = [],
        addedOnOrAfter cursor: Date? = nil
    ) throws -> [LoudnessAnalysisCandidate] {
        guard limit > 0 else { return [] }
        let context = ModelContext(modelContainer)
        context.autosaveEnabled = false
        let pageSize = max(limit * 4, 100)
        var offset = 0
        var candidates: [LoudnessAnalysisCandidate] = []

        while candidates.count < limit {
            var descriptor = FetchDescriptor<Track>(sortBy: [SortDescriptor(\.dateAdded), SortDescriptor(\.id)])
            if let cursor {
                descriptor.predicate = #Predicate { $0.dateAdded >= cursor }
            }
            descriptor.propertiesToFetch = [\Track.id, \Track.url, \Track.fileSize, \Track.dateModified, \Track.dateAdded]
            descriptor.fetchLimit = pageSize
            descriptor.fetchOffset = offset
            let page = try context.fetch(descriptor)
            guard !page.isEmpty else { break }

            let pageIDs = page.map(\.id)
            var rowDescriptor = FetchDescriptor<TrackLoudnessAnalysis>(
                predicate: #Predicate { pageIDs.contains($0.trackID) }
            )
            rowDescriptor.propertiesToFetch = [
                \TrackLoudnessAnalysis.trackID, \TrackLoudnessAnalysis.analysisVersion,
                \TrackLoudnessAnalysis.sourceFileSize, \TrackLoudnessAnalysis.sourceDateModified,
            ]
            let rowsByTrack = Dictionary(
                try context.fetch(rowDescriptor).map { ($0.trackID, $0) },
                uniquingKeysWith: { first, _ in first }
            )

            for track in page where !excludedTrackIDs.contains(track.id) {
                if let row = rowsByTrack[track.id],
                   row.isCurrent(fileSize: track.fileSize, dateModified: track.dateModified) {
                    continue
                }
                candidates.append(
                    LoudnessAnalysisCandidate(
                        trackID: track.id,
                        url: ManagedMediaURLResolver.resolveAvailableURL(track.url) ?? track.url,
                        fileSize: track.fileSize,
                        dateModified: track.dateModified,
                        dateAdded: track.dateAdded
                    )
                )
                if candidates.count >= limit { break }
            }

            offset += page.count
            if page.count < pageSize { break }
        }
        return candidates
    }

    // MARK: - Helpers

    private func fetchRow(trackID: UUID) throws -> TrackLoudnessAnalysis? {
        var descriptor = FetchDescriptor<TrackLoudnessAnalysis>(
            predicate: #Predicate { $0.trackID == trackID }
        )
        descriptor.fetchLimit = 1
        return try modelContext.fetch(descriptor).first
    }

    private func requireMutationAllowed() throws {
        guard mutationPolicy == .normal else {
            throw DataMutationError.readOnly
        }
    }
}
