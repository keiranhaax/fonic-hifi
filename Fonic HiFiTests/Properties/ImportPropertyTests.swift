@testable import Fonic_HiFi
import Foundation
import SwiftData
import XCTest

/// Import properties over generated files and sources.
final class ImportPropertyTests: XCTestCase {
    private struct WAVInput: CustomStringConvertible {
        let declaredSize: UInt32
        let fullSize: Int
        let keptBytes: Int
        let frames: Int

        var description: String {
            "frames \(frames) declared \(declaredSize) full \(fullSize) kept \(keptBytes)"
        }
    }

    /// P-IMP-10: the RIFF size decides a WAV's completeness only when it states one.
    /// 0 and 0xFFFFFFFF are unknown-length placeholders the decoder judges; a stated
    /// size below 4 or beyond the file is an incomplete payload; a file shorter than
    /// its 12-byte header is an incomplete header.
    func testRIFFSizeRejectsOnlyStatedSizesThatTheFileDoesNotHold() async throws {
        let directory = try makeTemporaryTestDirectory(named: "ImportPropertyTests", testCase: self)
        let detector = AudioFormatDetectionManager()
        var caseNumber = 0
        await forAll(cases: 60, { rng -> WAVInput in
            let frames = Int.random(in: 1 ... 8_820, using: &rng)
            let fullSize = makeValidPCMTestWAVData(frameCount: frames).count
            let exact = UInt32(fullSize - 8)
            let sizes: [UInt32] = [
                0, 0xFFFF_FFFF, exact, 1, 3, 4,
                UInt32.random(in: 4 ... exact, using: &rng),
                exact + UInt32.random(in: 1 ... 100_000, using: &rng),
            ]
            let kept: Int = switch Int.random(in: 0 ... 3, using: &rng) {
            case 0: Int.random(in: 1 ... 11, using: &rng)
            case 1: Int.random(in: 12 ... fullSize, using: &rng)
            default: fullSize
            }
            return WAVInput(declaredSize: sizes.pick(using: &rng), fullSize: fullSize, keptBytes: kept, frames: frames)
        }) { input in
            var wav = makeValidPCMTestWAVData(frameCount: input.frames)
            withUnsafeBytes(of: input.declaredSize.littleEndian) { wav.replaceSubrange(4 ..< 8, with: $0) }
            caseNumber += 1
            let url = directory.appendingPathComponent("case-\(caseNumber).wav")
            try wav.prefix(input.keptBytes).write(to: url)

            var reason: String?
            do {
                _ = try await detector.detectFormat(at: url)
            } catch let DetectionError.invalidFile(rejection) {
                reason = rejection
            } catch {
                reason = nil
            }

            let declared = UInt64(input.declaredSize)
            let fileSize = UInt64(input.keptBytes)
            if input.keptBytes < 12 {
                try require(reason == "Incomplete WAV header", "short file gave \(reason ?? "no header rejection")")
            } else if declared == 0 || declared == 0xFFFF_FFFF {
                try require(reason != "Incomplete WAV payload", "placeholder size judged incomplete")
            } else if declared < 4 || declared + 8 > fileSize {
                try require(reason == "Incomplete WAV payload", "stated size beyond the file gave \(reason ?? "acceptance")")
            } else {
                try require(reason != "Incomplete WAV payload", "a size the file holds was judged incomplete")
            }
        }
    }

    private struct ClaimInput: CustomStringConvertible {
        let existingTitle: String
        let importedTitle: String
        let existingDuration: TimeInterval
        let importedDuration: TimeInterval
        let managedFileMissing: Bool
        let newExtension: String

        var description: String {
            "titles \(existingTitle.debugDescription) -> \(importedTitle.debugDescription), durations \(existingDuration) -> " +
                "\(importedDuration), missing \(managedFileMissing), extension \(newExtension)"
        }
    }

