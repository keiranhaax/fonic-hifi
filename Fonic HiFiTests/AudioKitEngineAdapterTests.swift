@testable import Fonic_HiFi
import Foundation
import XCTest

@MainActor
final class AudioKitEngineAdapterTests: XCTestCase {
    func testMetricsRemainUnavailableUntilEngineTelemetryExists() async {
        let adapter = AudioKitEngineAdapter()

        XCTAssertEqual(adapter.metricsAvailability, .unavailable)
        let metrics = await adapter.availableMetrics()
        XCTAssertNil(metrics)
    }

    func testSupportsEqualizerReportsUnavailable() async {
        let adapter = AudioKitEngineAdapter()

        let supportsEqualizer = await adapter.supportsEQ

        XCTAssertFalse(
            supportsEqualizer,
            "AudioKit must report EQ as unsupported until its engine graph implements the DSP path"
        )
    }

    func testSetVolumeClampsBetweenZeroAndOne() async {
        let adapter = AudioKitEngineAdapter()
        XCTAssertTrue(adapter.isInitialized, "AudioKit engine should initialize in the standard test environment")
        guard adapter.isInitialized else {
            return
        }

        await adapter.setVolume(1.5)
        let highVolume = await adapter.volume
        XCTAssertEqual(highVolume, 1.0, accuracy: 0.0001)

        await adapter.setVolume(-0.5)
        let lowVolume = await adapter.volume
        XCTAssertEqual(lowVolume, 0.0, accuracy: 0.0001)
    }

    func testIsBitPerfectRequiresLoadedTrackAndUnityGain() async throws {
        let adapter = AudioKitEngineAdapter()
        XCTAssertTrue(adapter.isInitialized, "AudioKit engine should initialize in the standard test environment")
        guard adapter.isInitialized else {
            return
        }

        try await adapter.configure(with: .bitPerfect)

        let noTrackLoaded = await adapter.isBitPerfect
        XCTAssertFalse(noTrackLoaded, "Eligibility requires a loaded track, not just a quality-mode preference")

        guard let outputSampleRate = await adapter.playbackFormatEvidence()?.engineOutputSampleRate else {
            throw XCTSkip("Engine output format unavailable in this test environment")
        }
        let url = try makePCMTestAudioFile(sampleRate: outputSampleRate, testCase: self)
        try await adapter.load(url: url)

        await adapter.applyGainStage(.defaultSettings(requestedDB: 0))
        let bitPerfect = await adapter.isBitPerfect
        XCTAssertTrue(bitPerfect)

        await adapter.applyGainStage(.defaultSettings(requestedDB: -6))
        let notBitPerfect = await adapter.isBitPerfect
        XCTAssertFalse(notBitPerfect)

        // Raise Quiet Tracks off (the default): a positive request renders at
        // unity, and the rendered plan is what is graded.
        await adapter.applyGainStage(.defaultSettings(requestedDB: 4.5))
        let positiveRequestAtUnity = await adapter.isBitPerfect
        XCTAssertTrue(positiveRequestAtUnity)
    }

    func testPauseFadesOutBeforePausingAndResumeFadesBackToGain() async throws {
        let adapter = AudioKitEngineAdapter()
        let sleeps = AudioKitFadeSleepLog()
        adapter.setTransportFadeSleeperForTesting { duration in sleeps.record(duration) }
        try await adapter.load(url: makePCMTestAudioFile(duration: 2, testCase: self))
        await adapter.applyGainStage(.defaultSettings(requestedDB: -6))
        try await adapter.play()
        let gain = Float(pow(10.0, -6.0 / 20.0))
        XCTAssertEqual(adapter.playerVolumesForTesting.active, gain, accuracy: 0.001)

        await adapter.pause()

        XCTAssertEqual(adapter.playerVolumesForTesting.active, 0, accuracy: 0.0001)
        XCTAssertEqual(sleeps.durations.count, TransportFade.steps)
        let pausedPlaying = await adapter.isPlaying
        XCTAssertFalse(pausedPlaying)

        try await adapter.play()

        XCTAssertEqual(adapter.playerVolumesForTesting.active, gain, accuracy: 0.001, "resume ends at the gain, not unity")
        XCTAssertEqual(sleeps.durations.count, TransportFade.steps * 2)
        let resumedPlaying = await adapter.isPlaying
        XCTAssertTrue(resumedPlaying)
    }

    func testPlayDuringPauseFadeSupersedesThePause() async throws {
        let adapter = AudioKitEngineAdapter()
        let interrupter = AudioKitFadeInterrupter()
        adapter.setTransportFadeSleeperForTesting { _ in
            try await interrupter.interruptOnce { try await adapter.play() }
        }
        try await adapter.load(url: makePCMTestAudioFile(duration: 2, testCase: self))
        try await adapter.play()

        await adapter.pause()

        let playing = await adapter.isPlaying
        XCTAssertTrue(playing, "the play that landed mid-fade owns the transport")
        XCTAssertEqual(adapter.playerVolumesForTesting.active, 1, accuracy: 0.001)
        XCTAssertEqual(adapter.activePlayerCountForTesting, 1)
    }

    func testSeekDuringPauseFadeRestoresTheChainLevel() async throws {
        let adapter = try makeInitializedAdapter()
        let interrupter = AudioKitFadeStepInterrupter(afterSleeps: 3)
        adapter.setTransportFadeSleeperForTesting { _ in
            // Two fade steps have lowered the chain when the seek lands.
            try await interrupter.sleep { try await adapter.seek(to: 0.5) }
        }
        try await adapter.load(url: makePCMTestAudioFile(duration: 2, testCase: self))
        await adapter.applyGainStage(.defaultSettings(requestedDB: -6))
        try await adapter.play()
        let gain = Float(pow(10.0, -6.0 / 20.0))

        await adapter.pause()

        let playing = await adapter.isPlaying
        XCTAssertTrue(playing, "the seek that landed mid-fade keeps playing")
        XCTAssertEqual(
            adapter.playerVolumesForTesting.active,
            gain,
            accuracy: 0.001,
            "playback continues at the chain's level, not where the fade stopped"
        )
        await adapter.stop()
    }

