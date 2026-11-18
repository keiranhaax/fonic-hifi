@testable import Fonic_HiFi
import Foundation
import SwiftData
import XCTest

@MainActor
final class ImportedMetadataRepairTests: XCTestCase {
    private var suiteName = ""
    private var defaults = UserDefaults.standard

    override func setUp() async throws {
        try await super.setUp()
        suiteName = "ImportedMetadataRepairTests.\(UUID().uuidString)"
        defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
    }

    override func tearDown() async throws {
        defaults.removePersistentDomain(forName: suiteName)
        try await super.tearDown()
    }

    func testStagedTitlesAreRestoredOnceAndOtherTitlesAreKept() async throws {
        let store = try makeStore()
        let staged = makeTrack(title: stagedTitle("Morning Light"))
        staged.playCount = 4
        staged.isFavorite = true
        let lookalike = makeTrack(title: ".staging-notes")
        let normal = makeTrack(title: "Evening")
        let context = ModelContext(store.container)
        [staged, lookalike, normal].forEach(context.insert)
        try context.save()

        let changed = await ImportedMetadataRepair(trackDataActor: store.actor, defaults: defaults).runIfNeeded()

        XCTAssertTrue(changed)
        XCTAssertTrue(defaults.bool(forKey: ImportedMetadataRepair.stagedTitlesCompletedKey))
        let tracks = try ModelContext(store.container).fetch(FetchDescriptor<Track>())
        let titles = Dictionary(uniqueKeysWithValues: tracks.map { ($0.id, $0.title) })
        XCTAssertEqual(titles[staged.id], "Morning Light")
        XCTAssertEqual(titles[lookalike.id], ".staging-notes")
        XCTAssertEqual(titles[normal.id], "Evening")
        let repaired = try XCTUnwrap(tracks.first { $0.id == staged.id })
        XCTAssertEqual(repaired.playCount, 4)
        XCTAssertTrue(repaired.isFavorite)

        let secondPass = try await store.actor.repairStagedImportTitles()
        XCTAssertEqual(secondPass, 0, "A repaired title no longer has the staged form")
    }

    func testCompletedRepairDoesNotRunAgain() async throws {
        let store = try makeStore()
        let repair = ImportedMetadataRepair(trackDataActor: store.actor, defaults: defaults)
        let firstRun = await repair.runIfNeeded()
        XCTAssertFalse(firstRun, "An empty library has nothing to repair")
        XCTAssertTrue(defaults.bool(forKey: ImportedMetadataRepair.stagedTitlesCompletedKey))

        let context = ModelContext(store.container)
        let lateTitle = stagedTitle("Late")
        context.insert(makeTrack(title: lateTitle))
        try context.save()

        let secondRun = await repair.runIfNeeded()
        XCTAssertFalse(secondRun)
        let title = try ModelContext(store.container).fetch(FetchDescriptor<Track>()).first?.title
        XCTAssertEqual(title, lateTitle)
    }

    func testRecoveryModeLeavesTitlesAndCompletionUntouched() async throws {
        let store = try makeStore()
        let originalTitle = stagedTitle("Morning Light")
        let context = ModelContext(store.container)
        context.insert(makeTrack(title: originalTitle))
        try context.save()
        let readOnlyActor = TrackDataActor(modelContainer: store.container, mutationPolicy: .readOnly)

        let changed = await ImportedMetadataRepair(trackDataActor: readOnlyActor, defaults: defaults).runIfNeeded()

        XCTAssertFalse(changed)
        XCTAssertFalse(defaults.bool(forKey: ImportedMetadataRepair.stagedTitlesCompletedKey))
        let title = try ModelContext(store.container).fetch(FetchDescriptor<Track>()).first?.title
        XCTAssertEqual(title, originalTitle)
    }

    func testStagedNameParsingRequiresTheExactGeneratedForm() {
        let identifier = UUID()
        XCTAssertEqual(
            ImportStagingName.sourceName(fromStagedName: ImportStagingName.stagedFileName(for: "01 Song", id: identifier)),
            "01 Song"
        )
        XCTAssertNil(ImportStagingName.sourceName(fromStagedName: ".staging-\(identifier.uuidString)-"))
        XCTAssertNil(ImportStagingName.sourceName(fromStagedName: ".staging-not-a-uuid-value-at-all-0000000000-Song"))
        XCTAssertNil(ImportStagingName.sourceName(fromStagedName: "Song"))
    }

    // MARK: - Helpers

    private struct Store {
        let container: ModelContainer
        let actor: TrackDataActor
    }

    private func makeStore() throws -> Store {
        let schema = Schema([Track.self, Album.self, Artist.self, Playlist.self])
        let configuration = ModelConfiguration(isStoredInMemoryOnly: true)
        let container = try ModelContainer(for: schema, configurations: [configuration])
        return Store(container: container, actor: TrackDataActor(modelContainer: container))
    }

    private func makeTrack(title: String) -> Track {
        Track(
            url: URL(filePath: "/imported-metadata-repair/\(UUID().uuidString).wav"),
            title: title,
            artist: "Artist",
            album: "Album",
            audioFormat: "WAV",
            duration: 60
        )
    }

    /// A title as earlier imports stored it: the staged file name without its
    /// extension. Each call generates a new staging identifier.
    private func stagedTitle(_ name: String) -> String {
        ImportStagingName.stagedFileName(for: name)
    }
}
