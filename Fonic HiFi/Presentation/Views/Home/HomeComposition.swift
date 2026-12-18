import Foundation
import SwiftUI

/// The Home header's time-of-day line. The hour boundaries come from
/// `ListeningPatternAnalyzer`, the same table the recommendations use, so the
/// header and the generated mix always describe the same part of the day.
enum HomeGreeting {
    static func timePeriod(
        at date: Date,
        calendar: Calendar = .current
    ) -> ListeningPatternAnalyzer.TimePeriod {
        ListeningPatternAnalyzer.timePeriod(for: calendar.component(.hour, from: date))
    }

    static func title(at date: Date, calendar: Calendar = .current) -> LocalizedStringResource {
        title(for: timePeriod(at: date, calendar: calendar))
    }

    static func title(for period: ListeningPatternAnalyzer.TimePeriod) -> LocalizedStringResource {
        switch period {
        case .morning:
            LocalizedStringResource("Good morning", comment: "Home header from 5 AM until noon")
        case .afternoon:
            LocalizedStringResource("Good afternoon", comment: "Home header from noon until 5 PM")
        case .evening:
            LocalizedStringResource("Good evening", comment: "Home header from 5 PM until 9 PM")
        case .lateNight:
            LocalizedStringResource("Late-night listening", comment: "Home header from 9 PM until 5 AM")
        }
    }
}

/// Recent additions split between the spotlight and the shelf below it, so a
/// track is featured once instead of in both places.
struct HomeRecentAdditions {
    let spotlight: [Track]
    let shelf: [Track]

    init(tracks: [Track], spotlightLimit: Int) {
        let count = min(max(spotlightLimit, 0), tracks.count)
        spotlight = Array(tracks.prefix(count))
        shelf = Array(tracks.dropFirst(count))
    }

    /// Standard sizes page through several spotlight cards; accessibility
    /// sizes show one full-width card, so the shelf starts at the second track.
    static func spotlightLimit(isAccessibilitySize: Bool) -> Int {
        isAccessibilitySize ? 1 : 5
    }
}

/// A playable "Made for You" collection. Each kind draws on its own library
/// set; an empty set hides its card instead of borrowing another shelf's tracks.
struct HomeCollection: Identifiable {
    enum Kind {
        /// The on-device mix. A placeholder while it is generated and the mix
        /// share this kind, so the mix replaces the placeholder in place.
        case generated
        case mix
        case favorites
        case rediscover
    }

    let kind: Kind
    let tracks: [Track]
    /// The generated mix's copy; `nil` for the local kinds and the placeholder.
    var generatedCopy: HomeGeneratedMixCopy?

    var id: Kind {
        kind
    }

    /// The generated kind before its mix is ready.
    var isPlaceholder: Bool {
        kind == .generated && tracks.isEmpty
    }

    /// The model's title is shown verbatim; the local kinds are localized.
    var title: Text {
        switch kind {
        case .generated: Text(verbatim: generatedCopy?.title ?? "")
        case .mix: Text("My Mix")
        case .favorites: Text("Favorites")
        case .rediscover: Text("Rediscover")
        }
    }

    var subtitle: Text {
        switch kind {
        case .generated: Text(verbatim: generatedCopy?.caption ?? "")
        case .mix: Text("Most played")
        case .favorites: Text("Tracks you love")
        case .rediscover: Text("Worth another listen")
        }
    }

    /// Home shows these sets only here: no other section repeats most played,
    /// favorite, or rediscover tracks. The on-device mix, when its slot is
    /// open, leads the row.
    static func madeForYou(
        generated: HomeGeneratedMixTile?,
        mostListened: [Track],
        favorites: [Track],
        rediscover: [Track]
    ) -> [HomeCollection] {
        let local = [
            HomeCollection(kind: .mix, tracks: mostListened),
            HomeCollection(kind: .favorites, tracks: favorites),
            HomeCollection(kind: .rediscover, tracks: rediscover),
        ].filter { !$0.tracks.isEmpty }

        switch generated {
        case nil:
            return local
        case .pending:
            return [HomeCollection(kind: .generated, tracks: [])] + local
        case let .playable(copy, tracks):
            return [HomeCollection(kind: .generated, tracks: tracks, generatedCopy: copy)] + local
        }
    }
}

