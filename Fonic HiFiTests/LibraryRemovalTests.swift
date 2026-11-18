@testable import Fonic_HiFi
import Foundation
import SwiftData
import XCTest

@MainActor
final class LibraryRemovalTests: XCTestCase {
    func testRemovingATrackClearsPlaylistsAnalysisAndManagedFileButKeepsSharedAlbum() async throws {
        let environment = try makeEnvironment()
        let kept = try await environment.importManagedTrack(title: "Kept", testCase: self)
        let removed = try await environment.importManagedTrack(title: "Removed", testCase: self)
        let playlist = try await environment.actor.createPlaylist(name: "Mix", description: nil, isSmart: false)
        _ = try await environment.actor.addTracks(
            trackIDs: [removed.id, kept.id],
            toPlaylist: playlist.id
        )
        let store = LoudnessAnalysisStore(modelContainer: environment.container, mutationPolicy: .normal)
        try await store.save(makeProfile(trackID: removed.id))
        try await store.save(makeProfile(trackID: kept.id))
        let seed = ModelContext(environment.container)
        seed.insert(MetadataEnrichmentState(key: "track:" + removed.id.uuidString))
        seed.insert(MetadataEnrichmentState(key: "track:" + kept.id.uuidString))
        try seed.save()

        let result = try await environment.actor.removeTracksFromLibrary(
            trackIDs: [removed.id],
            documentsDirectory: environment.documentsDirectory
        )

        XCTAssertEqual(result.removedTrackIDs, [removed.id])
        XCTAssertTrue(result.missingTrackIDs.isEmpty)
        XCTAssertEqual(result.updatedPlaylistIDs, [playlist.id])
        XCTAssertTrue(result.removedAlbumIDs.isEmpty, "the album still has a track")
        XCTAssertTrue(result.removedArtistIDs.isEmpty)
        XCTAssertTrue(result.retainedFileTrackIDs.isEmpty)

        let context = ModelContext(environment.container)
        let tracks = try context.fetch(FetchDescriptor<Track>())
        XCTAssertEqual(tracks.map(\.id), [kept.id])
        let storedPlaylist = try XCTUnwrap(context.fetch(FetchDescriptor<Playlist>()).first)
        XCTAssertEqual(storedPlaylist.trackIds, [kept.id])
        XCTAssertEqual(storedPlaylist.tracks.map(\.id), [kept.id])
        let state = try await environment.actor.playlistEditorState(playlistID: playlist.id)
        XCTAssertEqual(state.playlist.tracks.map(\.id), [kept.id])

        let removedProfile = await store.loudnessProfile(forTrack: removed.id)
        let keptProfile = await store.loudnessProfile(forTrack: kept.id)
        XCTAssertNil(removedProfile)
        XCTAssertNotNil(keptProfile)
        XCTAssertEqual(
            try context.fetch(FetchDescriptor<MetadataEnrichmentState>()).map(\.key),
            ["track:" + kept.id.uuidString],
            "the removed track's enrichment state goes with it"
        )

        XCTAssertFalse(FileManager.default.fileExists(atPath: removed.url.path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: kept.url.path))
        XCTAssertEqual(try context.fetchCount(FetchDescriptor<Album>()), 1)
        XCTAssertEqual(try context.fetchCount(FetchDescriptor<Artist>()), 1)
    }

    func testRemovingTheLastTrackDeletesItsAlbumArtistsAndEnrichmentState() async throws {
        let environment = try makeEnvironment()
        let track = try await environment.importManagedTrack(
            title: "Only",
            artist: "Guest Artist",
            albumArtist: "Various Artists",
            testCase: self
        )
        let other = try await environment.importManagedTrack(
            title: "Elsewhere",
            artist: "Guest Artist",
            album: "Other Album",
            testCase: self
        )
        let setup = ModelContext(environment.container)
        let album = try XCTUnwrap(setup.fetch(FetchDescriptor<Album>()).first { $0.title == "Sample Album" })
        let albumArtist = try XCTUnwrap(album.artistRelation)
        XCTAssertEqual(albumArtist.name, "Various Artists")
        let albumID = album.id
        let albumArtistID = albumArtist.id
        setup.insert(MetadataEnrichmentState(key: "album:" + albumID.uuidString))
        setup.insert(MetadataEnrichmentState(key: "artist:" + albumArtistID.uuidString))
        try setup.save()

        let result = try await environment.actor.removeTracksFromLibrary(
            trackIDs: [track.id],
            documentsDirectory: environment.documentsDirectory
        )

        XCTAssertEqual(result.removedAlbumIDs, [albumID])
        XCTAssertEqual(result.removedArtistIDs, [albumArtistID], "the guest artist still has a track")
        let context = ModelContext(environment.container)
        XCTAssertEqual(try context.fetch(FetchDescriptor<Album>()).map(\.title), ["Other Album"])
        XCTAssertEqual(try context.fetch(FetchDescriptor<Artist>()).map(\.name), ["Guest Artist"])
        XCTAssertEqual(try context.fetchCount(FetchDescriptor<MetadataEnrichmentState>()), 0)
        XCTAssertEqual(try context.fetch(FetchDescriptor<Track>()).map(\.id), [other.id])
    }

