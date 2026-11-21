import Foundation
import XCTest
@testable import Fonic_HiFi

@MainActor
final class MusicBrainzClientTests: XCTestCase {
    private let releaseID = "10000000-0000-0000-0000-000000000001"
    private let artistID = "20000000-0000-0000-0000-000000000001"

    func testSearchSummaryIsFollowedByFullReleaseAndRetainsExactIdentity() async throws {
        let release = release()
        var summary = release
        summary["media"] = [["track-count": 2]]
        let fixture = try makeClient(releases: [summary], detail: release)
        let result = try await fixture.client.fetch(target())
        XCTAssertEqual(result?.providerIDs["MusicBrainzRelease"], releaseID)
        XCTAssertEqual(result?.providerIDs["MusicBrainzArtist"], artistID)
        XCTAssertEqual(result?.record.integer("intTotalTracks"), 2)
        XCTAssertEqual(result?.record["strCountry"], "US")
        XCTAssertTrue(result?.hasCompleteTrackList == true)
        let requests = await fixture.transport.requests
        XCTAssertEqual(requests.count, 2)
        XCTAssertTrue(requests.last?.url?.path.hasSuffix(releaseID) == true)
        XCTAssertTrue(requests.allSatisfy { $0.value(forHTTPHeaderField: "User-Agent")?.contains("https://") == true })
        XCTAssertFalse(requests.contains { $0.url?.absoluteString.contains("First%20song") == true }, "Track evidence is compared locally")
    }

    func testTruncatedSearchNeverEstablishesUniqueness() async throws {
        let fixture = try makeClient(releases: [release()], count: 12)
        let result = try await fixture.client.fetch(target())
        XCTAssertNil(result)
        let requests = await fixture.transport.requests
        XCTAssertEqual(requests.count, 1)
    }

    func testRegionalVersionsStayUnresolvedUnlessCountryDistinguishesThem() async throws {
        var second = release()
        second["id"] = "10000000-0000-0000-0000-000000000002"
        second["country"] = "GB"
        let fixture = try makeClient(releases: [release(), second])
        let unresolved = try await fixture.client.fetch(target())
        XCTAssertNil(unresolved)
        var knownCountry = target()
        knownCountry.country = "US"
        let result = try await fixture.client.fetch(knownCountry)
        XCTAssertEqual(result?.providerIDs["MusicBrainzRelease"], releaseID)
    }

    func testWrongArtistYearEditionBarcodeAndTrackLayoutAreRejected() async throws {
        var artist = release()
        artist["artist-credit"] = credit("Different Artist")
        var year = release()
        year["date"] = "1999-01-01"
        var deluxe = release()
        deluxe["title"] = "Fixture Album (Deluxe Edition)"
        var reissue = release()
        reissue["title"] = "Fixture Album (2025 Remaster)"
        var duration = release()
        duration["media"] = medium(length: 500_000)
        for candidate in [artist, year, deluxe, reissue, duration] {
            let fixture = try makeClient(releases: [candidate])
            let result = try await fixture.client.fetch(target())
            XCTAssertNil(result)
        }
        let fixture = try makeClient(releases: [release()])
        var barcode = target()
        barcode.barcode = "different-barcode"
        let result = try await fixture.client.fetch(barcode)
        XCTAssertNil(result)
    }

    func testSparseAndDuplicateLocalTracksDoNotEstablishAnEdition() async throws {
        let fixture = try makeClient(releases: [release()])
        let full = target()
        let sparse = MetadataEnrichmentTarget(
            id: full.id, kind: .album, artist: full.artist, title: full.title, year: full.year,
            needsArtwork: false, songs: [full.songs[0]]
        )
        let sparseResult = try await fixture.client.fetch(sparse)
        XCTAssertNil(sparseResult)
        let duplicate = MetadataEnrichmentTarget(
            id: full.id, kind: .album, artist: full.artist, title: full.title, year: full.year,
            needsArtwork: false, songs: [full.songs[0], full.songs[0]]
        )
        let duplicateResult = try await fixture.client.fetch(duplicate)
        XCTAssertNil(duplicateResult)
        let unnumbered = MetadataEnrichmentTarget.Song(id: UUID(), title: "First song", artist: "Fixture Artist", number: nil, duration: 180)
        let duplicateWithoutNumbers = MetadataEnrichmentTarget(
            id: full.id, kind: .album, artist: full.artist, title: full.title, year: full.year,
            needsArtwork: false, songs: [unnumbered, unnumbered]
        )
        let unnumberedResult = try await fixture.client.fetch(duplicateWithoutNumbers)
        XCTAssertNil(unnumberedResult)
    }

