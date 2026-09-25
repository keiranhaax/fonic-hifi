@testable import Fonic_HiFi
import Foundation
import SwiftData
import XCTest

@MainActor
final class PaginatedModelFetchTests: XCTestCase {
    private var container: ModelContainer!
    private var context: ModelContext!

    override func setUp() async throws {
        try await super.setUp()

        let schema = Schema([
            RecentSearch.self
        ])
        let configuration = ModelConfiguration(isStoredInMemoryOnly: true)
        container = try ModelContainer(for: schema, configurations: [configuration])
        context = container.mainContext

        try seedSearches(count: 40)
    }

    override func tearDown() async throws {
        container = nil
        context = nil
        try await super.tearDown()
    }

    func testFetchReturnsCorrectPagesAndCount() throws {
        var descriptor = FetchDescriptor<RecentSearch>(
            sortBy: [SortDescriptor(\.timestamp, order: .reverse)]
        )
        descriptor.fetchLimit = nil
        descriptor.fetchOffset = nil

        var paginator = PaginatedModelFetch(descriptor: descriptor, page: 0, pageSize: 10, includeTotalCount: true)

        let firstResult = try paginator.execute(in: context)
        let firstPage = firstResult.items
        XCTAssertTrue(firstResult.hasMore)
        XCTAssertEqual(firstResult.totalCount, 40)
        XCTAssertEqual(firstPage.count, 10)
        XCTAssertEqual(firstPage.first?.query, "query-39")
        XCTAssertEqual(firstPage.last?.query, "query-30")

        paginator.page = 2
        let thirdPage = try paginator.execute(in: context).items
        XCTAssertEqual(thirdPage.count, 10)
        XCTAssertEqual(thirdPage.first?.query, "query-19")
        XCTAssertEqual(thirdPage.last?.query, "query-10")

    }

    func testCountIgnoresPaginationAndUsesTheStoreCount() throws {
        var descriptor = FetchDescriptor<RecentSearch>()
        descriptor.fetchLimit = 1
        descriptor.fetchOffset = 10

        let paginator = PaginatedModelFetch(descriptor: descriptor, page: 0, pageSize: 10, includeTotalCount: true)
        let count = try paginator.execute(in: context).totalCount

        XCTAssertEqual(count, 40)
    }

    func testIteratingPagesReturnsEveryResultExactlyOnce() throws {
        var descriptor = FetchDescriptor<RecentSearch>(
            sortBy: [SortDescriptor(\.timestamp, order: .reverse)]
        )
        descriptor.fetchLimit = nil
        descriptor.fetchOffset = nil

        var paginator = PaginatedModelFetch(descriptor: descriptor, page: 0, pageSize: 12)
        var processedBatches: [[String]] = []

        while true {
            let result = try paginator.execute(in: context)
            processedBatches.append(result.items.map(\.query))
            if !result.hasMore { break }
            paginator.page += 1
        }

        XCTAssertEqual(processedBatches.count, 4)
        XCTAssertEqual(processedBatches.first?.count, 12)
        XCTAssertEqual(processedBatches.last?.count, 4)
        XCTAssertEqual(processedBatches.joined().count, 40)
        XCTAssertEqual(Set(processedBatches.joined()).count, 40)
    }

    private func seedSearches(count: Int) throws {
        let baseDate = Date()
        for index in 0..<count {
            let search = RecentSearch(
                query: "query-\(index)",
                timestamp: baseDate.addingTimeInterval(Double(index)),
                resultCount: index
            )
            context.insert(search)
        }
        try context.save()
    }
}
