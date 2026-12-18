@testable import Fonic_HiFi
import Foundation
import SwiftData
import XCTest

@MainActor
final class HomeCompositionTests: XCTestCase {
    private var calendar: Calendar {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(identifier: "UTC") ?? .gmt
        return calendar
    }

    private func date(hour: Int, minute: Int = 0) throws -> Date {
        let components = DateComponents(year: 2026, month: 9, day: 26, hour: hour, minute: minute)
        return try XCTUnwrap(calendar.date(from: components))
    }

    private func makeTracks(_ count: Int, prefix: String = "Track") -> [Track] {
        (0 ..< count).map { index in
            Track(
                url: URL(fileURLWithPath: "/tmp/\(prefix)-\(index).flac"),
                title: "\(prefix) \(index)",
                artist: "Artist",
                audioFormat: "FLAC"
            )
        }
    }

    // MARK: - Header greeting

    func testHeaderUsesTheRecommendationTimePeriodForEveryHour() throws {
        for hour in 0 ..< 24 {
            for minute in [0, 59] {
                XCTAssertEqual(
                    HomeGreeting.timePeriod(at: try date(hour: hour, minute: minute), calendar: calendar),
                    ListeningPatternAnalyzer.timePeriod(for: hour),
                    "Header and recommendations disagree at \(hour):\(minute)"
                )
            }
        }
    }

    func testHeaderAfterMidnightIsLateNightNotEvening() throws {
        let title = HomeGreeting.title(at: try date(hour: 0, minute: 20), calendar: calendar)

        XCTAssertEqual(title.key, "Late-night listening")
    }

    func testHeaderTitlesFollowTimePeriodBoundaries() throws {
        let expectations: [(hour: Int, minute: Int, key: String)] = [
            (4, 59, "Late-night listening"),
            (5, 0, "Good morning"),
            (11, 59, "Good morning"),
            (12, 0, "Good afternoon"),
            (16, 59, "Good afternoon"),
            (17, 0, "Good evening"),
            (20, 59, "Good evening"),
            (21, 0, "Late-night listening"),
        ]

        for expectation in expectations {
            let title = HomeGreeting.title(
                at: try date(hour: expectation.hour, minute: expectation.minute),
                calendar: calendar
            )
            XCTAssertEqual(title.key, expectation.key, "\(expectation.hour):\(expectation.minute)")
        }
    }

    // MARK: - Generated mix copy

    func testGeneratedMixShowsTheModelsMoodVerbatim() {
        let copy = HomeGeneratedMixCopy(mix: generatedMix(mood: "  Night Drive "), trackCount: 5)

        XCTAssertEqual(copy.title, "Night Drive")
        XCTAssertEqual(copy.caption, String(localized: "Generated on device"))
    }

    func testBlankOrOverlongMoodGetsTheShortFallbackTitle() {
        let limit = RecommendationService.mixTitleCharacterLimit
        let fallback = HomeGeneratedMixCopy.title(mood: "")
        let fitting = String(repeating: "a", count: limit)

        XCTAssertEqual(HomeGeneratedMixCopy.title(mood: " \n "), fallback)
        XCTAssertEqual(HomeGeneratedMixCopy.title(mood: "Mellow picks for winding down"), fallback)
        XCTAssertEqual(HomeGeneratedMixCopy.title(mood: fitting + "a"), fallback)
        XCTAssertEqual(HomeGeneratedMixCopy.title(mood: fitting), fitting)
        XCTAssertLessThanOrEqual(fallback.count, limit, "The fallback must fit the same bound")
    }

    func testAccessibilityValueCarriesTheAttribution() {
        let copy = HomeGeneratedMixCopy(mix: generatedMix(mood: "Night Drive"), trackCount: 5)

        XCTAssertTrue(copy.accessibilityValue.contains(String(localized: "Generated on device")))
    }

    // MARK: - Generated mix slot

