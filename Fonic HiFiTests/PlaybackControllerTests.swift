import AVFoundation
import Combine
import Foundation
import MediaPlayer
import Testing
import UIKit

@testable import Fonic_HiFi

@Suite("PlaybackController Command Routing Tests")
struct PlaybackControllerTests {
    @Test("pause routes to engine and updates paused state")
    @MainActor
    func pauseRoutesToEngine() async throws {
        let harness = makeHarness()
        harness.engine.currentTimeValue = 12
        harness.engine.durationValue = 180
        harness.stateManager.forceUpdateState(.playing(currentTime: 12, duration: 180))

        await harness.controller.pause()

        #expect(harness.engine.pauseCallCount == 1)
        #expect(harness.stateManager.currentState == .paused(currentTime: 12, duration: 180))
    }

    @Test("a pause the engine's fade handed to a resume leaves the transport playing")
    @MainActor
    func supersededPauseKeepsPlayingState() async throws {
        let harness = makeHarness()
        harness.engine.currentTimeValue = 12
        harness.engine.durationValue = 180
        harness.engine.isPlayingValue = true
        harness.engine.pauseKeepsPlaying = true
        harness.stateManager.forceUpdateState(.playing(currentTime: 12, duration: 180))

        await harness.controller.pause()

        #expect(harness.engine.pauseCallCount == 1)
        #expect(harness.stateManager.currentState == .playing(currentTime: 12, duration: 180))
        await harness.controller.stop()
    }

    @Test("stop routes to engine, stops state, and clears UI track")
    @MainActor
    func stopRoutesToEngine() async throws {
        let harness = makeHarness()
        let track = makeDisplayTrack(name: "stop-track")
        harness.uiState.setCurrentTrack(track)
        harness.uiState.revealMiniPlayerAfterPlaybackStarted()
        harness.stateManager.forceUpdateState(.playing(currentTime: 3, duration: 120))

        await harness.controller.stop()

        #expect(harness.engine.stopCallCount == 1)
        #expect(harness.stateManager.currentState == .stopped)
        #expect(harness.uiState.currentTrack == nil)
        #expect(harness.uiState.showMiniPlayer == false)
    }

    @Test("Failed playback never reveals the mini player")
    @MainActor
    func failedPlaybackKeepsMiniPlayerHidden() async throws {
        let track = makeDisplayTrack(name: "failed-playback")
        let info = AudioFileInfo(
            url: track.url,
            format: .flac,
            duration: track.duration,
            bitDepth: 24,
            sampleRate: 48_000,
            channels: 2,
            fileSize: 1_024
        )
        let harness = makeHarness(
            formatDetectionManager: PlaybackControllerFormatDetectionServiceStub(info: info)
        )
        harness.engine.playError = AudioError.playbackFailed(reason: "Injected failure")

        await #expect(throws: (any Error).self) {
            try await harness.controller.play(track: track)
        }

