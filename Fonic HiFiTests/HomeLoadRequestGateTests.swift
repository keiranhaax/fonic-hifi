import XCTest
@testable import Fonic_HiFi

@MainActor
final class HomeLoadRequestGateTests: XCTestCase {
    /// P-HOM-02: appearances consume the revision they read, including a revision repeated by an observer.
    func testRepeatedRevisionEventsReloadOnceBetweenAppearances() async {
        await forAll({ rng in
            (0 ..< 30).map { _ in Int.random(in: 0 ... 3, using: &rng) }
        }) { events in
            var tracker = HomeLibraryRevisionTracker()
            var current: UInt64 = 0
            var consumed: UInt64?
            for event in events {
                if event == 0 {
                    tracker.recordLoad(at: current)
                    consumed = current
                } else {
                    if event == 1 { current += 1 }
                    let reload = tracker.shouldReload(for: current)
                    try require(reload == (consumed != nil && consumed != current), "incorrect reload at revision \(current)")
                    if reload { consumed = current }
                }
            }
        }
    }

    func testNewRequestInvalidatesOlderRequest() {
        var gate = HomeLoadRequestGate()

        let firstRequest = gate.begin()
        let secondRequest = gate.begin()

        XCTAssertFalse(gate.isCurrent(firstRequest))
        XCTAssertTrue(gate.isCurrent(secondRequest))
    }

    func testInvalidationRejectsCurrentRequest() {
        var gate = HomeLoadRequestGate()
        let request = gate.begin()

        gate.invalidate()

        XCTAssertFalse(gate.isCurrent(request))
    }

    func testNeverCompletingGreetingDoesNotBlockReadyLibraryContent() {
        var phase = HomeLoadPhase()

        phase.beginGreetingLoad()
        phase.finishLibraryLoad()

        XCTAssertEqual(phase.greeting, .loading)
        XCTAssertFalse(
            phase.blocksHomeContent,
            "Library-backed Home content must render without awaiting the model"
        )
    }

    // MARK: - Library revisions

    func testRevisionBeforeTheFirstLoadDoesNotReload() {
        var tracker = HomeLibraryRevisionTracker()

        XCTAssertFalse(
            tracker.shouldReload(for: 3),
            "The first load reads the current library, so nothing reloads before it starts"
        )
    }

    func testReplayedRevisionOfTheLoadedLibraryDoesNotReload() {
        var tracker = HomeLibraryRevisionTracker()
        tracker.recordLoad(at: 4)

        XCTAssertFalse(tracker.shouldReload(for: 4))
    }

    func testImportFinishingWhileHomeIsVisibleReloadsOnce() {
        var tracker = HomeLibraryRevisionTracker()
        tracker.recordLoad(at: 0)

        XCTAssertTrue(
            tracker.shouldReload(for: 1),
            "An import from the empty state must replace the welcome screen without leaving the tab"
        )
        XCTAssertFalse(tracker.shouldReload(for: 1))
        XCTAssertTrue(tracker.shouldReload(for: 2))
    }

    func testAppearanceReloadRecordsWhatItReadSoNoSecondReloadFollows() {
        var tracker = HomeLibraryRevisionTracker()
        tracker.recordLoad(at: 0)
        XCTAssertTrue(tracker.shouldReload(for: 1), "A revision while Home is hidden still reloads it")

        tracker.recordLoad(at: 1)
        XCTAssertFalse(tracker.shouldReload(for: 1))
    }

    // MARK: - Generated mix across requests

