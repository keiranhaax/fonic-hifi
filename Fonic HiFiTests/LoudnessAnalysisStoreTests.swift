@testable import Fonic_HiFi
import Foundation
import SwiftData
import XCTest

@MainActor
final class LoudnessAnalysisStoreTests: XCTestCase {
    func testPendingCandidatesListTracksWithoutACurrentAnalysis() async throws {
        let container = try makeContainer()
        let first = try insertTrack(named: "first", fileSize: 10, into: container)
        let second = try insertTrack(named: "second", fileSize: 20, into: container)
        let store = LoudnessAnalysisStore(modelContainer: container, mutationPolicy: .normal)

        let pending = try await store.pendingCandidates(limit: 10)
        XCTAssertEqual(pending.map(\.trackID), [first.id, second.id])
        XCTAssertEqual(pending.map(\.fileSize), [10, 20])
        let limited = try await store.pendingCandidates(limit: 1)
        XCTAssertEqual(limited.count, 1)

        try await store.save(makeProfile(trackID: first.id, fileSize: 10, dateModified: first.dateModified))
        let remaining = try await store.pendingCandidates(limit: 10)
        XCTAssertEqual(remaining.map(\.trackID), [second.id])
        let analyzed = try await store.analyzedCount()
        XCTAssertEqual(analyzed, 1)
    }

    func testStaleAnalysisBecomesPendingAgainAndSaveReplacesIt() async throws {
        let container = try makeContainer()
        let track = try insertTrack(named: "stale", fileSize: 10, into: container)
        let store = LoudnessAnalysisStore(modelContainer: container, mutationPolicy: .normal)
        try await store.save(makeProfile(trackID: track.id, fileSize: 10, dateModified: track.dateModified))
        let current = try await store.pendingCandidates(limit: 10)
        XCTAssertTrue(current.isEmpty)

        track.fileSize = 11
        try container.mainContext.save()
        let stale = try await store.pendingCandidates(limit: 10)
        XCTAssertEqual(stale.map(\.trackID), [track.id])

        try await store.save(makeProfile(trackID: track.id, fileSize: 11, dateModified: track.dateModified, loudness: -12))
        let refreshed = try await store.pendingCandidates(limit: 10)
        XCTAssertTrue(refreshed.isEmpty)
        let analyzed = try await store.analyzedCount()
        XCTAssertEqual(analyzed, 1, "a save replaces the row for the same track")
        let profile = await store.loudnessProfile(forTrack: track.id)
        XCTAssertEqual(profile?.integratedLoudnessLUFS, -12)
    }

    func testVersionOneAnalysisIsStaleUnderTheCurrentVersion() async throws {
        XCTAssertGreaterThanOrEqual(TrackLoudnessProfile.currentAnalysisVersion, 2, "version 2 added the true peak")
        let container = try makeContainer()
        let track = try insertTrack(named: "version-one", fileSize: 10, into: container)
        let store = LoudnessAnalysisStore(modelContainer: container, mutationPolicy: .normal)
        let versionOne = makeProfile(
            trackID: track.id,
            fileSize: 10,
            dateModified: track.dateModified,
            analysisVersion: 1
        )
        XCTAssertFalse(versionOne.isCurrent(fileSize: 10, dateModified: track.dateModified))

        try await store.save(versionOne)
        let pending = try await store.pendingCandidates(limit: 10)
        XCTAssertEqual(pending.map(\.trackID), [track.id], "the file is unchanged but the analysis is not current")

        try await store.save(makeProfile(trackID: track.id, fileSize: 10, dateModified: track.dateModified, truePeak: -0.4))
        let refreshed = try await store.pendingCandidates(limit: 10)
        XCTAssertTrue(refreshed.isEmpty)
        let profile = await store.loudnessProfile(forTrack: track.id)
        XCTAssertEqual(profile?.analysisVersion, TrackLoudnessProfile.currentAnalysisVersion)
        XCTAssertEqual(profile?.truePeakDBTP, -0.4)
    }

    func testProfileRoundTripsRampsAndMissingTrackReadsNil() async throws {
        let container = try makeContainer()
        let track = try insertTrack(named: "ramps", fileSize: 10, into: container)
        let store = LoudnessAnalysisStore(modelContainer: container, mutationPolicy: .normal)
        let saved = makeProfile(trackID: track.id, fileSize: 10, dateModified: track.dateModified, truePeak: -1.25)

        try await store.save(saved)

        let loaded = await store.loudnessProfile(forTrack: track.id)
        XCTAssertEqual(loaded, saved)
        let missing = await store.loudnessProfile(forTrack: UUID())
        XCTAssertNil(missing)

        try await store.deleteProfile(forTrack: track.id)
        let deleted = await store.loudnessProfile(forTrack: track.id)
        XCTAssertNil(deleted)
    }

