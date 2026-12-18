//
//  PlaylistDraft.swift
//  Fonic HiFi
//

import Foundation

/// One song in the New Playlist draft, and who put it there.
struct PlaylistDraftRow: Identifiable, Equatable, Sendable {
    let track: PlaylistTrackSnapshot
    let origin: PlaylistDraftEntry.Origin

    var id: UUID {
        track.id
    }
}

/// One revision of the draft. Undo restores a whole revision: its rows in
/// order with their origins, its accepted criteria and what it reported.
/// Nothing here is saved except the rows.
struct PlaylistDraftRevision: Equatable, Sendable {
    var rows: [PlaylistDraftRow] = []
    /// The last accepted interpretation; `nil` while the draft is manual.
    var interpretation: PlaylistInterpretation?
    /// Independent of the single undo level, which also records song edits.
    var priorRequest: PlaylistRequest?
    var arrangedIDs: Set<UUID> = []
    /// Songs the listener removed. Later generations leave them out.
    var removedIDs: [UUID] = []
    var ranking: PlaylistGenerationResult.Ranking?
    var shortfall: PlaylistSelection.Shortfall?
    var satisfiedDuration: TimeInterval?

    var isGenerated: Bool {
        interpretation != nil
    }

    var pickedIDs: [UUID] {
        rows.filter { $0.origin == .picked }.map(\.id)
    }

    var manualIDs: [UUID] {
        rows.filter { $0.origin == .manual }.map(\.id)
    }

    var totalDuration: TimeInterval {
        rows.reduce(0) { total, row in
            total + (row.track.duration.isFinite ? max(0, row.track.duration) : 0)
        }
    }

    /// Fill the gaps around surviving hand additions and arranged songs in
    /// the new ranking order. A move never changes a pick's save policy.
    func applying(_ result: PlaylistGenerationResult, selection: PlaylistSelection) -> PlaylistDraftRevision {
        let selected = Dictionary(selection.tracks.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        let anchored = arrangedIDs.union(manualIDs)
        var picks = selection.tracks.filter { !anchored.contains($0.id) }.makeIterator()
        var revised: [PlaylistDraftRow] = []
        for (index, row) in rows.enumerated() where anchored.contains(row.id) {
            guard let track = selected[row.id] else { continue }
            while revised.count < index, let pick = picks.next() {
                revised.append(PlaylistDraftRow(track: pick, origin: .picked))
            }
            revised.append(PlaylistDraftRow(track: track, origin: row.origin))
        }
        revised += picks.map { PlaylistDraftRow(track: $0, origin: .picked) }
        return PlaylistDraftRevision(
            rows: revised,
            interpretation: result.interpretation,
            priorRequest: interpretation?.request == result.interpretation.request ? priorRequest : interpretation?.request,
            arrangedIDs: arrangedIDs.intersection(selected.keys),
            removedIDs: removedIDs,
            ranking: revised.contains { $0.origin == .picked } ? result.ranking : nil,
            shortfall: selection.shortfall,
            satisfiedDuration: selection.shortfall == nil ? selection.totalDuration : nil
        )
    }

    /// Whether a regeneration came back with the same picks, so there was
    /// no alternative to offer.
    func hasSamePicks(as result: PlaylistGenerationResult) -> Bool {
        let manualIDs = Set(manualIDs)
        let picks = result.selection.tracks.map(\.id).filter { !manualIDs.contains($0) }
        return Set(picks) == Set(pickedIDs)
    }

    /// Removes rows; Fonic will not pick them again in this draft.
    func removing(at offsets: IndexSet) -> PlaylistDraftRevision {
        var revised = self
        let removed = offsets.filter(rows.indices.contains).map { rows[$0].id }
        revised.rows.remove(atOffsets: offsets)
        revised.removedIDs += removed.filter { !removedIDs.contains($0) }
        revised.arrangedIDs.subtract(removed)
        revised.updateSummaryAfterEdit()
        return revised
    }

    /// Reorders rows. Each row keeps its origin.
    func moving(fromOffsets offsets: IndexSet, toOffset destination: Int) -> PlaylistDraftRevision {
        var revised = self
        revised.rows.move(fromOffsets: offsets, toOffset: destination)
        for index in rows.indices where rows[index].id != revised.rows[index].id {
            revised.arrangedIDs.insert(rows[index].id)
        }
        return revised
    }

    /// Moves one row up (negative) or down by `delta` places, for VoiceOver.
    func moving(rowID: UUID, by delta: Int) -> PlaylistDraftRevision {
        guard let index = rows.firstIndex(where: { $0.id == rowID }) else { return self }
        let target = min(max(index + delta, 0), rows.count - 1)
        guard target != index else { return self }
        return moving(fromOffsets: IndexSet(integer: index), toOffset: target > index ? target + 1 : target)
    }

    /// Adds songs by hand at the end. A hand-added song is manual even if
    /// Fonic picked it before, and adding it again undoes its removal.
    func adding(_ tracks: [PlaylistTrackSnapshot]) -> PlaylistDraftRevision {
        var revised = self
        var present = Set(rows.map(\.id))
        let added = tracks.filter { present.insert($0.id).inserted }
        revised.rows += added.map { PlaylistDraftRow(track: $0, origin: .manual) }
        let addedIDs = Set(added.map(\.id))
        revised.removedIDs.removeAll { addedIDs.contains($0) }
        revised.updateSummaryAfterEdit()
        return revised
    }

    private mutating func updateSummaryAfterEdit() {
        guard let target = interpretation?.request.target else { return }
        if pickedIDs.isEmpty { ranking = nil }
        // A deliberate stop at the closest duration is not a shortage.
        if case .aboutMinutes = target, let satisfiedDuration, totalDuration >= satisfiedDuration {
            shortfall = nil
            return
        }
        shortfall = rows.isEmpty ? nil : PlaylistSelection.shortfall(for: target, count: rows.count, duration: totalDuration)
    }
}

/// The interpreted rules as the lines the sheet lists, one per rule.
struct PlaylistCriteriaLine: Identifiable, Equatable {
    enum Field: Hashable {
        case genres, excludedGenres, artists, excludedArtists, years, favoritesOnly
        case neverPlayed, recency, artistLimit, target, mood, preferences
    }