    func testCrossfadeDuringPauseFadeHandsTheIncomingChainItsFullLevel() async throws {
        let adapter = try makeInitializedAdapter()
        let targetURL = try makePCMTestAudioFile(duration: 2, testCase: self)
        let interrupter = AudioKitFadeStepInterrupter(afterSleeps: 3)
        adapter.setTransportFadeSleeperForTesting { _ in
            try await interrupter.sleep {
                try await adapter.crossfade(to: targetURL, duration: 0, playbackRate: 1, gainStage: .unity)
            }
        }
        try await adapter.load(url: makePCMTestAudioFile(duration: 2, testCase: self))
        try await adapter.play()

        await adapter.pause()

        XCTAssertEqual(adapter.currentFileURLForTesting, targetURL)
        let playing = await adapter.isPlaying
        XCTAssertTrue(playing, "the crossfade that landed mid-fade owns the transport")
        XCTAssertEqual(adapter.playerVolumesForTesting.active, 1, accuracy: 0.001, "the incoming track plays at its full level")
        await adapter.stop()
    }

    func testSeekToInfinityFinishesTheTrackAndNaNIsRejected() async throws {
        let adapter = try makeInitializedAdapter()
        var completionCount = 0
        adapter.setCompletionHandler {
            completionCount += 1
        }
        try await adapter.load(url: makePCMTestAudioFile(duration: 1, testCase: self))
        try await adapter.play()

        do {
            try await adapter.seek(to: .nan)
            XCTFail("Expected a NaN seek to throw, as on the native engine")
        } catch let error as AudioError {
            guard case .invalidSeekPosition = error else {
                return XCTFail("Expected invalidSeekPosition, got \(error)")
            }
        }
        let stillPlaying = await adapter.isPlaying
        XCTAssertTrue(stillPlaying, "a rejected seek leaves playback alone")
        XCTAssertEqual(completionCount, 0)

        let duration = await adapter.duration
        try await adapter.seek(to: .infinity)

        XCTAssertEqual(completionCount, 1)
        let time = await adapter.currentTime
        XCTAssertEqual(time, duration, accuracy: 0.001)
        await adapter.stop()
    }

    func testAudioKitNeverReportsAnArmedHandover() async throws {
        let adapter = try makeInitializedAdapter()
        let engine: any AudioEngineService = adapter
        let nextURL = try makePCMTestAudioFile(duration: 2, testCase: self)
        try await adapter.load(url: makePCMTestAudioFile(duration: 2, testCase: self))
        try await adapter.play()

        await engine.scheduleTransition(to: nextURL, overlap: 0.5, gainStage: .defaultSettings(requestedDB: 0))

        let armed = await engine.armedTransitionOverlap
        XCTAssertNil(armed, "AudioKit prepares a stop/start fallback, never a render-boundary handover")
        await adapter.stop()
    }

    func testTimePitchBypassFollowsPlaybackRate() async {
        let adapter = AudioKitEngineAdapter()
        XCTAssertEqual(adapter.timePitchBypassForTesting.primary, true)
        XCTAssertEqual(adapter.timePitchBypassForTesting.secondary, true)

        await adapter.setPlaybackRate(1.25)
        XCTAssertEqual(adapter.timePitchBypassForTesting.primary, false)
        XCTAssertEqual(adapter.timePitchBypassForTesting.secondary, false)

        await adapter.setPlaybackRate(1.0)
        XCTAssertEqual(adapter.timePitchBypassForTesting.primary, true)
        XCTAssertEqual(adapter.timePitchBypassForTesting.secondary, true)
    }

    func testPlaybackFormatEvidenceReportsLoadedFormat() async throws {
        let adapter = AudioKitEngineAdapter()
        XCTAssertTrue(adapter.isInitialized, "AudioKit engine should initialize in the standard test environment")
        guard adapter.isInitialized else {
            return
        }

        let preLoad = await adapter.playbackFormatEvidence()
        XCTAssertEqual(preLoad?.isTrackLoaded, false)
        XCTAssertNil(preLoad?.loadedSampleRate)

        let url = try makePCMTestAudioFile(sampleRate: 44_100, testCase: self)
        try await adapter.load(url: url)

        let evidence = await adapter.playbackFormatEvidence()
        XCTAssertEqual(evidence?.isTrackLoaded, true)
        XCTAssertEqual(evidence?.loadedSampleRate ?? 0, 44_100, accuracy: 0.1)
        XCTAssertEqual(evidence?.hasEngineProcessing, false)

        await adapter.applyGainStage(.defaultSettings(requestedDB: -3))
        let processingEvidence = await adapter.playbackFormatEvidence()
        XCTAssertEqual(processingEvidence?.hasEngineProcessing, true)

        // A positive gain renders at unity, so it is not processing.
        await adapter.applyGainStage(.defaultSettings(requestedDB: 4))
        let boostedEvidence = await adapter.playbackFormatEvidence()
        XCTAssertEqual(boostedEvidence?.appliedGainDB, 0)
        XCTAssertEqual(boostedEvidence?.hasEngineProcessing, false)
    }

    func testAudioKitDoesNotMeasureOutputOvers() async throws {
        let adapter = AudioKitEngineAdapter()
        XCTAssertTrue(adapter.isInitialized, "AudioKit engine should initialize in the standard test environment")
        guard adapter.isInitialized else {
            return
        }

        let url = try makePCMTestAudioFile(sampleRate: 44_100, testCase: self)
        try await adapter.load(url: url)
        let unprocessed = await adapter.playbackFormatEvidence()
        XCTAssertEqual(unprocessed?.isTrackLoaded, true)
        XCTAssertNil(unprocessed?.outputOvers, "AudioKit has no output tap")

        await adapter.applyGainStage(.defaultSettings(requestedDB: -6))
        await adapter.setPlaybackRate(1.25)
        let processed = await adapter.playbackFormatEvidence()
        XCTAssertEqual(processed?.hasEngineProcessing, true)
        XCTAssertNil(processed?.outputOvers, "Processing does not make AudioKit count overs")
        await adapter.stop()
    }