    /// A delayed first request is superseded by a second one that fails; its
    /// late answer arrives afterwards. Then Home hides, reloads while hidden
    /// and comes back. No step may leave a placeholder or let the superseded
    /// answer in.
    func testSupersededMixRequestsLeaveNoPlaceholder() {
        let tracks = (0 ..< 5).map { _ in GateMixTrack(id: UUID()) }
        let lateMix = TimeBasedGreeting(
            greeting: "Good Evening",
            trackIDs: tracks.map(\.id),
            moodDescription: "Late",
            source: .onDeviceModel,
            modelPickedTrackIDs: tracks.map(\.id)
        )
        var gate = HomeLoadRequestGate()
        var slot = HomeMixSlot<GateMixTrack>()

        let first = gate.begin()
        slot.beginLoad(first)
        slot.applyLoad(.generating, request: first, kept: [], rowOnScreen: false)
        XCTAssertEqual(slot.phase, .pending)

        let second = gate.begin()
        slot.beginLoad(second)
        XCTAssertEqual(slot.pendingOwner, second, "The placeholder passes to the newer load")
        slot.endGeneration(first)
        slot.endLoad(first)
        XCTAssertEqual(slot.phase, .pending, "The superseded work no longer owns it")
        slot.applyLoad(.generating, request: second, kept: [], rowOnScreen: true)
        XCTAssertEqual(slot.phase, .pending, "One placeholder stays while the second request runs")
        slot.applyGeneration(nil, resolved: [], request: second, rowOnScreen: true)
        XCTAssertEqual(slot.phase, .absent, "A failed first mix closes the slot")

        XCTAssertFalse(gate.isCurrent(first))
        slot.applyGeneration(lateMix, resolved: tracks, request: first, rowOnScreen: true)
        XCTAssertEqual(slot.phase, .absent, "The superseded answer must not open the slot")
        XCTAssertNil(slot.waitingMix)

        // Home disappears, reloads while hidden (never running the model) and returns.
        let third = gate.begin()
        slot.beginLoad(third)
        slot.applyLoad(.generating, request: third, kept: [], rowOnScreen: false)
        gate.invalidate()
        slot.stopGeneration()
        XCTAssertEqual(slot.phase, .absent, "Disappearing resets a pending slot")

        let hidden = gate.begin()
        slot.beginLoad(hidden)
        slot.applyLoad(.noGeneration, request: hidden, kept: [], rowOnScreen: false)
        slot.applyGeneration(lateMix, resolved: tracks, request: third, rowOnScreen: false)
        XCTAssertEqual(slot.phase, .absent)

        slot.openWaitingMix(resolved: tracks)
        let returned = gate.begin()
        slot.beginLoad(returned)
        slot.applyLoad(.generating, request: returned, kept: [], rowOnScreen: false)
        XCTAssertEqual(slot.phase, .pending, "Returning to Home generates again")
    }

    /// The provider's own cancellation ends the generation with no answer and
    /// no newer load: the placeholder must not stay.
    func testCancelledGenerationWithNoReplacementClearsThePlaceholder() {
        var gate = HomeLoadRequestGate()
        var slot = HomeMixSlot<GateMixTrack>()
        let request = gate.begin()
        slot.beginLoad(request)
        slot.applyLoad(.generating, request: request, kept: [], rowOnScreen: false)
        slot.endLoad(request)
        XCTAssertEqual(slot.phase, .pending, "The load hands the placeholder to its running generation")

        slot.endGeneration(request)

        XCTAssertEqual(slot.phase, .absent)
        XCTAssertNil(slot.generatingRequest)
    }

    /// Between a replacement load's start and its decision the placeholder is
    /// the replacement's; if that load is cancelled too, it closes.
    func testPlaceholderBeforeAReplacementLoadDecidesBelongsToIt() {
        var gate = HomeLoadRequestGate()
        var slot = HomeMixSlot<GateMixTrack>()
        let first = gate.begin()
        slot.beginLoad(first)
        slot.applyLoad(.generating, request: first, kept: [], rowOnScreen: false)

        let replacement = gate.begin()
        slot.beginLoad(replacement)
        slot.endGeneration(first)
        slot.endLoad(first)
        XCTAssertEqual(slot.phase, .pending)
        XCTAssertEqual(slot.pendingOwner, replacement)

        slot.endLoad(replacement)

        XCTAssertEqual(slot.phase, .absent, "A cancelled replacement leaves nothing behind the placeholder")
    }