    let field: Field
    let text: String
    enum Change: Equatable {
        case changed, removed
    }
    var change: Change?

    var id: Field {
        field
    }
}

enum PlaylistCriteriaSummary {
    static func lines(
        for request: PlaylistRequest,
        comparedTo prior: PlaylistRequest? = nil,
        locale: Locale = .current,
        bundle: Bundle = .main
    ) -> [PlaylistCriteriaLine] {
        let criteria = request.criteria
        let list = { (names: [String]) in ListFormatter.localizedString(byJoining: names) }
        var lines: [PlaylistCriteriaLine] = []
        func add(_ field: PlaylistCriteriaLine.Field, _ text: String) {
            lines.append(PlaylistCriteriaLine(field: field, text: text))
        }

        if !criteria.genres.isEmpty {
            add(.genres, String(localized: "Genres: \(list(criteria.genres))", bundle: bundle, locale: locale, comment: "Interpreted playlist rule listing library genres"))
        }
        if !criteria.excludedGenres.isEmpty {
            add(.excludedGenres, String(localized: "Excluding genres: \(list(criteria.excludedGenres))",
                bundle: bundle, locale: locale,
                comment: "Interpreted playlist rule listing excluded genres"))
        }
        if !criteria.artists.isEmpty {
            add(.artists, String(localized: "Artists: \(list(criteria.artists))", bundle: bundle, locale: locale, comment: "Interpreted playlist rule listing artists"))
        }
        if !criteria.excludedArtists.isEmpty {
            add(.excludedArtists, String(localized: "Excluding artists: \(list(criteria.excludedArtists))",
                bundle: bundle, locale: locale,
                comment: "Interpreted playlist rule listing excluded artists"))
        }
        switch (criteria.fromYear, criteria.throughYear) {
        case let (from?, through?):
            add(.years, String(localized: "Years \(String(from))–\(String(through))",
                bundle: bundle, locale: locale,
                comment: "Interpreted playlist rule: an inclusive range of release years"))
        case let (from?, nil):
            add(.years, String(localized: "Released in \(String(from)) or later", bundle: bundle, locale: locale, comment: "Interpreted playlist rule: earliest release year"))
        case let (nil, through?):
            add(.years, String(localized: "Released in \(String(through)) or earlier", bundle: bundle, locale: locale, comment: "Interpreted playlist rule: latest release year"))
        case (nil, nil):
            break
        }
        if criteria.favoritesOnly {
            add(.favoritesOnly, String(localized: "Favorites only", bundle: bundle, locale: locale, comment: "Interpreted playlist rule"))
        }
        if criteria.neverPlayed {
            add(.neverPlayed, String(localized: "Never played", bundle: bundle, locale: locale, comment: "Interpreted playlist rule"))
        }
        if let days = criteria.notPlayedInDays {
            add(.recency, String(localized: "Not played in the last \(dayCount(days, locale: locale))",
                bundle: bundle, locale: locale,
                comment: "Interpreted playlist rule; the value is a number of days"))
        }
        if let limit = criteria.maxPerArtist {
            add(.artistLimit, String(localized: "At most \(String(limit)) per artist", bundle: bundle, locale: locale, comment: "Interpreted playlist rule: songs per artist"))
        }
        let target = targetText(request.target, locale: locale, bundle: bundle)
        add(.target, criteria.target == nil
            ? String(localized: "\(target) (default)", bundle: bundle, locale: locale, comment: "A playlist length Fonic assumed because the request named none")
            : target)
        if let mood = criteria.mood {
            add(.mood, String(localized: "Mood: \(mood)", bundle: bundle, locale: locale, comment: "Interpreted playlist rule; the mood is the listener's words"))
        }
        if !criteria.preferences.isEmpty {
            let names = criteria.preferences.map { preferenceName($0, locale: locale, bundle: bundle) }
            add(.preferences, String(localized: "Prefers \(list(names))", bundle: bundle, locale: locale, comment: "Interpreted playlist ranking preferences"))
        }
        guard let prior else { return lines }
        let previous = Self.lines(for: prior, locale: locale, bundle: bundle)
        let before = Dictionary(uniqueKeysWithValues: previous.map { ($0.field, $0.text) })
        for index in lines.indices where before[lines[index].field] != lines[index].text {
            lines[index].change = .changed
        }
        let current = Set(lines.map(\.field))
        for line in previous where !current.contains(line.field) {
            lines.append(PlaylistCriteriaLine(field: line.field, text: line.text, change: .removed))
        }
        return lines
    }

