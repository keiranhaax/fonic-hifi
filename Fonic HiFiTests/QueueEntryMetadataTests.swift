import Combine
@testable import Fonic_HiFi
import Foundation
import XCTest

/// Queue entries carry the library's source format and a favorite flag that
/// stays current, so a track reached through queue navigation is presented
/// as the library knows it.
@MainActor
final class QueueEntryMetadataTests: XCTestCase {
    func testLibraryEntryCarriesTheSourceFormatIntoPlayback() {
        let track = Track(
            url: URL(fileURLWithPath: "/tmp/\(UUID().uuidString).flac"),
            title: "Hi-Res",
            audioFormat: "FLAC",
            duration: 240,
            sampleRate: 96_000,
            bitDepth: 24,
            channels: 6,
            isLossless: true
        )

        let entry = track.toAudioTrack()
        let snapshot = PlayableTrackSnapshot(audioTrack: entry)
        let displayed = snapshot.makeDisplayTrack()

        XCTAssertEqual(entry.sampleRate, 96_000)
        XCTAssertEqual(entry.bitDepth, 24)
        XCTAssertEqual(entry.channels, 6)
        XCTAssertEqual(entry.isLossless, true)
        XCTAssertEqual(snapshot.sampleRate, 96_000)
        XCTAssertEqual(snapshot.bitDepth, 24)
        XCTAssertEqual(snapshot.channels, 6)
        XCTAssertTrue(snapshot.isLossless)
        XCTAssertEqual(displayed.sampleRate, 96_000)
        XCTAssertEqual(displayed.bitDepth, 24)
        XCTAssertTrue(displayed.isLossless)
    }

    func testSnapshotQueueEntryKeepsTheSourceFormat() {
        let snapshot = PlayableTrackSnapshot(
            id: UUID(),
            resolvedURL: URL(fileURLWithPath: "/tmp/source.flac"),
            title: "Source",
            artist: "Artist",
            album: "Album",
            audioFormat: "FLAC",
            duration: 100,
            sampleRate: 88_200,
            bitDepth: 24,
            channels: 2,
            isLossless: true
        )

        let roundTrip = PlayableTrackSnapshot(audioTrack: snapshot.audioTrack)

        XCTAssertEqual(roundTrip, snapshot)
    }

    func testStoredEntryKeepsTheSourceFormat() throws {
        var entry = makeEntry(title: "Stored")
        entry.sampleRate = 192_000
        entry.bitDepth = 32
        entry.channels = 2
        entry.isLossless = true

        let decoded = try JSONDecoder().decode(LegacyTrack.self, from: JSONEncoder().encode(entry))

        XCTAssertEqual(decoded.sampleRate, 192_000)
        XCTAssertEqual(decoded.bitDepth, 32)
        XCTAssertEqual(decoded.channels, 2)
        XCTAssertEqual(decoded.isLossless, true)
    }

    func testEntryStoredWithoutFormatKeepsThePreviousDefaults() throws {
        let legacyRecord: [String: Any] = [
            "id": UUID().uuidString,
            "title": "Legacy",
            "artist": "Artist",
            "album": "Album",
            "url": URL(fileURLWithPath: "/tmp/legacy.flac").absoluteString,
            "duration": 200,
            "audioFormat": "FLAC",
        ]
        let data = try JSONSerialization.data(withJSONObject: legacyRecord)

        let decoded = try JSONDecoder().decode(LegacyTrack.self, from: data)
        let snapshot = PlayableTrackSnapshot(audioTrack: decoded)

        XCTAssertNil(decoded.sampleRate)
        XCTAssertNil(decoded.bitDepth)
        XCTAssertNil(decoded.channels)
        XCTAssertNil(decoded.isLossless)
        XCTAssertEqual(snapshot.sampleRate, 44_100)
        XCTAssertEqual(snapshot.bitDepth, 16)
        XCTAssertEqual(snapshot.channels, 2)
        XCTAssertFalse(snapshot.isLossless)
    }

    func testFavoriteUpdateReachesEveryEntryOfTheTrack() throws {
        let queue = AudioQueueManager()
        let favorite = makeEntry(title: "Favorite")
        let other = makeEntry(title: "Other")
        queue.enqueue(tracks: [favorite, other, favorite])
        XCTAssertTrue(queue.setCurrentIndex(0))
        XCTAssertTrue(queue.commitNext(queue.tracks[1], expectedCurrentEntryID: queue.tracks[0].entryID))
        XCTAssertEqual(queue.history.map(\.id), [favorite.id])
        let recorder = QueueMetadataRecorder(queue.queueStatePublisher)

        queue.setFavorite(true, forTrackID: favorite.id)

        XCTAssertEqual(queue.tracks.map(\.isFavorite), [true, false, true])
        XCTAssertEqual(queue.history.map(\.isFavorite), [true])
        let events = recorder.takeEvents()
        XCTAssertEqual(events.count, 1)
        XCTAssertEqual(events.first?.tracks.map(\.isFavorite), [true, false, true])

        // Turning shuffle on and off reads the canonical order, which was
        // updated too.
        queue.shuffleMode = .random
        queue.shuffleMode = .off
        XCTAssertEqual(queue.tracks.map(\.isFavorite), [true, false, true])
        _ = recorder.takeEvents()

        queue.setFavorite(true, forTrackID: favorite.id)
        queue.setFavorite(false, forTrackID: UUID())
        XCTAssertTrue(recorder.takeEvents().isEmpty)

        queue.setFavorite(false, forTrackID: favorite.id)
        XCTAssertEqual(queue.tracks.map(\.isFavorite), [false, false, false])
        XCTAssertEqual(recorder.takeEvents().count, 1)
    }

    // MARK: - Helpers

    private func makeEntry(title: String) -> AudioTrack {
        AudioTrack(
            title: title,
            artist: "Artist",
            album: "Album",
            url: FileManager.default.temporaryDirectory.appendingPathComponent("\(UUID().uuidString).flac"),
            duration: 180,
            audioFormat: "FLAC"
        )
    }
}

private final class QueueMetadataRecorder {
    private var events: [QueueState] = []
    private var cancellable: AnyCancellable?

    init(_ publisher: AnyPublisher<QueueState, Never>) {
        cancellable = publisher.sink { [weak self] state in
            self?.events.append(state)
        }
    }

    func takeEvents() -> [QueueState] {
        let snapshot = events
        events.removeAll()
        return snapshot
    }
}
