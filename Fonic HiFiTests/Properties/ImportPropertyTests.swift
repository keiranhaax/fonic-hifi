import Combine
@testable import Fonic_HiFi
import Foundation
import SwiftData
import Synchronization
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

    // MARK: - P-IMP-01

    private struct AccountingInput: CustomStringConvertible {
        let freshCount: Int
        let duplicateCount: Int
        let damagedCount: Int
        let missingSelectionCount: Int
        let nonAudioCount: Int
        let concurrency: Int

        var description: String {
            "fresh=\(freshCount) dup=\(duplicateCount) damaged=\(damagedCount) " +
                "missing=\(missingSelectionCount) nonAudio=\(nonAudioCount) conc=\(concurrency)"
        }
    }

    /// P-IMP-01: every discovered item is accounted for as imported, duplicate or failed:
    /// processed ends equal to discovered total, failed equals the error count, and
    /// discovery failures are never reported as "no audio found".
    @MainActor
    func testEveryDiscoveredItemIsAccountedForAndDiscoveryFailuresNeverReportNoAudio() async throws {
        let schema = Schema(versionedSchema: SchemaV5.self)
        let rates = PropertyHitRates(
            ["emptyOnly", "discoveryFailureOnly", "mixedBuckets", "duplicatesPresent"],
            minimumShare: 0.12
        )
        await forAll(cases: 28, { rng -> AccountingInput in
            let concurrency = Int.random(in: 1 ... 3, using: &rng)
            switch Int.random(in: 0 ... 4, using: &rng) {
            case 0:
                return AccountingInput(
                    freshCount: 0, duplicateCount: 0, damagedCount: 0,
                    missingSelectionCount: 0, nonAudioCount: Int.random(in: 0 ... 2, using: &rng),
                    concurrency: concurrency
                )
            case 1:
                return AccountingInput(
                    freshCount: 0, duplicateCount: 0, damagedCount: 0,
                    missingSelectionCount: Int.random(in: 1 ... 3, using: &rng),
                    nonAudioCount: Int.random(in: 0 ... 1, using: &rng),
                    concurrency: concurrency
                )
            case 2:
                return AccountingInput(
                    freshCount: Int.random(in: 1 ... 3, using: &rng),
                    duplicateCount: Int.random(in: 1 ... 2, using: &rng),
                    damagedCount: Int.random(in: 1 ... 2, using: &rng),
                    missingSelectionCount: Int.random(in: 0 ... 2, using: &rng),
                    nonAudioCount: Int.random(in: 0 ... 2, using: &rng),
                    concurrency: concurrency
                )
            default:
                return AccountingInput(
                    freshCount: Int.random(in: 0 ... 3, using: &rng),
                    duplicateCount: Int.random(in: 0 ... 2, using: &rng),
                    damagedCount: Int.random(in: 0 ... 2, using: &rng),
                    missingSelectionCount: Int.random(in: 0 ... 2, using: &rng),
                    nonAudioCount: Int.random(in: 0 ... 2, using: &rng),
                    concurrency: concurrency
                )
            }
        }) { input in
            rates.beginCase()
            let discoveredTotal = input.freshCount + input.duplicateCount + input.damagedCount
            rates.hit("emptyOnly", when: discoveredTotal == 0 && input.missingSelectionCount == 0)
            rates.hit("discoveryFailureOnly", when: discoveredTotal == 0 && input.missingSelectionCount > 0)
            rates.hit("mixedBuckets", when: input.freshCount > 0 && input.duplicateCount > 0 && input.damagedCount > 0)
            rates.hit("duplicatesPresent", when: input.duplicateCount > 0)

            let root = try makeImportTempDirectory(prefix: "imp01-prop")
            defer { try? FileManager.default.removeItem(at: root) }
            let managed = root.appendingPathComponent("Managed", isDirectory: true)
            let picked = root.appendingPathComponent("Picked", isDirectory: true)
            try FileManager.default.createDirectory(at: managed, withIntermediateDirectories: true)
            try FileManager.default.createDirectory(at: picked, withIntermediateDirectories: true)

            let container = try ModelContainer(for: schema, configurations: [ModelConfiguration(isStoredInMemoryOnly: true)])
            let actor = TrackDataActor(modelContainer: container)
            let extractor = MetadataExtractionService(formatDetectionService: AudioFormatDetectionManager())

            var duplicateURLs: [URL] = []
            for idx in 0 ..< input.duplicateCount {
                let url = picked.appendingPathComponent("dup-\(idx).wav")
                try makeValidPCMTestWAVData(frameCount: 4_410 + idx * 100).write(to: url)
                duplicateURLs.append(url)
            }
            if !duplicateURLs.isEmpty {
                let seedProcessor = FileImportProcessor(
                    trackDataActor: actor, metadataExtractor: extractor, musicContainerURL: managed
                )
                let seedService = LibraryImportService(fileProcessor: seedProcessor, fileProcessingConcurrency: 1)
                await seedService.executeImportPipeline(urls: duplicateURLs)
            }

            for idx in 0 ..< input.freshCount {
                let url = picked.appendingPathComponent("fresh-\(idx).wav")
                try makeValidPCMTestWAVData(frameCount: 5_000 + idx * 100).write(to: url)
            }
            for idx in 0 ..< input.damagedCount {
                let url = picked.appendingPathComponent("damaged-\(idx).wav")
                try makeValidPCMTestWAVData(frameCount: 4_410).prefix(100).write(to: url)
            }
            for idx in 0 ..< input.nonAudioCount {
                let url = picked.appendingPathComponent("notes-\(idx).txt")
                try Data("readme".utf8).write(to: url)
            }

            var selection: [URL] = [picked]
            for idx in 0 ..< input.missingSelectionCount {
                selection.append(root.appendingPathComponent("missing-\(idx).wav"))
            }

            let processor = FileImportProcessor(
                trackDataActor: actor, metadataExtractor: extractor, musicContainerURL: managed
            )
            let service = LibraryImportService(
                fileProcessor: processor, fileProcessingConcurrency: input.concurrency
            )
            await service.executeImportPipeline(urls: selection)

            let expectedFailed = input.damagedCount + input.missingSelectionCount
            try require(service.totalFiles == discoveredTotal, "totalFiles \(service.totalFiles) != \(discoveredTotal)")
            try require(service.filesProcessed == service.totalFiles, "processed \(service.filesProcessed) != total \(service.totalFiles)")
            try require(service.importErrors.count == expectedFailed, "errors \(service.importErrors.count) != \(expectedFailed)")
            try require(service.importedTrackCount == input.freshCount, "importedTrackCount \(service.importedTrackCount) != \(input.freshCount)")

            if discoveredTotal == 0, input.missingSelectionCount == 0 {
                guard case .noFilesFound = service.importOutcome else {
                    throw PropertyViolation(description: "empty folder gave \(service.importOutcome)")
                }
                try require(!service.isImportComplete, "empty import marked complete")
            } else if discoveredTotal == 0, input.missingSelectionCount > 0 {
                guard case let .completed(_, imported, skipped, failed) = service.importOutcome else {
                    throw PropertyViolation(description: "discovery failure reported \(service.importOutcome) instead of completed")
                }
                try require(imported == 0 && skipped == 0 && failed == input.missingSelectionCount, "discovery failure counts wrong")
            } else {
                guard case let .completed(_, imported, skipped, failed) = service.importOutcome else {
                    throw PropertyViolation(description: "non-empty import gave \(service.importOutcome)")
                }
                try require(imported == input.freshCount, "outcome imported \(imported) != \(input.freshCount)")
                try require(skipped == input.duplicateCount, "outcome skipped \(skipped) != \(input.duplicateCount)")
                try require(failed == expectedFailed, "outcome failed \(failed) != \(expectedFailed)")
                try require(
                    imported + skipped + (failed - input.missingSelectionCount) == discoveredTotal,
                    "buckets do not sum to discovered total"
                )
            }
        }
        rates.assertReached()
    }

    // MARK: - P-IMP-02

    private struct ProgressThrottleInput: CustomStringConvertible {
        let fastPrefixCount: Int
        let hasSlowTrailingFile: Bool
        let trailingCount: Int
        let intervalMs: Int

        var description: String {
            "fast=\(fastPrefixCount) slow=\(hasSlowTrailingFile) trailing=\(trailingCount) intervalMs=\(intervalMs)"
        }
    }

    /// P-IMP-02: a throttled progress update never leaves the published count behind:
    /// a stalled file still gets the trailing publish for earlier completions, and the
    /// final publish always delivers the exact total.
    @MainActor
    func testThrottledProgressAlwaysCatchesUpAndPublishesFinalCount() async throws {
        let schema = Schema(versionedSchema: SchemaV5.self)
        let rates = PropertyHitRates(["trailingCatchUpWhileBlocked", "longThrottleFinalFlush"], minimumShare: 0.2)
        await forAll(cases: 18, { rng -> ProgressThrottleInput in
            let hasSlow = Bool.random(using: &rng)
            return ProgressThrottleInput(
                fastPrefixCount: Int.random(in: 1 ... 3, using: &rng),
                hasSlowTrailingFile: hasSlow,
                trailingCount: Int.random(in: 0 ... 2, using: &rng),
                intervalMs: hasSlow ? [15, 30].pick(using: &rng) : [25, 60_000].pick(using: &rng)
            )
        }) { input in
            rates.beginCase()
            rates.hit("trailingCatchUpWhileBlocked", when: input.hasSlowTrailingFile)
            rates.hit("longThrottleFinalFlush", when: !input.hasSlowTrailingFile)

            let root = try makeImportTempDirectory(prefix: "imp02-prop")
            defer { try? FileManager.default.removeItem(at: root) }
            let managed = root.appendingPathComponent("Managed", isDirectory: true)
            let sources = root.appendingPathComponent("Sources", isDirectory: true)
            try FileManager.default.createDirectory(at: managed, withIntermediateDirectories: true)
            try FileManager.default.createDirectory(at: sources, withIntermediateDirectories: true)

            let totalCount = input.fastPrefixCount + (input.hasSlowTrailingFile ? 1 : 0) + input.trailingCount
            var urls: [URL] = []
            for idx in 0 ..< totalCount {
                let name = String(format: "track-%02d.wav", idx)
                let url = sources.appendingPathComponent(name)
                try makeValidPCMTestWAVData(frameCount: 4_410 + idx * 50).write(to: url)
                urls.append(url)
            }

            let container = try ModelContainer(for: schema, configurations: [ModelConfiguration(isStoredInMemoryOnly: true)])
            let actor = TrackDataActor(modelContainer: container)
            let gate = ImportPropertyGate()
            let blockFileName = input.hasSlowTrailingFile ? String(format: "track-%02d.wav", input.fastPrefixCount) : nil
            let extractor = ImportGatingExtractor(
                underlying: MetadataExtractionService(formatDetectionService: AudioFormatDetectionManager()),
                blockSourceFileName: blockFileName,
                gate: gate,
                inFlightCounter: InFlightCounter()
            )
            let processor = FileImportProcessor(
                trackDataActor: actor, metadataExtractor: extractor, musicContainerURL: managed
            )
            let service = LibraryImportService(
                fileProcessor: processor,
                fileProcessingConcurrency: 1,
                progressPublishInterval: .milliseconds(input.intervalMs)
            )

            var publishedProcessed: [Int] = []
            let cancellable = service.$filesProcessed.sink { value in
                publishedProcessed.append(value)
            }
            defer { cancellable.cancel() }

            if input.hasSlowTrailingFile {
                service.importFiles(from: urls)
                do {
                    try await gate.waitUntilArrived()
                } catch {
                    await gate.release()
                    service.cancelImport()
                    throw error
                }
                // While blocked on the slow file, the trailing timer must publish `fastPrefixCount`.
                let deadline = ContinuousClock.now + .seconds(2)
                while service.filesProcessed < input.fastPrefixCount, ContinuousClock.now < deadline {
                    try await Task.sleep(for: .milliseconds(5))
                }
                let midProcessed = service.filesProcessed
                let stillImporting = service.isImporting
                await gate.release()
                try await waitUntilImportIdle(service)
                try require(stillImporting, "import already ended while slow file was gated")
                try require(
                    midProcessed == input.fastPrefixCount,
                    "throttled progress stayed behind at \(midProcessed), expected \(input.fastPrefixCount)"
                )
            } else {
                await service.executeImportPipeline(urls: urls)
            }

            try require(service.totalFiles == totalCount, "totalFiles \(service.totalFiles) != \(totalCount)")
            try require(service.filesProcessed == totalCount, "final filesProcessed \(service.filesProcessed) != \(totalCount)")
            try require(service.importProgress == 1.0, "final importProgress \(service.importProgress) != 1.0")
            try require(publishedProcessed.last == totalCount, "last published count \(publishedProcessed.last ?? -1) != \(totalCount)")
            try require(
                zip(publishedProcessed, publishedProcessed.dropFirst()).allSatisfy { $0 <= $1 },
                "published progress was not monotone: \(publishedProcessed)"
            )
        }
        rates.assertReached()
    }

    // MARK: - P-IMP-03

    private enum InvalidationScenario: CustomStringConvertible {
        case fresh(count: Int)
        case repair(count: Int)
        case duplicateOnly(count: Int)
        case failedOnly(count: Int)
        case noAudio
        case cancelledMidImport(savedBeforeCancel: Int)

        var description: String {
            switch self {
            case let .fresh(n): "fresh(\(n))"
            case let .repair(n): "repair(\(n))"
            case let .duplicateOnly(n): "duplicateOnly(\(n))"
            case let .failedOnly(n): "failedOnly(\(n))"
            case .noAudio: "noAudio"
            case let .cancelledMidImport(n): "cancelled(saved=\(n))"
            }
        }
    }

    /// P-IMP-03: the library is invalidated whenever an import saved or repaired anything,
    /// including a cancelled import once it has joined its producers, and never when nothing changed.
    @MainActor
    func testLibraryInvalidatesWheneverImportSavesRepairsOrCancels() async throws {
        let schema = Schema(versionedSchema: SchemaV5.self)
        let rates = PropertyHitRates(
            ["fresh", "repair", "duplicateOnly", "failedOnly", "noAudio", "cancelledMidImport"],
            minimumShare: 0.1
        )
        await forAll(cases: 30, { rng -> InvalidationScenario in
            switch Int.random(in: 0 ... 5, using: &rng) {
            case 0: .fresh(count: Int.random(in: 1 ... 3, using: &rng))
            case 1: .repair(count: Int.random(in: 1 ... 2, using: &rng))
            case 2: .duplicateOnly(count: Int.random(in: 1 ... 3, using: &rng))
            case 3: .failedOnly(count: Int.random(in: 1 ... 2, using: &rng))
            case 4: .noAudio
            default: .cancelledMidImport(savedBeforeCancel: Int.random(in: 0 ... 2, using: &rng))
            }
        }) { input in
            rates.beginCase()
            let root = try makeImportTempDirectory(prefix: "imp03-prop")
            defer { try? FileManager.default.removeItem(at: root) }
            let managed = root.appendingPathComponent("Managed", isDirectory: true)
            let sources = root.appendingPathComponent("Sources", isDirectory: true)
            try FileManager.default.createDirectory(at: managed, withIntermediateDirectories: true)
            try FileManager.default.createDirectory(at: sources, withIntermediateDirectories: true)

            let container = try ModelContainer(for: schema, configurations: [ModelConfiguration(isStoredInMemoryOnly: true)])
            let actor = TrackDataActor(modelContainer: container)
            let baseExtractor = MetadataExtractionService(formatDetectionService: AudioFormatDetectionManager())

            var invalidations = 0
            let inFlightWorkers = InFlightCounter()
            var inFlightAtInvalidation: [Int] = []

            switch input {
            case let .fresh(count):
                rates.hit("fresh")
                var urls: [URL] = []
                for idx in 0 ..< count {
                    let url = sources.appendingPathComponent("fresh-\(idx).wav")
                    try makeValidPCMTestWAVData(frameCount: 4_410 + idx * 80).write(to: url)
                    urls.append(url)
                }
                let processor = FileImportProcessor(
                    trackDataActor: actor, metadataExtractor: baseExtractor, musicContainerURL: managed
                )
                let service = LibraryImportService(fileProcessor: processor) {
                    invalidations += 1
                }
                await service.executeImportPipeline(urls: urls)
                try require(invalidations == 1, "fresh import invalidated \(invalidations) times")

            case let .repair(count):
                rates.hit("repair")
                var urls: [URL] = []
                for idx in 0 ..< count {
                    let url = sources.appendingPathComponent("repair-\(idx).wav")
                    try makeValidPCMTestWAVData(frameCount: 4_410 + idx * 80).write(to: url)
                    urls.append(url)
                }
                let seedProcessor = FileImportProcessor(
                    trackDataActor: actor, metadataExtractor: baseExtractor, musicContainerURL: managed
                )
                await LibraryImportService(fileProcessor: seedProcessor).executeImportPipeline(urls: urls)
                let seededTracks = try ModelContext(container).fetch(FetchDescriptor<Track>())
                for track in seededTracks {
                    try FileManager.default.removeItem(at: track.url)
                }

                let repairProcessor = FileImportProcessor(
                    trackDataActor: actor, metadataExtractor: baseExtractor, musicContainerURL: managed
                )
                let service = LibraryImportService(fileProcessor: repairProcessor) {
                    invalidations += 1
                }
                await service.executeImportPipeline(urls: urls)
                try require(invalidations == 1, "repair import invalidated \(invalidations) times")

            case let .duplicateOnly(count):
                rates.hit("duplicateOnly")
                var urls: [URL] = []
                for idx in 0 ..< count {
                    let url = sources.appendingPathComponent("dup-\(idx).wav")
                    try makeValidPCMTestWAVData(frameCount: 4_410 + idx * 80).write(to: url)
                    urls.append(url)
                }
                let seedProcessor = FileImportProcessor(
                    trackDataActor: actor, metadataExtractor: baseExtractor, musicContainerURL: managed
                )
                await LibraryImportService(fileProcessor: seedProcessor).executeImportPipeline(urls: urls)

                let dupProcessor = FileImportProcessor(
                    trackDataActor: actor, metadataExtractor: baseExtractor, musicContainerURL: managed
                )
                let service = LibraryImportService(fileProcessor: dupProcessor) {
                    invalidations += 1
                }
                await service.executeImportPipeline(urls: urls)
                try require(invalidations == 0, "duplicate-only import invalidated \(invalidations) times")

            case let .failedOnly(count):
                rates.hit("failedOnly")
                var urls: [URL] = []
                for idx in 0 ..< count {
                    let url = sources.appendingPathComponent("bad-\(idx).wav")
                    try makeValidPCMTestWAVData(frameCount: 4_410).prefix(100).write(to: url)
                    urls.append(url)
                }
                let processor = FileImportProcessor(
                    trackDataActor: actor, metadataExtractor: baseExtractor, musicContainerURL: managed
                )
                let service = LibraryImportService(fileProcessor: processor) {
                    invalidations += 1
                }
                await service.executeImportPipeline(urls: urls)
                try require(invalidations == 0, "failed-only import invalidated \(invalidations) times")

            case .noAudio:
                rates.hit("noAudio")
                try Data("hello".utf8).write(to: sources.appendingPathComponent("notes.txt"))
                let processor = FileImportProcessor(
                    trackDataActor: actor, metadataExtractor: baseExtractor, musicContainerURL: managed
                )
                let service = LibraryImportService(fileProcessor: processor) {
                    invalidations += 1
                }
                await service.executeImportPipeline(urls: [sources])
                try require(invalidations == 0, "no-audio import invalidated \(invalidations) times")

            case let .cancelledMidImport(savedBeforeCancel):
                rates.hit("cancelledMidImport")
                let total = savedBeforeCancel + 2
                var urls: [URL] = []
                for idx in 0 ..< total {
                    let name = String(format: "cancel-%02d.wav", idx)
                    let url = sources.appendingPathComponent(name)
                    try makeValidPCMTestWAVData(frameCount: 4_410 + idx * 80).write(to: url)
                    urls.append(url)
                }
                let gate = ImportPropertyGate()
                let blockFileName = String(format: "cancel-%02d.wav", savedBeforeCancel)
                let extractor = ImportGatingExtractor(
                    underlying: baseExtractor,
                    blockSourceFileName: blockFileName,
                    gate: gate,
                    inFlightCounter: inFlightWorkers
                )
                let processor = FileImportProcessor(
                    trackDataActor: actor, metadataExtractor: extractor, musicContainerURL: managed
                )
                let service = LibraryImportService(fileProcessor: processor, fileProcessingConcurrency: 1) {
                    invalidations += 1
                    inFlightAtInvalidation.append(inFlightWorkers.current)
                }
                service.importFiles(from: urls)
                do {
                    try await gate.waitUntilArrived()
                } catch {
                    await gate.release()
                    service.cancelImport()
                    throw error
                }
                service.cancelImport()
                await gate.release()
                try await waitUntilImportIdle(service)

                guard case .cancelled = service.importOutcome else {
                    throw PropertyViolation(description: "cancelled import ended with \(service.importOutcome)")
                }
                try require(invalidations == 1, "cancelled import invalidated \(invalidations) times")
                try require(
                    inFlightAtInvalidation == [0],
                    "invalidation ran before producers drained: inFlight=\(inFlightAtInvalidation)"
                )
            }
        }
        rates.assertReached()
    }

    // MARK: - P-IMP-11

    private enum ErrorKindSample: CustomStringConvertible {
        case ubiquitous(isTimedOut: Bool)
        case readOnly
        case detection(Int)
        case metadata(Int)
        case trackData(Int)
        case posix(Int)
        case cocoa(Int)
        case unknown

        var description: String {
            switch self {
            case let .ubiquitous(timedOut): "ubiquitous(timedOut=\(timedOut))"
            case .readOnly: "readOnly"
            case let .detection(variant): "detection(\(variant))"
            case let .metadata(variant): "metadata(\(variant))"
            case let .trackData(variant): "trackData(\(variant))"
            case let .posix(variant): "posix(\(variant))"
            case let .cocoa(variant): "cocoa(\(variant))"
            case .unknown: "unknown"
            }
        }
    }

    /// P-IMP-11: every import error maps to exactly one localized reason chosen by error kind,
    /// and no reason leaks developer text (staging names, raw paths, or raw descriptions).
    @MainActor
    func testImportFailureReasonMapsByErrorKindWithoutLeakingDeveloperText() async throws {
        let rates = PropertyHitRates(
            ["ubiquitous", "readOnly", "detection", "metadata", "trackData", "posix", "cocoa", "unknown"],
            minimumShare: 0.08
        )
        await forAll(cases: 180, { rng -> (kind: ErrorKindSample, id: UUID) in
            let id = UUID.random(using: &rng)
            let kind: ErrorKindSample = switch Int.random(in: 0 ... 7, using: &rng) {
            case 0: .ubiquitous(isTimedOut: Bool.random(using: &rng))
            case 1: .readOnly
            case 2: .detection(Int.random(in: 0 ... 6, using: &rng))
            case 3: .metadata(Int.random(in: 0 ... 4, using: &rng))
            case 4: .trackData(Int.random(in: 0 ... 6, using: &rng))
            case 5: .posix(Int.random(in: 0 ... 5, using: &rng))
            case 6: .cocoa(Int.random(in: 0 ... 5, using: &rng))
            default: .unknown
            }
            return (kind, id)
        }) { input in
            rates.beginCase()
            let sentinel = "DEV_INTERNAL_\(input.id.uuidString)"
            let stagedName = ImportStagingName.stagedFileName(for: "Song-\(input.id.uuidString.prefix(4)).wav", id: input.id)
            let stagedURL = URL(filePath: "/var/mobile/Containers/Data/Application/\(input.id.uuidString)/Documents/Music/\(stagedName)")
            let leaky = LeakyDeveloperError(message: "\(sentinel) at \(stagedURL.path)")

            let error: any Error
            let expected: String

            switch input.kind {
            case let .ubiquitous(isTimedOut):
                rates.hit("ubiquitous")
                let err: FileImportProcessor.UbiquitousDownloadError = isTimedOut ? .timedOut : .stalled
                error = err
                expected = err.errorDescription ?? ImportFailureText.generic

            case .readOnly:
                rates.hit("readOnly")
                error = DataMutationError.readOnly
                expected = DataMutationError.readOnly.errorDescription ?? ImportFailureText.generic

            case let .detection(variant):
                rates.hit("detection")
                switch variant {
                case 0: error = DetectionError.fileNotFound(stagedURL); expected = ImportFailureText.notFound
                case 1: error = DetectionError.accessDenied(stagedURL); expected = ImportFailureText.noPermission
                case 2: error = DetectionError.unknownFormat(stagedURL); expected = ImportFailureText.unsupported
                case 3: error = DetectionError.invalidFile(reason: "\(sentinel) \(stagedName)"); expected = ImportFailureText.damaged
                case 4: error = DetectionError.timeout; expected = ImportFailureText.timedOut
                case 5: error = DetectionError.assetLoadingFailed(leaky); expected = ImportFailureText.undecodable
                default: error = DetectionError.metadataExtractionFailed(reason: "\(sentinel) \(stagedName)"); expected = ImportFailureText.undecodable
                }

            case let .metadata(variant):
                rates.hit("metadata")
                switch variant {
                case 0: error = MetadataExtractionError.fileNotFound(stagedURL); expected = ImportFailureText.notFound
                case 1: error = MetadataExtractionError.fileNotAccessible(stagedURL); expected = ImportFailureText.noPermission
                case 2: error = MetadataExtractionError.noAudioTrack(stagedURL); expected = ImportFailureText.noAudio
                case 3: error = MetadataExtractionError.invalidFormat(stagedURL); expected = ImportFailureText.undecodable
                default: error = MetadataExtractionError.extractionFailed(stagedURL, leaky); expected = ImportFailureText.unreadableDetails
                }

            case let .trackData(variant):
                rates.hit("trackData")
                switch variant {
                case 0: error = TrackDataError.trackUUIDNotFound(input.id)
                case 1: error = TrackDataError.saveFailed(leaky)
                case 2: error = TrackDataError.fetchFailed(leaky)
                case 3: error = TrackDataError.updateFailed(leaky)
                case 4: error = TrackDataError.cleanupFailed(leaky)
                case 5: error = TrackDataError.deleteFailed(leaky)
                default: error = TrackDataError.insertFailed(leaky)
                }
                expected = ImportFailureText.notSaved

            case let .posix(variant):
                rates.hit("posix")
                switch variant {
                case 0: error = POSIXError(.ENOSPC); expected = ImportFailureText.outOfSpace
                case 1: error = POSIXError(.EDQUOT); expected = ImportFailureText.outOfSpace
                case 2: error = POSIXError(.EACCES); expected = ImportFailureText.noPermission
                case 3: error = POSIXError(.EPERM); expected = ImportFailureText.noPermission
                case 4: error = POSIXError(.ENOENT); expected = ImportFailureText.notFound
                default: error = POSIXError(.EIO); expected = ImportFailureText.notCopied
                }

            case let .cocoa(variant):
                rates.hit("cocoa")
                switch variant {
                case 0: error = CocoaError(.fileWriteOutOfSpace); expected = ImportFailureText.outOfSpace
                case 1: error = CocoaError(.fileReadNoPermission); expected = ImportFailureText.noPermission
                case 2: error = CocoaError(.fileWriteNoPermission); expected = ImportFailureText.noPermission
                case 3: error = CocoaError(.fileReadNoSuchFile); expected = ImportFailureText.notFound
                case 4: error = CocoaError(.fileNoSuchFile); expected = ImportFailureText.notFound
                default: error = CocoaError(.fileReadCorruptFile); expected = ImportFailureText.notCopied
                }

            case .unknown:
                rates.hit("unknown")
                error = leaky
                expected = ImportFailureText.generic
            }

            let actual = FileImportProcessor.importFailureReason(for: error)
            try require(actual == expected, "mapped \(input.kind) to \(actual.debugDescription), expected \(expected.debugDescription)")
            try require(!actual.isEmpty && !actual.contains("\n"), "reason must be a single non-empty line: \(actual.debugDescription)")
            try require(!actual.contains(ImportStagingName.prefix), "reason leaked staging prefix: \(actual)")
            try require(!actual.contains(sentinel), "reason leaked developer sentinel: \(actual)")
            try require(!actual.contains(stagedName), "reason leaked staged filename: \(actual)")
            try require(!actual.contains(stagedURL.path), "reason leaked raw path: \(actual)")
        }
        rates.assertReached()

        // End-to-end check on damaged & empty files through FileImportProcessor.processFiles.
        let schema = Schema(versionedSchema: SchemaV5.self)
        await forAll(cases: 12, { rng -> (isEmpty: Bool, id: UUID) in
            (Bool.random(using: &rng), UUID.random(using: &rng))
        }) { input in
            let root = try makeImportTempDirectory(prefix: "imp11-e2e")
            defer { try? FileManager.default.removeItem(at: root) }
            let managed = root.appendingPathComponent("Managed", isDirectory: true)
            try FileManager.default.createDirectory(at: managed, withIntermediateDirectories: true)

            let token = "SENTINEL_\(input.id.uuidString)"
            let source = root.appendingPathComponent("\(token).wav")
            if input.isEmpty {
                try Data().write(to: source)
            } else {
                try makeValidPCMTestWAVData(frameCount: 4_410).prefix(100).write(to: source)
            }

            let container = try ModelContainer(for: schema, configurations: [ModelConfiguration(isStoredInMemoryOnly: true)])
            let processor = FileImportProcessor(
                trackDataActor: TrackDataActor(modelContainer: container),
                metadataExtractor: MetadataExtractionService(formatDetectionService: AudioFormatDetectionManager()),
                musicContainerURL: managed
            )
            let results = await processor.processFiles(
                [FileImportProcessor.DiscoveredAudioFile(originalURL: source, securityScopedBookmark: nil)],
                maxConcurrentTasks: 1
            )
            let message = try XCTUnwrap(results.first?.errorDescription, "expected failure description")
            try require(!message.contains(ImportStagingName.prefix), "pipeline leaked staging prefix: \(message)")
            try require(!message.contains(token), "pipeline leaked source filename token: \(message)")
            try require(!message.contains(root.path), "pipeline leaked directory path: \(message)")
            if !input.isEmpty {
                try require(message == ImportFailureText.damaged, "damaged file produced unexpected message: \(message)")
            }
        }
    }

    // MARK: - P-IMP-12

    private enum UbiquitousTraceMode: String {
        case immediateLocal
        case activePastIdle
        case stateChangePastIdle
        case stalled
        case overallTimedOut
        case cancelled
        case providerError
    }

    private struct UbiquitousTraceInput: CustomStringConvertible {
        let mode: UbiquitousTraceMode
        let pollSeconds: Int
        let idleSteps: Int
        let overallSteps: Int
        let finishStep: Int
        let cancelStep: Int
        let initialIsNotUbiquitous: Bool

        var description: String {
            "mode=\(mode.rawValue) poll=\(pollSeconds)s idle=\(idleSteps) overall=\(overallSteps) " +
                "finish=\(finishStep) cancel=\(cancelStep)"
        }
    }

    /// P-IMP-12: the iCloud wait continues while the provider reports transfer activity or
    /// a changing state, fails after 30 s without activity or 30 min overall, and is
    /// cancellable at each probe.
    @MainActor
    func testUbiquitousDownloadWaitFollowsActivityTimeoutsAndCancellation() async throws {
        // Verify the shipped production policy bounds directly.
        XCTAssertEqual(FileImportProcessor.UbiquitousDownloadPolicy.default.idleTimeout, .seconds(30))
        XCTAssertEqual(FileImportProcessor.UbiquitousDownloadPolicy.default.overallTimeout, .seconds(30 * 60))

        let rates = PropertyHitRates(
            ["immediateLocal", "activePastIdle", "stateChangePastIdle", "stalled", "overallTimedOut", "cancelled", "providerError"],
            minimumShare: 0.08
        )
        await forAll(cases: 100, { rng -> UbiquitousTraceInput in
            let pollSeconds = [1, 2, 5].pick(using: &rng)
            let idleSteps = Int.random(in: 2 ... 4, using: &rng)
            let overallSteps = idleSteps + Int.random(in: 3 ... 6, using: &rng)
            let modes: [UbiquitousTraceMode] = [
                .immediateLocal, .activePastIdle, .stateChangePastIdle,
                .stalled, .overallTimedOut, .cancelled, .providerError,
            ]
            let mode = modes.pick(using: &rng)
            let finishStep = Int.random(in: (idleSteps + 1) ..< overallSteps, using: &rng)
            let cancelStep = Int.random(in: 1 ..< idleSteps, using: &rng)
            return UbiquitousTraceInput(
                mode: mode,
                pollSeconds: pollSeconds,
                idleSteps: idleSteps,
                overallSteps: overallSteps,
                finishStep: finishStep,
                cancelStep: cancelStep,
                initialIsNotUbiquitous: Bool.random(using: &rng)
            )
        }) { input in
            rates.beginCase()
            rates.hit(input.mode.rawValue)

            let poll = Duration.seconds(input.pollSeconds)
            let policy = FileImportProcessor.UbiquitousDownloadPolicy(
                pollInterval: poll,
                idleTimeout: Duration.seconds(input.pollSeconds * input.idleSteps),
                overallTimeout: Duration.seconds(input.pollSeconds * input.overallSteps)
            )
            let clock = ControlledTestClock()

            let state = Mutex(UbiquitousProbeState())

            let waitTask = Task {
                try await FileImportProcessor.awaitUbiquitousDownload(
                    policy: policy,
                    clock: clock,
                    probe: {
                        let call = state.withLock { s -> Int in
                            let current = s.probeCalls
                            s.probeCalls += 1
                            return current
                        }
                        // call 0 is the initial pre-request probe; call k >= 1 is loop iteration (k - 1).
                        switch input.mode {
                        case .immediateLocal:
                            let status: FileImportProcessor.UbiquitousDownloadStatus = input.initialIsNotUbiquitous ? .notUbiquitous : .local
                            return FileImportProcessor.UbiquitousDownloadObservation(status: status, isDownloading: false, allocatedByteCount: nil)

                        case .activePastIdle:
                            if call == 0 {
                                return FileImportProcessor.UbiquitousDownloadObservation(status: .pending, isDownloading: true, allocatedByteCount: 0)
                            }
                            let step = call - 1
                            if step >= input.finishStep {
                                return FileImportProcessor.UbiquitousDownloadObservation(status: .local, isDownloading: false, allocatedByteCount: 1024)
                            }
                            return FileImportProcessor.UbiquitousDownloadObservation(status: .pending, isDownloading: true, allocatedByteCount: 0)

                        case .stateChangePastIdle:
                            if call == 0 {
                                return FileImportProcessor.UbiquitousDownloadObservation(status: .pending, isDownloading: false, allocatedByteCount: 0)
                            }
                            let step = call - 1
                            if step >= input.finishStep {
                                return FileImportProcessor.UbiquitousDownloadObservation(status: .local, isDownloading: false, allocatedByteCount: Int64(step * 512))
                            }
                            // Not actively downloading, but allocatedByteCount changes every step => keeps activity alive past idleTimeout!
                            return FileImportProcessor.UbiquitousDownloadObservation(status: .pending, isDownloading: false, allocatedByteCount: Int64(step * 512))

                        case .stalled:
                            return FileImportProcessor.UbiquitousDownloadObservation(status: .pending, isDownloading: false, allocatedByteCount: 128)

                        case .overallTimedOut:
                            return FileImportProcessor.UbiquitousDownloadObservation(status: .pending, isDownloading: true, allocatedByteCount: Int64(call * 64))

                        case .cancelled:
                            return FileImportProcessor.UbiquitousDownloadObservation(status: .pending, isDownloading: true, allocatedByteCount: Int64(call * 64))

                        case .providerError:
                            if call == 0 {
                                return FileImportProcessor.UbiquitousDownloadObservation(status: .pending, isDownloading: false, allocatedByteCount: 0)
                            }
                            if call - 1 >= input.cancelStep {
                                throw POSIXError(.EIO)
                            }
                            return FileImportProcessor.UbiquitousDownloadObservation(status: .pending, isDownloading: true, allocatedByteCount: Int64(call * 64))
                        }
                    },
                    requestDownload: {
                        state.withLock { $0.downloadRequests += 1 }
                    }
                )
            }

            switch input.mode {
            case .immediateLocal:
                try await waitTask.value
                let snapshot = state.withLock { $0 }
                try require(snapshot.downloadRequests == 0, "local file requested download")
                try require(snapshot.probeCalls == 1, "local file probed \(snapshot.probeCalls) times")

            case .activePastIdle, .stateChangePastIdle:
                for _ in 0 ..< input.finishStep {
                    try await clock.waitUntilSleeperCount(1)
                    clock.advance(by: poll)
                }
                try await waitTask.value
                let snapshot = state.withLock { $0 }
                try require(snapshot.downloadRequests == 1, "downloadRequests \(snapshot.downloadRequests) != 1")
                try require(snapshot.probeCalls == input.finishStep + 2, "unexpected probe count \(snapshot.probeCalls)")

            case .stalled:
                for _ in 0 ..< input.idleSteps {
                    try await clock.waitUntilSleeperCount(1)
                    clock.advance(by: poll)
                }
                do {
                    try await waitTask.value
                    throw PropertyViolation(description: "stalled wait succeeded")
                } catch FileImportProcessor.UbiquitousDownloadError.stalled {
                    // Expected.
                }
                let snapshot = state.withLock { $0 }
                try require(snapshot.downloadRequests == 1, "stalled downloadRequests != 1")

            case .overallTimedOut:
                for _ in 0 ..< input.overallSteps {
                    try await clock.waitUntilSleeperCount(1)
                    clock.advance(by: poll)
                }
                do {
                    try await waitTask.value
                    throw PropertyViolation(description: "overall timeout wait succeeded")
                } catch FileImportProcessor.UbiquitousDownloadError.timedOut {
                    // Expected.
                }
                let snapshot = state.withLock { $0 }
                try require(snapshot.downloadRequests == 1, "timedOut downloadRequests != 1")

            case .cancelled:
                for _ in 0 ..< input.cancelStep {
                    try await clock.waitUntilSleeperCount(1)
                    clock.advance(by: poll)
                }
                try await clock.waitUntilSleeperCount(1)
                let probesBeforeCancel = state.withLock { $0.probeCalls }
                waitTask.cancel()
                do {
                    try await waitTask.value
                    throw PropertyViolation(description: "cancelled wait succeeded")
                } catch is CancellationError {
                    // Expected.
                }
                let probesAfterCancel = state.withLock { $0.probeCalls }
                try require(probesAfterCancel == probesBeforeCancel, "probed again after cancellation")

            case .providerError:
                for _ in 0 ..< input.cancelStep {
                    try await clock.waitUntilSleeperCount(1)
                    clock.advance(by: poll)
                }
                do {
                    try await waitTask.value
                    throw PropertyViolation(description: "provider error wait succeeded")
                } catch let error as POSIXError where error.code == .EIO {
                    // Expected.
                }
            }
        }
        rates.assertReached()
    }
}

