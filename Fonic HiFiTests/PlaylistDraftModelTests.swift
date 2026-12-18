@testable import Fonic_HiFi
import Foundation
import SwiftData
import XCTest

/// The New Playlist draft owner against a real in-memory store, with a
/// scripted generator standing in for the on-device model.
@MainActor
final class PlaylistDraftModelTests: XCTestCase {
    private var container: ModelContainer!
    private var store: TrackDataActor!
    private var tracks: [Track] = []
    private var snapshots: [PlaylistTrackSnapshot] {
        tracks.map { PlaylistTrackSnapshot(id: $0.id, title: $0.title, artist: $0.artist, album: $0.album, duration: $0.duration) }
    }

    override func setUpWithError() throws {
        try super.setUpWithError()
        let schema = Schema(versionedSchema: SchemaV5.self)
        container = try ModelContainer(
            for: schema,
            configurations: [ModelConfiguration(schema: schema, isStoredInMemoryOnly: true, cloudKitDatabase: .none)]
        )
        tracks = (0 ..< 6).map { index in
            Track(
                url: URL(fileURLWithPath: "/tmp/draft-\(index).flac"),
                title: "Song \(index)", artist: "Artist \(index)", album: "Album", audioFormat: "FLAC", duration: 180
            )
        }
        tracks.forEach(container.mainContext.insert)
        try container.mainContext.save()
        store = TrackDataActor(modelContainer: container)
    }

    // MARK: - Generate, edit, refine, undo

    func testGeneratedDraftFillsTheNameAndKeepsTheResultsOrder() async throws {
        let generator = ScriptedGenerator()
        try await generator.answer(result(picks: [2, 0, 4], title: "Late Night"))
        let model = PlaylistDraftModel(generator: generator, store: store)
        model.setRequest("Late night songs")

        try await run(model) { model.describe() }

        XCTAssertEqual(model.name, "Late Night")
        XCTAssertEqual(model.draft.rows.map(\.id), [tracks[2].id, tracks[0].id, tracks[4].id])
        XCTAssertTrue(model.draft.rows.allSatisfy { $0.origin == .picked })
        let input = await generator.inputs.first
        XCTAssertEqual(input?.input, .describe("Late night songs"))
    }

    func testRemoveReorderAndHandAddKeepOriginsAndFeedTheNextRequest() async throws {
        let generator = ScriptedGenerator()
        try await generator.answer(result(picks: [0, 1, 2], title: "Mix"))
        let model = PlaylistDraftModel(generator: generator, store: store)
        model.setRequest("Mix")
        try await run(model) { model.describe() }
        await model.loadCandidates()

        model.removeRows(at: [1])
        model.moveRows(fromOffsets: [1], toOffset: 0)
        model.add([tracks[1].id, tracks[5].id])

        XCTAssertEqual(model.draft.rows.map(\.id), [tracks[2].id, tracks[0].id, tracks[1].id, tracks[5].id])
        XCTAssertEqual(model.draft.rows.map(\.origin), [.picked, .picked, .manual, .manual], "A hand re-add is manual")
        XCTAssertTrue(model.draft.removedIDs.isEmpty, "Adding it again undoes its removal")

        model.removeRows(at: [3])
        let accepted = try XCTUnwrap(model.draft.interpretation)
        try await generator.answer(result(picks: [3, 4], title: "Mix", accepted: accepted, keeping: [1]))
        model.setRefinement("More favorites")
        try await run(model) { model.refine() }

        let input = try await XCTUnwrapAsync(await generator.inputs.last)
        XCTAssertEqual(input.input, .refine("More favorites", accepted: accepted))
        XCTAssertEqual(input.excluding, [tracks[5].id])
        XCTAssertEqual(input.keeping, [tracks[1].id])
        XCTAssertEqual(model.draft.rows.map(\.id), [tracks[3].id, tracks[4].id, tracks[1].id], "The hand row keeps its place")
        XCTAssertEqual(model.refinement, "")
    }

