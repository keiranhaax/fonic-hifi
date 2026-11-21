import Foundation
import enum MusicKit.MusicTokenRequestError
import XCTest
@testable import Fonic_HiFi

@MainActor
final class MusicKitClientTests: XCTestCase {
    func testNameSearchRequiresReviewWithoutDownloadingArtwork() async throws {
        let match = result()
        let client = MusicKitClient(lookup: { _ in [match] }, imageTransport: { _, _ in
            XCTFail("Unreviewed artwork must not be requested")
            return Data()
        })
        let fetched = try await client.fetch(target())
        XCTAssertTrue(fetched?.requiresConfirmation == true)
        XCTAssertNil(fetched?.artwork)
    }

    func testKnownUPCAndTrackLayoutAcceptMetadataDespiteImageFailure() async throws {
        var target = target()
        target.barcode = "123456789012"
        let match = result()
        let client = MusicKitClient(lookup: { _ in [match] }, imageTransport: { _, _ in throw URLError(.networkConnectionLost) })
        let fetched = try await client.fetch(target)
        XCTAssertFalse(fetched?.requiresConfirmation == true)
        XCTAssertEqual(fetched?.record["strLabel"], "Catalog label")
        XCTAssertEqual(fetched?.providerIDs["AppleMusicAlbum"], "30")
        XCTAssertTrue(fetched?.artworkFailed == true)
    }

    func testAcceptedMatchWithoutCatalogArtworkIsUnavailableRatherThanFailed() async throws {
        var target = target()
        target.barcode = "123456789012"
        var match = result()
        match.artworkURL = nil
        let response = match
        let client = MusicKitClient(lookup: { _ in [response] }, imageTransport: { _, _ in
            XCTFail("There is no artwork to download")
            return Data()
        })
        let fetched = try await client.fetch(target)
        XCTAssertFalse(fetched?.requiresConfirmation == true)
        XCTAssertTrue(fetched?.artworkUnavailable == true)
        XCTAssertFalse(fetched?.artworkFailed == true)
    }

    func testContradictoryEditionArtistYearAndBarcodeStayUnresolved() async throws {
        let variations = [
            ["strAlbum": "Fixture Album (Deluxe Edition)"],
            ["strArtist": "Another Artist"], ["intYearReleased": "2025"], ["strUPCID": "wrong"]
        ]
        for variation in variations {
            var target = target()
            target.barcode = "123456789012"
            let match = result(fields: variation)
            let fetched = try await MusicKitClient(lookup: { _ in [match] }).fetch(target)
            XCTAssertNil(fetched)
        }
        let match = result()
        let ambiguous = try await MusicKitClient(lookup: { _ in [match, match] }).fetch(target())
        XCTAssertNil(ambiguous)
    }

    func testPartialTrackResponseCannotEstablishIdentityButKeepsReviewedMetadata() async throws {
        var match = result()
        match.hasCompleteTrackList = false
        match.tracksFailed = true
        let response = match
        let client = MusicKitClient(lookup: { _ in [response] }, imageTransport: { _, _ in throw URLError(.timedOut) })
        let unresolved = try await client.fetch(target())
        XCTAssertNil(unresolved)
        var accepted = target()
        accepted.providerIDs["AppleMusicAlbum"] = "30"
        let fetched = try await client.fetch(accepted)
        XCTAssertEqual(fetched?.record["strLabel"], "Catalog label")
        XCTAssertTrue(fetched?.tracksFailed == true)
    }

    func testArtistNamesAloneNeverRequestPortraits() async throws {
        let artist = MetadataEnrichmentTarget(id: UUID(), kind: .artist, artist: "Fixture Artist", title: "", year: nil, needsArtwork: true, songs: [])
        let client = MusicKitClient(lookup: { _ in
            XCTFail("Artist identity must come from an accepted album or explicit selection")
            return []
        })
        let fetched = try await client.fetch(artist)
        XCTAssertNil(fetched)
    }