// MARK: - Import Property Helpers

private struct UbiquitousProbeState: Sendable {
    var probeCalls = 0
    var downloadRequests = 0
}

private struct LeakyDeveloperError: Error, LocalizedError, Sendable {
    let message: String
    var errorDescription: String? { message }
}

private func makeImportTempDirectory(prefix: String) throws -> URL {
    let directory = FileManager.default.temporaryDirectory
        .appendingPathComponent("\(prefix)-\(UUID().uuidString)", isDirectory: true)
    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    return directory
}

@MainActor
private func waitUntilImportIdle(_ service: LibraryImportService, timeout: Duration = .seconds(5)) async throws {
    let deadline = ContinuousClock.now + timeout
    while service.isImporting {
        if ContinuousClock.now >= deadline {
            throw PropertyViolation(description: "LibraryImportService did not finish within \(timeout)")
        }
        try await Task.sleep(for: .milliseconds(5))
    }
}

private actor ImportPropertyGate {
    private var arrived = false
    private var released = false
    private var arrivalWaiters: [UUID: CheckedContinuation<Void, any Error>] = [:]
    private var releaseWaiters: [UUID: CheckedContinuation<Void, any Error>] = [:]

    func arriveAndWait(timeout: Duration = .seconds(5)) async throws {
        arrived = true
        let arrivals = arrivalWaiters.values
        arrivalWaiters.removeAll()
        for waiter in arrivals { waiter.resume() }
        guard !released else { return }
        try Task.checkCancellation()

        let id = UUID()
        let timer = Task { [weak self] in
            do {
                try await Task.sleep(for: timeout)
                await self?.failReleaseWaiter(id: id, reason: "ImportPropertyGate.arriveAndWait timed out after \(timeout)")
            } catch {}
        }
        defer { timer.cancel() }

        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, any Error>) in
                if Task.isCancelled {
                    continuation.resume(throwing: CancellationError())
                } else if released {
                    continuation.resume()
                } else {
                    releaseWaiters[id] = continuation
                }
            }
        } onCancel: {
            Task { await self.cancelReleaseWaiter(id: id) }
        }
    }

    func waitUntilArrived(timeout: Duration = .seconds(5)) async throws {
        guard !arrived else { return }
        try Task.checkCancellation()

        let id = UUID()
        let timer = Task { [weak self] in
            do {
                try await Task.sleep(for: timeout)
                await self?.failArrivalWaiter(id: id, reason: "ImportPropertyGate.waitUntilArrived timed out after \(timeout)")
            } catch {}
        }
        defer { timer.cancel() }

        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, any Error>) in
                if Task.isCancelled {
                    continuation.resume(throwing: CancellationError())
                } else if arrived {
                    continuation.resume()
                } else {
                    arrivalWaiters[id] = continuation
                }
            }
        } onCancel: {
            Task { await self.cancelArrivalWaiter(id: id) }
        }
    }

    func release() {
        released = true
        let waiters = releaseWaiters.values
        releaseWaiters.removeAll()
        for waiter in waiters { waiter.resume() }
    }

    private func failArrivalWaiter(id: UUID, reason: String) {
        arrivalWaiters.removeValue(forKey: id)?.resume(throwing: PropertyViolation(description: reason))
    }

    private func cancelArrivalWaiter(id: UUID) {
        arrivalWaiters.removeValue(forKey: id)?.resume(throwing: CancellationError())
    }

    private func failReleaseWaiter(id: UUID, reason: String) {
        releaseWaiters.removeValue(forKey: id)?.resume(throwing: PropertyViolation(description: reason))
    }

    private func cancelReleaseWaiter(id: UUID) {
        releaseWaiters.removeValue(forKey: id)?.resume(throwing: CancellationError())
    }
}

