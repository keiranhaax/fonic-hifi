@testable import Fonic_HiFi
import SwiftData
import XCTest
import os

final class TrackDataActorTests: XCTestCase {
    func testCreateTrackPersistsMetadata() async throws {
        let environment = try makeEnvironment(testCase: self)
        let fileURL = try makeTemporaryFile(named: "metadatatest.flac", testCase: self)
        let metadata = makeMetadata(url: fileURL)

        _ = try await environment.actor.createTrack(from: metadata)
        guard let resolvedIdentifier = try await environment.actor.trackExists(for: fileURL) else {
            XCTFail("Expected track to exist after creation")
            return
        }

        let stored = try await environment.actor.getTrackMetadata(for: resolvedIdentifier)

        XCTAssertEqual(stored.title, metadata.title)
        XCTAssertEqual(stored.artist, metadata.artist)
        XCTAssertEqual(stored.album, metadata.album)
        XCTAssertEqual(stored.audioFormat, metadata.audioFormat)
        XCTAssertEqual(stored.sampleRate, metadata.sampleRate)
        XCTAssertEqual(stored.bitDepth, metadata.bitDepth)
        XCTAssertEqual(stored.channels, metadata.channels)
        XCTAssertTrue(stored.isLossless)
    }

    func testCreateTrackPersistsNumberTotalsAndReplayGain() async throws {
        let environment = try makeEnvironment(testCase: self)
        let fileURL = try makeTemporaryFile(named: "numbering-replaygain.flac", testCase: self)
        let metadata = makeMetadata(
            url: fileURL,
            trackNumber: 3,
            totalTracks: 12,
            discNumber: 2,
            totalDiscs: 3,
            replayGainTrack: -6.5,
            replayGainAlbum: -4.25
        )

        let identifier = try await environment.actor.createTrack(from: metadata)
        let refetchingActor = TrackDataActor(modelContainer: environment.container)
        let stored = try await refetchingActor.getTrackMetadata(for: identifier)

        XCTAssertEqual(stored.trackNumber, 3)
        XCTAssertEqual(stored.totalTracks, 12)
        XCTAssertEqual(stored.discNumber, 2)
        XCTAssertEqual(stored.totalDiscs, 3)
        XCTAssertEqual(try XCTUnwrap(stored.replayGainTrack), -6.5, accuracy: 0.001)
        XCTAssertEqual(try XCTUnwrap(stored.replayGainAlbum), -4.25, accuracy: 0.001)
    }

    func testGetTracksCountReturnsZeroForEmptyStore() async throws {
        let environment = try makeEnvironment(testCase: self)

        let count = try await environment.actor.getTracksCount()
        XCTAssertEqual(count, 0)
    }

    func testCreateTrackCreatesAlbumAndArtistRelationships() async throws {
        let environment = try makeEnvironment(testCase: self)
        let fileURL = try makeTemporaryFile(named: "relationship-link.flac", testCase: self)

        _ = try await environment.actor.createTrack(from: makeMetadata(url: fileURL))

        let context = ModelContext(environment.container)
        let tracks = try context.fetch(FetchDescriptor<Track>())
        XCTAssertEqual(tracks.count, 1)

        guard let track = tracks.first else {
            XCTFail("Expected one stored track")
            return
        }

        XCTAssertNotNil(track.albumRelation)
        XCTAssertNotNil(track.artistRelation)
        XCTAssertEqual(track.albumRelation?.title, "Sample Album")
        XCTAssertEqual(track.artistRelation?.name, "Sample Artist")
        XCTAssertEqual(track.albumRelation?.artistRelation?.name, "Sample Artist")
    }

    func testSeparateImportsShareArtistAndAlbumAcrossCaseAndDiacriticVariants() async throws {
        let environment = try makeEnvironment(testCase: self)
        let variants: [(artist: String, album: String)] = [
            ("Beyoncé", "Lemonade"),
            ("Beyonce", "LEMONADE"),
            ("AC/DC", "Back in Black"),
            ("Ac/Dc", "back in black"),
            ("Beyoncé Knowles", "Lemonade Live"),
        ]
        for (index, variant) in variants.enumerated() {
            let fileURL = try makeTemporaryFile(named: "variant-\(index).flac", testCase: self)
            let metadata = TrackMetadata(
                url: fileURL,
                title: "Track \(index)",
                artist: variant.artist,
                album: variant.album,
                audioFormat: "FLAC",
                duration: 60,
                sampleRate: 44_100,
                bitDepth: 16,
                channels: 2,
                isLossless: true,
                sourceURL: fileURL
            )
            // Each claim uses fresh lookup caches, as real imports do.
            guard case .created = try await environment.actor.claimImportedTrack(from: metadata) else {
                return XCTFail("Expected a new track for \(variant.artist)")
            }
        }

        let context = ModelContext(environment.container)
        let artists = try context.fetch(FetchDescriptor<Artist>(sortBy: [SortDescriptor(\.name)]))
        XCTAssertEqual(artists.map(\.name), ["AC/DC", "Beyoncé", "Beyoncé Knowles"])
        let albums = try context.fetch(FetchDescriptor<Album>(sortBy: [SortDescriptor(\.title)]))
        XCTAssertEqual(albums.map(\.title), ["Back in Black", "Lemonade", "Lemonade Live"])
        let tracks = try context.fetch(FetchDescriptor<Track>())
        XCTAssertEqual(
            Set(tracks.filter { $0.album.lowercased() == "lemonade" }.compactMap { $0.albumRelation?.id }).count,
            1,
            "the variant spelling joins the existing album"
        )
        XCTAssertEqual(
            tracks.first { $0.artist == "Beyonce" }?.artist,
            "Beyonce",
            "each track keeps its own tag text"
        )
    }

    func testAlbumArtistRepairCandidatesIncludeWhitespaceAndEmptyValues() async throws {
        let environment = try makeEnvironment(testCase: self)
        let nilURL = try makeTemporaryFile(named: "nil-album-artist.flac", testCase: self)
        let whitespaceURL = try makeTemporaryFile(named: "whitespace-album-artist.flac", testCase: self)
        let emptyURL = try makeTemporaryFile(named: "empty-album-artist.flac", testCase: self)
        let populatedURL = try makeTemporaryFile(named: "populated-album-artist.flac", testCase: self)

        let context = ModelContext(environment.container)
        let nilTrack = Track(url: nilURL, title: "Nil", artist: "Artist", album: "Album", audioFormat: "FLAC")
        let whitespaceTrack = Track(
            url: whitespaceURL,
            title: "Whitespace",
            artist: "Artist",
            album: "Album",
            audioFormat: "FLAC"
        )
        whitespaceTrack.albumArtist = " \t\n "
        let emptyTrack = Track(url: emptyURL, title: "Empty", artist: "Artist", album: "Album", audioFormat: "FLAC")
        emptyTrack.albumArtist = ""
        let populatedTrack = Track(
            url: populatedURL,
            title: "Populated",
            artist: "Artist",
            album: "Album",
            audioFormat: "FLAC"
        )
        populatedTrack.albumArtist = "Various Artists"
        [nilTrack, whitespaceTrack, emptyTrack, populatedTrack].forEach(context.insert)
        try context.save()

        let candidateIDs = try await environment.actor.albumArtistRepairCandidateIDs()
        let candidates = try await environment.actor.albumArtistRepairCandidates(for: candidateIDs)

        XCTAssertEqual(Set(candidates.map(\.trackID)), Set([nilTrack.id, whitespaceTrack.id, emptyTrack.id]))
        XCTAssertFalse(candidates.contains { $0.trackID == populatedTrack.id })
    }