    func testArrangedPicksSurviveRefinementRegenerationAndUndoInDisplayOrder() async throws {
        let generator = ScriptedGenerator()
        try await generator.answer(result(picks: [0, 1, 2], title: "First"))
        try await generator.answer(result(picks: [0, 1, 2, 3], title: "Second", fromYear: 1990))
        try await generator.answer(result(picks: [4, 1, 2, 0], title: "Third", fromYear: 1990))
        let model = PlaylistDraftModel(generator: generator, store: store)
        model.setRequest("Mix")
        try await run(model) { model.describe() }
        model.moveRows(fromOffsets: [2], toOffset: 0)
        model.setRefinement("Since 1990")
        try await run(model) { model.refine() }
        XCTAssertEqual(model.draft.pickedIDs, [2, 0, 1, 3].map { tracks[$0].id })
        let refined = model.draft
        model.moveRow(tracks[0].id, by: 1)
        XCTAssertEqual(model.draft.priorRequest, refined.priorRequest)
        XCTAssertEqual(model.acceptedResultCount, 2)
        let arranged = model.draft
        try await run(model) { model.regenerate() }
        XCTAssertEqual(model.draft.pickedIDs, [2, 1, 0, 4].map { tracks[$0].id })
        model.undo()
        XCTAssertEqual(model.draft, arranged)
        let saving = try XCTUnwrap(model.save())
        let saved = await saving.value
        XCTAssertEqual(saved?.tracks.map(\.id), [2, 1, 0, 3].map { tracks[$0].id })
    }

    func testUndoRestoresOrderCriteriaAndOriginWithoutGenerating() async throws {
        let generator = ScriptedGenerator()
        try await generator.answer(result(picks: [0, 1], title: "First"))
        try await generator.answer(result(picks: [2, 3], title: "Second", fromYear: 1990))
        let model = PlaylistDraftModel(generator: generator, store: store)
        model.setRequest("Songs")
        try await run(model) { model.describe() }
        let first = model.draft
        model.setRefinement("Only the nineties")
        try await run(model) { model.refine() }
        XCTAssertEqual(model.name, "Second")

        model.undo()

        XCTAssertEqual(model.draft, first)
        XCTAssertEqual(model.name, "First")
        XCTAssertNil(model.previous)
        let calls = await generator.inputs.count
        XCTAssertEqual(calls, 2, "Undo needs no generation")
    }

    func testCustomNameSurvivesRefinementAndUndo() async throws {
        let generator = ScriptedGenerator()
        try await generator.answer(result(picks: [0], title: "Suggested"))
        try await generator.answer(result(picks: [1], title: "Other"))
        let model = PlaylistDraftModel(generator: generator, store: store)
        model.setRequest("Songs")
        try await run(model) { model.describe() }

        model.setName("Mine")
        model.setRefinement("Something else")
        try await run(model) { model.refine() }
        model.undo()

        XCTAssertEqual(model.name, "Mine")
    }

    func testRegenerateWithTheSamePicksExplainsAndKeepsTheDraft() async throws {
        let generator = ScriptedGenerator()
        try await generator.answer(result(picks: [0, 1], title: "Mix"))
        try await generator.answer(result(picks: [1, 0], title: "Mix"))
        let model = PlaylistDraftModel(generator: generator, store: store)
        model.setRequest("Mix")
        try await run(model) { model.describe() }
        let draft = model.draft

        try await run(model) { model.regenerate() }

        XCTAssertEqual(model.draft, draft)
        XCTAssertNotNil(model.notice)
        let input = try await XCTUnwrapAsync(await generator.inputs.last)
        XCTAssertEqual(input.input, .regenerate(try XCTUnwrap(draft.interpretation), avoiding: [tracks[0].id, tracks[1].id]))
    }

    func testConflictWaitsForTheListenersChoice() async throws {
        let generator = ScriptedGenerator()
        try await generator.answer(result(picks: [0], title: "Mix"))
        let model = PlaylistDraftModel(generator: generator, store: store)
        model.setRequest("Mix")
        try await run(model) { model.describe() }
        await model.loadCandidates()
        model.add([tracks[5].id])
        let accepted = try XCTUnwrap(model.draft.interpretation)
        var conflicting = try result(picks: [2], title: "Mix", accepted: accepted, conflicts: [5])
        conflicting.keepingConflicts = try result(picks: [2], title: "Mix", accepted: accepted, keeping: [5]).selection
        await generator.answer(conflicting)
        await generator.answer(conflicting)
        await generator.answer(conflicting)
        model.setRefinement("Only favorites")

        try await run(model) { model.refine() }
        XCTAssertNotNil(model.pendingConflict)
        XCTAssertFalse(model.canSave, "Save waits for the answer")
        model.setName("Ignored")
        model.setDetails("Ignored")
        model.removeRows(at: [0])
        XCTAssertEqual(model.name, "Mix")
        XCTAssertTrue(model.details.isEmpty)
        model.dismissConflict()
        XCTAssertEqual(model.draft.rows.map(\.id), [tracks[0].id, tracks[5].id], "Dismissing keeps the draft")

        model.setRefinement("Only favorites")
        try await run(model) { model.refine() }
        model.resolveConflict(keepingMySongs: true)
        XCTAssertEqual(model.draft.rows.map(\.id), [tracks[2].id, tracks[5].id])

        model.setRefinement("Only favorites")
        try await run(model) { model.refine() }
        model.resolveConflict(keepingMySongs: false)
        XCTAssertEqual(model.draft.rows.map(\.id), [tracks[2].id])
    }