    func testBoostedPlanRendersOnlyItsTrimAndHeadroomIsApplied() async throws {
        let adapter = try makeInitializedAdapter()
        XCTAssertFalse(adapter.supportsPositiveGain, "AudioKit keeps gain at 0 dB or below")
        try await adapter.load(url: makePCMTestAudioFile(testCase: self))

        // A plan resolved as if the engine could boost: +4.5 dB through the
        // limiter, headroom after it. Only the headroom trim is rendered.
        let boosted = GainStagePolicy.plan(
            requestedDB: 4.5,
            truePeakDBTP: nil,
            context: .make(positiveGainEnabled: true, headroomEnabled: true)
        )
        await adapter.applyGainStage(boosted)
        XCTAssertEqual(adapter.chainOutputGainsForTesting.active, pow(Float(10), Float(-3) / 20), accuracy: 0.0001)
        let boostedEvidence = await adapter.playbackFormatEvidence()
        XCTAssertEqual(boostedEvidence?.limiterEngaged, false)
        XCTAssertEqual(boostedEvidence?.appliedGainDB, 0)
        XCTAssertEqual(boostedEvidence?.headroomDB, -3)
        XCTAssertEqual(boostedEvidence?.gainLimit, .unsupported(.engine))

        // Headroom on an attenuated track folds into the player volume.
        let attenuated = GainStagePolicy.plan(requestedDB: -4, truePeakDBTP: nil, context: .make(headroomEnabled: true))
        await adapter.applyGainStage(attenuated)
        XCTAssertEqual(adapter.chainOutputGainsForTesting.active, pow(Float(10), Float(-7) / 20), accuracy: 0.0001)
        let attenuatedEvidence = await adapter.playbackFormatEvidence()
        XCTAssertEqual(attenuatedEvidence?.appliedGainDB, -4)
        XCTAssertEqual(attenuatedEvidence?.headroomDB, -3)
        XCTAssertEqual(attenuatedEvidence?.hasEngineProcessing, true)
        let bitPerfect = await adapter.isBitPerfect
        XCTAssertFalse(bitPerfect)
    }

    func testLoadInitializesDurationAndResetsTime() async throws {
        let adapter = AudioKitEngineAdapter()
        XCTAssertTrue(adapter.isInitialized, "AudioKit engine should initialize in the standard test environment")
        guard adapter.isInitialized else {
            return
        }

        let url = try makePCMTestAudioFile(testCase: self)
        try await adapter.load(url: url)

        let duration = await adapter.duration
        XCTAssertGreaterThan(duration, 0)
        let currentTime = await adapter.currentTime
        XCTAssertEqual(currentTime, 0, accuracy: 0.0001)
        let playing = await adapter.isPlaying
        XCTAssertFalse(playing)
    }

    func testSeekWithoutLoadedFileThrows() async {
        let adapter = AudioKitEngineAdapter()
        XCTAssertTrue(adapter.isInitialized, "AudioKit engine should initialize in the standard test environment")
        guard adapter.isInitialized else {
            return
        }

        do {
            try await adapter.seek(to: 1.0)
            XCTFail("Expected seek without loaded file to throw")
        } catch let AudioError.playbackFailed(reason) {
            XCTAssertEqual(reason, "No file loaded")
        } catch {
            XCTFail("Expected AudioError.playbackFailed, received \(error)")
        }
    }

    func testPrepareNextLoadsFileIntoInactivePlayer() async throws {
        let adapter = AudioKitEngineAdapter()
        XCTAssertTrue(adapter.isInitialized, "AudioKit engine should initialize in the standard test environment")
        guard adapter.isInitialized else {
            return
        }

        let url = try makePCMTestAudioFile(testCase: self)

        await adapter.prepareNext(url: url)

        let transition = await adapter.consumePreparedTransition(to: url)
        let isPlaying = await adapter.isPlaying
        let duration = await adapter.duration
        let secondTransition = await adapter.consumePreparedTransition(to: url)
        XCTAssertEqual(transition, .preloadedFallback)
        XCTAssertTrue(isPlaying)
        XCTAssertGreaterThan(duration, 0)
        XCTAssertEqual(secondTransition, .none)
    }

    func testPrepareNextAllowsSameRateFLACAcrossSourceBitDepths() async throws {
        let adapter = AudioKitEngineAdapter()
        XCTAssertTrue(adapter.isInitialized, "AudioKit engine should initialize in the standard test environment")
        guard adapter.isInitialized else { return }

        let sourceURL = try makeFLACFixture(
            base64: "ZkxhQwAAACISABIAAAAQAAAQCsRC8AAACJ3qd1mm6BHm3yxYfVK3laE2hAAALg0AAABMYXZmNjIuMTIuMTAxAQAAABUAAABlbmNvZGVyPUxhdmY2Mi4xMi4xMDH/+HkYAAiccwAAAAAAAAUn",
            name: "16-bit-44100"
        )
        let targetURL = try makeFLACFixture(
            base64: "ZkxhQwAAACISABIAAAASAAASCsRDcAAACJ0fjBcWX/kpaIdohmLq/DdihAAALg0AAABMYXZmNjIuMTIuMTAxAQAAABUAAABlbmNvZGVyPUxhdmY2Mi4xMi4xMDH/+HkcAAicKwAAAAAAAAAALdI=",
            name: "24-bit-44100"
        )
        try await adapter.load(url: sourceURL)
        try await adapter.play()

        await adapter.prepareNext(url: targetURL)
        let transition = await adapter.consumePreparedTransition(to: targetURL)

        XCTAssertEqual(transition, .preloadedFallback)
        XCTAssertEqual(adapter.currentFileURLForTesting, targetURL)
        let isPlaying = await adapter.isPlaying
        XCTAssertTrue(isPlaying)
    }

    func testPrepareNextSkipsCrossSampleRateFLACPreloadInBothDirections() async throws {
        let rate44URL = try makeFLACFixture(
            base64: "ZkxhQwAAACISABIAAAASAAASCsRDcAAACJ0fjBcWX/kpaIdohmLq/DdihAAALg0AAABMYXZmNjIuMTIuMTAxAQAAABUAAABlbmNvZGVyPUxhdmY2Mi4xMi4xMDH/+HkcAAicKwAAAAAAAAAALdI=",
            name: "24-bit-44100"
        )
        let rate48URL = try makeFLACFixture(
            base64: "ZkxhQwAAACISABIAAAASAAASC7gDcAAACWA9PNKbYsewrq58JFqKrFhghAAALg0AAABMYXZmNjIuMTIuMTAxAQAAABUAAABlbmNvZGVyPUxhdmY2Mi4xMi4xMDH/+HocAAlf3wAAAAAAAAAAD9I=",
            name: "24-bit-48000"
        )

        for (sourceURL, targetURL) in [(rate48URL, rate44URL), (rate44URL, rate48URL)] {
            let adapter = AudioKitEngineAdapter()
            XCTAssertTrue(adapter.isInitialized, "AudioKit engine should initialize in the standard test environment")
            guard adapter.isInitialized else { return }
            try await adapter.load(url: sourceURL)
            try await adapter.play()

            await adapter.prepareNext(url: targetURL)
            let transition = await adapter.consumePreparedTransition(to: targetURL)

            XCTAssertEqual(transition, .none)
            XCTAssertEqual(adapter.currentFileURLForTesting, sourceURL)
            let isPlaying = await adapter.isPlaying
            XCTAssertTrue(isPlaying)
            await adapter.stop()
        }
    }

