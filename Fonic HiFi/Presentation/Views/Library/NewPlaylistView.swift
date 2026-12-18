//
//  NewPlaylistView.swift
//  Fonic HiFi
//

import SwiftUI

/// The standalone New Playlist sheet, from Library and Quick Actions. The
/// listener can name a playlist and create it empty, add songs by hand, or
/// describe one and let the on-device model draft it. Nothing is written
/// before Create; Cancel discards the draft and leaves playback alone.
/// Add to Playlist keeps its own manual sheet, `CreatePlaylistView`.
struct NewPlaylistView: View {
    private enum Field: Hashable {
        case name, details, request, refinement
    }

    @StateObject private var model: PlaylistDraftModel
    @FocusState private var focusedField: Field?
    @Environment(\.dismiss) private var dismiss
    @Environment(\.locale) private var locale
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var songsEditMode = EditMode.inactive
    @State private var showingTrackPicker = false
    @State private var showingGenrePicker = false

    private let loadGenres: @MainActor () async -> [String]
    private let onCreated: (PlaylistMutationSnapshot) -> Void

    init(
        generator: (any PlaylistGenerating)?,
        store: any PlaylistMutationStore & PlaylistDraftSaving,
        loadGenres: @escaping @MainActor () async -> [String],
        onCreated: @escaping (PlaylistMutationSnapshot) -> Void
    ) {
        _model = StateObject(wrappedValue: PlaylistDraftModel(generator: generator, store: store))
        self.loadGenres = loadGenres
        self.onCreated = onCreated
    }

    private var isSaving: Bool {
        model.activity == .saving
    }