    // MARK: - Cancellation and failures

    func testIdenticalResultsStillAnnounceAndManualChangesUpdateShortfallAndAttribution() async throws {
        let generator = ScriptedGenerator()
        let rules = PlaylistInterpretation(request: try PlaylistRequest(.init(target: .count(2), mood: "Quiet")), suggestedTitle: "Quiet")
        let fallback = try result(picks: [0], title: "Quiet", accepted: rules, shortfall: .tracks(1), ranking: .localFallback(.timedOut))
        await generator.answer(fallback)
        await generator.answer(fallback)
        let model = PlaylistDraftModel(generator: generator, store: store)
        model.setRequest("Two quiet tracks")
        try await run(model) { model.describe() }
        try await run(model) { model.describe() }
        XCTAssertEqual(model.acceptedResultCount, 2)
        XCTAssertEqual(model.draft.interpretation, rules)
        XCTAssertEqual(model.draft.ranking, .localFallback(.timedOut))
        XCTAssertNotNil(PlaylistDraftMessages.rankingNote(model.draft.ranking))
        XCTAssertNotEqual(PlaylistDraftMessages.rankingNote(model.draft.ranking), PlaylistDraftMessages.rankingNote(.onDevice))
        await model.loadCandidates()
        model.add([tracks[1].id])
        XCTAssertNil(model.draft.shortfall)
        model.undo()
        XCTAssertEqual(model.draft.shortfall, .tracks(1))
        model.removeRows(at: [0])
        XCTAssertNil(model.draft.ranking)
        model.add([tracks[0].id])
        XCTAssertNil(model.draft.ranking)
        XCTAssertEqual(model.draft.manualIDs, [tracks[0].id])
    }

    func testRuleSummaryShowsRemovedAddedChangedAndUnchangedRulesAndShortDurations() throws {
        let original = try PlaylistRequest(.init(fromYear: 1990, favoritesOnly: true, maxPerArtist: 1))
        let next = try PlaylistRequest(.init(fromYear: 1985, neverPlayed: true, maxPerArtist: 1))
        let lines = PlaylistCriteriaSummary.lines(for: next, comparedTo: original)
        XCTAssertEqual(lines.first { $0.field == .favoritesOnly }?.change, .removed)
        XCTAssertEqual(lines.first { $0.field == .years }?.change, .changed)
        XCTAssertEqual(lines.first { $0.field == .neverPlayed }?.change, .changed)
        XCTAssertNil(try XCTUnwrap(lines.first { $0.field == .artistLimit }).change)
        XCTAssertNil(try XCTUnwrap(lines.first { $0.field == .target }).change)
        let locale = Locale(identifier: "en_US")
        XCTAssertEqual(PlaylistCriteriaSummary.durationText(10, locale: locale), "10 seconds")
        XCTAssertTrue(PlaylistDraftMessages.shortfallText(.seconds(10), locale: locale).contains("10 seconds"))
    }

    func testUnresolvedGenreCanBeRevisedWithoutLosingOtherRulesOrRunningAnotherRequest() async throws {
        let generator = ScriptedGenerator()
        await generator.fail(.invalidRequest(.unresolvedGenre(phrase: "blues", matches: [])))
        let model = PlaylistDraftModel(generator: generator, store: store)
        model.loadExamples(genres: ["Jazz", "Rock"])
        model.setRequest("Bluesy tracks and Blues without repeats")
        try await run(model) { model.describe() }
        XCTAssertEqual(model.libraryGenres, ["Jazz", "Rock"])
        model.chooseGenre("Jazz")
        XCTAssertEqual(model.request, "Bluesy tracks and Jazz without repeats")
        let calls = await generator.inputs.count
        XCTAssertEqual(calls, 1)
        XCTAssertNil(model.notice)
    }

