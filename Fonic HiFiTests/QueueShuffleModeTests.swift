@testable import Fonic_HiFi
import Foundation
import XCTest

final class QueueShuffleModeTests: XCTestCase {
    func testDescriptionsAndSymbols() {
        XCTAssertEqual(QueueShuffleMode.off.description, "No Shuffle")
        XCTAssertEqual(QueueShuffleMode.random.shortDescription, "Random")
        XCTAssertEqual(QueueShuffleMode.smart.symbolName, "shuffle.circle.fill")
        XCTAssertFalse(QueueShuffleMode.off.isActive)
        XCTAssertTrue(QueueShuffleMode.smart.requiresSmartLogic)
        XCTAssertEqual(QueueShuffleMode.off.next, .random)
        XCTAssertEqual(QueueShuffleMode.smart.previous, .random)
    }

    func testShuffleSequenceOffReturnsOrdered() {
        let sequence = QueueShuffleMode.off.generateShuffleSequence(trackCount: 4, tracks: [TestTrack]())
        XCTAssertEqual(sequence, [0, 1, 2, 3])
    }

    func testRandomShuffleKeepsCurrentTrackFirst() {
        let sequence = QueueShuffleMode.random.generateShuffleSequence(trackCount: 5, currentIndex: 3, tracks: [TestTrack]())
        XCTAssertEqual(sequence.first, 3)
        XCTAssertEqual(sequence.sorted(), [0, 1, 2, 3, 4])
    }

    func testInjectedGeneratorMakesRandomAndSmartShuffleReproducible() {
        let tracks = makeTracks([
            ("A", "Artist 1", "Album 1"),
            ("B", "Artist 1", "Album 1"),
            ("C", "Artist 2", "Album 2"),
            ("D", "Artist 2", "Album 2"),
            ("E", "Artist 3", "Album 3"),
            ("F", "Artist 3", "Album 3"),
        ])

        for mode in [QueueShuffleMode.random, .smart] {
            var firstGenerator = QueueSeededRandomNumberGenerator(seed: 99)
            var secondGenerator = QueueSeededRandomNumberGenerator(seed: 99)

            let first = mode.generateShuffleSequence(
                trackCount: tracks.count, currentIndex: 2, tracks: tracks, using: &firstGenerator
            )
            let second = mode.generateShuffleSequence(
                trackCount: tracks.count, currentIndex: 2, tracks: tracks, using: &secondGenerator
            )

            XCTAssertEqual(first, second, "\(mode) must draw only from the injected generator")
            XCTAssertEqual(first.first, 2)
            XCTAssertEqual(first.sorted(), Array(0 ..< tracks.count))
        }
    }

    func testSmartShuffleAvoidsImmediateArtistRepetition() {
        let tracks = makeTracks([
            ("A", "Artist 1", "Album 1"),
            ("B", "Artist 1", "Album 1"),
            ("C", "Artist 2", "Album 2"),
        ])

        let sequence = QueueShuffleMode.smart.generateShuffleSequence(
            trackCount: tracks.count,
            currentIndex: 0,
            tracks: tracks
        )

        XCTAssertEqual(sequence.count, tracks.count)
        XCTAssertEqual(sequence.first, 0)
        XCTAssertEqual(Set(sequence), Set(0 ..< tracks.count))
        XCTAssertNotEqual(sequence.dropFirst().first, 1, "Smart shuffle should avoid repeating the same artist when alternatives exist")
    }

    func testCodableRoundTrip() throws {
        let encoder = JSONEncoder()
        let data = try encoder.encode(QueueShuffleMode.smart)

        let decoder = JSONDecoder()
        let decoded = try decoder.decode(QueueShuffleMode.self, from: data)

        XCTAssertEqual(decoded, .smart)
    }
}

// MARK: - Helpers

private func makeTracks(_ entries: [(title: String, artist: String, album: String)]) -> [TestTrack] {
    entries.enumerated().map { index, entry in
        TestTrack(
            id: UUID(uuidString: "00000000-0000-0000-0000-0000000000\(index + 1)") ?? UUID(),
            title: entry.title,
            artist: entry.artist,
            album: entry.album,
            url: URL(fileURLWithPath: "/tmp/\(entry.title).flac"),
            duration: 240,
            audioFormat: "FLAC"
        )
    }
}

private struct TestTrack: TrackProtocol {
    let id: UUID
    let title: String
    let artist: String
    let album: String
    let url: URL
    let duration: TimeInterval
    let audioFormat: String
    var replayGainTrack: Float?
    var replayGainAlbum: Float?
}
