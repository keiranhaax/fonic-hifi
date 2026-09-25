// Fonic HiFi/Core/AI/Recommendations/RecommendationSchemas.swift
import Foundation
import FoundationModels

/// Generated time-based greeting whose candidate tokens are resolved locally.
@Generable
struct GeneratedTimeBasedGreeting: Sendable {
    @Guide(description: "A time-appropriate greeting like 'Good Morning', 'Good Afternoon', 'Good Evening', or 'Late Night'")
    var greeting: String

    @Guide(description: "Candidate tokens that match the time of day mood", .count(5))
    var candidateTokens: [String]

    @Guide(description: "A brief description of the mood or theme")
    var moodDescription: String
}

/// Validated greeting and authoritative local track identifiers.
public struct TimeBasedGreeting: Sendable {
    public var greeting: String
    public var trackIDs: [UUID]
    public var moodDescription: String
    public var source: RecommendationSource

    public init(
        greeting: String,
        trackIDs: [UUID],
        moodDescription: String,
        source: RecommendationSource = .local
    ) {
        self.greeting = greeting
        self.trackIDs = trackIDs
        self.moodDescription = moodDescription
        self.source = source
    }
}

public enum RecommendationSource: Equatable, Sendable {
    case local
    case onDeviceModel
}

struct RecommendationPromptCandidate: Sendable {
    let token: String
    let trackID: UUID
    let title: String
    let artist: String
    let album: String
    let genre: String?
    let year: Int?
    let isFavorite: Bool
    let playCount: Int
    let lastPlayed: Date?

    init(token: String, candidate: RecommendationCandidateData) {
        self.token = token
        trackID = candidate.trackID
        title = candidate.title
        artist = candidate.artist
        album = candidate.album
        genre = candidate.genre
        year = candidate.year
        isFavorite = candidate.isFavorite
        playCount = candidate.playCount
        lastPlayed = candidate.lastPlayed
    }
}