    func testRemovalLeavesFilesOutsideTheManagedFolderAndReportsMissingIDs() async throws {
        let environment = try makeEnvironment()
        let outsideURL = try makePCMTestAudioFile(testCase: self)
        let identifier = try await environment.actor.createTrack(from: makeMetadata(url: outsideURL, title: "Outside"))
        let trackID = try XCTUnwrap(ModelContext(environment.container).model(for: identifier) as? Track).id
        let missingID = UUID()

        let result = try await environment.actor.removeTracksFromLibrary(
            trackIDs: [missingID, trackID, trackID],
            documentsDirectory: environment.documentsDirectory
        )

        XCTAssertEqual(result.removedTrackIDs, [trackID])
        XCTAssertEqual(result.missingTrackIDs, [missingID])
        XCTAssertTrue(FileManager.default.fileExists(atPath: outsideURL.path), "only managed copies are deleted")
        XCTAssertEqual(try ModelContext(environment.container).fetchCount(FetchDescriptor<Track>()), 0)
    }

    func testRemovalKeepsAFileThatAnotherRecordStillUses() async throws {
        let environment = try makeEnvironment()
        let first = try await environment.importManagedTrack(title: "First", testCase: self)
        let context = ModelContext(environment.container)
        let duplicate = Track(url: first.url, title: "Duplicate", artist: "Sample Artist", album: "Sample Album", audioFormat: "CAF")
        context.insert(duplicate)
        try context.save()

        _ = try await environment.actor.removeTracksFromLibrary(
            trackIDs: [first.id],
            documentsDirectory: environment.documentsDirectory
        )

        XCTAssertTrue(FileManager.default.fileExists(atPath: first.url.path))
        XCTAssertEqual(try ModelContext(environment.container).fetch(FetchDescriptor<Track>()).map(\.id), [duplicate.id])
    }

    func testReadOnlyPolicyRejectsRemovalBeforeChangingAnything() async throws {
        let environment = try makeEnvironment()
        let track = try await environment.importManagedTrack(title: "Protected", testCase: self)
        let readOnly = TrackDataActor(modelContainer: environment.container, mutationPolicy: .readOnly)

        do {
            _ = try await readOnly.removeTracksFromLibrary(
                trackIDs: [track.id],
                documentsDirectory: environment.documentsDirectory
            )
            XCTFail("Read-only actors must reject removal")
        } catch {
            XCTAssertEqual(error as? DataMutationError, .readOnly)
        }

        XCTAssertEqual(try ModelContext(environment.container).fetchCount(FetchDescriptor<Track>()), 1)
        XCTAssertTrue(FileManager.default.fileExists(atPath: track.url.path))
    }

    func testRenameAndDeletePlaylistKeepTracks() async throws {
        let environment = try makeEnvironment()
        let track = try await environment.importManagedTrack(title: "Member", testCase: self)
        let playlist = try await environment.actor.createPlaylist(name: "Typo", description: nil, isSmart: false)
        _ = try await environment.actor.addTracks(trackIDs: [track.id], toPlaylist: playlist.id)

        let renamed = try await environment.actor.renamePlaylist(playlistID: playlist.id, to: "  Road Trip  ")
        XCTAssertEqual(renamed.name, "Road Trip")
        XCTAssertEqual(renamed.tracks.map(\.id), [track.id])
        do {
            _ = try await environment.actor.renamePlaylist(playlistID: playlist.id, to: "   ")
            XCTFail("An empty name must be rejected")
        } catch {
            XCTAssertEqual(error as? PlaylistMutationError, .emptyName)
        }

        try await environment.actor.deletePlaylist(playlistID: playlist.id)

        let context = ModelContext(environment.container)
        XCTAssertEqual(try context.fetchCount(FetchDescriptor<Playlist>()), 0)
        XCTAssertEqual(try context.fetch(FetchDescriptor<Track>()).map(\.id), [track.id])
        do {
            try await environment.actor.deletePlaylist(playlistID: playlist.id)
            XCTFail("Deleting a missing playlist must report it")
        } catch {
            XCTAssertEqual(error as? PlaylistMutationError, .playlistNotFound(playlist.id))
        }
    }