    func testZeroToFourCandidatesOpenNoSlotAndFiveDo() {
        for count in 0 ... 4 {
            XCTAssertFalse(RecommendationService.offersEnoughCandidates(makeCandidates(count)), "\(count) candidates")
        }
        XCTAssertTrue(RecommendationService.offersEnoughCandidates(makeCandidates(5)))

        var slot = HomeMixSlot<MixTrack>()
        slot.applyLoad(.noGeneration, request: 1, kept: [], rowOnScreen: false)
        XCTAssertEqual(slot.phase, .absent)
    }

    func testGenerationWithNoEarlierMixShowsThePlaceholderAndTheMixReplacesIt() {
        let tracks = makeMixTracks(5)
        var slot = HomeMixSlot<MixTrack>()

        slot.applyLoad(.generating, request: 1, kept: [], rowOnScreen: false)
        XCTAssertEqual(slot.phase, .pending)

        slot.applyGeneration(generatedMix(tracks, picks: 5), resolved: tracks, request: 1, rowOnScreen: true)
        XCTAssertEqual(slot.phase, .playable, "The mix replaces the placeholder in place, on screen too")
        XCTAssertEqual(slot.tracks.map(\.id), tracks.map(\.id))
    }

    func testCacheHitShowsTheMixWithNoPlaceholder() {
        let tracks = makeMixTracks(5)
        var slot = HomeMixSlot<MixTrack>()

        slot.applyLoad(.cached(generatedMix(tracks, picks: 5), resolved: tracks), request: 1, kept: [], rowOnScreen: false)

        XCTAssertEqual(slot.phase, .playable)
        XCTAssertNil(slot.generatingRequest)
    }

    func testLocalResultShowsNoTile() {
        let tracks = makeMixTracks(5)
        let local = TimeBasedGreeting(greeting: "Good Evening", trackIDs: tracks.map(\.id), moodDescription: "Local")
        var slot = HomeMixSlot<MixTrack>()

        slot.applyLoad(.cached(local, resolved: tracks), request: 1, kept: [], rowOnScreen: false)
        XCTAssertEqual(slot.phase, .absent)

        slot.applyLoad(.generating, request: 2, kept: [], rowOnScreen: false)
        slot.applyGeneration(local, resolved: tracks, request: 2, rowOnScreen: false)
        XCTAssertEqual(slot.phase, .absent, "A fallback is never shown as generated")
    }

    func testFailedFirstGenerationClosesTheSlot() {
        var slot = HomeMixSlot<MixTrack>()
        slot.applyLoad(.generating, request: 1, kept: [], rowOnScreen: false)

        slot.applyGeneration(nil, resolved: [], request: 1, rowOnScreen: true)

        XCTAssertEqual(slot.phase, .absent)
    }

    func testRefreshKeepsTheMixAndDropsDeletedAndUnavailableTracks() {
        let tracks = makeMixTracks(5)
        var slot = playableSlot(tracks, picks: 2)
        let unavailable = MixTrack(id: tracks[1].id, isMixEligible: false)
        let readAgain = [tracks[0], unavailable, tracks[3], tracks[4]]

        slot.applyLoad(.generating, request: 2, kept: readAgain, rowOnScreen: true)

        XCTAssertEqual(slot.phase, .playable, "No placeholder replaces an earlier mix")
        XCTAssertEqual(slot.tracks.map(\.id), [tracks[0].id, tracks[3].id, tracks[4].id])
    }

    func testFailedRefreshKeepsTheMix() {
        let tracks = makeMixTracks(5)
        var slot = playableSlot(tracks, picks: 5)

        slot.applyLoad(.generating, request: 2, kept: tracks, rowOnScreen: true)
        slot.applyGeneration(nil, resolved: [], request: 2, rowOnScreen: true)
        XCTAssertEqual(slot.phase, .playable)

        slot.applyLoad(.noGeneration, request: 3, kept: tracks, rowOnScreen: true)
        XCTAssertEqual(slot.phase, .playable, "An unavailable model or too few candidates keep the mix too")
    }