    private static func metadata(_ url: URL, title: String, duration: TimeInterval, source: URL) -> TrackMetadata {
        TrackMetadata(
            url: url, title: title, artist: "Artist", album: "Album", audioFormat: "FLAC", duration: duration,
            sampleRate: 44_100, bitDepth: 16, channels: 2, isLossless: true, sourceURL: source
        )
    }

    /// P-ENR-05: each new import replaces the local-only name record for this source.
    @MainActor
    func testFolderNamesStayOutOfLookupTargetsAcrossReimports() async throws {
        let schema = Schema(versionedSchema: SchemaV5.self)
        for artistTagged in [false, true] {
            for albumTagged in [false, true] {
                let root = try makeTemporaryTestDirectory(named: "LocalNames", testCase: self)
                let picked = root.appendingPathComponent("Music")
                let folder = picked.appendingPathComponent("Folder Artist/Folder Album")
                try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
                let source = folder.appendingPathComponent("01 Song.flac")
                let container = try ModelContainer(for: schema, configurations: [ModelConfiguration(isStoredInMemoryOnly: true)])
                let actor = TrackDataActor(modelContainer: container)
                let processor = FileImportProcessor(
                    trackDataActor: actor,
                    metadataExtractor: MetadataExtractionService(formatDetectionService: AudioFormatDetectionManager()),
                    musicContainerURL: root.appendingPathComponent("Managed")
                )
                for (artist, album) in [(false, false), (artistTagged, albumTagged), (true, true)] {
                    var comments: [(String, String)] = []
                    if artist { comments.append(("ARTIST", "Tag Artist")) }
                    if album { comments.append(("ALBUM", "Tag Album")) }
                    let fixture = try TaggedAudioFixture.flac(comments: comments, testCase: self)
                    try FileManager.default.copyItem(at: fixture, to: source)
                    let results = await processor.processFiles(await processor.discoverAudioFiles(from: [picked]))
                    XCTAssertEqual(results.filter(\.succeeded).count, 1)
                    let targets = try await actor.metadataEnrichmentTargets()
                    XCTAssertFalse(targets.contains { $0.artist == "Folder Artist" || $0.title == "Folder Album" })
                    if artist && album {
                        XCTAssertTrue(targets.contains { $0.artist == "Tag Artist" && $0.title == "Tag Album" })
                    }
                    let context = ModelContext(container)
                    let records = try context.fetch(FetchDescriptor<MetadataEnrichmentState>())
                        .filter { $0.key.hasPrefix(TrackDataActor.locallyInferredNamesKeyPrefix) }
                    let expected = Set([artist ? nil : "artist", album ? nil : "album"].compactMap { $0 })
                    XCTAssertEqual(records.count, expected.isEmpty ? 0 : 1)
                    XCTAssertEqual(Set(records.flatMap { $0.sources.keys }), expected)
                    for track in try context.fetch(FetchDescriptor<Track>()) { context.delete(track) }
                    try context.save()
                    try FileManager.default.removeItem(at: source)
                }
            }
        }
    }

