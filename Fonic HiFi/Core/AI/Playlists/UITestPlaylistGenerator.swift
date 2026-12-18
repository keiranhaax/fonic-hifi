#if DEBUG
import Foundation

/// Fixed interpretations for the preview library. Selection, manual conflicts
/// and saving still use real local tracks and the production constraints.
struct UITestPlaylistGenerator: PlaylistGenerating {
    private let dataActor: TrackDataActor

    static func forLaunch(arguments: [String], dataActor: TrackDataActor) -> Self? {
        guard arguments.contains("-UITestPreviewData"), arguments.contains("-UITestGeneratedPlaylist") else { return nil }
        return Self(dataActor: dataActor)
    }

    func availability() async -> PlaylistModelAvailability { .available }

    func generate(
        _ input: PlaylistGenerationInput,
        excluding: Set<UUID>,
        keeping: [UUID]
    ) async throws(PlaylistGenerationError) -> PlaylistGenerationResult {
        do {
            let interpretation: PlaylistInterpretation
            let prior: PlaylistRequest?
            var avoiding = Set<UUID>()
            switch input {
            case .describe:
                // Leave time for the progress and Stop controls to be exercised.
                try await Task.sleep(for: .seconds(4))
                prior = nil
                interpretation = PlaylistInterpretation(
                    request: try PlaylistRequest(.init(favoritesOnly: true, target: .count(3))),
                    suggestedTitle: "Three Favorites"
                )
            case .refine(_, let accepted):
                prior = accepted.request
                var rules = accepted.request.criteria
                rules.favoritesOnly = false
                interpretation = PlaylistInterpretation(request: try PlaylistRequest(rules), suggestedTitle: "Library Mix")
            case .regenerate(let accepted, let previous):
                prior = accepted.request
                interpretation = accepted
                avoiding = previous
            }
            let pool = try await dataActor.playlistCandidates(
                for: interpretation.request, prior: prior, excluding: excluding, keeping: keeping, avoiding: avoiding
            )
            try Task.checkCancellation()
            // Avoid the random preview UUID tie-break when multiple songs fit.
            let order = try await dataActor.playlistCandidateTracks().map(\.id)
            try Task.checkCancellation()
            return try PlaylistGenerationResult(
                interpretation: interpretation, selection: pool.select(preferredIDs: order), ranking: .local,
                keepingConflicts: pool.selectKeepingConflicts(preferredIDs: order)
            )
        } catch {
            throw .failure(error)
        }
    }
}
#endif