    func testSlotThatWouldOpenOnScreenWaitsForTheNextAppearance() {
        let tracks = makeMixTracks(5)
        let mix = generatedMix(tracks, picks: 5)
        var slot = HomeMixSlot<MixTrack>()

        slot.applyLoad(.generating, request: 1, kept: [], rowOnScreen: true)
        XCTAssertEqual(slot.phase, .absent, "A placeholder would move the tiles under a finger")
        slot.applyGeneration(mix, resolved: tracks, request: 1, rowOnScreen: true)
        XCTAssertEqual(slot.phase, .absent)

        slot.openWaitingMix(resolved: tracks)
        XCTAssertEqual(slot.phase, .playable)
        XCTAssertNil(slot.waitingMix)
    }

    func testCachedMixThatWouldOpenOnScreenWaitsToo() {
        let tracks = makeMixTracks(5)
        var slot = HomeMixSlot<MixTrack>()

        slot.applyLoad(.cached(generatedMix(tracks, picks: 5), resolved: tracks), request: 1, kept: [], rowOnScreen: true)
        XCTAssertEqual(slot.phase, .absent)

        slot.applyLoad(.noGeneration, request: 2, kept: [], rowOnScreen: false)
        slot.openWaitingMix(resolved: tracks)
        XCTAssertEqual(slot.phase, .playable)
    }

    func testOneModelPickKeepsTheTileAndLosingTheLastClosesIt() {
        let tracks = makeMixTracks(5)
        var slot = playableSlot(tracks, picks: 1)
        XCTAssertEqual(slot.phase, .playable)

        let survivors = slot.keep(resolved: Array(tracks.dropFirst()))

        XCTAssertTrue(survivors.isEmpty, "The local fill alone is not a generated mix")
        XCTAssertEqual(slot.phase, .absent)
    }

    func testMixWithNoValidPickIsNeverPlayable() {
        let tracks = makeMixTracks(5)
        let noPicks = TimeBasedGreeting(
            greeting: "Good Evening", trackIDs: tracks.map(\.id), moodDescription: "Mix", source: .onDeviceModel
        )

        XCTAssertTrue(HomeMixSlot<MixTrack>.displayableTracks(of: noPicks, resolved: tracks).isEmpty)
    }

    func testTapPlaysSurvivorsInMixOrderOnce() throws {
        let tracks = makeMixTracks(5)
        var slot = playableSlot(tracks, picks: 5)

        let played = try slot.tap { _ in [tracks[4], tracks[0], tracks[2], tracks[0]] }

        XCTAssertEqual(played.map(\.id), [tracks[0].id, tracks[2].id, tracks[4].id])
        XCTAssertEqual(slot.phase, .playable)
    }

    func testTapPlaysTheFillsWhenTheLastPickIsGoneAndClosesTheSlot() throws {
        let tracks = makeMixTracks(5)
        var slot = playableSlot(tracks, picks: 1)

        let played = try slot.tap { _ in Array(tracks.dropFirst()) }

        XCTAssertEqual(played.map(\.id), tracks.dropFirst().map(\.id), "An accepted tap plays what survives")
        XCTAssertEqual(slot.phase, .absent, "The tile no longer qualifies as generated")
    }

    func testTapWithNoSurvivorPlaysNothingAndClosesTheSlot() throws {
        let tracks = makeMixTracks(5)
        var slot = playableSlot(tracks, picks: 5)

        let played = try slot.tap { _ in tracks.map { MixTrack(id: $0.id, isMixEligible: false) } }

        XCTAssertTrue(played.isEmpty)
        XCTAssertEqual(slot.phase, .absent)
    }

    func testTapWhoseReadFailsLeavesTheSlotAndPlaysNothing() {
        let tracks = makeMixTracks(5)
        var slot = playableSlot(tracks, picks: 5)

        XCTAssertThrowsError(try slot.tap { _ in throw CocoaError(.fileReadUnknown) })

        XCTAssertEqual(slot.phase, .playable)
        XCTAssertEqual(slot.tracks.map(\.id), tracks.map(\.id))
    }