    func testRepairAlbumArtistRelinksCompilationWithoutChangingTrackIdentityOrUserState() async throws {
        let environment = try makeEnvironment(testCase: self)
        let fileURL = try makeTemporaryFile(named: "compilation-repair.flac", testCase: self)
        let identifier = try await environment.actor.createTrack(
            from: TrackMetadata(
                url: fileURL,
                title: "Compilation Track",
                artist: "Guest Artist",
                album: "Compilation Album",
                audioFormat: "FLAC",
                duration: 120,
                sampleRate: 96_000,
                bitDepth: 24,
                bitrate: 2_000_000,
                channels: 2,
                isLossless: true,
                sourceURL: fileURL
            )
        )
        let setupContext = ModelContext(environment.container)
        let track = try XCTUnwrap(setupContext.fetch(FetchDescriptor<Track>()).first)
        let oldTrackID = track.id
        track.isFavorite = true
        track.playCount = 7
        let playlist = Playlist(name: "Keep Me")
        playlist.trackIds = [track.id]
        playlist.tracks = [track]
        setupContext.insert(playlist)
        try setupContext.save()

        let result = try await environment.actor.repairAlbumArtists(
            [
                AlbumArtistRepairUpdate(
                    trackID: oldTrackID,
                    albumArtist: "Various Artists",
                    album: "Compilation Album",
                    artist: "Guest Artist"
                ),
            ]
        )

        XCTAssertEqual(result.updatedTracks, 1)
        let verificationContext = ModelContext(environment.container)
        let repaired = try XCTUnwrap(verificationContext.fetch(FetchDescriptor<Track>()).first)
        XCTAssertEqual(repaired.id, oldTrackID)
        XCTAssertEqual(repaired.albumArtist, "Various Artists")
        XCTAssertEqual(repaired.albumRelation?.albumArtist, "Various Artists")
        XCTAssertEqual(repaired.albumRelation?.artistRelation?.name, "Various Artists")
        XCTAssertTrue(repaired.isFavorite)
        XCTAssertEqual(repaired.playCount, 7)
        XCTAssertEqual(repaired.playlists.first?.trackIds, [oldTrackID])
    }

    func testRepairUsesStableIDForDuplicateCompilationRows() async throws {
        let environment = try makeEnvironment(testCase: self)
        let fileURL = try makeTemporaryFile(named: "duplicate-compilation-repair.flac", testCase: self)
        _ = try await environment.actor.createTrack(
            from: TrackMetadata(
                url: fileURL,
                title: "Duplicate Compilation Track",
                artist: "Guest Artist",
                album: "Compilation Album",
                albumArtist: "Guest Artist",
                audioFormat: "FLAC",
                duration: 120,
                sampleRate: 96_000,
                bitDepth: 24,
                channels: 2,
                isLossless: true,
                sourceURL: fileURL
            )
        )

        let context = ModelContext(environment.container)
        let firstArtist = Artist(name: "Various Artists")
        let secondArtist = Artist(name: "Various Artists")
        let firstAlbum = Album(title: "Compilation Album", albumArtist: "Various Artists")
        let secondAlbum = Album(title: "Compilation Album", albumArtist: "Various Artists")
        [firstArtist, secondArtist].forEach(context.insert)
        [firstAlbum, secondAlbum].forEach(context.insert)
        try context.save()

        let expectedArtistID = [firstArtist.id, secondArtist.id]
            .min { $0.uuidString < $1.uuidString }
        let expectedAlbumID = [firstAlbum.id, secondAlbum.id]
            .min { $0.uuidString < $1.uuidString }
        let trackID = try XCTUnwrap(context.fetch(FetchDescriptor<Track>()).first?.id)
        // Create the repair actor after the duplicate rows have been saved so its
        // model context observes both candidates before applying the stable-ID tie.
        let repairActor = TrackDataActor(modelContainer: environment.container)
        _ = try await repairActor.repairAlbumArtists(
            [
                AlbumArtistRepairUpdate(
                    trackID: trackID,
                    albumArtist: "Various Artists",
                    album: "Compilation Album",
                    artist: "Guest Artist"
                ),
            ]
        )

        let verificationContext = ModelContext(environment.container)
        let repaired = try XCTUnwrap(verificationContext.fetch(FetchDescriptor<Track>()).first)
        XCTAssertEqual(repaired.albumRelation?.id, expectedAlbumID)
        XCTAssertEqual(repaired.albumRelation?.artistRelation?.id, expectedArtistID)
    }

    func testFailedClaimSaveIsRolledBackInsteadOfLeftPending() async throws {
        let container = try makeSaveRejectingContainer(testCase: self)
        let actor = TrackDataActor(modelContainer: container)
        let fileURL = try makeTemporaryFile(named: "claim-save-failure.flac", testCase: self)
        let metadata = makeMetadata(url: fileURL)

        do {
            let result = try await actor.claimImportedTrack(from: metadata)
            XCTFail("The claim must fail when the store rejects the save, got \(result)")
        } catch {
            XCTAssertNotNil(error as? TrackDataError)
        }

        // Left pending, the insert would show up in fetches, be reported as a
        // duplicate on the next claim, and be committed by the next successful
        // save. (fetchCount on a context whose save failed can report a stale
        // count even after rollback, so check with a fetch.)
        let visibleTracks = try await actor.getRecommendationCandidates(limit: 10)
        XCTAssertTrue(visibleTracks.isEmpty)
        do {
            let retry = try await actor.claimImportedTrack(from: metadata)
            XCTFail("A retried claim must not see the failed insert, got \(retry)")
        } catch {
            XCTAssertNotNil(error as? TrackDataError)
        }
    }

