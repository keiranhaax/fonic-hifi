import Foundation
import struct MusicKit.MusicAuthorization
import SwiftData
import UIKit
import XCTest

@testable import Fonic_HiFi

@MainActor
final class MetadataEnrichmentTests: XCTestCase {
    func testEnabledRunEnrichesLibraryAndPreservesUserDataAndAudio() async throws {
        let fixture = try makeFixture()
        let transport = FixtureTransport(image: makeImage())
        let service = makeService(fixture, transport: transport)

        service.setActive(true)
        service.requestRun()
        XCTAssertFalse(service.isRunning)
        let disabledRequests = await transport.requestCount
        XCTAssertEqual(disabledRequests, 0)

        service.setEnabled(true)
        try await waitUntil({ !service.isRunning }, timeout: 5)

        let context = ModelContext(fixture.container)
        let artist = try XCTUnwrap(context.fetch(FetchDescriptor<Artist>()).first)
        let album = try XCTUnwrap(context.fetch(FetchDescriptor<Album>()).first)
        let track = try XCTUnwrap(context.fetch(FetchDescriptor<Track>()).first)
        XCTAssertEqual(artist.biography, "Fixture biography")
        XCTAssertEqual(artist.country, "Fixture country")
        XCTAssertNotNil(artist.artwork)
        XCTAssertEqual(album.notes, "Fixture album description")
        XCTAssertEqual(album.label, "Fixture label")
        XCTAssertNotNil(album.artwork)
        XCTAssertFalse(album.hasEmbeddedArtwork)
        XCTAssertNil(track.artwork, "Album artwork should be shared, not duplicated into every track")
        XCTAssertEqual(track.genre, "Original genre")
        XCTAssertEqual(track.year, 2018)
        XCTAssertEqual(track.trackNumber, 1)
        XCTAssertEqual(track.comments, "Fixture song description")
        XCTAssertEqual(track.rating, 5)
        XCTAssertEqual(track.playCount, 12)
        XCTAssertEqual(track.userTags, ["Personal tag"])
        XCTAssertEqual(track.sampleRate, 44_100)
        XCTAssertEqual(track.bitDepth, 16)
        XCTAssertEqual(track.duration, 1)
        XCTAssertEqual(track.id, fixture.trackID)
        XCTAssertEqual(try Data(contentsOf: fixture.audioURL), makeValidPCMTestWAVData(frameCount: 44_100))

        let artworkService = ArtworkService(container: fixture.container)
        let trackArtwork = await artworkService.artwork(for: track.id)
        let albumArtwork = await artworkService.albumArtwork(for: album.id)
        let artistArtwork = await artworkService.artistArtwork(for: artist.id)
        XCTAssertEqual(trackArtwork, album.artwork)
        XCTAssertEqual(albumArtwork, album.artwork)
        XCTAssertEqual(artistArtwork, artist.artwork)

        let repository = SwiftDataLibraryRepository(container: fixture.container)
        let artists = try await repository.artists(page: 0, pageSize: 10, searchQuery: nil)
        let albums = try await repository.albums(page: 0, pageSize: 10, searchQuery: nil)
        XCTAssertEqual(artists.items.first?.biography, "Fixture biography")
        XCTAssertEqual(albums.items.first?.notes, "Fixture album description")
    }

    func testExistingArtworkAndBiographyAreNotReplaced() async throws {
        let fixture = try makeFixture(existingArtwork: true)
        let transport = FixtureTransport(image: makeImage(color: .red))
        let service = makeService(fixture, transport: transport)
        service.setEnabled(true)
        service.setActive(true)
        try await waitUntil({ !service.isRunning }, timeout: 5)

        let context = ModelContext(fixture.container)
        let artist = try XCTUnwrap(context.fetch(FetchDescriptor<Artist>()).first)
        let album = try XCTUnwrap(context.fetch(FetchDescriptor<Album>()).first)
        let track = try XCTUnwrap(context.fetch(FetchDescriptor<Track>()).first)
        XCTAssertEqual(artist.biography, "Original biography")
        XCTAssertEqual(artist.artwork, fixture.originalArtwork)
        XCTAssertEqual(album.artwork, fixture.originalArtwork)
        let artwork = await ArtworkService(container: fixture.container).artwork(for: track.id)
        XCTAssertEqual(artwork, fixture.originalArtwork)
        let images = await transport.imageRequestCount
        XCTAssertEqual(images, 0)
    }

    func testImageFailureKeepsMetadataAndRetriesSoonerThanSuccessfulLookups() async throws {
        let fixture = try makeFixture()
        let transport = FixtureTransport(image: makeImage(), imageFailure: URLError(.networkConnectionLost))
        let provider = client(fixture, transport: transport)
        let service = MetadataEnrichmentService(dataActor: fixture.actor, client: provider)
        service.setEnabled(true)
        service.setActive(true)
        try await waitUntil({ !service.isRunning }, timeout: 5)

        let context = ModelContext(fixture.container)
        let artist = try XCTUnwrap(context.fetch(FetchDescriptor<Artist>()).first)
        let album = try XCTUnwrap(context.fetch(FetchDescriptor<Album>()).first)
        let track = try XCTUnwrap(context.fetch(FetchDescriptor<Track>()).first)
        XCTAssertEqual(artist.biography, "Fixture biography")
        XCTAssertEqual(album.notes, "Fixture album description")
        XCTAssertEqual(track.comments, "Fixture song description")
        XCTAssertEqual(track.genre, "Original genre")
        XCTAssertNil(artist.artwork)
        XCTAssertNil(album.artwork)
        XCTAssertEqual(service.revision, 2, "An image connection failure must not stop subsequent metadata lookups")
        XCTAssertEqual(service.status, "Some details are unavailable. Fonic will try again later.")
        let count = await transport.requestCount
        XCTAssertEqual(count, 5)

        let targets = try await fixture.actor.metadataEnrichmentTargets()
        let beforeRetry = await provider.pendingTargets(targets, now: Date().addingTimeInterval(30 * 60))
        let afterRetry = await provider.pendingTargets(targets, now: Date().addingTimeInterval(61 * 60))
        XCTAssertTrue(beforeRetry.isEmpty, "Failed images must not trigger a tight retry loop")
        XCTAssertEqual(afterRetry.count, 2, "Missing images should become eligible after an hour, not a week")
    }

    func testMatchWithoutArtworkIsNeitherAFailureNorRetriedHourly() async throws {
        let fixture = try makeFixture()
        let transport = FixtureTransport(image: makeImage(), withoutArtwork: true)
        let provider = client(fixture, transport: transport)
        let service = MetadataEnrichmentService(dataActor: fixture.actor, client: provider)
        service.setEnabled(true)
        service.setActive(true)
        try await waitUntil({ !service.isRunning }, timeout: 5)

        XCTAssertEqual(service.status, "Finished checking the library.")
        XCTAssertEqual(try ModelContext(fixture.container).fetch(FetchDescriptor<Album>()).first?.notes, "Fixture album description")
        let images = await transport.imageRequestCount
        XCTAssertEqual(images, 0)
        let targets = try await fixture.actor.metadataEnrichmentTargets()
        let afterTwoHours = await provider.pendingTargets(targets, now: Date().addingTimeInterval(2 * 60 * 60))
        let afterEightDays = await provider.pendingTargets(targets, now: Date().addingTimeInterval(8 * 24 * 60 * 60))
        XCTAssertTrue(afterTwoHours.isEmpty, "No offered artwork is not retried within the hour")
        XCTAssertEqual(afterEightDays.count, 2, "Matched targets are checked again on the weekly schedule")
    }

    func testImageHTTPFailureAndInvalidImageKeepMatchedDetails() async throws {
        let transports = [
            FixtureTransport(image: makeImage(), imageFailure: AudioDBClient.Failure.http(503)),
            FixtureTransport(image: Data("invalid image".utf8)),
        ]
        for transport in transports {
            let fixture = try makeFixture()
            let service = makeService(fixture, transport: transport)
            service.setEnabled(true)
            service.setActive(true)
            try await waitUntil({ !service.isRunning }, timeout: 5)

            let context = ModelContext(fixture.container)
            XCTAssertEqual(try context.fetch(FetchDescriptor<Artist>()).first?.biography, "Fixture biography")
            XCTAssertEqual(try context.fetch(FetchDescriptor<Album>()).first?.notes, "Fixture album description")
            XCTAssertEqual(service.revision, 2)
            XCTAssertEqual(service.status, "Some details are unavailable. Fonic will try again later.")
            let images = await transport.imageRequestCount
            XCTAssertEqual(images, 2)
        }
    }