    func testCoverFailureDoesNotDiscardMetadataOrExactReleaseIdentity() async throws {
        let fixture = try makeClient(releases: [release()])
        var target = target()
        target.needsArtwork = true
        let result = try await fixture.client.fetch(target)
        XCTAssertEqual(result?.record["strLabel"], "Fixture Label")
        XCTAssertEqual(result?.providerIDs["MusicBrainzRelease"], releaseID)
        XCTAssertEqual(result?.tracks.count, 2)
        XCTAssertTrue(result?.artworkFailed == true)
        XCTAssertNil(result?.artwork)
    }

    func testReleaseWithoutCoverArtIsUnavailableRatherThanFailed() async throws {
        let noFront = try JSONSerialization.data(withJSONObject: ["images": [
            ["front": false, "approved": true, "thumbnails": ["500": "https://ia800000.us.archive.org/back.jpg"]],
        ]])
        let responses: [Result<Data, any Error>] = [.failure(AudioDBClient.Failure.http(404)), .success(noFront)]
        for response in responses {
            let fixture = try makeClient(releases: [release()], cover: response)
            var target = target()
            target.needsArtwork = true
            let result = try await fixture.client.fetch(target)
            XCTAssertEqual(result?.providerIDs["MusicBrainzRelease"], releaseID)
            XCTAssertTrue(result?.artworkUnavailable == true)
            XCTAssertFalse(result?.artworkFailed == true, "A release without art is not a download failure")
            XCTAssertNil(result?.artwork)
        }

        let outage = try makeClient(releases: [release()], cover: .failure(AudioDBClient.Failure.http(500)))
        var target = target()
        target.needsArtwork = true
        let failed = try await outage.client.fetch(target)
        XCTAssertTrue(failed?.artworkFailed == true)
        XCTAssertFalse(failed?.artworkUnavailable == true)
    }

    func testArtistLookupRequiresReleaseOrUserEstablishedIdentity() async throws {
        let fixture = try makeClient(releases: [])
        let artist = MetadataEnrichmentTarget(id: UUID(), kind: .artist, artist: "Fixture Artist", title: "", year: nil, needsArtwork: true, songs: [])
        let result = try await fixture.client.fetch(artist)
        XCTAssertNil(result)
        let requests = await fixture.transport.requests
        XCTAssertTrue(requests.isEmpty)
    }

    func testCompilationMatchesIndividualCreditsAndDiscPositions() async throws {
        var album = release()
        album["artist-credit"] = credit("Various Artists")
        album["media"] = [
            ["position": 1, "track-count": 1, "tracks": [["title": "First song", "position": 1, "length": 180_000, "artist-credit": credit("Fixture Artist feat. Guest")]]],
            ["position": 2, "track-count": 1, "tracks": [["title": "Second song", "position": 1, "length": 180_000, "artist-credit": credit("Another Artist")]]]
        ]
        let fixture = try makeClient(releases: [album])
        let target = MetadataEnrichmentTarget(
            id: UUID(), kind: .album, artist: "Various Artists", title: "Fixture Album", year: 2020, needsArtwork: false,
            songs: [
                .init(id: UUID(), title: "First song", artist: "Fixture Artist feat. Guest", number: 1, duration: 180, disc: 1, totalTracks: 1),
                .init(id: UUID(), title: "Second song", artist: "Another Artist", number: 1, duration: 180, disc: 2, totalTracks: 1)
            ]
        )
        let result = try await fixture.client.fetch(target)
        XCTAssertEqual(result?.tracks.count, 2)
        XCTAssertEqual(result?.tracks.map { $0.integer("intTotalTracks") }, [1, 1])
        XCTAssertEqual(result?.tracks.map { $0.integer("intCD") }, [1, 2])
        var wrongCredits = album
        wrongCredits["media"] = medium()
        let other = try makeClient(releases: [wrongCredits])
        let rejected = try await other.client.fetch(target)
        XCTAssertNil(rejected, "Compilation album identity must not replace the individual track credits")
    }