/// What the generated mix's open slot shows.
enum HomeGeneratedMixTile {
    /// A generation is running and there is no earlier mix.
    case pending
    case playable(HomeGeneratedMixCopy, tracks: [Track])
}

/// A track the generated mix can show and play.
protocol HomeMixTrack: Identifiable where ID == UUID {
    /// No availability check has missed the file: the rule the recommendation
    /// candidates use, stricter than the local tiles' `isAvailable`.
    var isMixEligible: Bool { get }
}

extension Track: HomeMixTrack {
    var isMixEligible: Bool {
        unavailableCheckCount == 0
    }
}

/// Home's loads and the mix slot they decide, kept as one value so every
/// order of events can be tested without the view: which load is current,
/// whether a library revision waits for the first load or replaces the
/// running one, and which request owns the placeholder. HomeView only runs
/// the tasks this asks for.
@MainActor
struct HomeLoadCoordinator<TrackValue: HomeMixTrack> {
    enum RevisionAction: Equatable {
        /// The first load still blocks Home with its loading screen; one
        /// refresh follows it, and its reads stay current.
        case followUpQueued
        /// Load `request` replaces the running one now; its reads wait out
        /// the debounce.
        case refresh(UInt)
    }

    private(set) var gate = HomeLoadRequestGate()
    var mixSlot = HomeMixSlot<TrackValue>()
    /// A revision arrived while the first load blocked Home.
    private(set) var isFollowUpQueued = false
    /// The load showing the loading screen, until it publishes the shelves.
    private(set) var blockingRequest: UInt?
    /// The standalone New Playlist sheet covers Home: no load or generation runs.
    private(set) var isPaused = false
    /// A load has published the shelves. Until then Home shows its loading
    /// screen, so every load blocks, also one started after Home came back.
    private(set) var hasPublished = false

    func isCurrent(_ request: UInt) -> Bool {
        gate.isCurrent(request)
    }

    /// The standalone New Playlist sheet opened over Home. The running load and
    /// its generation stop; a held request keeps any placeholder until Home
    /// resumes, so the mix can still replace it in place.
    mutating func pause() {
        guard !isPaused else { return }
        isPaused = true
        _ = beginLoad(blocking: false)
    }

    /// The sheet closed. `true` when Home was paused and should refresh now.
    mutating func resume() -> Bool {
        guard isPaused else { return false }
        isPaused = false
        return true
    }

    /// A load starts now. It supersedes the running load and its mix work,
    /// and covers any queued follow-up. A placeholder passes to it. Before the
    /// first publication every load blocks.
    mutating func beginLoad(blocking: Bool) -> UInt {
        let request = gate.begin()
        isFollowUpQueued = false
        blockingRequest = blocking || !hasPublished ? request : nil
        mixSlot.beginLoad(request)
        return request
    }

    mutating func revisionArrived() -> RevisionAction {
        // A paused Home refreshes when it resumes; that load covers the revision.
        if isPaused {
            isFollowUpQueued = true
            return .followUpQueued
        }
        if let blockingRequest, gate.isCurrent(blockingRequest) {
            isFollowUpQueued = true
            return .followUpQueued
        }
        return .refresh(beginLoad(blocking: false))
    }

    /// Load `request` publishes its shelves and decides the slot.
    mutating func publish(
        _ request: UInt,
        mix outcome: HomeMixSlot<TrackValue>.LoadOutcome,
        kept: [TrackValue],
        rowOnScreen: Bool
    ) {
        guard gate.isCurrent(request) else { return }
        hasPublished = true
        if blockingRequest == request {
            blockingRequest = nil
        }
        mixSlot.applyLoad(outcome, request: request, kept: kept, rowOnScreen: rowOnScreen)
    }

    /// Load `request` ended: published, failed, cancelled or superseded. A
    /// placeholder it still owns closes unless its generation runs. Only the
    /// current request runs a queued follow-up; its new request is returned.
    mutating func loadEnded(_ request: UInt) -> UInt? {
        mixSlot.endLoad(request)
        if blockingRequest == request {
            blockingRequest = nil
        }
        guard gate.isCurrent(request), isFollowUpQueued else { return nil }
        return beginLoad(blocking: false)
    }

