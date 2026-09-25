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
            greeting: "Good Evening",
            candidateTokens: ["T01", "T02"],
            moodDescription: "A mellow evening mix"
        )

        #expect(result.candidateTokens == ["T01", "T02"])
        #expect(result.moodDescription == "A mellow evening mix")
    }
}