    /// A load that fails after a placeholder was left by the one before
    /// clears it, since no generation stands behind it any more.
    func testFailedLoadClearsAnEarlierPlaceholder() {
        var gate = HomeLoadRequestGate()
        var slot = HomeMixSlot<GateMixTrack>()
        let first = gate.begin()
        slot.applyLoad(.generating, request: first, kept: [], rowOnScreen: false)

        let second = gate.begin()
        slot.beginLoad(second)
        slot.endLoad(second)

        XCTAssertEqual(slot.phase, .absent)
    }

    // MARK: - Load scheduling (state × event table in the H1 round 3 report)

    private typealias Coordinator = HomeLoadCoordinator<GateMixTrack>

    /// A load that published and left a placeholder with its generation running.
    private func generating(_ coordinator: inout Coordinator, blocking: Bool = false) -> UInt {
        let request = coordinator.beginLoad(blocking: blocking)
        coordinator.publish(request, mix: .generating, kept: [], rowOnScreen: false)
        return request
    }

    // First load blocking

    func testFirstLoadBlockingQueuesOneFollowUpForABurstAndStaysCurrent() {
        var loads = Coordinator()
        let first = loads.beginLoad(blocking: true)

        for _ in 0 ..< 5 {
            XCTAssertEqual(loads.revisionArrived(), .followUpQueued)
        }

        XCTAssertTrue(loads.isCurrent(first), "The held first read can still publish the shelves")
        XCTAssertTrue(loads.isFollowUpQueued)
        let followUp = loads.loadEnded(first)
        XCTAssertNotNil(followUp, "One refresh follows the first load")
        XCTAssertFalse(loads.isFollowUpQueued)
        XCTAssertEqual(followUp.map(loads.isCurrent), true)
    }

    func testFirstLoadBlockingThatFailsStillRunsItsFollowUp() {
        var loads = Coordinator()
        let first = loads.beginLoad(blocking: true)
        _ = loads.revisionArrived()

        let followUp = loads.loadEnded(first)

        XCTAssertNotNil(followUp, "A revision may have fixed what the first load could not read")
    }

    func testDisappearanceDuringTheFirstLoadDropsTheQueue() {
        var loads = Coordinator()
        let first = loads.beginLoad(blocking: true)
        _ = loads.revisionArrived()

        loads.disappear()

        XCTAssertFalse(loads.isCurrent(first))
        XCTAssertFalse(loads.isFollowUpQueued, "The next appearance refreshes anyway")
        XCTAssertNil(loads.loadEnded(first))
    }

    func testRetryReplacesTheBlockingLoadAndCoversItsQueue() {
        var loads = Coordinator()
        let first = loads.beginLoad(blocking: true)
        _ = loads.revisionArrived()

        let retry = loads.beginLoad(blocking: true)

        XCTAssertFalse(loads.isFollowUpQueued)
        XCTAssertNil(loads.loadEnded(first), "The superseded load queues nothing")
        XCTAssertTrue(loads.isCurrent(retry))
    }

    // Published, secondary reads pending (H1-CX-12)

    func testSupersededLoadFinishingLateNeitherCancelsItsReplacementNorQueuesARefresh() {
        var loads = Coordinator()
        let first = loads.beginLoad(blocking: true)
        XCTAssertEqual(loads.revisionArrived(), .followUpQueued)
        loads.publish(first, mix: .noGeneration, kept: [], rowOnScreen: false)

        guard case let .refresh(replacement) = loads.revisionArrived() else {
            return XCTFail("After the first paint a revision replaces the load at once")
        }
        XCTAssertFalse(loads.isFollowUpQueued, "The replacement covers the queued revision")

        XCTAssertNil(loads.loadEnded(first), "Only the current request may schedule a follow-up")
        XCTAssertTrue(loads.isCurrent(replacement))
        XCTAssertFalse(loads.isFollowUpQueued)
        XCTAssertNil(loads.mixSlot.pendingOwner, "A placeholder passes on only when one exists")
    }