    func testCachedReplacementForAnOccupiedSlotAppliesInPlace() {
        let old = makeMixTracks(5)
        let new = makeMixTracks(5)
        var slot = playableSlot(old, picks: 5)

        slot.applyLoad(.cached(generatedMix(new, picks: 5), resolved: new), request: 2, kept: [], rowOnScreen: true)

        XCTAssertEqual(slot.phase, .playable)
        XCTAssertEqual(slot.tracks.map(\.id), new.map(\.id))
        XCTAssertNil(slot.waitingMix, "A replacement for an open slot does not wait")
    }

    func testRefreshWhoseMixLostItsPicksShowsThePlaceholderInItsPlace() {
        let tracks = makeMixTracks(5)
        var slot = playableSlot(tracks, picks: 1)

        slot.applyLoad(.generating, request: 2, kept: Array(tracks.dropFirst()), rowOnScreen: true)

        XCTAssertEqual(slot.phase, .pending, "The slot stays open while a new mix is generated")
        XCTAssertEqual(slot.pendingOwner, 2)
    }

    // MARK: - Mix reads within a Home load

    func testFailingSessionReadOnFirstLoadRunsNoModelAndReportsIt() async throws {
        var reported: [Error] = []
        let load = mixLoad(sessions: { throw CocoaError(.fileReadUnknown) }, report: { reported.append($0) })

        let result = try await load.run(current: nil, currentTracks: [])

        guard case .noGeneration = result.outcome else { return XCTFail("A failed read runs no model") }
        XCTAssertNil(result.inputs)
        XCTAssertEqual(reported.count, 1)
    }

    func testFailingCandidateReadAfterTheLastPickDisappearedStillReadsTheMixAgain() async throws {
        let tracks = makeMixTracks(5)
        var slot = playableSlot(tracks, picks: 1)
        let load = mixLoad(
            candidates: { throw CocoaError(.fileReadUnknown) },
            resolve: { _ in Array(tracks.dropFirst()) }
        )

        let result = try await load.run(current: slot.mix, currentTracks: slot.tracks)
        slot.applyLoad(result.outcome, request: 2, kept: result.kept, rowOnScreen: true)

        XCTAssertEqual(result.kept.map(\.id), tracks.dropFirst().map(\.id))
        XCTAssertEqual(slot.phase, .absent, "A mix with no model pick left closes")
    }

    func testFailedCachedLookupReportsOnceAndRunsNoModel() async throws {
        let cached = generatedMix(makeMixTracks(5), picks: 5)
        var reports = 0
        let load = mixLoad(cached: cached, resolve: { _ in throw CocoaError(.fileReadUnknown) }, report: { _ in reports += 1 })

        let result = try await load.run(current: nil, currentTracks: [])

        guard case .noGeneration = result.outcome else { return XCTFail("A cache hit whose tracks can't be read runs no model") }
        XCTAssertNil(result.inputs)
        XCTAssertEqual(reports, 1)
    }

    func testFailedKeptLookupKeepsTheCurrentTracksAndRunsNoModel() async throws {
        let tracks = makeMixTracks(5)
        let slot = playableSlot(tracks, picks: 5)
        var reports = 0
        var candidateReads = 0
        let load = mixLoad(
            candidates: {
                candidateReads += 1
                return []
            },
            resolve: { _ in throw CocoaError(.fileReadUnknown) },
            report: { _ in reports += 1 }
        )

        let result = try await load.run(current: slot.mix, currentTracks: slot.tracks)

        guard case .noGeneration = result.outcome else { return XCTFail("A failed kept lookup runs no model") }
        XCTAssertEqual(result.kept.map(\.id), tracks.map(\.id))
        XCTAssertNil(result.inputs)
        XCTAssertEqual(reports, 1)
        XCTAssertEqual(candidateReads, 0)
    }

    func testCancellationFromAResolverEndsTheLoad() async {
        let tracks = makeMixTracks(5)
        let slot = playableSlot(tracks, picks: 5)
        for current in [slot.mix, nil] {
            let load = mixLoad(cached: generatedMix(tracks, picks: 5), resolve: { _ in throw CancellationError() })
            do {
                _ = try await load.run(current: current, currentTracks: slot.tracks)
                XCTFail("Cancellation must not become a mix read failure")
            } catch {
                XCTAssertTrue(error is CancellationError)
            }
        }
    }