    func testClaimRepairsAMissingTrackOnlyFromTheSameRecording() async throws {
        let environment = try makeEnvironment(testCase: self)
        let sourceURL = try makeTemporaryFile(named: "source.flac", testCase: self)
        let directory = sourceURL.deletingLastPathComponent()
        // Neither managed file exists: the track's own is missing, and the new copy is only a path.
        // The copy has another extension, so the repair has to update it.
        let lostURL = directory.appendingPathComponent("lost.mp3")
        let copyURL = directory.appendingPathComponent("Copy.FLAC")
        _ = try await environment.actor.createTrack(from: makeMetadata(url: lostURL, sourceURL: sourceURL))
        let context = ModelContext(environment.container)
        let original = try XCTUnwrap(context.fetch(FetchDescriptor<Track>()).first)
        let trackID = original.id
        XCTAssertEqual(original.fileExtension, "mp3")
        original.unavailableCheckCount = 3
        original.unavailableSince = Date(timeIntervalSinceNow: -3_600)
        original.availabilityLastCheckedAt = .now
        try context.save()

        let differentRecordings = [
            makeMetadata(url: copyURL, duration: 300, sourceURL: sourceURL),
            makeMetadata(url: copyURL, title: "Another Song", sourceURL: sourceURL),
        ]
        for imported in differentRecordings {
            guard case let .duplicate(existingURL) = try await environment.actor.claimImportedTrack(from: imported) else {
                XCTFail("A different recording at a known source must stay a skipped duplicate")
                return
            }
            XCTAssertEqual(existingURL, lostURL)
        }
        let untouched = try XCTUnwrap(ModelContext(environment.container).fetch(FetchDescriptor<Track>()).first)
        XCTAssertEqual(untouched.url, lostURL)
        XCTAssertEqual(untouched.unavailableCheckCount, 3)

        // Within a second, and the same title once trimmed and case-folded.
        let sameRecording = makeMetadata(url: copyURL, title: "  sample title ", duration: 240.5, sourceURL: sourceURL)
        guard case .repaired = try await environment.actor.claimImportedTrack(from: sameRecording) else {
            XCTFail("The same recording must repair the missing track")
            return
        }
        let tracks = try ModelContext(environment.container).fetch(FetchDescriptor<Track>())
        XCTAssertEqual(tracks.count, 1)
        let repaired = try XCTUnwrap(tracks.first)
        XCTAssertEqual(repaired.id, trackID)
        XCTAssertEqual(repaired.url, copyURL)
        XCTAssertEqual(repaired.fileName, "Copy")
        XCTAssertEqual(repaired.fileExtension, "flac")
        XCTAssertEqual(repaired.unavailableCheckCount, 0)
        XCTAssertNil(repaired.unavailableSince)
        XCTAssertNil(repaired.availabilityLastCheckedAt)
    }

    func testFailedFavoriteAndPlayCountSavesAreRolledBack() async throws {
        let trackID = UUID()
        let container = try makeSaveRejectingContainer(testCase: self) { context in
            let track = Track(id: trackID, url: URL(filePath: "/tmp/rollback.flac"), title: "Rollback", audioFormat: "FLAC")
            context.insert(track)
        }
        let actor = TrackDataActor(modelContainer: container)

        do {
            _ = try await actor.toggleFavorite(trackUUID: trackID)
            XCTFail("Toggling must fail when the store rejects the save")
        } catch {
            XCTAssertNotNil(error as? TrackDataError)
        }
        do {
            try await actor.incrementPlayCount(for: trackID)
            XCTFail("Counting a play must fail when the store rejects the save")
        } catch {
            XCTAssertNotNil(error as? TrackDataError)
        }

        let candidates = try await actor.getRecommendationCandidates(limit: 10)
        let stored = try XCTUnwrap(candidates.first { $0.trackID == trackID })
        XCTAssertFalse(stored.isFavorite, "the unsaved toggle must not survive in the actor context")
        XCTAssertEqual(stored.playCount, 0)
    }

    func testFailedListeningSessionSaveIsRolledBack() async throws {
        let container = try makeSaveRejectingContainer(testCase: self)
        let actor = TrackDataActor(modelContainer: container)

        do {
            try await actor.recordListeningSession(
                trackId: UUID(),
                startedAt: Date(),
                durationListened: 30,
                trackDuration: 120,
                completionPercentage: 0.25,
                wasSkipped: false,
                wasCompleted: false
            )
            XCTFail("Recording must fail when the store rejects the save")
        } catch {
            XCTAssertNotNil(error as? TrackDataError)
        }

        let sessions = try await actor.getListeningSessions(limit: 10)
        XCTAssertTrue(sessions.isEmpty)
    }

    func testTrackExistsMatchesSourceURLAndBookmark() async throws {
        let environment = try makeEnvironment(testCase: self)
        let fileURL = try makeTemporaryFile(named: "duplicate-check.flac", testCase: self)
        let bookmark = try fileURL.bookmarkData(options: .minimalBookmark, includingResourceValuesForKeys: nil, relativeTo: nil)
        let metadata = makeMetadata(url: fileURL).withSourceInfo(
            sourceURL: fileURL,
            sourceBookmark: bookmark
        )

        let identifier = try await environment.actor.createTrack(from: metadata)

        let matchByURL = try await environment.actor.trackExists(for: fileURL)
        XCTAssertEqual(matchByURL, identifier)

        let matchByBookmark = try await environment.actor.trackExists(for: fileURL, bookmark: bookmark)
        XCTAssertEqual(matchByBookmark, identifier)
    }

    func testDeleteTrackRemovesEntry() async throws {
        let environment = try makeEnvironment(testCase: self)
        let fileURL = try makeTemporaryFile(named: "delete-track.flac", testCase: self)
        let metadata = makeMetadata(url: fileURL)

        _ = try await environment.actor.createTrack(from: metadata)
        guard let resolvedIdentifier = try await environment.actor.trackExists(for: fileURL) else {
            XCTFail("Expected track to exist before deletion")
            return
        }

        try await environment.actor.deleteTrack(resolvedIdentifier)

        let exists = try await environment.actor.trackExists(for: fileURL)
        XCTAssertNil(exists)
    }

    func testCleanupMissingFilesQuarantinesTransientMissAndRecovers() async throws {
        let environment = try makeEnvironment(testCase: self)
        let fileURL = try makeTemporaryFile(named: "transient-miss.flac", testCase: self)
        let firstCheck = Date(timeIntervalSince1970: 1_700_000_000)

        _ = try await environment.actor.createTrack(from: makeMetadata(url: fileURL))

        let removedAfterMiss = try await environment.actor.cleanupMissingFiles(
            checker: TrackFileAvailabilityChecker { _ in false },
            now: firstCheck
        )
        XCTAssertEqual(removedAfterMiss, 0)

        var context = ModelContext(environment.container)
        var stored = try XCTUnwrap(context.fetch(FetchDescriptor<Track>()).first)
        XCTAssertEqual(stored.unavailableCheckCount, 1)
        XCTAssertEqual(stored.unavailableSince, firstCheck)
        XCTAssertEqual(stored.availabilityLastCheckedAt, firstCheck)
        XCTAssertFalse(stored.fileAvailability.isAvailable)

        let removedAfterRecovery = try await environment.actor.cleanupMissingFiles(
            checker: TrackFileAvailabilityChecker { _ in true },
            now: firstCheck.addingTimeInterval(24 * 60 * 60)
        )
        XCTAssertEqual(removedAfterRecovery, 0)

        context = ModelContext(environment.container)
        stored = try XCTUnwrap(context.fetch(FetchDescriptor<Track>()).first)
        XCTAssertEqual(stored.unavailableCheckCount, 0)
        XCTAssertNil(stored.unavailableSince)
        XCTAssertNil(stored.availabilityLastCheckedAt)
        XCTAssertTrue(stored.fileAvailability.isAvailable)
    }

