@testable import Fonic_HiFi
import Foundation
import SwiftData
import XCTest

/// Search properties over generated query sequences.
final class SearchPropertyTests: XCTestCase {
    /// PRIV-SEARCH-1: after any sequence of recorded searches, recent searches hold one row per
    /// normalized query (trimmed, case-insensitive), most recent first, at most 20, each keeping
    /// the spelling first recorded since it last entered the list; blank queries are ignored.
    func testRecentSearchesAreAnUpsertedMostRecentFirstListOfTwenty() async {
        let schema = Schema(versionedSchema: SchemaV5.self)
        await forAll(cases: 40, { rng -> [String] in
            let stems = (0 ..< 26).map { "query \($0)" }
            return (0 ..< Int.random(in: 1 ... 40, using: &rng)).map { _ in
                let stem = stems[Int.random(in: 0 ..< Int.random(in: 3 ... 26, using: &rng), using: &rng)]
                return [stem, stem.uppercased(), " \(stem) ", "\(stem)\n", "", "   "].pick(using: &rng)
            }
        }) { queries in
            let container = try ModelContainer(for: schema, configurations: [ModelConfiguration(isStoredInMemoryOnly: true)])
            let actor = RecentSearchesActor(modelContainer: container)
            var model: [(key: String, text: String)] = []
            for query in queries {
                try await actor.addSearch(query)
                let text = query.trimmingCharacters(in: .whitespacesAndNewlines)
                guard !text.isEmpty else { continue }
                let key = text.lowercased()
                if let index = model.firstIndex(where: { $0.key == key }) {
                    let existing = model.remove(at: index)
                    model.insert(existing, at: 0)
                } else {
                    model.insert((key, text), at: 0)
                }
                model = Array(model.prefix(20))
            }
            let stored = try await actor.getRecentSearches(limit: 25).map(\.query)
            try require(stored == model.map(\.text), "stored \(stored), expected \(model.map(\.text))")
        }
    }
}
