import Foundation

/// Local rules, independent of any model or store. Only a validated copy can reach selection.
struct PlaylistRequest: Equatable, Sendable {
    enum Target: Equatable, Sendable {
        case count(Int)
        case aboutMinutes(Int)
        case atMostMinutes(Int)
    }

    enum Preference: String, Equatable, Sendable {
        case favorites, rarelyPlayed, frequentlyPlayed, leastRecent
    }

    enum Issue: Error, Equatable, Sendable {
        case invalidYears, invalidDays, invalidArtistLimit, invalidTarget
        case invalidText, conflictingRequirements, unsupportedRequirement
        case unresolvedGenre(phrase: String, matches: [String])
    }

    /// Include any of the specified names within a field. All specified fields must match.
    /// Genre values are actual library tags, never prompt tokens.
    struct Criteria: Equatable, Sendable {
        var genres: [String] = []
        var excludedGenres: [String] = []
        var artists: [String] = []
        var excludedArtists: [String] = []
        var fromYear: Int?
        var throughYear: Int?
        var favoritesOnly = false
        var notPlayedInDays: Int?
        var neverPlayed = false
        var maxPerArtist: Int?
        var target: Target?
        var mood: String?
        var preferences: [Preference] = []
    }

    let criteria: Criteria
    /// Show this value as an inferred count when criteria.target is nil.
    var target: Target { criteria.target ?? .count(20) }

    init(_ criteria: Criteria) throws(Issue) {
        let first = criteria.fromYear ?? 1
        let last = criteria.throughYear ?? 9999
        guard first >= 1, last <= 9999, first <= last else { throw .invalidYears }
        if let days = criteria.notPlayedInDays, !(1 ... 36_500).contains(days) { throw .invalidDays }
        if let limit = criteria.maxPerArtist, !(1 ... 500).contains(limit) { throw .invalidArtistLimit }
        switch criteria.target {
        case .count(let count):
            guard (1 ... 500).contains(count) else { throw .invalidTarget }
        case .aboutMinutes(let minutes), .atMostMinutes(let minutes):
            guard (1 ... 1_440).contains(minutes) else { throw .invalidTarget }
        case nil: break
        }

        var rules = criteria
        rules.genres = try Self.validated(criteria.genres)
        rules.excludedGenres = try Self.validated(criteria.excludedGenres)
        rules.artists = try Self.validated(criteria.artists)
        rules.excludedArtists = try Self.validated(criteria.excludedArtists)
        if let mood = criteria.mood { rules.mood = try Self.validated([mood]).first }
        guard Set(rules.genres.map(Self.key)).isDisjoint(with: rules.excludedGenres.map(Self.key)),
              Set(rules.artists.map(Self.key)).isDisjoint(with: rules.excludedArtists.map(Self.key)),
              !(rules.preferences.contains(.rarelyPlayed) && rules.preferences.contains(.frequentlyPlayed))
        else { throw .conflictingRequirements }
        guard Set(rules.preferences).count == rules.preferences.count else { throw .invalidText }
        self.criteria = rules
    }

    static func key(_ name: String) -> String {
        name.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
    }

    /// Compare normalized names without accepting fragments of other words.
    static func containsPhrase(_ phrase: String, in text: String) -> Bool {
        text.ranges(of: phrase).contains { range in
            let left = text[..<range.lowerBound].last
            let right = text[range.upperBound...].first
            return [left, right].compactMap { $0 }.allSatisfy { !$0.isLetter && !$0.isNumber }
        }
    }

    private static func validated(_ names: [String]) throws(Issue) -> [String] {
        guard names.count <= 16 else { throw .invalidText }
        var seen = Set<String>()
        var result: [String] = []
        for name in names {
            let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty, trimmed.count <= 120, trimmed.utf8.count <= 480,
                  trimmed.rangeOfCharacter(from: .controlCharacters) == nil else { throw .invalidText }
            if seen.insert(key(trimmed)).inserted { result.append(trimmed) }
        }
        return result
    }
}