    #if DEBUG
    func testGeneratedPlaylistFixtureRequiresPreviewAndExplicitOptIn() {
        let preview = "-UITestPreviewData"
        let optIn = "-UITestGeneratedPlaylist"
        XCTAssertNil(UITestPlaylistGenerator.forLaunch(arguments: [optIn], dataActor: store))
        XCTAssertNil(UITestPlaylistGenerator.forLaunch(arguments: [preview, "-UITestGeneratedMix"], dataActor: store))
        XCTAssertNotNil(UITestPlaylistGenerator.forLaunch(arguments: [preview, optIn], dataActor: store))
        XCTAssertNotNil(UITestUnavailablePlaylistModel.forLaunch(arguments: [preview]))
    }
    #endif

    func testFailedFirstInterpretationStillAllowsManualCreation() async throws {
        let generator = ScriptedGenerator()
        await generator.fail(.unavailable(.disabled))
        let model = PlaylistDraftModel(generator: generator, store: store)
        model.setRequest("Jazz")
        try await run(model) { model.describe() }
        XCTAssertNotNil(model.notice)
        XCTAssertFalse(model.draft.isGenerated)
        model.setName("Manual")
        await model.loadCandidates()
        model.add([tracks[1].id])
        let saving = try XCTUnwrap(model.save())
        let created = await saving.value
        XCTAssertEqual(created?.tracks.map(\.id), [tracks[1].id])
    }

    func testClosingPickerInvalidatesCandidatesAndReopeningReadsTheCurrentLibrary() async throws {
        let model = PlaylistDraftModel(generator: nil, store: store)
        await model.loadCandidates()
        XCTAssertEqual(model.availableTracks.count, 6)
        model.endPicking()
        XCTAssertNil(model.candidates)
        let cancelled = Task { await model.loadCandidates() }
        cancelled.cancel()
        await cancelled.value
        XCTAssertNil(model.candidates)
        container.mainContext.delete(tracks[0])
        try container.mainContext.save()
        await model.loadCandidates()
        XCTAssertEqual(model.availableTracks.count, 5)
        XCTAssertNil(model.candidateLoadFailure)
    }

    func testCancelledAndSupersededRequestsLeaveTheDraftAlone() async throws {
        let generator = ScriptedGenerator()
        try await generator.answer(result(picks: [0], title: "Kept"))
        let model = PlaylistDraftModel(generator: generator, store: store)
        model.setRequest("Songs")
        try await run(model) { model.describe() }
        let draft = model.draft

        try await generator.hold(result(picks: [3], title: "Late"))
        model.setRefinement("Change")
        model.refine()
        try await waitUntilHeld(generator)
        let cancelled = try XCTUnwrap(model.task)
        model.setName("Ignored")
        model.setDetails("Ignored")
        model.setRefinement("Ignored")
        model.setRequest("Ignored")
        model.removeRows(at: [0])
        model.undo()
        XCTAssertEqual(model.name, "Kept")
        XCTAssertTrue(model.details.isEmpty)
        XCTAssertEqual(model.refinement, "Change")
        XCTAssertEqual(model.request, "Songs")
        XCTAssertNil(model.save())
        model.cancelRequest()
        await generator.release()
        await cancelled.value
        XCTAssertEqual(model.draft, draft, "A cancelled refinement leaves the draft intact")
        XCTAssertEqual(model.activity, .idle)

        try await generator.hold(result(picks: [4], title: "Superseded"))
        try await generator.answer(result(picks: [5], title: "Current"))
        model.refine()
        try await waitUntilHeld(generator)
        let superseded = try XCTUnwrap(model.task)
        try await run(model) { model.describe() }
        await generator.release()
        await superseded.value
        XCTAssertEqual(model.draft.rows.map(\.id), [tracks[5].id], "A late answer after a newer request never lands")

        await generator.fail(.timedOut, held: true)
        try await generator.answer(result(picks: [1], title: "Newest"))
        model.describe()
        try await waitUntilHeld(generator)
        let failing = try XCTUnwrap(model.task)
        try await run(model) { model.describe() }
        await generator.release()
        await failing.value
        XCTAssertNil(model.notice)
        XCTAssertEqual(model.name, "Newest")
    }