    func testInvalidatePreparedTransitionStopsInactiveAndClearsPendingURL() async throws {
        let adapter = AudioKitEngineAdapter()
        XCTAssertTrue(adapter.isInitialized)
        guard adapter.isInitialized else { return }

        let sourceURL = try makePCMTestAudioFile(testCase: self)
        let targetURL = try makePCMTestAudioFile(testCase: self)
        try await adapter.load(url: sourceURL)
        try await adapter.play()
        await adapter.prepareNext(url: targetURL)
        await adapter.invalidatePreparedTransition()

        let transition = await adapter.consumePreparedTransition(to: targetURL)
        XCTAssertEqual(transition, .none)
        XCTAssertEqual(adapter.activePlayerCountForTesting, 1)
        XCTAssertEqual(adapter.currentFileURLForTesting, sourceURL)
    }

    func testCrossfadeTransitionsToNewTrack() async throws {
        let adapter = AudioKitEngineAdapter()
        XCTAssertTrue(adapter.isInitialized, "AudioKit engine should initialize in the standard test environment")
        guard adapter.isInitialized else {
            return
        }

        let url1 = try makePCMTestAudioFile(testCase: self)
        let url2 = try makePCMTestAudioFile(testCase: self)

        // Load and play first track
        try await adapter.load(url: url1)
        try await adapter.play()

        // Crossfade to second track (0 duration = instant)
        try await adapter.crossfade(to: url2, duration: 0, playbackRate: 1.0, gainStage: .unity)

        let isPlaying = await adapter.isPlaying
        XCTAssertTrue(isPlaying, "Should still be playing after crossfade")
    }

    func testApplyReplayGainSetsGain() async throws {
        let adapter = AudioKitEngineAdapter()
        XCTAssertTrue(adapter.isInitialized, "AudioKit engine should initialize in the standard test environment")
        guard adapter.isInitialized else {
            return
        }

        let url = try makePCMTestAudioFile(testCase: self)
        try await adapter.load(url: url)

        // Apply replay gain
        await adapter.applyGainStage(.defaultSettings(requestedDB: -6.0))

        // Verify no crash and adapter is still functional
        try await adapter.play()
        let isPlaying = await adapter.isPlaying
        XCTAssertTrue(isPlaying)
    }

    func testApplyReplayGainZeroMaintainsBitPerfect() async throws {
        let adapter = AudioKitEngineAdapter()
        XCTAssertTrue(adapter.isInitialized, "AudioKit engine should initialize in the standard test environment")
        guard adapter.isInitialized else {
            return
        }

        try await adapter.configure(with: .bitPerfect)

        guard let outputSampleRate = await adapter.playbackFormatEvidence()?.engineOutputSampleRate else {
            throw XCTSkip("Engine output format unavailable in this test environment")
        }
        let url = try makePCMTestAudioFile(sampleRate: outputSampleRate, testCase: self)
        try await adapter.load(url: url)

        // Zero gain should maintain bit-perfect
        await adapter.applyGainStage(.defaultSettings(requestedDB: 0))
        let bitPerfect = await adapter.isBitPerfect
        XCTAssertTrue(bitPerfect, "Zero replay gain should maintain bit-perfect status")
    }

    func testNaturalFinishDeliversCompletionExactlyOnce() async throws {
        let adapter = AudioKitEngineAdapter()
        XCTAssertTrue(adapter.isInitialized, "AudioKit engine should initialize in the standard test environment")
        guard adapter.isInitialized else {
            return
        }

        let firstCompletion = expectation(description: "Natural playback completes")
        let duplicateCompletion = expectation(description: "Natural playback does not complete twice")
        duplicateCompletion.isInverted = true
        var completionCount = 0
        adapter.setCompletionHandler {
            completionCount += 1
            if completionCount == 1 {
                firstCompletion.fulfill()
            } else {
                duplicateCompletion.fulfill()
            }
        }

        let url = try makePCMTestAudioFile(duration: 0.05, testCase: self)
        try await adapter.load(url: url)
        try await adapter.play()

        await fulfillment(of: [firstCompletion], timeout: 1)
        await fulfillment(of: [duplicateCompletion], timeout: 0.1)
        XCTAssertEqual(completionCount, 1)
    }

    func testSeekNearEndDeliversCompletionExactlyOnce() async throws {
        let adapter = AudioKitEngineAdapter()
        XCTAssertTrue(adapter.isInitialized, "AudioKit engine should initialize in the standard test environment")
        guard adapter.isInitialized else {
            return
        }

        let firstCompletion = expectation(description: "Seeked playback completes")
        let duplicateCompletion = expectation(description: "Seeked playback does not complete twice")
        duplicateCompletion.isInverted = true
        var completionCount = 0
        adapter.setCompletionHandler {
            completionCount += 1
            if completionCount == 1 {
                firstCompletion.fulfill()
            } else {
                duplicateCompletion.fulfill()
            }
        }

        let url = try makePCMTestAudioFile(duration: 0.2, testCase: self)
        try await adapter.load(url: url)
        try await adapter.play()
        try await adapter.seek(to: 0.18)

        await fulfillment(of: [firstCompletion], timeout: 1)
        await fulfillment(of: [duplicateCompletion], timeout: 0.1)
        XCTAssertEqual(completionCount, 1)
    }

    func testStopDoesNotDeliverCompletion() async throws {
        let adapter = AudioKitEngineAdapter()
        XCTAssertTrue(adapter.isInitialized, "AudioKit engine should initialize in the standard test environment")
        guard adapter.isInitialized else {
            return
        }

        let completion = expectation(description: "Stopped playback does not complete")
        completion.isInverted = true
        adapter.setCompletionHandler {
            completion.fulfill()
        }

        let url = try makePCMTestAudioFile(duration: 0.1, testCase: self)
        try await adapter.load(url: url)
        try await adapter.play()
        await adapter.stop()

        await fulfillment(of: [completion], timeout: 0.2)
    }