    /// H1-CX-13: Home left before its first load published and came back after
    /// that load ended. The return still shows the loading screen, so its load
    /// blocks: a burst queues one follow-up, the stale first load cannot run
    /// it, and the return publishes before the follow-up starts.
    func testReturnBeforeTheFirstPublicationStillBlocksAndStaleLoadsCannotRunItsFollowUp() {
        var loads = Coordinator()
        let first = loads.beginLoad(blocking: true)
        loads.disappear()

        let returned = loads.beginLoad(blocking: false)
        XCTAssertEqual(loads.blockingRequest, returned, "Nothing has published yet")
        for _ in 0 ..< 4 {
            XCTAssertEqual(loads.revisionArrived(), .followUpQueued)
        }

        XCTAssertNil(loads.loadEnded(first), "The stale first load leaves the queue to the return")
        XCTAssertTrue(loads.isFollowUpQueued)
        XCTAssertTrue(loads.isCurrent(returned))

        loads.publish(returned, mix: .noGeneration, kept: [], rowOnScreen: false)
        XCTAssertNil(loads.blockingRequest, "The return publishes the shelves first")
        let followUp = loads.loadEnded(returned)
        XCTAssertNotNil(followUp)
        XCTAssertFalse(loads.isFollowUpQueued)
        XCTAssertEqual(loads.revisionArrived(), .refresh(loads.gate.generation), "After the first paint revisions replace at once")
    }

    /// A queued revision ends a published first load that still has its
    /// generation running: the follow-up stops that generation and takes the
    /// placeholder, and the generation's late cleanup changes nothing.
    func testQueuedFollowUpAfterAPublishedFirstLoadTakesThePlaceholderFromItsGeneration() {
        var loads = Coordinator()
        let first = loads.beginLoad(blocking: true)
        XCTAssertEqual(loads.revisionArrived(), .followUpQueued)
        loads.publish(first, mix: .generating, kept: [], rowOnScreen: false)
        XCTAssertEqual(loads.mixSlot.pendingOwner, first)

        let followUp = loads.loadEnded(first)
        loads.mixSlot.endGeneration(first)

        XCTAssertNotNil(followUp)
        XCTAssertEqual(followUp.map(loads.isCurrent), true)
        XCTAssertFalse(loads.isFollowUpQueued)
        XCTAssertEqual(loads.mixSlot.pendingOwner, followUp)
        XCTAssertEqual(loads.mixSlot.phase, .pending)
    }

    func testCurrentLoadEndingWithNothingQueuedStartsNothing() {
        var loads = Coordinator()
        let request = generating(&loads, blocking: true)

        XCTAssertNil(loads.loadEnded(request))
        XCTAssertTrue(loads.isCurrent(request))
    }

    func testPublishedLoadFailingLaterKeepsItsGenerationsPlaceholder() {
        var loads = Coordinator()
        let request = generating(&loads, blocking: true)

        XCTAssertNil(loads.loadEnded(request), "A failed secondary read queues nothing")

        XCTAssertEqual(loads.mixSlot.phase, .pending, "The generation still works on the mix")
        XCTAssertEqual(loads.mixSlot.pendingOwner, request)
    }

    func testRetryAfterPublishingHandsThePlaceholderOn() {
        var loads = Coordinator()
        _ = generating(&loads, blocking: true)

        let retry = loads.beginLoad(blocking: false)

        XCTAssertEqual(loads.mixSlot.pendingOwner, retry)
        XCTAssertNil(loads.mixSlot.generatingRequest)
    }

    // Visible refresh