    func testFailureShowsAMessageAndKeepsTheDraft() async throws {
        let generator = ScriptedGenerator()
        try await generator.answer(result(picks: [0], title: "Kept"))
        await generator.fail(.invalidRequest(.unresolvedGenre(phrase: "alt rock", matches: ["Alternative", "Alt-Rock"])))
        let model = PlaylistDraftModel(generator: generator, store: store)
        model.setRequest("Songs")
        try await run(model) { model.describe() }
        let draft = model.draft

        model.setRefinement("alt rock")
        try await run(model) { model.refine() }

        XCTAssertEqual(model.draft, draft)
        XCTAssertEqual(model.notice, PlaylistDraftMessages.text(for: .unresolvedGenre(phrase: "alt rock", matches: ["Alternative", "Alt-Rock"])))
        model.chooseGenre("Alt-Rock")
        XCTAssertEqual(model.refinement, "Alt-Rock")
        XCTAssertEqual(model.request, "Songs")
        XCTAssertNil(model.genreRevision)
        XCTAssertNil(model.notice)
    }

    func testShortfallSuggestionWidensOnlyThatRuleAfterTheListenerAccepts() async throws {
        let generator = ScriptedGenerator()
        try await generator.answer(result(picks: [0], title: "Nineties", fromYear: 1990, throughYear: 1999, shortfall: .seconds(840)))
        let model = PlaylistDraftModel(generator: generator, store: store)
        model.setRequest("45 minutes of nineties")
        try await run(model) { model.describe() }
        let criteria = try XCTUnwrap(model.draft.interpretation?.request.criteria)
        let suggestion = try XCTUnwrap(PlaylistDraftSuggestion.forShortfall(of: criteria))
        XCTAssertEqual(suggestion, .widenYears(from: 1985, through: 2004))
        let calls = await generator.inputs.count
        XCTAssertEqual(calls, 1, "Nothing runs before the listener accepts")

        try await generator.answer(result(picks: [0, 1], title: "Nineties"))
        try await run(model) { model.accept(suggestion) }

        let input = try await XCTUnwrapAsync(await generator.inputs.last)
        guard case let .regenerate(widened, avoiding) = input.input else { return XCTFail("Expected a regeneration") }
        XCTAssertEqual(widened.request.criteria.fromYear, 1985)
        XCTAssertEqual(widened.request.criteria.throughYear, 2004)
        XCTAssertTrue(avoiding.isEmpty)
    }

    // MARK: - Save

    func testUndoRestoresUnavailablePickCheckAndHandReAddAllowsRetry() async throws {
        let generator = ScriptedGenerator()
        try await generator.answer(result(picks: [0, 1], title: "Draft"))
        let model = PlaylistDraftModel(generator: generator, store: store)
        model.setRequest("Mix")
        try await run(model) { model.describe() }
        let id = tracks[0].id
        model.moveRow(id, by: 1)
        model.removeRows(at: [1])
        tracks[0].unavailableCheckCount = 1
        try container.mainContext.save()
        model.undo()
        XCTAssertEqual(model.draft.pickedIDs, [tracks[1].id, id])
        let blocked = try XCTUnwrap(model.save())
        let first = await blocked.value
        XCTAssertNil(first)
        XCTAssertEqual(model.reviewErrors[id], .pickedTrackUnavailable(id))
        model.removeRows(at: [1])
        await model.loadCandidates()
        model.add([id])
        XCTAssertEqual(model.draft.manualIDs, [id])
        XCTAssertNil(model.reviewErrors[id])
        let retry = try XCTUnwrap(model.save())
        let saved = await retry.value
        XCTAssertEqual(saved?.tracks.map(\.id), [tracks[1].id, id])
        XCTAssertEqual(try ModelContext(container).fetchCount(FetchDescriptor<Playlist>()), 1)
    }

