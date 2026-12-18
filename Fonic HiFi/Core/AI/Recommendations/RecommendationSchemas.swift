// Fonic HiFi/Core/AI/Recommendations/RecommendationSchemas.swift
import Foundation
import FoundationModels

/// Generated recommendation whose candidate tokens are resolved locally. Home
/// shows its own time-of-day header, so the model writes no greeting.
@Generable
struct GeneratedTimeBasedGreeting: Sendable {
    @Guide(description: "Candidate tokens that match the time of day mood", .count(5))
    var candidateTokens: [String]

    @Guide(description: "A short title for the mix's mood, at most 14 characters")
    var moodDescription: String
}

/// Validated greeting and authoritative local track identifiers.
public struct TimeBasedGreeting: Sendable {
    public var greeting: String
    public var trackIDs: [UUID]
    public var moodDescription: String
    public var source: RecommendationSource
    /// The tracks the model itself chose, in its order. Validation fills the
    /// rest of `trackIDs` locally, so only these count as model picks.
    public var modelPickedTrackIDs: [UUID]

    public init(
        greeting: String,
        trackIDs: [UUID],
        moodDescription: String,
        source: RecommendationSource = .local,
        modelPickedTrackIDs: [UUID] = []
    ) {
        self.greeting = greeting
        self.trackIDs = trackIDs
        self.moodDescription = moodDescription
        self.source = source
        self.modelPickedTrackIDs = modelPickedTrackIDs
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