    func testCleanupMissingFilesRequiresCountAndDurationThreshold() async throws {
        let environment = try makeEnvironment(testCase: self)
        let fileURL = try makeTemporaryFile(named: "threshold.flac", testCase: self)
        let firstCheck = Date(timeIntervalSince1970: 1_700_000_000)
        let unavailable = TrackFileAvailabilityChecker { _ in false }
        let policy = MissingFileQuarantinePolicy(
            requiredConsecutiveMisses: 3,
            minimumUnavailableDuration: 7 * 24 * 60 * 60
        )

        _ = try await environment.actor.createTrack(from: makeMetadata(url: fileURL))

        let firstRemovalCount = try await environment.actor.cleanupMissingFiles(
            checker: unavailable,
            policy: policy,
            now: firstCheck
        )
        XCTAssertEqual(firstRemovalCount, 0)

        let secondRemovalCount = try await environment.actor.cleanupMissingFiles(
            checker: unavailable,
            policy: policy,
            now: firstCheck.addingTimeInterval(24 * 60 * 60)
        )
        XCTAssertEqual(secondRemovalCount, 0)

        let recentThirdRemovalCount = try await environment.actor.cleanupMissingFiles(
            checker: unavailable,
            policy: policy,
            now: firstCheck.addingTimeInterval(6 * 24 * 60 * 60)
        )
        XCTAssertEqual(
            recentThirdRemovalCount,
            0,
            "The miss count alone must not remove a recently unavailable record"
        )

        let expiredRemovalCount = try await environment.actor.cleanupMissingFiles(
            checker: unavailable,
            policy: policy,
            now: firstCheck.addingTimeInterval(8 * 24 * 60 * 60)
        )
        XCTAssertEqual(expiredRemovalCount, 1)

        let context = ModelContext(environment.container)
        XCTAssertTrue(try context.fetch(FetchDescriptor<Track>()).isEmpty)
    }

    func testCleanupMissingFilesRemovesRelationshipReferencesAfterThreshold() async throws {
        let environment = try makeEnvironment(testCase: self)
        let fileURL = try makeTemporaryFile(named: "relationship-cleanup.flac", testCase: self)
        _ = try await environment.actor.createTrack(from: makeMetadata(url: fileURL))

        let setupContext = ModelContext(environment.container)
        let track = try XCTUnwrap(setupContext.fetch(FetchDescriptor<Track>()).first)
        let playlist = Playlist(name: "Cleanup Fixture")
        playlist.trackIds = [track.id]
        playlist.tracks = [track]
        setupContext.insert(playlist)
        setupContext.insert(MetadataEnrichmentState(key: "track:" + track.id.uuidString))
        try setupContext.save()

        let removed = try await environment.actor.cleanupMissingFiles(
            checker: TrackFileAvailabilityChecker { _ in false },
            policy: MissingFileQuarantinePolicy(
                requiredConsecutiveMisses: 1,
                minimumUnavailableDuration: 0
            ),
            now: Date(timeIntervalSince1970: 1_700_000_000)
        )
        XCTAssertEqual(removed, 1)

        let verificationContext = ModelContext(environment.container)
        XCTAssertTrue(try verificationContext.fetch(FetchDescriptor<Track>()).isEmpty)

        let storedPlaylist = try XCTUnwrap(
            verificationContext.fetch(FetchDescriptor<Playlist>()).first
        )
        XCTAssertTrue(storedPlaylist.tracks.isEmpty)
        XCTAssertTrue(storedPlaylist.trackIds.isEmpty)

        // The album and artist lost their only track, so they go in the same
        // transaction instead of lingering as "0 tracks" rows.
        XCTAssertTrue(try verificationContext.fetch(FetchDescriptor<Album>()).isEmpty)
        XCTAssertTrue(try verificationContext.fetch(FetchDescriptor<Artist>()).isEmpty)
        XCTAssertTrue(
            try verificationContext.fetch(FetchDescriptor<MetadataEnrichmentState>()).isEmpty,
            "the expired track's enrichment state goes with it"
        )
    }

    func testMissingFileCheckCountsOnlyAvailabilityChangesAndRemovals() async throws {
        let environment = try makeEnvironment(testCase: self)
        let fileURL = try makeTemporaryFile(named: "still-missing.flac", testCase: self)
        _ = try await environment.actor.createTrack(from: makeMetadata(url: fileURL))
        let unavailable = TrackFileAvailabilityChecker { _ in false }
        let policy = MissingFileQuarantinePolicy(requiredConsecutiveMisses: 3, minimumUnavailableDuration: 0)
        let start = Date(timeIntervalSince1970: 1_700_000_000)

        let firstMiss = try await environment.actor.checkMissingFiles(checker: unavailable, policy: policy, now: start)
        let secondMiss = try await environment.actor.checkMissingFiles(
            checker: unavailable, policy: policy, now: start.addingTimeInterval(60)
        )
        let expiry = try await environment.actor.checkMissingFiles(
            checker: unavailable, policy: policy, now: start.addingTimeInterval(120)
        )

        XCTAssertEqual(firstMiss, MissingFileCheckSummary(removedCount: 0, changedCount: 1), "available to unavailable")
        XCTAssertEqual(
            secondMiss,
            MissingFileCheckSummary(removedCount: 0, changedCount: 0),
            "another miss of a quarantined file must not refresh every list"
        )
        XCTAssertEqual(expiry, MissingFileCheckSummary(removedCount: 1, changedCount: 1))
    }

    func testCleanupMissingFilesKeepsAlbumAndArtistThatStillHaveTracks() async throws {
        let environment = try makeEnvironment(testCase: self)
        let missingURL = try makeTemporaryFile(named: "expired.flac", testCase: self)
        let presentURL = try makeTemporaryFile(named: "present.flac", testCase: self)
        _ = try await environment.actor.createTrack(from: makeMetadata(url: missingURL, title: "Expired"))
        _ = try await environment.actor.createTrack(from: makeMetadata(url: presentURL, title: "Present"))

        let removed = try await environment.actor.cleanupMissingFiles(
            checker: TrackFileAvailabilityChecker { $0 == presentURL },
            policy: MissingFileQuarantinePolicy(requiredConsecutiveMisses: 1, minimumUnavailableDuration: 0),
            now: Date(timeIntervalSince1970: 1_700_000_000)
        )

        XCTAssertEqual(removed, 1)
        let context = ModelContext(environment.container)
        XCTAssertEqual(try context.fetch(FetchDescriptor<Track>()).map(\.title), ["Present"])
        XCTAssertEqual(try context.fetchCount(FetchDescriptor<Album>()), 1)
        XCTAssertEqual(try context.fetchCount(FetchDescriptor<Artist>()), 1)
    }

    func testRepairAlbumArtistDeletesThePerArtistAlbumItLeavesEmpty() async throws {
        let environment = try makeEnvironment(testCase: self)
        let fileURL = try makeTemporaryFile(named: "repair-vacates.flac", testCase: self)
        _ = try await environment.actor.createTrack(
            from: TrackMetadata(
                url: fileURL,
                title: "Compilation Track",
                artist: "Guest Artist",
                album: "Compilation Album",
                audioFormat: "FLAC",
                duration: 120,
                sampleRate: 44_100,
                bitDepth: 16,
                channels: 2,
                isLossless: true,
                sourceURL: fileURL
            )
        )
        let setup = ModelContext(environment.container)
        let oldAlbum = try XCTUnwrap(setup.fetch(FetchDescriptor<Album>()).first)
        XCTAssertEqual(oldAlbum.albumArtist, "Guest Artist")
        let oldAlbumID = oldAlbum.id
        let trackID = try XCTUnwrap(setup.fetch(FetchDescriptor<Track>()).first?.id)

        _ = try await environment.actor.repairAlbumArtists([
            AlbumArtistRepairUpdate(
                trackID: trackID,
                albumArtist: "Various Artists",
                album: "Compilation Album",
                artist: "Guest Artist"
            ),
        ])

        let context = ModelContext(environment.container)
        let albums = try context.fetch(FetchDescriptor<Album>())
        XCTAssertEqual(albums.map(\.albumArtist), ["Various Artists"])
        XCTAssertFalse(albums.contains { $0.id == oldAlbumID })
        XCTAssertEqual(
            Set(try context.fetch(FetchDescriptor<Artist>()).map(\.name)),
            ["Guest Artist", "Various Artists"],
            "the guest artist keeps the track; the album artist owns the album"
        )
    }

