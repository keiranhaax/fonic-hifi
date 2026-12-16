@testable import Fonic_HiFi
import Foundation
import SwiftData
import XCTest

/// Library presentation properties over generated values.
@MainActor
final class LibraryPresentationPropertyTests: XCTestCase {
    /// P-LIB-04: automatic playback draws exclusively from available rows. Explicit choices keep their identity.
    func testAvailableStartsAndExplicitChoices() async {
        await forAll({ rng in
            (0 ..< Int.random(in: 1 ... 15, using: &rng)).map { _ in (UUID.random(using: &rng), Bool.random(using: &rng)) }
        }) { rows in
            let ids = rows.map { $0.0 }
            let unavailable = Set(rows.filter { !$0.1 }.map { $0.0 })
            let valid = rows.indices.filter { rows[$0].1 }
            for shuffle in [false, true] {
                let automatic = PlaylistPlaybackRequest(startTrackID: nil, shuffled: shuffle)
                if valid.isEmpty {
                    do {
                        _ = try automatic.startIndex(in: ids, unavailableIDs: unavailable)
                        throw PropertyViolation(description: "started an unavailable collection")
                    } catch PlaylistPlaybackFailure.nothingToPlay {}
                } else {
                    for offset in valid.indices {
                        let index = try automatic.startIndex(in: ids, unavailableIDs: unavailable, randomIndex: { _ in offset })
                        try require(index == valid[shuffle ? offset : 0], "incorrect automatic selection")
                    }
                }
                for index in ids.indices {
                    let explicit = PlaylistPlaybackRequest(startTrackID: ids[index], shuffled: shuffle)
                    let selected = try explicit.startIndex(in: ids, unavailableIDs: unavailable)
                    try require(selected == index, "substituted a different track")
                }
            }
        }
    }

    /// P-LIB-06: stale and repeated favorite requests publish only a successful explicit value.
    func testFavoritePublicationMatchesThePersistedValue() async throws {
        let schema = Schema(versionedSchema: SchemaV5.self)
        let container = try ModelContainer(for: schema, configurations: [ModelConfiguration(isStoredInMemoryOnly: true)])
        let actor = TrackDataActor(modelContainer: container)
        let repository = SwiftDataLibraryRepository(container: container)
        let file = try makePCMTestAudioFile(fileExtension: "wav", testCase: self)
        await forAll(cases: 24, { rng in
            (0 ..< 16).map { _ in (Bool.random(using: &rng), Bool.random(using: &rng)) }
        }) { operations in
            let stored = Track(url: file, title: "Song", artist: "Artist", audioFormat: "WAV", duration: 0.25)
            container.mainContext.insert(stored)
            try container.mainContext.save()
            let id = stored.id
            let missing = UUID()
            var published: [Bool] = []
            var revisions = 0
            var expected: [Bool] = []
            for (requested, fails) in operations {
                let target = fails ? missing : id
                let result: Bool
                do {
                    result = try await NowPlayingFavoriteUpdate.set(
                        requested,
                        save: { try await actor.setFavorite(trackUUID: target, isFavorite: $0) },
                        updateQueuedEntries: { published.append($0) },
                        libraryDidChange: { revisions += 1 }
                    )
                } catch {
                    guard fails, !(error is CancellationError) else { throw error }
                    try require(published == expected && revisions == expected.count, "failed save was published")
                    continue
                }
                try require(!fails && result == requested, "incorrect favorite value")
                expected.append(requested)
                let saved = try await repository.track(id: id)
                try require(saved?.isFavorite == requested, "persisted favorite differs from request")
                try require(published == expected && revisions == expected.count, "incorrect favorite publication")
            }
        }
    }

    /// P-LIB-08: the bitrate text is absent for an unknown (nil) or non-positive stored value,
    /// and otherwise shows the stored bits per second as rounded kilobits per second.
    func testBitrateTextShowsRoundedKilobitsOnlyForPositiveValues() async {
        await forAll(cases: 300, { rng -> Int? in
            [nil, 0, -1, -320_000, 1, 499, 500, 999, 1_000, 1_499, 1_500, Int.random(in: 1 ... 9_216_000, using: &rng)].pick(using: &rng)
        }) { bitrate in
            let track = Track(url: URL(fileURLWithPath: "/fixture/bitrate.flac"), title: "Bitrate", audioFormat: "FLAC")
            track.bitrate = bitrate
            let text = TrackDetailPresentation(track: track).bitrateText
            guard let bitrate, bitrate > 0 else {
                try require(text == nil, "\(String(describing: bitrate)) shows \(text ?? "")")
                return
            }
            let digits = text?.filter(\.isNumber) ?? ""
            try require(Int(digits) == (bitrate + 500) / 1_000 && text?.hasSuffix("kbps") == true, "\(bitrate) shows \(text ?? "nil")")
        }
    }
}