    func testMixLoadStopsWhenTheLoadIsSuperseded() async {
        let load = mixLoad(checkCurrent: { throw CancellationError() })

        do {
            _ = try await load.run(current: nil, currentTracks: [])
            XCTFail("A superseded load must not decide the slot")
        } catch {
            XCTAssertTrue(error is CancellationError)
        }
    }

    func testMixLoadPrefersACachedMixAndOtherwiseGeneratesOnlyOnScreen() async throws {
        let tracks = makeMixTracks(5)
        let cached = generatedMix(tracks, picks: 5)

        let hit = try await mixLoad(cached: cached, resolve: { _ in tracks }).run(current: nil, currentTracks: [])
        let visible = try await mixLoad().run(current: nil, currentTracks: [])
        let hidden = try await mixLoad(canRunModel: false).run(current: nil, currentTracks: [])

        guard case .cached = hit.outcome, case .generating = visible.outcome, case .noGeneration = hidden.outcome else {
            return XCTFail("Unexpected outcomes")
        }
    }

    func testLateResultOfASupersededLoadIsIgnored() {
        let tracks = makeMixTracks(5)
        var slot = HomeMixSlot<MixTrack>()
        slot.applyLoad(.generating, request: 1, kept: [], rowOnScreen: false)

        slot.beginLoad(2)
        slot.applyLoad(.noGeneration, request: 2, kept: [], rowOnScreen: false)
        slot.applyGeneration(generatedMix(tracks, picks: 5), resolved: tracks, request: 1, rowOnScreen: false)

        XCTAssertEqual(slot.phase, .absent)
    }

    func testGeneratedTileLeadsAndLocalTilesKeepTheirOrderAndIDs() {
        let mostListened = makeTracks(2, prefix: "Played")
        let favoriteTrack = makeTracks(1, prefix: "Favorite")[0]
        let mixTracks = makeTracks(5, prefix: "Mixed")
        let copy = HomeGeneratedMixCopy(mix: generatedMix(mood: "Night Drive"), trackCount: mixTracks.count)

        let pending = HomeCollection.madeForYou(
            generated: .pending, mostListened: mostListened, favorites: [favoriteTrack], rediscover: []
        )
        let playable = HomeCollection.madeForYou(
            generated: .playable(copy, tracks: mixTracks), mostListened: mostListened, favorites: [favoriteTrack], rediscover: []
        )

        XCTAssertEqual(pending.map(\.kind), [.generated, .mix, .favorites])
        XCTAssertTrue(pending[0].isPlaceholder)
        XCTAssertEqual(playable.map(\.id), pending.map(\.id), "The mix replaces the placeholder in place")
        XCTAssertFalse(playable[0].isPlaceholder)
        XCTAssertEqual(playable[0].tracks.map(\.id), mixTracks.map(\.id))
    }

    // MARK: - Content de-duplication

    func testSpotlightAndShelfNeverRepeatATrack() {
        let tracks = makeTracks(10)

        let additions = HomeRecentAdditions(
            tracks: tracks,
            spotlightLimit: HomeRecentAdditions.spotlightLimit(isAccessibilitySize: false)
        )

        XCTAssertEqual(additions.spotlight.map(\.id), tracks.prefix(5).map(\.id))
        XCTAssertEqual(additions.shelf.map(\.id), tracks.dropFirst(5).map(\.id))
        XCTAssertTrue(Set(additions.spotlight.map(\.id)).isDisjoint(with: additions.shelf.map(\.id)))
    }

    func testAccessibilitySpotlightHandsTheRestToTheShelf() {
        let tracks = makeTracks(4)

        let additions = HomeRecentAdditions(
            tracks: tracks,
            spotlightLimit: HomeRecentAdditions.spotlightLimit(isAccessibilitySize: true)
        )

        XCTAssertEqual(additions.spotlight.map(\.id), [tracks[0].id])
        XCTAssertEqual(additions.shelf.map(\.id), tracks.dropFirst().map(\.id))
    }