    func testArtworkURLRejectsForeignHostsAndCredentials() {
        XCTAssertNil(MusicBrainzClient.imageURL("https://archive.org.evil.example/image.jpg"))
        XCTAssertNil(MusicBrainzClient.imageURL("http://archive.org/image.jpg"))
        XCTAssertNil(MusicBrainzClient.imageURL("https://user:password@archive.org/image.jpg"))
        XCTAssertNotNil(MusicBrainzClient.imageURL("https://ia800000.us.archive.org/image.jpg"))
    }

    private func target() -> MetadataEnrichmentTarget {
        MetadataEnrichmentTarget(
            id: UUID(), kind: .album, artist: "Fixture Artist", title: "Fixture Album", year: 2020, needsArtwork: false,
            songs: [
                .init(id: UUID(), title: "First song", artist: "Fixture Artist", number: 1, duration: 180, disc: 1),
                .init(id: UUID(), title: "Second song", artist: "Fixture Artist", number: 2, duration: 180, disc: 1)
            ]
        )
    }

    private func credit(_ name: String) -> [[String: Any]] {
        [["name": name, "artist": ["id": artistID, "name": name]]]
    }

    private func medium(length: Int = 180_000) -> [[String: Any]] {
        [["position": 1, "track-count": 2, "tracks": [
            ["title": "First song", "position": 1, "length": length, "artist-credit": credit("Fixture Artist")],
            ["title": "Second song", "position": 2, "length": length, "artist-credit": credit("Fixture Artist")]
        ]]]
    }

    private func release() -> [String: Any] {
        ["id": releaseID, "title": "Fixture Album", "date": "2020-02-01", "country": "US", "barcode": "123456789012",
         "artist-credit": credit("Fixture Artist"), "release-group": ["id": "30000000-0000-0000-0000-000000000001"],
         "label-info": [["label": ["name": "Fixture Label"], "catalog-number": "FIX-001"]], "media": medium()]
    }

    private func makeClient(
        releases: [[String: Any]], count: Int? = nil, detail: [String: Any]? = nil, cover: Result<Data, any Error>? = nil
    ) throws -> (client: MusicBrainzClient, transport: MBFixtureTransport) {
        let search = try JSONSerialization.data(withJSONObject: ["count": count ?? releases.count, "releases": releases])
        let detail = try JSONSerialization.data(withJSONObject: detail ?? releases.first ?? [:])
        let transport = MBFixtureTransport(search: search, detail: detail, cover: cover)
        return (MusicBrainzClient(interval: .zero, transport: { request, _ in try await transport.data(request) }), transport)
    }
}

private actor MBFixtureTransport {
    let search: Data
    let detail: Data
    /// The Cover Art Archive answer; without one, that host is unreachable.
    let cover: Result<Data, any Error>?
    var requests: [URLRequest] = []
    init(search: Data, detail: Data, cover: Result<Data, any Error>? = nil) {
        self.search = search
        self.detail = detail
        self.cover = cover
    }

    func data(_ request: URLRequest) throws -> Data {
        requests.append(request)
        if request.url?.host == "coverartarchive.org", let cover { return try cover.get() }
        guard request.url?.host == "musicbrainz.org" else { throw URLError(.networkConnectionLost) }
        return request.url?.query?.contains("query=") == true ? search : detail
    }
}