    func testPauseCancelsPendingCompletion() async throws {
        let adapter = AudioKitEngineAdapter()
        XCTAssertTrue(adapter.isInitialized, "AudioKit engine should initialize in the standard test environment")
        guard adapter.isInitialized else {
            return
        }

        let completion = expectation(description: "Paused playback does not complete")
        completion.isInverted = true
        adapter.setCompletionHandler {
            completion.fulfill()
        }

        let url = try makePCMTestAudioFile(duration: 0.1, testCase: self)
        try await adapter.load(url: url)
        try await adapter.play()
        await adapter.pause()

        await fulfillment(of: [completion], timeout: 0.2)
    }

    func testTrackTransitionIgnoresSupersededCompletion() async throws {
        let adapter = AudioKitEngineAdapter()
        XCTAssertTrue(adapter.isInitialized, "AudioKit engine should initialize in the standard test environment")
        guard adapter.isInitialized else {
            return
        }

        let firstCompletion = expectation(description: "Replacement track completes")
        let duplicateCompletion = expectation(description: "Superseded track does not complete")
        duplicateCompletion.isInverted = true
        var completionCount = 0
        adapter.setCompletionHandler {
            completionCount += 1
            if completionCount == 1 {
                firstCompletion.fulfill()
            } else {
                duplicateCompletion.fulfill()
            }
        }

        let firstURL = try makePCMTestAudioFile(duration: 0.05, testCase: self)
        let replacementURL = try makePCMTestAudioFile(duration: 0.1, testCase: self)
        try await adapter.load(url: firstURL)
        try await adapter.play()
        try await adapter.load(url: replacementURL)
        try await adapter.play()

        await fulfillment(of: [firstCompletion], timeout: 1)
        await fulfillment(of: [duplicateCompletion], timeout: 0.1)
        XCTAssertEqual(completionCount, 1)
    }

    func testImmediateCrossfadeCompletesOnlyForReplacementTrack() async throws {
        let adapter = AudioKitEngineAdapter()
        XCTAssertTrue(adapter.isInitialized, "AudioKit engine should initialize in the standard test environment")
        guard adapter.isInitialized else {
            return
        }

        let firstCompletion = expectation(description: "Crossfaded track completes")
        let duplicateCompletion = expectation(description: "Outgoing track does not complete")
        duplicateCompletion.isInverted = true
        var completionCount = 0
        adapter.setCompletionHandler {
            completionCount += 1
            if completionCount == 1 {
                firstCompletion.fulfill()
            } else {
                duplicateCompletion.fulfill()
            }
        }

        let firstURL = try makePCMTestAudioFile(duration: 0.05, testCase: self)
        let replacementURL = try makePCMTestAudioFile(duration: 0.1, testCase: self)
        try await adapter.load(url: firstURL)
        try await adapter.play()
        try await adapter.crossfade(
            to: replacementURL,
            duration: 0,
            playbackRate: 1,
            gainStage: .defaultSettings(requestedDB: 0)
        )

        await fulfillment(of: [firstCompletion], timeout: 1)
        await fulfillment(of: [duplicateCompletion], timeout: 0.1)
        XCTAssertEqual(completionCount, 1)
    }

    func testCrossfadeCancelledAtStartByPauseReconcilesToPausedSource() async throws {
        let clock = ControlledTestClock()
        let adapter = try makeCrossfadeHarness(clock: clock)
        let sourceURL = try makePCMTestAudioFile(duration: 1, testCase: self)
        let targetURL = try makePCMTestAudioFile(duration: 1, testCase: self)
        try await adapter.load(url: sourceURL)
        try await adapter.play()

        let transition = Task { try await adapter.crossfade(
            to: targetURL,
            duration: 0.4,
            playbackRate: 1,
            gainStage: .defaultSettings(requestedDB: 0)
        ) }
        try await clock.waitUntilSleeperCount()
        await adapter.pause()
        await assertCancelled(transition)

        XCTAssertEqual(adapter.activePlayerCountForTesting, 0)
        XCTAssertEqual(adapter.currentFileURLForTesting, sourceURL)
        // A pause fades the source chain to silence; the gain comes back on resume.
        XCTAssertEqual(adapter.playerVolumesForTesting.active, 0, accuracy: 0.001)
        XCTAssertEqual(adapter.playerVolumesForTesting.inactive, 0, accuracy: 0.001)
        let isPlaying = await adapter.isPlaying
        XCTAssertFalse(isPlaying)

        try await adapter.play()
        XCTAssertEqual(adapter.currentFileURLForTesting, sourceURL)
        XCTAssertEqual(adapter.playerVolumesForTesting.active, 1, accuracy: 0.001)
        XCTAssertEqual(adapter.playerVolumesForTesting.inactive, 0, accuracy: 0.001)
        let resumed = await adapter.isPlaying
        XCTAssertTrue(resumed)
    }

    func testCrossfadeCancelledMidFadeBySeekReconcilesToPlayingSource() async throws {
        let clock = ControlledTestClock()
        let adapter = try makeCrossfadeHarness(clock: clock)
        let sourceURL = try makePCMTestAudioFile(duration: 1, testCase: self)
        let targetURL = try makePCMTestAudioFile(duration: 1, testCase: self)
        try await adapter.load(url: sourceURL)
        try await adapter.play()

        let transition = Task { try await adapter.crossfade(
            to: targetURL,
            duration: 0.4,
            playbackRate: 1,
            gainStage: .defaultSettings(requestedDB: 0)
        ) }
        try await clock.waitUntilSleeperCount()
        clock.advance(by: .milliseconds(20))
        try await clock.waitUntilSleeperCount()
        try await adapter.seek(to: 0.25)
        await assertCancelled(transition)

        XCTAssertEqual(adapter.activePlayerCountForTesting, 1)
        XCTAssertEqual(adapter.currentFileURLForTesting, sourceURL)
        XCTAssertEqual(adapter.playerVolumesForTesting.active, 1, accuracy: 0.001)
        XCTAssertEqual(adapter.playerVolumesForTesting.inactive, 0, accuracy: 0.001)
        let isPlaying = await adapter.isPlaying
        XCTAssertTrue(isPlaying)
    }