    func testRevisionDuringAVisibleRefreshReplacesItAndTakesThePlaceholder() {
        var loads = Coordinator()
        let first = generating(&loads)
        _ = loads.loadEnded(first)
        let refresh = loads.beginLoad(blocking: false)
        XCTAssertEqual(loads.mixSlot.pendingOwner, refresh)

        guard case let .refresh(replacement) = loads.revisionArrived() else {
            return XCTFail("A revision during a refresh replaces it")
        }

        XCTAssertEqual(loads.mixSlot.pendingOwner, replacement)
        XCTAssertNil(loads.loadEnded(refresh))
        XCTAssertEqual(loads.mixSlot.phase, .pending, "The superseded refresh's exit leaves it to the replacement")
    }

    func testVisibleRefreshFailingWithNoGenerationClosesThePlaceholder() {
        var loads = Coordinator()
        _ = generating(&loads)
        let refresh = loads.beginLoad(blocking: false)

        XCTAssertNil(loads.loadEnded(refresh))

        XCTAssertEqual(loads.mixSlot.phase, .absent)
        XCTAssertFalse(loads.isFollowUpQueued)
    }

    func testDisappearanceDuringARefreshClearsEverything() {
        var loads = Coordinator()
        _ = generating(&loads)
        let refresh = loads.beginLoad(blocking: false)

        loads.disappear()

        XCTAssertFalse(loads.isCurrent(refresh))
        XCTAssertEqual(loads.mixSlot.phase, .absent)
        XCTAssertNil(loads.loadEnded(refresh))
    }

    // Hidden reload

    func testHiddenReloadReplacesAtOnceAndAppearanceSupersedesIt() {
        var loads = Coordinator()
        let first = loads.beginLoad(blocking: true)
        loads.publish(first, mix: .noGeneration, kept: [], rowOnScreen: false)
        _ = loads.loadEnded(first)
        loads.disappear()

        guard case let .refresh(hidden) = loads.revisionArrived() else {
            return XCTFail("A hidden reload never waits for a first load")
        }
        let appearance = loads.beginLoad(blocking: false)

        XCTAssertFalse(loads.isCurrent(hidden))
        XCTAssertNil(loads.loadEnded(hidden))
        XCTAssertTrue(loads.isCurrent(appearance))
        XCTAssertEqual(loads.mixSlot.phase, .absent, "No placeholder before the appearance's load decides")
    }

    func testGenerationSucceedingFillsTheSlotWithNoOwnerLeft() {
        let tracks = (0 ..< 5).map { _ in GateMixTrack(id: UUID()) }
        let mix = TimeBasedGreeting(
            greeting: "Good Evening", trackIDs: tracks.map(\.id), moodDescription: "Mix",
            source: .onDeviceModel, modelPickedTrackIDs: tracks.map(\.id)
        )
        var loads = Coordinator()
        let request = generating(&loads)

        loads.mixSlot.applyGeneration(mix, resolved: tracks, request: request, rowOnScreen: true)
        loads.mixSlot.endGeneration(request)

        XCTAssertEqual(loads.mixSlot.phase, .playable)
        XCTAssertNil(loads.mixSlot.pendingOwner)
        XCTAssertNil(loads.mixSlot.waitingMix)

        // A generation that would open a closed slot on screen waits instead.
        var closed = Coordinator()
        let first = closed.beginLoad(blocking: true)
        closed.publish(first, mix: .noGeneration, kept: [], rowOnScreen: false)
        let refresh = closed.beginLoad(blocking: false)
        closed.publish(refresh, mix: .generating, kept: [], rowOnScreen: true)
        XCTAssertNil(closed.mixSlot.pendingOwner, "No placeholder opens on screen")
        closed.mixSlot.applyGeneration(mix, resolved: tracks, request: refresh, rowOnScreen: true)
        XCTAssertEqual(closed.mixSlot.phase, .absent)
        XCTAssertNotNil(closed.mixSlot.waitingMix)
    }

