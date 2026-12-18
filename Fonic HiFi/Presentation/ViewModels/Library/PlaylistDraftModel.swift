//
//  PlaylistDraftModel.swift
//  Fonic HiFi
//

import Combine
import Foundation

/// Owns the standalone New Playlist sheet's draft until it is saved or
/// discarded. Requests run on device through `PlaylistGenerating`; nothing is
/// written before Create, and Cancel writes nothing and leaves playback alone.
@MainActor
final class PlaylistDraftModel: ObservableObject {
    enum Activity: Equatable {
        case idle
        case generating
        case saving
    }

    /// A generated revision that drops songs the listener added by hand. The
    /// listener decides before it replaces the draft.
    struct PendingConflict: Equatable {
        let result: PlaylistGenerationResult
        let rows: [PlaylistDraftRow]
    }

    struct GenreRevision {
        let phrase: String
        let matches: [String]
        let isRefinement: Bool
    }

    /// The playlist name. A suggested title fills it until the listener types.
    @Published private(set) var name = ""
    @Published private(set) var details = ""
    /// "Describe a playlist"; never saved.
    @Published private(set) var request = ""
    /// A follow-up to the accepted rules; never saved.
    @Published private(set) var refinement = ""
    @Published private(set) var draft = PlaylistDraftRevision()
    @Published private(set) var previous: PlaylistDraftRevision?
    @Published private(set) var activity = Activity.idle
    @Published private(set) var availability: PlaylistModelAvailability?
    /// What the last request or save reported, in the sheet's words.
    @Published private(set) var notice: String?
    @Published private(set) var pendingConflict: PendingConflict?
    @Published private(set) var reviewErrors: [UUID: PlaylistDraftSaveError] = [:]
    @Published private(set) var acceptedResultCount = 0
    @Published private(set) var genreRevision: GenreRevision?
    @Published private(set) var libraryGenres: [String] = []
    /// Example requests grounded in the library, offered while nothing is typed.
    @Published private(set) var examples: [String] = []
    @Published private(set) var candidates: [PlaylistTrackSnapshot]?
    @Published private(set) var candidateLoadFailure: String?
    @Published var alert: PlaylistEditorAlert?

    private(set) var isNameEdited = false
    private let generator: (any PlaylistGenerating)?
    private let store: any PlaylistMutationStore & PlaylistDraftSaving
    private(set) var task: Task<Void, Never>?
    private var requestTicket: UInt = 0
    private var candidateTicket: UInt = 0

    init(generator: (any PlaylistGenerating)?, store: any PlaylistMutationStore & PlaylistDraftSaving) {
        self.generator = generator
        self.store = store
    }

    var canDescribe: Bool {
        generator != nil && availability == .available
    }

    /// Edits wait for a running request, a pending choice and a save.
    var isEditable: Bool {
        activity == .idle && pendingConflict == nil
    }

