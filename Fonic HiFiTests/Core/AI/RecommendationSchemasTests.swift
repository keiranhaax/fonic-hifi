// Fonic HiFiTests/Core/AI/RecommendationSchemasTests.swift
@testable import Fonic_HiFi
import Foundation
import Testing

@Suite("RecommendationSchemas Tests")
struct RecommendationSchemasTests {
    @Test("TimeBasedGreeting has correct properties")
    func timeBasedGreetingProperties() {
        let greeting = TimeBasedGreeting(
            greeting: "Good Morning",
            trackIDs: [UUID(), UUID()],
            moodDescription: "Start your day with energy"
        )

        #expect(greeting.greeting == "Good Morning")
        #expect(greeting.trackIDs.count == 2)
        #expect(greeting.moodDescription == "Start your day with energy")
    }

    @Test("Generated greeting carries request-local candidate tokens")
    func generatedGreetingProperties() {
        let result = GeneratedTimeBasedGreeting(
            candidateTokens: ["T01", "T02"],
            moodDescription: "A mellow evening mix"
        )

        #expect(result.candidateTokens == ["T01", "T02"])
        #expect(result.moodDescription == "A mellow evening mix")
    }

    @Test("The mood's guide asks for the same bound Home validates the title against")
    func moodGuideCarriesTheTitleBound() throws {
        let schema = try JSONEncoder().encode(GeneratedTimeBasedGreeting.generationSchema)
        let json = try #require(String(data: schema, encoding: .utf8))

        #expect(json.contains("at most \(RecommendationService.mixTitleCharacterLimit) characters"))
    }

    @Test("A validated greeting carries the model's own picks")
    func timeBasedGreetingCarriesModelPicks() {
        let picks = [UUID()]
        let greeting = TimeBasedGreeting(
            greeting: "Good Evening",
            trackIDs: picks + [UUID()],
            moodDescription: "Night Drive",
            source: .onDeviceModel,
            modelPickedTrackIDs: picks
        )

        #expect(greeting.modelPickedTrackIDs == picks)
        #expect(TimeBasedGreeting(greeting: "", trackIDs: [], moodDescription: "").modelPickedTrackIDs.isEmpty)
    }
}
