// Fonic HiFiTests/Core/AI/RecommendationServiceTests.swift
@testable import Fonic_HiFi
import Foundation
import Testing

@Suite("RecommendationService Tests")
struct RecommendationServiceTests {
    enum InjectedGenerationFailure: Error, CaseIterable {
        case generationFailed
        case unsupportedLocale
    }

    @Test("Fallback greeting keeps the bounded local candidate order")
    @MainActor
    func fallbackGreetingWorks() {
        let service = RecommendationService()
        let candidates = makeCandidates(count: 10)

        let result = service.fallbackTimeBasedGreeting(candidates: candidates)

        let validGreetings = ["Good Morning", "Good Afternoon", "Good Evening", "Late Night"]
        #expect(validGreetings.contains(result.greeting))
        #expect(result.trackIDs == Array(candidates.prefix(5).map(\.trackID)))
    }

    @Test("Local surprise mix returns unique tracks from the candidate pool")
    @MainActor
    func localSurpriseMixWorks() {
        let service = RecommendationService()
        let candidates = makeCandidates(count: 20)

        let trackIDs = service.makeLocalSurpriseMix(candidates: candidates)

        #expect(trackIDs.count == 7)
        #expect(Set(trackIDs).count == trackIDs.count)
        #expect(Set(trackIDs).isSubset(of: Set(candidates.map(\.trackID))))
    }

    @Test("Unavailable model returns fallback without creating a provider")
    @MainActor
    func unavailableModelDoesNotCreateProvider() async throws {
        var providerCreationCount = 0
        let candidates = makeCandidates(count: 8)
        let service = RecommendationService(
            availabilityCheck: { false },
            generationProviderFactory: {
                providerCreationCount += 1
                return StubRecommendationGenerationProvider()
            }
        )

        let greeting = try await service.generateTimeBasedGreeting(
            sessions: [],
            candidates: candidates
        )

        #expect(providerCreationCount == 0)
        #expect(greeting.trackIDs == Array(candidates.prefix(5).map(\.trackID)))
    }

    @Test(
        "Generation and locale failures return the local fallback",
        arguments: InjectedGenerationFailure.allCases
    )
    @MainActor
    func generationFailuresUseFallback(_ failure: InjectedGenerationFailure) async throws {
        let candidates = makeCandidates(count: 8)
        let service = makeService { _ in throw failure }

        let greeting = try await service.generateTimeBasedGreeting(
            sessions: [],
            candidates: candidates
        )

        #expect(greeting.trackIDs == Array(candidates.prefix(5).map(\.trackID)))
    }

    @Test("Generated provider output is validated before publication")
    @MainActor
    func generatedOutputIsValidated() async throws {
        let candidates = makeCandidates(count: 10)
        let generatedGreeting = GeneratedTimeBasedGreeting(
            candidateTokens: [
                "invalid", "T99", "T01", "T01", "T02", "T03", "T04", "T05", "T06",
            ],
            moodDescription: "Injected mood"
        )
        let service = makeService { _ in generatedGreeting }

        let greeting = try await service.generateTimeBasedGreeting(
            sessions: [],
            candidates: candidates
        )

        #expect(greeting.trackIDs == Array(candidates.prefix(5).map(\.trackID)))
    }

