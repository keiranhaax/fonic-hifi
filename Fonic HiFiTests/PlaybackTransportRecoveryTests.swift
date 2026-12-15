import AVFAudio
import Foundation
import Testing

@testable import Fonic_HiFi

/// Facade -> queue coordinator -> controller behavior with generated PCM
/// files (real format detection and audio session) and a recording engine.
/// Waits are deadline-bounded polls on observable state, not timing claims.
@Suite("Playback Transport Recovery Tests", .serialized)
struct PlaybackTransportRecoveryTests {
    @Test("Continue Listening seeks the selected track before exposing playback")
    @MainActor
    func continueListeningStartsAtStoredPosition() async throws {
        let harness = try await TransportHarness.make(trackCount: 2)
        try await harness.facade.play(track: harness.tracks[0], startingAt: 0.1)
        #expect(harness.engine.seekPositions.last == 0.1)
        #expect(harness.facade.currentTrack?.id == harness.tracks[0].id)
        try await harness.facade.play(track: harness.tracks[1])
        #expect(harness.engine.seekPositions == [0.1])
        await harness.tearDown()
    }

    // MARK: - Resume after an error

    @Test("Resuming from an error reloads the current track and reaches playing")
    @MainActor
    func resumeFromErrorReloadsCurrentTrack() async throws {
        let harness = try await TransportHarness.make(trackCount: 2)
        let tracks = harness.tracks
        try await harness.facade.play(track: tracks[0])
        harness.engine.loadErrors[tracks[1].url] = AudioError.decodingFailed(reason: "corrupt")

        await #expect(throws: AudioError.decodingFailed(reason: "corrupt")) {
            try await harness.facade.playNext()
        }
        #expect(harness.stateManager.currentState.isError)
        #expect(harness.facade.currentTrack?.id == tracks[0].id)
        let loadsBeforeResume = harness.engine.loadedURLs.count

        try await harness.facade.resume()