        #expect(harness.uiState.currentTrack == nil)
        #expect(harness.uiState.showMiniPlayer == false)
        #expect(harness.stateManager.currentState == .error(
            .playbackFailed(reason: "Injected failure"),
            lastKnownTime: nil
        ))
    }

    @Test("a cancellation after the engine committed finishes the start instead of stopping")
    @MainActor
    func cancellationAfterCommitFinishesTheStart() async throws {
        let first = makeAudioTrack(name: "commit-first", duration: 180)
        let second = makeAudioTrack(name: "commit-second", duration: 200)
        let provider = ControlledArtworkProvider(
            firstTrackID: first.id, firstArtwork: Data(), secondArtwork: Data()
        )
        let info = AudioFileInfo(
            url: first.url, format: .flac, duration: first.duration,
            bitDepth: 24, sampleRate: 48_000, channels: 2, fileSize: 1_024
        )
        let harness = makeHarness(
            sessionManager: PlaybackControllerSessionServiceStub(),
            formatDetectionManager: PlaybackControllerFormatDetectionServiceStub(info: info),
            artworkDataProvider: { await provider.artwork(for: $0) }
        )
        harness.queueManager.enqueue(tracks: [first, second])
        _ = harness.queueManager.setCurrentTrack(first)

        let start = Task { @MainActor in
            try await harness.controller.play(track: makeDisplayTrack(from: first), queueEntry: first)
        }
        // The engine is playing the track; publication is still in flight.
        await provider.waitForFirstRequest()
        start.cancel()
        await provider.releaseFirstRequest()

        let result = await start.result
        #expect(throws: Never.self) { try result.get() }
        #expect(harness.stateManager.currentState.isPlaying)
        #expect(harness.uiState.currentTrack?.id == first.id)
        #expect(harness.engine.stopCallCount == 0)
        #expect(harness.engine.scheduledTransitions.map(\.url) == [second.url])
    }

    @Test("a cancellation before the engine changed keeps the prior track and its armed successor")
    @MainActor
    func cancellationBeforeCommitKeepsThePriorTrack() async throws {
        let first = makeAudioTrack(name: "precommit-first", duration: 180)
        let second = makeAudioTrack(name: "precommit-second", duration: 200)
        let third = makeAudioTrack(name: "precommit-third", duration: 220)
        let harness = makeSmartHarness(tracks: [first, second, third], crossfadeDuration: 0, mode: .off)
        let profiles = PlaybackControllerSuspendingLoudnessProvider()
        harness.controller.setLoudnessProfileProvider(profiles)
        harness.engine.durationValue = first.duration
        try await harness.controller.play(track: makeDisplayTrack(from: first), queueEntry: first)
        #expect(harness.engine.scheduledTransitions.map(\.url) == [second.url])

        profiles.suspendedTrackID = second.id
        let start = Task { @MainActor in
            try await harness.controller.play(track: makeDisplayTrack(from: second), queueEntry: second)
        }
        await profiles.waitUntilSuspended()
        start.cancel()
        profiles.release()

        await #expect(throws: CancellationError.self) { try await start.value }
        #expect(harness.stateManager.currentState.isPlaying, "no error state")
        #expect(harness.stateManager.currentState.duration == first.duration, "still the prior track's transport")
        #expect(harness.uiState.currentTrack?.id == first.id)
        #expect(harness.engine.loadedURLs == [first.url])
        #expect(harness.engine.stopCallCount == 0)
        // The successor the engine still holds is still the controller's.
        await harness.controller.refreshPreparedTransition()
        #expect(harness.engine.invalidateCallCount == 0)
    }

    @Test("a deferred engine switch drops the armed successor and applies at the next start instead of adoption")
    @MainActor
    func deferredEngineSwitchIsNotBypassedByAdoption() async throws {
        let first = makeAudioTrack(name: "switch-first", duration: 180)
        let second = makeAudioTrack(name: "switch-second", duration: 200)
        let third = makeAudioTrack(name: "switch-third", duration: 220)
        let replacement = PlaybackControllerEngineStub()
        let info = AudioFileInfo(
            url: first.url, format: .flac, duration: first.duration,
            bitDepth: 24, sampleRate: 48_000, channels: 2, fileSize: 1_024
        )
        let harness = makeHarness(
            sessionManager: PlaybackControllerSessionServiceStub(),
            formatDetectionManager: PlaybackControllerFormatDetectionServiceStub(info: info),
            replacementEngine: replacement
        )
        harness.queueManager.enqueue(tracks: [first, second, third])
        _ = harness.queueManager.setCurrentTrack(first)
        try await harness.controller.play(track: makeDisplayTrack(from: first), queueEntry: first)
        #expect(harness.engine.scheduledTransitions.map(\.url) == [second.url])

        harness.engineManager.setPendingEngineSwitch()
        await harness.controller.refreshPreparedTransition()
        #expect(harness.engine.invalidateCallCount == 1)
        await harness.controller.prepareUpcomingTrackForCurrentPlayback()
        #expect(harness.engine.scheduledTransitions.count == 1, "nothing is armed while the switch waits")

        // At the boundary the old engine offers its preparation; the switch wins.
        harness.engine.preparedTransitionToConsume = .renderBoundary
        _ = harness.queueManager.setCurrentTrack(second)
        try await harness.controller.play(track: makeDisplayTrack(from: second), queueEntry: second)

        #expect(harness.engine.preparedTransitionToConsume == .renderBoundary, "the old preparation was not adopted")
        #expect((harness.engineManager.currentEngine as AnyObject?) === replacement)
        #expect(replacement.loadedURLs == [second.url])
        #expect(harness.engineManager.hasPendingEngineSwitch == false)
    }

    @Test("a crossfade with an engine switch pending starts the target on the new engine")
    @MainActor
    func crossfadeWithPendingSwitchStartsThroughPlay() async throws {
        let first = makeAudioTrack(name: "switch-xf-first", duration: 180)
        let second = makeAudioTrack(name: "switch-xf-second", duration: 200)
        let replacement = PlaybackControllerEngineStub()
        let info = AudioFileInfo(
            url: first.url, format: .flac, duration: first.duration,
            bitDepth: 24, sampleRate: 48_000, channels: 2, fileSize: 1_024
        )
        let harness = makeHarness(
            configuration: AudioEngineConfiguration.default.with(crossfadeDuration: 3),
            sessionManager: PlaybackControllerSessionServiceStub(),
            formatDetectionManager: PlaybackControllerFormatDetectionServiceStub(info: info),
            replacementEngine: replacement
        )
        harness.queueManager.enqueue(tracks: [first, second])
        _ = harness.queueManager.setCurrentTrack(first)
        try await harness.controller.play(track: makeDisplayTrack(from: first), queueEntry: first)
        harness.engineManager.setPendingEngineSwitch()

        var committed = false
        try await harness.controller.crossfade(to: second, displayTrack: makeDisplayTrack(from: second)) {
            committed = true
        }

        #expect(committed)
        #expect(harness.engine.crossfadeCalls.isEmpty)
        #expect(replacement.loadedURLs == [second.url])
        #expect(harness.uiState.currentTrack?.id == second.id)
    }

    @Test("a crossfade to another rate or channel count starts through play and negotiates the output")
    @MainActor
    func crossfadeAcrossFormatsNegotiatesThroughPlay() async throws {
        let first = makeAudioTrack(name: "rate-xf-first", duration: 180)
        let second = makeAudioTrack(name: "rate-xf-second", duration: 200)
        let third = makeAudioTrack(name: "rate-xf-third", duration: 220)
        let fourth = makeAudioTrack(name: "rate-xf-fourth", duration: 240)
        func info(_ track: AudioTrack, rate: Double, channels: UInt8) -> AudioFileInfo {
            AudioFileInfo(
                url: track.url, format: .flac, duration: track.duration,
                bitDepth: 24, sampleRate: rate, channels: channels, fileSize: 1_024
            )
        }
        let formats = PlaybackControllerFormatTableStub(infos: [
            first.url: info(first, rate: 44_100, channels: 2),
            second.url: info(second, rate: 96_000, channels: 2),
            third.url: info(third, rate: 96_000, channels: 2),
            fourth.url: info(fourth, rate: 96_000, channels: 1),
        ])
        let negotiator = PlaybackControllerNegotiatorSpy()
        let harness = makeHarness(
            configuration: AudioEngineConfiguration.default.with(crossfadeDuration: 3),
            sessionManager: PlaybackControllerSessionServiceStub(),
            formatDetectionManager: formats,
            negotiator: negotiator
        )
        harness.queueManager.enqueue(tracks: [first, second, third, fourth])
        _ = harness.queueManager.setCurrentTrack(first)
        try await harness.controller.play(track: makeDisplayTrack(from: first), queueEntry: first)

        try await harness.controller.crossfade(to: second, displayTrack: makeDisplayTrack(from: second))
        #expect(harness.engine.crossfadeCalls.isEmpty, "44.1 to 96 kHz renegotiates instead of fading")
        #expect(harness.engine.loadedURLs.last == second.url)
        #expect(negotiator.preparedRequests.last?.sampleRate == 96_000)

        try await harness.controller.crossfade(to: third, displayTrack: makeDisplayTrack(from: third))
        #expect(harness.engine.crossfadeCalls.map(\.url) == [third.url], "the same format still crossfades")

        try await harness.controller.crossfade(to: fourth, displayTrack: makeDisplayTrack(from: fourth))
        #expect(harness.engine.crossfadeCalls.count == 1, "a channel change renegotiates too")
        #expect(harness.engine.loadedURLs.last == fourth.url)
        #expect(negotiator.preparedRequests.last?.channelCount == 1)
    }

    @Test("an arming overtaken by a queue edit neither schedules the stale successor nor publishes it")
    @MainActor
    func staleArmingIsDropped() async throws {
        let first = makeAudioTrack(name: "stale-first", duration: 180)
        let second = makeAudioTrack(name: "stale-second", duration: 200)
        let third = makeAudioTrack(name: "stale-third", duration: 220)
        let harness = makeSmartHarness(tracks: [first, second, third], crossfadeDuration: 0, mode: .off)
        let profiles = PlaybackControllerSuspendingLoudnessProvider()
        harness.controller.setLoudnessProfileProvider(profiles)
        // The start's own arming plans the pair and waits on the successor's
        // analysis.
        profiles.suspendedTrackID = second.id
        let start = Task { @MainActor in
            try await harness.controller.play(track: makeDisplayTrack(from: first), queueEntry: first)
        }
        await profiles.waitUntilSuspended()

        // Up Next changes meanwhile, and the queue refresh arms the new successor.
        harness.queueManager.removeRemaining(at: IndexSet(integer: 0))
        await harness.controller.refreshPreparedTransition()
        #expect(harness.engine.scheduledTransitions.map(\.url) == [third.url])

        profiles.release()
        try await start.value

        #expect(harness.engine.scheduledTransitions.map(\.url) == [third.url], "the stale arming did not schedule")
        // The published successor is the current one, so a refresh keeps it.
        let invalidationsBefore = harness.engine.invalidateCallCount
        await harness.controller.refreshPreparedTransition()
        #expect(harness.engine.invalidateCallCount == invalidationsBefore)
    }

    @Test("an arming in flight when transport stops does not arm the stopped engine")
    @MainActor
    func armingAfterStopIsDropped() async throws {
        let first = makeAudioTrack(name: "stopped-first", duration: 180)
        let second = makeAudioTrack(name: "stopped-second", duration: 200)
        let harness = makeSmartHarness(tracks: [first, second], crossfadeDuration: 0, mode: .off)
        let profiles = PlaybackControllerSuspendingLoudnessProvider()
        harness.controller.setLoudnessProfileProvider(profiles)
        profiles.suspendedTrackID = second.id
        let start = Task { @MainActor in
            try await harness.controller.play(track: makeDisplayTrack(from: first), queueEntry: first)
        }
        await profiles.waitUntilSuspended()

        await harness.controller.stop()
        profiles.release()
        _ = await start.result

        #expect(harness.engine.scheduledTransitions.isEmpty)
        #expect(harness.stateManager.currentState == .stopped)
    }

    @Test("a rerouted crossfade whose queue commit fails stops the started track, as a direct start does")
    @MainActor
    func reroutedCrossfadeStopsWhenTheCommitFails() async throws {
        let first = makeAudioTrack(name: "reroute-first", duration: 180)
        let second = makeAudioTrack(name: "reroute-second", duration: 200)
        let third = makeAudioTrack(name: "reroute-third", duration: 220)
        func info(_ track: AudioTrack, rate: Double) -> AudioFileInfo {
            AudioFileInfo(
                url: track.url, format: .flac, duration: track.duration,
                bitDepth: 24, sampleRate: rate, channels: 2, fileSize: 1_024
            )
        }
        let formats = PlaybackControllerFormatTableStub(infos: [
            first.url: info(first, rate: 44_100),
            second.url: info(second, rate: 96_000),
            third.url: info(third, rate: 44_100),
        ])
        let harness = makeHarness(
            configuration: AudioEngineConfiguration.default.with(crossfadeDuration: 3),
            sessionManager: PlaybackControllerSessionServiceStub(),
            formatDetectionManager: formats
        )
        harness.queueManager.enqueue(tracks: [first, second, third])
        _ = harness.queueManager.setCurrentTrack(first)
        try await harness.controller.play(track: makeDisplayTrack(from: first), queueEntry: first)
        let stopsBefore = harness.engine.stopCallCount

        // Across a rate change the crossfade starts through play; the queue
        // then rejects the commit.
        await #expect(throws: AudioError.self) {
            try await harness.controller.crossfade(to: second, displayTrack: makeDisplayTrack(from: second)) {
                throw AudioError.playbackFailed(reason: "Queue changed during playback")
            }
        }
        #expect(harness.engine.stopCallCount == stopsBefore + 1)
        #expect(harness.stateManager.currentState == .stopped)
        #expect(harness.uiState.currentTrack == nil)

        // A superseded commit leaves the started track to the newer request.
        try await harness.controller.play(track: makeDisplayTrack(from: first), queueEntry: first)
        let stopsBeforeSupersession = harness.engine.stopCallCount
        await #expect(throws: CancellationError.self) {
            try await harness.controller.crossfade(to: second, displayTrack: makeDisplayTrack(from: second)) {
                throw CancellationError()
            }
        }
        #expect(harness.engine.stopCallCount == stopsBeforeSupersession)
        #expect(harness.stateManager.currentState.isPlaying)
    }

    @Test("an outgoing track's completion queued before a manual crossfade does not skip the target")
    @MainActor
    func outgoingCompletionDuringCrossfadeIsIgnored() async throws {
        let harness = try await makeCrossfadeCompletionHarness()
        var completions = 0
        harness.controller.onTrackComplete = { _ in completions += 1 }
        let outgoingCompletion = try #require(harness.engine.completionHandler)
        let clock = ControlledTestClock()
        harness.engine.crossfadeClock = clock

        let fade = Task { @MainActor in
            try await harness.controller.crossfade(to: harness.tracks[1], displayTrack: makeDisplayTrack(from: harness.tracks[1]))
        }
        try await clock.waitUntilSleeperCount()
        // The outgoing track ended just as the skip began.
        outgoingCompletion()
        for _ in 0 ..< 20 {
            await Task.yield()
        }
        clock.advance(by: .seconds(1))
        try await fade.value
        for _ in 0 ..< 20 {
            await Task.yield()
        }

        #expect(completions == 0)
        #expect(harness.uiState.currentTrack?.id == harness.tracks[1].id)
    }

    @Test("a crossfade target that ends during the fade completes once, after the commit")
    @MainActor
    func targetCompletionDuringCrossfadeIsHeldForTheCommit() async throws {
        let harness = try await makeCrossfadeCompletionHarness()
        var completions = 0
        harness.controller.onTrackComplete = { _ in completions += 1 }
        let clock = ControlledTestClock()
        harness.engine.crossfadeClock = clock

        let fade = Task { @MainActor in
            try await harness.controller.crossfade(to: harness.tracks[1], displayTrack: makeDisplayTrack(from: harness.tracks[1]))
        }
        try await clock.waitUntilSleeperCount()
        // The engine reports the target's end through the handler the
        // crossfade installed.
        harness.engine.completionHandler?()
        for _ in 0 ..< 20 {
            await Task.yield()
        }
        #expect(completions == 0, "held until the crossfade commits")
        clock.advance(by: .seconds(1))
        try await fade.value
        for _ in 0 ..< 50 where completions == 0 {
            await Task.yield()
        }

        #expect(completions == 1)
    }

    /// Plays the first of three queued tracks with a 3 s crossfade configured.
    @MainActor
    private func makeCrossfadeCompletionHarness() async throws -> (
        controller: PlaybackController,
        engine: PlaybackControllerEngineStub,
        uiState: AudioUIState,
        tracks: [AudioTrack]
    ) {
        let tracks = [
            makeAudioTrack(name: "xf-done-first", duration: 180),
            makeAudioTrack(name: "xf-done-second", duration: 200),
            makeAudioTrack(name: "xf-done-third", duration: 220),
        ]
        let harness = makeSmartHarness(tracks: tracks, crossfadeDuration: 3, mode: .crossfade)
        try await harness.controller.play(track: makeDisplayTrack(from: tracks[0]), queueEntry: tracks[0])
        return (harness.controller, harness.engine, harness.uiState, tracks)
    }

    @Test("seek routes to engine and updates playing state on success")
    @MainActor
    func seekRoutesToEngineOnSuccess() async throws {
        let harness = makeHarness()
        harness.engine.currentTimeValue = 10
        harness.engine.durationValue = 240
        harness.stateManager.forceUpdateState(.playing(currentTime: 10, duration: 240))

        try await harness.controller.seek(to: 42)

        #expect(harness.engine.seekPositions == [42])
        #expect(harness.stateManager.currentState == .playing(currentTime: 42, duration: 240))
    }

    @Test("seek propagates engine failures and restores previous state")
    @MainActor
    func seekPropagatesFailure() async throws {
        let harness = makeHarness()
        harness.engine.currentTimeValue = 15
        harness.engine.durationValue = 200
        harness.engine.seekError = AudioError.playbackFailed(reason: "seek failed")
        harness.stateManager.forceUpdateState(.paused(currentTime: 15, duration: 200))

        await #expect(throws: (any Error).self) {
            try await harness.controller.seek(to: 75)
        }
        #expect(harness.engine.seekPositions == [75])
        #expect(harness.stateManager.currentState == .paused(currentTime: 15, duration: 200))
    }

    @Test("A-B loop seek updates observable progress to point A in the same cycle")
    @MainActor
    func abLoopSeekUpdatesProgressToPointA() async {
        let sessionManager = PlaybackControllerSessionServiceStub()
        let harness = makeHarness(sessionManager: sessionManager)
        harness.engine.currentTimeValue = 20
        harness.engine.durationValue = 120
        harness.stateManager.forceUpdateState(.playing(currentTime: 19, duration: 120))
        harness.controller.loopCheckHandler = { _ in 5 }

        await harness.controller.refreshPlaybackProgress(engine: harness.engine)

        #expect(harness.engine.seekPositions == [5])
        #expect(harness.stateManager.currentState == .playing(currentTime: 5, duration: 120))
        #expect(
            sessionManager.nowPlayingInfos.last?[MPNowPlayingInfoPropertyElapsedPlaybackTime] as? TimeInterval == 5
        )
    }

    @Test("A-B loop seek failure becomes a typed observable playback error")
    @MainActor
    func abLoopSeekFailureBecomesObservableError() async {
        let harness = makeHarness()
        let expectedError = AudioError.invalidSeekPosition(5)
        harness.engine.currentTimeValue = 20
        harness.engine.durationValue = 120
        harness.engine.seekError = expectedError
        harness.stateManager.forceUpdateState(.playing(currentTime: 19, duration: 120))
        harness.controller.loopCheckHandler = { _ in 5 }

        await harness.controller.refreshPlaybackProgress(engine: harness.engine)

        #expect(harness.engine.seekPositions == [5])
        #expect(harness.stateManager.currentState == .error(expectedError, lastKnownTime: 20))
    }

    // A committed crossfade used to leave the target's successor unarmed, so
    // the next automatic advance had no overlap; it now arms it as a start does.
    @Test("crossfade uses engine configuration, then arms the target's successor with the crossfade overlap")
    @MainActor
    func crossfadeUsesConfigurationAndPreparesNextTrack() async throws {
        let configuration = AudioEngineConfiguration.default
            .with(crossfadeDuration: 3.0)
            .with(playbackRate: 1.25)
            .with(replayGainMode: .track)

        let first = makeAudioTrack(name: "first", duration: 180)
        var second = makeAudioTrack(name: "second", duration: 200)
        second.replayGainTrack = -4
        let third = makeAudioTrack(name: "third", duration: 220)

        // Crossfade validates the target before touching the engine.
        let formatDetectionManager = PlaybackControllerFormatDetectionServiceStub(info: AudioFileInfo(
            url: second.url,
            format: .flac,
            duration: second.duration,
            bitDepth: 24,
            sampleRate: 48_000,
            channels: 2,
            fileSize: 1_024
        ))
        let harness = makeHarness(
            configuration: configuration,
            formatDetectionManager: formatDetectionManager
        )

        harness.queueManager.enqueue(tracks: [first, second, third])
        _ = harness.queueManager.setCurrentTrack(second)

        let displayTrack = makeDisplayTrack(from: second)
        try await harness.controller.crossfade(to: second, displayTrack: displayTrack)

        #expect(await formatDetectionManager.detectedURLs == [second.url])
        #expect(harness.engine.crossfadeCalls.count == 1)
        let call = try #require(harness.engine.crossfadeCalls.first)
        #expect(call.url == second.url)
        #expect(call.duration == 3.0)
        #expect(call.playbackRate == 1.25)
        #expect(call.gainDB == -4)
        #expect(harness.engine.scheduledTransitions.map(\.url) == [third.url])
        #expect(harness.engine.scheduledTransitions.map(\.overlap) == [3])
        #expect(harness.stateManager.currentState == .playing(currentTime: 0, duration: second.duration))
    }

    @Test("gapless play prepares the upcoming queue track")
    @MainActor
    func gaplessPlayPreparesUpcomingTrack() async throws {
        let first = makeAudioTrack(name: "gapless-first", duration: 180)
        let second = makeAudioTrack(name: "gapless-second", duration: 200)
        let info = AudioFileInfo(
            url: first.url,
            format: .flac,
            duration: first.duration,
            bitDepth: 24,
            sampleRate: 48_000,
            channels: 2,
            fileSize: 1_024
        )
        let harness = makeHarness(
            sessionManager: PlaybackControllerSessionServiceStub(),
            formatDetectionManager: PlaybackControllerFormatDetectionServiceStub(info: info)
        )
        harness.queueManager.enqueue(tracks: [first, second])
        _ = harness.queueManager.setCurrentTrack(first)

        try await harness.controller.play(
            track: makeDisplayTrack(from: first),
            queueEntry: first
        )

        #expect(harness.engine.preparedURLs == [second.url])
    }

    @Test("quality mode validates the gain that is then applied, for every Replay Gain mode")
    @MainActor
    func qualityModeValidatesTheAppliedGain() async throws {
        let expectations: [(mode: ReplayGainMode, gain: Float)] = [(.off, 0), (.track, -4), (.album, -2.5)]
        for expectation in expectations {
            var track = makeAudioTrack(name: "gain-\(expectation.mode)", duration: 180)
            track.replayGainTrack = -4
            track.replayGainAlbum = -2.5
            let info = AudioFileInfo(
                url: track.url,
                format: .flac,
                duration: track.duration,
                bitDepth: 24,
                sampleRate: 48_000,
                channels: 2,
                fileSize: 1_024
            )
            let validator = PlaybackControllerValidatorSpy()
            let harness = makeHarness(
                configuration: AudioEngineConfiguration.default
                    .with(performanceMode: .quality)
                    .with(replayGainMode: expectation.mode),
                sessionManager: PlaybackControllerSessionServiceStub(),
                formatDetectionManager: PlaybackControllerFormatDetectionServiceStub(info: info),
                validator: validator
            )
            harness.queueManager.enqueue(tracks: [track])
            _ = harness.queueManager.setCurrentTrack(track)

            try await harness.controller.play(track: makeDisplayTrack(from: track), queueEntry: track)

            let context = try #require(validator.validatedContexts.last, "\(expectation.mode)")
            #expect(context.appliedGainDB == expectation.gain, "\(expectation.mode)")
            #expect(harness.engine.appliedGains == [expectation.gain], "\(expectation.mode)")
            #expect(context.replayGainEnabled == (expectation.mode != .off), "\(expectation.mode)")
            #expect(context.replayGainActive == (expectation.gain != 0), "\(expectation.mode)")
        }
    }

    @Test("quality mode grades a positive gain at the unity it renders; the engine receives the plan for the request")
    @MainActor
    func qualityModeGradesPositiveGainAtUnity() async throws {
        var track = makeAudioTrack(name: "gain-positive", duration: 180)
        track.replayGainTrack = 3
        let info = AudioFileInfo(
            url: track.url, format: .flac, duration: track.duration,
            bitDepth: 24, sampleRate: 48_000, channels: 2, fileSize: 1_024
        )
        let validator = PlaybackControllerValidatorSpy()
        let harness = makeHarness(
            configuration: AudioEngineConfiguration.default
                .with(performanceMode: .quality)
                .with(replayGainMode: .track),
            sessionManager: PlaybackControllerSessionServiceStub(),
            formatDetectionManager: PlaybackControllerFormatDetectionServiceStub(info: info),
            validator: validator
        )
        harness.queueManager.enqueue(tracks: [track])
        _ = harness.queueManager.setCurrentTrack(track)

        try await harness.controller.play(track: makeDisplayTrack(from: track), queueEntry: track)

        let context = try #require(validator.validatedContexts.last)
        #expect(context.appliedGainDB == 0)
        #expect(context.replayGainActive == false)
        #expect(context.limiterEngaged == false)
        #expect(context.hasDSP == false)
        #expect(harness.engine.appliedGains == [3])
        let plan = try #require(harness.engine.appliedGainStages.last)
        #expect(plan.isUnity)
        #expect(plan.limit == .positiveGainOff)
    }

    @Test("an untagged track normalizes to the target from its analysis; a tag wins; album mode stays tag-only")
    @MainActor
    func untaggedTrackUsesLoudnessDerivedGain() async throws {
        struct Expectation {
            let name: String
            let mode: ReplayGainMode
            let tag: Float?
            let loudness: Float?
            let gain: Float
        }
        let expectations = [
            Expectation(name: "untagged-analyzed", mode: .track, tag: nil, loudness: -20, gain: 4),
            Expectation(name: "tagged-analyzed", mode: .track, tag: -4, loudness: -20, gain: -4),
            Expectation(name: "untagged-unanalyzed", mode: .track, tag: nil, loudness: nil, gain: 0),
            Expectation(name: "clamped-quiet", mode: .track, tag: nil, loudness: -50, gain: 12),
            Expectation(name: "clamped-loud", mode: .track, tag: nil, loudness: 20, gain: -24),
            Expectation(name: "album-untagged", mode: .album, tag: nil, loudness: -20, gain: 0),
            Expectation(name: "off", mode: .off, tag: nil, loudness: -20, gain: 0),
        ]
        for expectation in expectations {
            var track = makeAudioTrack(name: expectation.name, duration: 180)
            track.replayGainTrack = expectation.tag
            let info = AudioFileInfo(
                url: track.url, format: .flac, duration: track.duration,
                bitDepth: 24, sampleRate: 48_000, channels: 2, fileSize: 1_024
            )
            let profiles = PlaybackControllerLoudnessProfileStub()
            if let loudness = expectation.loudness {
                profiles.profiles[track.id] = makeLoudnessProfile(trackID: track.id, loudness: loudness)
            }
            let harness = makeHarness(
                configuration: AudioEngineConfiguration.default.with(replayGainMode: expectation.mode),
                sessionManager: PlaybackControllerSessionServiceStub(),
                formatDetectionManager: PlaybackControllerFormatDetectionServiceStub(info: info)
            )
            harness.controller.setLoudnessProfileProvider(profiles)
            harness.queueManager.enqueue(tracks: [track])
            _ = harness.queueManager.setCurrentTrack(track)

            try await harness.controller.play(track: makeDisplayTrack(from: track), queueEntry: track)
            #expect(harness.engine.appliedGains == [expectation.gain], Comment(rawValue: expectation.name))

            // A settings-driven reapply resolves the same gain for the same track.
            await harness.controller.reapplyPlaybackParameters()
            #expect(
                harness.engine.appliedGains == [expectation.gain, expectation.gain],
                Comment(rawValue: expectation.name)
            )
        }
    }

    @Test("smart transitions arm an overlap from both analyses and never crossfade at completion")
    @MainActor
    func smartTransitionsArmAnOverlap() async throws {
        let first = makeAudioTrack(name: "smart-first", duration: 180)
        let second = makeAudioTrack(name: "smart-second", duration: 200)
        let profiles = PlaybackControllerLoudnessProfileStub()
        profiles.profiles[first.id] = makeLoudnessProfile(trackID: first.id, loudness: -16, fadeOutSeconds: 3)
        profiles.profiles[second.id] = makeLoudnessProfile(trackID: second.id, loudness: -16, fadeInSeconds: 2)
        let harness = makeSmartHarness(tracks: [first, second], crossfadeDuration: 2)
        harness.controller.setLoudnessProfileProvider(profiles)

        try await harness.controller.play(track: makeDisplayTrack(from: first), queueEntry: first)

        let scheduled = try #require(harness.engine.scheduledTransitions.last)
        #expect(scheduled.url == second.url)
        #expect(abs(scheduled.overlap - 5) < 0.001)
        #expect(scheduled.gainDB == 0)
        #expect(harness.controller.shouldCrossfadeAtCompletion == false)
    }

    @Test("smart transitions plan a boosted pair on the gain each chain renders, not the request")
    @MainActor
    func smartTransitionsPlanOnTheRenderedGain() async throws {
        let first = makeAudioTrack(name: "boost-first", duration: 180)
        let second = makeAudioTrack(name: "boost-second", duration: 200)
        let profiles = PlaybackControllerLoudnessProfileStub()
        // Both untagged tracks sit 4 LU under the target: Track mode requests
        // +4 dB, which the gain stage renders at unity.
        profiles.profiles[first.id] = makeLoudnessProfile(trackID: first.id, loudness: -20, fadeOutSeconds: 3)
        profiles.profiles[second.id] = makeLoudnessProfile(trackID: second.id, loudness: -20, fadeInSeconds: 2)
        let harness = makeSmartHarness(tracks: [first, second], crossfadeDuration: 2, replayGainMode: .track)
        harness.controller.setLoudnessProfileProvider(profiles)

        try await harness.controller.play(track: makeDisplayTrack(from: first), queueEntry: first)

        let scheduled = try #require(harness.engine.scheduledTransitions.last)
        #expect(abs(scheduled.overlap - 5) < 0.001)
        #expect(scheduled.gainDB == 4)
        #expect(scheduled.gainStage.appliedDB == 0)
        #expect(scheduled.gainStage.isUnity)
    }

    @Test("smart transitions plan a raised pair on each plan's applied gain")
    @MainActor
    func smartTransitionsPlanOnTheAppliedGain() async throws {
        let first = makeAudioTrack(name: "raised-first", duration: 180)
        let second = makeAudioTrack(name: "raised-second", duration: 200)
        let profiles = PlaybackControllerLoudnessProfileStub()
        let firstProfile = makeLoudnessProfile(trackID: first.id, loudness: -20, fadeOutSeconds: 3, truePeakDBTP: -9)
        let secondProfile = makeLoudnessProfile(trackID: second.id, loudness: -20, fadeInSeconds: 2, truePeakDBTP: -9)
        profiles.profiles[first.id] = firstProfile
        profiles.profiles[second.id] = secondProfile
        let harness = makeSmartHarness(
            tracks: [first, second], crossfadeDuration: 2, replayGainMode: .track, positiveGainEnabled: true
        )
        harness.engine.supportsPositiveGainValue = true
        harness.controller.setLoudnessProfileProvider(profiles)

        try await harness.controller.play(track: makeDisplayTrack(from: first), queueEntry: first)

        let scheduled = try #require(harness.engine.scheduledTransitions.last)
        #expect(scheduled.gainStage.appliedDB == 4)
        #expect(scheduled.gainStage.boostDB == 4)
        let expected = TransitionPlanner.plan(
            from: TransitionPlanner.Endpoint(
                albumKey: PlaybackController.albumKey(for: first), discNumber: first.discNumber, trackNumber: first.trackNumber,
                profile: firstProfile, gainDB: 4
            ),
            to: TransitionPlanner.Endpoint(
                albumKey: PlaybackController.albumKey(for: second), discNumber: second.discNumber, trackNumber: second.trackNumber,
                profile: secondProfile, gainDB: 4
            ),
            mode: .smart,
            crossfadeDuration: 2
        )
        guard case let .overlap(seconds) = expected else {
            Issue.record("expected an overlap plan, got \(expected)")
            return
        }
        #expect(abs(scheduled.overlap - seconds) < 0.001)
        #expect(abs(scheduled.overlap - 5) > 0.01, "a raised pair hands over earlier than a unity pair")
    }

    @Test("the validated plan is the applied plan, with Raise Quiet Tracks on and off, with and without a measured peak")
    @MainActor
    func validatedPlanIsTheAppliedPlan() async throws {
        let requests: [(mode: ReplayGainMode, request: Float)] = [(.off, 0), (.track, 4.5), (.album, 3)]
        for (mode, request) in requests {
            for positiveGainEnabled in [false, true] {
                for truePeak: Float? in [nil, -2] {
                    let label = Comment(rawValue: "\(mode) raise=\(positiveGainEnabled) peak=\(String(describing: truePeak))")
                    var track = makeAudioTrack(name: "plan-\(mode)-\(positiveGainEnabled)", duration: 180)
                    track.replayGainTrack = 4.5
                    track.replayGainAlbum = 3
                    let info = AudioFileInfo(
                        url: track.url, format: .flac, duration: track.duration,
                        bitDepth: 24, sampleRate: 48_000, channels: 2, fileSize: 1_024
                    )
                    let profiles = PlaybackControllerLoudnessProfileStub()
                    profiles.profiles[track.id] = makeLoudnessProfile(trackID: track.id, loudness: -20, truePeakDBTP: truePeak)
                    let validator = PlaybackControllerValidatorSpy()
                    let harness = makeHarness(
                        configuration: AudioEngineConfiguration.default
                            .with(performanceMode: .quality)
                            .with(replayGainMode: mode)
                            .with(positiveGainEnabled: positiveGainEnabled),
                        sessionManager: PlaybackControllerSessionServiceStub(),
                        formatDetectionManager: PlaybackControllerFormatDetectionServiceStub(info: info),
                        validator: validator
                    )
                    harness.engine.supportsPositiveGainValue = true
                    harness.controller.setLoudnessProfileProvider(profiles)
                    harness.queueManager.enqueue(tracks: [track])
                    _ = harness.queueManager.setCurrentTrack(track)

                    try await harness.controller.play(track: makeDisplayTrack(from: track), queueEntry: track)

                    let expected = GainStagePolicy.plan(
                        requestedDB: request,
                        truePeakDBTP: truePeak,
                        context: .make(positiveGainEnabled: positiveGainEnabled, channelCount: 2)
                    )
                    let applied = try #require(harness.engine.appliedGainStages.last, label)
                    let context = try #require(validator.validatedContexts.last, label)
                    #expect(applied == expected, label)
                    #expect(context.appliedGainDB == applied.appliedDB, label)
                    #expect(context.limiterEngaged == applied.limiterEngaged, label)
                    #expect(context.headroomDB == applied.headroomDB, label)
                    #expect(context.gainLimit == applied.limit, label)
                }
            }
        }
    }

    @Test("an engine that cannot boost receives no boost even with Raise Quiet Tracks on")
    @MainActor
    func engineWithoutBoostGetsNoBoost() async throws {
        var track = makeAudioTrack(name: "no-boost", duration: 180)
        track.replayGainTrack = 4.5
        let info = AudioFileInfo(
            url: track.url, format: .flac, duration: track.duration,
            bitDepth: 24, sampleRate: 48_000, channels: 2, fileSize: 1_024
        )
        let harness = makeHarness(
            configuration: AudioEngineConfiguration.default
                .with(replayGainMode: .track)
                .with(positiveGainEnabled: true),
            sessionManager: PlaybackControllerSessionServiceStub(),
            formatDetectionManager: PlaybackControllerFormatDetectionServiceStub(info: info)
        )
        harness.queueManager.enqueue(tracks: [track])
        _ = harness.queueManager.setCurrentTrack(track)

        try await harness.controller.play(track: makeDisplayTrack(from: track), queueEntry: track)

        let plan = try #require(harness.engine.appliedGainStages.last)
        #expect(plan.isUnity)
        #expect(plan.limit == .unsupported(.engine))
    }

    @Test("adoption applies and validates the fresh plan when no limiter would flip")
    @MainActor
    func adoptionAppliesTheFreshPlan() async throws {
        let first = makeAudioTrack(name: "armed-first", duration: 180)
        let second = makeAudioTrack(name: "armed-second", duration: 200)
        let info = AudioFileInfo(
            url: first.url, format: .flac, duration: first.duration,
            bitDepth: 24, sampleRate: 48_000, channels: 2, fileSize: 1_024
        )
        let profiles = PlaybackControllerLoudnessProfileStub()
        let validator = PlaybackControllerValidatorSpy()
        let harness = makeHarness(
            configuration: AudioEngineConfiguration.default
                .with(performanceMode: .quality)
                .with(replayGainMode: .track),
            sessionManager: PlaybackControllerSessionServiceStub(),
            formatDetectionManager: PlaybackControllerFormatDetectionServiceStub(info: info),
            validator: validator
        )
        harness.controller.setLoudnessProfileProvider(profiles)
        harness.queueManager.enqueue(tracks: [first, second])
        _ = harness.queueManager.setCurrentTrack(first)
        try await harness.controller.play(track: makeDisplayTrack(from: first), queueEntry: first)
        let armed = try #require(harness.engine.scheduledTransitions.last)
        #expect(armed.url == second.url)
        #expect(armed.gainStage == .defaultSettings(requestedDB: 0))

        // An analysis of the successor finishes while its chain is armed.
        profiles.profiles[second.id] = makeLoudnessProfile(trackID: second.id, loudness: -10)
        harness.engine.preparedTransitionToConsume = .renderBoundary
        _ = harness.queueManager.setCurrentTrack(second)
        try await harness.controller.play(track: makeDisplayTrack(from: second), queueEntry: second)

        let fresh = GainStagePlan.defaultSettings(requestedDB: -6)
        #expect(harness.engine.appliedGainStages.last == fresh, "as before plans existed, the fresh gain applies")
        let context = try #require(validator.validatedContexts.last)
        #expect(context.appliedGainDB == -6)
    }

    @Test("adoption keeps the armed plan when the fresh plan would flip the limiter, and EQ never re-resolves it")
    @MainActor
    func adoptionKeepsTheArmedPlanAcrossALimiterFlip() async throws {
        for headroomEnabled in [false, true] {
            let label = Comment(rawValue: "headroom=\(headroomEnabled)")
            let first = makeAudioTrack(name: "flip-first-\(headroomEnabled)", duration: 180)
            let second = makeAudioTrack(name: "flip-second-\(headroomEnabled)", duration: 200)
            let info = AudioFileInfo(
                url: first.url, format: .flac, duration: first.duration,
                bitDepth: 24, sampleRate: 48_000, channels: 2, fileSize: 1_024
            )
            let profiles = PlaybackControllerLoudnessProfileStub()
            let harness = makeHarness(
                configuration: AudioEngineConfiguration.default
                    .with(replayGainMode: .track)
                    .with(positiveGainEnabled: true)
                    .with(headroomEnabled: headroomEnabled),
                sessionManager: PlaybackControllerSessionServiceStub(),
                formatDetectionManager: PlaybackControllerFormatDetectionServiceStub(info: info)
            )
            harness.engine.supportsPositiveGainValue = true
            harness.controller.setLoudnessProfileProvider(profiles)
            harness.queueManager.enqueue(tracks: [first, second])
            _ = harness.queueManager.setCurrentTrack(first)
            try await harness.controller.play(track: makeDisplayTrack(from: first), queueEntry: first)
            let armed = try #require(harness.engine.scheduledTransitions.last, label)
            #expect(armed.gainStage.isUnity, label)

            // The analysis arrives: re-planning would boost +4 dB through the
            // limiter on the chain that is already sounding.
            profiles.profiles[second.id] = makeLoudnessProfile(trackID: second.id, loudness: -20, truePeakDBTP: -9)
            harness.engine.preparedTransitionToConsume = .renderBoundary
            _ = harness.queueManager.setCurrentTrack(second)
            try await harness.controller.play(track: makeDisplayTrack(from: second), queueEntry: second)
            #expect(harness.engine.appliedGainStages.last == armed.gainStage, label)

            // An EQ edit derives headroom from the armed plan's own inputs; it
            // never picks up the analysis and steps the level.
            let applied = harness.engine.appliedGainStages
            var equalizer = EqualizerConfiguration.default
            equalizer.isEnabled = true
            _ = await harness.engineManager.updateEqualizerConfiguration(equalizer)
            await harness.controller.reapplyGainStageAfterEqualizerChange()
            if headroomEnabled {
                let rederived = try #require(harness.engine.appliedGainStages.last, label)
                #expect(harness.engine.appliedGainStages.count == applied.count + 1, label)
                #expect(rederived.trimDB == -3, label)
                #expect(rederived.boostDB == 0, label)
                #expect(rederived.requestedDB == 0, label)
            } else {
                #expect(harness.engine.appliedGainStages == applied, label)
            }
        }
    }

    @Test("an EQ edit during a crossfade leaves the outgoing track's gain unchanged")
    @MainActor
    func equalizerEditDuringACrossfadeKeepsTheOutgoingGain() async throws {
        for headroomEnabled in [false, true] {
            let label = Comment(rawValue: "headroom=\(headroomEnabled)")
            let first = makeAudioTrack(name: "xfade-eq-first-\(headroomEnabled)", duration: 180)
            let second = makeAudioTrack(name: "xfade-eq-second-\(headroomEnabled)", duration: 200)
            let info = AudioFileInfo(
                url: first.url, format: .flac, duration: first.duration,
                bitDepth: 24, sampleRate: 48_000, channels: 2, fileSize: 1_024
            )
            let profiles = PlaybackControllerLoudnessProfileStub()
            profiles.profiles[first.id] = makeLoudnessProfile(trackID: first.id, loudness: -10)
            profiles.profiles[second.id] = makeLoudnessProfile(trackID: second.id, loudness: -20)
            let harness = makeHarness(
                configuration: AudioEngineConfiguration.default
                    .with(replayGainMode: .track)
                    .with(crossfadeDuration: 3)
                    .with(headroomEnabled: headroomEnabled),
                sessionManager: PlaybackControllerSessionServiceStub(),
                formatDetectionManager: PlaybackControllerFormatDetectionServiceStub(info: info)
            )
            harness.controller.setLoudnessProfileProvider(profiles)
            harness.queueManager.enqueue(tracks: [first, second])
            _ = harness.queueManager.setCurrentTrack(first)
            try await harness.controller.play(track: makeDisplayTrack(from: first), queueEntry: first)
            #expect(harness.engine.appliedGainStages.last?.appliedDB == -6, label)

            let clock = ControlledTestClock()
            harness.engine.crossfadeClock = clock
            let controller = harness.controller
            let displayTrack = makeDisplayTrack(from: second)
            let transition = Task { @MainActor in
                try await controller.crossfade(to: second, displayTrack: displayTrack)
            }
            try await clock.waitUntilSleeperCount()
            let applied = harness.engine.appliedGainStages

            var equalizer = EqualizerConfiguration.default
            equalizer.isEnabled = true
            _ = await harness.engineManager.updateEqualizerConfiguration(equalizer)
            await harness.controller.reapplyGainStageAfterEqualizerChange()
            #expect(harness.engine.appliedGainStages == applied, label)

            clock.advance(by: .seconds(1))
            try await transition.value
            // The incoming track was planned from its own analysis (+4 dB, at
            // unity while Raise Quiet Tracks is off).
            #expect(harness.engine.crossfadeCalls.last?.gainStage.requestedDB == 4, label)
            #expect(harness.engine.crossfadeCalls.last?.gainStage.isUnity == true, label)
        }
    }

    @Test("a reapply re-plans the sounding track after rate, EQ and both new settings")
    @MainActor
    func reapplyReplansAfterEachPolicyInput() async throws {
        var track = makeAudioTrack(name: "replan", duration: 180)
        track.replayGainTrack = 4.5
        let info = AudioFileInfo(
            url: track.url, format: .flac, duration: track.duration,
            bitDepth: 24, sampleRate: 48_000, channels: 2, fileSize: 1_024
        )
        let harness = makeHarness(
            configuration: AudioEngineConfiguration.default.with(replayGainMode: .track),
            sessionManager: PlaybackControllerSessionServiceStub(),
            formatDetectionManager: PlaybackControllerFormatDetectionServiceStub(info: info)
        )
        harness.engine.supportsPositiveGainValue = true
        harness.queueManager.enqueue(tracks: [track])
        _ = harness.queueManager.setCurrentTrack(track)
        try await harness.controller.play(track: makeDisplayTrack(from: track), queueEntry: track)
        #expect(harness.engine.appliedGainStages.last?.isUnity == true)

        // Headroom alone leaves a unity plan untouched.
        await harness.engineManager.updateConfiguration(harness.engineManager.configuration.with(headroomEnabled: true))
        await harness.controller.reapplyPlaybackParameters()
        #expect(harness.engine.appliedGainStages.last?.isUnity == true)

        // A playback rate engages headroom.
        await harness.engineManager.updateConfiguration(harness.engineManager.configuration.with(playbackRate: 1.25))
        await harness.controller.reapplyPlaybackParameters()
        #expect(harness.engine.appliedGainStages.last?.trimDB == -3)
        await harness.engineManager.updateConfiguration(harness.engineManager.configuration.with(playbackRate: 1))
        await harness.controller.reapplyPlaybackParameters()
        #expect(harness.engine.appliedGainStages.last?.isUnity == true)

        // EQ engages headroom; the engine is touched only when the plan moves.
        var equalizer = EqualizerConfiguration.default
        equalizer.isEnabled = true
        _ = await harness.engineManager.updateEqualizerConfiguration(equalizer)
        await harness.controller.reapplyGainStageAfterEqualizerChange()
        #expect(harness.engine.appliedGainStages.last?.trimDB == -3)
        let countWithEqualizer = harness.engine.appliedGainStages.count
        await harness.controller.reapplyGainStageAfterEqualizerChange()
        #expect(harness.engine.appliedGainStages.count == countWithEqualizer, "an unchanged plan is not re-sent")
        equalizer.isEnabled = false
        _ = await harness.engineManager.updateEqualizerConfiguration(equalizer)
        await harness.controller.reapplyGainStageAfterEqualizerChange()
        #expect(harness.engine.appliedGainStages.last?.isUnity == true)

        // Raise Quiet Tracks boosts the unmeasured tag through the limiter,
        // with the headroom after it.
        await harness.engineManager.updateConfiguration(harness.engineManager.configuration.with(positiveGainEnabled: true))
        await harness.controller.reapplyPlaybackParameters()
        let raised = try #require(harness.engine.appliedGainStages.last)
        #expect(raised.boostDB == 4.5)
        #expect(raised.trimDB == -3)
        #expect(raised.limit == .unknownPeak(capDB: 6))
    }

    @Test("an EQ change with headroom off never touches the engine's gain stage")
    @MainActor
    func equalizerChangeWithoutHeadroomKeepsThePlan() async throws {
        var track = makeAudioTrack(name: "eq-no-headroom", duration: 180)
        track.replayGainTrack = -2
        let info = AudioFileInfo(
            url: track.url, format: .flac, duration: track.duration,
            bitDepth: 24, sampleRate: 48_000, channels: 2, fileSize: 1_024
        )
        let harness = makeHarness(
            configuration: AudioEngineConfiguration.default.with(replayGainMode: .track),
            sessionManager: PlaybackControllerSessionServiceStub(),
            formatDetectionManager: PlaybackControllerFormatDetectionServiceStub(info: info)
        )
        harness.queueManager.enqueue(tracks: [track])
        _ = harness.queueManager.setCurrentTrack(track)
        try await harness.controller.play(track: makeDisplayTrack(from: track), queueEntry: track)
        let before = harness.engine.appliedGainStages

        var equalizer = EqualizerConfiguration.default
        equalizer.isEnabled = true
        _ = await harness.engineManager.updateEqualizerConfiguration(equalizer)
        await harness.controller.reapplyGainStageAfterEqualizerChange()

        #expect(harness.engine.appliedGainStages == before)
    }

    @Test("a reapply re-arms the successor only when its plan changed")
    @MainActor
    func reapplyRearmsTheSuccessorWhenItsPlanChanged() async throws {
        let first = makeAudioTrack(name: "rearm-first", duration: 180)
        var second = makeAudioTrack(name: "rearm-second", duration: 200)
        second.replayGainTrack = -4
        let info = AudioFileInfo(
            url: first.url, format: .flac, duration: first.duration,
            bitDepth: 24, sampleRate: 48_000, channels: 2, fileSize: 1_024
        )
        let harness = makeHarness(
            configuration: AudioEngineConfiguration.default.with(replayGainMode: .track),
            sessionManager: PlaybackControllerSessionServiceStub(),
            formatDetectionManager: PlaybackControllerFormatDetectionServiceStub(info: info)
        )
        harness.queueManager.enqueue(tracks: [first, second])
        _ = harness.queueManager.setCurrentTrack(first)
        try await harness.controller.play(track: makeDisplayTrack(from: first), queueEntry: first)
        #expect(harness.engine.scheduledTransitions.map(\.gainStage) == [.defaultSettings(requestedDB: -4)])

        // Nothing feeding the successor's plan changed: it stays armed.
        await harness.controller.reapplyPlaybackParameters()
        #expect(harness.engine.scheduledTransitions.count == 1)

        await harness.engineManager.updateConfiguration(harness.engineManager.configuration.with(replayGainMode: .off))
        await harness.controller.reapplyPlaybackParameters()
        #expect(harness.engine.scheduledTransitions.map(\.gainStage).last == .unity)
        #expect(harness.engine.scheduledTransitions.count == 2)
    }

    @Test("a limiter change on the sounding track re-arms its successor unless the boundary may be sounding")
    @MainActor
    func ownerLimiterChangeRearmsTheSuccessor() async throws {
        // The engine aligns the armed start to the latency of the owner's
        // chain, which its limiter sets. The successor's own plan, an
        // attenuation, renders the same whether Raise Quiet Tracks is on or off.
        let states: [(name: String, position: TimeInterval, rearms: Bool)] = [
            ("well before the boundary", 10, true),
            ("inside the margin", 119, false),
        ]
        for state in states {
            let label = Comment(rawValue: state.name)
            var first = makeAudioTrack(name: "limiter-owner", duration: 120)
            first.replayGainTrack = 4.5
            var second = makeAudioTrack(name: "limiter-next", duration: 200)
            second.replayGainTrack = -4
            let harness = makeSmartHarness(
                tracks: [first, second],
                crossfadeDuration: 0,
                mode: .off,
                replayGainMode: .track,
                positiveGainEnabled: true
            )
            harness.engine.supportsPositiveGainValue = true
            try await harness.controller.play(track: makeDisplayTrack(from: first), queueEntry: first)
            #expect(harness.engine.appliedGainStages.last?.limiterEngaged == true, label)
            let armed = try #require(harness.engine.scheduledTransitions.last, label)
            #expect(armed.gainStage.trimDB == -4, label)

            harness.engine.currentTimeValue = state.position
            await harness.engineManager.updateConfiguration(
                harness.engineManager.configuration.with(positiveGainEnabled: false)
            )
            await harness.controller.reapplyPlaybackParameters()

            #expect(harness.engine.appliedGainStages.last?.limiterEngaged == false, label)
            #expect(harness.engine.scheduledTransitions.count == (state.rearms ? 2 : 1), label)
            #expect(harness.engine.invalidateCallCount == (state.rearms ? 1 : 0), label)
            if state.rearms {
                // The re-armed successor records the owner's new limiter
                // state, so a second reapply leaves it armed.
                await harness.controller.reapplyPlaybackParameters()
                #expect(harness.engine.scheduledTransitions.count == 2, label)
            }
        }
    }

    @Test("a rate change re-arms the successor on the new clock unless its boundary may be sounding")
    @MainActor
    func rateChangeRearmsTheSuccessor() async throws {
        // Remaining owner time at the new rate decides whether the armed
        // boundary may already be sounding.
        let states: [(name: String, position: TimeInterval, rearms: Bool)] = [
            ("well before the boundary", 10, true),
            ("inside the margin at the new rate", 119, false),
        ]
        for state in states {
            let label = Comment(rawValue: state.name)
            let first = makeAudioTrack(name: "rate-first", duration: 120)
            let second = makeAudioTrack(name: "rate-second", duration: 200)
            let harness = makeSmartHarness(tracks: [first, second], crossfadeDuration: 0, mode: .off)
            try await harness.controller.play(track: makeDisplayTrack(from: first), queueEntry: first)
            #expect(harness.engine.scheduledTransitions.map(\.url) == [second.url], label)

            harness.engine.currentTimeValue = state.position
            await harness.engineManager.updateConfiguration(harness.engineManager.configuration.with(playbackRate: 2))
            await harness.controller.reapplyPlaybackParameters()

            #expect(harness.engine.scheduledTransitions.count == (state.rearms ? 2 : 1), label)
            #expect(harness.engine.invalidateCallCount == (state.rearms ? 1 : 0), label)
            if state.rearms {
                // The re-armed successor carries the new rate, so a second
                // reapply at the same rate leaves it armed.
                await harness.controller.reapplyPlaybackParameters()
                #expect(harness.engine.scheduledTransitions.count == 2, label)
            }
        }
    }

    @Test("the armed successor records the rate it was scheduled at, so a change during scheduling re-arms")
    @MainActor
    func armedRateIsTheSchedulingRate() async throws {
        let first = makeAudioTrack(name: "arm-rate-first", duration: 120)
        let second = makeAudioTrack(name: "arm-rate-second", duration: 200)
        let harness = makeSmartHarness(tracks: [first, second], crossfadeDuration: 0, mode: .off)
        let engineManager = harness.engineManager
        harness.engine.onScheduleTransition = {
            await engineManager.updateConfiguration(engineManager.configuration.with(playbackRate: 2))
        }
        try await harness.controller.play(track: makeDisplayTrack(from: first), queueEntry: first)
        #expect(harness.engine.scheduledTransitions.count == 1)

        await harness.controller.reapplyPlaybackParameters()

        #expect(harness.engine.scheduledTransitions.count == 2, "scheduled at 1x, so the 2x rate re-arms it")
    }

    @Test("a Replay Gain change never re-arms an overlap that may be sounding or a boundary that committed")
    @MainActor
    func reapplyNeverRearmsASoundingOverlap() async throws {
        // Remaining owner time, owner duration as the engine reports it.
        let states: [(name: String, position: TimeInterval, duration: TimeInterval, rearms: Bool)] = [
            ("before the window", 100, 120, true),
            ("inside the window", 116, 120, false),
            ("inside the margin", 114.5, 120, false),
            ("committed", 0.4, 200, false),
        ]
        for state in states {
            let label = Comment(rawValue: state.name)
            let first = makeAudioTrack(name: "sounding-first", duration: 180)
            var second = makeAudioTrack(name: "sounding-second", duration: 200)
            second.replayGainTrack = -4
            let profiles = PlaybackControllerLoudnessProfileStub()
            profiles.profiles[first.id] = makeLoudnessProfile(trackID: first.id, loudness: -16, fadeOutSeconds: 3)
            profiles.profiles[second.id] = makeLoudnessProfile(trackID: second.id, loudness: -16, fadeInSeconds: 2)
            let harness = makeSmartHarness(tracks: [first, second], crossfadeDuration: 2, replayGainMode: .track)
            harness.controller.setLoudnessProfileProvider(profiles)
            try await harness.controller.play(track: makeDisplayTrack(from: first), queueEntry: first)
            let armed = try #require(harness.engine.scheduledTransitions.last, label)
            #expect(armed.overlap > 4, label)
            #expect(armed.gainStage.trimDB == -4, label)

            harness.engine.currentTimeValue = state.position
            harness.engine.durationValue = state.duration
            await harness.engineManager.updateConfiguration(harness.engineManager.configuration.with(replayGainMode: .off))
            await harness.controller.reapplyPlaybackParameters()

            #expect(harness.engine.scheduledTransitions.count == (state.rearms ? 2 : 1), label)
            #expect(harness.engine.invalidateCallCount == (state.rearms ? 1 : 0), label)
        }
    }

    @Test("two requests that both render at unity do not re-arm the successor")
    @MainActor
    func reapplyKeepsASuccessorThatRendersAlike() async throws {
        let first = makeAudioTrack(name: "alike-first", duration: 180)
        var second = makeAudioTrack(name: "alike-second", duration: 200)
        second.replayGainTrack = 4
        second.replayGainAlbum = 3
        let info = AudioFileInfo(
            url: first.url, format: .flac, duration: first.duration,
            bitDepth: 24, sampleRate: 48_000, channels: 2, fileSize: 1_024
        )
        let harness = makeHarness(
            configuration: AudioEngineConfiguration.default.with(replayGainMode: .track),
            sessionManager: PlaybackControllerSessionServiceStub(),
            formatDetectionManager: PlaybackControllerFormatDetectionServiceStub(info: info)
        )
        harness.queueManager.enqueue(tracks: [first, second])
        _ = harness.queueManager.setCurrentTrack(first)
        try await harness.controller.play(track: makeDisplayTrack(from: first), queueEntry: first)
        #expect(harness.engine.scheduledTransitions.map(\.gainStage) == [.defaultSettings(requestedDB: 4)])

        await harness.engineManager.updateConfiguration(harness.engineManager.configuration.with(replayGainMode: .album))
        await harness.controller.reapplyPlaybackParameters()

        #expect(harness.engine.scheduledTransitions.count == 1, "+3 dB renders at unity like +4 dB")
        #expect(harness.engine.invalidateCallCount == 0)
    }

    // The smart fallback used to arm nothing and start the configured
    // crossfade from the completion callback, after the outgoing track had
    // ended. On the native engine it is now armed as an overlap, as crossfade
    // mode is; AudioKit, which renders no overlap, keeps the completion path.
    @Test("smart transitions fall back to the configured crossfade as an overlap when an analysis is missing")
    @MainActor
    func smartTransitionsFallBackWithoutAnalyses() async throws {
        let first = makeAudioTrack(name: "fallback-first", duration: 180)
        let second = makeAudioTrack(name: "fallback-second", duration: 200)

        let overlapping = makeSmartHarness(tracks: [first, second], crossfadeDuration: 2)
        try await overlapping.controller.play(track: makeDisplayTrack(from: first), queueEntry: first)
        let armed = try #require(overlapping.engine.scheduledTransitions.last)
        #expect(armed.url == second.url)
        #expect(armed.overlap == 2)
        #expect(overlapping.controller.shouldCrossfadeAtCompletion == false)

        let onAudioKit = makeSmartHarness(tracks: [first, second], crossfadeDuration: 2, engineType: .audioKitEngine)
        try await onAudioKit.controller.play(track: makeDisplayTrack(from: first), queueEntry: first)
        #expect(onAudioKit.engine.scheduledTransitions.isEmpty)
        #expect(onAudioKit.controller.shouldCrossfadeAtCompletion == true)

        let gapless = makeSmartHarness(tracks: [first, second], crossfadeDuration: 0)
        try await gapless.controller.play(track: makeDisplayTrack(from: first), queueEntry: first)
        #expect(gapless.engine.scheduledTransitions.map(\.overlap) == [0])
        #expect(gapless.controller.shouldCrossfadeAtCompletion == false)
    }

    @Test("smart transitions keep consecutive album tracks gapless")
    @MainActor
    func smartTransitionsKeepAlbumNeighborsGapless() async throws {
        var first = makeAudioTrack(name: "album-3", duration: 180)
        first.trackNumber = 3
        first.discNumber = 1
        var second = makeAudioTrack(name: "album-4", duration: 200)
        second.trackNumber = 4
        second.discNumber = 1
        let profiles = PlaybackControllerLoudnessProfileStub()
        profiles.profiles[first.id] = makeLoudnessProfile(trackID: first.id, loudness: -16, fadeOutSeconds: 3)
        profiles.profiles[second.id] = makeLoudnessProfile(trackID: second.id, loudness: -16, fadeInSeconds: 2)
        let harness = makeSmartHarness(tracks: [first, second], crossfadeDuration: 2)
        harness.controller.setLoudnessProfileProvider(profiles)

        try await harness.controller.play(track: makeDisplayTrack(from: first), queueEntry: first)

        #expect(harness.engine.scheduledTransitions.map(\.overlap) == [0])
        #expect(harness.controller.shouldCrossfadeAtCompletion == false)
    }

    @Test("transitions off arm a gapless boundary and never crossfade")
    @MainActor
    func transitionsOffArmGapless() async throws {
        let first = makeAudioTrack(name: "off-first", duration: 180)
        let second = makeAudioTrack(name: "off-second", duration: 200)
        let harness = makeSmartHarness(tracks: [first, second], crossfadeDuration: 3, mode: .off)

        try await harness.controller.play(track: makeDisplayTrack(from: first), queueEntry: first)

        #expect(harness.engine.scheduledTransitions.map(\.overlap) == [0])
        #expect(harness.controller.shouldCrossfadeAtCompletion == false)
    }

    // Crossfade mode used to arm nothing and start the fade from the
    // completion callback, after the outgoing track had already ended. It now
    // arms the configured duration as an overlap on the native engine.
    @Test("crossfade mode arms the configured duration as an overlap and never crossfades at completion")
    @MainActor
    func crossfadeModeArmsTheOverlap() async throws {
        let first = makeAudioTrack(name: "xf-first", duration: 180)
        let second = makeAudioTrack(name: "xf-second", duration: 200)
        let harness = makeSmartHarness(tracks: [first, second], crossfadeDuration: 3, mode: .crossfade)

        try await harness.controller.play(track: makeDisplayTrack(from: first), queueEntry: first)

        let scheduled = try #require(harness.engine.scheduledTransitions.last)
        #expect(scheduled.url == second.url)
        #expect(scheduled.overlap == 3)
        #expect(harness.controller.shouldCrossfadeAtCompletion == false)
    }

    @Test("crossfade mode on AudioKit arms nothing and crossfades at completion")
    @MainActor
    func crossfadeModeOnAudioKitCrossfadesAtCompletion() async throws {
        let first = makeAudioTrack(name: "xf-ak-first", duration: 180)
        let second = makeAudioTrack(name: "xf-ak-second", duration: 200)
        let harness = makeSmartHarness(
            tracks: [first, second], crossfadeDuration: 3, mode: .crossfade, engineType: .audioKitEngine
        )

        try await harness.controller.play(track: makeDisplayTrack(from: first), queueEntry: first)

        #expect(harness.engine.scheduledTransitions.isEmpty)
        #expect(harness.controller.shouldCrossfadeAtCompletion == true)
    }

    // With Gapless off, crossfade mode used to arm nothing and fade in from
    // silence at completion. Gapless governs render boundaries; an overlap
    // the engine renders is armed regardless, as Settings promises.
    @Test("crossfade mode arms its overlap with gapless off too")
    @MainActor
    func crossfadeModeWithGaplessOffStillOverlaps() async throws {
        let first = makeAudioTrack(name: "xf-nogapless-first", duration: 180)
        let second = makeAudioTrack(name: "xf-nogapless-second", duration: 200)
        let harness = makeSmartHarness(tracks: [first, second], crossfadeDuration: 3, mode: .crossfade)
        await harness.engineManager.updateConfiguration(harness.engineManager.configuration.with(enableGapless: false))

        try await harness.controller.play(track: makeDisplayTrack(from: first), queueEntry: first)

        #expect(harness.engine.scheduledTransitions.map(\.overlap) == [3])
        #expect(harness.controller.shouldCrossfadeAtCompletion == false)
    }

    @Test("smart transitions with gapless off arm their overlaps but no gapless boundary")
    @MainActor
    func smartTransitionsWithGaplessOffArmOnlyOverlaps() async throws {
        let first = makeAudioTrack(name: "smart-nogapless-first", duration: 180)
        let second = makeAudioTrack(name: "smart-nogapless-second", duration: 200)
        let profiles = PlaybackControllerLoudnessProfileStub()
        profiles.profiles[first.id] = makeLoudnessProfile(trackID: first.id, loudness: -16, fadeOutSeconds: 3)
        profiles.profiles[second.id] = makeLoudnessProfile(trackID: second.id, loudness: -16, fadeInSeconds: 2)
        let analyzed = makeSmartHarness(tracks: [first, second], crossfadeDuration: 2)
        await analyzed.engineManager.updateConfiguration(analyzed.engineManager.configuration.with(enableGapless: false))
        analyzed.controller.setLoudnessProfileProvider(profiles)
        try await analyzed.controller.play(track: makeDisplayTrack(from: first), queueEntry: first)
        #expect(abs((analyzed.engine.scheduledTransitions.last?.overlap ?? 0) - 5) < 0.001, "the analyzed overlap")

        let unanalyzed = makeSmartHarness(tracks: [first, second], crossfadeDuration: 2)
        await unanalyzed.engineManager.updateConfiguration(unanalyzed.engineManager.configuration.with(enableGapless: false))
        try await unanalyzed.controller.play(track: makeDisplayTrack(from: first), queueEntry: first)
        #expect(unanalyzed.engine.scheduledTransitions.map(\.overlap) == [2], "the crossfade fallback")

        var albumFirst = makeAudioTrack(name: "smart-nogapless-album-3", duration: 180)
        albumFirst.trackNumber = 3
        albumFirst.discNumber = 1
        var albumSecond = makeAudioTrack(name: "smart-nogapless-album-4", duration: 200)
        albumSecond.trackNumber = 4
        albumSecond.discNumber = 1
        let album = makeSmartHarness(tracks: [albumFirst, albumSecond], crossfadeDuration: 2)
        await album.engineManager.updateConfiguration(album.engineManager.configuration.with(enableGapless: false))
        try await album.controller.play(track: makeDisplayTrack(from: albumFirst), queueEntry: albumFirst)
        #expect(album.engine.scheduledTransitions.isEmpty, "no gapless boundary with Gapless off")
    }

    @Test("with gapless off a smart gapless pair starts normally at completion, never through the crossfade")
    @MainActor
    func smartGaplessPairWithGaplessOffStartsNormally() async throws {
        var first = makeAudioTrack(name: "normal-album-3", duration: 180)
        first.trackNumber = 3
        first.discNumber = 1
        var second = makeAudioTrack(name: "normal-album-4", duration: 200)
        second.trackNumber = 4
        second.discNumber = 1
        for engineType in [AudioEngineType.avAudioEngine, .audioKitEngine] {
            let label = Comment(rawValue: engineType.rawValue)
            let harness = makeSmartHarness(tracks: [first, second], crossfadeDuration: 2, engineType: engineType)
            await harness.engineManager.updateConfiguration(harness.engineManager.configuration.with(enableGapless: false))

            try await harness.controller.play(track: makeDisplayTrack(from: first), queueEntry: first)

            #expect(harness.engine.scheduledTransitions.isEmpty, label)
            #expect(harness.controller.shouldCrossfadeAtCompletion == false, label)
            // A refresh keeps that decision instead of churning it.
            await harness.controller.refreshPreparedTransition()
            #expect(harness.engine.invalidateCallCount == 0, label)
            // Turning Gapless back on arms the boundary.
            await harness.engineManager.updateConfiguration(harness.engineManager.configuration.with(enableGapless: true))
            await harness.controller.refreshPreparedTransition()
            #expect(harness.engine.scheduledTransitions.map(\.overlap) == [0], label)
        }
    }

    @Test("an overlap the engine did not arm falls back to the completion crossfade")
    @MainActor
    func declinedOverlapFallsBackToTheCompletionCrossfade() async throws {
        let first = makeAudioTrack(name: "declined-first", duration: 180)
        let second = makeAudioTrack(name: "declined-second", duration: 200)
        let harness = makeSmartHarness(tracks: [first, second], crossfadeDuration: 3, mode: .crossfade)
        harness.engine.declinesArming = true

        try await harness.controller.play(track: makeDisplayTrack(from: first), queueEntry: first)

        #expect(harness.engine.scheduledTransitions.map(\.overlap) == [3], "the arm was asked for")
        #expect(harness.controller.shouldCrossfadeAtCompletion == true, "nothing armed: completion crossfades")
    }

    @Test("a gapless boundary the engine did not arm still starts normally, not through a crossfade")
    @MainActor
    func declinedBoundaryStillStartsNormally() async throws {
        var first = makeAudioTrack(name: "declined-album-3", duration: 180)
        first.trackNumber = 3
        first.discNumber = 1
        var second = makeAudioTrack(name: "declined-album-4", duration: 200)
        second.trackNumber = 4
        second.discNumber = 1
        let harness = makeSmartHarness(tracks: [first, second], crossfadeDuration: 2)
        harness.engine.declinesArming = true

        try await harness.controller.play(track: makeDisplayTrack(from: first), queueEntry: first)

        #expect(harness.engine.scheduledTransitions.map(\.overlap) == [0])
        #expect(harness.controller.shouldCrossfadeAtCompletion == false)
    }

    @Test("the recorded overlap is the one the engine armed, which places the may-be-sounding window")
    @MainActor
    func recordedOverlapIsTheArmedOne() async throws {
        let first = makeAudioTrack(name: "capped-first", duration: 180)
        let second = makeAudioTrack(name: "capped-second", duration: 200)
        let harness = makeSmartHarness(tracks: [first, second], crossfadeDuration: 3, mode: .crossfade)
        harness.engine.durationValue = 180
        // The engine shortens the overlap to 1.5 s.
        harness.engine.armedOverlapCap = 1.5
        try await harness.controller.play(track: makeDisplayTrack(from: first), queueEntry: first)

        // 3.5 s remain: inside the requested window (3 + 1 s margin), outside
        // the armed one (1.5 + 1 s), so the handover is certainly silent.
        harness.engine.currentTimeValue = 176.5
        await harness.engineManager.updateConfiguration(harness.engineManager.configuration.with(crossfadeDuration: 4))
        await harness.controller.refreshPreparedTransitionAfterTransitionChange()

        #expect(harness.engine.scheduledTransitions.count == 2)
    }

    @Test("turning gapless off drops an armed boundary but keeps an armed overlap")
    @MainActor
    func gaplessOffDropsOnlyBoundaries() async throws {
        let first = makeAudioTrack(name: "toggle-first", duration: 180)
        let second = makeAudioTrack(name: "toggle-second", duration: 200)

        let boundary = makeSmartHarness(tracks: [first, second], crossfadeDuration: 0, mode: .off)
        try await boundary.controller.play(track: makeDisplayTrack(from: first), queueEntry: first)
        #expect(boundary.engine.scheduledTransitions.map(\.overlap) == [0])
        await boundary.engineManager.updateConfiguration(boundary.engineManager.configuration.with(enableGapless: false))
        await boundary.controller.refreshPreparedTransition()
        #expect(boundary.engine.invalidateCallCount == 1)
        #expect(boundary.engine.scheduledTransitions.count == 1)
        #expect(boundary.controller.shouldCrossfadeAtCompletion == false)

        let overlap = makeSmartHarness(tracks: [first, second], crossfadeDuration: 3, mode: .crossfade)
        try await overlap.controller.play(track: makeDisplayTrack(from: first), queueEntry: first)
        await overlap.engineManager.updateConfiguration(overlap.engineManager.configuration.with(enableGapless: false))
        await overlap.controller.refreshPreparedTransition()
        #expect(overlap.engine.invalidateCallCount == 0)
        #expect(overlap.controller.shouldCrossfadeAtCompletion == false)
    }

    @Test("a crossfade duration change re-arms the overlap while it is silent and never while it may sound")
    @MainActor
    func crossfadeDurationChangeRearmsTheOverlap() async throws {
        let states: [(name: String, position: TimeInterval, rearms: Bool)] = [
            ("before the window", 100, true),
            ("inside the window", 176, false),
        ]
        for state in states {
            let label = Comment(rawValue: state.name)
            let first = makeAudioTrack(name: "xf-duration-first", duration: 180)
            let second = makeAudioTrack(name: "xf-duration-second", duration: 200)
            let harness = makeSmartHarness(tracks: [first, second], crossfadeDuration: 3, mode: .crossfade)
            harness.engine.durationValue = 180
            try await harness.controller.play(track: makeDisplayTrack(from: first), queueEntry: first)
            #expect(harness.engine.scheduledTransitions.map(\.overlap) == [3], label)

            harness.engine.currentTimeValue = state.position
            await harness.engineManager.updateConfiguration(harness.engineManager.configuration.with(crossfadeDuration: 6))
            await harness.controller.refreshPreparedTransitionAfterTransitionChange()

            #expect(harness.engine.scheduledTransitions.map(\.overlap) == (state.rearms ? [3, 6] : [3]), label)
        }
    }

    @Test("queue entries carry album position and still decode older payloads")
    func queueEntriesRoundTripAlbumPosition() throws {
        var track = makeAudioTrack(name: "codable", duration: 180)
        track.trackNumber = 7
        track.discNumber = 2
        let data = try JSONEncoder().encode(track)
        let decoded = try JSONDecoder().decode(LegacyTrack.self, from: data)
        #expect(decoded.trackNumber == 7)
        #expect(decoded.discNumber == 2)

        var legacy = try #require(try JSONSerialization.jsonObject(with: data) as? [String: Any])
        legacy.removeValue(forKey: "trackNumber")
        legacy.removeValue(forKey: "discNumber")
        let legacyData = try JSONSerialization.data(withJSONObject: legacy)
        let older = try JSONDecoder().decode(LegacyTrack.self, from: legacyData)
        #expect(older.id == track.id)
        #expect(older.trackNumber == nil)
        #expect(older.discNumber == nil)
    }

    @Test("gapless repeat one prepares the current track")
    @MainActor
    func gaplessRepeatOnePreparesCurrentTrack() async throws {
        let first = makeAudioTrack(name: "repeat-one-first", duration: 180)
        let second = makeAudioTrack(name: "repeat-one-second", duration: 200)
        let info = AudioFileInfo(
            url: first.url,
            format: .flac,
            duration: first.duration,
            bitDepth: 24,
            sampleRate: 48_000,
            channels: 2,
            fileSize: 1_024
        )
        let harness = makeHarness(
            sessionManager: PlaybackControllerSessionServiceStub(),
            formatDetectionManager: PlaybackControllerFormatDetectionServiceStub(info: info)
        )
        harness.queueManager.enqueue(tracks: [first, second])
        _ = harness.queueManager.setCurrentTrack(first)
        harness.queueManager.repeatMode = .one

        try await harness.controller.play(
            track: makeDisplayTrack(from: first),
            queueEntry: first
        )

        #expect(harness.engine.preparedURLs == [first.url])
    }

    @Test("gapless repeat all prepares the first track after the queue end")
    @MainActor
    func gaplessRepeatAllPreparesFirstTrackAfterQueueEnd() async throws {
        let first = makeAudioTrack(name: "repeat-all-first", duration: 180)
        let last = makeAudioTrack(name: "repeat-all-last", duration: 200)
        let info = AudioFileInfo(
            url: last.url,
            format: .flac,
            duration: last.duration,
            bitDepth: 24,
            sampleRate: 48_000,
            channels: 2,
            fileSize: 1_024
        )
        let harness = makeHarness(
            sessionManager: PlaybackControllerSessionServiceStub(),
            formatDetectionManager: PlaybackControllerFormatDetectionServiceStub(info: info)
        )
        harness.queueManager.enqueue(tracks: [first, last])
        _ = harness.queueManager.setCurrentTrack(last)
        harness.queueManager.repeatMode = .all

        try await harness.controller.play(
            track: makeDisplayTrack(from: last),
            queueEntry: last
        )

        #expect(harness.engine.preparedURLs == [first.url])
    }

    @Test("play sets preferred sample rate before activating audio session")
    @MainActor
    func playSetsPreferredSampleRateBeforeActivatingSession() async throws {
        let track = makeDisplayTrack(name: "sample-rate")
        let sessionManager = PlaybackControllerSessionServiceStub()
        let detectedInfo = AudioFileInfo(
            url: track.url,
            format: .alac,
            duration: 183,
            bitDepth: 24,
            sampleRate: 96_000,
            channels: 2,
            fileSize: 1_024
        )
        let formatDetectionManager = PlaybackControllerFormatDetectionServiceStub(info: detectedInfo)

        let harness = makeHarness(
            sessionManager: sessionManager,
            formatDetectionManager: formatDetectionManager
        )

        try await harness.controller.play(track: track)

        let detectedURLs = await formatDetectionManager.detectedURLs
        #expect(detectedURLs == [track.url])
        #expect(sessionManager.preferredSampleRates == [96_000])
        #expect(
            Array(sessionManager.eventLog.prefix(5)) == [
                "setPreferredSampleRate",
                "setPreferredIOBufferDuration",
                "setPreferredOutputChannels",
                "activateAudioSession",
                "outputSnapshot",
            ]
        )
    }

    @Test("Route renegotiation reuses the active output request")
    @MainActor
    func renegotiateOutputUsesActiveSourceRate() async throws {
        let track = makeDisplayTrack(name: "route-renegotiation")
        let sessionManager = PlaybackControllerSessionServiceStub()
        let detectedInfo = AudioFileInfo(
            url: track.url,
            format: .alac,
            duration: 183,
            bitDepth: 24,
            sampleRate: 96_000,
            channels: 2,
            fileSize: 1_024
        )
        let harness = makeHarness(
            sessionManager: sessionManager,
            formatDetectionManager: PlaybackControllerFormatDetectionServiceStub(info: detectedInfo)
        )

        try await harness.controller.play(track: track)
        await harness.controller.renegotiateOutput()

        #expect(sessionManager.preferredSampleRates == [96_000, 96_000])
        #expect(harness.controller.lastOutputNegotiation?.outcome == .matched)
        #expect(harness.controller.lastOutputNegotiation?.sessionSampleRate == 96_000)
    }

    @Test("every performance mode verifies the output and keeps the result")
    @MainActor
    func everyPerformanceModeVerifiesOutput() async throws {
        for mode in PerformanceMode.allCases {
            let track = makeAudioTrack(name: "verify-\(mode.rawValue)", duration: 180)
            let info = AudioFileInfo(
                url: track.url,
                format: .flac,
                duration: track.duration,
                bitDepth: 24,
                sampleRate: 48_000,
                channels: 2,
                fileSize: 1_024
            )
            let negotiator = PlaybackControllerNegotiatorSpy()
            let harness = makeHarness(
                configuration: AudioEngineConfiguration.default.with(performanceMode: mode),
                sessionManager: PlaybackControllerSessionServiceStub(),
                formatDetectionManager: PlaybackControllerFormatDetectionServiceStub(info: info),
                negotiator: negotiator
            )
            harness.queueManager.enqueue(tracks: [track])
            _ = harness.queueManager.setCurrentTrack(track)

            try await harness.controller.play(track: makeDisplayTrack(from: track), queueEntry: track)

            #expect(negotiator.preparedRequests.map(\.sampleRate) == [48_000], "\(mode)")
            #expect(negotiator.preparedRequests.first?.performanceMode == mode, "\(mode)")
            #expect(negotiator.verifyCalls.map(\.allowSettling) == [true], "\(mode)")
            #expect(harness.controller.lastOutputNegotiation == negotiator.result, "\(mode)")
        }
    }

    @Test("an adopted gapless transition re-prepares without a settle window and still verifies")
    @MainActor
    func adoptedTransitionVerifiesWithoutSettling() async throws {
        let first = makeAudioTrack(name: "adopt-first", duration: 180)
        let second = makeAudioTrack(name: "adopt-second", duration: 200)
        let info = AudioFileInfo(
            url: first.url,
            format: .flac,
            duration: first.duration,
            bitDepth: 24,
            sampleRate: 48_000,
            channels: 2,
            fileSize: 1_024
        )
        let negotiator = PlaybackControllerNegotiatorSpy()
        let harness = makeHarness(
            sessionManager: PlaybackControllerSessionServiceStub(),
            formatDetectionManager: PlaybackControllerFormatDetectionServiceStub(info: info),
            negotiator: negotiator
        )
        harness.queueManager.enqueue(tracks: [first, second])
        _ = harness.queueManager.setCurrentTrack(first)
        try await harness.controller.play(track: makeDisplayTrack(from: first), queueEntry: first)
        #expect(negotiator.verifyCalls.map(\.allowSettling) == [true])

        harness.engine.preparedTransitionToConsume = .renderBoundary
        _ = harness.queueManager.setCurrentTrack(second)
        try await harness.controller.play(track: makeDisplayTrack(from: second), queueEntry: second)

        #expect(negotiator.preparedRequests.count == 2)
        #expect(negotiator.verifyCalls.map(\.allowSettling) == [true, false])
        #expect(harness.engine.loadedURLs == [first.url])
    }

    @Test("a route change re-prepares and re-verifies the active request")
    @MainActor
    func routeChangeRenegotiatesActiveRequest() async throws {
        let track = makeAudioTrack(name: "route-request", duration: 180)
        let info = AudioFileInfo(
            url: track.url,
            format: .flac,
            duration: track.duration,
            bitDepth: 24,
            sampleRate: 96_000,
            channels: 2,
            fileSize: 1_024
        )
        let negotiator = PlaybackControllerNegotiatorSpy()
        let harness = makeHarness(
            sessionManager: PlaybackControllerSessionServiceStub(),
            formatDetectionManager: PlaybackControllerFormatDetectionServiceStub(info: info),
            negotiator: negotiator
        )
        await harness.controller.renegotiateOutput()
        #expect(negotiator.preparedRequests.isEmpty, "nothing owns transport yet")

        harness.queueManager.enqueue(tracks: [track])
        _ = harness.queueManager.setCurrentTrack(track)
        try await harness.controller.play(track: makeDisplayTrack(from: track), queueEntry: track)
        await harness.controller.renegotiateOutput()

        #expect(negotiator.preparedRequests.count == 2)
        #expect(negotiator.preparedRequests.last == negotiator.preparedRequests.first)
        #expect(negotiator.verifyCalls.count == 2)

        await harness.controller.stop()
        await harness.controller.renegotiateOutput()
        #expect(negotiator.preparedRequests.count == 2, "a stop clears the active request")

        await harness.controller.releaseOutputNegotiation()
        #expect(negotiator.releaseCount == 1)
    }

    @Test("a fixed sample-rate policy holds the session rate on start and renegotiation")
    @MainActor
    func fixedPolicyHoldsSessionRateOnStartAndRenegotiation() async throws {
        let track = makeAudioTrack(name: "fixed-rate-start", duration: 180)
        let info = AudioFileInfo(
            url: track.url,
            format: .flac,
            duration: track.duration,
            bitDepth: 24,
            sampleRate: 96_000,
            channels: 2,
            fileSize: 1_024
        )
        let sessionManager = PlaybackControllerSessionServiceStub()
        let harness = makeHarness(
            configuration: AudioEngineConfiguration.default
                .with(outputSampleRatePolicy: .fixed)
                .with(fixedOutputSampleRate: 48_000),
            sessionManager: sessionManager,
            formatDetectionManager: PlaybackControllerFormatDetectionServiceStub(info: info)
        )
        harness.queueManager.enqueue(tracks: [track])
        _ = harness.queueManager.setCurrentTrack(track)

        try await harness.controller.play(track: makeDisplayTrack(from: track), queueEntry: track)

        #expect(sessionManager.preferredSampleRates == [48_000])
        #expect(harness.controller.lastOutputNegotiation?.sessionSampleRate == 48_000)
        #expect(
            harness.controller.lastOutputNegotiation?.outcome == .resampled(sessionRate: 48_000),
            "a 96 kHz source on a 48 kHz session is still graded as resampled"
        )

        await harness.controller.renegotiateOutput()

        #expect(sessionManager.preferredSampleRates == [48_000, 48_000])
        #expect(harness.controller.lastOutputNegotiation?.outcome == .resampled(sessionRate: 48_000))
    }

    @Test("renegotiation follows a sample-rate policy changed while a track plays")
    @MainActor
    func renegotiationFollowsTheCurrentPolicy() async throws {
        let track = makeAudioTrack(name: "policy-change", duration: 180)
        let info = AudioFileInfo(
            url: track.url,
            format: .flac,
            duration: track.duration,
            bitDepth: 24,
            sampleRate: 96_000,
            channels: 2,
            fileSize: 1_024
        )
        let negotiator = PlaybackControllerNegotiatorSpy()
        let harness = makeHarness(
            sessionManager: PlaybackControllerSessionServiceStub(),
            formatDetectionManager: PlaybackControllerFormatDetectionServiceStub(info: info),
            negotiator: negotiator
        )
        harness.queueManager.enqueue(tracks: [track])
        _ = harness.queueManager.setCurrentTrack(track)

        try await harness.controller.play(track: makeDisplayTrack(from: track), queueEntry: track)
        #expect(negotiator.preparedRequests.map(\.requestedSampleRate) == [96_000], "Match Source is the default")
        #expect(negotiator.preparedRequests.first?.fixedSampleRate == nil)

        let fixed = harness.engineManager.configuration
            .with(outputSampleRatePolicy: .fixed)
            .with(fixedOutputSampleRate: 44_100)
        await harness.engineManager.updateConfiguration(fixed)
        #expect(negotiator.preparedRequests.count == 1, "a policy change does not renegotiate the rendering track")

        await harness.controller.renegotiateOutput()
        let held = try #require(negotiator.preparedRequests.last)
        #expect(held.requestedSampleRate == 44_100)
        #expect(held.sampleRate == 96_000, "the source rate stays the grading reference")
        #expect(negotiator.verifyCalls.last?.request == held)

        await harness.engineManager.updateConfiguration(fixed.with(outputSampleRatePolicy: .matchSource))
        await harness.controller.renegotiateOutput()
        #expect(negotiator.preparedRequests.map(\.requestedSampleRate) == [96_000, 44_100, 96_000])
        #expect(negotiator.verifyCalls.map(\.request.requestedSampleRate) == [96_000, 44_100, 96_000])
    }

    @Test("media-services recovery requests the fixed rate")
    @MainActor
    func mediaServicesRecoveryRequestsTheFixedRate() async throws {
        let negotiator = PlaybackControllerNegotiatorSpy()
        let harness = makeHarness(
            configuration: AudioEngineConfiguration.default
                .with(outputSampleRatePolicy: .fixed)
                .with(fixedOutputSampleRate: 44_100),
            sessionManager: PlaybackControllerSessionServiceStub(),
            replacementEngine: PlaybackControllerEngineStub(),
            negotiator: negotiator
        )
        let track = makeDisplayTrack(name: "fixed-rate-recovery")
        let queueEntry = track.toAudioTrack()
        harness.queueManager.enqueue(tracks: [queueEntry])
        _ = harness.queueManager.setCurrentTrack(queueEntry)
        let info = AudioFileInfo(
            url: track.url,
            format: .flac,
            duration: 120,
            bitDepth: 24,
            sampleRate: 48_000,
            channels: 2,
            fileSize: 1_024
        )

        try await harness.controller.recoverAfterMediaServicesReset(
            track: track,
            queueEntry: queueEntry,
            info: info,
            preservedPosition: 0
        )

        #expect(negotiator.preparedRequests.map(\.requestedSampleRate) == [44_100])
        #expect(negotiator.preparedRequests.map(\.sampleRate) == [48_000])
        #expect(negotiator.verifyCalls.map(\.request.requestedSampleRate) == [44_100])
    }

    @Test("restored playback detects format from the resolved queue URL")
    @MainActor
    func restoredPlaybackUsesResolvedQueueURL() async throws {
        let displayTrack = makeDisplayTrack(name: "stale-display-url")
        let resolvedURL = URL(fileURLWithPath: NSTemporaryDirectory())
            .appendingPathComponent("resolved-queue-url")
            .appendingPathExtension("flac")
        let queueEntry = LegacyTrack(
            id: displayTrack.id,
            title: displayTrack.title,
            artist: displayTrack.artist,
            album: displayTrack.album,
            url: resolvedURL,
            duration: displayTrack.duration,
            audioFormat: displayTrack.audioFormat
        )
        let detectedInfo = AudioFileInfo(
            url: resolvedURL,
            format: .flac,
            duration: displayTrack.duration,
            bitDepth: 24,
            sampleRate: 96_000,
            channels: 2,
            fileSize: 1_024
        )
        let formatDetectionManager = PlaybackControllerFormatDetectionServiceStub(info: detectedInfo)
        let harness = makeHarness(formatDetectionManager: formatDetectionManager)

        try await harness.controller.play(track: displayTrack, queueEntry: queueEntry)

        let detectedURLs = await formatDetectionManager.detectedURLs
        #expect(detectedURLs == [resolvedURL])
        #expect(harness.engine.loadedURLs == [resolvedURL])
    }

    @Test("Initial restored position uses detected media duration")
    @MainActor
    func initialPositionUsesDetectedDuration() async throws {
        let track = makeDisplayTrack(name: "restored-zero-model-duration")
        track.duration = 0
        let detectedInfo = AudioFileInfo(
            url: track.url,
            format: .flac,
            duration: 120,
            bitDepth: 24,
            sampleRate: 48_000,
            channels: 2,
            fileSize: 1_024
        )
        let harness = makeHarness(
            formatDetectionManager: PlaybackControllerFormatDetectionServiceStub(info: detectedInfo)
        )

        let appliedPosition = try await harness.controller.play(
            track: track,
            queueEntry: nil,
            initialPosition: 42
        )

        #expect(appliedPosition == 42)
        #expect(harness.engine.seekPositions == [42])
        #expect(harness.stateManager.currentState == .playing(currentTime: 42, duration: 120))
    }

    @Test("Invalid initial positions start at zero", arguments: [
        -1.0,
        0.0,
        120.0,
        121.0,
        Double.infinity,
        Double.nan,
    ])
    @MainActor
    func invalidInitialPositionsStartAtZero(_ initialPosition: TimeInterval) async throws {
        let track = makeDisplayTrack(name: "invalid-restored-position")
        let detectedInfo = AudioFileInfo(
            url: track.url,
            format: .flac,
            duration: 120,
            bitDepth: 24,
            sampleRate: 48_000,
            channels: 2,
            fileSize: 1_024
        )
        let harness = makeHarness(
            formatDetectionManager: PlaybackControllerFormatDetectionServiceStub(info: detectedInfo)
        )

        let appliedPosition = try await harness.controller.play(
            track: track,
            queueEntry: nil,
            initialPosition: initialPosition
        )

        #expect(appliedPosition == nil)
        #expect(harness.engine.seekPositions.isEmpty)
        #expect(harness.stateManager.currentState == .playing(currentTime: 0, duration: 120))
    }

    @Test("Media-services reset restores track and position in paused state")
    @MainActor
    func mediaServicesResetRestoresPausedPlaybackAndNowPlaying() async throws {
        let replacementEngine = PlaybackControllerEngineStub()
        let sessionManager = PlaybackControllerSessionServiceStub()
        let harness = makeHarness(
            sessionManager: sessionManager,
            replacementEngine: replacementEngine
        )
        let track = makeDisplayTrack(name: "reset-recovery")
        let queueEntry = track.toAudioTrack()
        harness.queueManager.enqueue(tracks: [queueEntry])
        _ = harness.queueManager.setCurrentTrack(queueEntry)
        harness.uiState.setCurrentTrack(track)
        harness.uiState.revealMiniPlayerAfterPlaybackStarted()
        harness.stateManager.forceUpdateState(
            .playing(currentTime: 37, duration: 120)
        )
        let info = AudioFileInfo(
            url: track.url,
            format: .flac,
            duration: 120,
            bitDepth: 24,
            sampleRate: 48_000,
            channels: 2,
            fileSize: 1_024
        )

        try await harness.controller.recoverAfterMediaServicesReset(
            track: track,
            queueEntry: queueEntry,
            info: info,
            preservedPosition: 37
        )

        #expect(replacementEngine.loadedURLs == [track.url])
        #expect(replacementEngine.seekPositions == [37])
        #expect(replacementEngine.pauseCallCount == 1)
        #expect(replacementEngine.isPlayingValue == false)
        #expect(harness.stateManager.currentState == .paused(currentTime: 37, duration: 120))
        #expect(harness.uiState.currentTrack?.id == track.id)
        #expect(harness.uiState.showMiniPlayer)

        let nowPlaying = try #require(sessionManager.nowPlayingInfos.last)
        #expect(nowPlaying[MPNowPlayingInfoPropertyElapsedPlaybackTime] as? TimeInterval == 37)
        #expect(nowPlaying[MPNowPlayingInfoPropertyPlaybackRate] as? Float == 0)
        #expect(nowPlaying[MPMediaItemPropertyPlaybackDuration] as? TimeInterval == 120)
    }

    @Test("Now Playing artwork falls back to embedded track data without a provider")
    @MainActor
    func nowPlayingArtworkFallsBackToTrackData() async throws {
        let sessionManager = PlaybackControllerSessionServiceStub()
        let harness = makeHarness(sessionManager: sessionManager)
        let track = makeDisplayTrack(name: "embedded-artwork")
        track.artwork = try #require(UIImage(systemName: "music.note")?.pngData())
        harness.uiState.setCurrentTrack(track)

        await harness.controller.refreshNowPlayingMetadata()

        let info = try #require(sessionManager.nowPlayingInfos.last)
        #expect(info[MPMediaItemPropertyArtwork] is MPMediaItemArtwork)
    }

    @Test("Now Playing artwork prefers the injected ID provider")
    @MainActor
    func nowPlayingArtworkUsesInjectedProvider() async throws {
        let sessionManager = PlaybackControllerSessionServiceStub()
        let providerArtwork = try #require(UIImage(systemName: "music.note.list")?.pngData())
        let harness = makeHarness(
            sessionManager: sessionManager,
            artworkDataProvider: { _ in providerArtwork }
        )
        let track = makeDisplayTrack(name: "provider-artwork")
        harness.uiState.setCurrentTrack(track)

        await harness.controller.refreshNowPlayingMetadata()

        let info = try #require(sessionManager.nowPlayingInfos.last)
        #expect(info[MPMediaItemPropertyArtwork] is MPMediaItemArtwork)
    }

    @Test("Now Playing artwork request handler is safe off the main actor")
    @MainActor
    func nowPlayingArtworkHandlerRunsOffMainActor() async throws {
        let image = try #require(UIImage(systemName: "music.note"))
        let rendered = await renderNowPlayingArtworkOffMainActor(image: image)
        #expect(rendered != nil)
    }

    /// MediaPlayer invokes the artwork request handler on its own serial queue
    /// (MPNowPlayingInfoCenter/accessQueue), never on the main actor. Build the
    /// production artwork in a non-isolated context and invoke the handler the
    /// same way; a main-actor-isolated handler traps here under Swift 6.
    private nonisolated func renderNowPlayingArtworkOffMainActor(image: UIImage) async -> UIImage? {
        let artwork = PlaybackController.makeNowPlayingArtwork(image: image)
        return await Task.detached(priority: .userInitiated) {
            artwork.image(at: CGSize(width: 64, height: 64))
        }.value
    }

    @Test("Stale artwork metadata cannot publish after a newer track request")
    @MainActor
    func staleNowPlayingMetadataIsDroppedAfterTrackChange() async throws {
        // PNG data carries no scale, so render at scale 1 to keep the decoded
        // pixel size (and the asserted artwork bounds) display-independent.
        let rendererFormat = UIGraphicsImageRendererFormat()
        rendererFormat.scale = 1
        let artworkAImage = UIGraphicsImageRenderer(
            size: CGSize(width: 16, height: 16),
            format: rendererFormat
        ).image { context in
            UIColor.systemRed.setFill()
            context.fill(CGRect(x: 0, y: 0, width: 16, height: 16))
        }
        let artworkA = try #require(artworkAImage.pngData())
        let artworkBImage = UIGraphicsImageRenderer(
            size: CGSize(width: 32, height: 32),
            format: rendererFormat
        ).image { context in
            UIColor.systemBlue.setFill()
            context.fill(CGRect(x: 0, y: 0, width: 32, height: 32))
        }
        let artworkB = try #require(artworkBImage.pngData())

        let trackA = makeDisplayTrack(name: "slow-artwork-A")
        let trackB = makeDisplayTrack(name: "slow-artwork-B")
        let provider = ControlledArtworkProvider(
            firstTrackID: trackA.id,
            firstArtwork: artworkA,
            secondArtwork: artworkB
        )
        let sessionManager = PlaybackControllerSessionServiceStub()
        let harness = makeHarness(
            sessionManager: sessionManager,
            artworkDataProvider: { trackID in
                await provider.artwork(for: trackID)
            }
        )
        let controller = harness.controller

        harness.uiState.setCurrentTrack(trackA)
        let firstTask = Task { @MainActor in
            await controller.refreshNowPlayingMetadata()
        }
        await provider.waitForFirstRequest()

        harness.uiState.setCurrentTrack(trackB)
        let secondTask = Task { @MainActor in
            await controller.refreshNowPlayingMetadata()
        }
        await secondTask.value
        await provider.releaseFirstRequest()
        await firstTask.value

        let nowPlaying = try #require(sessionManager.nowPlayingInfos.last)
        #expect(sessionManager.nowPlayingInfos.count == 1)
        #expect(nowPlaying[MPMediaItemPropertyTitle] as? String == trackB.title)
        let artwork = try #require(nowPlaying[MPMediaItemPropertyArtwork] as? MPMediaItemArtwork)
        #expect(artwork.bounds.size.width == 32)
        #expect(artwork.bounds.size.height == 32)
    }

    @Test("Downloaded artwork refresh preserves paused playback and replaces the cached cover")
    @MainActor
    func artworkRefreshPreservesPausedPlayback() async throws {
        let format = UIGraphicsImageRendererFormat()
        format.scale = 1
        let first = try #require(UIGraphicsImageRenderer(size: CGSize(width: 16, height: 16), format: format).image { _ in }.pngData())
        let second = try #require(UIGraphicsImageRenderer(size: CGSize(width: 32, height: 32), format: format).image { _ in }.pngData())
        var currentArtwork = first
        let sessionManager = PlaybackControllerSessionServiceStub()
        let harness = makeHarness(sessionManager: sessionManager, artworkDataProvider: { _ in currentArtwork })
        let track = makeDisplayTrack(name: "enriched-paused-track")
        harness.uiState.setCurrentTrack(track)
        harness.stateManager.forceUpdateState(.paused(currentTime: 42, duration: 120))
        harness.engine.currentTimeValue = 42
        harness.engine.durationValue = 120
        await harness.controller.refreshNowPlayingMetadata()
        currentArtwork = second
        await harness.controller.refreshNowPlayingMetadata(refreshArtwork: true)

        let info = try #require(sessionManager.nowPlayingInfos.last)
        let artwork = try #require(info[MPMediaItemPropertyArtwork] as? MPMediaItemArtwork)
        #expect(artwork.bounds.size.width == 32)
        #expect(info[MPNowPlayingInfoPropertyPlaybackRate] as? Float == 0)
        #expect(info[MPNowPlayingInfoPropertyElapsedPlaybackTime] as? TimeInterval == 42)
        #expect(harness.stateManager.currentState == .paused(currentTime: 42, duration: 120))
        #expect(harness.engine.loadedURLs.isEmpty)
        #expect(harness.engine.seekPositions.isEmpty)
    }

    // MARK: - Helpers

    @MainActor
    private func makeHarness(
        configuration: AudioEngineConfiguration = .default,
        sessionManager: (any AudioSessionService)? = nil,
        formatDetectionManager: (any FormatDetectionService)? = nil,
        replacementEngine: AudioEngineService? = nil,
        artworkDataProvider: PlaybackArtworkDataProvider? = nil,
        validator: (any BitPerfectValidatorService)? = nil,
        negotiator: (any OutputNegotiating)? = nil,
        engineType: AudioEngineType = .avAudioEngine
    ) -> PlaybackControllerHarness {
        let stateManager = PlaybackStateManager(enableTransitionValidation: false)
        let queueManager = AudioQueueManager()
        let uiState = AudioUIState()
        let engine = PlaybackControllerEngineStub()
        let factory = PlaybackControllerEngineFactoryStub(
            engine: replacementEngine ?? engine,
            engineType: engineType
        )
        let monitor = PlaybackControllerMonitorStub()
        let manager = AudioEngineManager(
            configuration: configuration,
            engineFactory: factory,
            monitor: monitor
        )
        manager.overrideCurrentEngine(engine, type: engineType, format: .flac)

        let resolvedSessionManager = sessionManager ?? AudioSessionManager()
        let controller = PlaybackController(
            sessionManager: resolvedSessionManager,
            formatDetectionManager: formatDetectionManager ?? AudioFormatDetectionManager(),
            validator: validator ?? BitPerfectValidator(),
            stateManager: stateManager,
            queueManager: queueManager,
            engineManager: manager,
            progressTimer: ProgressTimerManager(),
            uiState: uiState,
            diagnosticsHandler: { _, _ in },
            artworkDataProvider: artworkDataProvider,
            negotiator: negotiator
        )

        return PlaybackControllerHarness(
            controller: controller,
            stateManager: stateManager,
            queueManager: queueManager,
            uiState: uiState,
            engine: engine,
            engineManager: manager
        )
    }

    @MainActor
    private func makeDisplayTrack(name: String) -> Track {
        let url = URL(fileURLWithPath: NSTemporaryDirectory())
            .appendingPathComponent(name)
            .appendingPathExtension("flac")
        return Track(
            url: url,
            title: name,
            artist: "Artist",
            album: "Album",
            audioFormat: "FLAC",
            duration: 120
        )
    }

    @MainActor
    private func makeDisplayTrack(from audioTrack: AudioTrack) -> Track {
        let track = Track(
            url: audioTrack.url,
            title: audioTrack.title,
            artist: audioTrack.artist,
            album: audioTrack.album,
            audioFormat: audioTrack.audioFormat,
            duration: audioTrack.duration
        )
        track.replayGainTrack = audioTrack.replayGainTrack
        track.replayGainAlbum = audioTrack.replayGainAlbum
        return track
    }

    private func makeLoudnessProfile(
        trackID: UUID,
        loudness: Float,
        fadeOutSeconds: Float = 0,
        fadeInSeconds: Float = 0,
        truePeakDBTP: Float? = nil
    ) -> TrackLoudnessProfile {
        TrackLoudnessProfile(
            trackID: trackID,
            integratedLoudnessLUFS: loudness,
            truePeakDBTP: truePeakDBTP,
            startRamp: [
                LoudnessRampPoint(seconds: 0, loudnessLUFS: -105),
                LoudnessRampPoint(seconds: fadeInSeconds, loudnessLUFS: -16),
                LoudnessRampPoint(seconds: fadeInSeconds + 0.5, loudnessLUFS: -12),
            ],
            endRamp: [
                LoudnessRampPoint(seconds: 0, loudnessLUFS: -105),
                LoudnessRampPoint(seconds: fadeOutSeconds, loudnessLUFS: -16),
                LoudnessRampPoint(seconds: fadeOutSeconds + 0.5, loudnessLUFS: -12),
            ],
            analyzedAt: Date(),
            sourceFileSize: 1_024,
            sourceDateModified: Date()
        )
    }

    /// A playing harness with two queued tracks under the given transition
    /// settings; format detection answers for any URL.
    @MainActor
    private func makeSmartHarness(
        tracks: [AudioTrack],
        crossfadeDuration: TimeInterval,
        mode: TransitionMode = .smart,
        replayGainMode: ReplayGainMode = .off,
        positiveGainEnabled: Bool = false,
        engineType: AudioEngineType = .avAudioEngine
    ) -> PlaybackControllerHarness {
        let info = AudioFileInfo(
            url: tracks[0].url, format: .flac, duration: tracks[0].duration,
            bitDepth: 24, sampleRate: 48_000, channels: 2, fileSize: 1_024
        )
        let harness = makeHarness(
            configuration: AudioEngineConfiguration.default
                .with(transitionMode: mode)
                .with(crossfadeDuration: crossfadeDuration)
                .with(replayGainMode: replayGainMode)
                .with(positiveGainEnabled: positiveGainEnabled),
            sessionManager: PlaybackControllerSessionServiceStub(),
            formatDetectionManager: PlaybackControllerFormatDetectionServiceStub(info: info),
            engineType: engineType
        )
        harness.queueManager.enqueue(tracks: tracks)
        _ = harness.queueManager.setCurrentTrack(tracks[0])
        return harness
    }

    private func makeAudioTrack(name: String, duration: TimeInterval) -> AudioTrack {
        LegacyTrack(
            title: name,
            artist: "Artist",
            album: "Album",
            url: URL(fileURLWithPath: NSTemporaryDirectory())
                .appendingPathComponent(name)
                .appendingPathExtension("flac"),
            duration: duration,
            format: .flac
        )
    }
}

