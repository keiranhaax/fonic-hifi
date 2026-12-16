@testable import Fonic_HiFi
import Foundation
import SwiftData
import XCTest

/// Library data properties over generated imports into an in-memory store.
final class LibraryDataPropertyTests: XCTestCase {
    /// P-DAT-05: backfill acts on the value present at write time and is idempotent.
    @MainActor
    func testTagBackfillPreservesPopulatedFields() async throws {
        let schema = Schema(versionedSchema: SchemaV5.self)
        let container = try ModelContainer(for: schema, configurations: [ModelConfiguration(isStoredInMemoryOnly: true)])
        let actor = TrackDataActor(modelContainer: container)
        let url = try makePCMTestAudioFile(fileExtension: "wav", testCase: self)
        let tags = EmbeddedTagValues(
            lyrics: "Words", trackNumber: 3, totalTracks: 12, discNumber: 1, totalDiscs: 2, genre: "Jazz",
            year: 2001, composer: "Writer", conductor: "Conductor", comment: "Notes", replayGainTrack: -5, replayGainAlbum: -7
        )
        await forAll(cases: 60, { rng in
            (Int.random(in: 0 ..< 4096, using: &rng), [nil, "", "  ", "\n"].pick(using: &rng))
        }) { input in
            let (mask, blank) = input
            let context = ModelContext(container)
            let track = Track(url: url, title: "Song", artist: "Artist", album: "Album", audioFormat: "WAV", duration: 0.25)
            let update = ImportedTagBackfillUpdate(trackID: track.id, tags: tags)
            track.lyrics = mask & 1 == 0 ? blank : "Edited"
            track.trackNumber = mask & 2 == 0 ? nil : 4
            track.totalTracks = mask & 4 == 0 ? nil : 14
            track.discNumber = mask & 8 == 0 ? nil : 2
            track.totalDiscs = mask & 16 == 0 ? nil : 3
            track.genre = mask & 32 == 0 ? blank : "Rock"
            track.year = mask & 64 == 0 ? nil : 1999
            track.composer = mask & 128 == 0 ? blank : "Original"
            track.conductor = mask & 256 == 0 ? blank : "Director"
            track.comments = mask & 512 == 0 ? blank : "Review"
            track.replayGainTrack = mask & 1024 == 0 ? nil : 0
            track.replayGainAlbum = mask & 2048 == 0 ? nil : -2
            context.insert(track)
            try context.save()
            let changed = try await actor.applyImportedTagBackfill([update])
            let repeated = try await actor.applyImportedTagBackfill([update])
            try require(changed == (mask == 4095 ? 0 : 1) && repeated == 0, "incorrect backfill change count")
            let id = track.id
            let descriptor = FetchDescriptor<Track>(predicate: #Predicate { $0.id == id })
            let saved = try XCTUnwrap(ModelContext(container).fetch(descriptor).first)
            try require(saved.lyrics == (mask & 1 == 0 ? tags.lyrics : "Edited"), "lyrics")
            try require(saved.trackNumber == (track.trackNumber ?? tags.trackNumber), "track number")
            try require(saved.totalTracks == (track.totalTracks ?? tags.totalTracks), "track total")
            try require(saved.discNumber == (track.discNumber ?? tags.discNumber), "disc number")
            try require(saved.totalDiscs == (track.totalDiscs ?? tags.totalDiscs), "disc total")
            try require(saved.genre == (mask & 32 == 0 ? tags.genre : "Rock"), "genre")
            try require(saved.year == (track.year ?? tags.year), "year")
            try require(saved.composer == (mask & 128 == 0 ? tags.composer : "Original"), "composer")
            try require(saved.conductor == (mask & 256 == 0 ? tags.conductor : "Director"), "conductor")
            try require(saved.comments == (mask & 512 == 0 ? tags.comment : "Review"), "comments")
            try require(saved.replayGainTrack == (track.replayGainTrack ?? tags.replayGainTrack), "track gain")
            try require(saved.replayGainAlbum == (track.replayGainAlbum ?? tags.replayGainAlbum), "album gain")
        }
    }

    private struct Import: CustomStringConvertible {
        let artist: String
        let album: String
        let albumArtist: String?

        var description: String {
            "\(artist.debugDescription)/\(album.debugDescription)/\(albumArtist?.debugDescription ?? "nil")"
        }
    }

    private static let artistSpellings = [
        "Beyoncé", "Beyonce", "BEYONCÉ", " Beyoncé ", "AC/DC", "Ac/Dc", "Straße", "STRASSE", "Strasse",
        "Æther", "Aether", "Sigur Rós", "sigur ros", "", "  ",
    ]
    private static let albumSpellings = [
        "Lemonade", "LEMONADE", " lemonade", "Back in Black", "back in black", "Ágætis byrjun", "Agaetis Byrjun", "",
    ]

    private static func key(_ value: String) -> String {
        value.trimmingCharacters(in: .whitespacesAndNewlines)
            .folding(options: [.caseInsensitive, .diacriticInsensitive], locale: .current)
    }

    /// P-DAT-01: artists and albums are matched on the trimmed, case- and diacritic-folded
    /// key, whatever the import order: no two rows share a key, every track links to the
    /// row for its own tag, every album to the artist for its album artist, and each track
    /// keeps its own (trimmed) tag text. An empty tag resolves to the Unknown Artist row.
    func testImportsShareOneRowPerFoldedArtistAndAlbum() async throws {
        let directory = try makeTemporaryTestDirectory(named: "LibraryDataProperty", testCase: self)
        let schema = Schema(versionedSchema: SchemaV5.self)
        var caseNumber = 0
        await forAll(cases: 40, { rng -> [Import] in
            (0 ..< Int.random(in: 1 ... 10, using: &rng)).map { _ in
                Import(
                    artist: Self.artistSpellings.pick(using: &rng),
                    album: Self.albumSpellings.pick(using: &rng),
                    albumArtist: Bool.random(using: &rng) ? Self.artistSpellings.pick(using: &rng) : nil
                )
            }
        }) { imports in
            caseNumber += 1
            let container = try ModelContainer(for: schema, configurations: [ModelConfiguration(isStoredInMemoryOnly: true)])
            let actor = TrackDataActor(modelContainer: container)
            for (index, item) in imports.enumerated() {
                let url = directory.appendingPathComponent("case-\(caseNumber)-\(index).flac")
                let metadata = TrackMetadata(
                    url: url, title: "Track \(index)", artist: item.artist, album: item.album, albumArtist: item.albumArtist,
                    audioFormat: "FLAC", duration: 60, sampleRate: 44_100, bitDepth: 16, channels: 2, isLossless: true,
                    sourceURL: url
                )
                guard case .created = try await actor.claimImportedTrack(from: metadata) else {
                    throw PropertyViolation(description: "import \(index) was not created")
                }
            }

            let context = ModelContext(container)
            let artists = try context.fetch(FetchDescriptor<Artist>())
            let albums = try context.fetch(FetchDescriptor<Album>())
            let artistKeys = artists.map { Self.key($0.name) }
            try require(Set(artistKeys).count == artistKeys.count, "artist rows share a key: \(artists.map(\.name))")
            let albumKeys = albums.map { "\(Self.key($0.title))::\(Self.key($0.albumArtist))" }
            try require(Set(albumKeys).count == albumKeys.count, "album rows share a key: \(albumKeys)")

            for track in try context.fetch(FetchDescriptor<Track>()) {
                guard let index = Int(track.title.split(separator: " ").last ?? ""), imports.indices.contains(index) else {
                    throw PropertyViolation(description: "unexpected track \(track.title)")
                }
                let item = imports[index]
                let tag = item.artist.trimmingCharacters(in: .whitespacesAndNewlines)
                if !tag.isEmpty {
                    try require(
                        track.artist.trimmingCharacters(in: .whitespacesAndNewlines) == tag,
                        "track \(index) lost its tag text: \(track.artist.debugDescription)"
                    )
                    let linkedArtist = track.artistRelation.map { Self.key($0.name) }
                    try require(linkedArtist == Self.key(tag), "track \(index) links artist \(linkedArtist ?? "nil")")
                }
                guard let album = track.albumRelation else {
                    throw PropertyViolation(description: "track \(index) has no album")
                }
                if !Self.key(item.album).isEmpty {
                    try require(Self.key(album.title) == Self.key(item.album), "track \(index) links album \(album.title)")
                }
                let albumArtist = [item.albumArtist, item.artist].compactMap { $0 }.first { !Self.key($0).isEmpty }
                if let albumArtist {
                    try require(Self.key(album.albumArtist) == Self.key(albumArtist), "album artist \(album.albumArtist)")
                    try require(album.artistRelation.map { Self.key($0.name) } == Self.key(albumArtist), "album links another artist")
                }
            }
        }
    }

    private struct RemovalInput: CustomStringConvertible {
        let imports: [Import]
        let removed: Set<Int>
        let playlist: [Int]
        let legacyAlbumArtists: [String]

        var description: String {
            "imports \(imports), removed \(removed.sorted()), playlist \(playlist), legacy \(legacyAlbumArtists)"
        }
    }

    /// P-DAT-03: removing any subset of tracks keeps every album and artist that a remaining
    /// track links or names (as artist or album artist, including legacy tracks without
    /// relationship links), deletes every album and artist left with nothing, deletes the
    /// removed tracks' enrichment state and only theirs, and strips the removed IDs, and only
    /// those, from playlists in order.
    func testRemovalLeavesNoEmptyCollectionsAndNoOrphanPlaylistEntries() async throws {
        let directory = try makeTemporaryTestDirectory(named: "LibraryRemovalProperty", testCase: self)
        let schema = Schema(versionedSchema: SchemaV5.self)
        var caseNumber = 0
        await forAll(cases: 40, { rng -> RemovalInput in
            let imports = (0 ..< Int.random(in: 2 ... 10, using: &rng)).map { _ in
                Import(
                    artist: ["Ana", "Ben", "Cleo"].pick(using: &rng),
                    album: ["North", "South"].pick(using: &rng),
                    albumArtist: Bool.random(using: &rng) ? ["Ana", "Various Artists"].pick(using: &rng) : nil
                )
            }
            let removed = Set(imports.indices.filter { _ in Bool.random(using: &rng) })
            let playlist = (0 ..< Int.random(in: 0 ... 8, using: &rng)).map { _ in Int.random(in: imports.indices, using: &rng) }
            let legacy = (0 ..< Int.random(in: 0 ... 2, using: &rng)).map { _ in ["Ana", "Ben", "Cleo"].pick(using: &rng) }
            return RemovalInput(imports: imports, removed: removed, playlist: playlist, legacyAlbumArtists: legacy)
        }) { input in
            caseNumber += 1
            let container = try ModelContainer(for: schema, configurations: [ModelConfiguration(isStoredInMemoryOnly: true)])
            let actor = TrackDataActor(modelContainer: container)
            for (index, item) in input.imports.enumerated() {
                let url = directory.appendingPathComponent("removal-\(caseNumber)-\(index).flac")
                let metadata = TrackMetadata(
                    url: url, title: "Track \(index)", artist: item.artist, album: item.album, albumArtist: item.albumArtist,
                    audioFormat: "FLAC", duration: 60, sampleRate: 44_100, bitDepth: 16, channels: 2, isLossless: true,
                    sourceURL: url
                )
                _ = try await actor.claimImportedTrack(from: metadata)
            }
            let setup = ModelContext(container)
            let tracksByTitle = Dictionary(uniqueKeysWithValues: try setup.fetch(FetchDescriptor<Track>()).map { ($0.title, $0) })
            let ids = input.imports.indices.compactMap { tracksByTitle["Track \($0)"]?.id }
            try require(ids.count == input.imports.count, "imports did not all create tracks")
            let playlist = Playlist(name: "Mix")
            playlist.trackIds = input.playlist.map { ids[$0] }
            playlist.tracks = Array(Set(input.playlist)).sorted().compactMap { tracksByTitle["Track \($0)"] }
            setup.insert(playlist)
            for (index, albumArtist) in input.legacyAlbumArtists.enumerated() {
                // A track from before relationship links: it names its album artist only.
                let legacy = Track(
                    url: directory.appendingPathComponent("legacy-\(caseNumber)-\(index).flac"),
                    title: "Legacy \(index)", artist: "Zed", album: "Old", audioFormat: "FLAC"
                )
                legacy.albumArtist = albumArtist
                setup.insert(legacy)
            }
            try setup.save()
            for track in try setup.fetch(FetchDescriptor<Track>()) {
                setup.insert(MetadataEnrichmentState(key: "track:" + track.id.uuidString))
            }
            try setup.save()
            let artistNamesBefore = Set(try setup.fetch(FetchDescriptor<Artist>()).map(\.name))

            let removedIDs = Set(input.removed.map { ids[$0] })
            _ = try await actor.removeTracksFromLibrary(trackIDs: Array(removedIDs), documentsDirectory: directory)

            let context = ModelContext(container)
            let tracks = try context.fetch(FetchDescriptor<Track>())
            let linked = tracks.filter { !$0.title.hasPrefix("Legacy") }
            try require(Set(linked.map(\.id)) == Set(ids).subtracting(removedIDs), "remaining tracks differ")
            let artistNames = Set(try context.fetch(FetchDescriptor<Artist>()).map(\.name))
            for legacy in tracks where legacy.title.hasPrefix("Legacy") {
                if let name = legacy.albumArtist, artistNamesBefore.contains(name) {
                    try require(artistNames.contains(name), "artist \(name) named by a legacy track was deleted")
                }
            }
            let stateKeys = Set(try context.fetch(FetchDescriptor<MetadataEnrichmentState>()).map(\.key))
            try require(stateKeys == Set(tracks.map { "track:" + $0.id.uuidString }), "enrichment state does not match the remaining tracks")
            for track in linked {
                try require(track.albumRelation != nil && track.artistRelation != nil, "\(track.title) lost a collection")
                try require(track.albumRelation?.artistRelation != nil, "\(track.title)'s album lost its artist")
            }
            for album in try context.fetch(FetchDescriptor<Album>()) {
                let kept = tracks.contains { $0.albumRelation?.id == album.id || ($0.albumRelation == nil && $0.album == album.title) }
                try require(kept, "album \(album.title) has no remaining track")
            }
            let albums = try context.fetch(FetchDescriptor<Album>())
            for artist in try context.fetch(FetchDescriptor<Artist>()) {
                let kept = tracks.contains { track in
                    track.artistRelation?.id == artist.id || track.albumArtist == artist.name
                        || (track.artistRelation == nil && track.artist == artist.name)
                } || albums.contains { $0.artistRelation?.id == artist.id }
                try require(kept, "artist \(artist.name) has nothing left")
            }
            let stored = try context.fetch(FetchDescriptor<Playlist>()).first
            try require(stored?.trackIds == input.playlist.map { ids[$0] }.filter { !removedIDs.contains($0) }, "playlist order")
            try require(stored?.tracks.allSatisfy { !removedIDs.contains($0.id) } ?? false, "playlist still holds a removed track")
        }
    }

    /// P-DAT-02 (artist side): an artist's detail lists every track and album its count
    /// includes, whatever spelling variant each was tagged with, and the count equals the
    /// tracks linked to the artist.
    func testArtistDetailListsEverythingItsCountIncludes() async throws {
        let directory = try makeTemporaryTestDirectory(named: "ArtistDetailProperty", testCase: self)
        let schema = Schema(versionedSchema: SchemaV5.self)
        var caseNumber = 0
        await forAll(cases: 30, { rng -> [Import] in
            (0 ..< Int.random(in: 1 ... 9, using: &rng)).map { _ in
                Import(
                    artist: ["Beyoncé", "Beyonce", "BEYONCÉ", "AC/DC", "Ac/Dc", "Sigur Rós", "sigur ros"].pick(using: &rng),
                    album: ["Lemonade", "LEMONADE", "Back in Black", "Ágætis byrjun"].pick(using: &rng),
                    albumArtist: Bool.random(using: &rng) ? ["Beyonce", "Various Artists", "ac/dc"].pick(using: &rng) : nil
                )
            }
        }) { imports in
            caseNumber += 1
            let container = try ModelContainer(for: schema, configurations: [ModelConfiguration(isStoredInMemoryOnly: true)])
            let actor = TrackDataActor(modelContainer: container)
            for (index, item) in imports.enumerated() {
                let url = directory.appendingPathComponent("detail-\(caseNumber)-\(index).flac")
                _ = try await actor.claimImportedTrack(from: TrackMetadata(
                    url: url, title: "Track \(index)", artist: item.artist, album: item.album, albumArtist: item.albumArtist,
                    audioFormat: "FLAC", duration: 60, sampleRate: 44_100, bitDepth: 16, channels: 2, isLossless: true,
                    sourceURL: url
                ))
            }
            let repository = SwiftDataLibraryRepository(container: container)
            let context = ModelContext(container)
            let tracks = try context.fetch(FetchDescriptor<Track>())
            let albums = try context.fetch(FetchDescriptor<Album>())
            for artist in try context.fetch(FetchDescriptor<Artist>()) {
                let counted = Set(tracks.filter { $0.artistRelation?.id == artist.id }.map(\.id))
                let listed = Set(try await repository.tracks(by: artist.name).map(\.id))
                try require(counted.isSubset(of: listed), "\(artist.name) lists \(listed.count) of its \(counted.count) tracks")
                let entity = try await repository.artist(id: artist.id)
                try require(entity?.trackCount == counted.count, "\(artist.name) count \(entity?.trackCount ?? -1), linked \(counted.count)")
                let linkedAlbums = Set(albums.filter { $0.artistRelation?.id == artist.id }.map(\.id))
                let listedAlbums = Set(try await repository.albums(by: artist.name).map(\.id))
                try require(linkedAlbums.isSubset(of: listedAlbums), "\(artist.name) misses a linked album")
            }
        }
    }

    private struct AlbumTrack: CustomStringConvertible {
        let title: String
        let disc: Int?
        let number: Int?
        let fileName: String

        var description: String {
            "\(title) d\(disc.map(String.init) ?? "-") n\(number.map(String.init) ?? "-") \(fileName)"
        }
    }

    /// P-DAT-02 (album side): album tracks come back in one total order, by disc, then
    /// number, then file name, then ID, so the order never depends on insertion order.
    func testAlbumTrackOrderIsTotalAndIndependentOfInsertionOrder() async throws {
        let directory = try makeTemporaryTestDirectory(named: "AlbumOrderProperty", testCase: self)
        let schema = Schema(versionedSchema: SchemaV5.self)
        var caseNumber = 0
        await forAll(cases: 40, { rng -> (tracks: [AlbumTrack], order: [Int]) in
            let names = ["01 Intro", "02 Song", "10 Coda", "2 Song", "Bonus", "bonus", "Interlude", "Song"]
            let tracks = (0 ..< Int.random(in: 2 ... 9, using: &rng)).map { index in
                AlbumTrack(
                    title: "T\(index)",
                    disc: Bool.random(using: &rng) ? Int.random(in: 1 ... 2, using: &rng) : nil,
                    number: Bool.random(using: &rng) ? Int.random(in: 1 ... 4, using: &rng) : nil,
                    fileName: names.pick(using: &rng)
                )
            }
            return (tracks, Array(tracks.indices).shuffled(using: &rng))
        }) { input in
            var orders: [[String]] = []
            let keyByTitle = Dictionary(uniqueKeysWithValues: input.tracks.map {
                ($0.title, "\($0.disc.map(String.init) ?? "-")/\($0.number.map(String.init) ?? "-")/\($0.fileName)")
            })
            for insertion in [Array(input.tracks.indices), input.order] {
                caseNumber += 1
                let container = try ModelContainer(for: schema, configurations: [ModelConfiguration(isStoredInMemoryOnly: true)])
                let actor = TrackDataActor(modelContainer: container)
                for index in insertion {
                    let track = input.tracks[index]
                    let folder = directory.appendingPathComponent("order-\(caseNumber)-\(index)", isDirectory: true)
                    let url = folder.appendingPathComponent(track.fileName + ".flac")
                    _ = try await actor.claimImportedTrack(from: TrackMetadata(
                        url: url, title: track.title, artist: "Artist", album: "Album", trackNumber: track.number,
                        discNumber: track.disc, audioFormat: "FLAC", duration: 60, sampleRate: 44_100, bitDepth: 16,
                        channels: 2, isLossless: true, sourceURL: url
                    ))
                }
                let album = try ModelContext(container).fetch(FetchDescriptor<Album>())
                try require(album.count == 1, "\(album.count) albums")
                let listed = try await SwiftDataLibraryRepository(container: container).tracks(inAlbum: album[0].id)
                try require(listed.count == input.tracks.count, "album lists \(listed.count) tracks")
                let keys = listed.map { ($0.discNumber ?? Int.min, $0.trackNumber ?? Int.min) }
                try require(zip(keys, keys.dropFirst()).allSatisfy { $0 <= $1 }, "not ordered by disc and number: \(listed.map(\.title))")
                // Tracks that tie on disc, number and file name are ordered by their random
                // IDs, so compare the ordered keys, not the titles.
                orders.append(listed.map { keyByTitle[$0.title] ?? "?" })
            }
            try require(orders[0] == orders[1], "insertion order changed the album order: \(orders[0]) vs \(orders[1])")
        }
    }

    private enum WriteStep: CustomStringConvertible {
        case body(inserts: [String], renames: [Int], throwsAtEnd: Bool)
        case save

        var description: String {
            switch self {
            case let .body(inserts, renames, throwsAtEnd): "body(+\(inserts) rename\(renames)\(throwsAtEnd ? " throws" : ""))"
            case .save: "save"
            }
        }
    }

    /// P-DAT-04: a write body that throws discards every change pending since the last
    /// save, so no later save commits it; a body that returns keeps its changes for the
    /// caller to save. After any sequence the store holds exactly the committed model.
    func testAFailedWriteNeverReachesTheStoreThroughALaterSave() async throws {
        let schema = Schema(versionedSchema: SchemaV5.self)
        await forAll(cases: 150, { rng -> [WriteStep] in
            (0 ..< Int.random(in: 1 ... 8, using: &rng)).map { _ in
                if Int.random(in: 0 ... 2, using: &rng) == 0 { return .save }
                return .body(
                    inserts: (0 ..< Int.random(in: 0 ... 2, using: &rng)).map { _ in "P\(Int.random(in: 0 ... 99, using: &rng))" },
                    renames: (0 ..< Int.random(in: 0 ... 2, using: &rng)).map { _ in Int.random(in: 0 ... 5, using: &rng) },
                    throwsAtEnd: Bool.random(using: &rng)
                )
            }
        }) { steps in
            let container = try ModelContainer(for: schema, configurations: [ModelConfiguration(isStoredInMemoryOnly: true)])
            let context = ModelContext(container)
            context.autosaveEnabled = false
            var committed: [UUID: String] = [:]
            var pending: [UUID: String] = [:]
            for step in steps {
                switch step {
                case .save:
                    try context.saveOrRollback()
                    committed.merge(pending) { _, new in new }
                    pending = [:]
                case let .body(inserts, renames, throwsAtEnd):
                    let existing = try context.fetch(FetchDescriptor<Playlist>(sortBy: [SortDescriptor(\.id)]))
                    var effects: [UUID: String] = [:]
                    do {
                        try context.rollingBackOnError {
                            for name in inserts {
                                let playlist = Playlist(name: name)
                                context.insert(playlist)
                                effects[playlist.id] = name
                            }
                            for index in renames where existing.indices.contains(index) {
                                existing[index].name += "+"
                                effects[existing[index].id] = existing[index].name
                            }
                            if throwsAtEnd { throw CancellationError() }
                        }
                        pending.merge(effects) { _, new in new }
                    } catch {
                        pending = [:]
                    }
                }
            }
            try context.saveOrRollback()
            committed.merge(pending) { _, new in new }
            let stored = try ModelContext(container).fetch(FetchDescriptor<Playlist>())
            let storedNames = Dictionary(uniqueKeysWithValues: stored.map { ($0.id, $0.name) })
            try require(storedNames == committed, "store \(storedNames.values.sorted()) vs model \(committed.values.sorted())")
        }
    }

    /// P-DAT-08: the staged-title repair rewrites exactly the titles of the form
    /// ".staging-<UUID>-<name>" to the title a new import reads from <name>, leaves every
    /// other title (near misses and edited titles) alone, and a second run changes nothing.
    func testStagedTitleRepairRewritesOnlyExactStagedNames() async throws {
        let schema = Schema(versionedSchema: SchemaV5.self)
        await forAll(cases: 60, { rng -> [String] in
            let names = ["01 Song.flac", "Song", "02-03 Intro.wav", "Track 7.mp3", "-", "Ünïcode name.m4a"]
            return (0 ..< Int.random(in: 1 ... 8, using: &rng)).map { _ in
                let id = UUID.random(using: &rng)
                let name = names.pick(using: &rng)
                return [
                    ImportStagingName.stagedFileName(for: name, id: id),
                    ImportStagingName.stagedFileName(for: name, id: id),
                    "staging-\(id.uuidString)-\(name)",
                    ".staging-\(id.uuidString.dropLast())-\(name)",
                    ".staging-\(id.uuidString)\(name)",
                    ".staging-\(id.uuidString)-",
                    "My edited title",
                    ".staging-not-a-uuid-at-all-0000000000000-\(name)",
                ].pick(using: &rng)
            }
        }) { titles in
            let container = try ModelContainer(for: schema, configurations: [ModelConfiguration(isStoredInMemoryOnly: true)])
            let context = ModelContext(container)
            for (index, title) in titles.enumerated() {
                context.insert(Track(url: URL(fileURLWithPath: "/fixture/staged-\(index).flac"), title: title, audioFormat: "FLAC"))
            }
            try context.save()
            let actor = TrackDataActor(modelContainer: container)
            let repaired = try await actor.repairStagedImportTitles(batchSize: 3)

            let after = Dictionary(uniqueKeysWithValues: try ModelContext(container).fetch(FetchDescriptor<Track>()).map {
                ($0.url.lastPathComponent, $0.title)
            })
            var expectedRepairs = 0
            for (index, title) in titles.enumerated() {
                let stored = after["staged-\(index).flac"]
                if let name = ImportStagingName.sourceName(fromStagedName: title) {
                    expectedRepairs += 1
                    try require(stored == UntaggedFileNaming.parseFileName(name).title, "\(title) became \(stored ?? "nil")")
                } else {
                    try require(stored == title, "\(title) was changed to \(stored ?? "nil")")
                }
            }
            try require(repaired == expectedRepairs, "reported \(repaired) repairs, expected \(expectedRepairs)")
            try require(try await actor.repairStagedImportTitles(batchSize: 3) == 0, "a second run repaired again")
        }
    }

    /// P-DAT-08 (naming): a staged name gives back exactly the source name it was made from,
    /// for any non-empty name and identifier.
    func testStagedNamesRoundTripTheirSourceName() async {
        await forAll(cases: 300, { rng -> (name: String, id: UUID) in
            let alphabet = Array("ab-_. 01Ü😀")
            let name = String((0 ..< Int.random(in: 1 ... 12, using: &rng)).map { _ in alphabet.pick(using: &rng) })
            return (name, UUID.random(using: &rng))
        }) { input in
            let staged = ImportStagingName.stagedFileName(for: input.name, id: input.id)
            try require(ImportStagingName.sourceName(fromStagedName: staged) == input.name, "round trip of \(staged)")
        }
    }
}
