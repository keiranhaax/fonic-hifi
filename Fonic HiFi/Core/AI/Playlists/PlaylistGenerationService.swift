import Foundation

/// Owns just the in-flight work of one sheet. There is no shared session,
/// transcript, recommendation cache or wait on Home's generation gate.
actor PlaylistGenerationService: PlaylistGenerating {
    private let dataActor: TrackDataActor
    private let provider: any PlaylistModelProviding
    private var active: Task<PlaylistGenerationResult, Error>?

    init(dataActor: TrackDataActor, provider: any PlaylistModelProviding = PlaylistModelProvider()) {
        self.dataActor = dataActor
        self.provider = provider
    }

    func availability() async -> PlaylistModelAvailability {
        await provider.availability()
    }

    func generate(
        _ input: PlaylistGenerationInput,
        excluding: Set<UUID> = [],
        keeping: [UUID] = []
    ) async throws(PlaylistGenerationError) -> PlaylistGenerationResult {
        guard !Task.isCancelled else { throw .cancelled }
        active?.cancel()
        let work = Task { try await self.run(input, excluding: excluding, keeping: keeping) }
        active = work
        defer { if active == work { active = nil } }
        do {
            let result = try await withTaskCancellationHandler {
                try await work.value
            } onCancel: {
                work.cancel()
            }
            guard active == work, !Task.isCancelled else { throw PlaylistGenerationError.cancelled }
            return result
        } catch {
            guard active == work, !Task.isCancelled else { throw .cancelled }
            throw .failure(error)
        }
    }

    private func run(
        _ input: PlaylistGenerationInput,
        excluding: Set<UUID>,
        keeping: [UUID]
    ) async throws -> PlaylistGenerationResult {
        try Task.checkCancellation()
        let interpretation: PlaylistInterpretation
        let prior: PlaylistRequest?
        var avoiding = Set<UUID>()
        switch input {
        case .describe(let text):
            prior = nil
            interpretation = try await interpret(text, accepted: nil)
        case .refine(let text, let accepted):
            prior = accepted.request
            interpretation = try await interpret(text, accepted: accepted)
        case .regenerate(let accepted, let previous):
            prior = accepted.request
            interpretation = accepted
            avoiding = previous
        }
        try Task.checkCancellation()
        let pool: PlaylistCandidates
        do {
            pool = try await dataActor.playlistCandidates(
                for: interpretation.request, prior: prior, excluding: excluding, keeping: keeping, avoiding: avoiding
            )
        } catch {
            throw PlaylistGenerationError.failure(error, default: .libraryReadFailed)
        }
        try Task.checkCancellation()
        var ranking = PlaylistGenerationResult.Ranking.local
        var preferred: [UUID] = []
        if let mood = interpretation.request.criteria.mood {
            let candidates = pool.shortlist(limit: 20).filter { !avoiding.contains($0.trackID) }
            if !candidates.isEmpty {
                do {
                    preferred = try await rank(candidates, mood: mood)
                    try Task.checkCancellation()
                    ranking = .onDevice
                } catch {
                    try Task.checkCancellation()
                    let reason = PlaylistGenerationError.failure(error)
                    guard reason != .cancelled else { throw reason }
                    ranking = .localFallback(reason)
                }
            }
        }
        let selection = try pool.select(preferredIDs: preferred)
        return try PlaylistGenerationResult(
            interpretation: interpretation, selection: selection, ranking: ranking,
            keepingConflicts: pool.selectKeepingConflicts(preferredIDs: preferred)
        )
    }

    private func interpret(_ text: String, accepted: PlaylistInterpretation?) async throws -> PlaylistInterpretation {
        guard text.utf8.count <= 8192 else { throw PlaylistGenerationError.inputTooLong }
        let request = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !request.isEmpty else { throw PlaylistGenerationError.emptyPrompt }
        // No importer supplies tempo. Never allow a numeric BPM request to
        // fall through as an approximate mood if the model misclassifies it.
        let tempo = #"\b(?:\d+(?:\.\d+)?\s*(?:bpm|beats? per minute)|bpm\s*[:=]?\s*\d+)\b"#
        if request.range(of: tempo, options: [.regularExpression, .caseInsensitive]) != nil {
            throw PlaylistRequest.Issue.unsupportedRequirement
        }
        try await checkAvailability()
        let tags: [String]
        do {
            tags = try await dataActor.getUniqueGenres()
        } catch {
            throw PlaylistGenerationError.failure(error, default: .libraryReadFailed)
        }
        try Task.checkCancellation()
        let genres = PlaylistGenres(library: tags, prompt: request)
        let prior = accepted.map { Self.context($0.request.criteria) } ?? ""
        let required = AIUntrustedData.section(.playlistRequest, content: request) + "\n"
            + AIUntrustedData.section(.acceptedCriteria, content: prior)
        let (prompt, count) = try await fit(.interpret, count: genres.offered.count) { count in
            required + "\n" + AIUntrustedData.section(.libraryGenres, content: genres.prefix(count).context)
        }
        try await checkAvailability()
        let output = try await provider.interpret(prompt)
        try Task.checkCancellation()
        return try output.validate(against: accepted, prompt: request, genres: genres.prefix(count))
    }

    private func rank(_ candidates: [RecommendationCandidateData], mood: String) async throws -> [UUID] {
        try await checkAvailability()
        let offered = await RecommendationService.promptCandidates(from: candidates.map(Self.promptCandidate))
        try Task.checkCancellation()
        let recent = Set(candidates.compactMap { candidate -> UUID? in
            guard let last = candidate.lastPlayed, last.timeIntervalSinceNow >= -7 * 86_400 else { return nil }
            return candidate.trackID
        })
        let (prompt, count) = try await fit(.rank, count: offered.count) { count in
            let context = ListeningPatternAnalyzer.buildTrackContext(
                candidates: Array(offered.prefix(count)), recentlyPlayedTrackIDs: recent
            )
            return AIUntrustedData.section(.mood, content: mood) + "\n"
                + AIUntrustedData.section(.availableTracks, content: context)
        }
        guard count > 0 else { throw PlaylistGenerationError.inputTooLong }
        try await checkAvailability()
        let order = try await provider.rank(prompt)
        try Task.checkCancellation()
        guard order.tokens.count <= 20 else { throw PlaylistGenerationError.invalidOutput }
        let ids = GeneratedTrackTokenValidator.validatedTrackIDs(
            from: order.tokens, offeredCandidates: Array(offered.prefix(count)), limit: count
        )
        guard !ids.isEmpty else { throw PlaylistGenerationError.invalidOutput }
        return ids
    }

    /// Bound untrusted fields before tokenizing, and keep a title or artist
    /// containing line breaks from introducing extra candidate rows.
    private static func promptCandidate(_ track: RecommendationCandidateData) -> RecommendationCandidateData {
        func field(_ text: String) -> String {
            String(text.unicodeScalars.prefix(120))
                .components(separatedBy: .controlCharacters.union(.newlines))
                .joined(separator: " ")
        }
        return RecommendationCandidateData(
            trackID: track.trackID, title: field(track.title), artist: field(track.artist),
            album: field(track.album), genre: track.genre.map(field), year: track.year,
            isFavorite: track.isFavorite, playCount: track.playCount, lastPlayed: track.lastPlayed
        )
    }

    /// Drop optional rows only. Keep the original request and accepted criteria
    /// intact even if that means refusing an oversized prompt.
    private func fit(
        _ call: PlaylistModelCall,
        count: Int,
        prompt: (Int) -> String
    ) async throws -> (String, Int) {
        do {
            try Task.checkCancellation()
            let capacity = try await provider.promptCapacity(for: call)
            try Task.checkCancellation()
            var length = count
            while true {
                let text = prompt(length)
                let tokens = try await provider.tokenCount(for: text)
                try Task.checkCancellation()
                if tokens <= capacity { return (text, length) }
                guard length > 0 else { throw PlaylistGenerationError.inputTooLong }
                length /= 2
            }
        } catch {
            throw PlaylistGenerationError.failure(error, default: .tokenCountingFailed)
        }
    }

    private func checkAvailability() async throws {
        try Task.checkCancellation()
        let state = await provider.availability()
        try Task.checkCancellation()
        guard state == .available else { throw PlaylistGenerationError.unavailable(state) }
    }

    private static func context(_ rules: PlaylistRequest.Criteria) -> String {
        var fields = [
            "genres=\(rules.genres)", "excludedGenres=\(rules.excludedGenres)",
            "artists=\(rules.artists)", "excludedArtists=\(rules.excludedArtists)",
            "favoritesOnly=\(rules.favoritesOnly)", "neverPlayed=\(rules.neverPlayed)",
            "preferences=\(rules.preferences.map(\.rawValue))",
        ]
        if let year = rules.fromYear { fields.append("fromYear=\(year)") }
        if let year = rules.throughYear { fields.append("throughYear=\(year)") }
        if let days = rules.notPlayedInDays { fields.append("notPlayedInDays=\(days)") }
        if let limit = rules.maxPerArtist { fields.append("maxPerArtist=\(limit)") }
        if let target = rules.target { fields.append("target=\(target)") }
        if let mood = rules.mood { fields.append("mood=\(mood)") }
        return fields.joined(separator: "\n")
    }
}