private actor ControlledArtworkProvider {
    private let firstTrackID: UUID
    private let firstArtwork: Data
    private let secondArtwork: Data
    private var firstRequestContinuation: CheckedContinuation<Void, Never>?
    private var firstArtworkContinuation: CheckedContinuation<Data?, Never>?
    private var hasReceivedFirstRequest = false

    init(firstTrackID: UUID, firstArtwork: Data, secondArtwork: Data) {
        self.firstTrackID = firstTrackID
        self.firstArtwork = firstArtwork
        self.secondArtwork = secondArtwork
    }

    func artwork(for trackID: UUID) async -> Data? {
        guard trackID == firstTrackID else { return secondArtwork }

        hasReceivedFirstRequest = true
        firstRequestContinuation?.resume()
        firstRequestContinuation = nil
        return await withCheckedContinuation { continuation in
            firstArtworkContinuation = continuation
        }
    }

    func waitForFirstRequest() async {
        guard !hasReceivedFirstRequest else { return }
        await withCheckedContinuation { continuation in
            firstRequestContinuation = continuation
        }
    }

    func releaseFirstRequest() {
        firstArtworkContinuation?.resume(returning: firstArtwork)
        firstArtworkContinuation = nil
    }
}

@MainActor
private final class PlaybackControllerSessionServiceStub: AudioSessionService {
    private(set) var preferredSampleRates: [Double] = []
    private(set) var eventLog: [String] = []
    private(set) var nowPlayingInfos: [[String: Any]] = []
    private var sessionActive = false