    /// P-IMP-07: every track keeps its managed name even if its copy goes missing.
    @MainActor
    func testImportsCannotReuseNamesOwnedByMissingTracks() async throws {
        let schema = Schema(versionedSchema: SchemaV5.self)
        await forAll(cases: 20, { rng in
            let name = ["Track", "Track 2", "01 Song", "Música", "A.B"].pick(using: &rng)
            return (name, Int.random(in: 2 ... 5, using: &rng), Bool.random(using: &rng))
        }) { input in
            let (name, count, loseEveryCopy) = input
            let managed = try makeTemporaryTestDirectory(named: "ManagedNames", testCase: self)
            let container = try ModelContainer(for: schema, configurations: [ModelConfiguration(isStoredInMemoryOnly: true)])
            let processor = FileImportProcessor(
                trackDataActor: TrackDataActor(modelContainer: container),
                metadataExtractor: MetadataExtractionService(formatDetectionService: AudioFormatDetectionManager()),
                musicContainerURL: managed
            )
            var owners: [UUID: URL] = [:]
            for index in 0 ..< count {
                let directory = try makeTemporaryTestDirectory(named: "SourceNames", testCase: self)
                let url = directory.appendingPathComponent(name).appendingPathExtension("wav")
                try makeValidPCMTestWAVData(frameCount: 4410 + index).write(to: url)
                let source = FileImportProcessor.DiscoveredAudioFile(originalURL: url, securityScopedBookmark: nil)
                let results = await processor.processFiles([source], maxConcurrentTasks: 1)
                try require(results.count == 1 && results[0].succeeded, "import failed at step \(index)")
                let tracks = try ModelContext(container).fetch(FetchDescriptor<Track>())
                try require(tracks.count == index + 1, "new recording replaced a track")
                try require(Set(tracks.map(\.fileName)).count == tracks.count, "managed name was reused")
                try require(tracks.allSatisfy { owners[$0.id] == nil || owners[$0.id] == $0.url }, "prior track moved")
                let added = try XCTUnwrap(tracks.first { owners[$0.id] == nil })
                let copy = added.url.standardizedFileURL
                try require(copy.deletingLastPathComponent().path == managed.standardizedFileURL.path, "copy outside test directory")
                try require(FileManager.default.fileExists(atPath: copy.path), "missing new copy")
                owners[added.id] = added.url
                if index == 0 || loseEveryCopy { try FileManager.default.removeItem(at: copy) }
            }
        }
    }

    /// P-IMP-04, P-IMP-05, P-IMP-06: reimporting a known source repairs the existing track
    /// exactly when its managed file is gone, the lengths are within 1 s and the titles agree
    /// (case-insensitive after trimming, either side may be empty). A repair points the same
    /// track at the new file under that file's name and extension; anything else is a
    /// duplicate that changes nothing, and no second track is ever created.
    func testReimportRepairsOnlyAMissingTrackWithTheSameRecording() async throws {
        let directory = try makeTemporaryTestDirectory(named: "ImportClaimProperty", testCase: self)
        let schema = Schema(versionedSchema: SchemaV5.self)
        var caseNumber = 0
        await forAll(cases: 120, { rng -> ClaimInput in
            let titles = ["Song", "song", " SONG ", "Song (Live)", "", "  "]
            let existingDuration = Double.random(in: 30 ... 400, using: &rng)
            let deltas: [TimeInterval] = [-2, -1.000_1, -1, -0.5, 0, 0.5, 1, 1.000_1, 2, Double.random(in: -3 ... 3, using: &rng)]
            return ClaimInput(
                existingTitle: titles.pick(using: &rng),
                importedTitle: titles.pick(using: &rng),
                existingDuration: existingDuration,
                importedDuration: existingDuration + deltas.pick(using: &rng),
                managedFileMissing: Bool.random(using: &rng),
                newExtension: ["flac", "FLAC", "m4a", "wav"].pick(using: &rng)
            )
        }) { input in
            caseNumber += 1
            let container = try ModelContainer(for: schema, configurations: [ModelConfiguration(isStoredInMemoryOnly: true)])
            let actor = TrackDataActor(modelContainer: container)
            let source = directory.appendingPathComponent("source-\(caseNumber).flac")
            let oldURL = directory.appendingPathComponent("managed-\(caseNumber).flac")
            let newURL = directory.appendingPathComponent("managed-\(caseNumber)-copy.\(input.newExtension)")
            try Data([1, 2, 3]).write(to: oldURL)
            let first = try await actor.claimImportedTrack(
                from: Self.metadata(oldURL, title: input.existingTitle, duration: input.existingDuration, source: source)
            )
            guard case .created = first else { throw PropertyViolation(description: "first import gave \(first)") }
            let storedTitle = try ModelContext(container).fetch(FetchDescriptor<Track>()).first?.title ?? ""
            if input.managedFileMissing { try FileManager.default.removeItem(at: oldURL) }

            let result = try await actor.claimImportedTrack(
                from: Self.metadata(newURL, title: input.importedTitle, duration: input.importedDuration, source: source)
            )

            let existing = storedTitle.trimmingCharacters(in: .whitespacesAndNewlines)
            let imported = input.importedTitle.trimmingCharacters(in: .whitespacesAndNewlines)
            let titlesAgree = existing.isEmpty || imported.isEmpty || existing.caseInsensitiveCompare(imported) == .orderedSame
            let shouldRepair = input.managedFileMissing && abs(input.existingDuration - input.importedDuration) <= 1 && titlesAgree
            let tracks = try ModelContext(container).fetch(FetchDescriptor<Track>())
            try require(tracks.count == 1, "\(tracks.count) tracks after a reimport")
            let track = tracks[0]
            switch result {
            case .repaired:
                try require(shouldRepair, "repaired a track that should stay a duplicate")
                try require(track.url.standardizedFileURL == newURL.standardizedFileURL, "repaired track points at \(track.url)")
                try require(
                    track.fileName == newURL.deletingPathExtension().lastPathComponent
                        && track.fileExtension == newURL.pathExtension.lowercased(),
                    "repaired name \(track.fileName).\(track.fileExtension)"
                )
                try require(track.unavailableCheckCount == 0 && track.unavailableSince == nil, "availability not reset")
            case .duplicate:
                try require(!shouldRepair, "a missing matching track was not repaired")
                try require(track.url.standardizedFileURL == oldURL.standardizedFileURL, "a duplicate moved the track")
            case .created:
                throw PropertyViolation(description: "a known source created a new track")
            }
        }
    }

