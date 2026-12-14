@testable import Fonic_HiFi
import Foundation
import XCTest

@MainActor
final class LibraryTrackPresentationTests: XCTestCase {
    func testQualityBadgeSeparatesHiResFromLosslessAndHidesLossy() {
        XCTAssertNil(LibraryTrackQuality(isLossless: false, sampleRate: 96_000, bitDepth: 24))
        XCTAssertEqual(LibraryTrackQuality(isLossless: true, sampleRate: 44_100, bitDepth: 16), .lossless)
        XCTAssertEqual(LibraryTrackQuality(isLossless: true, sampleRate: 48_000, bitDepth: 16), .lossless)
        XCTAssertEqual(LibraryTrackQuality(isLossless: true, sampleRate: 96_000, bitDepth: 16), .hiRes)
        XCTAssertEqual(LibraryTrackQuality(isLossless: true, sampleRate: 44_100, bitDepth: 24), .hiRes)
    }

    func testQualityBadgeTitlesStayCompact() {
        XCTAssertEqual(String(localized: LibraryTrackQuality.hiRes.title), "Hi-Res")
        XCTAssertEqual(String(localized: LibraryTrackQuality.lossless.title), "Lossless")
    }

    func testMissingTrackNumberShowsDashInsteadOfZero() {
        XCTAssertEqual(TrackRowView.trackNumberText(nil), "–")
        XCTAssertEqual(TrackRowView.trackNumberText(0), "–")
        XCTAssertEqual(TrackRowView.trackNumberText(7), "7")
    }

    func testTrackDetailsFormatTechnicalValuesForDisplay() {
        let details = TrackDetailPresentation(track: makeEntity(channels: 2, bitrate: nil))

        XCTAssertEqual(details.sampleRateText(locale: Locale(identifier: "en_US")), "96,000 Hz")
        XCTAssertEqual(details.bitDepthText, "24-bit")
        XCTAssertEqual(details.channelsText, "Stereo")
        XCTAssertNil(details.bitrateText)
        XCTAssertEqual(details.duration, "4:05")
    }

    func testTrackDetailsDescribeMonoMultichannelAndBitrate() {
        XCTAssertEqual(TrackDetailPresentation(track: makeEntity(channels: 1, bitrate: nil)).channelsText, "Mono")
        XCTAssertEqual(TrackDetailPresentation(track: makeEntity(channels: 6, bitrate: nil)).channelsText, "6 channels")
        XCTAssertEqual(TrackDetailPresentation(track: makeEntity(channels: 2, bitrate: 320_000)).bitrateText, "320 kbps")
    }

    func testModelAndSnapshotShowTheSameDetails() {
        let track = Track(
            url: URL(fileURLWithPath: "/fixture/signal.flac"),
            title: "Signal",
            artist: "Artist",
            album: "Album",
            audioFormat: "FLAC",
            duration: 245,
            sampleRate: 96_000,
            bitDepth: 24,
            channels: 2,
            isLossless: true
        )
        track.genre = "Electronic"
        track.year = 2025
        track.fileSize = 28_000_000

        XCTAssertEqual(
            TrackDetailPresentation(track: track),
            TrackDetailPresentation(track: TrackEntity(track: track))
        )
    }

    func testRowTapQueueIsTheShownListWithArtworkOnTheChosenTrack() throws {
        let tracks = (0 ..< 4).map { _ in makeEntity(channels: 2, bitrate: nil) }
        let artwork = Data([0xFF, 0xD8, 0xFF])

        let queue = LibraryCollectionPlayback.queue(for: tracks, startIndex: 2, artwork: artwork)

        XCTAssertEqual(queue.map(\.id), tracks.map(\.id), "Playback continues through the rest of the shown list")
        XCTAssertEqual(queue[2].artwork, artwork)
        XCTAssertEqual(queue.enumerated().filter { $0.offset != 2 }.compactMap(\.element.artwork), [])
        let start = try PlaylistPlaybackRequest(startTrackID: tracks[2].id, shuffled: false)
            .startIndex(in: tracks.map(\.id))
        XCTAssertEqual(start, 2)
    }

    func testRowValueSpeaksThePlayingStateBeforeDetailsAndDuration() {
        let duration = Duration.seconds(245).formatted(.units(allowed: [.hours, .minutes, .seconds], width: .wide))

        XCTAssertEqual(TrackRowPlaybackState.accessibilityValue(.notCurrent, duration: 245), duration)
        XCTAssertEqual(TrackRowPlaybackState.accessibilityValue(.playing, duration: 245), "Now playing, \(duration)")
        XCTAssertEqual(
            TrackRowPlaybackState.accessibilityValue(.paused, details: ["Hi-Res"], duration: 245),
            "Paused, Hi-Res, \(duration)",
            "A paused current row is announced, not only tinted"
        )
        XCTAssertEqual(TrackRowPlaybackState(isCurrent: true, isPlaying: false), .paused)
        XCTAssertEqual(TrackRowPlaybackState(isCurrent: false, isPlaying: true), .notCurrent)
    }

    func testTrackActionTargetFromASnapshotQueuesAndDescribesThatTrack() {
        let entity = makeEntity(channels: 2, bitrate: 320)
        let target = TrackActionTarget(entity)

        XCTAssertEqual(target.id, entity.id)
        XCTAssertEqual(target.title, "Signal")
        XCTAssertEqual(target.queueTrack().id, entity.id)
        XCTAssertEqual(target.details(), TrackDetailPresentation(track: entity))
    }

    func testRemovalConfirmationNamesWhatIsDeletedAndWhatIsKept() {
        let message = String(localized: TrackRemovalCopy.message)
        XCTAssertTrue(message.contains("playlists"))
        XCTAssertTrue(message.contains("copy is deleted"))
        XCTAssertTrue(message.contains("stay where they are"))
    }

    private func makeEntity(channels: Int, bitrate: Int?) -> TrackEntity {
        TrackEntity(
            id: UUID(),
            title: "Signal",
            artist: "Artist",
            album: "Album",
            albumArtist: nil,
            duration: 245,
            trackNumber: 1,
            discNumber: 1,
            genre: nil,
            year: 2025,
            audioFormat: "FLAC",
            artworkSha: nil,
            fileURL: URL(fileURLWithPath: "/fixture/signal.flac"),
            fileSize: 28_000_000,
            bitDepth: 24,
            sampleRate: 96_000,
            channels: channels,
            bitrate: bitrate,
            isLossless: true,
            dateAdded: .now
        )
    }
}