    func configureAudioSession() async throws {}

    func activateAudioSession() async throws {
        sessionActive = true
        eventLog.append("activateAudioSession")
    }

    func setPreferredSampleRate(_ sampleRate: Double) async {
        preferredSampleRates.append(sampleRate)
        eventLog.append("setPreferredSampleRate")
    }

    func setPreferredIOBufferDuration(_: TimeInterval) async {
        eventLog.append("setPreferredIOBufferDuration")
    }

    func setPreferredOutputChannels(_: Int) async {
        eventLog.append("setPreferredOutputChannels")
    }

    var currentIOBufferDuration: TimeInterval { get async { 0.0116 } }

    /// Reports the last preferred rate as settled, so negotiation matches
    /// without settle windows and the tests stay about the controller.
    func outputSnapshot() async -> AudioSessionOutputSnapshot {
        eventLog.append("outputSnapshot")
        return AudioSessionOutputSnapshot(
            isActive: sessionActive,
            sampleRate: preferredSampleRates.last ?? 48_000,
            channels: 2,
            ioBufferDuration: 0.0116,
            outputLatency: 0.01,
            otherAudioPlaying: false,
            secondaryAudioShouldBeSilenced: false,
            routePortType: "USBAudio"
        )
    }

    func deactivateAudioSession() async throws {
        sessionActive = false
        eventLog.append("deactivateAudioSession")
    }

