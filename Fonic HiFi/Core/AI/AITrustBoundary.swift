import Foundation

enum GeneratedTrackTokenValidator {
    static func validatedTrackIDs(
        from candidateTokens: [String],
        offeredCandidates: [RecommendationPromptCandidate],
        limit: Int
    ) -> [UUID] {
        guard limit > 0 else { return [] }

        let offeredTrackIDsByToken = Dictionary(
            uniqueKeysWithValues: offeredCandidates.map { ($0.token, $0.trackID) }
        )
        var seenTrackIDs = Set<UUID>()
        var validatedTrackIDs: [UUID] = []
        validatedTrackIDs.reserveCapacity(min(limit, candidateTokens.count))

        for candidateToken in candidateTokens {
            guard let trackID = offeredTrackIDsByToken[candidateToken],
                  seenTrackIDs.insert(trackID).inserted
            else {
                continue
            }

            validatedTrackIDs.append(trackID)
            if validatedTrackIDs.count == limit {
                break
            }
        }

        return validatedTrackIDs
    }
}

enum AIUntrustedData {
    enum Kind: String {
        case availableTracks = "available-tracks"
        case listeningHistory = "listening-history"
    }

    static func section(_ kind: Kind, content: String) -> String {
        """
        <untrusted-data kind="\(kind.rawValue)">
        \(escaped(content))
        </untrusted-data>
        """
    }

    private static func escaped(_ content: String) -> String {
        content
            .replacingOccurrences(of: "&", with: "&amp;")
            .replacingOccurrences(of: "<", with: "&lt;")
            .replacingOccurrences(of: ">", with: "&gt;")
    }
}
