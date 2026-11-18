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

    // MARK: - Recommendation card

    func testLocalRecommendationsDescribeTheMixInsteadOfRepeatingTheGreeting() {
        let greeting = TimeBasedGreeting(
            greeting: ListeningPatternAnalyzer.TimePeriod.lateNight.greeting,
            trackIDs: [UUID()],
            moodDescription: "A mix from your library"
        )

        let copy = HomeRecommendationCopy(greeting: greeting, trackCount: 1)

        XCTAssertNotEqual(copy.title, greeting.greeting)
        XCTAssertFalse(copy.isGeneratedOnDevice)
        XCTAssertFalse(copy.accessibilityValue.contains(String(localized: "Generated on device")))
    }

    func testOnDeviceRecommendationsShowGeneratedMoodAndLabel() {
        let greeting = TimeBasedGreeting(
            greeting: "Good Evening",
            trackIDs: [UUID()],
            moodDescription: "Mellow picks for winding down",
            source: .onDeviceModel
        )

        let copy = HomeRecommendationCopy(greeting: greeting, trackCount: 5)

        XCTAssertEqual(copy.title, "Mellow picks for winding down")
        XCTAssertTrue(copy.isGeneratedOnDevice)
        XCTAssertTrue(copy.accessibilityValue.contains(String(localized: "Generated on device")))
    }

    func testBlankGeneratedMoodFallsBackToLocalTitleButKeepsLabel() {
        let local = HomeRecommendationCopy(
            greeting: TimeBasedGreeting(greeting: "Good Morning", trackIDs: [], moodDescription: "A mix from your library"),
            trackCount: 5
        )
        let generated = HomeRecommendationCopy(
            greeting: TimeBasedGreeting(greeting: "Good Morning", trackIDs: [], moodDescription: "  ", source: .onDeviceModel),
            trackCount: 5
        )

        XCTAssertEqual(generated.title, local.title)
        XCTAssertTrue(generated.isGeneratedOnDevice)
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
        let collections = HomeCollection.madeForYou(mostListened: [], favorites: favorites, rediscover: [])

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

    func testForYouCardKeepsOnlyTracksThatStillExist() async throws {
        let schema = Schema(versionedSchema: SchemaV5.self)
        let container = try ModelContainer(
            for: schema,
            configurations: [ModelConfiguration(schema: schema, isStoredInMemoryOnly: true, cloudKitDatabase: .none)]
        )
        let dataManager = DataManager(container: container, isFallback: false)
        let kept = makeTracks(1, prefix: "Kept")[0]
        let removed = makeTracks(1, prefix: "Removed")[0]
        [kept, removed].forEach(container.mainContext.insert)
        try container.mainContext.save()
        let card = TimeBasedGreeting(
            greeting: "Good Evening", trackIDs: [kept.id, removed.id], moodDescription: "Generated", source: .onDeviceModel
        )
        let removedID = removed.id
        let other = ModelContext(container)
        try other.fetch(FetchDescriptor<Track>(predicate: #Predicate { $0.id == removedID })).forEach(other.delete)
        try other.save()
        let local = TimeBasedGreeting(greeting: "Good Evening", trackIDs: [kept.id], moodDescription: "Local")

        let keptTracks = try dataManager.fetchTracks(by: card.trackIDs)
        let interim = HomeGreetingCard.interim(
            current: card, keptTracks: keptTracks, local: local, localTracks: [kept], modelAvailable: true
        )

        XCTAssertEqual(interim.greeting?.source, .onDeviceModel, "The current card stays while the model refreshes")
        XCTAssertEqual(interim.tracks.map(\.id), [kept.id], "A deleted track must not stay on the kept card")

        let noneLeft = HomeGreetingCard.interim(
            current: card, keptTracks: [Track](), local: local, localTracks: [kept], modelAvailable: true
        )
        XCTAssertEqual(noneLeft.greeting?.source, .local)
    }

    func testMixNeedsListeningHistoryOfItsOwn() {
        let collections = HomeCollection.madeForYou(mostListened: [], favorites: [], rediscover: [])

        XCTAssertTrue(collections.isEmpty, "My Mix must not borrow recently added tracks")
    }

    func testEachCollectionPlaysOnlyItsOwnSet() throws {
        let mostListened = makeTracks(2, prefix: "Played")
        let rediscover = makeTracks(1, prefix: "Neglected")
        let favoriteTrack = makeTracks(1, prefix: "Favorite")[0]

        let collections = HomeCollection.madeForYou(
            mostListened: mostListened,
            favorites: [favoriteTrack],
            rediscover: rediscover
        )

        XCTAssertEqual(collections.map(\.kind), [.mix, .favorites, .rediscover])
        XCTAssertEqual(collections[0].tracks.map(\.id), mostListened.map(\.id))
        XCTAssertEqual(collections[1].tracks.map(\.id), [favoriteTrack.id])
        XCTAssertEqual(collections[2].tracks.map(\.id), rediscover.map(\.id))
    }
}