    var isSessionActive: Bool { get async { sessionActive } }
    var currentRoute: String { get async { "Stub Route" } }
    var isBackgroundAudioEnabled: Bool { get async { true } }

    func handleInterruption(_: AudioInterruptionType) async {}
    func handleRouteChange(_: AudioRouteChange) async {}

    func updateNowPlayingInfo(_ info: [String: Any]) async {
        nowPlayingInfos.append(info)
        eventLog.append("updateNowPlayingInfo")
    }

    func clearNowPlayingInfo() async {
        eventLog.append("clearNowPlayingInfo")
    }

    func enableRemoteCommands() async {}
    func disableRemoteCommands() async {}

    func getAvailableOutputs() async -> [AudioDevice] { [] }
    func setPreferredOutput(_: AudioDevice) async throws {}
}

/// Answers no analysis; the lookup for `suspendedTrackID` waits until
/// `release()`, so a test can act while a start or an arming is mid-flight.
@MainActor
private final class PlaybackControllerSuspendingLoudnessProvider: LoudnessProfileProviding {
    var suspendedTrackID: UUID?
    private var continuation: CheckedContinuation<Void, Never>?
    private var waiters: [CheckedContinuation<Void, Never>] = []

    func loudnessProfile(forTrack id: UUID) async -> TrackLoudnessProfile? {
        guard id == suspendedTrackID else { return nil }
        suspendedTrackID = nil
        await withCheckedContinuation { continuation in
            self.continuation = continuation
            let waiting = waiters
            waiters.removeAll()
            waiting.forEach { $0.resume() }
        }
        return nil
    }