    func testSmallLibraryFillsOnlyTheSpotlight() {
        let tracks = makeTracks(3)

        let additions = HomeRecentAdditions(tracks: tracks, spotlightLimit: 5)

        XCTAssertEqual(additions.spotlight.map(\.id), tracks.map(\.id))
        XCTAssertTrue(additions.shelf.isEmpty)
    }

    /// The card used to read Album.isFavorite, which nothing but the UI-test
    /// seed writes, so it never appeared for a hearted track.
    func testFavoritesCardComesFromHeartedTracks() async throws {
        let schema = Schema(versionedSchema: SchemaV5.self)
        let container = try ModelContainer(
            for: schema,
            configurations: [ModelConfiguration(schema: schema, isStoredInMemoryOnly: true, cloudKitDatabase: .none)]
        )
        let dataManager = DataManager(container: container, isFallback: false)
        let hearted = makeTracks(1, prefix: "Hearted")[0]
        let other = makeTracks(1, prefix: "Other")[0]
        [hearted, other].forEach(container.mainContext.insert)
        try container.mainContext.save()
        try await dataManager.trackDataActor.setFavorite(trackUUID: hearted.id, isFavorite: true)

        let favorites = try await dataManager.getFavoriteTracks(limit: 10).map { $0.asTrackRepresentation() }
        let collections = HomeCollection.madeForYou(generated: nil, mostListened: [], favorites: favorites, rediscover: [])

        XCTAssertEqual(collections.map(\.kind), [.favorites])
        XCTAssertEqual(collections.first?.tracks.map(\.id), [hearted.id])
    }

    func testScaledCardWidthsStayInsideTheShelf() {
        // Default text: the scaled width is used as is.
        XCTAssertEqual(HomeCardMetrics.cappedWidth(scaled: 140, available: 402, inset: 48), 140)
        // Largest accessibility sizes: capped to what the shelf shows.
        XCTAssertEqual(HomeCardMetrics.cappedWidth(scaled: 430, available: 402, inset: 48), 354)
        // Not yet measured: no cap.
        XCTAssertEqual(HomeCardMetrics.cappedWidth(scaled: 430, available: 0, inset: 48), 430)
    }