    static func targetText(_ target: PlaylistRequest.Target, locale: Locale = .current, bundle: Bundle = .main) -> String {
        switch target {
        case let .count(count):
            LocalizedFormatters.trackCount(count, locale: locale, bundle: bundle)
        case let .aboutMinutes(minutes):
            String(localized: "About \(durationText(TimeInterval(minutes) * 60, locale: locale))", bundle: bundle, locale: locale, comment: "Approximate playlist length")
        case let .atMostMinutes(minutes):
            String(localized: "At most \(durationText(TimeInterval(minutes) * 60, locale: locale))", bundle: bundle, locale: locale, comment: "Strict maximum playlist length")
        }
    }

    static func durationText(_ seconds: TimeInterval, locale: Locale = .current) -> String {
        let style = Duration.UnitsFormatStyle(allowedUnits: [.hours, .minutes, .seconds], width: .wide)
        let time = LocalizedFormatters.playbackSeconds(seconds)
        return Duration.seconds(time > 0 ? max(1, time.rounded()) : 0).formatted(style.locale(locale))
    }

    private static func dayCount(_ days: Int, locale: Locale) -> String {
        let formatter = DateComponentsFormatter()
        var calendar = Calendar.current
        calendar.locale = locale
        formatter.calendar = calendar
        formatter.allowedUnits = [.day]
        formatter.unitsStyle = .full
        return formatter.string(from: DateComponents(day: days)) ?? String(days)
    }