    func testDisableDuringImageRequestDoesNotSaveLateMetadataOrArtwork() async throws {
        let fixture = try makeFixture()
        let requested = expectation(description: "Artwork request started")
        let transport = FixtureTransport(
            image: makeImage(), blocked: true, requested: requested,
            imageFailure: URLError(.networkConnectionLost), blockedEndpoint: "album.jpg"
        )
        let service = makeService(fixture, transport: transport)
        service.setEnabled(true)
        service.setActive(true)
        await fulfillment(of: [requested], timeout: 3)
        service.setEnabled(false)
        await transport.releaseResponse()
        try await waitUntil({ !service.isRunning }, timeout: 5)

        let context = ModelContext(fixture.container)
        let artist = try XCTUnwrap(context.fetch(FetchDescriptor<Artist>()).first)
        XCTAssertNil(artist.biography)
        XCTAssertNil(artist.artwork)
        XCTAssertEqual(service.revision, 0)
        XCTAssertEqual(service.status, "")
        let count = await transport.requestCount
        XCTAssertEqual(count, 3)
    }

    func testDisableDiscardsLateResponseAndKeepsPreviouslyStoredContent() async throws {
        let fixture = try makeFixture()
        let requested = expectation(description: "Provider request started")
        let transport = FixtureTransport(image: makeImage(), blocked: true, requested: requested)
        let service = makeService(fixture, transport: transport)
        service.setEnabled(true)
        service.setActive(true)
        await fulfillment(of: [requested], timeout: 3)
        service.setEnabled(false)
        await transport.releaseResponse()
        try await waitUntil({ !service.isRunning }, timeout: 5)

        let context = ModelContext(fixture.container)
        let artist = try XCTUnwrap(context.fetch(FetchDescriptor<Artist>()).first)
        XCTAssertNil(artist.biography)
        XCTAssertEqual(service.revision, 0)
        XCTAssertEqual(service.status, "")
        let count = await transport.requestCount
        XCTAssertEqual(count, 1)
        XCTAssertEqual(try context.fetch(FetchDescriptor<Track>()).count, 1)
    }

    func testSavedCheckpointsSurviveRelaunchAndNewImportsAreEnriched() async throws {
        let fixture = try makeFixture()
        let transport = FixtureTransport(image: makeImage())
        let first = makeService(fixture, transport: transport)
        first.setEnabled(true)
        first.setActive(true)
        try await waitUntil({ !first.isRunning }, timeout: 5)
        first.setEnabled(false)
        let previousCount = await transport.requestCount

        let relaunched = makeService(fixture, transport: transport)
        relaunched.setEnabled(true)
        relaunched.setActive(true)
        try await waitUntil({ !relaunched.isRunning }, timeout: 5)
        let afterRelaunch = await transport.requestCount
        XCTAssertEqual(afterRelaunch, previousCount)

        let context = ModelContext(fixture.container)
        let album = try XCTUnwrap(context.fetch(FetchDescriptor<Album>()).first)
        let artist = try XCTUnwrap(context.fetch(FetchDescriptor<Artist>()).first)
        let second = Track(
            url: fixture.audioURL, title: "Second song", artist: artist.name, album: album.title,
            audioFormat: "WAV", duration: 1
        )
        second.albumArtist = artist.name
        second.albumRelation = album
        second.artistRelation = artist
        context.insert(second)
        try context.save()
        relaunched.requestRun()
        try await waitUntil({ !relaunched.isRunning }, timeout: 5)
        let refreshed = try ModelContext(fixture.container).fetch(FetchDescriptor<Track>())
        XCTAssertEqual(refreshed.first(where: { $0.id == second.id })?.comments, "Second description")
        let afterImport = await transport.requestCount
        XCTAssertEqual(afterImport - afterRelaunch, 2, "Only the changed album and its tracks need another lookup")
    }

    func testInterruptedPassKeepsFinishedLookupsAndContinuesOnNextActivation() async throws {
        let fixture = try makeFixture()
        let context = ModelContext(fixture.container)
        let artist = try XCTUnwrap(context.fetch(FetchDescriptor<Artist>()).first)
        let second = Album(title: "Second Album", albumArtist: artist.name)
        second.artistRelation = artist
        let track = Track(
            url: fixture.audioURL, title: "Other song", artist: artist.name, album: second.title,
            audioFormat: "WAV", duration: 1
        )
        track.albumArtist = artist.name
        track.albumRelation = second
        track.artistRelation = artist
        context.insert(track)
        try context.save()
        let requested = expectation(description: "Second album lookup started")
        let transport = AlbumGateTransport(
            base: FixtureTransport(image: makeImage()), blockedAlbum: second.title, requested: requested
        )
        let service = MetadataEnrichmentService(dataActor: fixture.actor, client: AudioDBClient(
            interval: .zero, checkpointURL: fixture.checkpointURL, transport: { request, _ in
                try await transport.data(for: request)
            }
        ))

        service.setEnabled(true)
        service.setActive(true)
        await fulfillment(of: [requested], timeout: 5)
        // Leaving the foreground cancels the run partway through the album pass.
        service.setActive(false)
        await transport.release()
        try await waitUntil({ !service.isRunning }, timeout: 5)
        service.setActive(true)
        try await waitUntil({ !service.isRunning }, timeout: 5)

        let searches = await transport.albumSearches
        XCTAssertEqual(searches.filter { $0 == "Fixture Album" }.count, 1, "A finished album is not looked up again")
        XCTAssertEqual(searches.filter { $0 == "Second Album" }.count, 2, "The interrupted album is looked up again")
        XCTAssertEqual(try ModelContext(fixture.container).fetch(FetchDescriptor<Artist>()).first?.biography, "Fixture biography")
    }