    func testDeletedHandAdditionIsIdentifiedAndCannotBeKeptInANewSelection() async throws {
        let generator = ScriptedGenerator()
        let model = PlaylistDraftModel(generator: generator, store: store)
        let id = tracks[0].id
        await model.loadCandidates()
        model.add([id])
        model.setName("Draft")
        try await generator.answer(result(picks: [1], title: "Mix", conflicts: [0]))
        container.mainContext.delete(tracks[0])
        try container.mainContext.save()
        model.setRequest("Mix")
        try await run(model) { model.describe() }
        let conflict = try XCTUnwrap(model.pendingConflict)
        XCTAssertNil(conflict.result.keepingConflicts)
        model.dismissConflict()
        XCTAssertEqual(model.draft.manualIDs, [id])
        let saving = try XCTUnwrap(model.save())
        let saved = await saving.value
        XCTAssertNil(saved)
        XCTAssertEqual(model.reviewErrors[id], .missingTrack(id))
    }

    func testSaveWritesOnceInDisplayOrderWithOrigins() async throws {
        let generator = ScriptedGenerator()
        try await generator.answer(result(picks: [2, 0], title: "Night"))
        let model = PlaylistDraftModel(generator: generator, store: store)
        model.setRequest("Night")
        try await run(model) { model.describe() }
        await model.loadCandidates()
        model.add([tracks[4].id])

        var created: [UUID] = []
        let saving = try XCTUnwrap(model.save { created.append($0.id) })
        XCTAssertNil(model.save(), "A second tap finds the draft frozen")
        model.setName("Changed")
        model.setDetails("Changed")
        XCTAssertEqual(model.name, "Night")
        XCTAssertTrue(model.details.isEmpty)
        XCTAssertFalse(model.isEditable)
        let saved = await saving.value
        let playlist = try XCTUnwrap(saved)

        XCTAssertNil(model.save(), "Success stays locked until dismissal")
        XCTAssertEqual(created, [playlist.id])
        XCTAssertEqual(playlist.name, "Night")
        XCTAssertEqual(playlist.tracks.map(\.id), [tracks[2].id, tracks[0].id, tracks[4].id])
        XCTAssertEqual(try ModelContext(container).fetchCount(FetchDescriptor<Playlist>()), 1)
    }

    func testUnavailablePickBlocksSaveAndNamesTheRowWhileAHandRowDoesNot() async throws {
        let generator = ScriptedGenerator()
        try await generator.answer(result(picks: [0], title: "Mix"))
        let model = PlaylistDraftModel(generator: generator, store: store)
        model.setRequest("Mix")
        try await run(model) { model.describe() }
        await model.loadCandidates()
        model.add([tracks[1].id])
        for index in [0, 1] {
            tracks[index].unavailableCheckCount = 1
        }
        try container.mainContext.save()

        let blocked = try XCTUnwrap(model.save())
        let blockedResult = await blocked.value
        XCTAssertNil(blockedResult)
        XCTAssertEqual(model.reviewErrors[tracks[0].id], .pickedTrackUnavailable(tracks[0].id))
        XCTAssertNotNil(model.notice)
        XCTAssertEqual(model.draft.rows.count, 2, "The draft stays open for review")
        XCTAssertEqual(try ModelContext(container).fetchCount(FetchDescriptor<Playlist>()), 0)

        model.removeRows(at: [0])
        let retry = try XCTUnwrap(model.save())
        let retried = await retry.value
        let playlist = try XCTUnwrap(retried)
        XCTAssertEqual(playlist.tracks.map(\.id), [tracks[1].id], "An unavailable hand-added song still saves")
    }

    func testManualCreationWorksWithZeroTracksAndAGeneratedDraftNeedsSongs() async throws {
        let manual = PlaylistDraftModel(generator: nil, store: store)
        XCTAssertFalse(manual.canSave, "A name is required")
        manual.setName("  Empty  ")
        var completions = 0
        let creating = try XCTUnwrap(manual.save { _ in completions += 1 })
        XCTAssertNil(manual.save())
        let created = await creating.value
        XCTAssertNil(manual.save())
        XCTAssertEqual(completions, 1)
        XCTAssertEqual(try ModelContext(container).fetchCount(FetchDescriptor<Playlist>()), 1)
        let playlist = try XCTUnwrap(created)
        XCTAssertEqual(playlist.name, "Empty")
        XCTAssertTrue(playlist.tracks.isEmpty)

        let generator = ScriptedGenerator()
        try await generator.answer(result(picks: [0], title: "Mix"))
        let generated = PlaylistDraftModel(generator: generator, store: store)
        generated.setRequest("Mix")
        try await run(generated) { generated.describe() }
        generated.removeRows(at: [0])
        XCTAssertFalse(generated.canSave, "A generated draft needs songs")
    }

