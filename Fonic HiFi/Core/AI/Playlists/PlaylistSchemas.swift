import Foundation
import FoundationModels

@Generable
struct GeneratedPlaylist: Sendable {
    @Guide(description: "Only changes explicitly requested. Flag any unsupported, conflicting or unresolved requirement.", .maximumCount(32))
    var changes: [GeneratedPlaylistChange]

    @Guide(description: "A short playlist name in the listener's language, 1 to 60 characters, no markup")
    var title: String
}

@Generable
enum GeneratedPlaylistChange: Sendable {
    case includeGenre(phrase: String, token: String)
    case excludeGenre(phrase: String, token: String)
    case includeArtist(String)
    case excludeArtist(String)
    case fromYear(Int)
    case throughYear(Int)
    case favoritesOnly(Bool)
    case neverPlayed(Bool)
    case notPlayedInDays(Int)
    case maxPerArtist(Int)
    case count(Int)
    case aboutMinutes(Int)
    case atMostMinutes(Int)
    case mood(String)
    case preferFavorites
    case preferRarelyPlayed
    case preferFrequentlyPlayed
    case preferLeastRecent
    case clear(GeneratedPlaylistField)
    case conflictingRequirements
    case unsupportedRequirement
    case unresolvedGenre(phrase: String)
    case notAGenre(phrase: String)
}

@Generable
enum GeneratedPlaylistField: Hashable, Sendable {
    case genres, excludedGenres, artists, excludedArtists
    case fromYear, throughYear, notPlayedInDays, maxPerArtist, target, mood, preferences
}

@Generable
struct GeneratedPlaylistOrder: Sendable {
    @Guide(description: "Offered track tokens, best mood match first, each at most once", .maximumCount(20))
    var tokens: [String]
}

extension GeneratedPlaylist {
    /// Only fields named by an edit may change. In particular, a preference
    /// never changes a hard filter or the stopping rule.
    func validate(
        against accepted: PlaylistInterpretation?,
        prompt: String,
        genres: PlaylistGenres
    ) throws -> PlaylistInterpretation {
        guard !changes.isEmpty, changes.count <= 32 else { throw PlaylistGenerationError.invalidOutput }
        var criteria = accepted?.request.criteria ?? .init()
        var genrePhrases = criteria.genres + criteria.excludedGenres
        var ordinaryWords = Set<String>()
        let knownArtists = Set((criteria.artists + criteria.excludedArtists).map(PlaylistRequest.key))
        let query = PlaylistRequest.key(prompt)
        func groundedArtist(_ artist: String) throws -> String {
            let name = PlaylistRequest.key(artist)
            guard !name.isEmpty, knownArtists.contains(name) || PlaylistRequest.containsPhrase(name, in: query) else {
                throw PlaylistGenerationError.invalidOutput
            }
            return artist
        }
        var cleared = Set<GeneratedPlaylistField>()
        for case .clear(let field) in changes {
            guard accepted != nil, cleared.insert(field).inserted else { throw PlaylistGenerationError.invalidOutput }
            switch field {
            case .genres: criteria.genres = []
            case .excludedGenres: criteria.excludedGenres = []
            case .artists: criteria.artists = []
            case .excludedArtists: criteria.excludedArtists = []
            case .fromYear: criteria.fromYear = nil
            case .throughYear: criteria.throughYear = nil
            case .notPlayedInDays: criteria.notPlayedInDays = nil
            case .maxPerArtist: criteria.maxPerArtist = nil
            case .target: criteria.target = nil
            case .mood: criteria.mood = nil
            case .preferences: criteria.preferences = []
            }
        }

        var fields = Set<PartialKeyPath<PlaylistRequest.Criteria>>()
        func assign<Value>(_ field: WritableKeyPath<PlaylistRequest.Criteria, Value>, _ value: Value) throws {
            guard fields.insert(field).inserted else { throw PlaylistRequest.Issue.conflictingRequirements }
            criteria[keyPath: field] = value
        }
        var preferences: [PlaylistRequest.Preference] = []
        func prefer(_ preference: PlaylistRequest.Preference) {
            if !preferences.contains(preference) { preferences.append(preference) }
        }
        for change in changes {
            switch change {
            case .includeGenre(let phrase, let token):
                criteria.genres.append(try genres.resolve(phrase: phrase, token: token, prompt: prompt))
                genrePhrases.append(phrase)
            case .excludeGenre(let phrase, let token):
                criteria.excludedGenres.append(try genres.resolve(phrase: phrase, token: token, prompt: prompt))
                genrePhrases.append(phrase)
            case .includeArtist(let artist): criteria.artists.append(try groundedArtist(artist))
            case .excludeArtist(let artist): criteria.excludedArtists.append(try groundedArtist(artist))
            case .fromYear(let year): try assign(\.fromYear, year)
            case .throughYear(let year): try assign(\.throughYear, year)
            case .favoritesOnly(let flag): try assign(\.favoritesOnly, flag)
            case .neverPlayed(let flag): try assign(\.neverPlayed, flag)
            case .notPlayedInDays(let days): try assign(\.notPlayedInDays, days)
            case .maxPerArtist(let limit): try assign(\.maxPerArtist, limit)
            case .count(let count): try assign(\.target, .count(count))
            case .aboutMinutes(let minutes): try assign(\.target, .aboutMinutes(minutes))
            case .atMostMinutes(let minutes): try assign(\.target, .atMostMinutes(minutes))
            case .mood(let mood): try assign(\.mood, mood)
            case .preferFavorites: prefer(.favorites)
            case .preferRarelyPlayed: prefer(.rarelyPlayed)
            case .preferFrequentlyPlayed: prefer(.frequentlyPlayed)
            case .preferLeastRecent: prefer(.leastRecent)
            case .conflictingRequirements: throw PlaylistRequest.Issue.conflictingRequirements
            case .unsupportedRequirement: throw PlaylistRequest.Issue.unsupportedRequirement
            case .unresolvedGenre(let phrase):
                let matches = try genres.matchingTags(for: phrase, prompt: prompt)
                throw PlaylistRequest.Issue.unresolvedGenre(phrase: phrase, matches: matches)
            case .notAGenre(let phrase):
                ordinaryWords.insert(PlaylistRequest.key(phrase))
            case .clear: continue
            }
        }
        // Only displace inherited preferences. Opposites in the same response
        // still reach request validation as a conflict.
        if preferences.contains(.rarelyPlayed) { criteria.preferences.removeAll { $0 == .frequentlyPlayed } }
        if preferences.contains(.frequentlyPlayed) { criteria.preferences.removeAll { $0 == .rarelyPlayed } }
        criteria.preferences = preferences + criteria.preferences.filter { !preferences.contains($0) }
        let request = try PlaylistRequest(criteria)
        try genres.verifyMentions(in: genrePhrases + criteria.artists + criteria.excludedArtists, ordinaryWords: ordinaryWords)
        let name = title.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !name.isEmpty, name.count <= 60, title.utf8.count <= 240,
              name.rangeOfCharacter(from: .controlCharacters.union(.newlines)) == nil,
              !name.contains("<"), !name.contains(">") else { throw PlaylistGenerationError.invalidOutput }
        return PlaylistInterpretation(request: request, suggestedTitle: name)
    }
}
