@testable import Fonic_HiFi
import Foundation
import SwiftData
import XCTest

final class RecentSearchesActorTests: XCTestCase {
    private var container: ModelContainer!
    private var actor: RecentSearchesActor!

    override func setUpWithError() throws {
        try super.setUpWithError()
        let schema = Schema([RecentSearch.self])
        let configuration = ModelConfiguration(isStoredInMemoryOnly: true)
        container = try ModelContainer(for: schema, configurations: [configuration])
        actor = RecentSearchesActor(modelContainer: container)
    }

    override func tearDownWithError() throws {
        container = nil
        actor = nil
        try super.tearDownWithError()
    }

    func testAddSearchKeepsLatestTwentyEntries() async throws {
        for index in 0..<25 {
            try await actor.addSearch("query-\(index)")
        }

        let results = try await actor.getRecentSearches(limit: 30)
        XCTAssertEqual(results.count, 20)
        XCTAssertEqual(results.first?.query, "query-24")
        XCTAssertEqual(results.last?.query, "query-5")
    }

    func testAddSearchUpsertsNormalizedQueryAndMovesItToFront() async throws {
        try await actor.addSearch("Ambient")
        try await actor.addSearch("Focus")
        try await actor.addSearch("  AMBIENT\n")

        let results = try await actor.getRecentSearches(limit: 10)
        XCTAssertEqual(results.count, 2)
        XCTAssertEqual(results.map(\.query), ["Ambient", "Focus"])
    }

    func testAddSearchIgnoresEmptyNormalizedQuery() async throws {
        try await actor.addSearch(" \n\t ")

        let results = try await actor.getRecentSearches(limit: 10)
        XCTAssertTrue(results.isEmpty)
    }

    func testClearAllSearchesRemovesEverything() async throws {
        try await actor.addSearch("one")
        try await actor.addSearch("two")
        try await actor.clearAllSearches()

        let results = try await actor.getRecentSearches(limit: 10)
        XCTAssertTrue(results.isEmpty)
    }
}