    @Test("Cancellation during generation propagates without fallback publication")
    @MainActor
    func cancellationPropagates() async {
        let service = makeService { _ in throw CancellationError() }

        await #expect(throws: CancellationError.self) {
            _ = try await service.generateTimeBasedGreeting(
                sessions: [],
                candidates: makeCandidates(count: 5)
            )
        }
    }

    @Test("Greeting generation is serialized for a shared provider")
    @MainActor
    func sharedProviderRequestsAreSerialized() async throws {
        var activeRequestCount = 0
        var maximumActiveRequestCount = 0
        let candidates = makeCandidates(count: 8)
        let service = makeService { _ in
            activeRequestCount += 1
            maximumActiveRequestCount = max(maximumActiveRequestCount, activeRequestCount)
            await Task.yield()
            activeRequestCount -= 1
            return GeneratedTimeBasedGreeting(
                candidateTokens: ["T01", "T02", "T03", "T04", "T05"],
                moodDescription: "Injected"
            )
        }

        async let first = service.generateTimeBasedGreeting(
            sessions: [],
            candidates: candidates
        )
        async let second = service.generateTimeBasedGreeting(
            sessions: [],
            candidates: candidates
        )

        _ = try await (first, second)
        #expect(maximumActiveRequestCount == 1)
    }

    @Test("Generated recommendations reject unknown, duplicate, and excess tokens")
    @MainActor
    func generatedRecommendationsValidateTokens() {
        let candidates = makeCandidates(count: 8)
        let offeredCandidates = RecommendationService.promptCandidates(from: candidates)
        let generatedGreeting = GeneratedTimeBasedGreeting(
            candidateTokens: [
                "T01", "unknown", "T02", "T01", "T03", "T04", "T05", "T06",
            ],
            moodDescription: "Morning mix"
        )

        let greeting = RecommendationService.validated(
            generatedGreeting,
            offeredCandidates: offeredCandidates,
            fallback: TimeBasedGreeting(
                greeting: "Good Morning",
                trackIDs: Array(candidates.prefix(5).map(\.trackID)),
                moodDescription: "Local mix"
            )
        )

        #expect(greeting.trackIDs == Array(candidates.prefix(5).map(\.trackID)))
    }

    @Test("A validated result is reused for the same time of day and candidates")
    @MainActor
    func validatedResultIsCached() async throws {
        var generations = 0
        let candidates = makeCandidates(count: 8)
        let provider = StubRecommendationGenerationProvider { _ in
            generations += 1
            return GeneratedTimeBasedGreeting(
                candidateTokens: ["T03", "T01", "T02", "T04", "T05"],
                moodDescription: "Evening wind-down"
            )
        }
        let service = RecommendationService(
            availabilityCheck: { true },
            generationProviderFactory: { provider },
            timePeriodProvider: { .evening }
        )
        #expect(service.cachedTimeBasedGreeting(candidates: candidates) == nil)

        let first = try await service.generateTimeBasedGreeting(sessions: [], candidates: candidates)
        let second = try await service.generateTimeBasedGreeting(sessions: [], candidates: candidates)

        #expect(generations == 1, "Returning to Home must not run the model again")
        #expect(second.trackIDs == first.trackIDs)
        #expect(second.moodDescription == "Evening wind-down")
        #expect(service.cachedTimeBasedGreeting(candidates: candidates)?.trackIDs == first.trackIDs)
        #expect(first.greeting == ListeningPatternAnalyzer.TimePeriod.evening.greeting)
    }

    @Test("New candidates or a new part of the day generate again")
    @MainActor
    func cacheIsKeyedByTimePeriodAndCandidates() async throws {
        var generations = 0
        var period = ListeningPatternAnalyzer.TimePeriod.morning
        let provider = StubRecommendationGenerationProvider { _ in
            generations += 1
            return GeneratedTimeBasedGreeting(
                candidateTokens: ["T01", "T02", "T03", "T04", "T05"],
                moodDescription: "Mix"
            )
        }
        let service = RecommendationService(
            availabilityCheck: { true },
            generationProviderFactory: { provider },
            timePeriodProvider: { period }
        )
        let candidates = makeCandidates(count: 8)

        _ = try await service.generateTimeBasedGreeting(sessions: [], candidates: candidates)
        _ = try await service.generateTimeBasedGreeting(sessions: [], candidates: makeCandidates(count: 8))
        #expect(generations == 2)

        period = .afternoon
        #expect(service.cachedTimeBasedGreeting(candidates: candidates) == nil)
        _ = try await service.generateTimeBasedGreeting(sessions: [], candidates: candidates)
        #expect(generations == 3)
    }

    @Test("A fallback after a failed generation is not cached")
    @MainActor
    func fallbackIsNotCached() async throws {
        var generations = 0
        let provider = StubRecommendationGenerationProvider { _ in
            generations += 1
            throw InjectedGenerationFailure.generationFailed
        }
        let service = RecommendationService(
            availabilityCheck: { true },
            generationProviderFactory: { provider },
            timePeriodProvider: { .lateNight }
        )
        let candidates = makeCandidates(count: 8)

        _ = try await service.generateTimeBasedGreeting(sessions: [], candidates: candidates)
        let retried = try await service.generateTimeBasedGreeting(sessions: [], candidates: candidates)

        #expect(generations == 2)
        #expect(retried.source == .local)
        #expect(service.cachedTimeBasedGreeting(candidates: candidates) == nil)
    }

    @Test("An unavailable model returns the local mix even after a cached result")
    @MainActor
    func unavailableModelSkipsCache() async throws {
        var available = true
        let provider = StubRecommendationGenerationProvider { _ in
            GeneratedTimeBasedGreeting(
                candidateTokens: ["T05", "T04", "T03", "T02", "T01"],
                moodDescription: "Generated"
            )
        }
        let service = RecommendationService(
            availabilityCheck: { available },
            generationProviderFactory: { provider },
            timePeriodProvider: { .morning }
        )
        let candidates = makeCandidates(count: 8)
        _ = try await service.generateTimeBasedGreeting(sessions: [], candidates: candidates)

        available = false
        let greeting = try await service.generateTimeBasedGreeting(sessions: [], candidates: candidates)

        #expect(greeting.source == .local)
        #expect(greeting.trackIDs == Array(candidates.prefix(5).map(\.trackID)))
    }

    @MainActor
    private func makeService(
        greeting: @escaping @MainActor (String) async throws -> GeneratedTimeBasedGreeting
    ) -> RecommendationService {
        let provider = StubRecommendationGenerationProvider(greeting: greeting)
        return RecommendationService(
            availabilityCheck: { true },
            generationProviderFactory: { provider }
        )
    }

    private func makeCandidates(count: Int) -> [RecommendationCandidateData] {
        (0 ..< count).map { index in
            RecommendationCandidateData(
                trackID: UUID(),
                title: "Track \(index)",
                artist: "Artist \(index)",
                album: "Album \(index)",
                genre: index.isMultiple(of: 2) ? "Jazz" : "Rock",
                isFavorite: index.isMultiple(of: 3),
                playCount: count - index
            )
        }
    }
}

@MainActor
private final class StubRecommendationGenerationProvider: RecommendationGenerationProviding {
    private let greeting: @MainActor (String) async throws -> GeneratedTimeBasedGreeting

    init(
        greeting: @escaping @MainActor (String) async throws -> GeneratedTimeBasedGreeting = { _ in
            Issue.record("Unexpected greeting generation")
            return GeneratedTimeBasedGreeting(
                candidateTokens: [],
                moodDescription: ""
            )
        }
    ) {
        self.greeting = greeting
    }

    func generateGreeting(prompt: String) async throws -> GeneratedTimeBasedGreeting {
        try await greeting(prompt)
    }
}