    /// Home disappeared: no load is current, nothing is queued and no
    /// placeholder stays.
    mutating func disappear() {
        gate.invalidate()
        isFollowUpQueued = false
        blockingRequest = nil
        isPaused = false
        mixSlot.stopGeneration()
    }
}

/// What the mix's prompt prints, read once per load.
struct HomeMixInputs {
    let candidates: [RecommendationCandidateData]
    let sessions: [ListeningSessionData]
}

/// The mix's part of one Home load. A failed mix read never fails the library
/// load: it is reported, the current mix is kept with its tracks read again,
/// and no model runs. Cancellation and supersession still end the load.
@MainActor
struct HomeMixLoad<TrackValue: HomeMixTrack> {
    struct Result {
        let outcome: HomeMixSlot<TrackValue>.LoadOutcome
        /// The current mix's tracks read again.
        let kept: [TrackValue]
        let inputs: HomeMixInputs?
    }

    var isModelAvailable: @MainActor () async -> Bool
    var readCandidates: @MainActor () async throws -> [RecommendationCandidateData]
    var readSessions: @MainActor () async throws -> [ListeningSessionData]
    var cachedMix: @MainActor ([ListeningSessionData], [RecommendationCandidateData]) -> TimeBasedGreeting?
    var resolve: @MainActor ([UUID]) throws -> [TrackValue]
    /// Whether this load may run the model: Home is on screen.
    var canRunModel: @MainActor () -> Bool
    /// Throws `CancellationError` once the load is cancelled or superseded.
    var checkCurrent: @MainActor () throws -> Void
    var report: @MainActor (Error) -> Void

    func run(current: TimeBasedGreeting?, currentTracks: [TrackValue]) async throws -> Result {
        var kept = currentTracks
        if let current {
            do {
                kept = try resolve(current.trackIDs)
            } catch is CancellationError {
                throw CancellationError()
            } catch {
                return failed(error, kept: currentTracks)
            }
        }

        let inputs: HomeMixInputs?
        do {
            inputs = try await readInputs()
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            return failed(error, kept: kept)
        }
        try checkCurrent()

        guard let inputs else {
            return Result(outcome: .noGeneration, kept: kept, inputs: nil)
        }
        if let cached = cachedMix(inputs.sessions, inputs.candidates) {
            do {
                return Result(outcome: .cached(cached, resolved: try resolve(cached.trackIDs)), kept: kept, inputs: inputs)
            } catch is CancellationError {
                throw CancellationError()
            } catch {
                return failed(error, kept: kept)
            }
        }
        // A reload while Home is hidden never runs the model.
        return Result(outcome: canRunModel() ? .generating : .noGeneration, kept: kept, inputs: inputs)
    }

    /// A failed mix read is reported once and runs no model this load.
    private func failed(_ error: Error, kept: [TrackValue]) -> Result {
        report(error)
        return Result(outcome: .noGeneration, kept: kept, inputs: nil)
    }

    /// `nil` when no mix can be generated: the model can't run or too few
    /// candidates are offered. Nothing is read when the model is unavailable.
    private func readInputs() async throws -> HomeMixInputs? {
        guard await isModelAvailable() else { return nil }
        try checkCurrent()
        let candidates = try await readCandidates()
        try checkCurrent()
        guard RecommendationService.offersEnoughCandidates(candidates) else { return nil }
        let sessions = try await readSessions()
        try checkCurrent()
        return HomeMixInputs(candidates: candidates, sessions: sessions)
    }
}

/// The on-device mix's slot at the head of Made for You: absent, pending while
/// a load or generation works on a mix with no earlier one, or playable.
///
/// The row stays still under a finger. A mix replaces the placeholder or an
/// earlier mix in place, and a refresh keeps the current mix, with its tracks
/// read again, until a new one is ready, also when the refresh fails or ends in
/// the local fallback. A slot that would newly open while the row is on screen
/// waits for Home's next appearance. The slot closes on screen only when it has
/// nothing to show: a first generation failed, or no model pick is left.
///
/// Every placeholder has an owner, the load or generation working on it. Each
/// exit of that work either hands it to a newer load or clears it, so
/// "Preparing a mix on device" never stays with nothing behind it.
struct HomeMixSlot<TrackValue: HomeMixTrack> {
    enum Phase: Equatable {
        case absent
        case pending
        case playable
    }