    func testFolderInferredNamesAreNeverSentAsSearchTerms() async throws {
        let root = try makeTemporaryTestDirectory(named: "InferredNames", testCase: self)
        let picked = root.appendingPathComponent("Music", isDirectory: true)
        let folderAlbum = picked.appendingPathComponent("Folder Artist/Folder Album", isDirectory: true)
        try FileManager.default.createDirectory(at: folderAlbum, withIntermediateDirectories: true)
        try makeValidPCMTestWAVData().write(to: folderAlbum.appendingPathComponent("01 Untagged.wav"))
        let tagged = try TaggedAudioFixture.flac(
            comments: [("TITLE", "Tagged Song"), ("ARTIST", "Tagged Artist"), ("ALBUM", "Tagged Album")],
            testCase: self
        )
        try FileManager.default.copyItem(at: tagged, to: picked.appendingPathComponent("tagged.flac"))
        let schema = Schema(versionedSchema: SchemaV5.self)
        let container = try ModelContainer(
            for: schema, configurations: [ModelConfiguration(schema: schema, isStoredInMemoryOnly: true, cloudKitDatabase: .none)]
        )
        let actor = TrackDataActor(modelContainer: container)
        let processor = FileImportProcessor(
            trackDataActor: actor,
            metadataExtractor: MetadataExtractionService(formatDetectionService: AudioFormatDetectionManager()),
            musicContainerURL: root.appendingPathComponent("Managed", isDirectory: true)
        )
        let results = await processor.processFiles(await processor.discoverAudioFiles(from: [picked]))
        XCTAssertEqual(results.filter(\.succeeded).count, 2)

        let targets = try await actor.metadataEnrichmentTargets()
        XCTAssertFalse(targets.contains { $0.artist == "Folder Artist" || $0.title == "Folder Album" })
        XCTAssertTrue(targets.contains { $0.kind == .album && $0.title == "Tagged Album" })

        let requests = RequestRecorder()
        let service = MetadataEnrichmentService(dataActor: actor, client: AudioDBClient(
            interval: .zero, checkpointURL: root.appendingPathComponent("lookups.json"), transport: { request, _ in
                await requests.record(request)
                // Empty answers keep the run going, so every eligible target is tried.
                switch request.url?.lastPathComponent {
                case "searchalbum.php": return Data(#"{"album":null}"#.utf8)
                case "track.php": return Data(#"{"track":null}"#.utf8)
                default: return Data(#"{"artists":null}"#.utf8)
                }
            }
        ))
        service.setEnabled(true)
        service.setActive(true)
        try await waitUntil({ !service.isRunning }, timeout: 5)
        let sent = await requests.urls
        XCTAssertTrue(sent.contains { $0.contains("Tagged%20Album") }, "The tagged album is still looked up")
        XCTAssertTrue(sent.contains { $0.contains("searchalbum.php") == false && $0.contains("Tagged%20Artist") })
        XCTAssertFalse(sent.contains { $0.contains("Folder") }, "Folder names never leave the device")
    }

    func testReimportWithRealTagsMakesTheSourceSearchableAgain() async throws {
        let root = try makeTemporaryTestDirectory(named: "InferredNamesCleared", testCase: self)
        let picked = root.appendingPathComponent("Music", isDirectory: true)
        let folder = picked.appendingPathComponent("Folder Artist/Folder Album", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let source = folder.appendingPathComponent("01 Song.flac")
        try FileManager.default.copyItem(at: try TaggedAudioFixture.flac(comments: [], testCase: self), to: source)
        let schema = Schema(versionedSchema: SchemaV5.self)
        let container = try ModelContainer(
            for: schema, configurations: [ModelConfiguration(schema: schema, isStoredInMemoryOnly: true, cloudKitDatabase: .none)]
        )
        let actor = TrackDataActor(modelContainer: container)
        let processor = FileImportProcessor(
            trackDataActor: actor,
            metadataExtractor: MetadataExtractionService(formatDetectionService: AudioFormatDetectionManager()),
            musicContainerURL: root.appendingPathComponent("Managed", isDirectory: true)
        )
        func importPicked() async -> [FileImportProcessor.ProcessedFileResult] {
            await processor.processFiles(await processor.discoverAudioFiles(from: [picked]))
        }
        func searchable() async throws -> [MetadataEnrichmentTarget] {
            try await actor.metadataEnrichmentTargets()
        }

        let untagged = await importPicked()
        XCTAssertEqual(untagged.filter(\.succeeded).count, 1)
        let afterUntagged = try await searchable()
        XCTAssertTrue(afterUntagged.isEmpty, "Folder names are not searchable")

        // Tagged later and picked again: a duplicate, so the old track and its record stay.
        try FileManager.default.removeItem(at: source)
        let tagged = try TaggedAudioFixture.flac(comments: [("ARTIST", "Tag Artist"), ("ALBUM", "Tag Album")], testCase: self)
        try FileManager.default.copyItem(at: tagged, to: source)
        let duplicate = await importPicked()
        XCTAssertTrue(duplicate.first?.isDuplicate == true)
        let afterDuplicate = try await searchable()
        XCTAssertTrue(afterDuplicate.isEmpty)

        // Once the old track is gone, its artist row alone is never searched.
        let context = ModelContext(container)
        for track in try context.fetch(FetchDescriptor<Track>()) { context.delete(track) }
        try context.save()
        let afterRemoval = try await searchable()
        XCTAssertTrue(afterRemoval.isEmpty, "An artist named only by folders stays local without its tracks")

        // A new import of the now-tagged source clears the record.
        let reimported = await importPicked()
        XCTAssertEqual(reimported.filter(\.succeeded).count, 1)
        let targets = try await searchable()
        XCTAssertTrue(targets.contains { $0.kind == .album && $0.title == "Tag Album" })
        XCTAssertTrue(targets.contains { $0.kind == .artist && $0.artist == "Tag Artist" })
        XCTAssertFalse(targets.contains { $0.artist == "Folder Artist" })
        let records = try ModelContext(container).fetch(FetchDescriptor<MetadataEnrichmentState>())
            .filter { $0.key.hasPrefix(TrackDataActor.locallyInferredNamesKeyPrefix) }
        XCTAssertTrue(records.isEmpty)
    }

    func testOfflineFailureStopsOnceAndResumesOnNextActivation() async throws {
        let fixture = try makeFixture()
        let transport = FixtureTransport(image: makeImage(), failure: URLError(.notConnectedToInternet))
        let service = makeService(fixture, transport: transport)
        service.setEnabled(true)
        service.setActive(true)
        try await waitUntil({ !service.isRunning }, timeout: 5)
        let failedRequests = await transport.requestCount
        XCTAssertEqual(failedRequests, 1)
        XCTAssertEqual(service.revision, 0)
        XCTAssertEqual(service.status, "Updates paused. Check your connection and reopen Fonic to retry.")

        service.setActive(false)
        await transport.clearFailure()
        service.setActive(true)
        try await waitUntil({ !service.isRunning }, timeout: 5)
        XCTAssertGreaterThan(service.revision, 0)
    }

    func testRecoveryModeNeverStartsNetworkWork() async throws {
        let fixture = try makeFixture()
        let transport = FixtureTransport(image: makeImage())
        let service = MetadataEnrichmentService(
            dataActor: fixture.actor, client: client(fixture, transport: transport), allowsChanges: false
        )
        service.setEnabled(true)
        service.setActive(true)
        XCTAssertFalse(service.isRunning)
        let count = await transport.requestCount
        XCTAssertEqual(count, 0)
    }

    func testMismatchedArtistAndAmbiguousAlbumAreNotApplied() async throws {
        let fixture = try makeFixture()
        let targets = try await fixture.actor.metadataEnrichmentTargets()
        let target = try XCTUnwrap(targets.first(where: { $0.kind == .album }))
        for json in [
            #"{"album":[{"strArtist":"Other artist","strAlbum":"Fixture Album"}]}"#,
            #"{"album":[{"strArtist":"Fixture Artist","strAlbum":"Fixture Album","idAlbum":"1"},{"strArtist":"Fixture Artist","strAlbum":"Fixture Album","idAlbum":"2"}]}"#
        ] {
            let data = Data(json.utf8)
            let client = AudioDBClient(interval: .zero, checkpointURL: nil, transport: { _, _ in data })
            let result = try await client.fetch(target)
            XCTAssertNil(result)
        }
    }

    func testMalformedProviderResponseIsAnErrorRatherThanNoMatch() async throws {
        let fixture = try makeFixture()
        let targets = try await fixture.actor.metadataEnrichmentTargets()
        let target = try XCTUnwrap(targets.first)
        let client = AudioDBClient(interval: .zero, checkpointURL: nil, transport: { _, _ in
            Data(#"{"error":"Provider unavailable"}"#.utf8)
        })
        do {
            _ = try await client.fetch(target)
            XCTFail("An error payload must not be cached as a successful lookup")
        } catch AudioDBClient.Failure.invalidResponse {
            // Expected.
        }
    }

    func testLocalAlbumsWithDifferentPunctuationKeepTheirOwnTracks() async throws {
        let fixture = try makeFixture()
        let context = ModelContext(fixture.container)
        let album = Album(title: "Fixture.Album", albumArtist: "Fixture Artist")
        let track = Track(
            url: fixture.audioURL, title: "Other song", artist: "Fixture Artist",
            album: album.title, audioFormat: "WAV", duration: 1
        )
        track.albumArtist = album.albumArtist
        track.albumRelation = album
        context.insert(track)
        try context.save()
        let targets = try await fixture.actor.metadataEnrichmentTargets().filter { $0.kind == .album }
        XCTAssertEqual(targets.count, 2)
        XCTAssertEqual(targets.first(where: { $0.title == "Fixture Album" })?.songs.map(\.id), [fixture.trackID])
        XCTAssertEqual(targets.first(where: { $0.title == "Fixture.Album" })?.songs.map(\.id), [track.id])
    }

    func testArtworkURLsStayOnTheProviderAndUseHTTPS() {
        XCTAssertNil(AudioDBClient.imageURL("file:///private/image.jpg"))
        XCTAssertNil(AudioDBClient.imageURL("https://theaudiodb.com.evil.example/image.jpg"))
        XCTAssertNil(AudioDBClient.imageURL("https://user:password@theaudiodb.com/image.jpg"))
        XCTAssertEqual(AudioDBClient.imageURL("http://r2.theaudiodb.com/image.jpg")?.scheme, "https")
    }

    func testSingleUnreviewedArtistIsNotAppliedEvenWithAnExactName() async throws {
        let fixture = try makeFixture()
        let targets = try await fixture.actor.metadataEnrichmentTargets()
        var target = try XCTUnwrap(targets.first { $0.kind == .artist })
        target.providerIDs = [:]
        let fetched = try await client(fixture, transport: FixtureTransport(image: makeImage())).fetch(target)
        let result = try XCTUnwrap(fetched)
        XCTAssertTrue(result.requiresConfirmation)
        let changed = try await fixture.actor.applyMetadataEnrichment(result, to: target)
        XCTAssertFalse(changed)
        XCTAssertNil(try ModelContext(fixture.container).fetch(FetchDescriptor<Artist>()).first?.biography)
    }

    func testAlternateArtistNameIsOfferedForReviewWithoutDiscardingPunctuation() async throws {
        let target = MetadataEnrichmentTarget(id: UUID(), kind: .artist, artist: "Alias B.C.", title: "", year: nil, needsArtwork: false, songs: [])
        let data = Data(#"{"artists":[{"idArtist":"10","strArtist":"Canonical Artist","strArtistAlternate":"Alias B.C."}]}"#.utf8)
        let client = AudioDBClient(interval: .zero, checkpointURL: nil, transport: { _, _ in data })
        let result = try await client.fetch(target)
        XCTAssertTrue(result?.requiresConfirmation == true)
        XCTAssertEqual(result?.record["strArtist"], "Canonical Artist")
        XCTAssertNotEqual(AudioDBClient.normalized("A.B"), AudioDBClient.normalized("AB"))
        XCTAssertNotEqual(AudioDBClient.normalized("A B"), AudioDBClient.normalized("AB"))
    }

    func testSingleAlbumWithContradictoryYearRemainsUnresolved() async throws {
        let fixture = try makeFixture()
        let targets = try await fixture.actor.metadataEnrichmentTargets()
        var target = try XCTUnwrap(targets.first { $0.kind == .album })
        target.year = 2025
        let result = try await client(fixture, transport: FixtureTransport(image: makeImage())).fetch(target)
        XCTAssertNil(result)
    }

    func testTrackFailureKeepsAlbumDetailsAndLaterArtistWork() async throws {
        let fixture = try makeFixture()
        let transport = FixtureTransport(image: makeImage(), trackFailure: AudioDBClient.Failure.http(503))
        let service = makeService(fixture, transport: transport)
        service.setEnabled(true)
        service.setActive(true)
        try await waitUntil({ !service.isRunning }, timeout: 5)
        let context = ModelContext(fixture.container)
        XCTAssertEqual(try context.fetch(FetchDescriptor<Album>()).first?.notes, "Fixture album description")
        XCTAssertEqual(try context.fetch(FetchDescriptor<Artist>()).first?.biography, "Fixture biography")
        XCTAssertEqual(try context.fetch(FetchDescriptor<Album>()).first?.totalTracks, 0)
        XCTAssertEqual(service.status, "Some details are unavailable. Fonic will try again later.")
    }

    func testReturnedTrackRowsDoNotBecomeAuthoritativeAlbumTotals() async throws {
        let fixture = try makeFixture()
        let service = makeService(fixture, transport: FixtureTransport(image: makeImage()))
        service.setEnabled(true)
        service.setActive(true)
        try await waitUntil({ !service.isRunning }, timeout: 5)
        let context = ModelContext(fixture.container)
        XCTAssertEqual(try context.fetch(FetchDescriptor<Album>()).first?.totalTracks, 0)
        XCTAssertNil(try context.fetch(FetchDescriptor<Track>()).first?.totalTracks)
    }

    func testRejectingDownloadsPreservesSubsequentEditsAndEmbeddedArtwork() async throws {
        let fixture = try makeFixture()
        let service = makeService(fixture, transport: FixtureTransport(image: makeImage()))
        service.setEnabled(true)
        service.setActive(true)
        try await waitUntil({ !service.isRunning }, timeout: 5)
        let context = ModelContext(fixture.container)
        let album = try XCTUnwrap(context.fetch(FetchDescriptor<Album>()).first)
        let track = try XCTUnwrap(context.fetch(FetchDescriptor<Track>()).first)
        album.notes = "My edited notes"
        track.comments = "My edited comment"
        let embedded = makeImage(color: .green)
        album.artwork = embedded
        album.hasEmbeddedArtwork = true
        try context.save()
        let targets = try await fixture.actor.metadataEnrichmentTargets()
        let target = try XCTUnwrap(targets.first { $0.kind == .album })
        try await fixture.actor.rejectMetadataEnrichment(target, provider: "TheAudioDB", id: "20", removeDownloads: true)
        let fresh = ModelContext(fixture.container)
        let saved = try XCTUnwrap(fresh.fetch(FetchDescriptor<Album>()).first)
        XCTAssertEqual(saved.notes, "My edited notes")
        XCTAssertEqual(saved.artwork, embedded)
        XCTAssertNil(saved.label)
        XCTAssertEqual(try fresh.fetch(FetchDescriptor<Track>()).first?.comments, "My edited comment")
        XCTAssertEqual(try fresh.fetch(FetchDescriptor<Track>()).first?.genre, "Original genre")
        let artistTarget = try XCTUnwrap(targets.first { $0.kind == .artist })
        try await fixture.actor.rejectMetadataEnrichment(artistTarget, provider: "TheAudioDB", id: "10", removeDownloads: true)
        XCTAssertNil(try ModelContext(fixture.container).fetch(FetchDescriptor<Artist>()).first?.externalUrls["TheAudioDB"])
    }

    func testReviewConfirmationAcceptsOnlyTheSelectedIdentity() async throws {
        let fixture = try makeFixture()
        let context = ModelContext(fixture.container)
        for state in try context.fetch(FetchDescriptor<MetadataEnrichmentState>()) { state.providerIDs = [:] }
        try context.save()
        let service = makeService(fixture, transport: FixtureTransport(image: makeImage()))
        service.setEnabled(true)
        service.setActive(true)
        try await waitUntil({ !service.isRunning }, timeout: 5)
        XCTAssertEqual(service.reviewItems.filter { $0.candidate != nil }.count, 2)
        XCTAssertEqual(service.revision, 0)
        let artist = try XCTUnwrap(service.reviewItems.first { $0.target.kind == .artist })
        await service.confirm(artist)
        try await waitUntil({ !service.isRunning }, timeout: 5)
        let refreshed = ModelContext(fixture.container)
        XCTAssertEqual(try refreshed.fetch(FetchDescriptor<Artist>()).first?.biography, "Fixture biography")
        XCTAssertNil(try refreshed.fetch(FetchDescriptor<Album>()).first?.notes)
        XCTAssertNotNil(service.reviewItems.first { $0.target.kind == .album }?.candidate)
    }

    func testReviewSuggestionsSurviveRelaunchAndCanBeAccepted() async throws {
        let fixture = try makeFixture()
        let context = ModelContext(fixture.container)
        for state in try context.fetch(FetchDescriptor<MetadataEnrichmentState>()) { state.providerIDs = [:] }
        try context.save()
        let transport = FixtureTransport(image: makeImage())
        let first = makeService(fixture, transport: transport)
        first.setEnabled(true)
        first.setActive(true)
        try await waitUntil({ !first.isRunning }, timeout: 5)
        XCTAssertEqual(first.reviewItems.filter { $0.candidate != nil }.count, 2)
        first.setEnabled(false)
        let requestsBeforeRelaunch = await transport.requestCount

        let relaunched = makeService(fixture, transport: transport)
        await relaunched.refreshReviewItems()
        XCTAssertEqual(relaunched.reviewItems.filter { $0.candidate != nil }.count, 2, "Suggestions survive a relaunch")
        let requestsAfterRelaunch = await transport.requestCount
        XCTAssertEqual(requestsAfterRelaunch, requestsBeforeRelaunch, "Stored suggestions need no new lookup")

        relaunched.setEnabled(true)
        relaunched.setActive(true)
        try await waitUntil({ !relaunched.isRunning }, timeout: 5)
        let artist = try XCTUnwrap(relaunched.reviewItems.first { $0.target.kind == .artist })
        XCTAssertNotNil(artist.candidate)
        await relaunched.confirm(artist)
        try await waitUntil({ !relaunched.isRunning }, timeout: 5)
        XCTAssertEqual(try ModelContext(fixture.container).fetch(FetchDescriptor<Artist>()).first?.biography, "Fixture biography")
        XCTAssertNil(relaunched.reviewItems.first { $0.target.kind == .artist }?.candidate)
    }

    func testReviewListsMatchesThatNeedReviewFirst() {
        func item(
            _ name: String, kind: MetadataEnrichmentTarget.Kind, candidate: Bool = false, downloaded: Bool = false
        ) -> MetadataEnrichmentService.ReviewItem {
            var target = MetadataEnrichmentTarget(
                id: UUID(), kind: kind, artist: name, title: name, year: nil, needsArtwork: false, songs: []
            )
            if downloaded { target.downloadedSources = ["label": "TheAudioDB"] }
            let result = candidate ? MetadataEnrichmentResult(
                record: AudioDBRecord(values: [:]), tracks: [], artwork: nil, artworkURL: nil, artworkFailed: false
            ) : nil
            return MetadataEnrichmentService.ReviewItem(target: target, candidate: result)
        }
        let items = [
            item("A", kind: .artist), item("B", kind: .artist, downloaded: true), item("C", kind: .artist, candidate: true),
            item("D", kind: .album, candidate: true), item("E", kind: .album),
        ]

        let ordered = MetadataEnrichmentService.orderedForReview(items).map(\.target.artist)

        XCTAssertEqual(ordered, ["C", "D", "B", "A", "E"])
    }

    func testCarriedCheckpointAcceptsTheSignatureBeforeAndAfterFilledNumbers() async throws {
        let directory = try makeTemporaryTestDirectory(named: "DualSignature", testCase: self)
        let client = AudioDBClient(interval: .zero, checkpointURL: directory.appendingPathComponent("lookups.json"), transport: { _, _ in
            throw URLError(.notConnectedToInternet)
        })
        let songID = UUID()
        let target = MetadataEnrichmentTarget(
            id: UUID(), kind: .album, artist: "Artist", title: "Album", year: nil, needsArtwork: false,
            songs: [.init(id: songID, title: "Song", artist: "Artist", number: nil, duration: 100)]
        )
        _ = await client.pendingTargets([target])
        await client.recordAttempt(target)
        let filled = target.fillingSongNumbers(from: [songID: EmbeddedTagValues(trackNumber: 1)])

        await client.carryCheckpoints(from: [target], to: [filled])

        let dueBeforeWrite = await client.pendingTargets([target])
        let dueAfterWrite = await client.pendingTargets([filled])
        XCTAssertTrue(dueBeforeWrite.isEmpty, "Until the backfill writes, the old signature is still accepted")
        XCTAssertTrue(dueAfterWrite.isEmpty)
        var edited = filled
        edited.year = 1999
        let dueAfterEdit = await client.pendingTargets([edited])
        XCTAssertEqual(dueAfterEdit.count, 1, "Any other change still makes the album due")

        var renumbered = filled
        renumbered.songs = [.init(id: songID, title: "Song", artist: "Artist", number: 2, duration: 100)]
        await client.carryCheckpoints(from: [filled], to: [renumbered])
        let dueAfterRenumber = await client.pendingTargets([renumbered])
        XCTAssertEqual(dueAfterRenumber.count, 1, "Changing an existing number is not a fill and is not carried")
    }

    func testCheckpointChangesWhenMatchingEvidenceOrArtworkNeedChanges() async throws {
        let fixture = try makeFixture()
        let client = client(fixture, transport: FixtureTransport(image: makeImage()))
        let targets = try await fixture.actor.metadataEnrichmentTargets()
        let target = try XCTUnwrap(targets.first { $0.kind == .album })
        _ = await client.pendingTargets([target])
        await client.recordAttempt(target)
        var changed = target
        changed.year = 2020
        let afterYear = await client.pendingTargets([changed])
        XCTAssertEqual(afterYear.count, 1)
        changed = target
        changed.needsArtwork.toggle()
        let afterArtwork = await client.pendingTargets([changed])
        XCTAssertEqual(afterArtwork.count, 1)
    }

    func testRejectingNewSuggestionKeepsAcceptedDownloads() async throws {
        let fixture = try makeFixture()
        let service = makeService(fixture, transport: FixtureTransport(image: makeImage()))
        service.setEnabled(true)
        service.setActive(true)
        try await waitUntil({ !service.isRunning }, timeout: 5)
        let targets = try await fixture.actor.metadataEnrichmentTargets()
        let album = try XCTUnwrap(targets.first { $0.kind == .album })
        try await fixture.actor.rejectMetadataEnrichment(album, provider: "TheAudioDB", id: "99")
        let context = ModelContext(fixture.container)
        XCTAssertEqual(try context.fetch(FetchDescriptor<Album>()).first?.label, "Fixture label")
        XCTAssertNotNil(try context.fetch(FetchDescriptor<Album>()).first?.artwork)
        let refreshed = try await fixture.actor.metadataEnrichmentTargets()
        XCTAssertEqual(refreshed.first { $0.kind == .album }?.providerIDs["TheAudioDB"], "20")
        XCTAssertTrue(refreshed.first { $0.kind == .album }?.rejectedIDs.contains("TheAudioDB:99") == true)
    }

    func testMusicBrainzReleaseGroupDoesNotApproveAudioDBEditionArtwork() async throws {
        let target = MetadataEnrichmentTarget(
            id: UUID(), kind: .album, artist: "Artist", title: "Album", year: nil, needsArtwork: true, songs: [],
            providerIDs: ["MusicBrainzRelease": "release", "MusicBrainzReleaseGroup": "group"]
        )
        let client = AudioDBClient(interval: .zero, checkpointURL: nil, transport: { request, _ in
            if request.url?.lastPathComponent == "track.php" { return Data(#"{"track":null}"#.utf8) }
            guard request.url?.lastPathComponent == "searchalbum.php" else { throw URLError(.unsupportedURL) }
            return Data(#"{"album":[{"idAlbum":"20","strArtist":"Artist","strAlbum":"Album","strMusicBrainzID":"group","strAlbumThumb":"https://r2.theaudiodb.com/album.jpg"}]}"#.utf8)
        })
        let result = try await client.fetch(target)
        XCTAssertTrue(result?.requiresConfirmation == true)
        XCTAssertNil(result?.artwork)
        XCTAssertFalse(result?.artworkFailed == true, "Unapproved covers are never requested")
    }

    func testDiscTrackTotalsAreNotReplacedWithWholeAlbumTotals() async throws {
        let fixture = try makeFixture()
        let context = ModelContext(fixture.container)
        let track = try XCTUnwrap(context.fetch(FetchDescriptor<Track>()).first)
        track.discNumber = 2
        track.trackNumber = 1
        try context.save()
        let targets = try await fixture.actor.metadataEnrichmentTargets()
        let target = try XCTUnwrap(targets.first { $0.kind == .album })
        let result = MetadataEnrichmentResult(
            record: AudioDBRecord(values: ["intTotalTracks": "4"]),
            tracks: [AudioDBRecord(values: ["strTrack": "First song", "strArtist": "Fixture Artist",
                                           "intTrackNumber": "1", "intCD": "2", "intTotalTracks": "2"])],
            artwork: nil, artworkURL: nil, artworkFailed: false, source: "MusicBrainz", hasCompleteTrackList: true
        )
        _ = try await fixture.actor.applyMetadataEnrichment(result, to: target)
        let fresh = ModelContext(fixture.container)
        XCTAssertEqual(try fresh.fetch(FetchDescriptor<Album>()).first?.totalTracks, 4)
        XCTAssertEqual(try fresh.fetch(FetchDescriptor<Track>()).first?.totalTracks, 2)
        let refreshed = try await fixture.actor.metadataEnrichmentTargets()
        XCTAssertNil(refreshed.first { $0.kind == .album }?.totalTracks)
        XCTAssertEqual(refreshed.first { $0.kind == .album }?.songs.first?.totalTracks, 2)
    }

    func testMusicBrainzIsOptInAndEnablingItInvalidatesProviderCheckpoint() async throws {
        let fixture = try makeFixture()
        let optional = FixtureTransport(image: Data(), failure: URLError(.notConnectedToInternet))
        let service = MetadataEnrichmentService(
            dataActor: fixture.actor, client: client(fixture, transport: FixtureTransport(image: makeImage())),
            musicBrainz: MusicBrainzClient(interval: .zero, transport: { request, _ in try await optional.data(for: request) })
        )
        service.setEnabled(true)
        service.setActive(true)
        try await waitUntil({ !service.isRunning }, timeout: 5)
        let disabledRequests = await optional.requestCount
        XCTAssertEqual(disabledRequests, 0)
        service.setMusicBrainzEnabled(true)
        try await waitUntil({ !service.isRunning }, timeout: 5)
        let enabledRequests = await optional.requestCount
        XCTAssertEqual(enabledRequests, 1)
        XCTAssertEqual(service.status, "Some details are unavailable. Fonic will try again later.")
        XCTAssertEqual(try ModelContext(fixture.container).fetch(FetchDescriptor<Album>()).first?.label, "Fixture label")
    }

    func testMusicBrainzMetadataSurvivesCoverFailureAndKeepsSourceIdentity() async throws {
        let fixture = try makeFixture()
        let transport = FixtureTransport(image: Data())
        let service = musicBrainzService(fixture, transport: transport)
        service.setMusicBrainzEnabled(true)
        service.setEnabled(true)
        service.setActive(true)
        try await waitUntil({ !service.isRunning }, timeout: 5)
        let context = ModelContext(fixture.container)
        XCTAssertEqual(try context.fetch(FetchDescriptor<Album>()).first?.label, "MusicBrainz label")
        let targets = try await fixture.actor.metadataEnrichmentTargets()
        let album = try XCTUnwrap(targets.first { $0.kind == .album })
        XCTAssertEqual(album.providerIDs["MusicBrainzRelease"], "10000000-0000-0000-0000-000000000001")
        XCTAssertEqual(album.downloadedSources["label"], "MusicBrainz")
        XCTAssertEqual(service.status, "Some details are unavailable. Fonic will try again later.")
    }

    func testDisableDuringMusicBrainzAndCoverRequestsPreventsLateWrites() async throws {
        for endpoint in ["release", "10000000-0000-0000-0000-000000000001"] {
            let fixture = try makeFixture()
            let requested = expectation(description: "Optional provider request started")
            let transport = FixtureTransport(image: Data(), blocked: true, requested: requested, blockedEndpoint: endpoint)
            let service = musicBrainzService(fixture, transport: transport)
            service.setMusicBrainzEnabled(true)
            service.setEnabled(true)
            service.setActive(true)
            await fulfillment(of: [requested], timeout: 3)
            service.setEnabled(false)
            await transport.releaseResponse()
            try await waitUntil({ !service.isRunning }, timeout: 5)
            XCTAssertEqual(service.revision, 0)
            XCTAssertNil(try ModelContext(fixture.container).fetch(FetchDescriptor<Album>()).first?.label)
            let count = await transport.requestCount
            XCTAssertEqual(count, endpoint == "release" ? 1 : 2)
        }
    }

    private func musicBrainzService(_ fixture: Fixture, transport: FixtureTransport) -> MetadataEnrichmentService {
        MetadataEnrichmentService(
            dataActor: fixture.actor, client: client(fixture, transport: FixtureTransport(image: makeImage())),
            musicBrainz: MusicBrainzClient(interval: .zero, transport: { request, _ in try await transport.data(for: request) })
        )
    }

    func testAppleFallbackIsOptInAndSavesMetadataWhenAudioDBIsUnavailable() async throws {
        let fixture = try makeFixture()
        let probe = try appleProbe(fixture)
        let transport = FixtureTransport(image: Data(), failure: URLError(.notConnectedToInternet))
        let service = MetadataEnrichmentService(
            dataActor: fixture.actor,
            client: client(fixture, transport: transport),
            musicKit: MusicKitClient(lookup: { _ in await probe.lookup() })
        )
        service.setEnabled(true)
        service.setActive(true)
        try await waitUntil({ !service.isRunning }, timeout: 5)
        let disabledCount = await probe.count
        XCTAssertEqual(disabledCount, 0)
        service.setMusicKitEnabled(true)
        try await waitUntil({ !service.isRunning }, timeout: 5)
        let context = ModelContext(fixture.container)
        XCTAssertEqual(try context.fetch(FetchDescriptor<Album>()).first?.label, "Apple catalog label")
        XCTAssertEqual(try context.fetch(FetchDescriptor<Track>()).first?.genre, "Original genre")
        let targets = try await fixture.actor.metadataEnrichmentTargets()
        XCTAssertEqual(targets.first { $0.kind == .album }?.downloadedSources["label"], "Apple Music")
        let enabledCount = await probe.count
        XCTAssertEqual(enabledCount, 1)
        let requests = await transport.requestCount
        XCTAssertEqual(requests, 2, "Only one request to the unavailable provider per run")
        XCTAssertEqual(service.status, "Some details are unavailable. Fonic will try again later.")
    }

    func testAppleMissAlongsideAudioDBOutageStillChecksLaterAlbums() async throws {
        let fixture = try makeFixture()
        let context = ModelContext(fixture.container)
        let artist = try XCTUnwrap(context.fetch(FetchDescriptor<Artist>()).first)
        let album = Album(title: "Another Album", albumArtist: artist.name)
        album.artistRelation = artist
        let track = Track(url: fixture.audioURL, title: "Another song", artist: artist.name, album: album.title, audioFormat: "WAV", duration: 1)
        track.albumArtist = artist.name
        track.albumRelation = album
        track.artistRelation = artist
        context.insert(track)
        try context.save()

        let probe = try appleProbe(fixture)
        let transport = FixtureTransport(image: Data(), failure: URLError(.timedOut))
        let provider = client(fixture, transport: transport)
        let service = MetadataEnrichmentService(
            dataActor: fixture.actor, client: provider,
            musicKit: MusicKitClient(lookup: { target in
                let matches = await probe.lookup()
                return target.title == "Fixture Album" ? matches : []
            })
        )
        let targets = try await fixture.actor.metadataEnrichmentTargets()
        service.retry(try XCTUnwrap(targets.first { $0.id == album.id }))
        service.setMusicKitEnabled(true)
        service.setEnabled(true)
        service.setActive(true)
        try await waitUntil({ !service.isRunning }, timeout: 5)

        let appleCount = await probe.count
        let audioCount = await transport.requestCount
        XCTAssertEqual(appleCount, 2)
        XCTAssertEqual(audioCount, 1)
        XCTAssertEqual(service.revision, 1)
        XCTAssertEqual(service.status, "Some details are unavailable. Fonic will try again later.")
        let refreshed = try await fixture.actor.metadataEnrichmentTargets()
        let soon = await provider.pendingTargets(refreshed, now: Date().addingTimeInterval(1800))
        let later = await provider.pendingTargets(refreshed, now: Date().addingTimeInterval(3700))
        XCTAssertTrue(soon.isEmpty)
        XCTAssertEqual(later.count, refreshed.count)
    }

    func testManualArtistRetryPrecedesAnUnrelatedFailingAlbum() async throws {
        let fixture = try makeFixture()
        let recorder = RequestRecorder()
        let provider = AudioDBClient(interval: .zero, checkpointURL: fixture.checkpointURL) { request, _ in
            await recorder.record(request)
            throw URLError(.timedOut)
        }
        let service = MetadataEnrichmentService(dataActor: fixture.actor, client: provider)
        let targets = try await fixture.actor.metadataEnrichmentTargets()
        service.setEnabled(true)
        service.setActive(true)
        try await waitUntil({ !service.isRunning }, timeout: 5)
        service.retry(try XCTUnwrap(targets.first { $0.kind == .artist }))
        try await waitUntil({ !service.isRunning }, timeout: 5)
        let urls = await recorder.urls
        XCTAssertEqual(urls.count, 2)
        XCTAssertTrue(urls.last?.contains("/artist.php?") == true)
    }

    func testAppleErrorSurvivesSkippedArtistAndClearsOnSuccessfulEmptySearch() async throws {
        let fixture = try makeFixture()
        let probe = try appleProbe(fixture)
        let service = MetadataEnrichmentService(
            dataActor: fixture.actor, client: client(fixture, transport: FixtureTransport(image: makeImage())),
            musicKit: MusicKitClient(lookup: { _ in
                _ = await probe.lookup()
                if await probe.count == 1 { throw URLError(.timedOut) }
                return []
            })
        )
        service.setMusicKitEnabled(true)
        service.setEnabled(true)
        service.setActive(true)
        try await waitUntil({ !service.isRunning }, timeout: 5)
        let error = MusicKitClient.connectionMessage(URLError(.timedOut))
        XCTAssertEqual(service.musicKitStatus, error)
        let targets = try await fixture.actor.metadataEnrichmentTargets()
        service.retry(try XCTUnwrap(targets.first { $0.kind == .artist }))
        try await waitUntil({ !service.isRunning }, timeout: 5)
        XCTAssertEqual(service.musicKitStatus, error)
        service.retry(try XCTUnwrap(targets.first { $0.kind == .album }))
        try await waitUntil({ !service.isRunning }, timeout: 5)
        XCTAssertEqual(service.musicKitStatus, "Apple Music catalog connection verified.")
        service.setMusicKitEnabled(false)
        try await waitUntil({ !service.isRunning }, timeout: 5)
        XCTAssertTrue(service.musicKitStatus.isEmpty)
    }

    func testAppleThrottleDoesNotBlockAudioDBArtistOrShortenRetryAfter() async throws {
        let fixture = try makeFixture()
        let transport = FixtureTransport(image: makeImage())
        let provider = AudioDBClient(interval: .zero, checkpointURL: fixture.checkpointURL) { request, _ in
            if request.url?.lastPathComponent == "searchalbum.php" { return Data(#"{"album":null}"#.utf8) }
            return try await transport.data(for: request)
        }
        let service = MetadataEnrichmentService(
            dataActor: fixture.actor, client: provider,
            musicKit: MusicKitClient(lookup: { _ in throw AudioDBClient.Failure.throttled(7200) })
        )
        service.setMusicKitEnabled(true)
        service.setEnabled(true)
        service.setActive(true)
        try await waitUntil({ !service.isRunning }, timeout: 5)
        XCTAssertEqual(service.status, "Some details are unavailable. Fonic will try again later.")
        XCTAssertEqual(service.musicKitStatus, "Apple Music has temporarily limited requests. Try again later.")
        let context = ModelContext(fixture.container)
        XCTAssertNotNil(try context.fetch(FetchDescriptor<Artist>()).first?.artwork)
        let targets = try await fixture.actor.metadataEnrichmentTargets()
        let before = await provider.pendingTargets(targets, now: Date().addingTimeInterval(7100))
        let after = await provider.pendingTargets(targets, now: Date().addingTimeInterval(7300))
        XCTAssertTrue(before.isEmpty)
        XCTAssertEqual(after.map(\.kind), [.album])
    }

    func testAllSourcesUnavailableStopAfterOneRequestEach() async throws {
        let fixture = try makeFixture()
        let audio = FixtureTransport(image: Data(), failure: URLError(.notConnectedToInternet))
        let brainz = FixtureTransport(image: Data(), failure: URLError(.timedOut))
        let probe = try appleProbe(fixture)
        let service = MetadataEnrichmentService(
            dataActor: fixture.actor, client: client(fixture, transport: audio),
            musicBrainz: MusicBrainzClient(interval: .zero, transport: { request, _ in try await brainz.data(for: request) }),
            musicKit: MusicKitClient(lookup: { _ in
                _ = await probe.lookup()
                throw MusicKitClient.Failure.authorizationRequired
            })
        )
        service.setMusicBrainzEnabled(true)
        service.setMusicKitEnabled(true)
        service.setEnabled(true)
        service.setActive(true)
        try await waitUntil({ !service.isRunning }, timeout: 5)
        let counts = await [audio.requestCount, brainz.requestCount, probe.count]
        XCTAssertEqual(counts, [1, 1, 1])
        XCTAssertEqual(service.status, "Updates paused. Check your connection and reopen Fonic to retry.")
        XCTAssertEqual(service.musicKitStatus, MusicKitClient.connectionMessage(MusicKitClient.Failure.authorizationRequired))
        XCTAssertEqual(service.revision, 0)
    }

    func testThrottledRecheckKeepsSuggestionAndHonorsServerDelay() async throws {
        let fixture = try makeFixture()
        let context = ModelContext(fixture.container)
        for state in try context.fetch(FetchDescriptor<MetadataEnrichmentState>()) { state.providerIDs = [:] }
        try context.save()
        let first = makeService(fixture, transport: FixtureTransport(image: makeImage()))
        first.setEnabled(true)
        first.setActive(true)
        try await waitUntil({ !first.isRunning }, timeout: 5)
        let item = try XCTUnwrap(first.reviewItems.first { $0.target.kind == .album })
        XCTAssertNotNil(item.candidate)
        first.setEnabled(false)

        let provider = AudioDBClient(interval: .zero, checkpointURL: fixture.checkpointURL) { _, _ in
            throw AudioDBClient.Failure.throttled(120)
        }
        let service = MetadataEnrichmentService(dataActor: fixture.actor, client: provider)
        service.retry(item.target)
        service.setEnabled(true)
        service.setActive(true)
        try await waitUntil({ !service.isRunning }, timeout: 5)
        XCTAssertEqual(service.status, "Updates paused. Artwork services are limiting requests. Try again later.")
        let targets = try await fixture.actor.metadataEnrichmentTargets()
        let suggestions = await provider.reviewCandidates(for: targets)
        XCTAssertNotNil(suggestions[item.id])
        let before = await provider.pendingTargets(targets, now: Date().addingTimeInterval(90))
        let after = await provider.pendingTargets(targets, now: Date().addingTimeInterval(150))
        XCTAssertTrue(before.isEmpty)
        XCTAssertEqual(after.map(\.id), [item.target.id])
    }

    func testRestrictedAuthorizationDoesNotSuggestChangingPermissionOrContactApple() async throws {
        let fixture = try makeFixture()
        let service = MetadataEnrichmentService(
            dataActor: fixture.actor, client: client(fixture, transport: FixtureTransport(image: makeImage())),
            musicKit: MusicKitClient(authorize: { .restricted }, accessCheck: { XCTFail("Restricted catalog access") })
        )
        service.setEnabled(true)
        service.setActive(true)
        try await waitUntil({ !service.isRunning }, timeout: 5)
        let connected = await service.connectMusicKit()
        XCTAssertFalse(connected)
        XCTAssertEqual(service.musicKitStatus, "Apple Music access is restricted on this device.")
    }

    func testDisablingEnrichmentDuringAppleFallbackPreventsLateWrites() async throws {
        let fixture = try makeFixture()
        let started = expectation(description: "Apple fallback started")
        let probe = try appleProbe(fixture, started: started)
        let service = MetadataEnrichmentService(
            dataActor: fixture.actor,
            client: client(fixture, transport: FixtureTransport(image: Data(), failure: URLError(.notConnectedToInternet))),
            musicKit: MusicKitClient(lookup: { _ in await probe.lookup() })
        )
        service.setMusicKitEnabled(true)
        service.setEnabled(true)
        service.setActive(true)
        await fulfillment(of: [started], timeout: 3)
        service.setEnabled(false)
        await probe.release()
        try await waitUntil({ !service.isRunning }, timeout: 5)
        XCTAssertNil(try ModelContext(fixture.container).fetch(FetchDescriptor<Album>()).first?.label)
        XCTAssertEqual(service.revision, 0)
    }

    func testAppleConnectionFinishesWhenAuthorizationPromptDeactivatesScene() async throws {
        let fixture = try makeFixture()
        let shown = expectation(description: "Authorization prompt shown")
        let prompt = AppleAuthorizationPrompt(shown: shown)
        let service = appleConnectionService(fixture, prompt: prompt)
        service.setEnabled(true)
        service.setActive(true)
        try await waitUntil({ !service.isRunning }, timeout: 5)
        let connection = Task { await service.connectMusicKit() }
        await fulfillment(of: [shown], timeout: 3)
        service.setActive(false)
        await prompt.answer(.authorized)
        let connected = await connection.value
        XCTAssertTrue(connected)
        XCTAssertEqual(service.musicKitStatus, String(localized: "Apple Music catalog connection verified."))
        let checks = await prompt.accessChecks
        XCTAssertEqual(checks, 1)
    }

    func testTurningOffEnrichmentDuringApplePromptEndsConnectionWithoutCatalogRequest() async throws {
        let fixture = try makeFixture()
        let shown = expectation(description: "Authorization prompt shown")
        let prompt = AppleAuthorizationPrompt(shown: shown)
        let service = appleConnectionService(fixture, prompt: prompt)
        service.setEnabled(true)
        service.setActive(true)
        try await waitUntil({ !service.isRunning }, timeout: 5)
        let connection = Task { await service.connectMusicKit() }
        await fulfillment(of: [shown], timeout: 3)
        service.setEnabled(false)
        await prompt.answer(.authorized)
        let connected = await connection.value
        XCTAssertFalse(connected)
        XCTAssertEqual(service.musicKitStatus, "")
        XCTAssertFalse(service.isConnectingMusicKit)
        let checks = await prompt.accessChecks
        XCTAssertEqual(checks, 0)
    }

    func testDeniedAppleAuthorizationExplainsHowToAllowAccess() async throws {
        let fixture = try makeFixture()
        let shown = expectation(description: "Authorization prompt shown")
        let prompt = AppleAuthorizationPrompt(shown: shown)
        let service = appleConnectionService(fixture, prompt: prompt)
        service.setEnabled(true)
        service.setActive(true)
        try await waitUntil({ !service.isRunning }, timeout: 5)
        let connection = Task { await service.connectMusicKit() }
        await fulfillment(of: [shown], timeout: 3)
        await prompt.answer(.denied)
        let connected = await connection.value
        XCTAssertFalse(connected)
        XCTAssertEqual(service.musicKitStatus, MusicKitClient.connectionMessage(MusicKitClient.Failure.authorizationRequired))
        let checks = await prompt.accessChecks
        XCTAssertEqual(checks, 0)
    }

    private func appleConnectionService(_ fixture: Fixture, prompt: AppleAuthorizationPrompt) -> MetadataEnrichmentService {
        MetadataEnrichmentService(
            dataActor: fixture.actor,
            client: client(fixture, transport: FixtureTransport(image: Data(), failure: URLError(.notConnectedToInternet))),
            musicKit: MusicKitClient(
                lookup: { _ in [] },
                authorize: { await prompt.request() },
                accessCheck: { await prompt.checkAccess() }
            )
        )
    }

    private func appleProbe(_ fixture: Fixture, started: XCTestExpectation? = nil) throws -> AppleServiceProbe {
        let context = ModelContext(fixture.container)
        for state in try context.fetch(FetchDescriptor<MetadataEnrichmentState>()) where state.key.hasPrefix("album:") {
            state.providerIDs["AppleMusicAlbum"] = "30"
        }
        try context.save()
        let result = MetadataEnrichmentResult(
            record: AudioDBRecord(values: ["strAlbum": "Fixture Album", "strArtist": "Fixture Artist", "strLabel": "Apple catalog label"]),
            tracks: [AudioDBRecord(values: ["strTrack": "First song", "strArtist": "Fixture Artist", "intTrackNumber": "1", "intDuration": "1000"])],
            artwork: nil, artworkURL: nil, artworkFailed: false, source: "Apple Music", artworkSource: "Apple Music",
            providerIDs: ["Apple Music": "30", "AppleMusicAlbum": "30"], hasCompleteTrackList: true
        )
        return AppleServiceProbe(result: result, started: started)
    }

    func testRetryAfterSupportsSecondsAndHTTPDates() {
        let now = Date(timeIntervalSince1970: 1_700_000_000)
        XCTAssertEqual(AudioDBClient.retryDelay("3600", now: now), 3600)
        XCTAssertEqual(AudioDBClient.retryDelay("Tue, 14 Nov 2023 23:13:20 GMT", now: now), 3600)
        XCTAssertEqual(AudioDBClient.retryDelay("invalid", now: now), 60)
    }

    private struct Fixture {
        let container: ModelContainer
        let actor: TrackDataActor
        let audioURL: URL
        let checkpointURL: URL
        let trackID: UUID
        let originalArtwork: Data?
    }

    private func makeFixture(existingArtwork: Bool = false) throws -> Fixture {
        let directory = try makeTemporaryTestDirectory(named: "MetadataEnrichment", testCase: self)
        let audioURL = directory.appendingPathComponent("fixture.wav")
        try makeValidPCMTestWAVData(frameCount: 44_100).write(to: audioURL)
        let schema = Schema(versionedSchema: SchemaV4.self)
        let config = ModelConfiguration(schema: schema, isStoredInMemoryOnly: true, cloudKitDatabase: .none)
        let container = try ModelContainer(for: schema, configurations: [config])
        let context = ModelContext(container)
        let artist = Artist(name: "Fixture Artist")
        let album = Album(title: "Fixture Album", albumArtist: artist.name)
        let track = Track(url: audioURL, title: "First song", artist: artist.name, album: album.title, audioFormat: "WAV", duration: 1)
        track.albumArtist = artist.name
        track.genre = "Original genre"
        track.rating = 5
        track.playCount = 12
        track.userTags = ["Personal tag"]
        track.artistRelation = artist
        track.albumRelation = album
        album.artistRelation = artist
        let originalArtwork = existingArtwork ? makeImage() : nil
        track.artwork = originalArtwork
        album.artwork = originalArtwork
        artist.artwork = originalArtwork
        if existingArtwork { artist.biography = "Original biography" }
        context.insert(track)
        // These fixtures exercise already reviewed identities. Unreviewed searches are tested separately.
        let artistIdentity = MetadataEnrichmentState(key: "artist:" + artist.id.uuidString)
        artistIdentity.providerIDs = ["TheAudioDB": "10"]
        let albumIdentity = MetadataEnrichmentState(key: "album:" + album.id.uuidString)
        albumIdentity.providerIDs = ["TheAudioDB": "20"]
        context.insert(artistIdentity)
        context.insert(albumIdentity)
        try context.save()
        return Fixture(
            container: container, actor: TrackDataActor(modelContainer: container), audioURL: audioURL,
            checkpointURL: directory.appendingPathComponent("lookups.json"), trackID: track.id, originalArtwork: originalArtwork
        )
    }

    private func client(_ fixture: Fixture, transport: FixtureTransport) -> AudioDBClient {
        AudioDBClient(interval: .zero, checkpointURL: fixture.checkpointURL, transport: { request, _ in
            try await transport.data(for: request)
        })
    }

    private func makeService(_ fixture: Fixture, transport: FixtureTransport) -> MetadataEnrichmentService {
        MetadataEnrichmentService(dataActor: fixture.actor, client: client(fixture, transport: transport))
    }

    private func makeImage(color: UIColor = .blue) -> Data {
        let renderer = UIGraphicsImageRenderer(size: CGSize(width: 12, height: 12))
        return renderer.image { context in
            color.setFill()
            context.fill(CGRect(x: 0, y: 0, width: 12, height: 12))
        }.pngData() ?? Data()
    }
}

private actor AppleServiceProbe {
    let result: MetadataEnrichmentResult
    let started: XCTestExpectation?
    var count = 0
    private var continuation: CheckedContinuation<Void, Never>?
    init(result: MetadataEnrichmentResult, started: XCTestExpectation?) { self.result = result; self.started = started }
    func lookup() async -> [MetadataEnrichmentResult] {
        count += 1
        if let started {
            await withCheckedContinuation { continuation in
                self.continuation = continuation
                started.fulfill()
            }
        }
        return [result]
    }
    func release() { continuation?.resume(); continuation = nil }
}

private actor AppleAuthorizationPrompt {
    let shown: XCTestExpectation
    var accessChecks = 0
    private var continuation: CheckedContinuation<MusicAuthorization.Status, Never>?
    init(shown: XCTestExpectation) { self.shown = shown }
    func request() async -> MusicAuthorization.Status {
        await withCheckedContinuation { continuation in
            self.continuation = continuation
            shown.fulfill()
        }
    }
    func answer(_ status: MusicAuthorization.Status) { continuation?.resume(returning: status); continuation = nil }
    func checkAccess() { accessChecks += 1 }
}

private actor RequestRecorder {
    private(set) var urls: [String] = []
    func record(_ request: URLRequest) { urls.append(request.url?.absoluteString ?? "") }
}

/// Blocks the first search for one album until released, and records the
/// album name of every search.
private actor AlbumGateTransport {
    let base: FixtureTransport
    let blockedAlbum: String
    let requested: XCTestExpectation
    private(set) var albumSearches: [String] = []
    private var isBlocking = true
    private var continuation: CheckedContinuation<Void, Never>?

    init(base: FixtureTransport, blockedAlbum: String, requested: XCTestExpectation) {
        self.base = base
        self.blockedAlbum = blockedAlbum
        self.requested = requested
    }

    func data(for request: URLRequest) async throws -> Data {
        if let url = request.url, url.lastPathComponent == "searchalbum.php",
           let album = URLComponents(url: url, resolvingAgainstBaseURL: false)?
               .queryItems?.first(where: { $0.name == "a" })?.value {
            albumSearches.append(album)
            if album == blockedAlbum, isBlocking {
                isBlocking = false
                await withCheckedContinuation { continuation in
                    self.continuation = continuation
                    requested.fulfill()
                }
            }
        }
        return try await base.data(for: request)
    }

    func release() {
        continuation?.resume()
        continuation = nil
    }
}

private actor FixtureTransport {
    let image: Data
    var requestCount = 0
    var imageRequestCount = 0
    private var blocked: Bool
    private var failure: URLError?
    private let imageFailure: (any Error)?
    private let trackFailure: (any Error)?
    private let blockedEndpoint: String?
    private let requested: XCTestExpectation?
    private var continuation: CheckedContinuation<Void, Never>?
    private let withoutArtwork: Bool

    init(
        image: Data, blocked: Bool = false, requested: XCTestExpectation? = nil, failure: URLError? = nil,
        imageFailure: (any Error)? = nil, blockedEndpoint: String? = nil, trackFailure: (any Error)? = nil,
        withoutArtwork: Bool = false
    ) {
        self.image = image
        self.withoutArtwork = withoutArtwork
        self.blocked = blocked
        self.requested = requested
        self.failure = failure
        self.imageFailure = imageFailure
        self.trackFailure = trackFailure
        self.blockedEndpoint = blockedEndpoint
    }

    func clearFailure() { failure = nil }
    func releaseResponse() {
        blocked = false
        continuation?.resume()
        continuation = nil
    }

    func data(for request: URLRequest) async throws -> Data {
        requestCount += 1
        if let failure { throw failure }
        if blocked, blockedEndpoint == nil || request.url?.lastPathComponent == blockedEndpoint {
            await withCheckedContinuation { continuation in
                self.continuation = continuation
                requested?.fulfill()
            }
        }
        switch request.url?.lastPathComponent {
        case "release":
            return Data("""
            {"count":1,"releases":[{"id":"10000000-0000-0000-0000-000000000001","title":"Fixture Album",
            "date":"2018-01-01","artist-credit":[{"name":"Fixture Artist","artist":{"id":"20000000-0000-0000-0000-000000000001","name":"Fixture Artist"}}],
            "label-info":[{"label":{"name":"MusicBrainz label"}}],
            "media":[{"position":1,"track-count":1,"tracks":[{"title":"First song","position":1,"length":1000}]}]}]}
            """.utf8)
        case "20000000-0000-0000-0000-000000000001":
            return Data(#"{"id":"20000000-0000-0000-0000-000000000001","name":"Fixture Artist","country":"US"}"#.utf8)
        case "search.php", "artist.php":
            let thumb = withoutArtwork ? "" : #","strArtistThumb":"https://r2.theaudiodb.com/artist.jpg""#
            return Data("""
            {"artists":[{"idArtist":"10","strArtist":"Fixture Artist","strBiography":"Fixture biography",
            "strCountry":"Fixture country","strGenre":"Remote genre"\(thumb)}]}
            """.utf8)
        case "searchalbum.php":
            let thumb = withoutArtwork ? "" : #","strAlbumThumb":"https://r2.theaudiodb.com/album.jpg""#
            return Data("""
            {"album":[{"idAlbum":"20","strArtist":"Fixture Artist","strAlbum":"Fixture Album",
            "intYearReleased":2018,"strGenre":"Remote genre","strLabel":"Fixture label",
            "strDescriptionEN":"Fixture album description"\(thumb)}]}
            """.utf8)
        case "track.php":
            if let trackFailure { throw trackFailure }
            return Data("""
            {"track":[{"strArtist":"Fixture Artist","strTrack":"First song","intTrackNumber":"1",
            "intDuration":"1000","strDescriptionEN":"Fixture song description"},
            {"strArtist":"Fixture Artist","strTrack":"Second song","intTrackNumber":"2",
            "intDuration":"1000","strDescription":"Second description"}]}
            """.utf8)
        case "album.jpg", "artist.jpg":
            imageRequestCount += 1
            if let imageFailure { throw imageFailure }
            return image
        default:
            throw URLError(.unsupportedURL)
        }
    }
}