        #expect(harness.stateManager.currentState.isPlaying)
        #expect(harness.engine.loadedURLs.count == loadsBeforeResume + 1)
        #expect(harness.engine.loadedURLs.last == tracks[0].url)
        #expect(harness.engine.isPlayingValue)
        #expect(harness.facade.currentTrack?.id == tracks[0].id)
        #expect(harness.queueManager.currentTrack?.id == tracks[0].id)
        await harness.tearDown()
    }

    // MARK: - Unplayable queue entries

    @Test("A missing next file keeps the prior track playing and the next press moves past it")
    @MainActor
    func manualNextMovesPastMissingTrack() async throws {
        let harness = try await TransportHarness.make(trackCount: 3, missing: [1])
        let tracks = harness.tracks
        try await harness.facade.play(track: tracks[0])
        let stateBeforeFailure = harness.stateManager.currentState
        let stopsBeforeFailure = harness.engine.stopCallCount

        await #expect(throws: DetectionError.self) {
            try await harness.facade.playNext()
        }

        // The failure happened before the engine was touched.
        #expect(harness.engine.isPlayingValue)
        #expect(harness.engine.stopCallCount == stopsBeforeFailure)
        #expect(harness.stateManager.currentState == stateBeforeFailure)
        #expect(harness.facade.currentTrack?.id == tracks[0].id)
        #expect(harness.queueManager.currentTrack?.id == tracks[0].id)

        try await harness.facade.playNext()

        #expect(harness.queueManager.currentTrack?.id == tracks[2].id)
        #expect(harness.facade.currentTrack?.id == tracks[2].id)
        #expect(harness.engine.loadedURLs == [tracks[0].url, tracks[2].url])
        await harness.tearDown()
    }

    @Test("Repeated Next over missing files is bounded and always surfaces a failure")
    @MainActor
    func repeatedNextOverMissingFilesIsBounded() async throws {
        let harness = try await TransportHarness.make(trackCount: 3, missing: [1, 2])
        try await harness.facade.play(track: harness.tracks[0])

        for _ in 0 ..< 4 {
            do {
                try await harness.facade.playNext()
                Issue.record("Every remaining track is missing")
            } catch {
                harness.facade.reportPlaybackControlError(error)
            }
        }

        #expect(harness.facade.playbackError != nil)
        #expect(harness.engine.loadedURLs == [harness.tracks[0].url])
        #expect(harness.stateManager.currentState.isPlaying)
        #expect(harness.queueManager.currentTrack?.id == harness.tracks[0].id)
        await harness.tearDown()
    }

    @Test("An auto-advance failure is reported and ends on the finished track's stopped surface")
    @MainActor
    func autoAdvanceFailureIsReported() async throws {
        let harness = try await TransportHarness.make(trackCount: 2, missing: [1])
        try await harness.facade.play(track: harness.tracks[0])
        #expect(harness.facade.playbackError == nil)

        harness.engine.finishCurrentTrack()

        let didReport = await pollUntil { harness.facade.playbackError != nil }
        #expect(didReport)
        #expect(harness.stateManager.currentState == .stopped)
        #expect(harness.facade.currentTrack?.id == harness.tracks[0].id)
        #expect(harness.facade.showMiniPlayer)
        #expect(harness.queueManager.currentTrack?.id == harness.tracks[0].id)
        #expect(harness.engine.isPlayingValue == false)
        await harness.tearDown()
    }

    // MARK: - Concurrent commands

    @Test("A queue-row jump superseded by Next ends with one coherent track and session")
    @MainActor
    func supersededJumpAndNextStayCoherent() async throws {
        let harness = try await TransportHarness.make(trackCount: 4)
        let tracks = harness.tracks
        let recorder = SessionRecorderStub()
        let sessions = harness.configureSessions(recorder: recorder)
        try await harness.facade.play(track: tracks[0])
        let jumpTarget = try #require(harness.queueManager.tracks.first { $0.id == tracks[2].id })
        harness.engine.suspendLoad(of: tracks[2].url)

        let jump = Task { @MainActor in try await harness.facade.jumpToTrack(jumpTarget) }
        await harness.engine.waitUntilLoadSuspended()
        let next = Task { @MainActor in try await harness.facade.playNext() }
        try await next.value
        let jumpResult = await jump.result

        #expect(throws: Never.self) { try jumpResult.get() }
        #expect(harness.queueManager.currentTrack?.id == tracks[1].id)
        #expect(harness.facade.currentTrack?.id == tracks[1].id)
        #expect(harness.stateManager.currentState.isPlaying)
        #expect(harness.engine.loadedURLs.last == tracks[1].url)
        #expect(harness.engine.isPlayingValue)
        let records = await recorder.records
        #expect(records.map(\.trackID) == [tracks[0].id])
        #expect(records.first?.wasSkipped == true)
        #expect(sessions.activeSession?.trackId == tracks[1].id)
        await harness.tearDown()
    }

    @Test("A natural completion while a selected track loads waits for it and does not cancel it")
    @MainActor
    func completionDuringSelectionKeepsTheSelection() async throws {
        let harness = try await TransportHarness.make(trackCount: 3)
        let tracks = harness.tracks
        try await harness.facade.play(track: tracks[0])
        harness.engine.suspendLoad(of: tracks[2].url)
        let selection = Task { @MainActor in try await harness.facade.play(track: tracks[2]) }
        await harness.engine.waitUntilLoadSuspended()

        // The playing track ends while the selection is still loading.
        harness.engine.finishCurrentTrack()
        for _ in 0 ..< 50 {
            await Task.yield()
        }
        #expect(harness.engine.loadedURLs == [tracks[0].url, tracks[2].url], "auto-advance did not start")
        harness.engine.releaseHeldLoad()
        try await selection.value

        let settled = await pollUntil { harness.facade.currentTrack?.id == tracks[2].id }
        #expect(settled)
        #expect(harness.queueManager.currentTrack?.id == tracks[2].id)
        #expect(harness.stateManager.currentState.isPlaying)
        // The obsolete completion never advanced past the selection.
        try await Task.sleep(for: .milliseconds(50))
        #expect(harness.engine.loadedURLs == [tracks[0].url, tracks[2].url])
        #expect(harness.queueManager.currentTrack?.id == tracks[2].id)
        await harness.tearDown()
    }

    @Test("A failed engine recovery leaves playing for a surfaced, resumable error at the position")
    @MainActor
    func failedEngineRecoveryIsSurfacedAndResumable() async throws {
        let harness = try await TransportHarness.make(trackCount: 2)
        let tracks = harness.tracks
        try await harness.facade.play(track: tracks[0])
        harness.engine.currentTimeValue = 0.1
        // The rebuild failed: the engine stopped rendering under "playing".
        harness.engine.simulateRenderStop()

        await harness.facade.handleEngineConfigurationRecoveryFailure()

        #expect(harness.stateManager.currentState.isError)
        #expect(harness.stateManager.currentState.currentTime == 0.1)
        #expect(harness.facade.playbackError != nil)
        #expect(harness.facade.currentTrack?.id == tracks[0].id)
        let loadsBefore = harness.engine.loadedURLs.count

        try await harness.facade.resume()

        #expect(harness.stateManager.currentState.isPlaying)
        #expect(harness.engine.loadedURLs.count == loadsBefore + 1)
        #expect(harness.engine.loadedURLs.last == tracks[0].url)
        #expect(harness.engine.seekPositions.last == 0.1)
        await harness.tearDown()
    }

    @Test("A failed engine recovery keeps the position read before the engine is silenced")
    @MainActor
    func failedEngineRecoveryReadsThePositionBeforePausing() async throws {
        let harness = try await TransportHarness.make(trackCount: 2)
        try await harness.facade.play(track: harness.tracks[0])
        harness.engine.currentTimeValue = 0.12
        harness.engine.simulateRenderStop()
        harness.engine.pauseLosesPosition = true

        await harness.facade.handleEngineConfigurationRecoveryFailure()

        #expect(harness.stateManager.currentState.isError)
        #expect(harness.stateManager.currentState.currentTime == 0.12)
        await harness.tearDown()
    }

    @Test("A resume during the recovery handler's pause fade reloads and keeps playing")
    @MainActor
    func resumeDuringRecoveryPauseFadeOwnsTransport() async throws {
        let harness = try await TransportHarness.make(trackCount: 2)
        try await harness.facade.play(track: harness.tracks[0])
        harness.engine.currentTimeValue = 0.1
        harness.engine.simulateRenderStop()
        harness.engine.pauseFade = .milliseconds(50)
        let loadsBefore = harness.engine.loadedURLs.count
        var resume: Task<Void, any Error>?
        harness.engine.onPauseBegan = {
            harness.engine.onPauseBegan = nil
            // The listener presses Play while the engine is being silenced.
            resume = Task { @MainActor in try await harness.facade.resume() }
        }

        await harness.facade.handleEngineConfigurationRecoveryFailure()
        try await resume?.value

        #expect(harness.stateManager.currentState.isPlaying)
        #expect(harness.engine.isPlayingValue)
        #expect(harness.engine.loadedURLs.count == loadsBefore + 1, "the resume reloaded with a fresh start")
        #expect(harness.facade.playbackError == nil)
        await harness.tearDown()
    }

    @Test("A Play in flight while a recovery failure is handled is not cancelled")
    @MainActor
    func recoveryFailureDoesNotCancelAPlayInFlight() async throws {
        let harness = try await TransportHarness.make(trackCount: 2)
        let tracks = harness.tracks
        try await harness.facade.play(track: tracks[0])
        await harness.facade.stopFromRemoteCommand()
        let gate = TransportLoudnessGate()
        harness.facade.setLoudnessProfileProvider(gate)
        gate.heldTrackID = tracks[0].id
        let play = Task { @MainActor in try await harness.facade.resume() }
        await gate.waitUntilHeld()

        let failure = Task { @MainActor in await harness.facade.handleEngineConfigurationRecoveryFailure() }
        for _ in 0 ..< 20 {
            await Task.yield()
        }
        gate.release()
        _ = await play.result
        await failure.value

        #expect(harness.stateManager.currentState.isPlaying, "the tap was not lost")
        #expect(harness.facade.currentTrack?.id == tracks[0].id)
        #expect(harness.facade.playbackError == nil)
        await harness.tearDown()
    }

    @Test("A pause waiting on a cancelled request also waits for an advance installed meanwhile")
    @MainActor
    func pauseWaitsForAnAdvanceInstalledWhileItWaited() async throws {
        let harness = try await TransportHarness.make(trackCount: 3)
        let tracks = harness.tracks
        try await harness.facade.play(track: tracks[0])
        let gate = TransportLoudnessGate()
        harness.facade.setLoudnessProfileProvider(gate)
        let jumpTarget = try #require(harness.queueManager.tracks.first { $0.id == tracks[2].id })
        gate.heldTrackID = tracks[2].id
        let jump = Task { @MainActor in try await harness.facade.jumpToTrack(jumpTarget) }
        await gate.waitUntilHeld()

        // The pause cancels the held jump and waits for it; meanwhile the
        // playing track ends and its advance is installed.
        let pause = Task { @MainActor in await harness.facade.pause() }
        for _ in 0 ..< 20 {
            await Task.yield()
        }
        harness.engine.finishCurrentTrack()
        for _ in 0 ..< 20 {
            await Task.yield()
        }
        gate.release()
        _ = await jump.result
        await pause.value

        #expect(harness.facade.currentTrack?.id == tracks[1].id)
        #expect(harness.queueManager.currentTrack?.id == tracks[1].id)
        #expect(harness.stateManager.currentState.isPaused, "the pause applied to the advanced track")
        #expect(harness.engine.isPlayingValue == false)
        await harness.tearDown()
    }

    @Test("A failed engine recovery while paused changes nothing the listener can see")
    @MainActor
    func failedEngineRecoveryWhilePausedIsSilent() async throws {
        let harness = try await TransportHarness.make(trackCount: 2)
        try await harness.facade.play(track: harness.tracks[0])
        harness.engine.currentTimeValue = 0.1
        await harness.facade.pause()
        let pausedState = harness.stateManager.currentState

        await harness.facade.handleEngineConfigurationRecoveryFailure()

        #expect(harness.stateManager.currentState == pausedState)
        #expect(harness.facade.playbackError == nil, "no banner for a stop the listener did not hear")
        await harness.tearDown()
    }

    @Test("A failed engine recovery that a later command already overcame is ignored")
    @MainActor
    func staleEngineRecoveryFailureIsIgnored() async throws {
        let harness = try await TransportHarness.make(trackCount: 2)
        try await harness.facade.play(track: harness.tracks[0])
        // The engine plays: a resume restarted it after the failure was reported.
        #expect(harness.engine.isPlayingValue)

        await harness.facade.handleEngineConfigurationRecoveryFailure()

        #expect(harness.stateManager.currentState.isPlaying)
        #expect(harness.facade.playbackError == nil)
        #expect(harness.engine.isPlayingValue)
        await harness.tearDown()
    }

    @Test("Pause and stop silence the engine before the queue is persisted")
    @MainActor
    func pauseAndStopSilenceBeforePersisting() async throws {
        let harness = try await TransportHarness.make(trackCount: 2)
        try await harness.facade.play(track: harness.tracks[0])
        harness.engine.currentTimeValue = 0.2
        var savedPositionWhenSilenced: TimeInterval?
        harness.engine.onSilence = {
            savedPositionWhenSilenced = harness.queueManager.queueState.lastPlaybackPosition
        }

        await harness.facade.pause()

        #expect(savedPositionWhenSilenced == 0, "the pause did not wait for the save")
        #expect(harness.queueManager.queueState.lastPlaybackPosition == 0.2)

        try await harness.facade.resume()
        savedPositionWhenSilenced = nil
        await harness.facade.stop()

        #expect(savedPositionWhenSilenced == 0.2, "the stop did not wait for the save")
        #expect(harness.queueManager.queueState.lastPlaybackPosition == 0)
        await harness.tearDown()
    }

    @Test("A remote Stop keeps the track and its position, releases focus, and Play resumes there")
    @MainActor
    func remoteStopKeepsTrackAndPosition() async throws {
        let harness = try await TransportHarness.make(trackCount: 2)
        let tracks = harness.tracks
        try await harness.facade.play(track: tracks[0])
        harness.engine.currentTimeValue = 0.15
        let deactivationsBefore = harness.sessionManager.deactivationTransitionCount

        await harness.facade.audioSessionDidReceiveCommand(.stop)

        #expect(harness.stateManager.currentState == .stopped)
        #expect(harness.engine.isPlayingValue == false)
        #expect(harness.facade.currentTrack?.id == tracks[0].id)
        #expect(harness.facade.showMiniPlayer)
        #expect(harness.queueManager.currentTrack?.id == tracks[0].id)
        #expect(harness.queueManager.queueState.lastPlaybackPosition == 0.15)
        #expect(harness.sessionManager.deactivationTransitionCount == deactivationsBefore + 1)

        try await harness.facade.resume()

        #expect(harness.stateManager.currentState.isPlaying)
        #expect(harness.engine.loadedURLs.last == tracks[0].url)
        #expect(harness.engine.seekPositions.last == 0.15)
        await harness.tearDown()
    }

    @Test("A late finish from the interrupted player cannot start another track on unplug")
    @MainActor
    func lateCompletionAfterInterruption() async throws {
        let harness = try await TransportHarness.make(trackCount: 2)
        try await harness.facade.play(track: harness.tracks[0])
        let activations = harness.sessionManager.activationTransitionCount
        await harness.sessionManager.handleInterruption(.began)
        #expect(harness.stateManager.currentState.isPaused)
        harness.engine.finishCurrentTrack()
        // Enqueue the disconnect after the engine callback, then settle pending transport.
        await Task { @MainActor in
            await harness.sessionManager.handleRouteChange(AudioRouteChange(
                reason: .oldDeviceUnavailable, previousRoute: "Headphones", currentRoute: "Speaker"
            ))
        }.value
        await harness.sessionManager.handleInterruption(.ended(shouldResume: true))
        #expect(harness.engine.loadedURLs == [harness.tracks[0].url])
        #expect(harness.sessionManager.activationTransitionCount == activations)
        #expect(harness.stateManager.currentState.isPaused)
        #expect(!harness.engine.isPlayingValue)
        await harness.tearDown()
    }

    @Test("The resumed track can finish during fade-in before the playing state appears")
    @MainActor
    func shortResumeTailAdvancesOnce() async throws {
        let harness = try await TransportHarness.make(trackCount: 3)
        try await harness.facade.play(track: harness.tracks[0])
        await harness.sessionManager.handleInterruption(.began)
        harness.engine.finishDuringNextPlay = true
        await harness.sessionManager.handleInterruption(.ended(shouldResume: true))
        let advanced = await pollUntil { harness.queueManager.currentTrack?.id == harness.tracks[1].id }
        #expect(advanced)
        #expect(harness.engine.loadedURLs == [harness.tracks[0].url, harness.tracks[1].url])
        #expect(harness.engine.isPlayingValue)
        #expect(harness.facade.playbackError == nil)
        await harness.tearDown()
    }

    @Test("An interruption ending during pause resumes the same entry exactly once")
    @MainActor
    func recommendationDuringEnginePause() async throws {
        let harness = try await TransportHarness.make(trackCount: 2)
        try await harness.facade.play(track: harness.tracks[0])
        let activations = harness.sessionManager.activationTransitionCount
        let entry = try #require(harness.queueManager.currentTrack?.entryID)
        harness.engine.events.removeAll()
        harness.engine.onPauseBegan = { [weak session = harness.sessionManager] in
            Task.immediate { @MainActor in
                await session?.handleInterruption(.ended(shouldResume: true))
            }
        }
        await harness.sessionManager.handleInterruption(.began)
        harness.engine.onPauseBegan = nil
        #expect(harness.engine.isPlayingValue)
        await harness.sessionManager.handleInterruption(.ended(shouldResume: true))

        #expect(harness.engine.events.filter { $0 == .pause || $0 == .play } == [.pause, .play])
        #expect(harness.stateManager.currentState.isPlaying)
        #expect(harness.queueManager.currentTrack?.entryID == entry)
        #expect(harness.sessionManager.activationTransitionCount == activations + 1)
        #expect(harness.facade.playbackError == nil)
        await harness.tearDown()
    }

    @Test("A later Play supersedes Pause, Stop or Seek still waiting for an earlier start")
    @MainActor
    func newerStartSupersedesPendingTransport() async throws {
        for command in [RemoteCommand.pause, .stop, .seek(to: 0.1)] {
            let harness = try await TransportHarness.make(trackCount: 3)
            let tracks = harness.tracks
            try await harness.facade.play(track: tracks[0])
            let gate = TransportLoudnessGate()
            harness.facade.setLoudnessProfileProvider(gate)
            gate.heldTrackID = tracks[1].id
            let first = Task { @MainActor in try await harness.facade.play(track: tracks[1]) }
            await gate.waitUntilHeld()

            // Enter both commands up to their first suspension before unblocking the old start.
            let transport = Task.immediate { @MainActor in await harness.facade.audioSessionDidReceiveCommand(command) }
            let latest = Task.immediate { @MainActor in try await harness.facade.play(track: tracks[2]) }
            gate.release()
            _ = await first.result
            await transport.value
            try await latest.value

            #expect(harness.facade.currentTrack?.id == tracks[2].id)
            #expect(harness.stateManager.currentState.isPlaying)
            #expect(harness.engine.isPlayingValue)
            #expect(harness.facade.playbackError == nil)
            await harness.tearDown()
        }
    }

    @Test("A suspension save keeps playback active and a later manual pause revokes automatic resume")
    @MainActor
    func suspensionAndInterruptedUserPause() async throws {
        let harness = try await TransportHarness.make(trackCount: 2)
        try await harness.facade.play(track: harness.tracks[0])
        let activations = harness.sessionManager.activationTransitionCount
        let deactivations = harness.sessionManager.deactivationTransitionCount
        await harness.facade.persistQueueStateForSuspension()
        #expect(harness.engine.isPlayingValue)
        #expect(harness.sessionManager.activationTransitionCount == activations)
        #expect(harness.sessionManager.deactivationTransitionCount == deactivations)

        await harness.sessionManager.handleInterruption(.began)
        #expect(harness.stateManager.currentState.isPaused)
        await harness.facade.pause()
        await harness.sessionManager.handleInterruption(.ended(shouldResume: true))
        #expect(harness.stateManager.currentState.isPaused)
        #expect(!harness.engine.isPlayingValue)
        #expect(harness.sessionManager.activationTransitionCount == activations)
        #expect(harness.facade.playbackError == nil)
        await harness.tearDown()
    }

    @Test("A seek while interrupted preserves the chosen position without automatically playing")
    @MainActor
    func interruptedSeekStaysPaused() async throws {
        let harness = try await TransportHarness.make(trackCount: 2)
        try await harness.facade.play(track: harness.tracks[0])
        await harness.sessionManager.handleInterruption(.began)
        try await harness.facade.seek(to: 0.1)
        await harness.sessionManager.handleInterruption(.ended(shouldResume: true))
        #expect(harness.stateManager.currentState.isPaused)
        #expect(harness.engine.seekPositions.last == 0.1)
        #expect(!harness.engine.isPlayingValue)
        await harness.tearDown()
    }

    @Test("The playback error banner clears after the next successful start")
    @MainActor
    func playbackErrorClearsAfterSuccessfulStart() async throws {
        let harness = try await TransportHarness.make(trackCount: 3, missing: [1])
        try await harness.facade.play(track: harness.tracks[0])

        do {
            try await harness.facade.playNext()
            Issue.record("The next file is missing")
        } catch {
            harness.facade.reportPlaybackControlError(error)
        }
        #expect(harness.facade.playbackError != nil)

        // The next press steps over the missing file and starts.
        try await harness.facade.playNext()
        #expect(harness.queueManager.currentTrack?.id == harness.tracks[2].id)
        #expect(harness.facade.playbackError == nil)

        harness.facade.reportPlaybackControlError(AudioError.playbackFailed(reason: "Earlier failure"))
        await harness.facade.pause()
        #expect(harness.facade.playbackError != nil, "a pause is not a start")
        try await harness.facade.resume()
        #expect(harness.facade.playbackError == nil)
        await harness.tearDown()
    }

    @Test("A media-services reset cancels a start in flight before recovering, so the start cannot publish over it")
    @MainActor
    func mediaServicesResetCancelsTheRequestInFlight() async throws {
        let harness = try await TransportHarness.make(trackCount: 2)
        let tracks = harness.tracks
        try await harness.facade.play(track: tracks[0])
        harness.engine.suspendLoad(of: tracks[1].url)
        let selection = Task { @MainActor in try await harness.facade.play(track: tracks[1]) }
        await harness.engine.waitUntilLoadSuspended()

        await harness.facade.audioSessionMediaServicesWereReset()
        // Had the start survived the reset, letting its load finish would
        // publish it as playing on the discarded engine.
        harness.engine.releaseHeldLoad()
        _ = await selection.result

        #expect(harness.stateManager.currentState.isPaused)
        #expect(harness.facade.currentTrack?.id == tracks[0].id)
        try await Task.sleep(for: .milliseconds(50))
        #expect(harness.stateManager.currentState.isPaused, "no late start replaced the recovered state")
        await harness.tearDown()
    }

    @Test("Pause during the advance after a track ends waits for it, then pauses the next track")
    @MainActor
    func pauseDuringNaturalAdvancePausesTheNextTrack() async throws {
        let harness = try await TransportHarness.make(trackCount: 3)
        let tracks = harness.tracks
        try await harness.facade.play(track: tracks[0])
        let gate = TransportLoudnessGate()
        harness.facade.setLoudnessProfileProvider(gate)
        // The advance stops inside its cancellable prefix (before the engine
        // loads the next track), where the engine may already render it.
        gate.heldTrackID = tracks[1].id
        harness.engine.finishCurrentTrack()
        await gate.waitUntilHeld()

        let pause = Task { @MainActor in await harness.facade.pause() }
        for _ in 0 ..< 20 {
            await Task.yield()
        }
        gate.release()
        await pause.value

        #expect(harness.facade.currentTrack?.id == tracks[1].id)
        #expect(harness.queueManager.currentTrack?.id == tracks[1].id)
        #expect(harness.stateManager.currentState.isPaused)
        #expect(harness.engine.loadedURLs.last == tracks[1].url)
        #expect(harness.engine.isPlayingValue == false)
        await harness.tearDown()
    }

    @Test("Seek during the advance after a track ends waits for it, then seeks the next track")
    @MainActor
    func seekDuringNaturalAdvanceSeeksTheNextTrack() async throws {
        let harness = try await TransportHarness.make(trackCount: 3)
        let tracks = harness.tracks
        try await harness.facade.play(track: tracks[0])
        let gate = TransportLoudnessGate()
        harness.facade.setLoudnessProfileProvider(gate)
        gate.heldTrackID = tracks[1].id
        harness.engine.finishCurrentTrack()
        await gate.waitUntilHeld()

        let seek = Task { @MainActor in try await harness.facade.seek(to: 0.1) }
        for _ in 0 ..< 20 {
            await Task.yield()
        }
        gate.release()
        try await seek.value

        #expect(harness.facade.currentTrack?.id == tracks[1].id)
        #expect(harness.queueManager.currentTrack?.id == tracks[1].id)
        #expect(harness.stateManager.currentState.isPlaying)
        #expect(harness.engine.loadedURLs.last == tracks[1].url)
        #expect(harness.engine.seekPositions.last == 0.1)
        await harness.tearDown()
    }

    // MARK: - A-B loop

    @Test("An A-B loop clears when queue navigation changes the track")
    @MainActor
    func abLoopClearsOnQueueNavigation() async throws {
        let harness = try await TransportHarness.make(trackCount: 3)
        try await harness.facade.play(track: harness.tracks[0])
        harness.facade.abLoopState = ABLoopState(isEnabled: true, pointA: 0.05, pointB: 0.2)

        try await harness.facade.playNext()

        #expect(harness.facade.abLoopState == ABLoopState())
        await harness.tearDown()
    }

    @Test("An A-B loop clears when auto-advance changes the track")
    @MainActor
    func abLoopClearsOnAutoAdvance() async throws {
        let harness = try await TransportHarness.make(trackCount: 2)
        try await harness.facade.play(track: harness.tracks[0])
        harness.facade.abLoopState = ABLoopState(isEnabled: true, pointA: 0.05, pointB: 0.2)

        harness.engine.finishCurrentTrack()

        let didAdvance = await pollUntil { harness.facade.currentTrack?.id == harness.tracks[1].id }
        #expect(didAdvance)
        #expect(harness.facade.abLoopState == ABLoopState())
        await harness.tearDown()
    }

    // MARK: - Gapless preparation

    @Test("Seeking while playing re-arms the gapless successor")
    @MainActor
    func seekRearmsGaplessSuccessor() async throws {
        let harness = try await TransportHarness.make(trackCount: 3)
        try await harness.facade.play(track: harness.tracks[0])
        await harness.facade.settlePreparedTransitionRefresh()
        #expect(harness.engine.armedURL == harness.tracks[1].url)
        harness.engine.events.removeAll()

        try await harness.facade.seek(to: 0.1)

        #expect(harness.engine.events == [.seek(0.1), .prepareNext(harness.tracks[1].url)])
        #expect(harness.engine.armedURL == harness.tracks[1].url)
        await harness.tearDown()
    }

    @Test("Previous re-arms its successor and the later queue notification does not wipe it")
    @MainActor
    func previousPreparationSurvivesQueueNotification() async throws {
        let harness = try await TransportHarness.make(trackCount: 3)
        let tracks = harness.tracks
        try await harness.facade.play(track: tracks[0])
        try await harness.facade.playNext()
        #expect(harness.engine.armedURL == tracks[2].url)

        try await harness.facade.playPrevious()
        await harness.facade.settlePreparedTransitionRefresh()

        #expect(harness.queueManager.currentTrack?.id == tracks[0].id)
        #expect(harness.engine.armedURL == tracks[1].url)
        #expect(harness.engine.events.last == .prepareNext(tracks[1].url))
        await harness.tearDown()
    }

    @Test("A queue edit that changes the successor invalidates and re-arms it")
    @MainActor
    func queueEditRearmsSuccessor() async throws {
        let harness = try await TransportHarness.make(trackCount: 3)
        let tracks = harness.tracks
        try await harness.facade.play(track: tracks[0])
        await harness.facade.settlePreparedTransitionRefresh()
        harness.engine.events.removeAll()

        harness.facade.removeQueueItems(at: IndexSet(integer: 0))
        await harness.facade.settlePreparedTransitionRefresh()

        #expect(harness.engine.events == [.invalidate, .prepareNext(tracks[2].url)])
        #expect(harness.engine.armedURL == tracks[2].url)
        await harness.tearDown()
    }

    // MARK: - Previous

    @Test("Previous after three seconds restarts the track as a seek, not a skip")
    @MainActor
    func previousAfterThresholdRestartsTrack() async throws {
        let harness = try await TransportHarness.make(trackCount: 2)
        let tracks = harness.tracks
        let recorder = SessionRecorderStub()
        let sessions = harness.configureSessions(recorder: recorder)
        try await harness.facade.play(track: tracks[0])
        try await harness.facade.playNext()
        let recordsBeforeRestart = await recorder.records.count
        let loadsBeforeRestart = harness.engine.loadedURLs
        harness.engine.currentTimeValue = 10

        try await harness.facade.playPrevious()

        #expect(harness.engine.seekPositions.last == 0)
        #expect(harness.engine.loadedURLs == loadsBeforeRestart)
        #expect(harness.queueManager.currentTrack?.id == tracks[1].id)
        #expect(harness.stateManager.currentState.isPlaying)
        let recordsAfterRestart = await recorder.records.count
        #expect(recordsAfterRestart == recordsBeforeRestart)
        #expect(sessions.activeSession?.trackId == tracks[1].id)

        harness.engine.currentTimeValue = 1
        try await harness.facade.playPrevious()

        #expect(harness.queueManager.currentTrack?.id == tracks[0].id)
        #expect(harness.engine.loadedURLs.last == tracks[0].url)
        await harness.tearDown()
    }

    @Test("Previous at the start of the queue restarts the current track")
    @MainActor
    func previousAtQueueStartRestarts() async throws {
        let harness = try await TransportHarness.make(trackCount: 2)
        try await harness.facade.play(track: harness.tracks[0])
        let loadsBeforeRestart = harness.engine.loadedURLs
        harness.engine.currentTimeValue = 1

        try await harness.facade.playPrevious()

        #expect(harness.engine.seekPositions.last == 0)
        #expect(harness.engine.loadedURLs == loadsBeforeRestart)
        #expect(harness.queueManager.currentTrack?.id == harness.tracks[0].id)
        await harness.tearDown()
    }

    // MARK: - Collection playback

    @Test("A failed collection start keeps the previous queue and shuffle mode")
    @MainActor
    func failedCollectionStartKeepsPreviousQueue() async throws {
        let harness = try await TransportHarness.make(trackCount: 3)
        let tracks = harness.tracks
        try await harness.facade.play(track: tracks[1])
        let queueBefore = harness.queueManager.tracks.map(\.id)
        let stopsBefore = harness.engine.stopCallCount
        let unreadable = (0 ..< 2).map { index in
            Track(
                url: FileManager.default.temporaryDirectory
                    .appendingPathComponent("collection-missing-\(index)-\(UUID().uuidString)")
                    .appendingPathExtension("wav"),
                title: "Missing \(index)",
                artist: "Artist",
                album: "Other Album",
                audioFormat: "WAV",
                duration: 0.25
            )
        }

        await #expect(throws: DetectionError.self) {
            try await harness.facade.playCollection(unreadable, startIndex: 0, shuffled: true)
        }

        // The queue still describes the audio that kept playing.
        #expect(harness.queueManager.tracks.map(\.id) == queueBefore)
        #expect(harness.queueManager.currentTrack?.id == tracks[1].id)
        #expect(harness.queueManager.shuffleMode == .off)
        #expect(harness.facade.currentTrack?.id == tracks[1].id)
        #expect(harness.engine.isPlayingValue)
        #expect(harness.engine.stopCallCount == stopsBefore)
        await harness.tearDown()
    }

    @Test("A collection start replaces the queue at the chosen track and arms its successor")
    @MainActor
    func collectionStartReplacesQueueAfterPlaybackStarts() async throws {
        let harness = try await TransportHarness.make(trackCount: 3)
        let tracks = harness.tracks
        harness.facade.setShuffleMode(.random)

        try await harness.facade.playCollection(tracks, startIndex: 1, shuffled: false)
        await harness.facade.settlePreparedTransitionRefresh()

        #expect(harness.queueManager.shuffleMode == .off)
        #expect(harness.queueManager.tracks.map(\.id) == tracks.map(\.id))
        #expect(harness.queueManager.currentTrack?.id == tracks[1].id)
        #expect(harness.facade.currentTrack?.id == tracks[1].id)
        #expect(harness.engine.loadedURLs.last == tracks[1].url)
        #expect(harness.engine.armedURL == tracks[2].url)

        try await harness.facade.playCollection(tracks, startIndex: 2, shuffled: true)

        #expect(harness.queueManager.shuffleMode == .random)
        #expect(harness.queueManager.currentTrack?.id == tracks[2].id)
        #expect(harness.queueManager.currentIndex == 0, "The chosen track leads the shuffled traversal")
        #expect(Set(harness.queueManager.tracks.map(\.id)) == Set(tracks.map(\.id)))
        await harness.tearDown()
    }

    // MARK: - Crossfade navigation

    @Test("With crossfade on, a missing next file keeps the current track playing and is stepped over")
    @MainActor
    func crossfadeNextOntoMissingFileKeepsPlayback() async throws {
        let harness = try await TransportHarness.make(trackCount: 3, missing: [1])
        let tracks = harness.tracks
        await harness.facade.updateCrossfadeDuration(2)
        try await harness.facade.play(track: tracks[0])
        let stateBefore = harness.stateManager.currentState
        let stopsBefore = harness.engine.stopCallCount

        await #expect(throws: DetectionError.self) {
            try await harness.facade.playNext()
        }

        #expect(harness.engine.isPlayingValue)
        #expect(harness.engine.stopCallCount == stopsBefore)
        #expect(harness.stateManager.currentState == stateBefore)
        #expect(harness.queueManager.currentTrack?.id == tracks[0].id)

        try await harness.facade.playNext()

        #expect(harness.queueManager.currentTrack?.id == tracks[2].id)
        #expect(harness.facade.currentTrack?.id == tracks[2].id)
        await harness.tearDown()
    }

    // MARK: - End of queue

    @Test("The end of the queue keeps the last track displayed and Play restarts it")
    @MainActor
    func endOfQueueKeepsLastTrackAndPlayRestarts() async throws {
        let harness = try await TransportHarness.make(trackCount: 2)
        let tracks = harness.tracks
        try await harness.facade.play(track: tracks[0])
        try await harness.facade.playNext()

        harness.engine.finishCurrentTrack()

        let didStop = await pollUntil { harness.stateManager.currentState == .stopped }
        #expect(didStop)
        #expect(harness.facade.currentTrack?.id == tracks[1].id)
        #expect(harness.facade.showMiniPlayer)
        #expect(harness.queueManager.currentTrack?.id == tracks[1].id)
        #expect(harness.engine.isPlayingValue == false)
        #expect(harness.facade.playbackError == nil)
        #expect(harness.facade.currentTime == 0)
        let loadsBeforeRestart = harness.engine.loadedURLs.count
        let seeksBeforeRestart = harness.engine.seekPositions

        try await harness.facade.resume()

        #expect(harness.stateManager.currentState.isPlaying)
        #expect(harness.engine.loadedURLs.count == loadsBeforeRestart + 1)
        #expect(harness.engine.loadedURLs.last == tracks[1].url)
        #expect(harness.engine.seekPositions == seeksBeforeRestart)

        await harness.facade.stop()
        #expect(harness.facade.currentTrack == nil)
        #expect(harness.facade.showMiniPlayer == false)
        await harness.tearDown()
    }

    @Test("A play that supersedes Next at the end of the queue is not followed by a release")
    @MainActor
    func supersededQueueEndKeepsFocus() async throws {
        let harness = try await TransportHarness.make(trackCount: 1)
        let recorder = MockTrackDataActor()
        harness.facade.configureSessionTracking(service: ListeningSessionService(
            dataActor: recorder,
            playCountThreshold: 0.5,
            minimumSessionDuration: 0,
            now: { Date(timeIntervalSinceReferenceDate: 0) }
        ))
        try await harness.facade.play(track: harness.tracks[0])
        let deactivationsBeforeNext = harness.sessionManager.deactivationTransitionCount
        recorder.shouldBlockRecording = true

        // Next on the last track ends playback and records the session.
        let next = Task { @MainActor in try await harness.facade.playNext() }
        await recorder.waitForRecordAttempt()
        // A play arrives while that record is still being written.
        let replay = Task { @MainActor in try await harness.facade.play(track: harness.tracks[0]) }
        await Task.yield()
        recorder.releaseBlockedRecording()
        try await next.value
        try await replay.value

        #expect(harness.stateManager.currentState.isPlaying)
        #expect(harness.sessionManager.deactivationTransitionCount == deactivationsBeforeNext)
        await harness.tearDown()
    }

    @Test("Manual Next on the last track stops on the same surface and releases focus")
    @MainActor
    func manualNextAtEndOfQueueKeepsSurface() async throws {
        let harness = try await TransportHarness.make(trackCount: 2)
        try await harness.facade.play(track: harness.tracks[0])
        let deactivationsBeforeNext = harness.sessionManager.deactivationTransitionCount

        // Moving between queued tracks keeps audio focus.
        try await harness.facade.playNext()
        #expect(harness.queueManager.currentTrack?.id == harness.tracks[1].id)
        #expect(harness.sessionManager.deactivationTransitionCount == deactivationsBeforeNext)

        // Next on the last track ends playback, which releases focus as
        // natural completion at the end of the queue does.
        try await harness.facade.playNext()

        #expect(harness.stateManager.currentState == .stopped)
        #expect(harness.facade.currentTrack?.id == harness.tracks[1].id)
        #expect(harness.facade.showMiniPlayer)
        #expect(harness.sessionManager.deactivationTransitionCount == deactivationsBeforeNext + 1)
        await harness.tearDown()
    }
}