    private struct CopyInput: CustomStringConvertible {
        let size: Int
        let chunk: Int
        let allowsClone: Bool
        let cancelAfterChunks: Int?

        var description: String {
            "size \(size) chunk \(chunk) clone \(allowsClone) cancel after \(cancelAfterChunks.map(String.init) ?? "never")"
        }
    }

    /// P-IMP-09: the managed copy preserves the bytes exactly for any size and block size,
    /// keeps the source's modification date and reports monotone progress that ends at the
    /// file size; a copy cancelled after any block throws and leaves no destination file.
    func testCopyPreservesBytesAndDatesAndACancelledCopyLeavesNothing() async throws {
        let directory = try makeTemporaryTestDirectory(named: "CopyProperty", testCase: self)
        var caseNumber = 0
        var cancelledCases = 0
        await forAll(cases: 80, { rng -> CopyInput in
            let chunk = [4_096, 8_192, 16_384, 65_536].pick(using: &rng)
            let sizes = [0, 1, chunk - 1, chunk, chunk + 1, 3 * chunk, 5 * chunk, Int.random(in: 2 * chunk ... 200_000, using: &rng)]
            let size = sizes.pick(using: &rng)
            let blocks = (size + chunk - 1) / chunk
            let cancels = blocks > 1 && Int.random(in: 0 ... 3, using: &rng) > 0
            return CopyInput(
                size: size,
                chunk: chunk,
                allowsClone: !cancels && Bool.random(using: &rng),
                cancelAfterChunks: cancels ? Int.random(in: 1 ..< blocks, using: &rng) : nil
            )
        }) { input in
            caseNumber += 1
            let source = directory.appendingPathComponent("source-\(caseNumber).bin")
            let destination = directory.appendingPathComponent("copy-\(caseNumber).bin")
            let payload = Data((0 ..< input.size).map { UInt8(truncatingIfNeeded: $0 &* 31 &+ caseNumber) })
            try payload.write(to: source)
            let modified = Date(timeIntervalSince1970: 1_000_000_000 + Double(caseNumber * 3_600))
            try FileManager.default.setAttributes([.modificationDate: modified], ofItemAtPath: source.path)

            // copyfile may use larger blocks than requested, so a planned cancellation
            // counts only when the copy reported that many blocks first.
            let copy = Task { () -> (reported: [Int], cancelled: Bool, error: (any Error)?) in
                var reported: [Int] = []
                var cancelled = false
                do {
                    try FileImportProcessor.copyFileContents(
                        from: source, to: destination, chunkSize: input.chunk, allowsClone: input.allowsClone
                    ) { copied in
                        reported.append(copied)
                        if reported.count == input.cancelAfterChunks {
                            cancelled = true
                            withUnsafeCurrentTask { $0?.cancel() }
                        }
                    }
                    return (reported, cancelled, nil)
                } catch {
                    return (reported, cancelled, error)
                }
            }
            let (reported, cancelled, error) = await copy.value

            if cancelled {
                cancelledCases += 1
                try require(error is CancellationError, "a cancelled copy ended with \(String(describing: error))")
                try require(!FileManager.default.fileExists(atPath: destination.path), "a cancelled copy left its destination")
                return
            }
            if let error { throw error }
            try require(try Data(contentsOf: destination) == payload, "copied bytes differ")
            let copiedDate = try FileManager.default.attributesOfItem(atPath: destination.path)[.modificationDate] as? Date
            try require(abs((copiedDate ?? .distantPast).timeIntervalSince(modified)) < 1, "modification date \(String(describing: copiedDate))")
            try require(zip(reported, reported.dropFirst()).allSatisfy { $0 < $1 }, "progress not increasing: \(reported)")
            if !input.allowsClone, input.size > 0 {
                try require(reported.last == input.size, "progress ended at \(reported.last ?? -1) of \(input.size)")
            }
        }
        XCTAssertGreaterThanOrEqual(cancelledCases, 10, "only \(cancelledCases) of 80 cases cancelled mid-copy")
    }