    private static func preferenceName(_ preference: PlaylistRequest.Preference, locale: Locale, bundle: Bundle) -> String {
        switch preference {
        case .favorites:
            String(localized: "favorites", bundle: bundle, locale: locale, comment: "Playlist ranking preference, listed after Prefers")
        case .rarelyPlayed:
            String(localized: "rarely played songs", bundle: bundle, locale: locale, comment: "Playlist ranking preference, listed after Prefers")
        case .frequentlyPlayed:
            String(localized: "often played songs", bundle: bundle, locale: locale, comment: "Playlist ranking preference, listed after Prefers")
        case .leastRecent:
            String(localized: "songs not heard lately", bundle: bundle, locale: locale, comment: "Playlist ranking preference, listed after Prefers")
        }
    }
}

/// One specific change the sheet offers when a draft came up short. The
/// listener accepts it before anything is generated again.
enum PlaylistDraftSuggestion: Equatable {
    case widenYears(from: Int?, through: Int?)
    case includeRecentlyPlayed
    case includeNonFavorites
    case includePlayedSongs
    case allowMorePerArtist

    /// The first rule worth loosening, or `nil` when none narrows the draft.
    static func forShortfall(of criteria: PlaylistRequest.Criteria) -> PlaylistDraftSuggestion? {
        if criteria.fromYear != nil || criteria.throughYear != nil {
            return .widenYears(
                from: criteria.fromYear.map { max(1, $0 - 5) },
                through: criteria.throughYear.map { min(9999, $0 + 5) }
            )
        }
        if criteria.notPlayedInDays != nil { return .includeRecentlyPlayed }
        if criteria.favoritesOnly { return .includeNonFavorites }
        if criteria.neverPlayed { return .includePlayedSongs }
        if criteria.maxPerArtist != nil { return .allowMorePerArtist }
        return nil
    }

    func applied(to criteria: PlaylistRequest.Criteria) -> PlaylistRequest.Criteria {
        var widened = criteria
        switch self {
        case let .widenYears(from, through):
            widened.fromYear = from
            widened.throughYear = through
        case .includeRecentlyPlayed:
            widened.notPlayedInDays = nil
        case .includeNonFavorites:
            widened.favoritesOnly = false
        case .includePlayedSongs:
            widened.neverPlayed = false
        case .allowMorePerArtist:
            widened.maxPerArtist = nil
        }
        return widened
    }

    var title: String {
        switch self {
        case let .widenYears(from?, through?):
            String(localized: "Widen to \(String(from))–\(String(through))", comment: "Button that widens a playlist's year range")
        case let .widenYears(from?, nil):
            String(localized: "Start from \(String(from))", comment: "Button that moves a playlist's earliest year back")
        case let .widenYears(nil, through?):
            String(localized: "Go up to \(String(through))", comment: "Button that moves a playlist's latest year forward")
        case .widenYears(nil, nil):
            String(localized: "Widen the Years", comment: "Button that widens a playlist's year range")
        case .includeRecentlyPlayed:
            String(localized: "Include Recently Played Songs", comment: "Button that drops a playlist's not-played-lately rule")
        case .includeNonFavorites:
            String(localized: "Include Songs That Aren't Favorites", comment: "Button that drops a playlist's favorites-only rule")
        case .includePlayedSongs:
            String(localized: "Include Songs You've Played", comment: "Button that drops a playlist's never-played rule")
        case .allowMorePerArtist:
            String(localized: "Allow More Songs per Artist", comment: "Button that drops a playlist's per-artist limit")
        }
    }
}

/// The sheet's words for what generation, availability and saving reported.
enum PlaylistDraftMessages {
    /// Why describing a playlist is unavailable, or `nil` when it is available.
    static func availabilityNote(_ availability: PlaylistModelAvailability) -> String? {
        switch availability {
        case .available:
            nil
        case .disabled:
            String(localized: "Turn on Apple Intelligence in Settings to describe a playlist.", comment: "New Playlist note when Apple Intelligence is off")
        case .notReady:
            String(localized: "The on-device model is still getting ready. You can describe a playlist later.", comment: "New Playlist note while the model downloads")
        case .ineligible, .unavailable:
            String(localized: "Describing a playlist isn't available on this device.", comment: "New Playlist note when the on-device model can't run")
        }
    }