    /// What one Home load found for the mix, read with the local tiles.
    enum LoadOutcome {
        /// The model can't run, too few candidates were offered, a mix read
        /// failed, or a reload while Home is hidden found no cached mix.
        case noGeneration
        /// A cached model result for what the prompt prints now, with its
        /// tracks read again.
        case cached(TimeBasedGreeting, resolved: [TrackValue])
        /// No cached result, so this load's generation runs.
        case generating
    }

    /// The playable mix and its surviving tracks in mix order.
    private(set) var mix: TimeBasedGreeting?
    private(set) var tracks: [TrackValue] = []
    /// The load or generation the placeholder waits for; `nil` hides it.
    private(set) var pendingOwner: UInt?
    /// The load whose generation the slot waits for.
    private(set) var generatingRequest: UInt?
    /// A mix that was ready while the row was on screen and the slot closed.
    private(set) var waitingMix: TimeBasedGreeting?

    var phase: Phase {
        if mix != nil { return .playable }
        return pendingOwner != nil ? .pending : .absent
    }

    /// Load `request` begins and supersedes the last one's generation. A
    /// placeholder passes to it until it decides the slot.
    mutating func beginLoad(_ request: UInt) {
        generatingRequest = nil
        if pendingOwner != nil {
            pendingOwner = request
        }
    }

    /// Applies what load `request` found. `kept` is the current mix's tracks
    /// read again; `rowOnScreen` says Made for You is showing on visible Home.
    mutating func applyLoad(
        _ outcome: LoadOutcome,
        request: UInt,
        kept: [TrackValue],
        rowOnScreen: Bool
    ) {
        let wasOpen = phase != .absent
        generatingRequest = nil
        if mix != nil {
            keep(resolved: kept)
        }

        switch outcome {
        case .noGeneration:
            pendingOwner = nil
        case let .cached(greeting, resolved):
            let survivors = Self.displayableTracks(of: greeting, resolved: resolved)
            if survivors.isEmpty {
                pendingOwner = nil
            } else {
                open(greeting, tracks: survivors, opensOnScreen: !wasOpen && rowOnScreen)
            }
        case .generating:
            generatingRequest = request
            // The placeholder needs no earlier mix. It takes the place of an
            // open slot, or opens where it moves nothing.
            pendingOwner = mix == nil && (wasOpen || !rowOnScreen) ? request : nil
        }
    }

    /// Applies the generation of load `request`: a model result with its
    /// tracks read again, or `nil` for a failure or the local fallback.
    mutating func applyGeneration(
        _ result: TimeBasedGreeting?,
        resolved: [TrackValue],
        request: UInt,
        rowOnScreen: Bool
    ) {
        guard generatingRequest == request else { return }
        let wasOpen = phase != .absent
        generatingRequest = nil

        let survivors = result.map { Self.displayableTracks(of: $0, resolved: resolved) } ?? []
        if let result, !survivors.isEmpty {
            open(result, tracks: survivors, opensOnScreen: !wasOpen && rowOnScreen)
        } else {
            // A failed first generation has nothing to show; a kept mix stays.
            pendingOwner = nil
        }
    }

    /// Load `request` ended without handing its placeholder on: it failed,
    /// was cancelled, or decided the slot. A placeholder it still owns with no
    /// generation behind it closes.
    mutating func endLoad(_ request: UInt) {
        if pendingOwner == request, generatingRequest != request {
            pendingOwner = nil
        }
    }

    /// The generation of load `request` ended. One that ended without an
    /// answer (cancelled) closes the placeholder it owned.
    mutating func endGeneration(_ request: UInt) {
        guard generatingRequest == request else { return }
        generatingRequest = nil
        if pendingOwner == request {
            pendingOwner = nil
        }
    }

    /// Home disappeared: no load or generation works on the slot any more.
    mutating func stopGeneration() {
        generatingRequest = nil
        pendingOwner = nil
    }