    func testCrossfadeCancelledByReplacementLeavesOnlyReplacementPlaying() async throws {
        let clock = ControlledTestClock()
        let adapter = try makeCrossfadeHarness(clock: clock)
        let sourceURL = try makePCMTestAudioFile(duration: 1, testCase: self)
        let abandonedURL = try makePCMTestAudioFile(duration: 1, testCase: self)
        let replacementURL = try makePCMTestAudioFile(duration: 1, testCase: self)
        try await adapter.load(url: sourceURL)
        try await adapter.play()

        let transition = Task { try await adapter.crossfade(
            to: abandonedURL,
            duration: 0.4,
            playbackRate: 1,
            gainStage: .defaultSettings(requestedDB: 0)
        ) }
        try await clock.waitUntilSleeperCount()
        try await adapter.load(url: replacementURL)
        try await adapter.play()
        await assertCancelled(transition)

        XCTAssertEqual(adapter.activePlayerCountForTesting, 1)
        XCTAssertEqual(adapter.currentFileURLForTesting, replacementURL)
        XCTAssertEqual(adapter.playerVolumesForTesting.active, 1, accuracy: 0.001)
        XCTAssertEqual(adapter.playerVolumesForTesting.inactive, 0, accuracy: 0.001)
        let isPlaying = await adapter.isPlaying
        XCTAssertTrue(isPlaying)
    }

    func testCompletedCrossfadeLeavesOnlyTargetPlaying() async throws {
        let clock = ControlledTestClock()
        let adapter = try makeCrossfadeHarness(clock: clock)
        let sourceURL = try makePCMTestAudioFile(duration: 1, testCase: self)
        let targetURL = try makePCMTestAudioFile(duration: 1, testCase: self)
        try await adapter.load(url: sourceURL)
        try await adapter.play()

        let transition = Task { try await adapter.crossfade(
            to: targetURL,
            duration: 0.04,
            playbackRate: 1,
            gainStage: .defaultSettings(requestedDB: 0)
        ) }
        try await clock.waitUntilSleeperCount()
        clock.advance(by: .milliseconds(20))
        try await clock.waitUntilSleeperCount()
        clock.advance(by: .milliseconds(20))
        try await transition.value

        XCTAssertEqual(adapter.activePlayerCountForTesting, 1)
        XCTAssertEqual(adapter.currentFileURLForTesting, targetURL)
        XCTAssertEqual(adapter.playerVolumesForTesting.active, 1, accuracy: 0.001)
        XCTAssertEqual(adapter.playerVolumesForTesting.inactive, 0, accuracy: 0.001)
        let isPlaying = await adapter.isPlaying
        XCTAssertTrue(isPlaying)
    }

    // MARK: - Per-chain gain staging

    func testReplayGainIsFoldedIntoChainAndNeverExceedsUnity() async throws {
        let adapter = try makeInitializedAdapter()
        let url = try makePCMTestAudioFile(testCase: self)
        try await adapter.load(url: url)

        await adapter.applyGainStage(.defaultSettings(requestedDB: 6))
        XCTAssertEqual(
            adapter.chainOutputGainsForTesting.active,
            1,
            accuracy: 0.0001,
            "Positive ReplayGain is represented by the unity ceiling, not amplification"
        )
        XCTAssertEqual(adapter.chainOutputGainsForTesting.inactive, 0, accuracy: 0.0001)

        try await adapter.play()
        XCTAssertLessThanOrEqual(adapter.chainOutputGainsForTesting.active, 1)

        let attenuated = pow(Float(10), Float(-6) / 20)
        await adapter.applyGainStage(.defaultSettings(requestedDB: -6))
        XCTAssertEqual(adapter.chainOutputGainsForTesting.active, attenuated, accuracy: 0.0001)

        await adapter.setVolume(0.5)
        XCTAssertEqual(adapter.chainOutputGainsForTesting.active, 0.5 * attenuated, accuracy: 0.0001)
        let reportedVolume = await adapter.volume
        XCTAssertEqual(reportedVolume, 0.5, accuracy: 0.0001)
        await adapter.stop()
    }

    func testCrossfadeStartLeavesOutgoingChainGainUnchanged() async throws {
        let clock = ControlledTestClock()
        let adapter = try makeCrossfadeHarness(clock: clock)
        let sourceURL = try makePCMTestAudioFile(duration: 1, testCase: self)
        let targetURL = try makePCMTestAudioFile(duration: 1, testCase: self)
        let sourceGain = pow(Float(10), Float(-3) / 20)
        let targetGain = pow(Float(10), Float(-20) / 20)
        try await adapter.load(url: sourceURL)
        await adapter.applyGainStage(.defaultSettings(requestedDB: -3))
        try await adapter.play()
        XCTAssertEqual(adapter.chainOutputGainsForTesting.active, sourceGain, accuracy: 0.0001)

        let transition = Task { try await adapter.crossfade(
            to: targetURL,
            duration: 0.4,
            playbackRate: 1,
            gainStage: .defaultSettings(requestedDB: -20)
        ) }
        try await clock.waitUntilSleeperCount()

        // Only the first ramp step has run. The outgoing chain is still at
        // its own level; it must not jump to the incoming track's gain.
        let startGains = adapter.chainOutputGainsForTesting
        XCTAssertLessThanOrEqual(startGains.active, sourceGain + 0.0001)
        XCTAssertGreaterThan(startGains.active, sourceGain * 0.9)
        XCTAssertLessThan(startGains.inactive, targetGain * 0.1 + 0.0001)

        // A sleep-timer fade scales both chains without disturbing their gains.
        await adapter.setVolume(0.5)
        let fadedGains = adapter.chainOutputGainsForTesting
        XCTAssertEqual(fadedGains.active, startGains.active * 0.5, accuracy: 0.0001)
        XCTAssertEqual(fadedGains.inactive, startGains.inactive * 0.5, accuracy: 0.0001)
        await adapter.setVolume(1)

        try await adapter.seek(to: 0.25)
        await assertCancelled(transition)
        XCTAssertEqual(
            adapter.chainOutputGainsForTesting.active,
            sourceGain,
            accuracy: 0.0001,
            "Cancelling the fade restores the source chain's own gain"
        )
        XCTAssertEqual(adapter.chainOutputGainsForTesting.inactive, 0, accuracy: 0.0001)
        XCTAssertEqual(adapter.currentFileURLForTesting, sourceURL)
        await adapter.stop()
    }