    func testSweepChecksEachBatchWithBulkQueries() async throws {
        let environment = try makeEnvironment(testCase: self)
        let context = ModelContext(environment.container)
        let albums = (0 ..< 5).map { Album(title: "Empty \($0)", albumArtist: "Nobody") }
        albums.forEach(context.insert)
        try context.save()
        // An unlinked track names one album in the second batch by title; the
        // batch query must keep that album and delete the others.
        let named = albums[3]
        context.insert(Track(url: URL(filePath: "/tmp/late.flac"), title: "Late", artist: "Nobody", album: named.title, audioFormat: "FLAC"))
        try context.save()

        let pruned = try await environment.actor.sweepEmptyAlbumsAndArtists(batchSize: 2)

        XCTAssertEqual(Set(pruned.albumIDs), Set(albums.map(\.id)).subtracting([named.id]))
        XCTAssertEqual(try ModelContext(environment.container).fetch(FetchDescriptor<Album>()).map(\.id), [named.id])
    }

    func testPruneKeepsAnArtistThatRemainingTracksNameAsAlbumArtist() async throws {
        let environment = try makeEnvironment(testCase: self)
        let context = ModelContext(environment.container)
        let unlinkedAlbumArtist = Artist(name: "Legacy Various Artists")
        let track = Track(url: URL(filePath: "/tmp/legacy-compilation.flac"), title: "Guest Song", artist: "Guest", album: "Mix", audioFormat: "FLAC")
        track.albumArtist = unlinkedAlbumArtist.name
        context.insert(unlinkedAlbumArtist)
        context.insert(track)
        try context.save()

        let pruned = try await environment.actor.sweepEmptyAlbumsAndArtists()

        XCTAssertTrue(pruned.artistIDs.isEmpty, "a track still names this artist as its album artist")
        XCTAssertEqual(try ModelContext(environment.container).fetchCount(FetchDescriptor<Artist>()), 1)
    }

    func testRepairKeepsAnAlbumThatStillHasATrackWhileOthersMoveOut() async throws {
        let environment = try makeEnvironment(testCase: self)
        var trackIDs: [UUID] = []
        for index in 0 ..< 5 {
            let fileURL = try makeTemporaryFile(named: "mixed-\(index).flac", testCase: self)
            let identifier = try await environment.actor.createTrack(
                from: TrackMetadata(
                    url: fileURL, title: "Song \(index)", artist: "Guest Artist", album: "Mixed",
                    audioFormat: "FLAC", duration: 60, sampleRate: 44_100, bitDepth: 16, channels: 2,
                    isLossless: true, sourceURL: fileURL
                )
            )
            trackIDs.append(try XCTUnwrap(ModelContext(environment.container).model(for: identifier) as? Track).id)
        }
        let oldAlbumID = try XCTUnwrap(ModelContext(environment.container).fetch(FetchDescriptor<Album>()).first?.id)

        // Four tracks move to the compilation album in one unsaved batch; the
        // prune must still see the fifth track in the old album.
        _ = try await environment.actor.repairAlbumArtists(
            trackIDs.dropLast().map {
                AlbumArtistRepairUpdate(trackID: $0, albumArtist: "Various Artists", album: "Mixed", artist: "Guest Artist")
            }
        )

        let context = ModelContext(environment.container)
        let oldAlbum = try XCTUnwrap(context.fetch(FetchDescriptor<Album>()).first { $0.id == oldAlbumID })
        XCTAssertEqual(oldAlbum.tracks.map(\.id), [trackIDs[4]])
        XCTAssertEqual(try context.fetchCount(FetchDescriptor<Album>()), 2)
    }

    func testSweepRemovesOnlyAlbumsAndArtistsWithoutTracks() async throws {
        let environment = try makeEnvironment(testCase: self)
        let fileURL = try makeTemporaryFile(named: "sweep-kept.flac", testCase: self)
        _ = try await environment.actor.createTrack(from: makeMetadata(url: fileURL, title: "Kept"))
        let context = ModelContext(environment.container)
        let emptyArtist = Artist(name: "Gone Artist")
        let emptyAlbum = Album(title: "Gone Album", albumArtist: "Gone Artist")
        emptyAlbum.artistRelation = emptyArtist
        let unlinkedAlbum = Album(title: "Legacy Album", albumArtist: "Legacy Artist")
        let legacyTrack = Track(url: URL(filePath: "/tmp/legacy-unlinked.flac"), title: "Legacy", artist: "Legacy Artist", album: "Legacy Album", audioFormat: "FLAC")
        [emptyArtist].forEach(context.insert)
        [emptyAlbum, unlinkedAlbum].forEach(context.insert)
        context.insert(legacyTrack)
        context.insert(MetadataEnrichmentState(key: "album:" + emptyAlbum.id.uuidString))
        try context.save()

        let pruned = try await environment.actor.sweepEmptyAlbumsAndArtists(batchSize: 1)

        XCTAssertEqual(pruned.albumIDs, [emptyAlbum.id])
        XCTAssertEqual(pruned.artistIDs, [emptyArtist.id])
        let verification = ModelContext(environment.container)
        XCTAssertEqual(
            Set(try verification.fetch(FetchDescriptor<Album>()).map(\.title)),
            ["Sample Album", "Legacy Album"],
            "an album still named by an unlinked track is kept"
        )
        XCTAssertEqual(try verification.fetch(FetchDescriptor<Artist>()).map(\.name), ["Sample Artist"])
        XCTAssertEqual(try verification.fetchCount(FetchDescriptor<MetadataEnrichmentState>()), 0)
        XCTAssertEqual(try verification.fetchCount(FetchDescriptor<Track>()), 2)

        let secondPass = try await environment.actor.sweepEmptyAlbumsAndArtists()
        XCTAssertTrue(secondPass.isEmpty)
    }