// MARK: - Harness

@MainActor
private func pollUntil(_ condition: @MainActor () -> Bool) async -> Bool {
    let clock = ContinuousClock()
    let deadline = clock.now.advanced(by: .seconds(5))
    while !condition() {
        guard clock.now < deadline else { return false }
        try? await Task.sleep(for: .milliseconds(2))
    }
    return true
}

@MainActor
private final class TransportHarness {
    let facade: AudioEngineFacade
    let engine: TransportEngineStub
    let stateManager: PlaybackStateManager
    let queueManager: AudioQueueManager
    let sessionManager: AudioSessionManager
    let tracks: [Track]
    private let suiteName: String
    private let fileURLs: [URL]

    private init(
        facade: AudioEngineFacade,
        engine: TransportEngineStub,
        stateManager: PlaybackStateManager,
        queueManager: AudioQueueManager,
        sessionManager: AudioSessionManager,
        tracks: [Track],
        suiteName: String,
        fileURLs: [URL]
    ) {
        self.facade = facade
        self.engine = engine
        self.stateManager = stateManager
        self.queueManager = queueManager
        self.sessionManager = sessionManager
        self.tracks = tracks
        self.suiteName = suiteName
        self.fileURLs = fileURLs
    }

    static func make(trackCount: Int, missing: Set<Int> = []) async throws -> TransportHarness {
        let suiteName = "PlaybackTransportRecoveryTests.\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suiteName))
        defaults.set(AudioEngineType.avAudioEngine.rawValue, forKey: AudioEnginePreference.storageKey)
        let notificationCenter = NotificationCenter()
        let sessionManager = AudioSessionManager(notificationCenter: notificationCenter)
        let stateManager = PlaybackStateManager()
        let queueManager = AudioQueueManager(queueStateSuiteName: suiteName)
        let facade = AudioEngineFacade(
            configuration: .default.with(performanceMode: .efficiency),
            sessionManager: sessionManager,
            engineFactory: AudioEngineFactory(preferences: defaults),
            stateManager: stateManager,
            queueManager: queueManager,
            playbackSettingsStore: AudioPlaybackSettingsStore(suiteName: suiteName),
            runtimeMonitoringEnabled: false,
            applicationNotificationCenter: notificationCenter
        )
        try await facade.initialize()
        let engine = TransportEngineStub()
        facade.setCurrentEngine(engine, type: .avAudioEngine, format: .wav)

        var fileURLs: [URL] = []
        var tracks: [Track] = []
        for index in 0 ..< trackCount {
            let url = FileManager.default.temporaryDirectory
                .appendingPathComponent("transport-\(index)-\(UUID().uuidString)")
                .appendingPathExtension("wav")
            if !missing.contains(index) {
                try writePCMFile(to: url)
                fileURLs.append(url)
            }
            tracks.append(Track(
                url: url,
                title: "Transport \(index)",
                artist: "Artist",
                album: "Album",
                audioFormat: "WAV",
                duration: 0.25
            ))
        }
        facade.replaceQueue(with: tracks, startIndex: 0)
        await facade.settlePreparedTransitionRefresh()

        return TransportHarness(
            facade: facade,
            engine: engine,
            stateManager: stateManager,
            queueManager: queueManager,
            sessionManager: sessionManager,
            tracks: tracks,
            suiteName: suiteName,
            fileURLs: fileURLs
        )
    }

