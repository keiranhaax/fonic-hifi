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
        #expect(service.cachedTimeBasedGreeting(sessions: [], candidates: candidates) == nil)

        let first = try await service.generateTimeBasedGreeting(sessions: [], candidates: candidates)
        let second = try await service.generateTimeBasedGreeting(sessions: [], candidates: candidates)

        #expect(generations == 1, "Returning to Home must not run the model again")
        #expect(second.trackIDs == first.trackIDs)
        #expect(second.moodDescription == "Evening wind-down")
        #expect(service.cachedTimeBasedGreeting(sessions: [], candidates: candidates)?.trackIDs == first.trackIDs)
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
        #expect(service.cachedTimeBasedGreeting(sessions: [], candidates: candidates) == nil)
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
        #expect(service.cachedTimeBasedGreeting(sessions: [], candidates: candidates) == nil)
    }

    @Test("The cache follows every value the prompt prints, not only the candidate ids")
    @MainActor
    func cacheFollowsPromptValues() async throws {
        var generations = 0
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
            timePeriodProvider: { .evening }
        )
        let candidates = makeCandidates(count: 8)
        let session = makeSession(trackID: candidates[0].trackID)
        _ = try await service.generateTimeBasedGreeting(sessions: [], candidates: candidates)

        let changedMetadata = candidates.map { changed($0, isFavorite: !$0.isFavorite) }
        let changedRecency = candidates.map { changed($0, lastPlayed: .now) }
        #expect(service.cachedTimeBasedGreeting(sessions: [], candidates: changedMetadata) == nil)
        #expect(service.cachedTimeBasedGreeting(sessions: [], candidates: changedRecency) == nil)
        #expect(service.cachedTimeBasedGreeting(sessions: [session], candidates: candidates) == nil)
        #expect(service.cachedTimeBasedGreeting(sessions: [], candidates: candidates) != nil)

        _ = try await service.generateTimeBasedGreeting(sessions: [], candidates: candidates)
        #expect(generations == 1, "An unchanged visit reuses the mix")
        _ = try await service.generateTimeBasedGreeting(sessions: [session], candidates: candidates)
        _ = try await service.generateTimeBasedGreeting(sessions: [], candidates: changedMetadata)
        #expect(generations == 3)
    }

    @Test("A superseded request neither publishes nor caches, and a failed second one caches nothing")
    @MainActor
    func supersededRequestDoesNotCache() async throws {
        var calls = 0
        var release: CheckedContinuation<Void, Never>?
        let provider = StubRecommendationGenerationProvider { _ in
            calls += 1
            if calls == 1 {
                // The delayed first request answers with valid tokens even
                // though it was cancelled meanwhile.
                await withCheckedContinuation { release = $0 }
                return GeneratedTimeBasedGreeting(
                    candidateTokens: ["T01", "T02", "T03", "T04", "T05"],
                    moodDescription: "Late"
                )
            }
            throw InjectedGenerationFailure.generationFailed
        }
        let service = RecommendationService(
            availabilityCheck: { true },
            generationProviderFactory: { provider },
            timePeriodProvider: { .evening }
        )
        let candidates = makeCandidates(count: 8)

        let first = Task { try await service.generateTimeBasedGreeting(sessions: [], candidates: candidates) }
        let held = try #require(await waitFor { release })
        first.cancel()
        held.resume()

        await #expect(throws: CancellationError.self) {
            _ = try await first.value
        }
        let second = try await service.generateTimeBasedGreeting(sessions: [], candidates: candidates)
        #expect(second.source == .local)
        #expect(calls == 2)
        #expect(service.cachedTimeBasedGreeting(sessions: [], candidates: candidates) == nil)
    }

    @Test("A request queued behind another checks availability again inside the permit")
    @MainActor
    func queuedRequestRechecksAvailability() async throws {
        var available = true
        var checks = 0
        var calls = 0
        var release: CheckedContinuation<Void, Never>?
        let provider = StubRecommendationGenerationProvider { _ in
            calls += 1
            guard calls == 1 else {
                Issue.record("The queued request reached the provider")
                throw InjectedGenerationFailure.generationFailed
            }
            await withCheckedContinuation { release = $0 }
            return GeneratedTimeBasedGreeting(
                candidateTokens: ["T01", "T02", "T03", "T04", "T05"],
                moodDescription: "Mix"
            )
        }
        let service = RecommendationService(
            availabilityCheck: {
                checks += 1
                return available
            },
            generationProviderFactory: { provider },
            timePeriodProvider: { .evening }
        )
        let candidates = makeCandidates(count: 8)

        let first = Task { try await service.generateTimeBasedGreeting(sessions: [], candidates: candidates) }
        let held = try #require(await waitFor { release })
        let second = Task { try await service.generateTimeBasedGreeting(sessions: [], candidates: candidates) }
        let secondChecked = await waitFor { checks >= 3 ? checks : nil }
        available = false
        // Released before any requirement can stop the test, so nothing hangs.
        held.resume()
        try #require(secondChecked != nil, "The second request passed its first check")

        #expect(try await first.value.source == .onDeviceModel)
        #expect(try await second.value.source == .local)
        #expect(calls == 1, "The queued request must not reach the provider")
    }

    @Test("A request cancelled while the in-permit check finds the model unavailable ends as cancelled")
    @MainActor
    func cancellationDuringTheInPermitCheckWins() async throws {
        var checks = 0
        var hold: CheckedContinuation<Void, Never>?
        let service = RecommendationService(
            availabilityCheck: {
                checks += 1
                guard checks == 2 else { return true }
                await withCheckedContinuation { hold = $0 }
                return false
            },
            generationProviderFactory: {
                StubRecommendationGenerationProvider { _ in
                    Issue.record("No provider call is expected")
                    throw InjectedGenerationFailure.generationFailed
                }
            },
            timePeriodProvider: { .evening }
        )

        let request = Task { try await service.generateTimeBasedGreeting(sessions: [], candidates: makeCandidates(count: 8)) }
        let held = await waitFor { hold }
        request.cancel()
        held?.resume()
        try #require(held != nil, "The request reached the in-permit check")

        await #expect(throws: CancellationError.self) {
            _ = try await request.value
        }
    }

    @Test("One more play inside a bucket keeps the cached mix; a new bucket does not")
    @MainActor
    func cacheSurvivesAPlayInsideItsBucket() async throws {
        var generations = 0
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
            timePeriodProvider: { .evening }
        )
        var candidates = makeCandidates(count: 8)
        candidates[0] = changed(candidates[0], lastPlayed: .now, playCount: 8)
        let favorite = candidates[0].trackID
        let sessions = (0 ..< 10).map { _ in makeSession(trackID: favorite) }
        _ = try await service.generateTimeBasedGreeting(sessions: sessions, candidates: candidates)

        var playedOnce = candidates
        playedOnce[0] = changed(candidates[0], playCount: 9)
        let moreSessions = [makeSession(trackID: favorite)] + sessions
        #expect(service.cachedTimeBasedGreeting(sessions: moreSessions, candidates: playedOnce) != nil)
        _ = try await service.generateTimeBasedGreeting(sessions: moreSessions, candidates: playedOnce)
        #expect(generations == 1, "A play that changes no printed bucket reuses the mix")

        var manyPlays = candidates
        manyPlays[0] = changed(candidates[0], playCount: 20)
        #expect(service.cachedTimeBasedGreeting(sessions: moreSessions, candidates: manyPlays) == nil)
    }

    @Test("Zero valid tokens give the fallback; one or five record exactly the model's picks")
    @MainActor
    func modelPicksFollowValidTokens() {
        let candidates = makeCandidates(count: 8)
        let offeredCandidates = RecommendationService.promptCandidates(from: candidates)
        let fallback = TimeBasedGreeting(
            greeting: "Good Morning",
            trackIDs: Array(candidates.prefix(5).map(\.trackID)),
            moodDescription: "Local mix"
        )
        let validated = { (tokens: [String]) in
            RecommendationService.validated(
                GeneratedTimeBasedGreeting(candidateTokens: tokens, moodDescription: "Mix"),
                offeredCandidates: offeredCandidates,
                fallback: fallback
            )
        }

        let none = validated(["T99", "bad"])
        #expect(none.source == .local)
        #expect(none.modelPickedTrackIDs.isEmpty)

        let one = validated(["T07", "T99", "T07"])
        #expect(one.source == .onDeviceModel)
        #expect(one.modelPickedTrackIDs == [candidates[6].trackID])
        #expect(one.trackIDs == [candidates[6].trackID] + candidates.prefix(4).map(\.trackID))

        let five = validated(["T08", "T07", "T06", "T05", "T04"])
        #expect(five.modelPickedTrackIDs == [7, 6, 5, 4, 3].map { candidates[$0].trackID })
        #expect(five.trackIDs == five.modelPickedTrackIDs)
    }

    @Test("The prompt asks for a mood within the tile's title bound")
    @MainActor
    func promptCarriesTheTitleBound() async throws {
        var prompt = ""
        let service = makeService { received in
            prompt = received
            return GeneratedTimeBasedGreeting(candidateTokens: ["T01"], moodDescription: "Mix")
        }

        _ = try await service.generateTimeBasedGreeting(sessions: [], candidates: makeCandidates(count: 5))

        #expect(prompt.contains("at most \(RecommendationService.mixTitleCharacterLimit) characters"))
    }

    #if DEBUG
    @Test("UI-test launches report the model unavailable unless they ask for the generated mix")
    @MainActor
    func uiTestServiceIsOptIn() async throws {
        #expect(RecommendationService.uiTestService(launchArguments: ["-UITestGeneratedMix"]) == nil)
        let local = try #require(RecommendationService.uiTestService(launchArguments: ["-UITestPreviewData"]))
        #expect(await local.isFoundationModelsAvailable() == false)

        let generated = try #require(
            RecommendationService.uiTestService(launchArguments: ["-UITestPreviewData", "-UITestGeneratedMix"])
        )
        let candidates = (1 ... 6).map { index in
            RecommendationCandidateData(
                trackID: UUID(), title: "Mix Track \(index)", artist: "Mix Artist \(index)", album: "Mix Album"
            )
        }
        let mix = try await generated.generateTimeBasedGreeting(sessions: [], candidates: candidates.reversed())

        let idsByTitle = Dictionary(uniqueKeysWithValues: candidates.map { ($0.title, $0.trackID) })
        #expect(mix.source == .onDeviceModel)
        #expect(mix.moodDescription == UITestRecommendationGenerationProvider.mood)
        #expect(mix.modelPickedTrackIDs == UITestRecommendationGenerationProvider.pickedTitles.compactMap { idsByTitle[$0] })
        #expect(mix.modelPickedTrackIDs.count == 5)
    }
    #endif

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

    private func changed(
        _ candidate: RecommendationCandidateData,
        isFavorite: Bool? = nil,
        lastPlayed: Date? = nil,
        playCount: Int? = nil
    ) -> RecommendationCandidateData {
        RecommendationCandidateData(
            trackID: candidate.trackID,
            title: candidate.title,
            artist: candidate.artist,
            album: candidate.album,
            genre: candidate.genre,
            year: candidate.year,
            isFavorite: isFavorite ?? candidate.isFavorite,
            playCount: playCount ?? candidate.playCount,
            lastPlayed: lastPlayed ?? candidate.lastPlayed
        )
    }

    /// Yields until `value` returns something, for at most a bounded number
    /// of turns, so a test whose provider is never reached fails instead of hanging.
    @MainActor
    private func waitFor<Value>(_ value: () -> Value?) async -> Value? {
        for _ in 0 ..< 1_000 {
            if let found = value() { return found }
            await Task.yield()
        }
        return value()
    }

    private func makeSession(trackID: UUID) -> ListeningSessionData {
        ListeningSessionData(
            id: UUID(),
            trackId: trackID,
            startedAt: .now,
            endedAt: nil,
            durationListened: 180,
            trackDuration: 200,
            completionPercentage: 0.9,
            wasSkipped: false,
            wasCompleted: true,
            hourOfDay: 20,
            dayOfWeek: 3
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