    /// P-IMP-08, checked over every combination: a cancelled copy quits at any step; a data
    /// error quits (so a failed write is never retried); an attribute error skips that
    /// attribute; every other status continues.
    func testCopyStatusActionOverEveryStepStageAndCancellation() {
        let steps = [COPYFILE_RECURSE_FILE, COPYFILE_RECURSE_DIR, COPYFILE_RECURSE_DIR_CLEANUP, COPYFILE_COPY_DATA, COPYFILE_COPY_XATTR]
        let stages = [COPYFILE_START, COPYFILE_FINISH, COPYFILE_ERR, COPYFILE_PROGRESS]
        for step in steps {
            for stage in stages {
                for cancelled in [false, true] {
                    let expected: Int32 = if cancelled {
                        COPYFILE_QUIT
                    } else if stage != COPYFILE_ERR {
                        COPYFILE_CONTINUE
                    } else {
                        step == COPYFILE_COPY_DATA ? COPYFILE_QUIT : COPYFILE_SKIP
                    }
                    XCTAssertEqual(
                        FileImportProcessor.copyStatusAction(what: step, stage: stage, isCancelled: cancelled),
                        expected,
                        "step \(step) stage \(stage) cancelled \(cancelled)"
                    )
                }
            }
        }
    }

    /// PRIV-FORMAT-1, checked over every letter-case spelling of every supported extension:
    /// each resolves to a format and counts as supported; an unsupported extension resolves to
    /// no supported format.
    func testEverySupportedExtensionResolvesInAnyLetterCase() {
        func spellings(_ value: String) -> [String] {
            value.reduce([""]) { prefixes, character in
                prefixes.flatMap { [$0 + String(character).lowercased(), $0 + String(character).uppercased()] }
            }
        }
        for ext in AudioFormat.supportedExtensions {
            for spelling in Set(spellings(ext)) {
                let url = URL(fileURLWithPath: "/fixture/track.\(spelling)")
                XCTAssertNotNil(AudioFormat.from(url: url), spelling)
                XCTAssertTrue(AudioFormat.isSupportedFileExtension(spelling), spelling)
            }
        }
        for ext in ["ogg", "opus", "wma", "txt", "", "flac2", "mp4"] {
            XCTAssertFalse(AudioFormat.isSupportedFileExtension(ext), ext)
        }
    }
}