    /// Installs session tracking with a fixed clock and no minimum duration
    /// so every ended session is recorded.
    func configureSessions(recorder: SessionRecorderStub) -> ListeningSessionService {
        let service = ListeningSessionService(
            dataActor: recorder,
            playCountThreshold: 0.5,
            minimumSessionDuration: 0,
            now: { Date(timeIntervalSinceReferenceDate: 0) }
        )
        facade.configureSessionTracking(service: service)
        return service
    }

    func tearDown() async {
        await facade.shutdown()
        UserDefaults(suiteName: suiteName)?.removePersistentDomain(forName: suiteName)
        for url in fileURLs {
            try? FileManager.default.removeItem(at: url)
        }
    }

    private static func writePCMFile(to url: URL) throws {
        let format = try #require(AVAudioFormat(standardFormatWithSampleRate: 44_100, channels: 2))
        let buffer = try #require(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 11_025))
        buffer.frameLength = 11_025
        let file = try AVAudioFile(forWriting: url, settings: format.settings)
        try file.write(from: buffer)
    }
}

/// Answers no analysis; the lookup for `heldTrackID` waits until
/// `release()`, holding a start inside its cancellable prefix.
@MainActor
private final class TransportLoudnessGate: LoudnessProfileProviding {
    var heldTrackID: UUID?
    private var continuation: CheckedContinuation<Void, Never>?
    private var waiters: [CheckedContinuation<Void, Never>] = []