    func testCompletedCrossfadeHandsIncomingChainItsOwnGain() async throws {
        let clock = ControlledTestClock()
        let adapter = try makeCrossfadeHarness(clock: clock)
        let sourceURL = try makePCMTestAudioFile(duration: 1, testCase: self)
        let targetURL = try makePCMTestAudioFile(duration: 1, testCase: self)
        let targetGain = pow(Float(10), Float(-9) / 20)
        try await adapter.load(url: sourceURL)
        await adapter.applyGainStage(.defaultSettings(requestedDB: -3))
        try await adapter.play()

        let transition = Task { try await adapter.crossfade(
            to: targetURL,
            duration: 0.04,
            playbackRate: 1,
            gainStage: .defaultSettings(requestedDB: -9)
        ) }
        try await clock.waitUntilSleeperCount()
        XCTAssertLessThanOrEqual(adapter.chainOutputGainsForTesting.inactive, targetGain + 0.0001)
        clock.advance(by: .milliseconds(20))
        try await clock.waitUntilSleeperCount()
        clock.advance(by: .milliseconds(20))
        try await transition.value

        XCTAssertEqual(adapter.currentFileURLForTesting, targetURL)
        XCTAssertEqual(adapter.chainOutputGainsForTesting.active, targetGain, accuracy: 0.0001)
        XCTAssertEqual(adapter.chainOutputGainsForTesting.inactive, 0, accuracy: 0.0001)
        XCTAssertEqual(adapter.activePlayerCountForTesting, 1)
        await adapter.stop()
    }

    // MARK: - Paused seek

    func testPausedSeekStaysSilentAndPlayResumesAtTarget() async throws {
        let adapter = try makeInitializedAdapter()
        let completion = expectation(description: "Resumed playback completes from the seek target")
        adapter.setCompletionHandler {
            completion.fulfill()
        }
        let url = try makePCMTestAudioFile(duration: 3, testCase: self)
        try await adapter.load(url: url)
        try await adapter.play()
        await waitForCurrentTime(adapter, atLeast: 0.05)
        await adapter.pause()

        try await adapter.seek(to: 2.6)

        XCTAssertEqual(adapter.activePlayerCountForTesting, 0)
        XCTAssertTrue(
            adapter.isActivePlayerStoppedForTesting,
            "A paused seek must position the player without starting it"
        )
        let isPlaying = await adapter.isPlaying
        XCTAssertFalse(isPlaying)
        let pausedTime = await adapter.currentTime
        XCTAssertEqual(pausedTime, 2.6, accuracy: 0.001)

        try await adapter.play()
        let resumedTime = await adapter.currentTime
        XCTAssertGreaterThanOrEqual(resumedTime, 2.6 - 0.001)
        XCTAssertEqual(adapter.activePlayerCountForTesting, 1)

        // 0.4 s remain after the target; a restart from the beginning would
        // need the full 3 s before completing.
        await fulfillment(of: [completion], timeout: 1.5)
        await adapter.stop()
    }

    func testPausedSeekBeforeFirstPlayResumesAtTarget() async throws {
        let adapter = try makeInitializedAdapter()
        let url = try makePCMTestAudioFile(duration: 2, testCase: self)
        try await adapter.load(url: url)

        try await adapter.seek(to: 1.2)

        XCTAssertEqual(adapter.activePlayerCountForTesting, 0)
        XCTAssertTrue(adapter.isActivePlayerStoppedForTesting)
        let pausedTime = await adapter.currentTime
        XCTAssertEqual(pausedTime, 1.2, accuracy: 0.001)

        try await adapter.play()
        await waitForCurrentTime(adapter, atLeast: 1.25)
        await adapter.stop()
        let stoppedTime = await adapter.currentTime
        XCTAssertEqual(stoppedTime, 0, accuracy: 0.0001)
    }

    // MARK: - Configuration change recovery

    func testConfigurationRecoveryResumesPlayingSourceFromCapturedPosition() async throws {
        var reportedFailures: [PlaybackHealthEvent.Kind] = []
        let adapter = AudioKitEngineAdapter(configurationRecoveryFailureHandler: { kind, _ in
            reportedFailures.append(kind)
        })
        XCTAssertTrue(adapter.isInitialized, "AudioKit engine should initialize in the standard test environment")
        guard adapter.isInitialized else { return }
        let url = try makePCMTestAudioFile(duration: 3, testCase: self)
        try await adapter.load(url: url)
        try await adapter.play()
        await waitForCurrentTime(adapter, atLeast: 0.1)
        let observedTime = await adapter.currentTime

        adapter.stopEngineForTesting()
        adapter.captureConfigurationChangeTransport()
        adapter.recoverAfterConfigurationChange()

        XCTAssertTrue(adapter.isEngineRunningForTesting)
        XCTAssertEqual(adapter.activePlayerCountForTesting, 1)
        let isPlaying = await adapter.isPlaying
        XCTAssertTrue(isPlaying)
        let recoveredTime = await adapter.currentTime
        XCTAssertGreaterThanOrEqual(
            recoveredTime,
            observedTime - 0.001,
            "Recovery must resume at the captured position, not the track start"
        )
        XCTAssertTrue(reportedFailures.isEmpty)
        await adapter.stop()
    }

    func testConfigurationRecoveryKeepsPausedSourcePaused() async throws {
        let adapter = try makeInitializedAdapter()
        let url = try makePCMTestAudioFile(duration: 3, testCase: self)
        try await adapter.load(url: url)
        try await adapter.play()
        await waitForCurrentTime(adapter, atLeast: 0.1)
        await adapter.pause()
        let pausedTime = await adapter.currentTime

        adapter.stopEngineForTesting()
        adapter.captureConfigurationChangeTransport()
        adapter.recoverAfterConfigurationChange()

        XCTAssertTrue(adapter.isEngineRunningForTesting)
        XCTAssertEqual(adapter.activePlayerCountForTesting, 0)
        let isPlaying = await adapter.isPlaying
        XCTAssertFalse(isPlaying)
        let recoveredTime = await adapter.currentTime
        XCTAssertEqual(recoveredTime, pausedTime, accuracy: 0.001)

        try await adapter.play()
        XCTAssertEqual(adapter.activePlayerCountForTesting, 1)
        let resumedTime = await adapter.currentTime
        XCTAssertGreaterThanOrEqual(resumedTime, pausedTime - 0.001)
        await adapter.stop()
    }