    /// Opens a waiting mix at Home's next appearance, before its refresh.
    mutating func openWaitingMix(resolved: [TrackValue]) {
        guard let waitingMix else { return }
        self.waitingMix = nil
        guard mix == nil else { return }
        let survivors = Self.displayableTracks(of: waitingMix, resolved: resolved)
        guard !survivors.isEmpty else { return }
        mix = waitingMix
        tracks = survivors
        pendingOwner = nil
    }

    /// Keeps the mix with `resolved`, its tracks read again, and returns what
    /// the tile shows. Closes the slot when no model pick is left.
    @discardableResult
    mutating func keep(resolved: [TrackValue]) -> [TrackValue] {
        guard let mix else { return [] }
        let survivors = Self.displayableTracks(of: mix, resolved: resolved)
        if survivors.isEmpty {
            self.mix = nil
        }
        tracks = survivors
        return survivors
    }

    /// An accepted tap: the mix's tracks read again through `resolve`, and
    /// the ones to play, in mix order, once. They play even when the model's
    /// own picks are gone; the slot then closes. A failed read throws and
    /// leaves the slot and the queue as they were.
    mutating func tap(resolve: ([UUID]) throws -> [TrackValue]) throws -> [TrackValue] {
        guard let mix else { return [] }
        let resolved = try resolve(mix.trackIDs)
        keep(resolved: resolved)
        return Self.availableTracks(of: mix, resolved: resolved)
    }

    /// The mix's eligible tracks in mix order, each once.
    static func availableTracks(of mix: TimeBasedGreeting, resolved: [TrackValue]) -> [TrackValue] {
        var byID: [UUID: TrackValue] = [:]
        for track in resolved where track.isMixEligible {
            byID[track.id] = byID[track.id] ?? track
        }
        var seen = Set<UUID>()
        return mix.trackIDs.compactMap { id in
            seen.insert(id).inserted ? byID[id] : nil
        }
    }

    /// What the tile shows: the available tracks, or none when the mix is not
    /// the model's or none of the model's own picks survives. "Generated on
    /// device" never describes tracks the model did not choose.
    static func displayableTracks(of mix: TimeBasedGreeting, resolved: [TrackValue]) -> [TrackValue] {
        guard mix.source == .onDeviceModel else { return [] }
        let survivors = availableTracks(of: mix, resolved: resolved)
        let picks = Set(mix.modelPickedTrackIDs)
        return survivors.contains { picks.contains($0.id) } ? survivors : []
    }

    private mutating func open(_ greeting: TimeBasedGreeting, tracks survivors: [TrackValue], opensOnScreen: Bool) {
        if opensOnScreen {
            waitingMix = greeting
            return
        }
        mix = greeting
        tracks = survivors
        pendingOwner = nil
        waitingMix = nil
    }
}

/// Copy for the generated mix's tile in Made for You.
struct HomeGeneratedMixCopy {
    let title: String
    let caption: String
    let accessibilityValue: String

    init(
        mix: TimeBasedGreeting,
        trackCount: Int,
        locale: Locale = .current,
        bundle: Bundle = .main
    ) {
        title = Self.title(mood: mix.moodDescription, locale: locale, bundle: bundle)
        caption = String(
            localized: "Generated on device",
            bundle: bundle,
            locale: locale,
            comment: "Marks Home recommendations chosen or described by the on-device model"
        )
        accessibilityValue = [LocalizedFormatters.trackCount(trackCount, locale: locale, bundle: bundle), caption]
            .joined(separator: ", ")
    }

    /// The model's mood, verbatim, when it fits the tile's one line; a short
    /// localized title when it is blank or longer than the shared bound.
    static func title(mood: String, locale: Locale = .current, bundle: Bundle = .main) -> String {
        let mood = mood.trimmingCharacters(in: .whitespacesAndNewlines)
        if !mood.isEmpty, mood.count <= RecommendationService.mixTitleCharacterLimit {
            return mood
        }
        return String(
            localized: "Today's Mix",
            bundle: bundle,
            locale: locale,
            comment: "Title of the Home mix generated on device when the model's own title is blank or too long"
        )
    }
}