    func loudnessProfile(forTrack id: UUID) async -> TrackLoudnessProfile? {
        guard id == heldTrackID else { return nil }
        heldTrackID = nil
        await withCheckedContinuation { continuation in
            self.continuation = continuation
            let waiting = waiters
            waiters.removeAll()
            waiting.forEach { $0.resume() }
        }
        return nil
    }

    func waitUntilHeld() async {
        guard continuation == nil else { return }
        await withCheckedContinuation { waiters.append($0) }
    }

    func release() {
        let held = continuation
        continuation = nil
        held?.resume()
    }
}

private actor SessionRecorderStub: ListeningSessionRecording {
    struct Record: Sendable {
        let trackID: UUID
        let wasSkipped: Bool
        let wasCompleted: Bool
    }

    private(set) var records: [Record] = []

    func recordListeningSession(
        trackId: UUID,
        startedAt _: Date,
        durationListened _: TimeInterval,
        trackDuration _: TimeInterval,
        completionPercentage _: Double,
        wasSkipped: Bool,
        wasCompleted: Bool
    ) async throws {
        records.append(Record(trackID: trackId, wasSkipped: wasSkipped, wasCompleted: wasCompleted))
    }

    func incrementPlayCount(for _: UUID) async throws {}
}

@MainActor
private final class TransportEngineStub: AudioEngineService {
    enum Event: Equatable {
        case load(URL)
        case play
        case pause
        case stop
        case seek(TimeInterval)
        case prepareNext(URL)
        case invalidate
    }

