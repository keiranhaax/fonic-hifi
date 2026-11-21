@testable import Fonic_HiFi
import Foundation
import SwiftData
import XCTest

/// Home keeps live Album, Artist and Track models in state between loads, and
/// another context (the data actor's empty album and artist sweep, removal from
/// the library) can delete them. A held instance does not report that: it
/// stays readable and stale. Only Home's reload, which re-reads through the
/// main context, drops it, so Home reloads on every library revision.
@MainActor
final class HomeLiveModelsTests: XCTestCase {
    func testHomeReloadReadsDropAlbumsAndArtistsAnotherContextDeleted() async throws {
        let schema = Schema(versionedSchema: SchemaV3.self)
        let configuration = ModelConfiguration(
            schema: schema,
            isStoredInMemoryOnly: true,
            allowsSave: true,
            cloudKitDatabase: .none
        )
        let container = try ModelContainer(for: schema, configurations: [configuration])
        let dataManager = DataManager(container: container, isFallback: false)
        let kept = Album(title: "Kept", albumArtist: "Kept Artist")
        let gone = Album(title: "Gone", albumArtist: "Gone Artist")
        let keptArtist = Artist(name: "Kept Artist")
        let goneArtist = Artist(name: "Gone Artist")
        [kept, gone].forEach(container.mainContext.insert)
        [keptArtist, goneArtist].forEach(container.mainContext.insert)
        try container.mainContext.save()

        // What Home holds after its last load.
        let heldAlbums = try await dataManager.getAllAlbums(limit: 10)
        let heldArtists = try await dataManager.getAllArtists(limit: 15)
        XCTAssertEqual(Set(heldAlbums.map(\.title)), ["Kept", "Gone"])
        XCTAssertEqual(heldArtists.count, 2)

        // Another context deletes the emptied album and artist and saves.
        let goneAlbumID = gone.id
        let goneArtistID = goneArtist.id
        let other = ModelContext(container)
        try other.fetch(FetchDescriptor<Album>(predicate: #Predicate { $0.id == goneAlbumID })).forEach(other.delete)
        try other.fetch(FetchDescriptor<Artist>(predicate: #Predicate { $0.id == goneArtistID })).forEach(other.delete)
        try other.save()

        // The reads Home's revision reload performs no longer return them.
        let reloadedAlbums = try await dataManager.getAllAlbums(limit: 10)
        let reloadedArtists = try await dataManager.getAllArtists(limit: 15)
        XCTAssertEqual(reloadedAlbums.map(\.id), [kept.id])
        XCTAssertEqual(reloadedArtists.map(\.id), [keptArtist.id])
    }
}
