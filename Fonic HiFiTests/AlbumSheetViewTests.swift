@testable import Fonic_HiFi
import Foundation
import SwiftData
import XCTest

@MainActor
final class AlbumSheetViewTests: XCTestCase {
    func testTrackPredicateUsesAlbumRelationshipWhenAlbumArtistIsNil() throws {
        let schema = Schema([Track.self, Album.self, Artist.self, Playlist.self])
        let configuration = ModelConfiguration(isStoredInMemoryOnly: true)
        let container = try ModelContainer(for: schema, configurations: [configuration])
        let context = container.mainContext

        let album = Album(title: "Relationship Album", albumArtist: "Album Artist")
        let relatedTrack = Track(
            url: URL(fileURLWithPath: "/tmp/relationship-track.flac"),
            title: "Related Track",
            artist: "Track Artist",
            album: album.title,
            audioFormat: "FLAC"
        )
        relatedTrack.albumArtist = nil
        relatedTrack.albumRelation = album

        let unrelatedTrack = Track(
            url: URL(fileURLWithPath: "/tmp/unrelated-track.flac"),
            title: "Unrelated Track",
            artist: "Other Artist",
            album: "Other Album",
            audioFormat: "FLAC"
        )
        unrelatedTrack.albumArtist = nil

        context.insert(album)
        context.insert(relatedTrack)
        context.insert(unrelatedTrack)
        try context.save()

        let descriptor = FetchDescriptor<Track>(
            predicate: AlbumSheetView.trackPredicate(for: album)
        )
        let tracks = try context.fetch(descriptor)

        XCTAssertEqual(tracks.map(\.id), [relatedTrack.id])
    }
}
