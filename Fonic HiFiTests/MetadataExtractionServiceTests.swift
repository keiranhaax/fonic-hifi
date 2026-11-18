@testable import Fonic_HiFi
import AVFoundation
import XCTest

private actor StubFormatDetectionService: FormatDetectionService {
    enum StubError: Error { case unavailable }

    var results: [URL: AudioFileInfo]
    var supportedFormats: Set<AudioFormat>

    init(results: [URL: AudioFileInfo] = [:], supportedFormats: Set<AudioFormat> = Set(AudioFormat.allCases)) {
        self.results = results
        self.supportedFormats = supportedFormats
    }

    func detectFormat(at url: URL) async throws -> AudioFileInfo {
        if let info = results[url] {
            return info
        }
        throw StubError.unavailable
    }

    func validateFile(at url: URL) async -> Bool {
        results[url] != nil
    }

    func isFormatSupported(_ format: AudioFormat) -> Bool {
        supportedFormats.contains(format)
    }

    func getFormatCapabilities(_ format: AudioFormat) -> FormatCapabilities? {
        guard isFormatSupported(format) else { return nil }
        return FormatCapabilities(
            maxSampleRate: 192_000,
            maxBitDepth: 32,
            supportsMultiChannel: true,
            supportsArtwork: true,
            supportsChapters: false,
            requiresSpecializedDecoder: false
        )
    }
}

private struct StubMetadataAssetLoader: MetadataAssetLoading {
    let snapshot: MetadataAssetSnapshot

    func load(from _: URL) async throws -> MetadataAssetSnapshot {
        snapshot
    }
}

@MainActor
final class MetadataExtractionServiceTests: XCTestCase {
    func testExtractTrackMetadataUsesFormatDetectionResults() async throws {
        let url = try makePCMTestAudioFile(testCase: self)
        let detected = AudioFileInfo.create(
            url: url,
            format: .flac,
            sampleRate: 96_000,
            bitDepth: 24,
            channels: 2,
            bitrate: 2_560_000,
            duration: 0.25
        )
        let service = MetadataExtractionService(formatDetectionService: StubFormatDetectionService(results: [url: detected]))

        let metadata = try await service.extractTrackMetadata(from: url)

        XCTAssertEqual(metadata.url, url)
        XCTAssertEqual(metadata.audioFormat, detected.format.rawValue)
        XCTAssertEqual(metadata.sampleRate, detected.sampleRate)
        XCTAssertEqual(metadata.bitDepth, Int(detected.bitDepth))
        XCTAssertEqual(metadata.channels, Int(detected.channels))
        XCTAssertEqual(metadata.isLossless, detected.isLossless)
        XCTAssertGreaterThan(metadata.duration, 0)
    }

    func testExtractTrackMetadataReadsNumberTuplesFromM4AFixtures() async throws {
        for fixture in M4ATupleFixture.allCases {
            let url = try fixture.write(testCase: self)
            let detected = AudioFileInfo.create(url: url, format: fixture.audioFormat)
            let service = MetadataExtractionService(
                formatDetectionService: StubFormatDetectionService(results: [url: detected])
            )

            let metadata = try await service.extractTrackMetadata(from: url)

            XCTAssertEqual(metadata.trackNumber, 3, fixture.rawValue)
            XCTAssertEqual(metadata.totalTracks, 12, fixture.rawValue)
            XCTAssertEqual(metadata.discNumber, 2, fixture.rawValue)
            XCTAssertEqual(metadata.totalDiscs, 3, fixture.rawValue)
        }
    }

    func testExtractMetadataSkipsFailuresButReturnsSuccesses() async throws {
        let successfulURL = try makePCMTestAudioFile(testCase: self)
        let failingURL = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString).appendingPathExtension("caf")

        let detected = AudioFileInfo.create(url: successfulURL, format: .aac)
        let stub = StubFormatDetectionService(results: [successfulURL: detected])
        let service = MetadataExtractionService(formatDetectionService: stub)

        let results = try await service.extractMetadata(from: [successfulURL, failingURL])