    @MainActor
    func testCleanupMissingFilesRepairsRebasedManagedURLWithoutRemovingTrack() async throws {
        let environment = try makeEnvironment(testCase: self)
        let oldDocumentsDirectory = FileManager.default.temporaryDirectory
            .appendingPathComponent("OldContainer-\(UUID().uuidString)", isDirectory: true)
            .appendingPathComponent("Documents", isDirectory: true)
        let currentDocumentsDirectory = FileManager.default.temporaryDirectory
            .appendingPathComponent("CurrentContainer-\(UUID().uuidString)", isDirectory: true)
            .appendingPathComponent("Documents", isDirectory: true)
        let oldMusicDirectory = oldDocumentsDirectory.appendingPathComponent("Music", isDirectory: true)
        let currentMusicDirectory = currentDocumentsDirectory.appendingPathComponent("Music", isDirectory: true)
        try FileManager.default.createDirectory(at: oldMusicDirectory, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: currentMusicDirectory, withIntermediateDirectories: true)
        let sourceAudioURL = try makePCMTestAudioFile(fileExtension: "wav", testCase: self)
        let oldURL = oldMusicDirectory.appendingPathComponent("rebased.wav")
        let currentURL = currentMusicDirectory.appendingPathComponent(oldURL.lastPathComponent)
        try FileManager.default.copyItem(at: sourceAudioURL, to: currentURL)
        addTeardownBlock {
            try? FileManager.default.removeItem(at: oldDocumentsDirectory.deletingLastPathComponent())
            try? FileManager.default.removeItem(at: currentDocumentsDirectory.deletingLastPathComponent())
        }

        let identifier = try await environment.actor.createTrack(from: makeMetadata(url: oldURL))
        let context = ModelContext(environment.container)
        let track = try XCTUnwrap(context.fetch(FetchDescriptor<Track>()).first)
        let playlist = Playlist(name: "Preserved Playlist")
        playlist.trackIds = [track.id]
        playlist.tracks = [track]
        track.isFavorite = true
        track.playCount = 4
        context.insert(playlist)
        try context.save()

        let removed = try await environment.actor.cleanupMissingFiles(
            policy: MissingFileQuarantinePolicy(
                requiredConsecutiveMisses: 1,
                minimumUnavailableDuration: 0
            ),
            now: Date(timeIntervalSince1970: 1_700_000_000),
            documentsDirectory: currentDocumentsDirectory
        )

        XCTAssertEqual(removed, 0)
        let verificationContext = ModelContext(environment.container)
        let stored = try XCTUnwrap(verificationContext.fetch(FetchDescriptor<Track>()).first)
        XCTAssertEqual(stored.id, track.id)
        XCTAssertEqual(stored.persistentModelID, identifier)
        XCTAssertEqual(stored.url.standardizedFileURL, currentURL.standardizedFileURL)
        XCTAssertEqual(stored.unavailableCheckCount, 0)
        XCTAssertNil(stored.unavailableSince)
        XCTAssertNil(stored.availabilityLastCheckedAt)
        XCTAssertTrue(stored.isFavorite)
        XCTAssertEqual(stored.playCount, 4)
        XCTAssertEqual(stored.playlists.first?.trackIds, [stored.id])
        let actorMetadata = try await environment.actor.getTrackMetadata(for: identifier)
        XCTAssertEqual(actorMetadata.url.standardizedFileURL, currentURL.standardizedFileURL)
        XCTAssertTrue(FileManager.default.fileExists(atPath: currentURL.path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: oldURL.path))
    }

    func testMissingFileBatchesRemoveEveryExpiredRecordWithoutSkipping() async throws {
        let environment = try makeEnvironment(testCase: self)
        let context = ModelContext(environment.container)
        let playlist = Playlist(name: "Batch cleanup")
        context.insert(playlist)
        for index in 0 ..< 205 {
            let track = Track(url: URL(fileURLWithPath: "/missing/batch-\(index).wav"),
                              title: "Track \(index)", artist: "Artist", album: "Album", audioFormat: "WAV")
            context.insert(track)
            playlist.trackIds.append(track.id)
            playlist.tracks.append(track)
        }
        try context.save()

        let removed = try await environment.actor.cleanupMissingFiles(
            checker: TrackFileAvailabilityChecker { _ in false },
            policy: MissingFileQuarantinePolicy(requiredConsecutiveMisses: 1, minimumUnavailableDuration: 0)
        )
        XCTAssertEqual(removed, 205)
        let verification = ModelContext(environment.container)
        XCTAssertEqual(try verification.fetchCount(FetchDescriptor<Track>()), 0)
        let storedPlaylist = try XCTUnwrap(verification.fetch(FetchDescriptor<Playlist>()).first)
        XCTAssertTrue(storedPlaylist.trackIds.isEmpty)
        XCTAssertTrue(storedPlaylist.tracks.isEmpty)
    }

    func testMissingFileCancellationPreservesCompletedBatchesAndDoesNotPartiallySaveNext() async throws {
        let environment = try makeEnvironment(testCase: self)
        let context = ModelContext(environment.container)
        for index in 0 ..< 205 {
            context.insert(Track(url: URL(fileURLWithPath: "/missing/cancel-\(index).wav"),
                                 title: "Track \(index)", artist: "Artist", album: "Album", audioFormat: "WAV"))
        }
        try context.save()
        let checks = OSAllocatedUnfairLock(initialState: 0)
        let checker = TrackFileAvailabilityChecker { _ in
            let count = checks.withLock { $0 += 1; return $0 }
            if count == 110 { withUnsafeCurrentTask { $0?.cancel() } }
            return false
        }
        let task = Task { try await environment.actor.cleanupMissingFiles(checker: checker) }
        do {
            _ = try await task.value
            XCTFail("Cancellation must propagate")
        } catch is CancellationError {
            // Expected: only complete batches may be committed.
        }
        let verification = ModelContext(environment.container)
        let tracks = try verification.fetch(FetchDescriptor<Track>())
        XCTAssertEqual(tracks.count, 205)
        XCTAssertEqual(tracks.filter { $0.unavailableCheckCount == 1 }.count, 100)
        XCTAssertEqual(tracks.filter { $0.unavailableCheckCount == 0 }.count, 105)
        let recovered = try await environment.actor.cleanupMissingFiles(checker: TrackFileAvailabilityChecker { _ in true })
        XCTAssertEqual(recovered, 0, "Cancellation must release the single-flight guard")
        let recoveredTracks = try ModelContext(environment.container).fetch(FetchDescriptor<Track>())
        XCTAssertTrue(recoveredTracks.allSatisfy { $0.fileAvailability.isAvailable })
    }

    func testReadOnlyPolicyRejectsTrackDeletionBeforeSaving() async throws {
        let environment = try makeEnvironment(testCase: self)
        let fileURL = try makeTemporaryFile(named: "read-only-track.flac", testCase: self)
        let identifier = try await environment.actor.createTrack(from: makeMetadata(url: fileURL))
        let readOnlyActor = TrackDataActor(
            modelContainer: environment.container,
            mutationPolicy: .readOnly
        )

        do {
            try await readOnlyActor.deleteTrack(identifier)
            XCTFail("Read-only actors must reject deletion before changing the model context")
        } catch {
            XCTAssertEqual(error as? DataMutationError, .readOnly)
        }

        let trackCount = try await readOnlyActor.getTracksCount()
        XCTAssertEqual(trackCount, 1)
    }