    static func text(for error: PlaylistGenerationError) -> String {
        switch error {
        case let .unavailable(availability):
            availabilityNote(availability)
                ?? String(localized: "The on-device model isn't available right now. Try again.", comment: "Playlist generation failure")
        case let .invalidRequest(issue):
            text(for: issue)
        case .emptyPrompt:
            String(localized: "Describe the playlist you want first.", comment: "Playlist generation failure")
        case .inputTooLong:
            String(localized: "This request is too long for the on-device model. Shorten it and try again.", comment: "Playlist generation failure")
        case .refused:
            String(localized: "The on-device model can't help with this request. Try describing it differently.", comment: "Playlist generation failure")
        case .unsupportedLanguage:
            String(localized: "Try describing the playlist in a supported language, or add songs yourself.", comment: "Unsupported playlist request language")
        case .timedOut:
            String(localized: "This took too long. Try again.", comment: "Playlist generation failure")
        case .libraryReadFailed:
            String(localized: "Your library couldn't be read. Try again.", comment: "Playlist generation failure")
        case .tokenCountingFailed, .invalidOutput, .generationFailed, .cancelled:
            String(localized: "The playlist couldn't be created. Try again, or add songs yourself.", comment: "Playlist generation failure")
        }
    }

    static func text(for issue: PlaylistRequest.Issue) -> String {
        switch issue {
        case let .unresolvedGenre(phrase, matches) where matches.isEmpty:
            String(localized: "No genre in your library matches “\(phrase)”. Try another genre, or add songs yourself.",
                comment: "Playlist request problem; the phrase is the listener's words")
        case let .unresolvedGenre(phrase, matches):
            String(localized: "“\(phrase)” could mean \(ListFormatter.localizedString(byJoining: matches)). Name the genre you want.",
                comment: "Playlist request problem; lists the library genres that match the listener's words")
        case .conflictingRequirements:
            String(localized: "Some of these rules contradict each other. Change one and try again.", comment: "Playlist request problem")
        case .unsupportedRequirement:
            String(localized: "Fonic can't choose songs by tempo, energy or how they sound. Describe genres, years, artists or how often you play them.",
                comment: "Playlist request problem")
        case .invalidYears, .invalidDays, .invalidArtistLimit, .invalidTarget, .invalidText:
            String(localized: "Some values in this request are out of range. Adjust them and try again.", comment: "Playlist request problem")
        }
    }

    static func shortfallText(_ shortfall: PlaylistSelection.Shortfall, locale: Locale = .current) -> String {
        switch shortfall {
        case .noMatches:
            String(localized: "No songs in your library match these rules.", comment: "New Playlist result with nothing selected")
        case let .tracks(missing):
            String(localized: "\(LocalizedFormatters.trackCount(missing, locale: locale)) short of the length you asked for.",
                comment: "New Playlist result below the requested number of songs")
        case let .seconds(missing):
            String(localized: "\(PlaylistCriteriaSummary.durationText(missing, locale: locale)) short of the length you asked for.",
                comment: "New Playlist result below the requested duration")
        }
    }

    static func rankingNote(_ ranking: PlaylistGenerationResult.Ranking?) -> String? {
        switch ranking {
        case .onDevice:
            String(localized: "The on-device model ranked the suggested songs for this mood.", comment: "Attribution for the original suggestions")
        case .localFallback:
            String(localized: "Fonic ranked the suggestions locally because the on-device model couldn't order this mood.", comment: "Local fallback for mood ranking")
        case .local, nil:
            nil
        }
    }

    static func saveBlockedText(_ error: PlaylistDraftSaveError) -> String {
        switch error {
        case .pickedTrackUnavailable:
            String(localized: "A song Fonic picked is no longer available. Remove it to save.", comment: "New Playlist save blocked by an unavailable song")
        case .missingTrack:
            String(localized: "A song is no longer in your library. Remove it to save.", comment: "New Playlist save blocked by a deleted song")
        case .duplicateTrack:
            String(localized: "A song appears twice. Remove one to save.", comment: "New Playlist save blocked by a duplicate")
        case .emptyName:
            String(localized: "Enter a name for the playlist.", comment: "New Playlist save blocked by an empty name")
        case .emptyTracks:
            String(localized: "Add a song first.", comment: "New Playlist save blocked by an empty draft")
        case .readOnly:
            String(localized: "Your library can't be changed right now.", comment: "New Playlist save blocked in recovery mode")
        case .writeFailed, .cancelled:
            String(localized: "The playlist couldn't be saved. Try again.", comment: "New Playlist save failure")
        }
    }
}