    func testGeneratedMixKeepsOnlyTracksThatStillExist() async throws {
        let schema = Schema(versionedSchema: SchemaV5.self)
        let container = try ModelContainer(
            for: schema,
            configurations: [ModelConfiguration(schema: schema, isStoredInMemoryOnly: true, cloudKitDatabase: .none)]
        )
        let dataManager = DataManager(container: container, isFallback: false)
        let tracks = makeTracks(4, prefix: "Mixed")
        tracks.forEach(container.mainContext.insert)
        try container.mainContext.save()
        let mix = TimeBasedGreeting(
            greeting: "Good Evening",
            trackIDs: tracks.map(\.id),
            moodDescription: "Generated",
            source: .onDeviceModel,
            modelPickedTrackIDs: [tracks[0].id, tracks[1].id]
        )
        var slot = HomeMixSlot<Track>()
        slot.applyLoad(
            .cached(mix, resolved: try dataManager.fetchMixTracks(by: mix.trackIDs)),
            request: 1,
            kept: [],
            rowOnScreen: false
        )
        var tapped = slot

        // Another context deletes one track and quarantines two, one with a
        // miss count but no timestamps, which `isAvailable` still reports as
        // available, while Home holds the original models.
        let other = ModelContext(container)
        let removedID = tracks[1].id
        let quarantined = [tracks[0].id, tracks[2].id]
        try other.fetch(FetchDescriptor<Track>(predicate: #Predicate { $0.id == removedID })).forEach(other.delete)
        for track in try other.fetch(FetchDescriptor<Track>(predicate: #Predicate { quarantined.contains($0.id) })) {
            track.unavailableCheckCount = 1
            track.unavailableSince = nil
            track.availabilityLastCheckedAt = nil
        }
        try other.save()

        let readAgain = try dataManager.fetchMixTracks(by: mix.trackIDs)
        XCTAssertEqual(readAgain.map(\.id), [tracks[3].id], "Only tracks with no miss remain")

        slot.applyLoad(.generating, request: 2, kept: readAgain, rowOnScreen: true)
        XCTAssertEqual(slot.phase, .pending, "No model pick is left, so the slot waits for the new mix in place")
        XCTAssertNil(slot.mix)

        let played = try tapped.tap { ids in try dataManager.fetchMixTracks(by: ids) }
        XCTAssertEqual(played.map(\.id), [tracks[3].id], "A tap plays the survivor read from the store")
        XCTAssertEqual(tapped.phase, .absent)
    }

    func testMixNeedsListeningHistoryOfItsOwn() {
        let collections = HomeCollection.madeForYou(generated: nil, mostListened: [], favorites: [], rediscover: [])

        XCTAssertTrue(collections.isEmpty, "My Mix must not borrow recently added tracks")
    }

    func testEachCollectionPlaysOnlyItsOwnSet() throws {
        let mostListened = makeTracks(2, prefix: "Played")
        let rediscover = makeTracks(1, prefix: "Neglected")
        let favoriteTrack = makeTracks(1, prefix: "Favorite")[0]

        let collections = HomeCollection.madeForYou(
            generated: nil,
            mostListened: mostListened,
            favorites: [favoriteTrack],
            rediscover: rediscover
        )

        XCTAssertEqual(collections.map(\.kind), [.mix, .favorites, .rediscover])
        XCTAssertEqual(collections[0].tracks.map(\.id), mostListened.map(\.id))
        XCTAssertEqual(collections[1].tracks.map(\.id), [favoriteTrack.id])
        XCTAssertEqual(collections[2].tracks.map(\.id), rediscover.map(\.id))
    }
    // MARK: - Helpers

    private func makeMixTracks(_ count: Int) -> [MixTrack] {
        (0 ..< count).map { _ in MixTrack(id: UUID(), isMixEligible: true) }
    }

    private func makeCandidates(_ count: Int) -> [RecommendationCandidateData] {
        (0 ..< count).map { index in
            RecommendationCandidateData(trackID: UUID(), title: "Track \(index)", artist: "Artist \(index)", album: "Album")
        }
    }

    /// A model result over `tracks` whose first `picks` tracks the model chose.
    private func generatedMix(_ tracks: [MixTrack] = [], picks: Int = 0, mood: String = "Night Drive") -> TimeBasedGreeting {
        TimeBasedGreeting(
            greeting: "Good Evening",
            trackIDs: tracks.map(\.id),
            moodDescription: mood,
            source: .onDeviceModel,
            modelPickedTrackIDs: tracks.prefix(picks).map(\.id)
        )
    }

    private func mixLoad(
        candidates: (@MainActor () async throws -> [RecommendationCandidateData])? = nil,
        sessions: @escaping @MainActor () async throws -> [ListeningSessionData] = { [] },
        cached: TimeBasedGreeting? = nil,
        resolve: @escaping @MainActor ([UUID]) throws -> [MixTrack] = { _ in [] },
        canRunModel: Bool = true,
        checkCurrent: @escaping @MainActor () throws -> Void = {},
        report: @escaping @MainActor (Error) -> Void = { _ in }
    ) -> HomeMixLoad<MixTrack> {
        let offered = makeCandidates(8)
        return HomeMixLoad(
            isModelAvailable: { true },
            readCandidates: candidates ?? { offered },
            readSessions: sessions,
            cachedMix: { _, _ in cached },
            resolve: resolve,
            canRunModel: { canRunModel },
            checkCurrent: checkCurrent,
            report: report
        )
    }

    private func playableSlot(_ tracks: [MixTrack], picks: Int) -> HomeMixSlot<MixTrack> {
        var slot = HomeMixSlot<MixTrack>()
        slot.applyLoad(.cached(generatedMix(tracks, picks: picks), resolved: tracks), request: 1, kept: [], rowOnScreen: false)
        return slot
    }
}

private struct MixTrack: HomeMixTrack {
    let id: UUID
    let isMixEligible: Bool
}