    func testReadOnlyPolicyRejectsWrites() async throws {
        let container = try makeContainer()
        let track = try insertTrack(named: "readonly", fileSize: 10, into: container)
        let store = LoudnessAnalysisStore(modelContainer: container, mutationPolicy: .readOnly)

        do {
            try await store.save(makeProfile(trackID: track.id, fileSize: 10, dateModified: track.dateModified))
            XCTFail("Expected a read-only rejection")
        } catch let error as DataMutationError {
            XCTAssertEqual(error, .readOnly)
        }
        let analyzed = try await store.analyzedCount()
        XCTAssertEqual(analyzed, 0)
    }

    func testPendingCandidatesSkipExcludedTracksAndResumeFromTheCursor() async throws {
        let container = try makeContainer()
        let store = LoudnessAnalysisStore(modelContainer: container, mutationPolicy: .normal)
        var tracks: [Track] = []
        for index in 0 ..< 5 {
            let track = try insertTrack(named: "ordered-\(index)", fileSize: 10, into: container)
            track.dateAdded = Date(timeIntervalSince1970: 1_700_000_000 + Double(index))
            tracks.append(track)
        }
        try container.mainContext.save()
        try await store.save(makeProfile(trackID: tracks[1].id, fileSize: 10, dateModified: tracks[1].dateModified))

        let first = try await store.pendingCandidates(limit: 2, excluding: [tracks[0].id])
        XCTAssertEqual(first.map(\.trackID), [tracks[2].id, tracks[3].id], "excluded and analyzed tracks never fill a batch")
        XCTAssertEqual(first.last?.dateAdded, tracks[3].dateAdded)

        let next = try await store.pendingCandidates(
            limit: 2,
            excluding: Set(first.map(\.trackID)),
            addedOnOrAfter: first.last?.dateAdded
        )
        XCTAssertEqual(next.map(\.trackID), [tracks[4].id], "the next batch resumes after the cursor")
    }

    func testRampPackingIsStableLittleEndianPairs() {
        let points = [
            LoudnessRampPoint(seconds: 0, loudnessLUFS: -105),
            LoudnessRampPoint(seconds: 1.5, loudnessLUFS: -24),
            LoudnessRampPoint(seconds: 12.25, loudnessLUFS: -9),
        ]
        let packed = LoudnessRampPoint.pack(points)
        XCTAssertEqual(packed.count, 24)
        XCTAssertEqual(LoudnessRampPoint.unpack(packed), points)
        XCTAssertEqual(Array(packed.prefix(8)), [0, 0, 0, 0, 0, 0, 0xD2, 0xC2])
        XCTAssertEqual(LoudnessRampPoint.unpack(Data([1, 2, 3])), [])
    }

    // MARK: - Helpers

    private func makeContainer() throws -> ModelContainer {
        let schema = Schema(versionedSchema: SchemaV5.self)
        let configuration = ModelConfiguration(isStoredInMemoryOnly: true)
        return try ModelContainer(for: schema, configurations: [configuration])
    }

    private func insertTrack(named name: String, fileSize: Int64, into container: ModelContainer) throws -> Track {
        let track = Track(
            url: URL(fileURLWithPath: "/tmp/\(name).flac"),
            title: name,
            audioFormat: "FLAC",
            duration: 120
        )
        track.fileSize = fileSize
        track.dateModified = Date(timeIntervalSince1970: 1_700_000_000)
        container.mainContext.insert(track)
        try container.mainContext.save()
        return track
    }

    private func makeProfile(
        trackID: UUID,
        fileSize: Int64,
        dateModified: Date,
        loudness: Float = -18,
        truePeak: Float? = nil,
        analysisVersion: Int = TrackLoudnessProfile.currentAnalysisVersion
    ) -> TrackLoudnessProfile {
        TrackLoudnessProfile(
            trackID: trackID,
            integratedLoudnessLUFS: loudness,
            truePeakDBTP: truePeak,
            startRamp: [
                LoudnessRampPoint(seconds: 0, loudnessLUFS: -105),
                LoudnessRampPoint(seconds: 1.2, loudnessLUFS: -15),
            ],
            endRamp: [
                LoudnessRampPoint(seconds: 0, loudnessLUFS: -105),
                LoudnessRampPoint(seconds: 3.4, loudnessLUFS: -15),
            ],
            analysisVersion: analysisVersion,
            analyzedAt: Date(timeIntervalSince1970: 1_700_000_100),
            sourceFileSize: fileSize,
            sourceDateModified: dateModified
        )
    }
}