    var events: [Event] = []
    /// Runs when the engine is paused or stopped, before the call returns.
    var onSilence: (() -> Void)?
    /// Runs as a pause begins, before its fade.
    var onPauseBegan: (() -> Void)?
    /// A pause fade that takes time, as the native engine's does.
    var pauseFade: Duration?
    /// A pause that does not keep the frame, as an adapter may not.
    var pauseLosesPosition = false
    private var pauseFadeInProgress = false
    private var pauseSupersededByPlay = false
    var currentTimeValue: TimeInterval = 0
    /// Matches the generated files so progress ticks never change the state.
    var durationValue: TimeInterval = 0.25
    private(set) var isPlayingValue = false
    var finishDuringNextPlay = false
    private(set) var armedURL: URL?
    var loadErrors: [URL: any Error] = [:]
    private var completionHandler: (() -> Void)?
    private var suspendedLoadURL: URL?
    private var suspendedLoadContinuation: CheckedContinuation<Void, any Error>?
    private var loadSuspensionWaiters: [CheckedContinuation<Void, Never>] = []

    var loadedURLs: [URL] {
        events.compactMap { event in
            if case let .load(url) = event { url } else { nil }
        }
    }

    var seekPositions: [TimeInterval] {
        events.compactMap { event in
            if case let .seek(time) = event { time } else { nil }
        }
    }