    func testReadOnlyPolicyRejectsPlaylistRenameAndDelete() async throws {
        let environment = try makeEnvironment()
        let playlist = try await environment.actor.createPlaylist(name: "Keep", description: nil, isSmart: false)
        let readOnly = TrackDataActor(modelContainer: environment.container, mutationPolicy: .readOnly)

        do {
            _ = try await readOnly.renamePlaylist(playlistID: playlist.id, to: "Changed")
            XCTFail("Read-only actors must reject renames")
        } catch {
            XCTAssertEqual(error as? DataMutationError, .readOnly)
        }
        do {
            try await readOnly.deletePlaylist(playlistID: playlist.id)
            XCTFail("Read-only actors must reject deletion")
        } catch {
            XCTAssertEqual(error as? DataMutationError, .readOnly)
        }

        let stored = try XCTUnwrap(ModelContext(environment.container).fetch(FetchDescriptor<Playlist>()).first)
        XCTAssertEqual(stored.name, "Keep")
    }

    func testLoudnessSaveSkipsATrackRemovedDuringAnalysis() async throws {
        let environment = try makeEnvironment()
        let track = try await environment.importManagedTrack(title: "Analyzing", testCase: self)
        let store = LoudnessAnalysisStore(modelContainer: environment.container, mutationPolicy: .normal)

        _ = try await environment.actor.removeTracksFromLibrary(
            trackIDs: [track.id],
            documentsDirectory: environment.documentsDirectory
        )
        try await store.save(makeProfile(trackID: track.id))

        let analyzed = try await store.analyzedCount()
        XCTAssertEqual(analyzed, 0, "an analysis that finishes after its track is removed must not be stored")
    }

    // MARK: - Helpers

    @MainActor
    private struct Environment {
        let actor: TrackDataActor
        let container: ModelContainer
        let documentsDirectory: URL

        func importManagedTrack(
            title: String,
            artist: String = "Sample Artist",
            album: String = "Sample Album",
            albumArtist: String? = nil,
            testCase: XCTestCase
        ) async throws -> ImportedTrack {
            let source = try makePCMTestAudioFile(testCase: testCase)
            let managedURL = FileSystemService.managedMediaRoot(for: documentsDirectory)
                .appendingPathComponent("\(UUID().uuidString).caf")
            try FileManager.default.copyItem(at: source, to: managedURL)
            let identifier = try await actor.createTrack(
                from: makeMetadata(url: managedURL, title: title, artist: artist, album: album, albumArtist: albumArtist)
            )
            let track = try XCTUnwrap(ModelContext(container).model(for: identifier) as? Track)
            return ImportedTrack(id: track.id, url: managedURL)
        }
    }

    private func makeEnvironment() throws -> Environment {
        let schema = Schema(versionedSchema: SchemaV5.self)
        let container = try ModelContainer(for: schema, configurations: [ModelConfiguration(isStoredInMemoryOnly: true)])
        let documents = FileManager.default.temporaryDirectory
            .appendingPathComponent("LibraryRemoval-\(UUID().uuidString)", isDirectory: true)
            .appendingPathComponent("Documents", isDirectory: true)
        try FileManager.default.createDirectory(
            at: FileSystemService.managedMediaRoot(for: documents),
            withIntermediateDirectories: true
        )
        addTeardownBlock {
            try? FileManager.default.removeItem(at: documents.deletingLastPathComponent())
        }
        return Environment(actor: TrackDataActor(modelContainer: container), container: container, documentsDirectory: documents)
    }
}

private struct ImportedTrack {
    let id: UUID
    let url: URL
}

private func makeMetadata(
    url: URL,
    title: String,
    artist: String = "Sample Artist",
    album: String = "Sample Album",
    albumArtist: String? = nil
) -> TrackMetadata {
    TrackMetadata(
        url: url,
        title: title,
        artist: artist,
        album: album,
        albumArtist: albumArtist,
        audioFormat: "CAF",
        duration: 0.25,
        sampleRate: 44_100,
        bitDepth: 16,
        channels: 2,
        isLossless: true,
        sourceURL: url
    )
}

private func makeProfile(trackID: UUID) -> TrackLoudnessProfile {
    TrackLoudnessProfile(
        trackID: trackID,
        integratedLoudnessLUFS: -14,
        startRamp: [],
        endRamp: [],
        analysisVersion: TrackLoudnessProfile.currentAnalysisVersion,
        analyzedAt: Date(timeIntervalSince1970: 1_700_000_000),
        sourceFileSize: 1,
        sourceDateModified: Date(timeIntervalSince1970: 1_700_000_000)
    )
}