    func testHiddenLoadCompletingMayOpenACachedMixButNeverGenerates() {
        let tracks = (0 ..< 5).map { _ in GateMixTrack(id: UUID()) }
        let cached = TimeBasedGreeting(
            greeting: "Good Evening", trackIDs: tracks.map(\.id), moodDescription: "Mix",
            source: .onDeviceModel, modelPickedTrackIDs: tracks.map(\.id)
        )
        var loads = Coordinator()
        let first = loads.beginLoad(blocking: true)
        loads.publish(first, mix: .noGeneration, kept: [], rowOnScreen: false)
        _ = loads.loadEnded(first)
        loads.disappear()

        guard case let .refresh(hidden) = loads.revisionArrived() else { return XCTFail("Expected a refresh") }
        loads.publish(hidden, mix: .cached(cached, resolved: tracks), kept: [], rowOnScreen: false)

        XCTAssertEqual(loads.mixSlot.phase, .playable, "Off screen the slot may open freely")
        XCTAssertNil(loads.mixSlot.generatingRequest)
        XCTAssertNil(loads.loadEnded(hidden))
        XCTAssertEqual(loads.mixSlot.phase, .playable)
    }

    func testSecondRevisionDuringAHiddenReloadReplacesIt() {
        var loads = Coordinator()
        let first = loads.beginLoad(blocking: true)
        loads.publish(first, mix: .noGeneration, kept: [], rowOnScreen: false)
        _ = loads.loadEnded(first)
        loads.disappear()
        guard case let .refresh(hidden) = loads.revisionArrived() else { return XCTFail("Expected a refresh") }

        guard case let .refresh(second) = loads.revisionArrived() else {
            return XCTFail("A running hidden reload is replaced, not waited for")
        }

        XCTAssertFalse(loads.isCurrent(hidden))
        XCTAssertTrue(loads.isCurrent(second))
        XCTAssertNil(loads.loadEnded(hidden))
        XCTAssertFalse(loads.isFollowUpQueued)
    }

    /// H1-CX-14: Home left before its first load published. Hidden reloads
    /// still block until something publishes: a burst queues one follow-up
    /// that runs after the hidden load finishes, and a return starts its own
    /// load with nothing queued.
    func testHiddenBurstBeforeTheFirstPublicationQueuesOneFollowUpOrHandsItToTheReturn() {
        var finishing = Coordinator()
        _ = finishing.beginLoad(blocking: true)
        finishing.disappear()
        guard case let .refresh(hidden) = finishing.revisionArrived() else { return XCTFail("Expected a hidden reload") }
        XCTAssertEqual(finishing.blockingRequest, hidden, "Nothing has published yet")
        XCTAssertEqual(finishing.revisionArrived(), .followUpQueued)
        XCTAssertEqual(finishing.revisionArrived(), .followUpQueued)
        finishing.publish(hidden, mix: .noGeneration, kept: [], rowOnScreen: false)
        XCTAssertNotNil(finishing.loadEnded(hidden), "One follow-up runs after the hidden load")
        XCTAssertFalse(finishing.isFollowUpQueued)

        var returning = Coordinator()
        _ = returning.beginLoad(blocking: true)
        returning.disappear()
        guard case let .refresh(hiddenAgain) = returning.revisionArrived() else { return XCTFail("Expected a hidden reload") }
        _ = returning.revisionArrived()
        let appearance = returning.beginLoad(blocking: false)
        XCTAssertFalse(returning.isFollowUpQueued, "An appearance load starts with nothing queued")
        XCTAssertEqual(returning.blockingRequest, appearance)
        XCTAssertNil(returning.loadEnded(hiddenAgain))
    }