    func testSourceHashCacheListsEveryStoredSource() async throws {
        let environment = try makeEnvironment(testCase: self)
        let first = try makeTemporaryFile(named: "hash-one.flac", testCase: self)
        let second = try makeTemporaryFile(named: "hash-two.flac", testCase: self)
        let bookmark = Data("bookmark".utf8)
        _ = try await environment.actor.createTrack(from: makeMetadata(url: first))
        _ = try await environment.actor.createTrack(
            from: makeMetadata(url: second).withSourceInfo(sourceURL: second, sourceBookmark: bookmark)
        )

        let cache = try await environment.actor.loadSourceHashCache()

        XCTAssertTrue(cache.contains(urlHash: first.librarySourceHash(), bookmarkHash: nil, urlString: nil))
        XCTAssertTrue(cache.contains(urlHash: nil, bookmarkHash: nil, urlString: second.absoluteString))
        XCTAssertTrue(cache.contains(urlHash: nil, bookmarkHash: bookmark.sha256Hex(), urlString: nil))
        XCTAssertFalse(cache.contains(urlHash: "unknown", bookmarkHash: "unknown", urlString: "unknown"))
    }

    func testWithSourceInfoPopulatesHashes() {
        let fileURL = URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent("hash-source.flac")
        let bookmark = Data([0x01, 0x02, 0x03])
        let metadata = makeMetadata(url: fileURL).withSourceInfo(
            sourceURL: fileURL,
            sourceBookmark: bookmark
        )

        XCTAssertNotNil(metadata.sourceURLHash)
        XCTAssertNotNil(metadata.sourceBookmarkHash)
    }

    func testToggleFavorite() async throws {
        // Given
        let environment = try makeEnvironment(testCase: self)
        let fileURL = try makeTemporaryFile(named: "favorite-test.flac", testCase: self)
        let metadata = makeMetadata(url: fileURL)

        let trackId = try await environment.actor.createTrack(from: metadata)

        // When - toggle favorite on
        let firstToggle = try await environment.actor.toggleFavorite(trackId: trackId)

        // Then - should be favorite
        XCTAssertTrue(firstToggle, "Toggle should return the persisted favorite state")
        let afterFirstToggle = try await environment.actor.getTrackMetadata(for: trackId)
        XCTAssertTrue(afterFirstToggle.isFavorite == true, "Track should be marked as favorite after first toggle")

        // When - toggle favorite off
        let secondToggle = try await environment.actor.toggleFavorite(trackId: trackId)

        // Then - should not be favorite
        XCTAssertFalse(secondToggle, "Toggle should return the persisted favorite state")
        let afterSecondToggle = try await environment.actor.getTrackMetadata(for: trackId)
        XCTAssertTrue(afterSecondToggle.isFavorite == false, "Track should not be favorite after second toggle")
    }

    @MainActor
    func testToggleFavoriteFromDetachedDisplayTrack() async throws {
        let environment = try makeEnvironment(testCase: self)
        let fileURL = try makeTemporaryFile(named: "detached-favorite.flac", testCase: self)
        let storedID = try await environment.actor.createTrack(from: makeMetadata(url: fileURL))
        let context = ModelContext(environment.container)
        let storedTrack = try XCTUnwrap(context.model(for: storedID) as? Track)
        let displayTrack = PlayableTrackSnapshot(track: storedTrack).makeDisplayTrack()

        let persistedValue = try await environment.actor.toggleFavorite(trackUUID: displayTrack.id)
        let storedMetadata = try await environment.actor.getTrackMetadata(for: storedID)

        XCTAssertTrue(persistedValue)
        XCTAssertTrue(storedMetadata.isFavorite)
    }

    // MARK: - Listening Sessions

    func testSetFavoriteIsExplicitAndIdempotent() async throws {
        let environment = try makeEnvironment(testCase: self)
        let context = ModelContext(environment.container)
        let track = makeTrack(title: "Hearted", playCount: 0, lastPlayed: nil)
        context.insert(track)
        try context.save()

        let first = try await environment.actor.setFavorite(trackUUID: track.id, isFavorite: true)
        let repeated = try await environment.actor.setFavorite(trackUUID: track.id, isFavorite: true)
        XCTAssertTrue(first)
        XCTAssertTrue(repeated, "a repeated request must not flip the state back")
        XCTAssertTrue(try XCTUnwrap(ModelContext(environment.container).fetch(FetchDescriptor<Track>()).first).isFavorite)

        let cleared = try await environment.actor.setFavorite(trackUUID: track.id, isFavorite: false)
        XCTAssertFalse(cleared)
        XCTAssertFalse(try XCTUnwrap(ModelContext(environment.container).fetch(FetchDescriptor<Track>()).first).isFavorite)

        do {
            try await environment.actor.setFavorite(trackUUID: UUID(), isFavorite: true)
            XCTFail("An unknown track must be reported")
        } catch {
            guard case .trackUUIDNotFound = error as? TrackDataError else {
                return XCTFail("Unexpected error \(error)")
            }
        }
    }

    func testRecordListeningSession() async throws {
        let environment = try makeEnvironment(testCase: self)
        let trackId = UUID()

        try await environment.actor.recordListeningSession(
            trackId: trackId,
            startedAt: Date(),
            durationListened: 120.0,
            trackDuration: 240.0,
            completionPercentage: 0.5,
            wasSkipped: false,
            wasCompleted: false
        )

        let sessions = try await environment.actor.getListeningSessions(limit: 10)
        XCTAssertEqual(sessions.count, 1)
        XCTAssertEqual(sessions.first?.trackId, trackId)
    }

    func testGetRecentSessions() async throws {
        let environment = try makeEnvironment(testCase: self)
        let trackId1 = UUID()
        let trackId2 = UUID()

        try await environment.actor.recordListeningSession(
            trackId: trackId1,
            startedAt: Date().addingTimeInterval(-3600),
            durationListened: 60.0,
            trackDuration: 180.0,
            completionPercentage: 0.33,
            wasSkipped: false,
            wasCompleted: false
        )

        try await environment.actor.recordListeningSession(
            trackId: trackId2,
            startedAt: Date(),
            durationListened: 120.0,
            trackDuration: 240.0,
            completionPercentage: 0.5,
            wasSkipped: false,
            wasCompleted: true
        )

        let sessions = try await environment.actor.getListeningSessions(limit: 10)
        XCTAssertEqual(sessions.count, 2)
        // Most recent first
        XCTAssertEqual(sessions.first?.trackId, trackId2)
    }

    func testListeningSessionRetentionRemovesSessionsOlderThanOneYear() async throws {
        let environment = try makeEnvironment(testCase: self)
        let expiredTrackID = UUID()
        let currentTrackID = UUID()

        try await environment.actor.recordListeningSession(
            trackId: expiredTrackID,
            startedAt: Date().addingTimeInterval(-(366 * 24 * 60 * 60)),
            durationListened: 60,
            trackDuration: 180,
            completionPercentage: 1.0 / 3.0,
            wasSkipped: false,
            wasCompleted: false
        )
        try await environment.actor.recordListeningSession(
            trackId: currentTrackID,
            startedAt: Date(),
            durationListened: 120,
            trackDuration: 180,
            completionPercentage: 2.0 / 3.0,
            wasSkipped: false,
            wasCompleted: false
        )

        let sessions = try await environment.actor.getListeningSessions(limit: 10)
        XCTAssertEqual(sessions.map(\.trackId), [currentTrackID])
    }

    // MARK: - AI Recommendations Support