    func waitUntilSuspended() async {
        guard continuation == nil else { return }
        await withCheckedContinuation { waiters.append($0) }
    }

    func release() {
        let suspended = continuation
        continuation = nil
        suspended?.resume()
    }
}

@MainActor
private final class PlaybackControllerLoudnessProfileStub: LoudnessProfileProviding {
    var profiles: [UUID: TrackLoudnessProfile] = [:]

    func loudnessProfile(forTrack id: UUID) async -> TrackLoudnessProfile? {
        profiles[id]
    }
}

/// Records what the controller asks of output negotiation and answers with a
/// fixed matched result, so the ordering contract is observable without
/// settle windows.
@MainActor
private final class PlaybackControllerNegotiatorSpy: OutputNegotiating {
    struct VerifyCall: Equatable {
        let request: OutputRequest
        let allowSettling: Bool
    }

    private(set) var preparedRequests: [OutputRequest] = []
    private(set) var verifyCalls: [VerifyCall] = []
    private(set) var releaseCount = 0
    let result = OutputNegotiationResult(
        outcome: .matched,
        sessionSampleRate: 48_000,
        sessionChannels: 2,
        ioBufferDuration: 0.0107,
        otherAudioPlaying: false,
        attempts: 0,
        settledAfter: 0,
        failureReasons: []
    )