        XCTAssertEqual(results.count, 1)
        XCTAssertEqual(results.first?.url, successfulURL)
        XCTAssertEqual(results.first?.audioFormat, detected.format.rawValue)
    }

    func testExtractTrackMetadataFallsBackWhenDetectionFails() async throws {
        let url = try makePCMTestAudioFile(testCase: self)
        let service = MetadataExtractionService(formatDetectionService: StubFormatDetectionService(results: [:]))

        let metadata = try await service.extractTrackMetadata(from: url)

        XCTAssertEqual(metadata.url, url)
        XCTAssertEqual(metadata.audioFormat, AudioFormatType.unknown.rawValue)
        XCTAssertGreaterThan(metadata.sampleRate, 0)
        XCTAssertGreaterThan(metadata.duration, 0)
    }

    func testMetadataDateSerializationUsesISO8601Contract() {
        XCTAssertEqual(
            MetadataDateFormatting.iso8601(Date(timeIntervalSince1970: 0)),
            "1970-01-01T00:00:00Z"
        )
    }

    func testExtractYearUsesUTF16RangeForUnicodeMetadata() async throws {
        let url = try makePCMTestAudioFile(testCase: self)
        let detected = AudioFileInfo.create(
            url: url,
            format: .wav,
            sampleRate: 44_100,
            bitDepth: 16,
            channels: 2,
            bitrate: 1_411_200,
            duration: 0.25
        )
        let snapshot = MetadataAssetSnapshot(
            duration: 0.25,
            metadata: [
                MetadataItemSnapshot(
                    commonKey: "creationDate",
                    identifier: nil,
                    key: nil,
                    stringValue: "Música 2024",
                    dataValue: nil
                ),
            ],
            commonMetadata: []
        )
        let service = MetadataExtractionService(
            formatDetectionService: StubFormatDetectionService(results: [url: detected]),
            metadataLoader: StubMetadataAssetLoader(snapshot: snapshot)
        )

        let metadata = try await service.extractTrackMetadata(from: url)

        XCTAssertEqual(metadata.year, 2024)
    }

    func testExtractsID3BandAsAlbumArtistAndNormalizesWhitespace() async throws {
        let url = try makePCMTestAudioFile(testCase: self)
        let detected = AudioFileInfo(
            url: url,
            format: .mp3,
            duration: 0.25,
            bitDepth: 16,
            sampleRate: 44_100,
            channels: 2,
            fileSize: 1
        )
        let snapshot = MetadataAssetSnapshot(
            duration: 0.25,
            metadata: [
                MetadataItemSnapshot(
                    commonKey: nil,
                    identifier: AVMetadataIdentifier.id3MetadataBand.rawValue,
                    key: nil,
                    stringValue: "  Various Artists  ",
                    dataValue: nil
                ),
            ],
            commonMetadata: []
        )
        let service = MetadataExtractionService(
            formatDetectionService: StubFormatDetectionService(results: [url: detected]),
            metadataLoader: StubMetadataAssetLoader(snapshot: snapshot)
        )

        let metadata = try await service.extractTrackMetadata(from: url)

        XCTAssertEqual(metadata.albumArtist, "Various Artists")
    }

    func testIdentifierAlbumArtistWinsOverCommonScalarAndRawVorbisKeyIsSupported() async throws {
        let url = try makePCMTestAudioFile(testCase: self)
        let detected = AudioFileInfo(
            url: url,
            format: .flac,
            duration: 0.25,
            bitDepth: 24,
            sampleRate: 96_000,
            channels: 2,
            fileSize: 1
        )
        let commonFallback = MetadataItemSnapshot(
            commonKey: "albumArtist",
            identifier: nil,
            key: nil,
            stringValue: "Scalar Fallback",
            dataValue: nil
        )
        let iTunesSnapshot = MetadataAssetSnapshot(
            duration: 0.25,
            metadata: [
                commonFallback,
                MetadataItemSnapshot(
                    commonKey: nil,
                    identifier: AVMetadataIdentifier.iTunesMetadataAlbumArtist.rawValue,
                    key: nil,
                    stringValue: "  Tagged Album Artist  ",
                    dataValue: nil
                ),
            ],
            commonMetadata: []
        )
        let iTunesService = MetadataExtractionService(
            formatDetectionService: StubFormatDetectionService(results: [url: detected]),
            metadataLoader: StubMetadataAssetLoader(snapshot: iTunesSnapshot)
        )
        let iTunesMetadata = try await iTunesService.extractTrackMetadata(from: url)
        XCTAssertEqual(iTunesMetadata.albumArtist, "Tagged Album Artist")

        let rawSnapshot = MetadataAssetSnapshot(
            duration: 0.25,
            metadata: [
                commonFallback,
                MetadataItemSnapshot(
                    commonKey: nil,
                    identifier: nil,
                    key: "ALBUMARTIST",
                    stringValue: "  Vorbis Artist  ",
                    dataValue: nil
                ),
            ],
            commonMetadata: []
        )
        let rawService = MetadataExtractionService(
            formatDetectionService: StubFormatDetectionService(results: [url: detected]),
            metadataLoader: StubMetadataAssetLoader(snapshot: rawSnapshot)
        )
        let rawMetadata = try await rawService.extractTrackMetadata(from: url)
        XCTAssertEqual(rawMetadata.albumArtist, "Vorbis Artist")
    }

    func testAlbumArtistPrecedenceIsStableAcrossMetadataOrderAndDuplicateValues() async throws {
        let url = try makePCMTestAudioFile(testCase: self)
        let detected = AudioFileInfo(
            url: url,
            format: .flac,
            duration: 0.25,
            bitDepth: 24,
            sampleRate: 96_000,
            channels: 2,
            fileSize: 1
        )
        let iTunes = MetadataItemSnapshot(
            commonKey: nil,
            identifier: AVMetadataIdentifier.iTunesMetadataAlbumArtist.rawValue,
            key: nil,
            stringValue: "  iTunes Artist  ",
            dataValue: nil
        )
        let id3 = MetadataItemSnapshot(
            commonKey: nil,
            identifier: AVMetadataIdentifier.id3MetadataBand.rawValue,
            key: nil,
            stringValue: "ID3 Artist",
            dataValue: nil
        )
        let raw = MetadataItemSnapshot(
            commonKey: nil,
            identifier: nil,
            key: "albumartist",
            stringValue: "Raw Artist",
            dataValue: nil
        )
        let scalar = MetadataItemSnapshot(
            commonKey: "albumArtist",
            identifier: nil,
            key: nil,
            stringValue: "Scalar Artist",
            dataValue: nil
        )

        func extract(_ items: [MetadataItemSnapshot]) async throws -> String? {
            let service = MetadataExtractionService(
                formatDetectionService: StubFormatDetectionService(results: [url: detected]),
                metadataLoader: StubMetadataAssetLoader(
                    snapshot: MetadataAssetSnapshot(duration: 0.25, metadata: items, commonMetadata: [])
                )
            )
            return try await service.extractTrackMetadata(from: url).albumArtist
        }

        // Typed iTunes aART has the explicit stable tie rank ahead of ID3 TPE2
        // and the raw Vorbis fallback, regardless of array order.
        let firstResult = try await extract([scalar, raw, id3, iTunes])
        let secondResult = try await extract([iTunes, id3, raw, scalar])
        let thirdResult = try await extract([raw, scalar, id3])
        XCTAssertEqual(firstResult, "iTunes Artist")
        XCTAssertEqual(secondResult, "iTunes Artist")
        XCTAssertEqual(thirdResult, "ID3 Artist")
    }

    func testEmptyAlbumArtistTagsAndCommonScalarOnlyRemainNil() async throws {
        let url = try makePCMTestAudioFile(testCase: self)
        let detected = AudioFileInfo(
            url: url,
            format: .wav,
            duration: 0.25,
            bitDepth: 16,
            sampleRate: 44_100,
            channels: 2,
            fileSize: 1
        )
        let snapshot = MetadataAssetSnapshot(
            duration: 0.25,
            metadata: [
                MetadataItemSnapshot(
                    commonKey: "albumArtist",
                    identifier: nil,
                    key: nil,
                    stringValue: " Scalar only ",
                    dataValue: nil
                ),
                MetadataItemSnapshot(
                    commonKey: nil,
                    identifier: AVMetadataIdentifier.id3MetadataBand.rawValue,
                    key: nil,
                    stringValue: " \t\n ",
                    dataValue: nil
                ),
                MetadataItemSnapshot(
                    commonKey: nil,
                    identifier: nil,
                    key: "ALBUMARTIST",
                    stringValue: "   ",
                    dataValue: nil
                ),
            ],
            commonMetadata: []
        )
        let service = MetadataExtractionService(
            formatDetectionService: StubFormatDetectionService(results: [url: detected]),
            metadataLoader: StubMetadataAssetLoader(snapshot: snapshot)
        )

        let metadata = try await service.extractTrackMetadata(from: url)
        XCTAssertNil(metadata.albumArtist)
    }

    func testNoAlbumArtistTagRemainsNil() async throws {
        let url = try makePCMTestAudioFile(testCase: self)
        let detected = AudioFileInfo(
            url: url,
            format: .wav,
            duration: 0.25,
            bitDepth: 16,
            sampleRate: 44_100,
            channels: 2,
            fileSize: 1
        )
        let service = MetadataExtractionService(
            formatDetectionService: StubFormatDetectionService(results: [url: detected]),
            metadataLoader: StubMetadataAssetLoader(
                snapshot: MetadataAssetSnapshot(duration: 0.25, metadata: [], commonMetadata: [])
            )
        )

        let metadata = try await service.extractTrackMetadata(from: url)
        XCTAssertNil(metadata.albumArtist)
    }

    func testExtractTrackMetadataThrowsForMissingFile() async {
        let missingURL = FileManager.default.temporaryDirectory
            .appendingPathComponent(UUID().uuidString)
            .appendingPathExtension("flac")

        let service = MetadataExtractionService(formatDetectionService: StubFormatDetectionService(results: [:]))

        do {
            _ = try await service.extractTrackMetadata(from: missingURL)
            XCTFail("Expected missing file to throw")
        } catch let error as MetadataExtractionError {
            switch error {
            case .fileNotFound(let url):
                XCTAssertEqual(url, missingURL)
            default:
                XCTFail("Unexpected error: \(error)")
            }
        } catch {
            XCTFail("Unexpected error type: \(error)")
        }
    }

    // MARK: - Native Tags in Real Files

    func testReadsITunesLyricsNumbersGenreComposerCommentAndYear() async throws {
        let url = try TaggedAudioFixture.m4a(testCase: self)

        let metadata = try await extract(url, format: .aac)

        XCTAssertEqual(metadata.title, "Tagged M4A")
        XCTAssertEqual(metadata.artist, "M4A Artist")
        XCTAssertEqual(metadata.album, "M4A Album")
        XCTAssertEqual(metadata.lyrics, "M4A lyric one\nM4A lyric two")
        XCTAssertEqual(metadata.genre, "M4A Genre")
        XCTAssertEqual(metadata.composer, "M4A Composer")
        XCTAssertEqual(metadata.comment, "M4A comment")
        XCTAssertEqual(metadata.year, 2019)
        XCTAssertEqual(metadata.trackNumber, 3)
        XCTAssertEqual(metadata.totalTracks, 12)
        XCTAssertEqual(metadata.discNumber, 2)
        XCTAssertEqual(metadata.totalDiscs, 3)
    }

    func testReadsID3LyricsNumbersPeopleCommentAndReplayGain() async throws {
        for version: UInt8 in [3, 4] {
            let url = try TaggedAudioFixture.mp3(
                frames: [
                    .text("TIT2", "MP3 Title"),
                    .text("TPE1", "MP3 Artist"),
                    .text("TRCK", "3/12"),
                    .text("TPOS", "2/3"),
                    .text("TCOM", "MP3 Composer"),
                    .text("TPE3", "MP3 Conductor"),
                    .text(version == 4 ? "TDRC" : "TYER", "2001"),
                    .lyrics("MP3 lyric one\nMP3 lyric two"),
                    .comment(description: "iTunNORM", value: " 00000001 00000002"),
                    .comment(description: "", value: "MP3 comment"),
                    .userText(description: "REPLAYGAIN_TRACK_GAIN", value: "-6.50 dB"),
                    .userText(description: "replaygain_album_gain", value: "-4.25 dB"),
                ],
                version: version,
                testCase: self
            )

            let metadata = try await extract(url, format: .mp3)

            let label = "ID3v2.\(version)"
            XCTAssertEqual(metadata.title, "MP3 Title", label)
            XCTAssertEqual(metadata.artist, "MP3 Artist", label)
            XCTAssertEqual(metadata.lyrics, "MP3 lyric one\nMP3 lyric two", label)
            XCTAssertEqual(metadata.trackNumber, 3, label)
            XCTAssertEqual(metadata.totalTracks, 12, label)
            XCTAssertEqual(metadata.discNumber, 2, label)
            XCTAssertEqual(metadata.totalDiscs, 3, label)
            XCTAssertEqual(metadata.composer, "MP3 Composer", label)
            XCTAssertEqual(metadata.conductor, "MP3 Conductor", label)
            XCTAssertEqual(metadata.year, 2001, label)
            XCTAssertEqual(metadata.comment, "MP3 comment", "\(label): iTunes player notes are not comments")
            XCTAssertEqual(try XCTUnwrap(metadata.replayGainTrack, label), -6.5, accuracy: 0.001)
            XCTAssertEqual(try XCTUnwrap(metadata.replayGainAlbum, label), -4.25, accuracy: 0.001)
        }
    }

    func testReadsVorbisLyricsNumbersPeopleCommentAndReplayGain() async throws {
        let url = try TaggedAudioFixture.flac(
            comments: [
                ("TITLE", "Flac Title"),
                ("ARTIST", "Flac Artist"),
                ("ALBUM", "Flac Album"),
                ("GENRE", "Flac Genre"),
                ("COMPOSER", "Flac Composer"),
                ("CONDUCTOR", "Flac Conductor"),
                ("COMMENT", "Flac comment"),
                ("DATE", "2019-05-01"),
                ("TRACKNUMBER", "3"),
                ("TRACKTOTAL", "12"),
                ("DISCNUMBER", "2"),
                ("DISCTOTAL", "3"),
                ("LYRICS", "Flac lyric one\nFlac lyric two"),
                ("REPLAYGAIN_TRACK_GAIN", "-6.50 dB"),
                ("REPLAYGAIN_ALBUM_GAIN", "-4.25 dB"),
            ],
            testCase: self
        )

        let metadata = try await extract(url, format: .flac)

        XCTAssertEqual(metadata.title, "Flac Title")
        XCTAssertEqual(metadata.artist, "Flac Artist")
        XCTAssertEqual(metadata.album, "Flac Album")
        XCTAssertEqual(metadata.genre, "Flac Genre")
        XCTAssertEqual(metadata.composer, "Flac Composer")
        XCTAssertEqual(metadata.conductor, "Flac Conductor")
        XCTAssertEqual(metadata.comment, "Flac comment")
        XCTAssertEqual(metadata.year, 2019)
        XCTAssertEqual(metadata.trackNumber, 3)
        XCTAssertEqual(metadata.totalTracks, 12)
        XCTAssertEqual(metadata.discNumber, 2)
        XCTAssertEqual(metadata.totalDiscs, 3)
        XCTAssertEqual(metadata.lyrics, "Flac lyric one\nFlac lyric two")
        XCTAssertEqual(try XCTUnwrap(metadata.replayGainTrack), -6.5, accuracy: 0.001)
        XCTAssertEqual(try XCTUnwrap(metadata.replayGainAlbum), -4.25, accuracy: 0.001)
    }

    func testReadsAlternateVorbisLyricAndNumberFields() async throws {
        let url = try TaggedAudioFixture.flac(
            comments: [
                ("UNSYNCED LYRICS", "Spaced lyric"),
                ("TRACKNUMBER", "04/10"),
                ("DISCNUMBER", "1"),
                ("TOTALDISCS", "2"),
            ],
            testCase: self
        )

        let metadata = try await extract(url, format: .flac)

        XCTAssertEqual(metadata.lyrics, "Spaced lyric")
        XCTAssertEqual(metadata.trackNumber, 4)
        XCTAssertEqual(metadata.totalTracks, 10)
        XCTAssertEqual(metadata.discNumber, 1)
        XCTAssertEqual(metadata.totalDiscs, 2)
    }

    func testRepeatedVorbisFieldsAreJoinedInFileOrder() async throws {
        // AVFoundation reports one item per Vorbis field, so a repeated field
        // must not overwrite the values before it.
        let url = try TaggedAudioFixture.flac(
            comments: [
                ("TITLE", "First Title"),
                ("TITLE", "Second Title"),
                ("ARTIST", "Artist One"),
                ("ARTIST", "Artist Two"),
                ("ARTIST", "Artist One"),
                ("GENRE", "Jazz"),
                ("GENRE", "Blues"),
                ("COMPOSER", "Composer A"),
                ("COMPOSER", "Composer B"),
                ("ALBUMARTIST", "Band A"),
                ("ALBUMARTIST", "Band B"),
            ],
            testCase: self
        )

        let metadata = try await extract(url, format: .flac)

        XCTAssertEqual(metadata.title, "First Title")
        XCTAssertEqual(metadata.artist, "Artist One; Artist Two")
        XCTAssertEqual(metadata.genre, "Jazz; Blues")
        XCTAssertEqual(metadata.composer, "Composer A; Composer B")
        XCTAssertEqual(metadata.albumArtist, "Band A; Band B")
    }

    func testEmbeddedTagReaderReturnsOnlyTagValues() async throws {
        let url = try TaggedAudioFixture.flac(
            comments: [("TITLE", "Ignored"), ("LYRICS", "Only lyrics"), ("TRACKNUMBER", "7")],
            testCase: self
        )
        // Detection is never consulted, so the stub has no result for this file.
        let service = MetadataExtractionService(formatDetectionService: StubFormatDetectionService())

        let tags = try await service.extractEmbeddedTags(from: url)

        XCTAssertEqual(tags, EmbeddedTagValues(lyrics: "Only lyrics", trackNumber: 7))
    }

    func testNumberPairsRejectZeroAndNonNumericValues() {
        XCTAssertEqual(MetadataExtractionService.parseNumberPair(" 3 / 12 ").number, 3)
        XCTAssertEqual(MetadataExtractionService.parseNumberPair(" 3 / 12 ").total, 12)
        XCTAssertNil(MetadataExtractionService.parseNumberPair("0/12").number)
        XCTAssertEqual(MetadataExtractionService.parseNumberPair("0/12").total, 12)
        XCTAssertNil(MetadataExtractionService.parseNumberPair("A").number)
        XCTAssertNil(MetadataExtractionService.parseNumberPair("/").total)
        XCTAssertEqual(MetadataExtractionService.parseNumberPair("5/").number, 5)
    }

    // MARK: - Untagged File Fallbacks

    func testFileNamesGiveATrackNumberOnlyWhenItIsUnambiguous() {
        let cases: [(String, String, Int?, Int?)] = [
            ("01 Morning", "Morning", 1, nil),
            ("1. Morning", "Morning", 1, nil),
            ("12 - Morning", "Morning", 12, nil),
            ("03_Morning", "Morning", 3, nil),
            ("1-03 Morning", "Morning", 3, 1),
            ("99 Luftballons", "99 Luftballons", nil, nil),
            ("2001", "2001", nil, nil),
            ("01", "01", nil, nil),
            ("Morning", "Morning", nil, nil),
        ]
        for (name, title, track, disc) in cases {
            let parsed = UntaggedFileNaming.parseFileName(name)
            XCTAssertEqual(parsed.title, title, name)
            XCTAssertEqual(parsed.track, track, name)
            XCTAssertEqual(parsed.disc, disc, name)
        }
    }

    func testFoldersGiveArtistAlbumAndDiscForUntaggedFiles() {
        let url = URL(filePath: "/picked/Music/Some Artist/Some Album/CD 2/04 Song.wav")
        let naming = UntaggedFileNaming(
            source: ImportedFileSource(url: url, folderNames: ["Music", "Some Artist", "Some Album", "CD 2"])
        )
        XCTAssertEqual(naming.artist, "Some Artist")
        XCTAssertEqual(naming.album, "Some Album")
        XCTAssertEqual(naming.discNumber, 2)
        XCTAssertEqual(naming.trackNumber, 4)
        XCTAssertEqual(naming.title, "Song")

        let albumOnly = UntaggedFileNaming(source: ImportedFileSource(url: url, folderNames: ["Some Album"]))
        XCTAssertEqual(albumOnly.album, "Some Album")
        XCTAssertNil(albumOnly.artist)

        let single = UntaggedFileNaming(source: ImportedFileSource(url: url))
        XCTAssertNil(single.album)
        XCTAssertNil(single.artist)
    }

    func testTagsWinOverFileAndFolderNames() async throws {
        let url = try TaggedAudioFixture.flac(
            comments: [("TITLE", "Tagged"), ("ARTIST", "Tag Artist"), ("ALBUM", "Tag Album"), ("TRACKNUMBER", "7")],
            testCase: self
        )
        let detected = AudioFileInfo.create(url: url, format: .flac)
        let service = MetadataExtractionService(
            formatDetectionService: StubFormatDetectionService(results: [url: detected])
        )
        let source = ImportedFileSource(
            url: URL(filePath: "/picked/Folder Artist/Folder Album/01 Folder Title.flac"),
            folderNames: ["Folder Artist", "Folder Album"]
        )

        let metadata = try await service.extractTrackMetadata(from: url, source: source)

        XCTAssertEqual(metadata.title, "Tagged")
        XCTAssertEqual(metadata.artist, "Tag Artist")
        XCTAssertEqual(metadata.album, "Tag Album")
        XCTAssertEqual(metadata.trackNumber, 7)
    }

    private func extract(_ url: URL, format: AudioFormat) async throws -> TrackMetadata {
        let detected = AudioFileInfo.create(url: url, format: format)
        let service = MetadataExtractionService(
            formatDetectionService: StubFormatDetectionService(results: [url: detected])
        )
        return try await service.extractTrackMetadata(from: url)
    }

    // MARK: - Replay Gain Parsing Tests

    func testParseReplayGainValueWithNegativeDB() throws {
        let service = MetadataExtractionService(formatDetectionService: StubFormatDetectionService())

        let result = try XCTUnwrap(service.parseReplayGainValue("-6.5 dB"))

        XCTAssertEqual(result, -6.5, accuracy: 0.01)
    }

    func testParseReplayGainValueWithPositiveDB() throws {
        let service = MetadataExtractionService(formatDetectionService: StubFormatDetectionService())

        let result = try XCTUnwrap(service.parseReplayGainValue("+3.2 dB"))

        XCTAssertEqual(result, 3.2, accuracy: 0.01)
    }

    func testParseReplayGainValueWithoutSign() throws {
        let service = MetadataExtractionService(formatDetectionService: StubFormatDetectionService())

        let result = try XCTUnwrap(service.parseReplayGainValue("2.0 dB"))

        XCTAssertEqual(result, 2.0, accuracy: 0.01)
    }

    func testParseReplayGainValueCaseInsensitive() throws {
        let service = MetadataExtractionService(formatDetectionService: StubFormatDetectionService())

        let result = try XCTUnwrap(service.parseReplayGainValue("-4.0 DB"))

        XCTAssertEqual(result, -4.0, accuracy: 0.01)
    }

    func testParseReplayGainValueWithExtraWhitespace() throws {
        let service = MetadataExtractionService(formatDetectionService: StubFormatDetectionService())

        let result = try XCTUnwrap(service.parseReplayGainValue("  -1.5   dB  "))

        XCTAssertEqual(result, -1.5, accuracy: 0.01)
    }

    func testParseReplayGainValueReturnsNilForInvalid() {
        let service = MetadataExtractionService(formatDetectionService: StubFormatDetectionService())

        let result = service.parseReplayGainValue("invalid")

        XCTAssertNil(result)
    }

    func testParseReplayGainValueReturnsNilForNilInput() {
        let service = MetadataExtractionService(formatDetectionService: StubFormatDetectionService())

        let result = service.parseReplayGainValue(nil)

        XCTAssertNil(result)
    }

    func testParseReplayGainValueReturnsNilForEmptyString() {
        let service = MetadataExtractionService(formatDetectionService: StubFormatDetectionService())

        let result = service.parseReplayGainValue("")

        XCTAssertNil(result)
    }

    func testExtractReplayGainReadsTrackAndAlbumTagFixtures() async throws {
        let service = MetadataExtractionService(formatDetectionService: StubFormatDetectionService())
        let trackGain = AVMutableMetadataItem()
        trackGain.key = "REPLAYGAIN_TRACK_GAIN" as NSString
        trackGain.value = "-6.5 dB" as NSString
        let albumGain = AVMutableMetadataItem()
        albumGain.key = "REPLAYGAIN_ALBUM_GAIN" as NSString
        albumGain.value = "-4.25 dB" as NSString

        let result = try await service.extractReplayGain(from: [trackGain, albumGain])

        XCTAssertEqual(try XCTUnwrap(result.track), -6.5, accuracy: 0.001)
        XCTAssertEqual(try XCTUnwrap(result.album), -4.25, accuracy: 0.001)
    }

    // MARK: - iTunes Number Tuple Tests

    func testParseITunesNumberTupleReadsNumberAndTotal() {
        let service = MetadataExtractionService(formatDetectionService: StubFormatDetectionService())
        let trackTuple = Data([0x00, 0x00, 0x00, 0x03, 0x00, 0x0C, 0x00, 0x00])
        let discTuple = Data([0x00, 0x00, 0x00, 0x02, 0x00, 0x03, 0x00, 0x00])

        let track = service.parseITunesNumberTuple(trackTuple)
        let disc = service.parseITunesNumberTuple(discTuple)

        XCTAssertEqual(track.number, 3)
        XCTAssertEqual(track.total, 12)
        XCTAssertEqual(disc.number, 2)
        XCTAssertEqual(disc.total, 3)
    }

    func testParseITunesNumberTupleHandlesZeroAndShortData() {
        let service = MetadataExtractionService(formatDetectionService: StubFormatDetectionService())

        let zeroTuple = service.parseITunesNumberTuple(Data(repeating: 0, count: 8))
        let numberOnlyTuple = service.parseITunesNumberTuple(Data([0x00, 0x00, 0x00, 0x07]))
        let shortTuple = service.parseITunesNumberTuple(Data([0x00, 0x00, 0x00]))

        XCTAssertNil(zeroTuple.number)
        XCTAssertNil(zeroTuple.total)
        XCTAssertEqual(numberOnlyTuple.number, 7)
        XCTAssertNil(numberOnlyTuple.total)
        XCTAssertNil(shortTuple.number)
        XCTAssertNil(shortTuple.total)
    }
}

