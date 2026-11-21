@testable import Fonic_HiFi
import Foundation
import SwiftData
import XCTest

@MainActor
final class ModelContextRollbackTests: XCTestCase {
    func testAThrowAfterMutatingDiscardsTheChangesInsteadOfLeavingThemPending() throws {
        let container = try ModelContainer(
            for: Schema(versionedSchema: SchemaV5.self),
            configurations: [ModelConfiguration(isStoredInMemoryOnly: true)]
        )
        let context = ModelContext(container)
        context.autosaveEnabled = false

        XCTAssertThrowsError(
            try context.rollingBackOnError {
                context.insert(Track(url: URL(filePath: "/tmp/half-linked.flac"), title: "Half linked", audioFormat: "FLAC"))
                throw CancellationError()
            }
        )
        XCTAssertFalse(context.hasChanges)

        // The next, unrelated save must not commit the abandoned insert.
        context.insert(Playlist(name: "Unrelated"))
        try context.saveOrRollback()
        let verification = ModelContext(container)
        XCTAssertEqual(try verification.fetchCount(FetchDescriptor<Track>()), 0)
        XCTAssertEqual(try verification.fetchCount(FetchDescriptor<Playlist>()), 1)
    }

    func testABodyThatSucceedsKeepsItsChangesForTheCallerToSave() throws {
        let container = try ModelContainer(
            for: Schema(versionedSchema: SchemaV5.self),
            configurations: [ModelConfiguration(isStoredInMemoryOnly: true)]
        )
        let context = ModelContext(container)
        context.autosaveEnabled = false

        let title = context.rollingBackOnError {
            let track = Track(url: URL(filePath: "/tmp/kept.flac"), title: "Kept", audioFormat: "FLAC")
            context.insert(track)
            return track.title
        }
        XCTAssertEqual(title, "Kept")
        XCTAssertTrue(context.hasChanges)
        try context.saveOrRollback()
        XCTAssertEqual(try ModelContext(container).fetchCount(FetchDescriptor<Track>()), 1)
    }
}
