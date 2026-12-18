import Foundation

/// Accepted rules with resolved tags in request.criteria.genres and excludedGenres.
struct PlaylistInterpretation: Equatable, Sendable {
    let request: PlaylistRequest
    let suggestedTitle: String
}

/// Refinement edits only the specified fields of the last accepted rules.
/// Regeneration ranks alternatives ahead of previous picks without changing the rules.
enum PlaylistGenerationInput: Equatable, Sendable {
    case describe(String)
    case refine(String, accepted: PlaylistInterpretation)
    case regenerate(PlaylistInterpretation, avoiding: Set<UUID>)
}

enum PlaylistModelAvailability: Equatable, Sendable {
    case available, disabled, ineligible, notReady, unavailable
}

/// The sheet retains its last accepted draft on failure and always permits manual creation.
enum PlaylistGenerationError: Error, Equatable, Sendable {
    case unavailable(PlaylistModelAvailability)
    case invalidRequest(PlaylistRequest.Issue)
    case emptyPrompt, inputTooLong, tokenCountingFailed, refused, unsupportedLanguage
    case timedOut, invalidOutput, generationFailed, libraryReadFailed, cancelled
}

struct PlaylistSelection: Equatable, Sendable {
    enum Shortfall: Equatable, Sendable {
        case noMatches
        case tracks(Int)
        case seconds(TimeInterval)
    }

    let tracks: [PlaylistTrackSnapshot]
    let totalDuration: TimeInterval
    /// Strict ceilings are not goals. A nonempty selection below a ceiling has no shortfall.
    let shortfall: Shortfall?
    /// Missing rows, strict limit violations and newly conflicting hand additions.
    /// Existing manual exceptions survive changes to the ranking or filters.
    let conflictingManualIDs: [UUID]

    static func shortfall(for target: PlaylistRequest.Target, count: Int, duration: TimeInterval) -> Shortfall? {
        guard count > 0 else { return .noMatches }
        switch target {
        case .count(let goal) where count < goal:
            return .tracks(goal - count)
        case .aboutMinutes(let minutes) where duration < Double(minutes) * 60:
            return .seconds(Double(minutes) * 60 - duration)
        default:
            return nil
        }
    }
}

struct PlaylistGenerationResult: Equatable, Sendable {
    enum Ranking: Equatable, Sendable {
        case local
        case onDevice
        case localFallback(PlaylistGenerationError)
    }

    let interpretation: PlaylistInterpretation
    let selection: PlaylistSelection
    let ranking: Ranking
    /// Same ranked pool, with room reserved for the listener's exceptions.
    var keepingConflicts: PlaylistSelection?
}

/// One service per sheet. Cancel its calling task on dismissal or replacement.
/// Pass removed IDs in excluding and hand-added IDs in keeping, in display order.
/// A later hand re-add takes precedence over a previous removal.
/// The selection already includes compatible manual rows, before the new picks.
protocol PlaylistGenerating: Sendable {
    func availability() async -> PlaylistModelAvailability
    func generate(
        _ input: PlaylistGenerationInput,
        excluding: Set<UUID>,
        keeping: [UUID]
    ) async throws(PlaylistGenerationError) -> PlaylistGenerationResult
}