    var stopCallCount: Int {
        events.filter { $0 == .stop }.count
    }

    var currentTime: TimeInterval { get async { currentTimeValue } }
    var duration: TimeInterval { get async { durationValue } }
    var isPlaying: Bool { get async { isPlayingValue } }
    var volume: Float { get async { 1 } }
    var audioFormat: AudioFormat? { get async { .wav } }

    /// The next load of `url` suspends until its task is cancelled.
    func suspendLoad(of url: URL) {
        suspendedLoadURL = url
    }

    func waitUntilLoadSuspended() async {
        guard suspendedLoadContinuation == nil else { return }
        await withCheckedContinuation { continuation in
            loadSuspensionWaiters.append(continuation)
        }
    }

    /// The engine stops rendering on its own, as after a failed rebuild.
    func simulateRenderStop() {
        isPlayingValue = false
    }

    /// Simulates the engine's natural end-of-track callback.
    func finishCurrentTrack() {
        isPlayingValue = false
        armedURL = nil
        completionHandler?()
    }

    func load(url: URL) async throws {
        events.append(.load(url))
        if url == suspendedLoadURL {
            suspendedLoadURL = nil
            try await withTaskCancellationHandler {
                try await withCheckedThrowingContinuation { continuation in
                    suspendedLoadContinuation = continuation
                    let waiters = loadSuspensionWaiters
                    loadSuspensionWaiters.removeAll()
                    waiters.forEach { $0.resume() }
                }
            } onCancel: {
                Task { @MainActor [weak self] in
                    self?.cancelSuspendedLoad()
                }
            }
        }
        if let error = loadErrors[url] {
            throw error
        }
        isPlayingValue = false
        armedURL = nil
        currentTimeValue = 0
    }