private final class InFlightCounter: Sendable {
    private let count = Mutex(0)

    var current: Int {
        count.withLock { $0 }
    }

    func increment() {
        count.withLock { $0 += 1 }
    }

    func decrement() {
        count.withLock { $0 -= 1 }
    }
}

private final class ImportGatingExtractor: MetadataExtracting {
    private let underlying: any MetadataExtracting
    private let blockSourceFileName: String?
    private let gate: ImportPropertyGate
    private let inFlightCounter: InFlightCounter

    init(
        underlying: any MetadataExtracting,
        blockSourceFileName: String?,
        gate: ImportPropertyGate,
        inFlightCounter: InFlightCounter
    ) {
        self.underlying = underlying
        self.blockSourceFileName = blockSourceFileName
        self.gate = gate
        self.inFlightCounter = inFlightCounter
    }

    func extractTrackMetadata(from url: URL) async throws -> TrackMetadata {
        try await underlying.extractTrackMetadata(from: url)
    }

    func extractImportMetadata(
        from url: URL,
        source: ImportedFileSource,
        detectedFormat: AudioFileInfo?
    ) async throws -> ExtractedImportMetadata {
        inFlightCounter.increment()
        defer { inFlightCounter.decrement() }
        if source.url.lastPathComponent == blockSourceFileName {
            try await gate.arriveAndWait()
            try Task.checkCancellation()
        }
        return try await underlying.extractImportMetadata(from: url, source: source, detectedFormat: detectedFormat)
    }
}