private enum M4ATupleFixture: String, CaseIterable {
    case aac
    case alac

    var audioFormat: AudioFormat {
        switch self {
        case .aac: .aac
        case .alac: .alac
        }
    }

    func write(testCase: XCTestCase) throws -> URL {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let url = directory.appendingPathComponent("tuple-\(rawValue).m4a")
        let data = try XCTUnwrap(Data(base64Encoded: base64, options: .ignoreUnknownCharacters))
        try data.write(to: url)
        testCase.addTeardownBlock {
            try? FileManager.default.removeItem(at: directory)
        }
        return url
    }

    private var base64: String {
        switch self {
        case .aac:
            """
            AAAAHGZ0eXBNNEEgAAACAE00QSBpc29taXNvMgAAAAhmcmVlAAADSW1kYXTeAgBMYXZjNjIuMjguMTAxAAIwaFtorVsLT5q8CF5M
            qQmIQRvg//cNJbh424t2do3699h/pfvflvifgv1P+qzQUUDwV3RGMorGz9aoDEp5kKPYdHN9aR2Vu19OW4so623be7p0t0z9S8x6
            jyR4BKJiQUkYIbvmEJ0MnDn5UoERxSTiWo2ixvjeHfP1KXQdnzBANZ7+4jtPCDKXuLjPN9cNyeqZHLuiWM3mGY69nmPQYaee5Ktm
            DFHRUtzaHPdSUw6h2bSMYbpclm7RpyPPljw6rF369XVm+XPt2ZlPtw49Lkz3aNOTZ78dOVku/Xq6s3y5yT5lFldGdyWWzS3MtzS5
            GN1NU9jxfJPmUWV0Z3JZbNLcy3NLkY3U1T2PF8k+ZRZXRnclls0tzLc0uRjdTVPY8XyT2FFj0Z2ots0tzLc0uRjDVT2PF7z2FFj0
            Z2ots0tzS3NLleN1NWVjxe89hRY9GdqLbRLcy3NLkYwYwYwYwpIropIpIsNLc0uV9V1NWVjz3yT2PPY8+dqLbRLc0tzS5X1XHVlY
            897z2PPY8+dqLbRLc0tzS5XjcdWVjz3vPY89jz52kuFziHEuDz/xslyKOQ6DxQnpugEtHsSHH8yTy3IyW005DoeiJ8Y56Sg8fuzi
            5PgfFSVLhxDmJyfN+TkMLzojusmT45siFbkBHhmKJ9D3xDgHQSOH4UT49YIbDjpHK7wnzvBEOU81Jr5eS4ZPIcS4LafGSXIIZDn/
            Fiek6CS0myIcgy/AAOA0LGkykzP/GVvGW0tqvPMlUiEIED27Z/yv3bmv9z39rf0n3bi/8T39o/wX6Vxn6DdRViqKsVREqdUklqkg
            39r/+v2Xy3/6/IuZJapKYLRViqKsVAiSWqSS1SQaFoqxVFWK6S1J9Z8Eklqkg0qirFUVYqBAm5zm3Ocy2ZWufK1AhW5zm3Ocy2ZW
            ufK1zxT7nObc5zLZla58rXOhW5zm3Ocy3srXPla50K3Oc25zmWzK1z5WoIp9znNuc5qHsrXPla50K3Oc25zmWzK1z5WudCtznNuc
            5lsytc+VrnQrc5zbnJlsma58rUCJ9znNuc5qHsrXPla54p9znNuc5qHsrXPla54p9znNwAAAA0Ntb292AAAAbG12aGQAAAAAAAAA
            AAAAAAAAAAPoAAAAFAABAAABAAAAAAAAAAAAAAAAAQAAAAAAAAAAAAAAAAAAAAEAAAAAAAAAAAAAAAAAAEAAAAAAAAAAAAAAAAAA
            AAAAAAAAAAAAAAAAAAAAAAACAAACLXRyYWsAAABcdGtoZAAAAAMAAAAAAAAAAAAAAAEAAAAAAAAAFAAAAAAAAAAAAAAAAQEAAAAA
            AQAAAAAAAAAAAAAAAAAAAAEAAAAAAAAAAAAAAAAAAEAAAAAAAAAAAAAAAAAAACRlZHRzAAAAHGVsc3QAAAAAAAAAAQAAABQAAAQA
            AAEAAAAAAaVtZGlhAAAAIG1kaGQAAAAAAAAAAAAAAAAAAB9AAAAEoFXEAAAAAAAtaGRscgAAAAAAAAAAc291bgAAAAAAAAAAAAAA
            AFNvdW5kSGFuZGxlcgAAAAFQbWluZgAAABBzbWhkAAAAAAAAAAAAAAAkZGluZgAAABxkcmVmAAAAAAAAAAEAAAAMdXJsIAAAAAEA
            AAEUc3RibAAAAGpzdHNkAAAAAAAAAAEAAABabXA0YQAAAAAAAAABAAAAAAAAAAAAAQAQAAAAAB9AAAAAAAA2ZXNkcwAAAAADgICA
            JQABAASAgIAXQBUAAAAAAK/jAACv4wWAgIAFFYhW5QAGgICAAQIAAAAgc3R0cwAAAAAAAAACAAAAAQAABAAAAAABAAAAoAAAABxz
            dHNjAAAAAAAAAAEAAAABAAAAAgAAAAEAAAAcc3RzegAAAAAAAAAAAAAAAgAAAjgAAAEJAAAAFHN0Y28AAAAAAAAAAQAAACwAAAAa
            c2dwZAEAAAByb2xsAAAAAgAAAAH//wAAABxzYmdwAAAAAHJvbGwAAAABAAAAAgAAAAEAAACidWR0YQAAAJptZXRhAAAAAAAAACFo
            ZGxyAAAAAAAAAABtZGlyYXBwbAAAAAAAAAAAAAAAAG1pbHN0AAAAJal0b28AAAAdZGF0YQAAAAEAAAAATGF2ZjYyLjEyLjEwMQAA
            ACB0cmtuAAAAGGRhdGEAAAAAAAAAAAAAAAMADAAAAAAAIGRpc2sAAAAYZGF0YQAAAAAAAAAAAAAAAgADAAA=
            """
        case .alac:
            """
            AAAAHGZ0eXBNNEEgAAACAE00QSBpc29taXNvMgAAAAhmcmVlAAAAum1kYXQAABAAAAFAAAALDADR/uwA0/98AE3/6A/4Vq/8Jjv4
            u7mC/pMJAUDBcrDsGRARwcV1hBM1gvGUApJCkALkkqJ6cajkIIIRVIb79Msw51qs9eWkBBJyXbrtdVqymxWcsJRgg8bred2PSyUA
            UbnJ8WxyMbQAK21ZiLrKR1CHTSChCWggmWZi9cXPjRZwz67D8+tJoKOi0OP2PO8OrlFBVZmPMhzlHw421zPG8W3oGRHJYNJwAAAC
            621vb3YAAABsbXZoZAAAAAAAAAAAAAAAAAAAA+gAAAAUAAEAAAEAAAAAAAAAAAAAAAABAAAAAAAAAAAAAAAAAAAAAQAAAAAAAAAA
            AAAAAAAAQAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAIAAAHVdHJhawAAAFx0a2hkAAAAAwAAAAAAAAAAAAAAAQAAAAAA
            AAAUAAAAAAAAAAAAAAABAQAAAAABAAAAAAAAAAAAAAAAAAAAAQAAAAAAAAAAAAAAAAAAQAAAAAAAAAAAAAAAAAAAJGVkdHMAAAAc
            ZWxzdAAAAAAAAAABAAAAFAAAAAAAAQAAAAABTW1kaWEAAAAgbWRoZAAAAAAAAAAAAAAAAAAAH0AAAACgVcQAAAAAAC1oZGxyAAAA
            AAAAAABzb3VuAAAAAAAAAAAAAAAAU291bmRIYW5kbGVyAAAAAPhtaW5mAAAAEHNtaGQAAAAAAAAAAAAAACRkaW5mAAAAHGRyZWYA
            AAAAAAAAAQAAAAx1cmwgAAAAAQAAALxzdGJsAAAAWHN0c2QAAAAAAAAAAQAAAEhhbGFjAAAAAAAAAAEAAAAAAAAAAAABABAAAAAA
            H0AAAAAAACRhbGFjAAAAAAAAEAAAECgKDgEAAAAAIAQAAfQAAAAfQAAAABhzdHRzAAAAAAAAAAEAAAABAAAAoAAAABxzdHNjAAAA
            AAAAAAEAAAABAAAAAQAAAAEAAAAUc3RzegAAAAAAAACyAAAAAQAAABRzdGNvAAAAAAAAAAEAAAAsAAAAonVkdGEAAACabWV0YQAA
            AAAAAAAhaGRscgAAAAAAAAAAbWRpcmFwcGwAAAAAAAAAAAAAAABtaWxzdAAAACWpdG9vAAAAHWRhdGEAAAABAAAAAExhdmY2Mi4x
            Mi4xMDEAAAAgdHJrbgAAABhkYXRhAAAAAAAAAAAAAAADAAwAAAAAACBkaXNrAAAAGGRhdGEAAAAAAAAAAAAAAAIAAwAA
            """
        }
    }
}