    func testDiscardWritesNothing() async throws {
        let generator = ScriptedGenerator()
        try await generator.hold(result(picks: [0], title: "Mix"))
        let model = PlaylistDraftModel(generator: generator, store: store)
        model.setRequest("Mix")
        model.describe()
        try await waitUntilHeld(generator)

        let discarded = try XCTUnwrap(model.task)
        model.discard()
        await generator.release()
        await discarded.value

        XCTAssertTrue(model.draft.rows.isEmpty)
        XCTAssertEqual(try ModelContext(container).fetchCount(FetchDescriptor<Playlist>()), 0)
    }

    // MARK: - Helpers

    private func result(
        picks: [Int],
        title: String,
        accepted: PlaylistInterpretation? = nil,
        keeping: [Int] = [],
        conflicts: [Int] = [],
        fromYear: Int? = nil,
        throughYear: Int? = nil,
        shortfall: PlaylistSelection.Shortfall? = nil,
        ranking: PlaylistGenerationResult.Ranking = .local
    ) throws -> PlaylistGenerationResult {
        var criteria = accepted?.request.criteria ?? PlaylistRequest.Criteria()
        criteria.fromYear = fromYear ?? criteria.fromYear
        criteria.throughYear = throughYear ?? criteria.throughYear
        let request = try PlaylistRequest(criteria)
        let selected = (keeping + picks).map { snapshots[$0] }
        return PlaylistGenerationResult(
            interpretation: PlaylistInterpretation(request: request, suggestedTitle: title),
            selection: PlaylistSelection(
                tracks: selected,
                totalDuration: selected.reduce(0) { $0 + $1.duration },
                shortfall: shortfall,
                conflictingManualIDs: conflicts.map { tracks[$0].id }
            ),
            ranking: ranking
        )
    }

    /// Starts a request and waits until the model is idle again.
    private func run(_ model: PlaylistDraftModel, _ start: () -> Void) async throws {
        start()
        let request = try XCTUnwrap(model.task)
        await request.value
        XCTAssertEqual(model.activity, .idle, "The request did not finish")
    }

    private func waitUntilHeld(_ generator: ScriptedGenerator) async throws {
        for _ in 0 ..< 1_000 {
            if await generator.isHolding { return }
            await Task.yield()
        }
        XCTFail("The generator was never reached")
    }

    private func XCTUnwrapAsync<Value>(_ value: Value?) async throws -> Value {
        try XCTUnwrap(value)
    }
}

/// Answers `generate` from a script, in order. A held answer waits for
/// `release()`, so a test can cancel or supersede it.
private actor ScriptedGenerator: PlaylistGenerating {
    struct Call: Sendable {
        let input: PlaylistGenerationInput
        let excluding: Set<UUID>
        let keeping: [UUID]
    }

    private enum Answer {
        case result(PlaylistGenerationResult, held: Bool)
        case failure(PlaylistGenerationError, held: Bool)
    }

    private var answers: [Answer] = []
    private var continuation: CheckedContinuation<Void, Never>?
    private(set) var inputs: [Call] = []
    private(set) var isHolding = false

    func answer(_ result: PlaylistGenerationResult) {
        answers.append(.result(result, held: false))
    }

    func hold(_ result: PlaylistGenerationResult) {
        answers.append(.result(result, held: true))
    }

    func fail(_ error: PlaylistGenerationError, held: Bool = false) {
        answers.append(.failure(error, held: held))
    }

    func release() {
        isHolding = false
        continuation?.resume()
        continuation = nil
    }

    func availability() async -> PlaylistModelAvailability {
        .available
    }

    func generate(
        _ input: PlaylistGenerationInput,
        excluding: Set<UUID>,
        keeping: [UUID]
    ) async throws(PlaylistGenerationError) -> PlaylistGenerationResult {
        inputs.append(Call(input: input, excluding: excluding, keeping: keeping))
        guard !answers.isEmpty else { throw .generationFailed }
        switch answers.removeFirst() {
        case let .failure(error, held):
            if held { await waitForRelease() }
            throw error
        case let .result(result, held):
            if held { await waitForRelease() }
            return result
        }
    }

    private func waitForRelease() async {
        isHolding = true
        await withCheckedContinuation { continuation = $0 }
    }
}
