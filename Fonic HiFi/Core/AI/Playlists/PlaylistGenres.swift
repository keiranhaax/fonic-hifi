import Foundation

/// Tokens belong only to the final budgeted offer. Keep the full vocabulary
/// for detecting ambiguity even when one of the possible tags was omitted.
struct PlaylistGenres: Sendable {
    private let vocabulary: [String]
    private let mentioned: [String]
    let offered: [String]

    init(library: [String], prompt: String) {
        var keys = Set<String>()
        var tags: [String] = []
        var mentioned: [String] = []
        var others: [String] = []
        let query = PlaylistRequest.key(prompt)
        for name in library {
            let tag = name.trimmingCharacters(in: .whitespacesAndNewlines)
            let key = PlaylistRequest.key(tag)
            guard !key.isEmpty, keys.insert(key).inserted else { continue }
            tags.append(tag)
            guard tag.utf8.count <= 480, tag.count <= 120, tag.rangeOfCharacter(from: .controlCharacters.union(.newlines)) == nil else { continue }
            if PlaylistRequest.containsPhrase(key, in: query) {
                mentioned.append(tag)
            } else if others.count < 64 {
                others.append(tag)
            }
        }
        vocabulary = tags
        self.mentioned = mentioned
        offered = Array((mentioned + others).prefix(64))
    }

    private init(vocabulary: [String], mentioned: [String], offered: [String]) {
        self.vocabulary = vocabulary
        self.mentioned = mentioned
        self.offered = offered
    }

    func prefix(_ count: Int) -> PlaylistGenres {
        PlaylistGenres(vocabulary: vocabulary, mentioned: mentioned, offered: Array(offered.prefix(count)))
    }

    var context: String {
        offered.enumerated().map { "G\($0.offset + 1) = \($0.element)" }.joined(separator: "\n")
    }

    /// Ordinary-language acknowledgments apply only to the exact tag named.
    func verifyMentions(in phrases: [String], ordinaryWords: Set<String>) throws {
        guard ordinaryWords.isSubset(of: mentioned.map(PlaylistRequest.key)) else {
            throw PlaylistGenerationError.invalidOutput
        }
        for tag in mentioned {
            let key = PlaylistRequest.key(tag)
            if ordinaryWords.contains(key) { continue }
            guard phrases.contains(where: { PlaylistRequest.containsPhrase(key, in: PlaylistRequest.key($0)) }) else {
                throw PlaylistRequest.Issue.unresolvedGenre(phrase: tag, matches: [tag])
            }
        }
    }

    func resolve(phrase: String, token: String, prompt: String) throws -> String {
        let matches = try matchingTags(for: phrase, prompt: prompt)
        guard let index = offered.indices.first(where: { "G\($0 + 1)" == token }),
              matches == [offered[index]] else {
            throw PlaylistRequest.Issue.unresolvedGenre(phrase: phrase, matches: matches)
        }
        return offered[index]
    }

    func matchingTags(for phrase: String, prompt: String) throws -> [String] {
        let normalized = PlaylistRequest.key(phrase)
        guard !normalized.isEmpty, phrase.utf8.count <= 480, PlaylistRequest.containsPhrase(normalized, in: PlaylistRequest.key(prompt)) else {
            throw PlaylistGenerationError.invalidOutput
        }
        let exact = vocabulary.filter { PlaylistRequest.key($0) == normalized }
        if !exact.isEmpty { return exact }

        // A shortened tag may omit trailing words or abbreviate a word.
        // Require a unique match across the library, never just the shortlist.
        let words = normalized.split { !$0.isLetter && !$0.isNumber }
        return vocabulary.filter { tag in
            let parts = PlaylistRequest.key(tag).split { !$0.isLetter && !$0.isNumber }
            guard !parts.isEmpty, parts.count <= words.count else { return false }
            return zip(parts, words).allSatisfy { part, word in
                part == word || (part.count >= 3 && word.hasPrefix(part))
            }
        }
    }
}
