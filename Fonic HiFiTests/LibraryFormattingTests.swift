@testable import Fonic_HiFi
import XCTest

final class LibraryFormattingTests: XCTestCase {
    func testTrackAndDomainEntityFormatFileSizesAsHumanReadableValues() {
        let track = Track(
            url: URL(filePath: "/tmp/formatting.flac"),
            audioFormat: "FLAC"
        )
        track.fileSize = 1_234_567

        let entity = makeTrackEntity(fileSize: 1_234_567)

        assertHumanReadable(track.formattedFileSize)
        assertHumanReadable(entity.formattedFileSize)
    }

    func testAggregateFormattingUsesHumanReadableFileSizeValues() {
        let libraryStatistics = LibraryStatistics(
            trackCount: 2,
            albumCount: 1,
            artistCount: 1,
            playlistCount: 0,
            totalDuration: 300,
            totalFileSize: 2_000_000_000,
            losslessTrackCount: 2,
            hiResTrackCount: 2
        )

        assertHumanReadable(libraryStatistics.formattedTotalFileSize)
    }

    private func assertHumanReadable(_ value: String, file: StaticString = #filePath, line: UInt = #line) {
        XCTAssertFalse(value.isEmpty, file: file, line: line)
        XCTAssertTrue(value.contains(where: \.isLetter), file: file, line: line)
        XCTAssertTrue(value.contains(where: \.isNumber), file: file, line: line)
    }

    private func makeTrackEntity(fileSize: Int64) -> TrackEntity {
        TrackEntity(
            id: UUID(),
            title: "Formatting",
            artist: "Artist",
            album: "Album",
            albumArtist: nil,
            duration: 180,
            trackNumber: 1,
            discNumber: 1,
            genre: nil,
            year: nil,
            audioFormat: "FLAC",
            artworkSha: nil,
            fileURL: URL(filePath: "/tmp/formatting.flac"),
            fileSize: fileSize,
            bitDepth: 24,
            sampleRate: 96_000,
            channels: 2,
            bitrate: nil,
            isLossless: true,
            dateAdded: Date()
        )
    }
}