    private var hasDraft: Bool {
        model.draft.isGenerated || !model.draft.rows.isEmpty
    }

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    TextField("Playlist Name", text: Binding(get: { model.name }, set: model.setName))
                        .focused($focusedField, equals: .name)
                        .accessibilityIdentifier("NewPlaylistNameField")
                    TextField("Description (optional)", text: Binding(get: { model.details }, set: model.setDetails), axis: .vertical)
                        .focused($focusedField, equals: .details)
                        .lineLimit(3 ... 6)
                }
                .disabled(!model.isEditable)

                describeSection

                if let notice = model.notice {
                    Section {
                        Label(notice, systemImage: "info.circle")
                            .accessibilityIdentifier("NewPlaylistNotice")
                        if let revision = model.genreRevision, !revision.matches.isEmpty || !model.libraryGenres.isEmpty {
                            Button("Choose Genre") { showingGenrePicker = true }
                        }
                    }
                }

                if let interpretation = model.draft.interpretation {
                    filtersSection(interpretation)
                }

                songsSection
            }
            .environment(\.editMode, $songsEditMode)
            .disabled(isSaving)
            .navigationTitle("New Playlist")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") {
                        model.discard()
                        dismiss()
                    }
                    .disabled(isSaving)
                }

                ToolbarItem(placement: .confirmationAction) {
                    if isSaving {
                        ProgressView()
                            .accessibilityLabel("Saving playlist")
                    } else {
                        Button("Create", action: save)
                            .disabled(!model.canSave)
                            .accessibilityIdentifier("NewPlaylistCreateButton")
                    }
                }
            }
            .animation(reduceMotion ? nil : .snappy, value: model.draft.rows.map(\.id))
        }
        // A draft or a save in progress is left only through Cancel or Create.
        .interactiveDismissDisabled(isSaving || hasDraft)
        .sheet(isPresented: $showingGenrePicker) {
            if let revision = model.genreRevision {
                PlaylistGenrePicker(matches: revision.matches, genres: model.libraryGenres, choose: model.chooseGenre)
            }
        }
        .sheet(isPresented: $showingTrackPicker, onDismiss: model.endPicking) {
            PlaylistTrackPickerView(
                tracks: model.availableTracks,
                isLoading: model.candidates == nil && model.candidateLoadFailure == nil,
                loadFailure: model.candidateLoadFailure,
                isSaving: false,
                failure: .constant(nil),
                onRetry: { await model.loadCandidates() }
            ) { trackIDs in
                model.add(trackIDs)
                return true
            }
            .task {
                await model.loadCandidates()
            }
        }
        .confirmationDialog(
            Text("Keep the songs you added?"),
            isPresented: Binding(
                get: { model.pendingConflict != nil },
                set: { if !$0 { model.dismissConflict() } }
            ),
            titleVisibility: .visible,
            presenting: model.pendingConflict
        ) { conflict in
            if conflict.result.keepingConflicts != nil {
                Button("Keep My Songs") { model.resolveConflict(keepingMySongs: true) }
            }
            Button("Follow the New Rules") { model.resolveConflict(keepingMySongs: false) }
            Button("Keep Current Draft", role: .cancel) { model.dismissConflict() }
        } message: { conflict in
            let count = LocalizedFormatters.trackCount(conflict.rows.count, locale: locale)
            if conflict.result.keepingConflicts != nil {
                Text("The new filters would remove \(count) you added. Keep these songs as exceptions or follow the new rules.")
            } else {
                Text("The new draft would remove \(count) you added because of a limit, missing details or a song no longer in your library.")
            }
        }
        .alert(
            "Unable to Create Playlist",
            isPresented: Binding(
                get: { model.alert != nil },
                set: { if !$0 { model.alert = nil } }
            ),
            presenting: model.alert
        ) { _ in
            Button("OK", role: .cancel) {}
        } message: { alert in
            Text(alert.message)
        }
        .playlistFailureFeedback(model.alert)
        .onChange(of: model.activity) { _, activity in
            if activity == .generating {
                announce(String(localized: "Creating the playlist on device", comment: "VoiceOver announcement when a playlist request starts"))
            } else if activity == .saving {
                announce(String(localized: "Saving playlist", comment: "VoiceOver announcement when saving a new playlist"))
            }
        }
        .onChange(of: model.acceptedResultCount) {
            announce(songSummary(model.draft))
        }
        .onChange(of: model.notice) { _, notice in
            if let notice { announce(notice) }
        }
        .task {
            await model.loadAvailability()
            if model.canDescribe {
                model.loadExamples(genres: await loadGenres())
            }
        }
        .onDisappear {
            model.discard()
        }
    }

    // MARK: - Sections

    @ViewBuilder
    private var describeSection: some View {
        if model.canDescribe {
            Section {
                TextField("Describe a playlist", text: Binding(get: { model.request }, set: model.setRequest), axis: .vertical)
                    .focused($focusedField, equals: .request)
                    .lineLimit(2 ... 5)
                    .disabled(!model.isEditable)
                    .accessibilityIdentifier("NewPlaylistDescribeField")
                if model.request.isEmpty, !model.draft.isGenerated {
                    ForEach(model.examples, id: \.self) { example in
                        Button {
                            model.setRequest(example)
                        } label: {
                            Label(example, systemImage: "text.badge.plus")
                        }
                        .accessibilityHint(Text("Fills in the description"))
                    }
                }
                if model.activity == .generating {
                    HStack {
                        ProgressView()
                        Text("Creating on device…")
                            .foregroundStyle(.secondary)
                        Spacer()
                        Button("Stop", action: model.cancelRequest)
                            .accessibilityIdentifier("NewPlaylistStopButton")
                    }
                } else {
                    Button(model.draft.isGenerated ? "Create a New Draft" : "Create Draft") {
                        focusedField = nil
                        model.describe()
                    }
                    .disabled(model.request.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || !model.isEditable)
                    .accessibilityIdentifier("NewPlaylistGenerateButton")
                }
            } header: {
                Text("Describe a Playlist")
            } footer: {
                Text("Your request runs on this device and never leaves it. You can still add songs yourself.")
            }
        } else if let note = model.availability.flatMap(PlaylistDraftMessages.availabilityNote) {
            Section {
                Text(note)
                    .foregroundStyle(.secondary)
                    .accessibilityIdentifier("NewPlaylistAvailabilityNote")
            } header: {
                Text("Describe a Playlist")
            }
        }
    }

    private func filtersSection(_ interpretation: PlaylistInterpretation) -> some View {
        let lines = PlaylistCriteriaSummary.lines(for: interpretation.request, comparedTo: model.draft.priorRequest, locale: locale)
        return Section {
            ForEach(lines) { line in
                VStack(alignment: .leading, spacing: DesignTokens.Spacing.small) {
                    Text(verbatim: line.text)
                    if let change = line.change {
                        Text(change == .removed ? "Removed" : "Changed")
                            .font(.caption.weight(.semibold))
                            .foregroundStyle(.tint)
                    }
                }
                .accessibilityElement(children: .combine)
            }
            if let shortfall = model.draft.shortfall {
                Label(PlaylistDraftMessages.shortfallText(shortfall, locale: locale), systemImage: "exclamationmark.circle")
                    .accessibilityIdentifier("NewPlaylistShortfall")
                if let suggestion = PlaylistDraftSuggestion.forShortfall(of: interpretation.request.criteria) {
                    Button(suggestion.title) {
                        focusedField = nil
                        model.accept(suggestion)
                    }
                    .disabled(!model.isEditable)
                    .accessibilityIdentifier("NewPlaylistShortfallSuggestion")
                }
            }
            TextField("Refine, for example “more favorites”", text: Binding(get: { model.refinement }, set: model.setRefinement), axis: .vertical)
                .focused($focusedField, equals: .refinement)
                .lineLimit(1 ... 3)
                .disabled(!model.isEditable)
                .accessibilityIdentifier("NewPlaylistRefineField")
            Button("Refine") {
                focusedField = nil
                model.refine()
            }
            .disabled(model.refinement.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || !model.isEditable)
            .accessibilityIdentifier("NewPlaylistRefineButton")
            Button("Regenerate") {
                focusedField = nil
                model.regenerate()
            }
            .disabled(!model.isEditable)
            .accessibilityIdentifier("NewPlaylistRegenerateButton")
        } header: {
            Text("Interpreted on Device")
        } footer: {
            if let note = PlaylistDraftMessages.rankingNote(model.draft.ranking) {
                Text(note)
            }
        }
    }

    private var songsSection: some View {
        Section {
            if model.draft.rows.isEmpty {
                Text(model.draft.isGenerated
                    ? "No songs in this draft. Undo, refine the rules, or add songs yourself."
                    : "No songs yet. Add songs, or create the playlist empty.")
                    .foregroundStyle(.secondary)
            }
            ForEach(model.draft.rows) { row in
                NewPlaylistDraftRowView(row: row, reviewError: model.reviewErrors[row.id])
                    .accessibilityActions {
                        if model.isEditable, model.draft.rows.first?.id != row.id {
                            Button("Move Up") { move(row, by: -1) }
                        }
                        if model.isEditable, model.draft.rows.last?.id != row.id {
                            Button("Move Down") { move(row, by: 1) }
                        }
                    }
            }
            .onDelete(perform: model.isEditable ? { model.removeRows(at: $0) } : nil)
            .onMove(perform: model.isEditable ? { model.moveRows(fromOffsets: $0, toOffset: $1) } : nil)

            Button("Add Songs", systemImage: "plus") {
                showingTrackPicker = true
            }
            .disabled(!model.isEditable)
            .accessibilityIdentifier("NewPlaylistAddSongsButton")
        } header: {
            VStack(alignment: .leading, spacing: DesignTokens.Spacing.small) {
                ViewThatFits(in: .horizontal) {
                    HStack {
                        Text("Songs")
                        Spacer()
                        songActions
                    }
                    VStack(alignment: .leading) {
                        Text("Songs")
                        songActions
                    }
                }
                if !model.draft.rows.isEmpty {
                    Text(verbatim: songSummary(model.draft))
                        .textCase(nil)
                }
            }
        }
    }

    private var songActions: some View {
        HStack(spacing: DesignTokens.Spacing.medium) {
            if model.previous != nil {
                Button("Undo", action: model.undo)
                    .frame(minWidth: 44, minHeight: 44)
                    .accessibilityIdentifier("NewPlaylistUndoButton")
            }
            if !model.draft.rows.isEmpty {
                Button(songsEditMode.isEditing ? "Done" : "Edit") {
                    songsEditMode = songsEditMode.isEditing ? .inactive : .active
                }
                .frame(minWidth: 44, minHeight: 44)
            }
        }
        .disabled(!model.isEditable)
    }

    // MARK: - Actions

    private func move(_ row: PlaylistDraftRow, by delta: Int) {
        model.moveRow(row.id, by: delta)
        guard let index = model.draft.rows.firstIndex(where: { $0.id == row.id }) else { return }
        announce(String(localized: "Moved to position \(index + 1) of \(model.draft.rows.count)", comment: "VoiceOver after moving a playlist song"))
    }

    /// The draft freezes as the button is tapped; the sheet closes once the
    /// playlist exists, and the creation callback runs once.
    private func save() {
        model.save { playlist in
            onCreated(playlist)
            dismiss()
        }
    }

    private func songSummary(_ draft: PlaylistDraftRevision) -> String {
        let count = LocalizedFormatters.trackCount(draft.rows.count, locale: locale)
        guard draft.totalDuration > 0 else { return count }
        let duration = PlaylistCriteriaSummary.durationText(draft.totalDuration, locale: locale)
        return String(localized: "\(count), \(duration)", locale: locale, comment: "Playlist track count and duration")
    }

    private func announce(_ text: String) {
        AccessibilityNotification.Announcement(text).post()
    }
}

