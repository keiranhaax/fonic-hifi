@testable import Fonic_HiFi
import XCTest

/// PRIV-AI-1: the model trust boundary. Model output is untrusted, so only tokens the
/// request offered become track IDs, and untrusted text cannot leave its prompt section.
final class TrustBoundaryPropertyTests: XCTestCase {
    private struct ValidationInput: CustomStringConvertible {
        let offered: [(token: String, trackID: UUID)]
        let tokens: [String]
        let limit: Int

        var description: String {
            "offered \(offered.map { "\($0.token)=\($0.trackID.uuidString.prefix(4))" }), tokens \(tokens), limit \(limit)"
        }
    }

    /// Validated IDs are exactly the first `limit` distinct track IDs named by offered
    /// tokens, in the order the model named them, whatever else the model returned.
    func testValidatedTrackIDsAreTheFirstDistinctOfferedIDsWithinTheLimit() async {
        await forAll({ rng -> ValidationInput in
            let pool = (0 ..< Int.random(in: 1 ... 6, using: &rng)).map { _ in UUID.random(using: &rng) }
            let offered = (0 ..< Int.random(in: 0 ... 10, using: &rng)).map { index in
                (token: "t\(index)", trackID: pool.pick(using: &rng))
            }
            let strangers = ["t99", "T1", " t1", "t1 ", "", "t", "track", "t1\n", "<t1>", "t-1"]
            let tokens = (0 ..< Int.random(in: 0 ... 14, using: &rng)).map { _ in
                if !offered.isEmpty, Bool.random(using: &rng) {
                    return offered.pick(using: &rng).token
                }
                return strangers.pick(using: &rng)
            }
            return ValidationInput(offered: offered, tokens: tokens, limit: Int.random(in: -2 ... 12, using: &rng))
        }) { input in
            let candidates = input.offered.map { offer in
                RecommendationPromptCandidate(
                    token: offer.token,
                    candidate: RecommendationCandidateData(trackID: offer.trackID, title: "Title", artist: "Artist", album: "Album")
                )
            }
            let result = GeneratedTrackTokenValidator.validatedTrackIDs(
                from: input.tokens,
                offeredCandidates: candidates,
                limit: input.limit
            )

            let idsByToken = Dictionary(uniqueKeysWithValues: input.offered.map { ($0.token, $0.trackID) })
            var namedInOrder: [UUID] = []
            for token in input.tokens {
                if let id = idsByToken[token], !namedInOrder.contains(id) { namedInOrder.append(id) }
            }
            try require(Set(result).count == result.count, "duplicate IDs \(result)")
            try require(result.allSatisfy(namedInOrder.contains), "an ID no offered token named: \(result)")
            try require(result.count == min(max(input.limit, 0), namedInOrder.count), "count \(result.count)")
            try require(result == Array(namedInOrder.prefix(result.count)), "order \(result) vs \(namedInOrder)")
        }
    }

    /// Untrusted text is escaped, so it can neither close nor open a prompt section,
    /// and unescaping the section body gives the text back unchanged.
    func testUntrustedSectionBodyCannotEscapeAndRoundTrips() async {
        let pieces = ["<", ">", "&", "/", "\"", "\n", "untrusted-data", "</untrusted-data>", "&lt;", "&amp;", "kind=", "é", "🎧", "a", " "]
        await forAll({ rng -> String in
            (0 ..< Int.random(in: 0 ... 24, using: &rng)).map { _ in pieces.pick(using: &rng) }.joined()
        }) { content in
            for kind in [AIUntrustedData.Kind.availableTracks, .listeningHistory] {
                let section = AIUntrustedData.section(kind, content: content)
                let opening = "<untrusted-data kind=\"\(kind.rawValue)\">\n"
                let closing = "\n</untrusted-data>"
                try require(section.hasPrefix(opening) && section.hasSuffix(closing), "frame of \(section.debugDescription)")
                let body = String(section.dropFirst(opening.count).dropLast(closing.count))
                try require(!body.contains("<") && !body.contains(">"), "unescaped angle bracket in \(body.debugDescription)")
                let unescaped = body
                    .replacingOccurrences(of: "&lt;", with: "<")
                    .replacingOccurrences(of: "&gt;", with: ">")
                    .replacingOccurrences(of: "&amp;", with: "&")
                try require(unescaped == content, "round trip gave \(unescaped.debugDescription)")
            }
        }
    }
}