    func prepare(_ request: OutputRequest) async {
        preparedRequests.append(request)
    }

    func verify(_ request: OutputRequest, allowSettling: Bool) async -> OutputNegotiationResult {
        verifyCalls.append(VerifyCall(request: request, allowSettling: allowSettling))
        return result
    }

    func release() async {
        releaseCount += 1
    }
}

/// Records the eligibility context handed to validation and forwards every
/// call to the real validator, so the controller exercises the real contract.
@MainActor
private final class PlaybackControllerValidatorSpy: BitPerfectValidatorService {
    private let wrapped = BitPerfectValidator()
    private(set) var validatedContexts: [BitPerfectEligibilityContext] = []

    func validateBitPerfectPlayback(
        sourceFormat: AudioFileInfo,
        outputDevice: AudioDevice?,
        context: BitPerfectEligibilityContext
    ) async -> BitPerfectValidationResult {
        validatedContexts.append(context)
        return await wrapped.validateBitPerfectPlayback(
            sourceFormat: sourceFormat,
            outputDevice: outputDevice,
            context: context
        )
    }

    func getAvailableDevicesWithCapabilities() async -> [DeviceWithCapabilities] {
        await wrapped.getAvailableDevicesWithCapabilities()
    }

    func getDACCompatibility(for deviceIdentifier: String) async -> DACCompatibilityInfo? {
        await wrapped.getDACCompatibility(for: deviceIdentifier)
    }
}