    func testPauseBetweenConfigurationChangeAndRecoveryIsNotResumed() async throws {
        let adapter = try makeInitializedAdapter()
        let url = try makePCMTestAudioFile(duration: 3, testCase: self)
        try await adapter.load(url: url)
        try await adapter.play()
        await waitForCurrentTime(adapter, atLeast: 0.1)
        let observedTime = await adapter.currentTime

        adapter.stopEngineForTesting()
        adapter.captureConfigurationChangeTransport()
        // Route loss typically pauses playback inside the debounce window.
        await adapter.pause()
        adapter.recoverAfterConfigurationChange()

        XCTAssertEqual(adapter.activePlayerCountForTesting, 0)
        let isPlaying = await adapter.isPlaying
        XCTAssertFalse(isPlaying)
        let recoveredTime = await adapter.currentTime
        XCTAssertGreaterThanOrEqual(recoveredTime, observedTime - 0.001)
        await adapter.stop()
    }

    func testPlayBeforeDebouncedRecoveryRebuildsFromCapturedPosition() async throws {
        let adapter = try makeInitializedAdapter()
        let url = try makePCMTestAudioFile(duration: 3, testCase: self)
        try await adapter.load(url: url)
        try await adapter.play()
        await waitForCurrentTime(adapter, atLeast: 0.1)
        await adapter.pause()
        let pausedTime = await adapter.currentTime

        adapter.stopEngineForTesting()
        adapter.captureConfigurationChangeTransport()
        try await adapter.play()

        XCTAssertTrue(adapter.isEngineRunningForTesting)
        XCTAssertEqual(adapter.activePlayerCountForTesting, 1)
        let resumedTime = await adapter.currentTime
        XCTAssertGreaterThanOrEqual(resumedTime, pausedTime - 0.001)

        // The rebuild already ran; a late debounced call must not disturb it.
        adapter.recoverAfterConfigurationChange()
        XCTAssertEqual(adapter.activePlayerCountForTesting, 1)
        let isPlaying = await adapter.isPlaying
        XCTAssertTrue(isPlaying)
        await adapter.stop()
    }

    func testEngineStopDoesNotDeliverCompletionAndRecoveryCompletesOnce() async throws {
        let adapter = try makeInitializedAdapter()
        var completionCount = 0
        let spuriousCompletion = expectation(description: "Engine stop is not a natural finish")
        spuriousCompletion.isInverted = true
        adapter.setCompletionHandler {
            completionCount += 1
            spuriousCompletion.fulfill()
        }
        let url = try makePCMTestAudioFile(duration: 0.4, testCase: self)
        try await adapter.load(url: url)
        try await adapter.play()
        await waitForCurrentTime(adapter, atLeast: 0.05)

        adapter.stopEngineForTesting()
        await fulfillment(of: [spuriousCompletion], timeout: 0.6)
        XCTAssertEqual(completionCount, 0)

        let naturalCompletion = expectation(description: "Recovered playback completes once")
        let duplicateCompletion = expectation(description: "Recovered playback does not complete twice")
        duplicateCompletion.isInverted = true
        adapter.setCompletionHandler {
            completionCount += 1
            if completionCount == 1 {
                naturalCompletion.fulfill()
            } else {
                duplicateCompletion.fulfill()
            }
        }
        adapter.captureConfigurationChangeTransport()
        adapter.recoverAfterConfigurationChange()

        await fulfillment(of: [naturalCompletion], timeout: 1.5)
        await fulfillment(of: [duplicateCompletion], timeout: 0.1)
        XCTAssertEqual(completionCount, 1)
    }

    private func makeInitializedAdapter() throws -> AudioKitEngineAdapter {
        let adapter = AudioKitEngineAdapter()
        XCTAssertTrue(adapter.isInitialized, "AudioKit engine should initialize in the standard test environment")
        guard adapter.isInitialized else {
            throw AudioError.engineInitializationFailed(
                reason: "AudioKit unavailable in the standard test environment"
            )
        }
        return adapter
    }

    private func waitForCurrentTime(
        _ adapter: AudioKitEngineAdapter,
        atLeast target: TimeInterval
    ) async {
        for _ in 0 ..< 300 {
            if await adapter.currentTime >= target {
                return
            }
            try? await Task.sleep(for: .milliseconds(5))
        }
        XCTFail("AudioKit adapter did not render to \(target) seconds in time")
    }

    private func makeCrossfadeHarness(
        clock: ControlledTestClock
    ) throws -> AudioKitEngineAdapter {
        let adapter = AudioKitEngineAdapter()
        XCTAssertTrue(
            adapter.isInitialized,
            "AudioKit engine should initialize in the standard test environment"
        )
        guard adapter.isInitialized else {
            throw AudioError.engineInitializationFailed(
                reason: "AudioKit unavailable in the standard test environment"
            )
        }
        adapter.setCrossfadeSleeperForTesting { duration in
            try await clock.sleep(for: duration)
        }
        return adapter
    }

    private func assertCancelled(_ task: Task<Void, Error>) async {
        if case let .failure(error) = await task.result {
            XCTAssertTrue(error is CancellationError)
        } else {
            XCTFail("Cancelled fade must not report target adoption")
        }
    }

    private func makeFLACFixture(base64: String, name: String) throws -> URL {
        let data = try XCTUnwrap(Data(base64Encoded: base64))
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let url = directory.appendingPathComponent(name).appendingPathExtension("flac")
        try data.write(to: url, options: .atomic)
        addTeardownBlock {
            try? FileManager.default.removeItem(at: directory)
        }
        return url
    }
}

@MainActor
private final class AudioKitFadeSleepLog {
    private(set) var durations: [Duration] = []

    func record(_ duration: Duration) {
        durations.append(duration)
    }
}

/// Runs an action from inside the fade sleeper once a given number of fade
/// steps have slept, so the action supersedes a fade already under way.
@MainActor
private final class AudioKitFadeStepInterrupter {
    private let afterSleeps: Int
    private var sleeps = 0

    init(afterSleeps: Int) {
        self.afterSleeps = afterSleeps
    }

    func sleep(_ action: @MainActor () async throws -> Void) async throws {
        sleeps += 1
        guard sleeps == afterSleeps else { return }
        try await action()
    }
}

@MainActor
private final class AudioKitFadeInterrupter {
    private var fired = false

    func interruptOnce(_ action: @MainActor () async throws -> Void) async throws {
        guard !fired else { return }
        fired = true
        try await action()
    }
}