    func testCancellationDiscardsLateCatalogResponseBeforeArtwork() async throws {
        let started = expectation(description: "Catalog lookup started")
        let gate = MusicKitLookupGate(started: started, result: result())
        let client = MusicKitClient(lookup: { _ in await gate.lookup() }, imageTransport: { _, _ in
            XCTFail("Cancellation must prevent the next request")
            return Data()
        })
        var accepted = target()
        accepted.providerIDs["AppleMusicAlbum"] = "30"
        let target = accepted
        let task = Task { try await client.fetch(target) }
        await fulfillment(of: [started], timeout: 3)
        task.cancel()
        await gate.release()
        do {
            _ = try await task.value
            XCTFail("Expected cancellation")
        } catch is CancellationError {
            // Expected: no result is returned to persistence.
        }
    }

    func testConnectionMessagesNameTheFailingRequirement() {
        let authorization = MusicKitClient.connectionMessage(MusicKitClient.Failure.authorizationRequired)
        let unavailable = MusicKitClient.connectionMessage(URLError(.notConnectedToInternet))
        XCTAssertEqual(MusicKitClient.connectionMessage(MusicTokenRequestError.permissionDenied), authorization)
        let developerToken = MusicKitClient.connectionMessage(MusicTokenRequestError.developerTokenRequestFailed)
        XCTAssertEqual(
            developerToken,
            String(localized: "Apple Music could not authenticate this build. Check that MusicKit is enabled for Fonic’s App ID.")
        )
        let privacy = MusicKitClient.connectionMessage(MusicTokenRequestError.privacyAcknowledgementRequired)
        XCTAssertEqual(privacy, String(localized: "Open the Music app to accept Apple Music’s privacy terms, then try again."))
        XCTAssertEqual(MusicKitClient.connectionMessage(MusicTokenRequestError.unknown), unavailable)
    }

    func testArtworkURLsStayOnAppleCDN() throws {
        XCTAssertTrue(MusicKitClient.isArtworkURL(try XCTUnwrap(URL(string: "https://is1-ssl.mzstatic.com/image.jpg"))))
        for text in ["http://is1.mzstatic.com/image.jpg", "https://mzstatic.com.evil.example/image.jpg", "https://user:password@is1.mzstatic.com/image.jpg"] {
            XCTAssertFalse(MusicKitClient.isArtworkURL(try XCTUnwrap(URL(string: text))))
        }
    }

    private func target() -> MetadataEnrichmentTarget {
        MetadataEnrichmentTarget(
            id: UUID(), kind: .album, artist: "Fixture Artist", title: "Fixture Album", year: 2020, needsArtwork: true,
            songs: [.init(id: UUID(), title: "Song", artist: "Fixture Artist", number: 1, duration: 180, disc: 1)]
        )
    }

    private func result(fields: [String: String] = [:]) -> MetadataEnrichmentResult {
        var values = ["strArtist": "Fixture Artist", "strAlbum": "Fixture Album", "intYearReleased": "2020",
                      "strLabel": "Catalog label", "strUPCID": "123456789012"]
        values.merge(fields) { _, new in new }
        return MetadataEnrichmentResult(
            record: AudioDBRecord(values: values),
            tracks: [AudioDBRecord(values: ["strTrack": "Song", "strArtist": "Fixture Artist",
                                           "intTrackNumber": "1", "intCD": "1", "intDuration": "180000"])],
            artwork: nil, artworkURL: URL(string: "https://is1-ssl.mzstatic.com/image.jpg"), artworkFailed: false,
            source: MusicKitClient.source, artworkSource: MusicKitClient.source,
            providerIDs: [MusicKitClient.source: "30", "AppleMusicAlbum": "30"], hasCompleteTrackList: true
        )
    }
}

private actor MusicKitLookupGate {
    let started: XCTestExpectation
    let result: MetadataEnrichmentResult
    private var continuation: CheckedContinuation<Void, Never>?
    init(started: XCTestExpectation, result: MetadataEnrichmentResult) { self.started = started; self.result = result }
    func lookup() async -> [MetadataEnrichmentResult] {
        await withCheckedContinuation { continuation in
            self.continuation = continuation
            started.fulfill()
        }
        return [result]
    }
    func release() { continuation?.resume(); continuation = nil }
}