/// Answers each URL with its own format; unknown URLs fail as missing.
private actor PlaybackControllerFormatTableStub: FormatDetectionService {
    let infos: [URL: AudioFileInfo]

    init(infos: [URL: AudioFileInfo]) {
        self.infos = infos
    }

    func detectFormat(at url: URL) async throws -> AudioFileInfo {
        guard let info = infos[url] else { throw DetectionError.fileNotFound(url) }
        return info
    }

    func validateFile(at url: URL) async -> Bool {
        infos[url] != nil
    }

    func isFormatSupported(_: AudioFormat) -> Bool {
        true
    }

    func getFormatCapabilities(_: AudioFormat) -> FormatCapabilities? {
        nil
    }
}

private actor PlaybackControllerFormatDetectionServiceStub: FormatDetectionService {
    let info: AudioFileInfo
    private(set) var detectedURLs: [URL] = []

    init(info: AudioFileInfo) {
        self.info = info
    }

    func detectFormat(at url: URL) async throws -> AudioFileInfo {
        detectedURLs.append(url)
        return info
    }

    func validateFile(at _: URL) async -> Bool {
        true
    }

    func isFormatSupported(_: AudioFormat) -> Bool {
        true
    }

    func getFormatCapabilities(_: AudioFormat) -> FormatCapabilities? {
        FormatCapabilities(
            maxSampleRate: 192_000,
            maxBitDepth: 32,
            supportsMultiChannel: true,
            supportsArtwork: true,
            supportsChapters: false,
            requiresSpecializedDecoder: false
        )
    }
}

@MainActor
private struct PlaybackControllerHarness {
    let controller: PlaybackController
    let stateManager: PlaybackStateManager
    let queueManager: AudioQueueManager
    let uiState: AudioUIState
    let engine: PlaybackControllerEngineStub
    let engineManager: AudioEngineManager
}

@MainActor
private final class PlaybackControllerMonitorStub: AudioPerformanceMonitoring {
    var metricsPublisher: AnyPublisher<AudioMetrics, Never> { Empty(completeImmediately: false).eraseToAnyPublisher() }
    var isMonitoring: Bool { get async { false } }
    func startMonitoring(updateInterval _: TimeInterval) async {}
    func stopMonitoring() async {}
    func updateMonitoringInterval(_: TimeInterval) async {}
    func getCurrentMetrics() async -> AudioMetrics { .empty }
    func getSystemAudioMetrics() async -> SystemAudioMetrics {
        SystemAudioMetrics(
            systemAudioCPU: 0,
            activeAudioSessions: 0,
            systemAudioMemory: 0,
            deviceInfo: AudioDeviceInfo(
                deviceID: "stub",
                name: "stub",
                sampleRate: 44_100,
                bitDepth: 16,
                channels: 2,
                bufferSize: 512,
                latency: 0
            ),
            interruptionCount: 0,
            audioUnitLoad: 0
        )
    }

    func attachToEngine(_: AudioEngineService) async {}
    func detachFromEngine() async {}
    var currentEngine: AudioEngineService? { get async { nil } }
    func startProfiling(duration _: TimeInterval?) async {}
    func stopProfiling() async {}
    var isProfiling: Bool { get async { false } }
}

@MainActor
private final class PlaybackControllerEngineFactoryStub: AudioEngineFactoring {
    private let engine: AudioEngineService
    private let engineType: AudioEngineType

    init(engine: AudioEngineService, engineType: AudioEngineType = .avAudioEngine) {
        self.engine = engine
        self.engineType = engineType
    }

    func selectEngineType(for _: AudioFormat, configuration _: AudioEngineConfiguration) -> AudioEngineType {
        engineType
    }

    func makeEngine(for _: AudioFormat, configuration _: AudioEngineConfiguration) async throws -> AudioEngineService {
        engine
    }
}

@MainActor
private final class PlaybackControllerEngineStub: AudioEngineService {
    struct CrossfadeCall: Sendable {
        let url: URL
        let duration: TimeInterval
        let playbackRate: Double
        let gainStage: GainStagePlan

        var gainDB: Float { gainStage.requestedDB }
    }

    var currentTimeValue: TimeInterval = 0
    var durationValue: TimeInterval = 120
    var isPlayingValue = false
    var volumeValue: Float = 1
    var stopCallCount = 0
    var pauseCallCount = 0
    /// Simulates a pause the engine stood down from because a resume landed
    /// during its fade: the engine reports that it is still playing.
    var pauseKeepsPlaying = false
    var loadedURLs: [URL] = []
    var seekPositions: [TimeInterval] = []
    struct ScheduledTransition: Sendable {
        let url: URL
        let overlap: TimeInterval
        let gainStage: GainStagePlan

        var gainDB: Float { gainStage.requestedDB }
    }

    var preparedURLs: [URL] = []
    var scheduledTransitions: [ScheduledTransition] = []
    var appliedGainStages: [GainStagePlan] = []
    /// The requests the applied plans were resolved from.
    var appliedGains: [Float] { appliedGainStages.map(\.requestedDB) }
    var preparedTransitionToConsume: PreparedTrackTransition = .none
    var crossfadeCalls: [CrossfadeCall] = []
    /// Lets controller tests plan boosts; both real engines report `false`.
    var supportsPositiveGainValue = false
    var supportsPositiveGain: Bool { supportsPositiveGainValue }
    var invalidateCallCount = 0
    /// Holds a crossfade inside the engine, as a rendering ramp does, until
    /// the test advances it.
    var crossfadeClock: ControlledTestClock?
    var seekError: (any Error)?
    var playError: (any Error)?

    var currentTime: TimeInterval { get async { currentTimeValue } }
    var duration: TimeInterval { get async { durationValue } }
    var isPlaying: Bool { get async { isPlayingValue } }
    var volume: Float { get async { volumeValue } }
    var audioFormat: AudioFormat? { get async { .flac } }

    func load(url: URL) async throws {
        loadedURLs.append(url)
    }

    func play() async throws {
        if let playError {
            throw playError
        }
        isPlayingValue = true
    }

    func pause() async {
        pauseCallCount += 1
        if !pauseKeepsPlaying {
            isPlayingValue = false
        }
    }

    func stop() async {
        stopCallCount += 1
        isPlayingValue = false
    }

    func seek(to time: TimeInterval) async throws {
        seekPositions.append(time)
        if let seekError {
            throw seekError
        }
        currentTimeValue = time
    }

    func setVolume(_ volume: Float) async {
        volumeValue = volume
    }

    func setPlaybackRate(_: Double) async {}

    func applyGainStage(_ plan: GainStagePlan) async {
        appliedGainStages.append(plan)
    }

    func configure(with _: AudioEngineConfiguration) async throws {}

    func prepareNext(url: URL) async {
        preparedURLs.append(url)
    }

    /// Runs once inside the next `scheduleTransition`, as a change that
    /// lands while the engine schedules.
    var onScheduleTransition: (@MainActor () async -> Void)?
    /// Models the native engine's report of what it armed: by default the
    /// requested overlap; `declinesArming` is a fallback (nothing armed),
    /// `armedOverlapCap` a shortened overlap.
    var declinesArming = false
    var armedOverlapCap: TimeInterval?
    private var armedOverlap: TimeInterval?

    var armedTransitionOverlap: TimeInterval? {
        get async { armedOverlap }
    }

    func scheduleTransition(to url: URL, overlap: TimeInterval, gainStage: GainStagePlan) async {
        preparedURLs.append(url)
        scheduledTransitions.append(ScheduledTransition(url: url, overlap: overlap, gainStage: gainStage))
        armedOverlap = declinesArming ? nil : min(overlap, armedOverlapCap ?? overlap)
        if let hook = onScheduleTransition {
            onScheduleTransition = nil
            await hook()
        }
    }

    func consumePreparedTransition(to _: URL) async -> PreparedTrackTransition {
        defer { preparedTransitionToConsume = .none }
        return preparedTransitionToConsume
    }

    func invalidatePreparedTransition() async {
        invalidateCallCount += 1
        armedOverlap = nil
    }

    /// The handler the controller installed last.
    private(set) var completionHandler: (() -> Void)?

    func setCompletionHandler(_ handler: @escaping () -> Void) {
        completionHandler = handler
    }

    func crossfade(to url: URL, duration: TimeInterval, playbackRate: Double, gainStage: GainStagePlan) async throws {
        crossfadeCalls.append(
            CrossfadeCall(url: url, duration: duration, playbackRate: playbackRate, gainStage: gainStage)
        )
        if let crossfadeClock {
            try await crossfadeClock.sleep(for: .seconds(1))
        }
        currentTimeValue = 0
        isPlayingValue = true
    }

    var metricsAvailability: AudioMetricsAvailability { .available }

    func availableMetrics() async -> AudioMetrics? {
        .empty
    }

    func collectMetrics() async {}
}