    /// H1-CX-15: the generation answers before its load ends; the follow-up a
    /// revision queued during the first load is still due.
    func testGenerationFinishingBeforeItsLoadEndsLeavesTheQueuedFollowUpDue() {
        let tracks = (0 ..< 5).map { _ in GateMixTrack(id: UUID()) }
        let mix = TimeBasedGreeting(
            greeting: "Good Evening", trackIDs: tracks.map(\.id), moodDescription: "Mix",
            source: .onDeviceModel, modelPickedTrackIDs: tracks.map(\.id)
        )
        var loads = Coordinator()
        let first = loads.beginLoad(blocking: true)
        XCTAssertEqual(loads.revisionArrived(), .followUpQueued)
        loads.publish(first, mix: .generating, kept: [], rowOnScreen: false)

        loads.mixSlot.applyGeneration(mix, resolved: tracks, request: first, rowOnScreen: true)
        loads.mixSlot.endGeneration(first)
        XCTAssertTrue(loads.isFollowUpQueued)

        XCTAssertNotNil(loads.loadEnded(first), "Exactly one follow-up is still due")
        XCTAssertFalse(loads.isFollowUpQueued)
        XCTAssertEqual(loads.mixSlot.phase, .playable)
    }

    // MARK: - New Playlist sheet over Home (P5)

    func testResumingWithADeferredMixKeepsTheSlotClosedUntilHomeAppears() {
        let tracks = (0 ..< 5).map { _ in GateMixTrack(id: UUID()) }
        let mix = TimeBasedGreeting(
            greeting: "Good Evening", trackIDs: tracks.map(\.id), moodDescription: "Mix",
            source: .onDeviceModel, modelPickedTrackIDs: tracks.map(\.id)
        )
        var loads = Coordinator()
        let first = loads.beginLoad(blocking: true)
        loads.publish(first, mix: .noGeneration, kept: [], rowOnScreen: false)
        let refresh = loads.beginLoad(blocking: false)
        loads.publish(refresh, mix: .generating, kept: [], rowOnScreen: true)
        loads.mixSlot.applyGeneration(mix, resolved: tracks, request: refresh, rowOnScreen: true)
        XCTAssertNotNil(loads.mixSlot.waitingMix)

        loads.pause()
        XCTAssertEqual(loads.revisionArrived(), .followUpQueued)
        XCTAssertTrue(loads.resume())
        let resumed = loads.beginLoad(blocking: false)
        loads.publish(resumed, mix: .cached(mix, resolved: tracks), kept: [], rowOnScreen: true)
        XCTAssertEqual(loads.mixSlot.phase, .absent)
        XCTAssertNotNil(loads.mixSlot.waitingMix)
        loads.disappear()
        loads.mixSlot.openWaitingMix(resolved: tracks)
        XCTAssertEqual(loads.mixSlot.phase, .playable)
        XCTAssertNil(loads.mixSlot.waitingMix)
    }

    func testPausingHoldsThePlaceholderAndResumingHandsItToANewLoad() {
        var loads = Coordinator()
        let request = generating(&loads)

        loads.pause()
        loads.mixSlot.endGeneration(request)

        XCTAssertTrue(loads.isPaused)
        XCTAssertFalse(loads.isCurrent(request), "The running load and generation stop")
        XCTAssertNil(loads.mixSlot.generatingRequest)
        XCTAssertEqual(loads.mixSlot.phase, .pending, "The held request keeps the placeholder for the resume")
        let held = loads.mixSlot.pendingOwner
        XCTAssertEqual(held.map(loads.isCurrent), true)

        XCTAssertEqual(loads.revisionArrived(), .followUpQueued, "A paused Home refreshes when it resumes")
        XCTAssertEqual(held.map(loads.isCurrent), true)

        XCTAssertTrue(loads.resume())
        let resumed = loads.beginLoad(blocking: false)
        XCTAssertFalse(loads.isFollowUpQueued, "The resume's load covers the revision")
        XCTAssertEqual(loads.mixSlot.pendingOwner, resumed)
        loads.publish(resumed, mix: .generating, kept: [], rowOnScreen: true)
        XCTAssertEqual(loads.mixSlot.pendingOwner, resumed, "The mix can still replace the placeholder in place")
    }