    /// Lets a load suspended by `suspendLoad(of:)` finish normally.
    func releaseHeldLoad() {
        let continuation = suspendedLoadContinuation
        suspendedLoadContinuation = nil
        continuation?.resume()
    }

    private func cancelSuspendedLoad() {
        let continuation = suspendedLoadContinuation
        suspendedLoadContinuation = nil
        continuation?.resume(throwing: CancellationError())
    }

    func play() async throws {
        events.append(.play)
        if pauseFadeInProgress {
            pauseSupersededByPlay = true
        }
        isPlayingValue = true
        if finishDuringNextPlay {
            finishDuringNextPlay = false
            finishCurrentTrack()
            await Task.yield()
        }
    }

    func pause() async {
        events.append(.pause)
        onPauseBegan?()
        if let pauseFade {
            pauseFadeInProgress = true
            try? await Task.sleep(for: pauseFade)
            pauseFadeInProgress = false
            // As the native engine does, a play during the fade supersedes it.
            if pauseSupersededByPlay {
                pauseSupersededByPlay = false
                onSilence?()
                return
            }
        }
        isPlayingValue = false
        armedURL = nil
        if pauseLosesPosition {
            currentTimeValue = 0
        }
        onSilence?()
    }

    func stop() async {
        events.append(.stop)
        isPlayingValue = false
        armedURL = nil
        onSilence?()
    }

    func seek(to time: TimeInterval) async throws {
        events.append(.seek(time))
        currentTimeValue = time
        armedURL = nil
    }

    func setVolume(_: Float) async {}
    func setPlaybackRate(_: Double) async {}
    func applyGainStage(_: GainStagePlan) async {}
    func configure(with _: AudioEngineConfiguration) async throws {}

    func prepareNext(url: URL) async {
        events.append(.prepareNext(url))
        armedURL = url
    }

    func invalidatePreparedTransition() async {
        events.append(.invalidate)
        armedURL = nil
    }

    func crossfade(to _: URL, duration _: TimeInterval, playbackRate _: Double, gainStage _: GainStagePlan) async throws {}

    func setCompletionHandler(_ handler: @escaping () -> Void) {
        completionHandler = handler
    }

    var metricsAvailability: AudioMetricsAvailability { .available }
    func availableMetrics() async -> AudioMetrics? { .empty }
    func collectMetrics() async {}
}