    func testRecommendationCandidatesSpanWholeAvailableLibrary() async throws {
        let environment = try makeEnvironment(testCase: self)
        let context = ModelContext(environment.container)
        var availableIDs: [UUID] = []

        for index in 0 ..< 30 {
            let track = Track(
                url: URL(filePath: "/tmp/recommendation-\(index).flac"),
                title: "Track \(index)",
                artist: "Artist",
                album: "Album",
                audioFormat: "FLAC"
            )
            track.dateAdded = Date(timeIntervalSince1970: TimeInterval(index))
            if index < 10 {
                availableIDs.append(track.id)
            } else {
                track.unavailableCheckCount = 1
                track.unavailableSince = .now
                track.availabilityLastCheckedAt = .now
            }
            context.insert(track)
        }
        try context.save()

        let candidates = try await environment.actor.getRecommendationCandidates(limit: 20)

        XCTAssertEqual(Set(candidates.map(\.trackID)), Set(availableIDs))
    }

    func testGetAllUniqueGenresReturnsDistinctGenres() async throws {
        let environment = try makeEnvironment(testCase: self)

        let file1 = try makeTemporaryFile(named: "rock1.flac", testCase: self)
        let file2 = try makeTemporaryFile(named: "jazz1.flac", testCase: self)
        let file3 = try makeTemporaryFile(named: "rock2.flac", testCase: self)

        _ = try await environment.actor.createTrack(from: makeMetadata(url: file1, title: "Rock Song", genre: "Rock"))
        _ = try await environment.actor.createTrack(from: makeMetadata(url: file2, title: "Jazz Song", genre: "Jazz"))
        _ = try await environment.actor.createTrack(from: makeMetadata(url: file3, title: "Another Rock", genre: "Rock"))

        let genres = try await environment.actor.getUniqueGenres()

        XCTAssertEqual(genres.count, 2)
        XCTAssertTrue(genres.contains("Rock"))
        XCTAssertTrue(genres.contains("Jazz"))
    }

    func testGetNeglectedTrackIDsFiltersOptionalPlaybackDatesBeforeLimiting() async throws {
        let environment = try makeEnvironment(testCase: self)
        let context = ModelContext(environment.container)
        let cutoff = Date().addingTimeInterval(-(31 * 24 * 60 * 60))

        let neverPlayed = makeTrack(title: "Never Played", playCount: 5, lastPlayed: nil)
        let neglected = makeTrack(title: "Neglected", playCount: 4, lastPlayed: cutoff)
        let recent = makeTrack(title: "Recent", playCount: 10, lastPlayed: .now)
        let unfamiliar = makeTrack(title: "Unfamiliar", playCount: 1, lastPlayed: cutoff)

        for track in [neverPlayed, neglected, recent, unfamiliar] {
            context.insert(track)
        }
        try context.save()

        let ids = try await environment.actor.getNeglectedTrackIds(
            daysSinceLastPlay: 30,
            minimumPlayCount: 2,
            limit: 2
        )

        XCTAssertEqual(ids, [neverPlayed.id, neglected.id])
    }

    func testGetNeglectedTrackIDsReturnsEmptyForNonPositiveLimit() async throws {
        let environment = try makeEnvironment(testCase: self)
        let context = ModelContext(environment.container)
        let track = makeTrack(title: "Known", playCount: 5, lastPlayed: nil)
        context.insert(track)
        try context.save()

        let ids = try await environment.actor.getNeglectedTrackIds(
            daysSinceLastPlay: 30,
            minimumPlayCount: 2,
            limit: 0
        )

        XCTAssertTrue(ids.isEmpty)
    }
}

// MARK: - Helpers

private struct TrackActorEnvironment {
    let actor: TrackDataActor
    let container: ModelContainer
}

private func makeEnvironment(testCase: XCTestCase) throws -> TrackActorEnvironment {
    // The full production schema: removal and pruning also clear loudness
    // analyses and enrichment state.
    let schema = Schema(versionedSchema: SchemaV5.self)
    let configuration = ModelConfiguration(isStoredInMemoryOnly: true)
    let container = try ModelContainer(for: schema, configurations: [configuration])
    let actor = TrackDataActor(modelContainer: container)

    return TrackActorEnvironment(actor: actor, container: container)
}

private func makeMetadata(
    url: URL,
    title: String = "Sample Title",
    genre: String? = nil,
    trackNumber: Int? = nil,
    totalTracks: Int? = nil,
    discNumber: Int? = nil,
    totalDiscs: Int? = nil,
    replayGainTrack: Float? = nil,
    replayGainAlbum: Float? = nil,
    duration: TimeInterval = 240,
    sourceURL: URL? = nil
) -> TrackMetadata {
    TrackMetadata(
        url: url,
        title: title,
        artist: "Sample Artist",
        album: "Sample Album",
        genre: genre,
        trackNumber: trackNumber,
        totalTracks: totalTracks,
        discNumber: discNumber,
        totalDiscs: totalDiscs,
        audioFormat: "FLAC",
        duration: duration,
        sampleRate: 96_000,
        bitDepth: 24,
        bitrate: 320,
        channels: 2,
        isLossless: true,
        lyrics: "Lyrics",
        comment: "Comment",
        sourceURL: sourceURL ?? url,
        replayGainTrack: replayGainTrack,
        replayGainAlbum: replayGainAlbum
    )
}

private func makeTrack(
    title: String,
    playCount: Int,
    lastPlayed: Date?
) -> Track {
    let track = Track(
        url: URL(filePath: "/tmp/\(title).flac"),
        title: title,
        artist: "Test Artist",
        album: "Test Album",
        audioFormat: "FLAC"
    )
    track.playCount = playCount
    track.lastPlayed = lastPlayed
    return track
}

/// Opens an on-disk store read-only, so every save on it fails the way a full
/// disk would, after `seed` has written the starting rows through a writable
/// container.
private func makeSaveRejectingContainer(
    testCase: XCTestCase,
    seed: (ModelContext) throws -> Void = { _ in }
) throws -> ModelContainer {
    let directory = FileManager.default.temporaryDirectory
        .appendingPathComponent("SaveRejectingStore-\(UUID().uuidString)", isDirectory: true)
    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    testCase.addTeardownBlock {
        try? FileManager.default.removeItem(at: directory)
    }
    let schema = Schema(versionedSchema: SchemaV5.self)
    let storeURL = directory.appendingPathComponent("Library.store")
    do {
        let writable = try ModelContainer(
            for: schema,
            configurations: [ModelConfiguration(schema: schema, url: storeURL, cloudKitDatabase: .none)]
        )
        let context = ModelContext(writable)
        try seed(context)
        try context.save()
    }
    return try ModelContainer(
        for: schema,
        configurations: [ModelConfiguration(schema: schema, url: storeURL, allowsSave: false, cloudKitDatabase: .none)]
    )
}

private func makeTemporaryFile(named name: String, testCase: XCTestCase) throws -> URL {
    let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    let url = directory.appendingPathComponent(name)
    try Data([0x00, 0x01, 0x02, 0x03]).write(to: url)

    testCase.addTeardownBlock {
        try? FileManager.default.removeItem(at: directory)
    }

    return url
}