    /// A manual draft saves with any number of songs; a generated one needs
    /// songs, and every draft needs a name.
    var canSave: Bool {
        guard isEditable, !name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return false }
        return !draft.isGenerated || !draft.rows.isEmpty
    }

    /// Library songs the picker offers, without the ones already in the draft.
    var availableTracks: [PlaylistTrackSnapshot] {
        let present = Set(draft.rows.map(\.id))
        return (candidates ?? []).filter { !present.contains($0.id) }
    }

    func loadAvailability() async {
        let status = await generator?.availability()
        guard !Task.isCancelled else { return }
        availability = status
    }

    /// Examples that fit any library, and one that names a genre it has.
    func loadExamples(genres: [String]) {
        guard !Task.isCancelled else { return }
        libraryGenres = genres
        var examples = [
            String(localized: "Favorites I haven't played in a month", comment: "Example request for a generated playlist"),
            String(localized: "One song per artist, nothing I played this week", comment: "Example request for a generated playlist"),
        ]
        if let genre = genres.first(where: { !$0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }) {
            examples.insert(
                String(localized: "About an hour of \(genre)", comment: "Example request for a generated playlist; the genre comes from the library"),
                at: 1
            )
        }
        self.examples = examples
    }

    func setName(_ newName: String) {
        guard isEditable, newName != name else { return }
        name = newName
        isNameEdited = true
    }

    func setDetails(_ text: String) {
        guard isEditable else { return }
        details = text
    }

    func setRequest(_ text: String) {
        guard isEditable else { return }
        request = text
        if genreRevision?.isRefinement == false { clearNotice() }
    }

    func setRefinement(_ text: String) {
        guard isEditable else { return }
        refinement = text
        if genreRevision?.isRefinement == true { clearNotice() }
    }

    /// Replace only the unresolved phrase. Let the listener read and submit
    /// the edited request before sending any library tag to the model.
    func chooseGenre(_ genre: String) {
        guard isEditable, let revision = genreRevision else { return }
        var text = revision.isRefinement ? refinement : request
        let phrase = NSRegularExpression.escapedPattern(for: revision.phrase)
        let pattern = #"(?<![\p{L}\p{N}])\#(phrase)(?![\p{L}\p{N}])"#
        guard let range = text.range(of: pattern, options: [.regularExpression, .caseInsensitive]) else { return }
        text.replaceSubrange(range, with: genre)
        if revision.isRefinement {
            setRefinement(text)
        } else {
            setRequest(text)
        }
    }

    private func clearNotice() {
        notice = nil
        genreRevision = nil
    }

    // MARK: - Requests

    func describe() {
        let text = request
        start { .describe(text) }
    }

    func refine() {
        guard let accepted = draft.interpretation else { return }
        let text = refinement
        start { .refine(text, accepted: accepted) }
    }

    func regenerate() {
        guard let accepted = draft.interpretation else { return }
        let previousPicks = Set(draft.pickedIDs)
        start(isRegeneration: true) { .regenerate(accepted, avoiding: previousPicks) }
    }

    /// Loosens one rule the listener accepted from the shortfall note.
    func accept(_ suggestion: PlaylistDraftSuggestion) {
        guard let accepted = draft.interpretation,
              let widened = try? PlaylistRequest(suggestion.applied(to: accepted.request.criteria))
        else { return }
        let interpretation = PlaylistInterpretation(request: widened, suggestedTitle: accepted.suggestedTitle)
        start { .regenerate(interpretation, avoiding: []) }
    }

    /// Stops the running request; the draft stays as it was.
    func cancelRequest() {
        guard activity == .generating else { return }
        task?.cancel()
        task = nil
        requestTicket &+= 1
        activity = .idle
    }

    /// The sheet is going away: nothing may finish after it.
    func discard() {
        task?.cancel()
        task = nil
        requestTicket &+= 1
        endPicking()
        if activity == .generating {
            activity = .idle
        }
    }

    func resolveConflict(keepingMySongs: Bool) {
        guard let pendingConflict else { return }
        self.pendingConflict = nil
        let result = pendingConflict.result
        if keepingMySongs {
            guard let selection = result.keepingConflicts else { return }
            apply(result, selection: selection)
        } else {
            apply(result, selection: result.selection)
        }
    }

    func dismissConflict() {
        pendingConflict = nil
    }

    /// A new request replaces the running one. The draft it applies to is the
    /// one shown now; a superseded or cancelled answer never lands.
    private func start(isRegeneration: Bool = false, _ input: () -> PlaylistGenerationInput) {
        guard let generator, activity != .saving, pendingConflict == nil else { return }
        task?.cancel()
        requestTicket &+= 1
        let ticket = requestTicket
        let base = draft
        let generationInput = input()
        let excluding = Set(base.removedIDs)
        let keeping = base.manualIDs
        clearNotice()
        activity = .generating
        task = Task { [weak self] in
            do throws(PlaylistGenerationError) {
                let result = try await generator.generate(generationInput, excluding: excluding, keeping: keeping)
                guard let self, self.requestTicket == ticket, !Task.isCancelled else { return }
                self.activity = .idle
                self.receive(result, from: base, isRegeneration: isRegeneration)
            } catch {
                guard let self, self.requestTicket == ticket else { return }
                self.activity = .idle
                guard error != .cancelled else { return }
                self.notice = PlaylistDraftMessages.text(for: error)
                if case let .invalidRequest(.unresolvedGenre(phrase, matches)) = error {
                    let refining = if case .refine = generationInput { true } else { false }
                    self.genreRevision = GenreRevision(phrase: phrase, matches: matches, isRefinement: refining)
                }
            }
        }
    }

    private func receive(_ result: PlaylistGenerationResult, from base: PlaylistDraftRevision, isRegeneration: Bool) {
        if isRegeneration, result.selection.conflictingManualIDs.isEmpty, base.hasSamePicks(as: result) {
            notice = String(
                localized: "No other songs match these rules, so the draft stayed the same.",
                comment: "New Playlist note after Regenerate found no alternatives"
            )
            return
        }
        let conflicting = Set(result.selection.conflictingManualIDs)
        let rows = base.rows.filter { $0.origin == .manual && conflicting.contains($0.id) }
        if !rows.isEmpty {
            pendingConflict = PendingConflict(result: result, rows: rows)
            return
        }
        apply(result, selection: result.selection)
    }

    private func apply(_ result: PlaylistGenerationResult, selection: PlaylistSelection) {
        record(draft.applying(result, selection: selection))
        if !isNameEdited {
            name = result.interpretation.suggestedTitle
        }
        refinement = ""
        acceptedResultCount += 1
    }

    // MARK: - Edits

    func removeRows(at offsets: IndexSet) {
        guard isEditable else { return }
        record(draft.removing(at: offsets))
    }

    func moveRows(fromOffsets offsets: IndexSet, toOffset destination: Int) {
        guard isEditable else { return }
        record(draft.moving(fromOffsets: offsets, toOffset: destination))
    }

    func moveRow(_ id: UUID, by delta: Int) {
        guard isEditable else { return }
        let moved = draft.moving(rowID: id, by: delta)
        guard moved != draft else { return }
        record(moved)
    }

    func add(_ trackIDs: [UUID]) {
        guard isEditable else { return }
        let byID = Dictionary((candidates ?? []).map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        let tracks = trackIDs.compactMap { byID[$0] }
        guard !tracks.isEmpty else { return }
        record(draft.adding(tracks))
    }

    /// Restores the previous revision whole. Needs no generation.
    func undo() {
        guard isEditable, let previous else { return }
        draft = previous
        self.previous = nil
        clearNotice()
        reviewErrors = [:]
        if !isNameEdited {
            name = previous.interpretation?.suggestedTitle ?? ""
        }
    }

    private func record(_ revision: PlaylistDraftRevision) {
        previous = draft
        draft = revision
        clearNotice()
        reviewErrors = reviewErrors.filter { id, _ in revision.rows.contains { $0.id == id } }
    }

    func endPicking() {
        candidateTicket &+= 1
        candidates = nil
        candidateLoadFailure = nil
    }

    func loadCandidates() async {
        guard !Task.isCancelled else { return }
        endPicking()
        let ticket = candidateTicket
        do {
            let loaded = try await store.playlistCandidateTracks()
            guard !Task.isCancelled, ticket == candidateTicket else { return }
            candidates = loaded
        } catch is CancellationError {
            return
        } catch {
            guard !Task.isCancelled, ticket == candidateTicket else { return }
            candidateLoadFailure = (error as? LocalizedError)?.errorDescription ?? error.localizedDescription
        }
    }

    // MARK: - Save

    /// Starts the one write. The draft freezes before the task starts, so a
    /// second tap finds nothing to do. The task returns the created playlist,
    /// or `nil` with the draft kept and the problem shown.
    @discardableResult
    func save(onCreated: @escaping (PlaylistMutationSnapshot) -> Void = { _ in }) -> Task<PlaylistMutationSnapshot?, Never>? {
        guard canSave else { return nil }
        activity = .saving
        clearNotice()
        let name = name
        let details = details
        let entries = draft.rows.map { PlaylistDraftEntry(id: $0.id, origin: $0.origin) }
        let store = store
        return Task { [weak self] in
            if entries.isEmpty {
                do {
                    let playlist = try await store.createPlaylist(name: name, description: details, isSmart: false)
                    onCreated(playlist)
                    return playlist
                } catch {
                    self?.saveFailed(message: (error as? LocalizedError)?.errorDescription ?? error.localizedDescription)
                    return nil
                }
            }
            do throws(PlaylistDraftSaveError) {
                let playlist = try await store.createPopulatedPlaylist(name: name, description: details, entries: entries)
                onCreated(playlist)
                return playlist
            } catch {
                self?.saveBlocked(error)
                return nil
            }
        }
    }

    private func saveBlocked(_ error: PlaylistDraftSaveError) {
        activity = .idle
        switch error {
        case let .pickedTrackUnavailable(id), let .missingTrack(id), let .duplicateTrack(id):
            reviewErrors[id] = error
            notice = PlaylistDraftMessages.saveBlockedText(error)
        case .emptyName, .emptyTracks, .readOnly, .writeFailed, .cancelled:
            alert = PlaylistEditorAlert(message: PlaylistDraftMessages.saveBlockedText(error))
        }
    }

    private func saveFailed(message: String) {
        activity = .idle
        alert = PlaylistEditorAlert(message: message)
    }
}