    func testPauseAndResumeAreIdempotentAndADisappearanceClearsThePause() {
        var loads = Coordinator()
        let first = loads.beginLoad(blocking: true)
        loads.publish(first, mix: .noGeneration, kept: [], rowOnScreen: false)

        XCTAssertFalse(loads.resume(), "Nothing was paused")
        loads.pause()
        let held = loads.gate.generation
        loads.pause()
        XCTAssertEqual(loads.gate.generation, held, "A second pause starts nothing")
        XCTAssertEqual(loads.mixSlot.phase, .absent, "No placeholder appears from a pause")

        loads.disappear()
        XCTAssertFalse(loads.isPaused)
        XCTAssertFalse(loads.resume())
    }

    func testPausingBeforeTheFirstPublicationKeepsLaterLoadsBlocking() {
        var loads = Coordinator()
        let first = loads.beginLoad(blocking: true)

        loads.pause()
        XCTAssertFalse(loads.isCurrent(first))
        XCTAssertTrue(loads.resume())
        let resumed = loads.beginLoad(blocking: false)

        XCTAssertEqual(loads.blockingRequest, resumed, "The loading screen still shows until a load publishes")
        XCTAssertEqual(loads.revisionArrived(), .followUpQueued)
    }

    func testHiddenReloadFailingQueuesNothing() {
        var loads = Coordinator()
        loads.disappear()
        guard case let .refresh(hidden) = loads.revisionArrived() else { return XCTFail("Expected a refresh") }

        XCTAssertNil(loads.loadEnded(hidden))
        XCTAssertFalse(loads.isFollowUpQueued)
    }

    // Generation running

    func testRevisionDuringAGenerationStopsItAndKeepsThePlaceholderForTheReplacement() {
        var loads = Coordinator()
        let request = generating(&loads)
        XCTAssertNil(loads.loadEnded(request))
        XCTAssertEqual(loads.mixSlot.phase, .pending)

        guard case let .refresh(replacement) = loads.revisionArrived() else { return XCTFail("Expected a refresh") }
        loads.mixSlot.endGeneration(request)
        loads.mixSlot.applyGeneration(nil, resolved: [], request: request, rowOnScreen: true)

        XCTAssertEqual(loads.mixSlot.pendingOwner, replacement, "The late generation neither closes nor answers it")
    }

    func testGenerationFailingClosesThePlaceholderAndCancellationDoesToo() {
        var failing = Coordinator()
        let failed = generating(&failing)
        failing.mixSlot.applyGeneration(nil, resolved: [], request: failed, rowOnScreen: true)
        XCTAssertEqual(failing.mixSlot.phase, .absent)

        var cancelled = Coordinator()
        let stopped = generating(&cancelled)
        _ = cancelled.loadEnded(stopped)
        cancelled.mixSlot.endGeneration(stopped)
        XCTAssertEqual(cancelled.mixSlot.phase, .absent)
    }

    func testDisappearanceDuringAGenerationClearsThePlaceholder() {
        var loads = Coordinator()
        let request = generating(&loads)

        loads.disappear()
        loads.mixSlot.endGeneration(request)

        XCTAssertEqual(loads.mixSlot.phase, .absent)
        XCTAssertNil(loads.mixSlot.generatingRequest)
    }

    func testUnavailableGreetingFallbackCanFinishIndependently() {
        var phase = HomeLoadPhase()

        phase.finishLibraryLoad()
        phase.beginGreetingLoad()
        phase.finishGreetingLoad()

        XCTAssertEqual(phase.library, .ready)
        XCTAssertEqual(phase.greeting, .ready)
        XCTAssertFalse(phase.blocksHomeContent)
    }
}

private struct GateMixTrack: HomeMixTrack {
    let id: UUID
    var isMixEligible: Bool { true }
}