/// A draft song: title, artist and length, who added it, and whether a save
/// found it unavailable.
private struct NewPlaylistDraftRowView: View {
    let row: PlaylistDraftRow
    let reviewError: PlaylistDraftSaveError?
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize

    var body: some View {
        let largeText = dynamicTypeSize.isAccessibilitySize
        HStack(alignment: largeText ? .top : .center, spacing: DesignTokens.Spacing.medium) {
            LazyArtworkView(trackId: row.track.id, size: 40, cornerRadius: 6)
                .accessibilityHidden(true)

            VStack(alignment: .leading, spacing: 2) {
                Text(row.track.title)
                    .lineLimit(largeText ? nil : 2)
                Text(verbatim: row.track.artist)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(largeText ? nil : 1)
                if largeText { durationText }
                if row.origin == .manual {
                    Text("Added by you")
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                }
                if let reviewError {
                    Label {
                        switch reviewError {
                        case .missingTrack: Text("Not in Library")
                        case .duplicateTrack: Text("Duplicate")
                        default: Text("Unavailable")
                        }
                    } icon: {
                        Image(systemName: "exclamationmark.triangle.fill")
                    }
                    .font(.caption)
                    .foregroundStyle(.orange)
                }
            }

            if !largeText {
                Spacer(minLength: DesignTokens.Spacing.small)
                durationText
            }
        }
        .frame(minHeight: 44)
        .accessibilityElement(children: .combine)
    }

    private var durationText: some View {
        Text(Duration.seconds(LocalizedFormatters.playbackSeconds(row.track.duration)), format: .time(pattern: .minuteSecond))
            .font(.caption)
            .foregroundStyle(.secondary)
            .monospacedDigit()
    }
}

private struct PlaylistGenrePicker: View {
    let matches: [String]
    let genres: [String]
    let choose: (String) -> Void
    @State private var search = ""
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            List {
                if !matches.isEmpty {
                    Section("Suggested Genres") { choices(matches) }
                }
                Section("Library Genres") { choices(genres) }
            }
            .searchable(text: $search)
            .navigationTitle("Choose Genre")
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") { dismiss() }
                }
            }
        }
    }

    private func choices(_ options: [String]) -> some View {
        ForEach(options.filter { search.isEmpty || $0.localizedStandardContains(search) }, id: \.self) { genre in
            Button {
                choose(genre)
                dismiss()
            } label: {
                Text(verbatim: genre)
            }
        }
    }
}
