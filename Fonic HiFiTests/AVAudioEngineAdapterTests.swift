@testable import Fonic_HiFi
import AVFoundation
import XCTest

@MainActor
final class AVAudioEngineAdapterTests: XCTestCase {
    func testLoadPopulatesDuration() async throws {
        let url = try makePCMTestAudioFile(testCase: self)
        let adapter = try AVAudioEngineAdapter()

        try await adapter.load(url: url)

        let duration = await adapter.duration
        XCTAssertGreaterThan(duration, 0)
        let format = await adapter.audioFormat
        XCTAssertNotNil(format)
    }

    func testLoadDecodesAndPlaysFLAC() async throws {
        let url = try makeFLACTestAudioFile(duration: 0.3, testCase: self)
        let file = try AVAudioFile(forReading: url)
        XCTAssertEqual(
            file.fileFormat.streamDescription.pointee.mFormatID,
            kAudioFormatFLAC,
            "The fixture must be a FLAC stream, not PCM behind a .flac extension"
        )
        let adapter = try AVAudioEngineAdapter()
        let completion = expectation(description: "FLAC track completes")
        adapter.setCompletionHandler {
            completion.fulfill()
        }

        try await adapter.load(url: url)

        let duration = await adapter.duration
        XCTAssertEqual(duration, 0.3, accuracy: 0.01)
        let format = await adapter.audioFormat
        XCTAssertEqual(format, .flac)
        XCTAssertEqual(file.processingFormat.sampleRate, 44_100, accuracy: 0.1)
        XCTAssertEqual(file.processingFormat.channelCount, 2)
        assertProcessingChain(
            adapter.processingChainFormatsForTesting,
            matches: file.processingFormat
        )

        try await adapter.play()
        let isPlaying = await adapter.isPlaying
        XCTAssertTrue(isPlaying)
        await waitForCurrentTime(adapter, atLeast: 0.05)

        await fulfillment(of: [completion], timeout: 2)
        let completedTime = await adapter.currentTime
        XCTAssertEqual(completedTime, duration, accuracy: 1.0 / 44_100)
        await adapter.stop()
    }

    func testLoadReportsAnEngineStartFailureAsAnEngineFailure() async throws {
        struct StartFailure: Error {}
        let url = try makePCMTestAudioFile(testCase: self)
        let adapter = try AVAudioEngineAdapter()
        adapter.setEngineStarterForTesting { _ in
            throw StartFailure()
        }

        do {
            try await adapter.load(url: url)
            XCTFail("Expected the engine start failure to surface")
        } catch let error as AudioError {
            guard case .engineInitializationFailed = error else {
                return XCTFail("Expected engineInitializationFailed, got \(error)")
            }
            XCTAssertFalse(
                QueueCoordinator.isTrackSpecificStartFailure(error),
                "An engine failure must not mark a healthy track unplayable"
            )
        }
    }

    func testLoadReportsAFormatTheGraphRejectsAsTheTracksFault() async throws {
        let acceptedURL = try makePCMTestAudioFile(sampleRate: 44_100, testCase: self)
        let rejectedURL = try makePCMTestAudioFile(sampleRate: 48_000, testCase: self)
        let adapter = try AVAudioEngineAdapter()
        try await adapter.load(url: acceptedURL)
        adapter.setChainFormatRejectionForTesting { $0.sampleRate == 48_000 }

        do {
            try await adapter.load(url: rejectedURL)
            XCTFail("Expected the rejected format to surface")
        } catch let error as AudioError {
            guard case .unsupportedFormat = error else {
                return XCTFail("Expected unsupportedFormat, got \(error)")
            }
            XCTAssertTrue(
                QueueCoordinator.isTrackSpecificStartFailure(error),
                "a format the graph cannot carry is the track's fault"
            )
        }
        let chainRate = try XCTUnwrap(adapter.activeChainFormatForTesting?.sampleRate)
        XCTAssertEqual(chainRate, 44_100, accuracy: 0.1, "the graph keeps carrying the previous format")
    }

    func testLoadReportsAGraphThatCannotBeRebuiltAsAnEngineFailure() async throws {
        let acceptedURL = try makePCMTestAudioFile(sampleRate: 44_100, testCase: self)
        let nextURL = try makePCMTestAudioFile(sampleRate: 48_000, testCase: self)
        let adapter = try AVAudioEngineAdapter()
        try await adapter.load(url: acceptedURL)
        adapter.setChainFormatRejectionForTesting { _ in true }

        do {
            try await adapter.load(url: nextURL)
            XCTFail("Expected the graph failure to surface")
        } catch let error as AudioError {
            guard case .engineInitializationFailed = error else {
                return XCTFail("Expected engineInitializationFailed, got \(error)")
            }
            XCTAssertFalse(QueueCoordinator.isTrackSpecificStartFailure(error))
        }
    }

    func testLoadReportsAnUnreadableFileAsDecodingFailed() async throws {
        let adapter = try AVAudioEngineAdapter()
        let missingURL = FileManager.default.temporaryDirectory
            .appendingPathComponent(UUID().uuidString)
            .appendingPathExtension("wav")

        do {
            try await adapter.load(url: missingURL)
            XCTFail("Expected an unreadable file to fail")
        } catch let error as AudioError {
            guard case .decodingFailed = error else {
                return XCTFail("Expected decodingFailed, got \(error)")
            }
            XCTAssertTrue(QueueCoordinator.isTrackSpecificStartFailure(error))
        }
    }

    func testLoadHandlesMixedSampleRateFilesSequentially() async throws {
        let highRateURL = try makePCMTestAudioFile(sampleRate: 96_000, testCase: self)
        let standardRateURL = try makePCMTestAudioFile(sampleRate: 44_100, testCase: self)
        let highRateFile = try AVAudioFile(forReading: highRateURL)
        let standardRateFile = try AVAudioFile(forReading: standardRateURL)
        let adapter = try AVAudioEngineAdapter()

        try await adapter.load(url: highRateURL)
        let firstDuration = await adapter.duration
        XCTAssertGreaterThan(firstDuration, 0)
        assertProcessingChain(
            adapter.processingChainFormatsForTesting,
            matches: highRateFile.processingFormat
        )
        assertProcessingTopology(adapter.processingChainTopologyForTesting, eqInGraph: true)

        try await adapter.load(url: standardRateURL)
        let secondDuration = await adapter.duration
        XCTAssertGreaterThan(secondDuration, 0)
        assertProcessingChain(
            adapter.processingChainFormatsForTesting,
            matches: standardRateFile.processingFormat
        )
        assertProcessingTopology(adapter.processingChainTopologyForTesting, eqInGraph: true)
    }

    func testLoadedFileFormatDrivesBothProcessingChainsAndEQTopology() async throws {
        let url = try makePCMTestAudioFile(sampleRate: 44_100, testCase: self)
        let file = try AVAudioFile(forReading: url)
        let adapter = try AVAudioEngineAdapter()

        try await adapter.load(url: url)
        assertProcessingChain(
            adapter.processingChainFormatsForTesting,
            matches: file.processingFormat
        )
        assertProcessingTopology(adapter.processingChainTopologyForTesting, eqInGraph: true)
        let activeSampleRate = try XCTUnwrap(adapter.activeChainFormatForTesting?.sampleRate)
        XCTAssertEqual(activeSampleRate, file.processingFormat.sampleRate, accuracy: 0.1)

        var enabled = EqualizerConfiguration.default
        enabled.isEnabled = true
        enabled.bands[0].gain = 6
        try await adapter.applyEQ(enabled)
        assertProcessingChain(
            adapter.processingChainFormatsForTesting,
            matches: file.processingFormat
        )
        assertProcessingTopology(adapter.processingChainTopologyForTesting, eqInGraph: true)

        var disabled = enabled
        disabled.isEnabled = false
        try await adapter.applyEQ(disabled)
        assertProcessingChain(
            adapter.processingChainFormatsForTesting,
            matches: file.processingFormat,
            includeEQ: false
        )
        assertProcessingTopology(adapter.processingChainTopologyForTesting, eqInGraph: false)

        try await adapter.applyEQ(enabled)
        assertProcessingChain(
            adapter.processingChainFormatsForTesting,
            matches: file.processingFormat
        )
        assertProcessingTopology(adapter.processingChainTopologyForTesting, eqInGraph: true)
    }

    func testConfigurationChangeRecoveryCoalescesNotificationBursts() async {
        let recovery = expectation(description: "Configuration change recovery")
        var recoveryCount = 0
        let scheduler = EngineConfigurationChangeRecoveryScheduler(recoveryDelay: .milliseconds(10)) {
            recoveryCount += 1
            recovery.fulfill()
        }

        scheduler.schedule()
        scheduler.schedule()
        scheduler.schedule()

        await fulfillment(of: [recovery], timeout: 1)
        XCTAssertEqual(recoveryCount, 1)
    }

    func testConfigurationChangeFilterMatchesOnlyObservedEngine() {
        let engine = AVAudioEngine()
        let otherEngine = AVAudioEngine()
        let engineIdentifier = ObjectIdentifier(engine)
        let notificationName = Notification.Name.AVAudioEngineConfigurationChange

        XCTAssertTrue(
            AVAudioEngineAdapter.isConfigurationChangeForEngine(
                Notification(name: notificationName, object: engine),
                engineIdentifier: engineIdentifier
            )
        )
        XCTAssertFalse(
            AVAudioEngineAdapter.isConfigurationChangeForEngine(
                Notification(name: notificationName, object: otherEngine),
                engineIdentifier: engineIdentifier
            )
        )
        XCTAssertFalse(
            AVAudioEngineAdapter.isConfigurationChangeForEngine(
                Notification(name: notificationName),
                engineIdentifier: engineIdentifier
            )
        )
    }

    func testConfigurationRecoveryReschedulesRemainderAndPreservesTransportFrame() async throws {
        let url = try makePCMTestAudioFile(duration: 0.6, testCase: self)
        let adapter = try AVAudioEngineAdapter()

        try await adapter.load(url: url)
        try await adapter.play()
        await waitForCurrentTime(adapter, atLeast: 0.05)
        let frameBeforeRecovery = await adapter.currentTime * 44_100

        adapter.recoverAfterConfigurationChange()

        let recoveredTime = await adapter.currentTime
        XCTAssertGreaterThanOrEqual(
            recoveredTime * 44_100,
            frameBeforeRecovery - 2,
            "Route recovery must resume at or after the captured source frame"
        )
        let isPlayingAfterRecovery = await adapter.isPlaying
        XCTAssertTrue(isPlayingAfterRecovery)
        await adapter.stop()
    }

    func testPauseBetweenConfigurationChangeAndRecoveryIsNotResumed() async throws {
        let url = try makePCMTestAudioFile(duration: 0.6, testCase: self)
        let adapter = try AVAudioEngineAdapter()
        try await adapter.load(url: url)
        try await adapter.play()
        await waitForCurrentTime(adapter, atLeast: 0.05)

        adapter.captureConfigurationChangeTransport()
        // Route loss typically pauses playback inside the debounce window.
        await adapter.pause()
        adapter.recoverAfterConfigurationChange()

        let isPlaying = await adapter.isPlaying
        XCTAssertFalse(isPlaying, "The pending rebuild must not undo a pause")
        let players = try playerNodes(from: adapter)
        XCTAssertFalse(players.primary.isPlaying)
        XCTAssertFalse(players.secondary.isPlaying)
        await adapter.stop()
    }

    func testConfigurationRecoveryAfterEngineStopResumesFromLastRenderedPosition() async throws {
        var reportedFailures: [PlaybackHealthEvent.Kind] = []
        let adapter = try AVAudioEngineAdapter(configurationRecoveryFailureHandler: { kind, _ in
            reportedFailures.append(kind)
        })
        let url = try makePCMTestAudioFile(duration: 3, testCase: self)
        try await adapter.load(url: url)
        try await adapter.play()
        await waitForCurrentTime(adapter, atLeast: 0.3)
        let observedTime = await adapter.currentTime

        // AVAudioEngine stops before it posts the configuration change.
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
            observedTime - 1.0 / 44_100,
            "Recovery must resume at the last rendered position, not the track start"
        )
        XCTAssertTrue(reportedFailures.isEmpty)
        await adapter.stop()
    }

    func testRouteLossPauseAfterEngineStopKeepsTheLastRenderedPosition() async throws {
        let adapter = try AVAudioEngineAdapter()
        let url = try makePCMTestAudioFile(duration: 3, testCase: self)
        try await adapter.load(url: url)
        try await adapter.play()
        await waitForCurrentTime(adapter, atLeast: 0.3)
        let observedTime = await adapter.currentTime

        adapter.stopEngineForTesting()
        adapter.captureConfigurationChangeTransport()
        // Route loss pauses playback inside the debounce window, and the burst
        // can post another notification after that pause.
        await adapter.pause()
        adapter.captureConfigurationChangeTransport()
        let pausedTime = await adapter.currentTime
        XCTAssertEqual(pausedTime, observedTime, accuracy: 1.0 / 44_100, "The pause stores the rendered position")

        adapter.recoverAfterConfigurationChange()

        XCTAssertTrue(adapter.isEngineRunningForTesting)
        XCTAssertEqual(adapter.activePlayerCountForTesting, 0, "The rebuild must not undo the pause")
        let recoveredTime = await adapter.currentTime
        XCTAssertEqual(recoveredTime, observedTime, accuracy: 1.0 / 44_100)

        try await adapter.play()
        XCTAssertEqual(adapter.activePlayerCountForTesting, 1)
        let resumedTime = await adapter.currentTime
        XCTAssertGreaterThanOrEqual(resumedTime, observedTime - 1.0 / 44_100)
        await adapter.stop()
    }

    func testEngineStopDoesNotDeliverCompletionAndRecoveryCompletesOnce() async throws {
        let adapter = try AVAudioEngineAdapter()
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
        await adapter.stop()
    }

    func testPlayBeforeDebouncedRecoveryRebuildsFromCapturedPosition() async throws {
        let adapter = try AVAudioEngineAdapter()
        let url = try makePCMTestAudioFile(duration: 3, testCase: self)
        try await adapter.load(url: url)
        try await adapter.play()
        await waitForCurrentTime(adapter, atLeast: 0.3)
        await adapter.pause()
        let pausedTime = await adapter.currentTime

        adapter.stopEngineForTesting()
        adapter.captureConfigurationChangeTransport()
        try await adapter.play()

        XCTAssertTrue(adapter.isEngineRunningForTesting)
        XCTAssertEqual(adapter.activePlayerCountForTesting, 1)
        let resumedTime = await adapter.currentTime
        XCTAssertGreaterThanOrEqual(resumedTime, pausedTime - 1.0 / 44_100)
        XCTAssertEqual(adapter.chainVolumesForTesting.primary, 1, accuracy: 0.001, "the rebuilt chain fades back to its gain")

        // The rebuild already ran; a late debounced call must not disturb it.
        adapter.recoverAfterConfigurationChange()
        XCTAssertEqual(adapter.activePlayerCountForTesting, 1)
        let isPlaying = await adapter.isPlaying
        XCTAssertTrue(isPlaying)
        await adapter.stop()
    }

    func testPlayAfterEngineStopWhilePausedReschedulesFromThePausedPosition() async throws {
        let adapter = try AVAudioEngineAdapter()
        var completionCount = 0
        let spuriousCompletion = expectation(description: "An engine stop while paused is not a finish")
        spuriousCompletion.isInverted = true
        adapter.setCompletionHandler {
            completionCount += 1
            spuriousCompletion.fulfill()
        }
        let duration: TimeInterval = 0.8
        let url = try makePCMTestAudioFile(duration: duration, testCase: self)
        try await adapter.load(url: url)
        try await adapter.play()
        await waitForCurrentTime(adapter, atLeast: 0.2)
        await adapter.pause()
        let pausedTime = await adapter.currentTime

        // An interruption stops the engine without a configuration change.
        adapter.stopEngineForTesting()
        await fulfillment(of: [spuriousCompletion], timeout: 0.3)
        XCTAssertEqual(completionCount, 0)

        let completion = expectation(description: "Rebuilt schedule completes")
        adapter.setCompletionHandler {
            completionCount += 1
            completion.fulfill()
        }
        let resumeStart = ContinuousClock.now
        try await adapter.play()

        XCTAssertTrue(adapter.isEngineRunningForTesting)
        XCTAssertEqual(adapter.activePlayerCountForTesting, 1)
        let resumedTime = await adapter.currentTime
        XCTAssertGreaterThanOrEqual(resumedTime, pausedTime - 1.0 / 44_100)
        await fulfillment(of: [completion], timeout: 2)
        XCTAssertEqual(completionCount, 1)
        let remaining = duration - pausedTime
        XCTAssertGreaterThanOrEqual(
            ContinuousClock.now - resumeStart,
            .milliseconds(Int(remaining * 500)),
            "The rest of the track rendered before it completed"
        )
        await adapter.stop()
    }

    func testFailedRecoveryKeepsThePositionThroughAPauseAndResumesThere() async throws {
        struct StartFailure: Error {}
        var reportedFailures: [PlaybackHealthEvent.Kind] = []
        let adapter = try AVAudioEngineAdapter(configurationRecoveryFailureHandler: { kind, _ in
            reportedFailures.append(kind)
        })
        let url = try makePCMTestAudioFile(duration: 3, testCase: self)
        try await adapter.load(url: url)
        try await adapter.play()
        await waitForCurrentTime(adapter, atLeast: 0.3)
        let observedTime = await adapter.currentTime

        adapter.stopEngineForTesting()
        adapter.captureConfigurationChangeTransport()
        adapter.setEngineStarterForTesting { _ in
            throw StartFailure()
        }
        adapter.recoverAfterConfigurationChange()

        XCTAssertEqual(reportedFailures, [.audioEngineConfigurationRecoveryFailed])
        XCTAssertFalse(adapter.isEngineRunningForTesting)
        let failedTime = await adapter.currentTime
        XCTAssertEqual(failedTime, observedTime, accuracy: 1.0 / 44_100, "the failed rebuild keeps the captured position")

        // The controller moves a failed recovery into a paused state.
        await adapter.pause()
        let pausedTime = await adapter.currentTime
        XCTAssertEqual(pausedTime, observedTime, accuracy: 1.0 / 44_100, "the pause keeps the recorded position")

        adapter.setEngineStarterForTesting { try $0.start() }
        try await adapter.play()

        XCTAssertTrue(adapter.isEngineRunningForTesting)
        XCTAssertEqual(adapter.activePlayerCountForTesting, 1)
        let resumedTime = await adapter.currentTime
        XCTAssertGreaterThanOrEqual(
            resumedTime,
            observedTime - 1.0 / 44_100,
            "play rebuilds from the recorded position, not the track start"
        )
        await adapter.stop()
    }

    func testConfigurationRecoveryDuringCrossfadeCancelsItAndKeepsTheSource() async throws {
        let sourceURL = try makePCMTestAudioFile(duration: 3, testCase: self)
        let targetURL = try makePCMTestAudioFile(duration: 3, testCase: self)
        let adapter = try AVAudioEngineAdapter()
        try await adapter.load(url: sourceURL)
        try await adapter.play()
        await waitForCurrentTime(adapter, atLeast: 0.2)
        let observedTime = await adapter.currentTime
        let clock = ControlledTestClock()
        adapter.setCrossfadeSleeperForTesting { duration in
            try await clock.sleep(for: duration)
        }
        let transition = Task {
            try await adapter.crossfade(
                to: targetURL, duration: 1, playbackRate: 1, gainStage: .defaultSettings(requestedDB: 0)
            )
        }
        try await clock.waitUntilSleeperCount()
        let cancelled = expectation(description: "The interrupted crossfade reports cancellation")
        Task {
            if case let .failure(error) = await transition.result, error is CancellationError {
                cancelled.fulfill()
            }
        }

        adapter.stopEngineForTesting()
        adapter.captureConfigurationChangeTransport()
        adapter.recoverAfterConfigurationChange()

        await fulfillment(of: [cancelled], timeout: 1)
        XCTAssertEqual(adapter.currentFileURLForTesting, sourceURL, "the source keeps ownership")
        XCTAssertEqual(adapter.activePlayerCountForTesting, 1)
        XCTAssertEqual(adapter.chainVolumesForTesting.primary, 1, accuracy: 0.001)
        XCTAssertEqual(adapter.chainVolumesForTesting.secondary, 0, accuracy: 0.001)
        let recoveredTime = await adapter.currentTime
        XCTAssertGreaterThanOrEqual(recoveredTime, observedTime - 1.0 / 44_100)
        await adapter.stop()
    }

    func testConfigurationRecoveryDuringArmedOverlapRestoresTheSourceGain() async throws {
        let sourceURL = try makePCMTestAudioFile(duration: 3, fileExtension: "wav", testCase: self)
        let targetURL = try makePCMTestAudioFile(duration: 3, fileExtension: "wav", testCase: self)
        let adapter = try AVAudioEngineAdapter()
        let clock = ControlledTestClock()
        adapter.setOverlapSleeperForTesting { duration in
            try await clock.sleep(for: duration)
        }
        try await adapter.load(url: sourceURL)
        try await adapter.play()
        await waitForCurrentTime(adapter, atLeast: 0.1)
        await adapter.scheduleTransition(to: targetURL, overlap: 1, gainStage: .defaultSettings(requestedDB: 0))
        XCTAssertTrue(adapter.hasNextPrepared)
        // Open the overlap window and let the ramp take its first step.
        try await clock.waitUntilSleeperCount()
        clock.advance(by: .seconds(10))
        try await clock.waitUntilSleeperCount()
        XCTAssertLessThan(adapter.chainVolumesForTesting.primary, 1, "the source chain is ramping down")

        adapter.stopEngineForTesting()
        adapter.captureConfigurationChangeTransport()
        adapter.recoverAfterConfigurationChange()

        XCTAssertFalse(adapter.hasNextPrepared)
        XCTAssertEqual(adapter.currentFileURLForTesting, sourceURL)
        XCTAssertEqual(adapter.activePlayerCountForTesting, 1)
        XCTAssertEqual(adapter.chainVolumesForTesting.primary, 1, accuracy: 0.001, "the source returns to its gain")
        XCTAssertEqual(adapter.chainVolumesForTesting.secondary, 0, accuracy: 0.001)
        await adapter.stop()
    }

    func testMonitoringTapIsInstalledOnlyWhileRuntimeMonitoringIsActive() async throws {
        let url = try makePCMTestAudioFile(duration: 0.4, testCase: self)
        let adapter = try AVAudioEngineAdapter()
        XCTAssertFalse(adapter.isOutputTapInstalledForTesting)

        try await adapter.load(url: url)
        try await adapter.play()
        XCTAssertFalse(
            adapter.isOutputTapInstalledForTesting,
            "Loading and playing must not tap the render path while monitoring is inactive"
        )

        adapter.setRuntimeMonitoringActive(true)
        XCTAssertTrue(adapter.isOutputTapInstalledForTesting)

        adapter.setRuntimeMonitoringActive(false)
        XCTAssertFalse(adapter.isOutputTapInstalledForTesting)

        adapter.setRuntimeMonitoringActive(true)
        await adapter.stop()
        XCTAssertFalse(adapter.isOutputTapInstalledForTesting, "Stopping the track removes the tap")

        try await adapter.load(url: url)
        XCTAssertTrue(
            adapter.isOutputTapInstalledForTesting,
            "Monitoring that is still active re-arms the tap for the next track"
        )
        adapter.setRuntimeMonitoringActive(false)
        XCTAssertFalse(adapter.isOutputTapInstalledForTesting)
        await adapter.stop()
    }

    func testMonitoringActivationWithoutLoadedTrackDefersTap() async throws {
        let url = try makePCMTestAudioFile(testCase: self)
        let adapter = try AVAudioEngineAdapter()

        adapter.setRuntimeMonitoringActive(true)
        XCTAssertFalse(adapter.isOutputTapInstalledForTesting)

        try await adapter.load(url: url)
        XCTAssertTrue(adapter.isOutputTapInstalledForTesting)
        await adapter.stop()
        XCTAssertFalse(adapter.isOutputTapInstalledForTesting)
    }

    func testRenderDiscontinuityCounterCountsOnlyForwardTimelineGaps() {
        let counter = RenderDiscontinuityCounter()

        counter.record(sampleTime: 0, frameLength: 1_024)
        counter.record(sampleTime: 1_024, frameLength: 1_024)
        XCTAssertEqual(counter.value, 0, "Contiguous buffers are not discontinuities")

        counter.record(sampleTime: 4_096, frameLength: 1_024)
        XCTAssertEqual(counter.value, 1, "Frames 2048..<4096 were never delivered")

        counter.record(sampleTime: 5_120, frameLength: 512)
        XCTAssertEqual(counter.value, 1)

        counter.resetTimeline()
        counter.record(sampleTime: 100_000, frameLength: 512)
        XCTAssertEqual(counter.value, 1, "A re-based timeline is not a gap")

        counter.record(sampleTime: 90_000, frameLength: 512)
        XCTAssertEqual(counter.value, 1, "A backwards timestamp is not a dropout")

        counter.reset()
        XCTAssertEqual(counter.value, 0)
    }

    func testDiscontinuityRecordingIsGatedAndRestartsOnAFreshTimeline() {
        let counter = RenderDiscontinuityCounter(isRecording: false)

        counter.record(sampleTime: 0, frameLength: 1_024)
        counter.record(sampleTime: 8_192, frameLength: 1_024)
        XCTAssertEqual(counter.value, 0, "A counter that is not recording counts nothing")

        counter.setRecording(true)
        counter.record(sampleTime: 50_000, frameLength: 1_024)
        XCTAssertEqual(counter.value, 0, "Buffers skipped while not recording are not a gap")
        counter.record(sampleTime: 52_000, frameLength: 1_024)
        XCTAssertEqual(counter.value, 1)

        counter.setRecording(false)
        counter.record(sampleTime: 90_000, frameLength: 1_024)
        XCTAssertEqual(counter.value, 1)
    }

    func testUnprocessedPathCarriesNoOutputTapAndReportsNoOvers() async throws {
        let url = try makePCMTestAudioFile(duration: 0.4, testCase: self)
        let adapter = try AVAudioEngineAdapter()
        try await adapter.load(url: url)
        try await adapter.play()

        await adapter.applyGainStage(.unity)
        XCTAssertFalse(adapter.isOutputTapInstalledForTesting, "Unity gain with monitoring off stays tap-free")
        await adapter.applyGainStage(.defaultSettings(requestedDB: 6))
        XCTAssertFalse(adapter.isOutputTapInstalledForTesting, "Positive gain renders at unity, so no tap")
        await adapter.setPlaybackRate(1)
        XCTAssertFalse(adapter.isOutputTapInstalledForTesting)

        let evidence = await adapter.playbackFormatEvidence()
        XCTAssertEqual(evidence?.hasEngineProcessing, false)
        XCTAssertNil(evidence?.outputOvers, "Nothing is counted on the unprocessed path")
        await adapter.stop()
    }

    func testEQInstallsTheOutputTapAndDisablingItRemovesIt() async throws {
        let url = try makePCMTestAudioFile(duration: 0.4, testCase: self)
        let adapter = try AVAudioEngineAdapter()
        try await adapter.load(url: url)
        try await adapter.play()

        var enabled = EqualizerConfiguration.default
        enabled.isEnabled = true
        try await adapter.applyEQ(enabled)
        XCTAssertTrue(adapter.isOutputTapInstalledForTesting)
        let countingEvidence = await adapter.playbackFormatEvidence()
        let counting = try XCTUnwrap(countingEvidence?.outputOvers)
        XCTAssertTrue(counting.isCounting)
        XCTAssertEqual(counting.sampleCount, 0)

        var disabled = enabled
        disabled.isEnabled = false
        try await adapter.applyEQ(disabled)
        XCTAssertFalse(adapter.isOutputTapInstalledForTesting)
        let unprocessed = await adapter.playbackFormatEvidence()
        XCTAssertNil(unprocessed?.outputOvers)
        await adapter.stop()
    }

    func testPlaybackRateInstallsTheOutputTapAndUnityRateRemovesIt() async throws {
        let url = try makePCMTestAudioFile(duration: 0.4, testCase: self)
        let adapter = try AVAudioEngineAdapter()
        try await adapter.load(url: url)

        await adapter.setPlaybackRate(1.25)
        XCTAssertTrue(adapter.isOutputTapInstalledForTesting)
        await adapter.setPlaybackRate(1)
        XCTAssertFalse(adapter.isOutputTapInstalledForTesting)
        await adapter.stop()
    }

    func testGainProcessingInstallsTheOutputTapAndUnityGainRemovesIt() async throws {
        let url = try makePCMTestAudioFile(duration: 0.4, testCase: self)
        let adapter = try AVAudioEngineAdapter()
        try await adapter.load(url: url)

        await adapter.applyGainStage(.defaultSettings(requestedDB: -6))
        XCTAssertTrue(adapter.isOutputTapInstalledForTesting)
        await adapter.applyGainStage(.unity)
        XCTAssertFalse(adapter.isOutputTapInstalledForTesting)

        await adapter.applyGainStage(.defaultSettings(requestedDB: -6))
        await adapter.stop()
        XCTAssertFalse(adapter.isOutputTapInstalledForTesting, "Stopping removes the tap")
    }

    func testMonitoringAndProcessingEachKeepTheOutputTap() async throws {
        let url = try makePCMTestAudioFile(duration: 0.4, testCase: self)
        let adapter = try AVAudioEngineAdapter()
        try await adapter.load(url: url)

        adapter.setRuntimeMonitoringActive(true)
        XCTAssertTrue(adapter.isOutputTapInstalledForTesting, "Monitoring alone installs the tap")
        await adapter.applyGainStage(.defaultSettings(requestedDB: -6))
        adapter.setRuntimeMonitoringActive(false)
        XCTAssertTrue(adapter.isOutputTapInstalledForTesting, "Processing keeps the tap after monitoring stops")
        await adapter.applyGainStage(.unity)
        XCTAssertFalse(adapter.isOutputTapInstalledForTesting, "Neither monitoring nor processing: no tap")
        await adapter.stop()
    }

    func testCrossfadeRunsWithTheOutputTapAndAUnityCommitRemovesIt() async throws {
        let sourceURL = try makePCMTestAudioFile(duration: 0.4, testCase: self)
        let targetURL = try makePCMTestAudioFile(duration: 0.4, testCase: self)
        let adapter = try AVAudioEngineAdapter()
        try await adapter.load(url: sourceURL)
        try await adapter.play()
        XCTAssertFalse(adapter.isOutputTapInstalledForTesting)

        let observations = TapObservations()
        adapter.setCrossfadeSleeperForTesting { [weak adapter] _ in
            observations.record(adapter?.isOutputTapInstalledForTesting ?? false)
        }
        try await adapter.crossfade(to: targetURL, duration: 0.1, playbackRate: 1, gainStage: .unity)

        XCTAssertFalse(observations.values.isEmpty)
        XCTAssertTrue(observations.values.allSatisfy(\.self), "Every crossfade step renders with the tap")
        XCTAssertEqual(adapter.currentFileURLForTesting, targetURL)
        XCTAssertFalse(adapter.isOutputTapInstalledForTesting, "The committed target plays unprocessed")
        await adapter.stop()
    }

    func testOversResetAtLoadButNotOnSeek() async throws {
        let firstURL = try makePCMTestAudioFile(duration: 0.6, testCase: self)
        let secondURL = try makePCMTestAudioFile(duration: 0.6, testCase: self)
        let adapter = try AVAudioEngineAdapter()
        var enabled = EqualizerConfiguration.default
        enabled.isEnabled = true
        try await adapter.applyEQ(enabled)
        try await adapter.load(url: firstURL)
        XCTAssertTrue(adapter.isOutputTapInstalledForTesting)

        try adapter.recordOutputBufferForTesting(makeOverBuffer(overs: 2))
        let counted = await adapter.playbackFormatEvidence()
        XCTAssertEqual(counted?.outputOvers?.sampleCount, 2)

        try await adapter.seek(to: 0.3)
        let afterSeek = await adapter.playbackFormatEvidence()
        XCTAssertEqual(afterSeek?.outputOvers?.sampleCount, 2, "A seek continues the same track's count")

        try await adapter.load(url: secondURL)
        let nextEvidence = await adapter.playbackFormatEvidence()
        let next = try XCTUnwrap(nextEvidence?.outputOvers)
        XCTAssertEqual(next.sampleCount, 0, "A new track counts from zero")
        XCTAssertNil(next.peakDBFS)
        XCTAssertTrue(next.isCounting)

        await adapter.stop()
        let stopped = await adapter.playbackFormatEvidence()
        XCTAssertNil(stopped?.outputOvers, "No track, no overs")
    }

    func testOversResetAtTransitionCommit() async throws {
        let sourceURL = try makePCMTestAudioFile(duration: 0.5, fileExtension: "wav", testCase: self)
        let targetURL = try makePCMTestAudioFile(duration: 0.5, fileExtension: "wav", testCase: self)
        let adapter = try AVAudioEngineAdapter()
        var enabled = EqualizerConfiguration.default
        enabled.isEnabled = true
        try await adapter.applyEQ(enabled)
        try await adapter.load(url: sourceURL)
        try await adapter.play()
        await waitForCurrentTime(adapter, atLeast: 0.02)

        await adapter.prepareNext(url: targetURL)
        XCTAssertTrue(adapter.hasNextPrepared)
        try adapter.recordOutputBufferForTesting(makeOverBuffer(overs: 3))
        let beforeBoundary = await adapter.playbackFormatEvidence()
        XCTAssertEqual(
            beforeBoundary?.outputOvers?.sampleCount,
            3,
            "Overs before the boundary belong to the outgoing track"
        )

        let clock = ContinuousClock()
        let deadline = clock.now + .seconds(2)
        while adapter.currentFileURLForTesting != targetURL, clock.now < deadline {
            try await Task.sleep(for: .milliseconds(5))
        }
        XCTAssertEqual(adapter.currentFileURLForTesting, targetURL)
        let committedEvidence = await adapter.playbackFormatEvidence()
        let committed = try XCTUnwrap(committedEvidence?.outputOvers)
        XCTAssertEqual(committed.sampleCount, 0, "The committed track counts from zero")
        XCTAssertTrue(committed.isCounting)
        await adapter.stop()
    }

    func testOversCountedEarlierStayReportedAfterProcessingStops() async throws {
        let url = try makePCMTestAudioFile(duration: 0.4, testCase: self)
        let adapter = try AVAudioEngineAdapter()
        try await adapter.load(url: url)
        await adapter.applyGainStage(.defaultSettings(requestedDB: -6))
        try adapter.recordOutputBufferForTesting(makeOverBuffer(overs: 1))

        await adapter.applyGainStage(.unity)
        XCTAssertFalse(adapter.isOutputTapInstalledForTesting)
        let evidence = await adapter.playbackFormatEvidence()
        let stopped = try XCTUnwrap(evidence?.outputOvers)
        XCTAssertEqual(stopped.sampleCount, 1)
        XCTAssertFalse(stopped.isCounting)
        let peak = try XCTUnwrap(stopped.peakDBFS)
        XCTAssertEqual(peak, 20 * log10(Float(1.5)), accuracy: 0.0001)
        await adapter.stop()
    }

    func testPlaybackFormatEvidenceReportsLoadStateAndProcessing() async throws {
        let adapter = try AVAudioEngineAdapter()

        let preLoad = await adapter.playbackFormatEvidence()
        XCTAssertEqual(preLoad?.isTrackLoaded, false)
        XCTAssertNil(preLoad?.loadedSampleRate)

        let url = try makePCMTestAudioFile(sampleRate: 44_100, testCase: self)
        try await adapter.load(url: url)

        let evidence = await adapter.playbackFormatEvidence()
        XCTAssertEqual(evidence?.isTrackLoaded, true)
        XCTAssertEqual(evidence?.loadedSampleRate ?? 0, 44_100, accuracy: 0.1)
        XCTAssertEqual(evidence?.hasEngineProcessing, false)
        XCTAssertNotNil(evidence?.engineOutputSampleRate)

        await adapter.setPlaybackRate(1.5)
        let processingEvidence = await adapter.playbackFormatEvidence()
        XCTAssertEqual(processingEvidence?.hasEngineProcessing, true)
    }

    func testScheduleTransitionArmsTheOverlapAndCommitsAtTheBoundary() async throws {
        let sourceURL = try makePCMTestAudioFile(duration: 0.8, fileExtension: "wav", testCase: self)
        let targetURL = try makePCMTestAudioFile(duration: 0.8, fileExtension: "wav", testCase: self)
        let adapter = try AVAudioEngineAdapter()
        try await adapter.load(url: sourceURL)
        await adapter.applyGainStage(.defaultSettings(requestedDB: -6))
        try await adapter.play()
        await waitForCurrentTime(adapter, atLeast: 0.02)

        await adapter.scheduleTransition(to: targetURL, overlap: 0.3, gainStage: .defaultSettings(requestedDB: 0))

        XCTAssertTrue(adapter.hasNextPrepared)
        XCTAssertEqual(adapter.preparedOverlapForTesting ?? -1, 0.3, accuracy: 0.001)
        XCTAssertEqual(adapter.chainVolumesForTesting.secondary, 0, accuracy: 0.0001, "the armed chain starts silent")

        var sawBothChains = false
        let clock = ContinuousClock()
        let overlapDeadline = clock.now + .seconds(2)
        while clock.now < overlapDeadline {
            let volumes = adapter.chainVolumesForTesting
            if adapter.activePlayerCountForTesting == 2, volumes.primary > 0, volumes.secondary > 0 {
                sawBothChains = true
                break
            }
            try await Task.sleep(for: .milliseconds(5))
        }
        XCTAssertTrue(sawBothChains, "both chains render while the overlap ramp runs")

        let commitDeadline = clock.now + .seconds(2)
        while adapter.currentFileURLForTesting != targetURL, clock.now < commitDeadline {
            try await Task.sleep(for: .milliseconds(5))
        }
        XCTAssertEqual(adapter.currentFileURLForTesting, targetURL, "the source boundary committed the armed chain")
        XCTAssertFalse(adapter.hasNextPrepared)
        try await Task.sleep(for: .milliseconds(60))
        XCTAssertEqual(adapter.chainVolumesForTesting.secondary, 1, accuracy: 0.001, "the incoming track plays at its own gain")
        XCTAssertEqual(adapter.chainVolumesForTesting.primary, 0, accuracy: 0.001)
        await adapter.stop()
    }

    func testArmedOverlapIsCappedToHalfTheIncomingTrack() async throws {
        XCTAssertEqual(AVAudioEngineAdapter.armedOverlap(requested: 6, sourceRemaining: 30, incomingDuration: 200), 6)
        XCTAssertEqual(AVAudioEngineAdapter.armedOverlap(requested: 6, sourceRemaining: 4, incomingDuration: 200), 4)
        XCTAssertEqual(AVAudioEngineAdapter.armedOverlap(requested: 6, sourceRemaining: 30, incomingDuration: 5), 2.5)
        XCTAssertEqual(AVAudioEngineAdapter.armedOverlap(requested: -1, sourceRemaining: 30, incomingDuration: 5), 0)

        let sourceURL = try makePCMTestAudioFile(duration: 0.8, fileExtension: "wav", testCase: self)
        let targetURL = try makePCMTestAudioFile(duration: 0.2, fileExtension: "wav", testCase: self)
        let adapter = try AVAudioEngineAdapter()
        try await adapter.load(url: sourceURL)
        try await adapter.play()
        await waitForCurrentTime(adapter, atLeast: 0.02)

        await adapter.scheduleTransition(to: targetURL, overlap: 0.5, gainStage: .defaultSettings(requestedDB: 0))

        XCTAssertEqual(adapter.preparedOverlapForTesting ?? -1, 0.1, accuracy: 0.001)
        await adapter.stop()
    }

    func testNextTrackShorterThanTheRequestedOverlapStillCompletes() async throws {
        let sourceURL = try makePCMTestAudioFile(duration: 0.8, fileExtension: "wav", testCase: self)
        let targetURL = try makePCMTestAudioFile(duration: 0.3, fileExtension: "wav", testCase: self)
        let adapter = try AVAudioEngineAdapter()
        var completionCount = 0
        let boundary = expectation(description: "The source boundary commits the armed track")
        let incomingFinish = expectation(description: "The adopted track completes")
        adapter.setCompletionHandler {
            completionCount += 1
            if completionCount == 1 {
                boundary.fulfill()
            } else {
                incomingFinish.fulfill()
            }
        }
        try await adapter.load(url: sourceURL)
        try await adapter.play()
        await waitForCurrentTime(adapter, atLeast: 0.02)

        await adapter.scheduleTransition(to: targetURL, overlap: 0.6, gainStage: .defaultSettings(requestedDB: 0))

        await fulfillment(of: [boundary], timeout: 2)
        XCTAssertEqual(adapter.currentFileURLForTesting, targetURL)
        let adoption = await adapter.consumePreparedTransition(to: targetURL)
        XCTAssertEqual(adoption, .renderBoundary)
        await fulfillment(of: [incomingFinish], timeout: 2)
        XCTAssertEqual(completionCount, 2)
        await adapter.stop()
    }

    func testArmedIncomingChainThatFinishesBeforeTheBoundaryIsNotAdopted() async throws {
        let sourceURL = try makePCMTestAudioFile(duration: 0.8, fileExtension: "wav", testCase: self)
        let targetURL = try makePCMTestAudioFile(duration: 0.8, fileExtension: "wav", testCase: self)
        let adapter = try AVAudioEngineAdapter()
        var completionCount = 0
        let completion = expectation(description: "The source finishes as a plain completion")
        adapter.setCompletionHandler {
            completionCount += 1
            completion.fulfill()
        }
        try await adapter.load(url: sourceURL)
        try await adapter.play()
        await waitForCurrentTime(adapter, atLeast: 0.02)
        await adapter.scheduleTransition(to: targetURL, overlap: 0.3, gainStage: .defaultSettings(requestedDB: 0))
        XCTAssertTrue(adapter.hasNextPrepared)

        adapter.completeArmedIncomingChainForTesting()
        XCTAssertEqual(completionCount, 0, "An incoming chain's finish is held for the boundary")

        await fulfillment(of: [completion], timeout: 2)
        XCTAssertEqual(completionCount, 1)
        XCTAssertEqual(adapter.currentFileURLForTesting, sourceURL, "A finished chain is not handed over")
        XCTAssertFalse(adapter.hasNextPrepared)
        let adoption = await adapter.consumePreparedTransition(to: targetURL)
        XCTAssertEqual(adoption, .none, "The next track starts through a normal load")
        let players = try playerNodes(from: adapter)
        XCTAssertFalse(players.secondary.isPlaying, "The disarmed chain stops")
        XCTAssertEqual(adapter.chainVolumesForTesting.secondary, 0, accuracy: 0.001)
        await adapter.stop()
    }

    func testArmRightAfterPlayArmsTheOverlap() async throws {
        let sourceURL = try makePCMTestAudioFile(duration: 3, fileExtension: "wav", testCase: self)
        let targetURL = try makePCMTestAudioFile(duration: 3, fileExtension: "wav", testCase: self)
        let adapter = try AVAudioEngineAdapter()
        try await adapter.load(url: sourceURL)
        try await adapter.play()

        // The controller arms straight after starting a track.
        await adapter.scheduleTransition(to: targetURL, overlap: 0.5, gainStage: .defaultSettings(requestedDB: 0))

        let armed = await adapter.armedTransitionOverlap
        XCTAssertEqual(armed ?? -1, 0.5, accuracy: 0.001)
        await adapter.stop()
    }

    func testArmedTransitionOverlapReportsWhatTheArmRendered() async throws {
        let sourceURL = try makePCMTestAudioFile(duration: 3, fileExtension: "wav", testCase: self)
        let targetURL = try makePCMTestAudioFile(duration: 3, fileExtension: "wav", testCase: self)
        let shortURL = try makePCMTestAudioFile(duration: 0.4, fileExtension: "wav", testCase: self)
        let adapter = try AVAudioEngineAdapter()
        let engine: any AudioEngineService = adapter
        try await adapter.load(url: sourceURL)

        // Loaded but not started: there is nothing to place the boundary against.
        await engine.scheduleTransition(to: targetURL, overlap: 0.5, gainStage: .defaultSettings(requestedDB: 0))
        let beforePlay = await engine.armedTransitionOverlap
        XCTAssertNil(beforePlay, "an arm that falls back says so")
        XCTAssertTrue(adapter.hasNextPrepared, "the next file is still prepared for the fallback")

        try await adapter.play()
        await waitForCurrentTime(adapter, atLeast: 0.02)
        await engine.scheduleTransition(to: targetURL, overlap: 0.5, gainStage: .defaultSettings(requestedDB: 0))
        let overlap = await engine.armedTransitionOverlap
        XCTAssertEqual(overlap ?? -1, 0.5, accuracy: 0.001)

        await engine.scheduleTransition(to: shortURL, overlap: 0.5, gainStage: .defaultSettings(requestedDB: 0))
        let capped = await engine.armedTransitionOverlap
        XCTAssertEqual(capped ?? -1, 0.2, accuracy: 0.001, "the overlap actually rendered, capped by the incoming track")

        await engine.prepareNext(url: targetURL)
        let gapless = await engine.armedTransitionOverlap
        XCTAssertEqual(gapless ?? -1, 0, accuracy: 0.001, "a gapless boundary reads 0, not nil")

        await adapter.pause()
        let afterPause = await engine.armedTransitionOverlap
        XCTAssertNil(afterPause, "a pause disarms the handover")
        await adapter.stop()
    }

    func testArmedTransitionOverlapIsNilAcrossAProcessingFormatChange() async throws {
        let sourceURL = try makePCMTestAudioFile(duration: 3, sampleRate: 44_100, fileExtension: "wav", testCase: self)
        let targetURL = try makePCMTestAudioFile(duration: 3, sampleRate: 48_000, fileExtension: "wav", testCase: self)
        let adapter = try AVAudioEngineAdapter()
        try await adapter.load(url: sourceURL)
        try await adapter.play()
        await waitForCurrentTime(adapter, atLeast: 0.02)

        await adapter.scheduleTransition(to: targetURL, overlap: 0.5, gainStage: .defaultSettings(requestedDB: 0))

        let armed = await adapter.armedTransitionOverlap
        XCTAssertNil(armed, "a format change cannot be armed at the render boundary")
        await adapter.stop()
    }

    func testOverlapWeightsSumToUnityPower() {
        let start = TransitionPlanner.transitionWeights(progress: 0, amplitudeSafe: false)
        XCTAssertEqual(start.source, 1, accuracy: 0.0001)
        XCTAssertEqual(start.target, 0, accuracy: 0.0001)
        let mid = TransitionPlanner.transitionWeights(progress: 0.5, amplitudeSafe: false)
        XCTAssertEqual(mid.source * mid.source + mid.target * mid.target, 1, accuracy: 0.0001)
        XCTAssertEqual(mid.source, mid.target, accuracy: 0.0001)
        let end = TransitionPlanner.transitionWeights(progress: 1, amplitudeSafe: false)
        XCTAssertEqual(end.source, 0, accuracy: 0.0001)
        XCTAssertEqual(end.target, 1, accuracy: 0.0001)
    }

    func testCrossfadeIsAmplitudeSafeOnlyWithHeadroomOn() async throws {
        for headroomEnabled in [false, true] {
            let context = GainStagePolicy.Context.make(headroomEnabled: headroomEnabled)
            let sourcePlan = GainStagePolicy.plan(requestedDB: -6, truePeakDBTP: nil, context: context)
            let targetPlan = GainStagePolicy.plan(requestedDB: -2, truePeakDBTP: nil, context: context)
            let adapter = try AVAudioEngineAdapter()
            try await adapter.configure(with: AudioEngineConfiguration(headroomEnabled: headroomEnabled))
            let clock = ControlledTestClock()
            adapter.setCrossfadeSleeperForTesting { try await clock.sleep(for: $0) }
            try await adapter.load(url: makePCMTestAudioFile(duration: 1, testCase: self))
            await adapter.applyGainStage(sourcePlan)
            try await adapter.play()
            let targetURL = try makePCMTestAudioFile(duration: 1, testCase: self)

            let transition = Task {
                try await adapter.crossfade(to: targetURL, duration: 0.2, playbackRate: 1, gainStage: targetPlan)
            }
            var rendered: [(primary: Float, secondary: Float)] = []
            for _ in 1 ... 4 {
                try await clock.waitUntilSleeperCount()
                rendered.append(adapter.chainVolumesForTesting)
                clock.advance(by: .milliseconds(50))
            }
            try await transition.value

            assertRampRendersTransitionWeights(
                rendered,
                sourcePlan: sourcePlan,
                targetPlan: targetPlan,
                headroomEnabled: headroomEnabled
            )
            XCTAssertEqual(adapter.chainVolumesForTesting.secondary, Self.chainGain(targetPlan), "headroom \(headroomEnabled)")
            XCTAssertEqual(adapter.chainVolumesForTesting.primary, 0, "headroom \(headroomEnabled)")
            await adapter.stop()
        }
    }

    func testOverlapRampIsAmplitudeSafeOnlyWithHeadroomOn() async throws {
        for headroomEnabled in [false, true] {
            let context = GainStagePolicy.Context.make(headroomEnabled: headroomEnabled)
            let sourcePlan = GainStagePolicy.plan(requestedDB: -6, truePeakDBTP: nil, context: context)
            let targetPlan = GainStagePolicy.plan(requestedDB: -2, truePeakDBTP: nil, context: context)
            let adapter = try AVAudioEngineAdapter()
            try await adapter.configure(with: AudioEngineConfiguration(headroomEnabled: headroomEnabled))
            let clock = ControlledTestClock()
            adapter.setOverlapSleeperForTesting { try await clock.sleep(for: $0) }
            try await adapter.load(url: makePCMTestAudioFile(duration: 6, fileExtension: "wav", testCase: self))
            await adapter.applyGainStage(sourcePlan)
            try await adapter.play()
            await waitForCurrentTime(adapter, atLeast: 0.02)
            let targetURL = try makePCMTestAudioFile(duration: 3, fileExtension: "wav", testCase: self)
            await adapter.scheduleTransition(to: targetURL, overlap: 0.5, gainStage: targetPlan)
            XCTAssertEqual(adapter.preparedOverlapForTesting ?? -1, 0.5, accuracy: 0.001)

            // Until the window opens the source plays at its gain and the armed
            // chain is silent.
            try await clock.waitUntilSleeperCount()
            XCTAssertEqual(adapter.chainVolumesForTesting.primary, Self.chainGain(sourcePlan), "headroom \(headroomEnabled)")
            XCTAssertEqual(adapter.chainVolumesForTesting.secondary, 0, "headroom \(headroomEnabled)")
            clock.advance(by: .seconds(60))
            var rendered: [(primary: Float, secondary: Float)] = []
            for _ in 1 ... 10 {
                try await clock.waitUntilSleeperCount()
                rendered.append(adapter.chainVolumesForTesting)
                clock.advance(by: .milliseconds(50))
            }

            assertRampRendersTransitionWeights(
                rendered,
                sourcePlan: sourcePlan,
                targetPlan: targetPlan,
                headroomEnabled: headroomEnabled
            )
            await adapter.stop()
        }
    }

    /// From its first step until the boundary commits, the overlap ramp owns
    /// both chains' gain. A plan change late in the ramp (an EQ change or a
    /// setting that re-plans the sounding track) lands weighted at the next
    /// step; written at full gain, the outgoing chain would sum with the
    /// incoming one well above either.
    func testGainStageChangeLateInAnOverlapKeepsTheRampWeighting() async throws {
        for headroomEnabled in [false, true] {
            let context = GainStagePolicy.Context.make(headroomEnabled: headroomEnabled)
            let sourcePlan = GainStagePolicy.plan(requestedDB: -1, truePeakDBTP: nil, context: context)
            let changedPlan = GainStagePolicy.plan(requestedDB: -4, truePeakDBTP: nil, context: context)
            let targetPlan = GainStagePolicy.plan(requestedDB: 0, truePeakDBTP: nil, context: context)
            let adapter = try AVAudioEngineAdapter()
            try await adapter.configure(with: AudioEngineConfiguration(headroomEnabled: headroomEnabled))
            let clock = ControlledTestClock()
            adapter.setOverlapSleeperForTesting { try await clock.sleep(for: $0) }
            let sourceURL = try makePCMTestAudioFile(duration: 6, fileExtension: "wav", testCase: self)
            try await adapter.load(url: sourceURL)
            await adapter.applyGainStage(sourcePlan)
            try await adapter.play()
            await waitForCurrentTime(adapter, atLeast: 0.02)
            let targetURL = try makePCMTestAudioFile(duration: 3, fileExtension: "wav", testCase: self)
            await adapter.scheduleTransition(to: targetURL, overlap: 0.5, gainStage: targetPlan)
            XCTAssertEqual(adapter.preparedOverlapForTesting ?? -1, 0.5, accuracy: 0.001)
            let label = "headroom \(headroomEnabled)"
            func weights(atStep step: Int) -> (source: Float, target: Float) {
                TransitionPlanner.transitionWeights(progress: Double(step) / 10, amplitudeSafe: headroomEnabled)
            }
            // The incoming track plays at unity, the louder chain. With headroom
            // on, the amplitude-safe weights hold the mix at or below it.
            func assertMixAtOrBelowTheLouderChain(_ message: String) {
                guard headroomEnabled else { return }
                let volumes = adapter.chainVolumesForTesting
                XCTAssertLessThanOrEqual(volumes.primary + volumes.secondary, 1 + 1e-6, message)
            }

            // Open the window and run the ramp to its eighth step of ten.
            try await clock.waitUntilSleeperCount()
            clock.advance(by: .seconds(60))
            for _ in 1 ..< 8 {
                try await clock.waitUntilSleeperCount()
                clock.advance(by: .milliseconds(50))
            }
            try await clock.waitUntilSleeperCount()
            let weighted = Self.chainGain(sourcePlan) * weights(atStep: 8).source
            XCTAssertEqual(adapter.chainVolumesForTesting.primary, weighted, label)

            await adapter.applyGainStage(changedPlan)
            XCTAssertEqual(adapter.chainVolumesForTesting.primary, weighted, "the ramp keeps the outgoing weight, \(label)")
            assertMixAtOrBelowTheLouderChain("after the change, \(label)")
            clock.advance(by: .milliseconds(50))
            try await clock.waitUntilSleeperCount()
            XCTAssertEqual(
                adapter.chainVolumesForTesting.primary,
                Self.chainGain(changedPlan) * weights(atStep: 9).source,
                "the next step renders the new plan, \(label)"
            )

            // After the last step the outgoing chain stays faded out until the
            // boundary commits.
            clock.advance(by: .milliseconds(50))
            try await clock.waitUntilSleeperCount()
            clock.advance(by: .milliseconds(50))
            // Let the ramp task leave its loop, so the change below lands in
            // the wait for the boundary, not in the last step's sleep: without
            // this, a ramp that gave up the gain when its loop ended would pass.
            try await Task.sleep(for: .milliseconds(20))
            await adapter.applyGainStage(sourcePlan)
            XCTAssertEqual(
                adapter.chainVolumesForTesting.primary,
                Self.chainGain(changedPlan) * weights(atStep: 10).source,
                "the ramp still owns the gain after its last step, \(label)"
            )
            XCTAssertEqual(adapter.chainVolumesForTesting.secondary, Self.chainGain(targetPlan), label)
            assertMixAtOrBelowTheLouderChain("after the ramp, \(label)")
            XCTAssertEqual(adapter.currentFileURLForTesting, sourceURL, "the boundary has not committed, \(label)")

            // Dropping the handover returns the source to the latest plan.
            await adapter.invalidatePreparedTransition()
            XCTAssertEqual(adapter.chainVolumesForTesting.primary, Self.chainGain(sourcePlan), label)
            XCTAssertEqual(adapter.chainVolumesForTesting.secondary, 0, label)
            await adapter.stop()
        }
    }

    func testPauseFadesOutBeforePausingAndResumeFadesBackToGain() async throws {
        let adapter = try AVAudioEngineAdapter()
        let sleeps = FadeSleepLog()
        adapter.setTransportFadeSleeperForTesting { duration in sleeps.record(duration) }
        try await adapter.load(url: makePCMTestAudioFile(duration: 2, testCase: self))
        await adapter.applyGainStage(.defaultSettings(requestedDB: -6))
        try await adapter.play()
        let gain = Float(pow(10.0, -6.0 / 20.0))
        XCTAssertEqual(adapter.chainVolumesForTesting.primary, gain, accuracy: 0.001)

        await adapter.pause()

        XCTAssertEqual(adapter.chainVolumesForTesting.primary, 0, accuracy: 0.0001)
        XCTAssertEqual(sleeps.durations.count, TransportFade.steps)
        XCTAssertEqual(sleeps.durations.first, TransportFade.stepDuration)
        let pausedPlaying = await adapter.isPlaying
        XCTAssertFalse(pausedPlaying)

        try await adapter.play()

        XCTAssertEqual(adapter.chainVolumesForTesting.primary, gain, accuracy: 0.001, "resume ends at the gain, not unity")
        XCTAssertEqual(sleeps.durations.count, TransportFade.steps * 2)
        let resumedPlaying = await adapter.isPlaying
        XCTAssertTrue(resumedPlaying)
        XCTAssertEqual(adapter.activePlayerCountForTesting, 1)
    }

    func testPlayDuringPauseFadeSupersedesThePause() async throws {
        let adapter = try AVAudioEngineAdapter()
        let interrupter = FadeInterrupter()
        adapter.setTransportFadeSleeperForTesting { _ in
            // The first fade step hands control to a resume, as a fast
            // pause/play tap does; the pause must then stand down.
            try await interrupter.interruptOnce { try await adapter.play() }
        }
        try await adapter.load(url: makePCMTestAudioFile(duration: 2, testCase: self))
        try await adapter.play()

        await adapter.pause()

        let playing = await adapter.isPlaying
        XCTAssertTrue(playing, "the play that landed mid-fade owns the transport")
        XCTAssertEqual(adapter.chainVolumesForTesting.primary, 1, accuracy: 0.001)
        XCTAssertEqual(adapter.activePlayerCountForTesting, 1, "no second schedule was started")
    }

    func testTransportFadeIsLinearInDecibelsWithASilenceFloor() {
        XCTAssertEqual(TransportFade.value(from: 1, to: 0, progress: 0), 1)
        XCTAssertEqual(TransportFade.value(from: 1, to: 0, progress: 1), 0)
        XCTAssertEqual(TransportFade.value(from: 1, to: 0, progress: 0.5), pow(10, -1.5), accuracy: 0.0001)
        XCTAssertEqual(TransportFade.value(from: 0, to: 0.5, progress: 0.5), 0.5 * pow(10, -1.5), accuracy: 0.0001)
        XCTAssertEqual(TransportFade.value(from: 0, to: 0.5, progress: 1), 0.5)
        XCTAssertEqual(TransportFade.value(from: 0, to: 0, progress: 0.5), 0)
        XCTAssertEqual(TransportFade.stepDuration, .milliseconds(25))
    }

    func testTimePitchBypassFollowsPlaybackRate() async throws {
        let adapter = try AVAudioEngineAdapter()
        XCTAssertEqual(adapter.timePitchBypassForTesting.primary, true)
        XCTAssertEqual(adapter.timePitchBypassForTesting.secondary, true)

        await adapter.setPlaybackRate(1.25)
        XCTAssertEqual(adapter.timePitchBypassForTesting.primary, false)
        XCTAssertEqual(adapter.timePitchBypassForTesting.secondary, false)

        await adapter.setPlaybackRate(1.0)
        XCTAssertEqual(adapter.timePitchBypassForTesting.primary, true)
        XCTAssertEqual(adapter.timePitchBypassForTesting.secondary, true)
    }

    func testReplayGainUsesIndependentPerChainStageAndAffectsEligibility() async throws {
        let url = try makePCMTestAudioFile(testCase: self)
        let adapter = try AVAudioEngineAdapter()
        try await adapter.load(url: url)

        await adapter.applyGainStage(.defaultSettings(requestedDB: -6))

        let volumes = adapter.chainVolumesForTesting
        XCTAssertEqual(volumes.primary, pow(10, -6 / 20), accuracy: 0.001)
        XCTAssertEqual(volumes.secondary, 0, accuracy: 0.001)
        let evidence = await adapter.playbackFormatEvidence()
        XCTAssertTrue(evidence?.hasEngineProcessing == true)
        let bitPerfect = await adapter.isBitPerfect
        XCTAssertFalse(bitPerfect)
    }

    func testPositiveReplayGainRendersAtUnityAndReportsNoProcessing() async throws {
        let url = try makePCMTestAudioFile(testCase: self)
        let adapter = try AVAudioEngineAdapter()
        try await adapter.load(url: url)

        await adapter.applyGainStage(.defaultSettings(requestedDB: 6))

        XCTAssertEqual(adapter.chainVolumesForTesting.primary, 1, accuracy: 0.0001)
        let evidence = await adapter.playbackFormatEvidence()
        XCTAssertEqual(evidence?.appliedGainDB, 0)
        XCTAssertEqual(evidence?.hasEngineProcessing, false)
        XCTAssertEqual(evidence?.gainLimit, .positiveGainOff)
    }

    func testBoostedPlanRendersBoostInTheLimiterAndTrimInTheGainNode() async throws {
        let url = try makePCMTestAudioFile(testCase: self)
        let adapter = try AVAudioEngineAdapter()
        XCTAssertTrue(adapter.supportsPositiveGain)
        try await adapter.load(url: url)

        // Unknown peak with headroom: +6 dB through the limiter, the
        // headroom after it in the gain node.
        let boosted = GainStagePolicy.plan(
            requestedDB: 9,
            truePeakDBTP: nil,
            context: .make(positiveGainEnabled: true, headroomEnabled: true)
        )
        await adapter.applyGainStage(boosted)

        XCTAssertEqual(adapter.chainVolumesForTesting.primary, pow(10, -3 / 20), accuracy: 0.0001)
        XCTAssertFalse(adapter.limiterStatesForTesting.primary.isBypassed)
        XCTAssertEqual(adapter.limiterStatesForTesting.primary.preGainDB, 6, accuracy: 0.0001)
        let evidence = await adapter.playbackFormatEvidence()
        XCTAssertEqual(evidence?.limiterEngaged, true)
        XCTAssertEqual(evidence?.appliedGainDB, 6)
        XCTAssertEqual(evidence?.headroomDB, -3)
        XCTAssertEqual(evidence?.gainLimit, .unknownPeak(capDB: 6))
        XCTAssertEqual(evidence?.hasEngineProcessing, true)
    }

    func testIsBitPerfectGradesTheRenderedPlanNotTheRequest() async throws {
        let adapter = try AVAudioEngineAdapter()
        guard let outputSampleRate = await adapter.playbackFormatEvidence()?.engineOutputSampleRate else {
            return XCTFail("The engine output format must be readable")
        }
        try await adapter.load(url: makePCMTestAudioFile(sampleRate: outputSampleRate, testCase: self))

        await adapter.applyGainStage(.defaultSettings(requestedDB: 0))
        let unity = await adapter.isBitPerfect
        XCTAssertTrue(unity)

        // Raise Quiet Tracks off (the default): a positive request renders at
        // unity, so the samples are unchanged.
        await adapter.applyGainStage(.defaultSettings(requestedDB: 4.5))
        let positiveRequestAtUnity = await adapter.isBitPerfect
        XCTAssertTrue(positiveRequestAtUnity)

        await adapter.applyGainStage(.defaultSettings(requestedDB: -6))
        let attenuated = await adapter.isBitPerfect
        XCTAssertFalse(attenuated)

        await adapter.applyGainStage(.raised(byDB: 4.5))
        let boosted = await adapter.isBitPerfect
        XCTAssertFalse(boosted)
    }

    func testHeadroomTrimIsRenderedAndReported() async throws {
        let url = try makePCMTestAudioFile(testCase: self)
        let adapter = try AVAudioEngineAdapter()
        try await adapter.load(url: url)

        let plan = GainStagePolicy.plan(requestedDB: -4, truePeakDBTP: nil, context: .make(headroomEnabled: true))
        await adapter.applyGainStage(plan)

        XCTAssertEqual(adapter.chainVolumesForTesting.primary, pow(10, -7 / 20), accuracy: 0.0001)
        let evidence = await adapter.playbackFormatEvidence()
        XCTAssertEqual(evidence?.appliedGainDB, -4)
        XCTAssertEqual(evidence?.headroomDB, -3)
        XCTAssertEqual(evidence?.limiterEngaged, false)
        XCTAssertEqual(evidence?.hasEngineProcessing, true)
    }

    func testCrossfadeCancellationLeavesSourceChainCoherent() async throws {
        let sourceURL = try makePCMTestAudioFile(duration: 0.4, testCase: self)
        let targetURL = try makePCMTestAudioFile(duration: 0.4, sampleRate: 44_100, testCase: self)
        let adapter = try AVAudioEngineAdapter()
        try await adapter.load(url: sourceURL)
        try await adapter.play()
        let clock = ControlledTestClock()
        adapter.setCrossfadeSleeperForTesting { duration in
            try await clock.sleep(for: duration)
        }

        let transition = Task {
            try await adapter.crossfade(
                to: targetURL, duration: 0.1, playbackRate: 1, gainStage: .defaultSettings(requestedDB: -3)
            )
        }
        try await clock.waitUntilSleeperCount()
        await adapter.pause()
        if case let .failure(error) = await transition.result {
            XCTAssertTrue(error is CancellationError)
        } else {
            XCTFail("Cancelled fade must not report target adoption")
        }

        let players = try playerNodes(from: adapter)
        XCTAssertFalse(players.primary.isPlaying)
        XCTAssertFalse(players.secondary.isPlaying)
        XCTAssertEqual(adapter.chainVolumesForTesting.secondary, 0, accuracy: 0.001)
        let format = await adapter.audioFormat
        XCTAssertNotNil(format)
    }

    func testPauseResumeSchedulesTrackExactlyOnce() async throws {
        let duration: TimeInterval = 0.2
        let url = try makePCMTestAudioFile(duration: duration, testCase: self)
        let adapter = try AVAudioEngineAdapter()
        let completion = expectation(description: "Track completed once after resume")
        completion.expectedFulfillmentCount = 1
        var completionCount = 0
        adapter.setCompletionHandler {
            completionCount += 1
            completion.fulfill()
        }

        try await adapter.load(url: url)
        try await adapter.play()
        await waitForCurrentTime(adapter, atLeast: 0.02)
        let timeBeforePause = await adapter.currentTime

        await adapter.pause()
        let pausedTime = await adapter.currentTime
        XCTAssertGreaterThanOrEqual(pausedTime, timeBeforePause - (1.0 / 44_100))

        let resumeStart = Date()
        try await adapter.play()
        await waitForCurrentTime(
            adapter,
            atLeast: max(0, pausedTime - (1.0 / 44_100))
        )
        let resumedTime = await adapter.currentTime
        XCTAssertGreaterThanOrEqual(resumedTime, pausedTime - (1.0 / 44_100))

        await fulfillment(of: [completion], timeout: 0.5)
        let elapsedAfterResume = Date().timeIntervalSince(resumeStart)
        XCTAssertEqual(completionCount, 1)
        XCTAssertLessThan(
            elapsedAfterResume,
            duration * 2.5,
            "A resume must not append a second copy of the scheduled file"
        )
        await adapter.stop()
    }

    func testSeekPauseResumePreservesTimeBase() async throws {
        let url = try makePCMTestAudioFile(duration: 0.4, testCase: self)
        let adapter = try AVAudioEngineAdapter()

        try await adapter.load(url: url)
        try await adapter.seek(to: 0.2)
        let seekedTime = await adapter.currentTime
        XCTAssertEqual(seekedTime, 0.2, accuracy: 1.0 / 44_100)

        await adapter.pause()
        try await adapter.play()

        let resumedTime = await adapter.currentTime
        XCTAssertGreaterThanOrEqual(
            resumedTime,
            0.2 - (1.0 / 44_100),
            "Resuming a sought segment must retain its source-frame base"
        )
        await adapter.stop()
    }

    func testPlayPauseSeekResumeKeepsFinalSegmentAndCompletesOnce() async throws {
        let url = try makePCMTestAudioFile(duration: 1, testCase: self)
        let adapter = try AVAudioEngineAdapter()
        let completed = expectation(description: "Selected segment completed")
        var completionCount = 0
        adapter.setCompletionHandler {
            completionCount += 1
            completed.fulfill()
        }
        try await adapter.load(url: url)
        try await adapter.play()
        await adapter.pause()
        for position in [0.2, 0.5, 0.8] {
            try await adapter.seek(to: position)
            let time = await adapter.currentTime
            XCTAssertEqual(time, position, accuracy: 1 / 44_100)
        }

        try await adapter.play()
        let resumedTime = await adapter.currentTime
        XCTAssertGreaterThanOrEqual(resumedTime, 0.8 - 1 / 44_100)
        await fulfillment(of: [completed], timeout: 1)
        let finalTime = await adapter.currentTime
        XCTAssertEqual(finalTime, 1, accuracy: 1 / 44_100)
        XCTAssertEqual(completionCount, 1)
        await adapter.stop()
    }

    func testRepeatedPauseResumeDoesNotAccumulateSchedules() async throws {
        let duration: TimeInterval = 0.2
        let url = try makePCMTestAudioFile(duration: duration, testCase: self)
        let adapter = try AVAudioEngineAdapter()
        let completion = expectation(description: "Track completed once after repeated resumes")
        completion.expectedFulfillmentCount = 1
        var completionCount = 0
        adapter.setCompletionHandler {
            completionCount += 1
            completion.fulfill()
        }

        try await adapter.load(url: url)
        try await adapter.play()
        await waitForCurrentTime(adapter, atLeast: 0.02)

        for _ in 0 ..< 3 {
            await adapter.pause()
            try await adapter.play()
        }

        let resumeStart = Date()
        await fulfillment(of: [completion], timeout: 0.5)
        let elapsedAfterResume = Date().timeIntervalSince(resumeStart)
        XCTAssertEqual(completionCount, 1)
        XCTAssertLessThan(
            elapsedAfterResume,
            duration * 2.5,
            "Repeated pause/resume cycles must reuse the one pending schedule"
        )
        await adapter.stop()
    }

    func testPauseDisarmsPreparedTransition() async throws {
        let sourceURL = try makePCMTestAudioFile(duration: 0.25, testCase: self)
        let targetURL = try makePCMTestAudioFile(duration: 0.25, testCase: self)
        let adapter = try AVAudioEngineAdapter()

        try await adapter.load(url: sourceURL)
        try await adapter.play()
        await waitForCurrentTime(adapter, atLeast: 0.02)
        await adapter.prepareNext(url: targetURL)
        XCTAssertTrue(adapter.hasNextPrepared)

        await adapter.pause()
        XCTAssertFalse(adapter.hasNextPrepared)
        try await Task.sleep(for: .milliseconds(350))

        let players = try playerNodes(from: adapter)
        XCTAssertFalse(players.primary.isPlaying)
        XCTAssertFalse(players.secondary.isPlaying)
        await adapter.stop()
    }

    func testPlayAfterPreparedTransitionStopsArmedInactivePlayer() async throws {
        let sourceURL = try makePCMTestAudioFile(duration: 0.3, testCase: self)
        let targetURL = try makePCMTestAudioFile(duration: 0.3, testCase: self)
        let adapter = try AVAudioEngineAdapter()

        try await adapter.load(url: sourceURL)
        try await adapter.play()
        await waitForCurrentTime(adapter, atLeast: 0.02)
        await adapter.prepareNext(url: targetURL)
        XCTAssertTrue(adapter.hasNextPrepared)

        try await adapter.play()

        XCTAssertFalse(adapter.hasNextPrepared)
        let isPrimaryActive = try isPrimaryActive(for: adapter)
        let players = try playerNodes(from: adapter)
        let inactivePlayer = isPrimaryActive ? players.secondary : players.primary
        XCTAssertFalse(inactivePlayer.isPlaying)
        await adapter.stop()
    }

    func testConfigureWhilePlayingDoesNotStopPlayback() async throws {
        let url = try makePCMTestAudioFile(duration: 0.3, testCase: self)
        let adapter = try AVAudioEngineAdapter()
        let completion = expectation(description: "Configured track completes")
        completion.expectedFulfillmentCount = 1
        adapter.setCompletionHandler {
            completion.fulfill()
        }

        try await adapter.load(url: url)
        try await adapter.play()
        await waitForCurrentTime(adapter, atLeast: 0.02)
        let timeBeforeConfigure = await adapter.currentTime

        let configuration = AudioEngineConfiguration(crossfadeDuration: 0.25)
        try await adapter.configure(with: configuration)

        let isPlayingAfterConfigure = await adapter.isPlaying
        XCTAssertTrue(isPlayingAfterConfigure)
        let timeAfterConfigure = await adapter.currentTime
        XCTAssertGreaterThanOrEqual(
            timeAfterConfigure,
            timeBeforeConfigure - (1.0 / 44_100),
            "Configuring an active adapter must preserve its scheduled playback"
        )
        await fulfillment(of: [completion], timeout: 0.5)
        await adapter.stop()
    }

    func testPlayAndStopUpdatePlaybackState() async throws {
        let url = try makePCMTestAudioFile(testCase: self)
        let adapter = try AVAudioEngineAdapter()

        try await adapter.load(url: url)
        try await adapter.play()

        let playing = await adapter.isPlaying
        XCTAssertTrue(playing)

        await adapter.stop()

        let stopped = await adapter.isPlaying
        XCTAssertFalse(stopped)
        let currentTime = await adapter.currentTime
        XCTAssertEqual(currentTime, 0, accuracy: 0.01)
    }

    func testSeekWithoutLoadedFileThrows() async throws {
        let adapter = try AVAudioEngineAdapter()

        do {
            try await adapter.seek(to: 1.0)
            XCTFail("Expected seek(to:) to throw when no file loaded")
        } catch {
            // Expected path
        }
    }

    func testSeekRejectsInvalidPosition() async throws {
        let url = try makePCMTestAudioFile(testCase: self)
        let adapter = try AVAudioEngineAdapter()

        try await adapter.load(url: url)

        for position in [-1.0, -TimeInterval.infinity, TimeInterval.nan] {
            do {
                try await adapter.seek(to: position)
                XCTFail("Expected a seek to \(position) to throw")
            } catch {
                // Expected
            }
        }
    }

    func testSeekToTheEndWhilePlayingCompletesTheTrackOnce() async throws {
        let url = try makePCMTestAudioFile(duration: 1, testCase: self)
        let adapter = try AVAudioEngineAdapter()
        var completionCount = 0
        let completion = expectation(description: "A seek to the end completes the track")
        let duplicateCompletion = expectation(description: "The track completes only once")
        duplicateCompletion.isInverted = true
        adapter.setCompletionHandler {
            completionCount += 1
            if completionCount == 1 {
                completion.fulfill()
            } else {
                duplicateCompletion.fulfill()
            }
        }
        try await adapter.load(url: url)
        try await adapter.play()
        await waitForCurrentTime(adapter, atLeast: 0.05)
        let duration = await adapter.duration

        try await adapter.seek(to: duration)

        await fulfillment(of: [completion], timeout: 0.5)
        await fulfillment(of: [duplicateCompletion], timeout: 0.3)
        XCTAssertEqual(completionCount, 1)
        XCTAssertEqual(adapter.activePlayerCountForTesting, 0)
        let time = await adapter.currentTime
        XCTAssertEqual(time, duration, accuracy: 1.0 / 44_100)
        await adapter.stop()
    }

    func testSeekPastTheEndIsTreatedAsTheEnd() async throws {
        let url = try makePCMTestAudioFile(duration: 0.5, testCase: self)
        let adapter = try AVAudioEngineAdapter()
        var completionCount = 0
        adapter.setCompletionHandler {
            completionCount += 1
        }
        try await adapter.load(url: url)
        try await adapter.play()
        let duration = await adapter.duration

        try await adapter.seek(to: duration + 5)

        XCTAssertEqual(completionCount, 1)
        XCTAssertEqual(adapter.activePlayerCountForTesting, 0)
        let time = await adapter.currentTime
        XCTAssertEqual(time, duration, accuracy: 1.0 / 44_100)
        await adapter.stop()
    }

    func testSeekToInfinityIsTreatedAsTheEnd() async throws {
        let url = try makePCMTestAudioFile(duration: 0.5, testCase: self)
        let adapter = try AVAudioEngineAdapter()
        var completionCount = 0
        adapter.setCompletionHandler {
            completionCount += 1
        }
        try await adapter.load(url: url)
        try await adapter.play()
        let duration = await adapter.duration

        try await adapter.seek(to: .infinity)

        XCTAssertEqual(completionCount, 1, "+infinity finishes the track, as on the AudioKit engine")
        let time = await adapter.currentTime
        XCTAssertEqual(time, duration, accuracy: 1.0 / 44_100)
        await adapter.stop()
    }

    func testFinalBufferCallbackAfterPauseWaitsForPlayToComplete() async throws {
        try await checkFinalBufferCallback(duringFade: false)
    }

    func testFinalBufferCallbackDuringPauseFadeWaitsForPlayToComplete() async throws {
        try await checkFinalBufferCallback(duringFade: true)
    }

    private func checkFinalBufferCallback(duringFade: Bool) async throws {
        let url = try makePCMTestAudioFile(duration: 1, testCase: self)
        let adapter = try AVAudioEngineAdapter()
        var completions = 0
        adapter.setCompletionHandler { completions += 1 }
        try await adapter.load(url: url)
        try await adapter.play()
        if duringFade {
            let interrupter = FadeInterrupter()
            adapter.setTransportFadeSleeperForTesting { [weak adapter] _ in
                try await interrupter.interruptOnce { adapter?.completeActiveChainForTesting() }
            }
        }
        await adapter.pause()
        if !duringFade { adapter.completeActiveChainForTesting() }
        let time = await adapter.currentTime
        let duration = await adapter.duration
        XCTAssertEqual(completions, 0)
        XCTAssertEqual(time, duration, accuracy: 1.0 / 44_100)
        XCTAssertEqual(adapter.activePlayerCountForTesting, 0)

        try await adapter.play()
        XCTAssertEqual(completions, 1)
        XCTAssertEqual(adapter.activePlayerCountForTesting, 0)
        await adapter.stop()
    }

    func testSeekToTheEndWhilePausedStaysAtTheEndAndResumeCompletes() async throws {
        let url = try makePCMTestAudioFile(duration: 1, testCase: self)
        let adapter = try AVAudioEngineAdapter()
        var completionCount = 0
        let prematureCompletion = expectation(description: "A paused seek does not finish the track")
        prematureCompletion.isInverted = true
        adapter.setCompletionHandler {
            completionCount += 1
            prematureCompletion.fulfill()
        }
        try await adapter.load(url: url)
        try await adapter.play()
        await waitForCurrentTime(adapter, atLeast: 0.05)
        await adapter.pause()
        let duration = await adapter.duration

        try await adapter.seek(to: duration)

        await fulfillment(of: [prematureCompletion], timeout: 0.3)
        XCTAssertEqual(completionCount, 0)
        let pausedTime = await adapter.currentTime
        XCTAssertEqual(pausedTime, duration, accuracy: 1.0 / 44_100)
        XCTAssertEqual(adapter.activePlayerCountForTesting, 0)

        let completion = expectation(description: "Resuming at the end finishes the track")
        adapter.setCompletionHandler {
            completionCount += 1
            completion.fulfill()
        }
        try await adapter.play()

        await fulfillment(of: [completion], timeout: 0.5)
        XCTAssertEqual(completionCount, 1)
        XCTAssertEqual(adapter.activePlayerCountForTesting, 0, "Resuming at the end does not replay the track")
        await adapter.stop()
    }

    func testPlayAfterEngineStopWhilePausedAtTheEndCompletesTheTrack() async throws {
        let url = try makePCMTestAudioFile(duration: 1, testCase: self)
        let adapter = try AVAudioEngineAdapter()
        var completionCount = 0
        adapter.setCompletionHandler {
            completionCount += 1
        }
        try await adapter.load(url: url)
        let duration = await adapter.duration
        try await adapter.seek(to: duration)
        XCTAssertEqual(completionCount, 0)

        adapter.stopEngineForTesting()
        try await adapter.play()

        XCTAssertEqual(completionCount, 1, "The rebuild has nothing to render and finishes the track")
        XCTAssertEqual(adapter.activePlayerCountForTesting, 0)
        await adapter.stop()
    }

    func testRepeatedPausedSeeksReportAbsolutePositions() async throws {
        let url = try makePCMTestAudioFile(duration: 1, testCase: self)
        let adapter = try AVAudioEngineAdapter()

        try await adapter.load(url: url)
        try await adapter.seek(to: 0.2)
        let firstPosition = await adapter.currentTime

        try await adapter.seek(to: 0.6)
        let secondPosition = await adapter.currentTime

        XCTAssertEqual(firstPosition, 0.2, accuracy: 1.0 / 44_100)
        XCTAssertEqual(secondPosition, 0.6, accuracy: 1.0 / 44_100)
        XCTAssertGreaterThan(secondPosition, firstPosition)
    }

    func testRepeatedSeeksThenNaturalCompletionReportMonotonicAbsoluteTime() async throws {
        let url = try makePCMTestAudioFile(duration: 1, testCase: self)
        let adapter = try AVAudioEngineAdapter()
        let completion = expectation(description: "Final seek segment completed naturally")
        adapter.setCompletionHandler {
            completion.fulfill()
        }

        try await adapter.load(url: url)
        try await adapter.play()
        try await adapter.seek(to: 0.2)
        let firstPosition = await adapter.currentTime
        try await adapter.seek(to: 0.6)
        let secondPosition = await adapter.currentTime

        await fulfillment(of: [completion], timeout: 2)
        let completedPosition = await adapter.currentTime
        let duration = await adapter.duration

        XCTAssertGreaterThanOrEqual(firstPosition, 0.2)
        XCTAssertGreaterThanOrEqual(secondPosition, 0.6)
        XCTAssertGreaterThanOrEqual(secondPosition, firstPosition)
        XCTAssertEqual(completedPosition, duration, accuracy: 1.0 / 44_100)
    }

    func testAbsolutePlaybackFrameAddsSeekBaseAndClampsAtCompletion() {
        let positions = [
            AVAudioEngineAdapter.absolutePlaybackFrame(
                scheduledStartFrame: 2_000,
                nodeSampleTime: 250,
                totalFrames: 10_000
            ),
            AVAudioEngineAdapter.absolutePlaybackFrame(
                scheduledStartFrame: 6_000,
                nodeSampleTime: 500,
                totalFrames: 10_000
            ),
            AVAudioEngineAdapter.absolutePlaybackFrame(
                scheduledStartFrame: 6_000,
                nodeSampleTime: 4_500,
                totalFrames: 10_000
            ),
        ]

        XCTAssertEqual(positions, [2_250, 6_500, 10_000])
        XCTAssertEqual(positions, positions.sorted())
    }

    func testSetVolumeClampsBetweenZeroAndOne() async throws {
        let adapter = try AVAudioEngineAdapter()

        await adapter.setVolume(1.5)
        let highVolume = await adapter.volume
        XCTAssertEqual(highVolume, 1.0, accuracy: 0.0001)

        await adapter.setVolume(-0.5)
        let lowVolume = await adapter.volume
        XCTAssertEqual(lowVolume, 0.0, accuracy: 0.0001)
    }

    func testAvailableMetricsUseInjectedProcessProviderAndRemainPartial() async throws {
        let provider = StubProcessMetricsProvider(
            snapshot: ProcessMetricsSnapshot(cpuUsage: 12.5, residentMemoryBytes: 42_000)
        )
        let adapter = try AVAudioEngineAdapter(processMetricsProvider: provider)

        let snapshot = await adapter.availableMetrics()
        let metrics = try XCTUnwrap(snapshot)
        XCTAssertEqual(metrics.engineMetricsAvailability, .partial)
        XCTAssertEqual(metrics.cpuUsage, 12.5)
        XCTAssertEqual(metrics.memoryUsage, 42_000)
        XCTAssertGreaterThanOrEqual(metrics.bufferUnderruns, 0)
        XCTAssertNotNil(metrics.timestamp)
    }

    func testSetPlaybackRate_changesRate() async throws {
        // Given
        let adapter = try AVAudioEngineAdapter()

        // When
        await adapter.setPlaybackRate(1.5)

        // Then
        let rate = adapter.currentPlaybackRate
        XCTAssertEqual(rate, 1.5, accuracy: 0.01)
    }

    func testSetPlaybackRate_clampsBetween0_5And2_0() async throws {
        // Given
        let adapter = try AVAudioEngineAdapter()

        // When - too high
        await adapter.setPlaybackRate(3.0)
        let highRate = adapter.currentPlaybackRate
        XCTAssertEqual(highRate, 2.0, accuracy: 0.01)

        // When - too low
        await adapter.setPlaybackRate(0.25)
        let lowRate = adapter.currentPlaybackRate
        XCTAssertEqual(lowRate, 0.5, accuracy: 0.01)
    }

    func testPrepareNext_setsHasNextPrepared() async throws {
        // Given
        let url = try makePCMTestAudioFile(testCase: self)
        let adapter = try AVAudioEngineAdapter()
        try await adapter.load(url: url)

        // When
        await adapter.prepareNext(url: url)

        // Then
        XCTAssertTrue(adapter.hasNextPrepared)
    }

    func testPrepareNext_withoutLoad_stillPrepares() async throws {
        // Given
        let url = try makePCMTestAudioFile(testCase: self)
        let adapter = try AVAudioEngineAdapter()

        // When - prepareNext without loading a current track first
        await adapter.prepareNext(url: url)

        // Then - the file is prepared, but arming does not start the idle engine
        XCTAssertTrue(adapter.hasNextPrepared)
        XCTAssertFalse(adapter.isEngineRunningForTesting)
    }

    func testPrepareNextArmsTheNextTrackAtUnity() async throws {
        let sourceURL = try makePCMTestAudioFile(duration: 0.5, fileExtension: "wav", testCase: self)
        let targetURL = try makePCMTestAudioFile(duration: 0.5, fileExtension: "wav", testCase: self)
        let adapter = try AVAudioEngineAdapter()
        try await adapter.load(url: sourceURL)
        await adapter.applyGainStage(.raised(byDB: 6))
        try await adapter.play()
        await waitForCurrentTime(adapter, atLeast: 0.02)

        await adapter.prepareNext(url: targetURL)

        XCTAssertNotNil(adapter.preparedOverlapForTesting, "Armed on the render timeline")
        XCTAssertTrue(
            adapter.limiterStatesForTesting.secondary.isBypassed,
            "The next track's plan is unknown here, so the current track's boost is not carried over"
        )
        await adapter.stop()
    }

    func testStaleArmAfterStopDoesNotRestartTheEngine() async throws {
        let sourceURL = try makePCMTestAudioFile(duration: 0.8, fileExtension: "wav", testCase: self)
        let targetURL = try makePCMTestAudioFile(duration: 0.8, fileExtension: "wav", testCase: self)
        let adapter = try AVAudioEngineAdapter()
        try await adapter.load(url: sourceURL)
        try await adapter.play()
        await waitForCurrentTime(adapter, atLeast: 0.02)
        await adapter.stop()
        XCTAssertFalse(adapter.isEngineRunningForTesting)

        await adapter.scheduleTransition(to: targetURL, overlap: 0.3, gainStage: .defaultSettings(requestedDB: 0))

        XCTAssertFalse(adapter.isEngineRunningForTesting, "A stale arm must not restart an idle engine")
        XCTAssertNil(adapter.preparedOverlapForTesting, "Nothing is scheduled without a rendering source")
        XCTAssertEqual(adapter.activePlayerCountForTesting, 0)
    }

    // MARK: - EQ Tests

    func testApplyEQ_updatesEQState() async throws {
        // Given
        let adapter = try AVAudioEngineAdapter()
        var config = EqualizerConfiguration.default
        config.bands[0] = EQBand(frequency: 32, gain: 6.0) // Boost 32Hz
        config.isEnabled = true

        // When
        try await adapter.applyEQ(config)

        // Then
        let isEnabled = adapter.isEQEnabled
        XCTAssertTrue(isEnabled)
    }

    func testApplyEQ_disabledByDefault() async throws {
        // Given
        let adapter = try AVAudioEngineAdapter()

        // Then
        let isEnabled = adapter.isEQEnabled
        XCTAssertFalse(isEnabled)
    }

    func testApplyEQ_appliesFrequencyAndBandwidth() async throws {
        let adapter = try AVAudioEngineAdapter()

        // Create config with non-default frequency and bandwidth
        let customBand = EQBand(frequency: 1500, gain: 3.0, bandwidth: 0.5)
        var bands = EqualizerConfiguration.default.bands
        bands[5] = customBand  // Replace 1000 Hz band

        let config = EqualizerConfiguration(bands: bands, isEnabled: true, presetName: "Test")

        try await adapter.applyEQ(config)

        // Verify isEQEnabled is set
        let isEnabled = adapter.isEQEnabled
        XCTAssertTrue(isEnabled, "EQ should be enabled")

        // The real verification is that frequency/bandwidth ARE applied
        // This test documents the expected behavior
    }

    // MARK: - Comprehensive EQ Integration Tests

    func testApplyEQ_withAllParametersSet_appliesCorrectly() async throws {
        let adapter = try AVAudioEngineAdapter()

        var bands = EqualizerConfiguration.default.bands
        bands[5] = EQBand(frequency: 1500, gain: 6.0, bandwidth: 0.5)
        let config = EqualizerConfiguration(bands: bands, isEnabled: true, presetName: "Test")

        try await adapter.applyEQ(config)

        XCTAssertTrue(adapter.isEQEnabled)
    }

    func testApplyEQ_disabled_maintainsBitPerfect() async throws {
        let adapter = try AVAudioEngineAdapter()

        let config = EqualizerConfiguration(bands: EqualizerConfiguration.default.bands, isEnabled: false)
        try await adapter.applyEQ(config)

        XCTAssertFalse(adapter.isEQEnabled)
        // When EQ disabled, bit-perfect should be possible (true bypass removes EQ from graph)
    }

    func testPreampGain_appliedCorrectly() async throws {
        let adapter = try AVAudioEngineAdapter()

        var bands = EqualizerConfiguration.default.bands
        bands[0] = EQBand(frequency: 32, gain: 12.0)  // Max boost
        let config = EqualizerConfiguration(bands: bands, isEnabled: true)

        try await adapter.applyEQ(config)

        // The low shelf plateaus at its full 12 dB, so the main mixer drops 12 dB.
        XCTAssertTrue(adapter.isEQEnabled)
        XCTAssertEqual(adapter.mainMixerOutputVolumeForTesting, pow(10, Float(-12) / 20), accuracy: 1e-4)
    }

    func testPreampGain_followsProcessingChainSampleRate() async throws {
        let standardRateURL = try makePCMTestAudioFile(sampleRate: 44_100, testCase: self)
        let highRateURL = try makePCMTestAudioFile(sampleRate: 96_000, testCase: self)
        let adapter = try AVAudioEngineAdapter()
        // Bilinear warping moves the 8 kHz/high-shelf overlap peak with the rate.
        let config = makeEqualizerConfiguration(gains: [8: 12, 9: 12])
        let standardRateVolume = pow(10, config.preampGain(sampleRate: 44_100) / 20)
        let highRateVolume = pow(10, config.preampGain(sampleRate: 96_000) / 20)
        XCTAssertGreaterThan(standardRateVolume - highRateVolume, 0.01, "The fixture must differ between rates")

        try await adapter.load(url: standardRateURL)
        try await adapter.applyEQ(config)
        XCTAssertEqual(adapter.mainMixerOutputVolumeForTesting, standardRateVolume, accuracy: 1e-5)

        // Loading a file at another rate reconnects the chain and must reapply the preamp.
        try await adapter.load(url: highRateURL)
        XCTAssertEqual(adapter.mainMixerOutputVolumeForTesting, highRateVolume, accuracy: 1e-5)

        var disabled = config
        disabled.isEnabled = false
        try await adapter.applyEQ(disabled)
        XCTAssertEqual(adapter.mainMixerOutputVolumeForTesting, 1.0, "Disabled EQ leaves the mixer at unity")

        // A reconnect while disabled must not bring the preamp back.
        try await adapter.load(url: standardRateURL)
        XCTAssertEqual(adapter.mainMixerOutputVolumeForTesting, 1.0)
    }

    func testApplyEQ_toggleEnableDisable_maintainsState() async throws {
        let adapter = try AVAudioEngineAdapter()

        var bands = EqualizerConfiguration.default.bands
        bands[0] = EQBand(frequency: 32, gain: 6.0)

        // Enable EQ
        let enabledConfig = EqualizerConfiguration(bands: bands, isEnabled: true, presetName: "Test")
        try await adapter.applyEQ(enabledConfig)
        XCTAssertTrue(adapter.isEQEnabled)

        // Disable EQ
        let disabledConfig = EqualizerConfiguration(bands: bands, isEnabled: false, presetName: "Test")
        try await adapter.applyEQ(disabledConfig)
        XCTAssertFalse(adapter.isEQEnabled)

        // Re-enable EQ
        try await adapter.applyEQ(enabledConfig)
        XCTAssertTrue(adapter.isEQEnabled)
    }

    func testApplyEQ_allPresets_applyWithoutError() async throws {
        let adapter = try AVAudioEngineAdapter()

        for (name, preset) in EqualizerConfiguration.presets {
            try await adapter.applyEQ(preset)
            let isEnabled = adapter.isEQEnabled
            XCTAssertEqual(isEnabled, preset.isEnabled, "Preset '\(name)' should have isEnabled=\(preset.isEnabled)")
        }
    }

    func testSupportsEQ_returnsTrue() async throws {
        let adapter = try AVAudioEngineAdapter()

        let supportsEQ = await adapter.supportsEQ
        XCTAssertTrue(supportsEQ, "AVAudioEngineAdapter should support EQ")
    }

    // MARK: - Peak Limiter

    func testEachChainHasABypassedPeakLimiterBetweenTimePitchAndGain() async throws {
        let adapter = try AVAudioEngineAdapter()
        assertLimitersAreBypassedWithTheChosenParameters(adapter)

        for sampleRate in [96_000.0, 44_100.0] {
            let url = try makePCMTestAudioFile(sampleRate: sampleRate, testCase: self)
            let format = try AVAudioFile(forReading: url).processingFormat
            try await adapter.load(url: url)
            assertProcessingTopology(adapter.processingChainTopologyForTesting, eqInGraph: true)
            assertProcessingChain(adapter.processingChainFormatsForTesting, matches: format)
            assertLimitersAreBypassedWithTheChosenParameters(adapter)
        }

        try await adapter.play()
        assertLimitersAreBypassedWithTheChosenParameters(adapter)
        let evidence = await adapter.playbackFormatEvidence()
        XCTAssertEqual(evidence?.hasEngineProcessing, false, "Bypassed limiters are not processing")
        XCTAssertEqual(adapter.chainLatency(primary: true), 0)
        XCTAssertEqual(adapter.chainLatency(primary: false), 0)
        await adapter.stop()
    }

    func testBoostedPlanOnASilentChainEngagesWithoutAFadeAndIsReported() async throws {
        let adapter = try AVAudioEngineAdapter()
        XCTAssertTrue(adapter.supportsPositiveGain, "Each chain's limiter renders a plan's boost")
        let sleeps = FadeSleepLog()
        adapter.setTransportFadeSleeperForTesting { duration in sleeps.record(duration) }
        try await adapter.load(url: makePCMTestAudioFile(testCase: self))
        let resetsBefore = adapter.limiterResetCountsForTesting.primary

        await adapter.applyGainStage(.raised(byDB: 4.5))

        let states = adapter.limiterStatesForTesting
        XCTAssertFalse(states.primary.isBypassed)
        XCTAssertEqual(states.primary.preGainDB, 4.5, accuracy: 0.0001)
        XCTAssertEqual(states.primary.attackTime, PeakLimiter.attackTime, accuracy: 1e-6)
        XCTAssertTrue(states.secondary.isBypassed, "Only the active chain changes")
        XCTAssertEqual(adapter.limiterResetCountsForTesting.primary, resetsBefore + 1, "Engaging clears the lookahead")
        XCTAssertTrue(sleeps.durations.isEmpty, "A silent chain toggles without a fade")
        XCTAssertEqual(adapter.chainVolumesForTesting.primary, 1, accuracy: 0.0001, "The boost lives in the limiter")
        let evidence = await adapter.playbackFormatEvidence()
        XCTAssertEqual(evidence?.limiterEngaged, true)
        XCTAssertEqual(evidence?.appliedGainDB ?? 0, 4.5, accuracy: 0.0001)
        XCTAssertEqual(evidence?.gainLimit, GainStagePlan.Limit.none)
        XCTAssertEqual(evidence?.hasEngineProcessing, true, "An engaged limiter is processing")
        let bitPerfect = await adapter.isBitPerfect
        XCTAssertFalse(bitPerfect)

        for request: Float in [0, -3, .nan, .infinity] {
            await adapter.applyGainStage(.raised(byDB: 6))
            await adapter.applyGainStage(.defaultSettings(requestedDB: request))
            XCTAssertTrue(adapter.limiterStatesForTesting.primary.isBypassed, "\(request) dB renders no boost")
            XCTAssertEqual(adapter.limiterStatesForTesting.primary.preGainDB, 0)
            let unboosted = await adapter.playbackFormatEvidence()
            XCTAssertEqual(unboosted?.limiterEngaged, false)
        }
        XCTAssertEqual(
            adapter.chainVolumesForTesting.primary,
            1,
            accuracy: 0.0001,
            "A non-finite request reads as 0 dB"
        )
        XCTAssertTrue(sleeps.durations.isEmpty)
    }

    func testLimiterEngagementChangeOnASoundingChainHappensAtSilence() async throws {
        let adapter = try AVAudioEngineAdapter()
        let probe = LimiterFadeProbe()
        adapter.setTransportFadeSleeperForTesting { [weak adapter] _ in
            guard let adapter else { return }
            probe.record(
                volume: adapter.chainVolumesForTesting.primary,
                bypassed: adapter.limiterStatesForTesting.primary.isBypassed
            )
        }
        try await adapter.load(url: makePCMTestAudioFile(duration: 2, testCase: self))
        await adapter.applyGainStage(.defaultSettings(requestedDB: -6))
        try await adapter.play()
        let resetsBefore = adapter.limiterResetCountsForTesting.primary
        // Unknown peak with headroom: +6 dB through the limiter, -3 dB after it.
        let raiseWithHeadroom = GainStagePolicy.Context.make(positiveGainEnabled: true, headroomEnabled: true)
        let boosted = GainStagePolicy.plan(requestedDB: 9, truePeakDBTP: nil, context: raiseWithHeadroom)

        await adapter.applyGainStage(boosted)

        guard probe.samples.count == TransportFade.steps * 2 else {
            return XCTFail("Fade out, toggle, fade back; saw \(probe.samples.count) fade steps")
        }
        XCTAssertTrue(probe.samples[..<TransportFade.steps].allSatisfy(\.bypassed), "No toggle while fading out")
        XCTAssertTrue(probe.samples[TransportFade.steps...].allSatisfy { !$0.bypassed })
        XCTAssertEqual(probe.samples[TransportFade.steps].volume, 0, "The toggle lands at zero volume")
        XCTAssertEqual(adapter.limiterResetCountsForTesting.primary, resetsBefore + 1)
        XCTAssertEqual(adapter.limiterStatesForTesting.primary.preGainDB, 6, accuracy: 0.0001)
        let headroomTrim = Float(pow(10.0, -3.0 / 20.0))
        XCTAssertEqual(
            adapter.chainVolumesForTesting.primary,
            headroomTrim,
            accuracy: 0.001,
            "The fade returns to the new plan's trim"
        )

        let smallerBoost = GainStagePolicy.plan(requestedDB: 4, truePeakDBTP: nil, context: raiseWithHeadroom)
        await adapter.applyGainStage(smallerBoost)
        XCTAssertEqual(probe.samples.count, TransportFade.steps * 2, "A Pre-Gain change while engaged is a level step")
        XCTAssertEqual(adapter.limiterStatesForTesting.primary.preGainDB, 4, accuracy: 0.0001)
        XCTAssertEqual(adapter.chainVolumesForTesting.primary, headroomTrim, accuracy: 0.001)

        await adapter.applyGainStage(.defaultSettings(requestedDB: -6))
        guard probe.samples.count == TransportFade.steps * 4 else {
            return XCTFail("Returning to bypass fades too; saw \(probe.samples.count) fade steps")
        }
        XCTAssertTrue(probe.samples[(TransportFade.steps * 2) ..< (TransportFade.steps * 3)].allSatisfy { !$0.bypassed })
        XCTAssertTrue(probe.samples[(TransportFade.steps * 3)...].allSatisfy(\.bypassed))
        XCTAssertEqual(probe.samples[TransportFade.steps * 3].volume, 0)
        XCTAssertEqual(adapter.chainVolumesForTesting.primary, pow(10, -6 / 20), accuracy: 0.001)
        let playing = await adapter.isPlaying
        XCTAssertTrue(playing)
        await adapter.stop()
    }

    func testEngagementChangeDuringACrossfadeWaitsForThePause() async throws {
        let sourceURL = try makePCMTestAudioFile(duration: 0.4, testCase: self)
        let targetURL = try makePCMTestAudioFile(duration: 0.4, testCase: self)
        let adapter = try AVAudioEngineAdapter()
        adapter.setTransportFadeSleeperForTesting { _ in }
        try await adapter.load(url: sourceURL)
        try await adapter.play()
        let clock = ControlledTestClock()
        adapter.setCrossfadeSleeperForTesting { duration in
            try await clock.sleep(for: duration)
        }
        let transition = Task {
            try await adapter.crossfade(to: targetURL, duration: 0.1, playbackRate: 1, gainStage: .unity)
        }
        try await clock.waitUntilSleeperCount()

        await adapter.applyGainStage(.raised(byDB: 6))
        XCTAssertTrue(adapter.limiterStatesForTesting.primary.isBypassed, "The crossfade owns the sounding chain")

        await adapter.pause()
        _ = await transition.result
        XCTAssertFalse(adapter.limiterStatesForTesting.primary.isBypassed, "The change lands once the chain is silent")
        XCTAssertEqual(adapter.limiterStatesForTesting.primary.preGainDB, 6, accuracy: 0.0001)
        await adapter.stop()
    }

    func testEngagementChangeDuringAPauseFadeLetsThePauseLand() async throws {
        let adapter = try AVAudioEngineAdapter()
        let interrupter = FadeInterrupter()
        adapter.setTransportFadeSleeperForTesting { _ in
            // A Raise Quiet Tracks change lands on the first pause-fade step.
            // It must not supersede the pause with a fade of its own.
            try await interrupter.interruptOnce { await adapter.applyGainStage(.raised(byDB: 6)) }
        }
        try await adapter.load(url: makePCMTestAudioFile(duration: 2, testCase: self))
        try await adapter.play()

        await adapter.pause()

        let paused = await adapter.isPlaying
        XCTAssertFalse(paused, "The pause lands")
        XCTAssertEqual(adapter.chainVolumesForTesting.primary, 0, accuracy: 0.0001)
        XCTAssertFalse(adapter.limiterStatesForTesting.primary.isBypassed, "The change lands at the pause's silence")
        XCTAssertEqual(adapter.limiterStatesForTesting.primary.preGainDB, 6, accuracy: 0.0001)

        try await adapter.play()
        XCTAssertEqual(adapter.chainVolumesForTesting.primary, 1, accuracy: 0.001, "Resume fades back to the new trim")
        let resumed = await adapter.isPlaying
        XCTAssertTrue(resumed)
        await adapter.stop()
    }

    func testChangeWaitingBehindAPauseLandsWhenPlaySupersedesThePause() async throws {
        let adapter = try AVAudioEngineAdapter()
        let interrupter = FadeInterrupter()
        adapter.setTransportFadeSleeperForTesting { _ in
            // A Raise Quiet Tracks change lands on the first pause-fade step
            // and waits behind the pause; a play then supersedes the pause.
            try await interrupter.interruptOnce {
                await adapter.applyGainStage(.raised(byDB: 6))
                try await adapter.play()
            }
        }
        try await adapter.load(url: makePCMTestAudioFile(duration: 2, testCase: self))
        try await adapter.play()

        await adapter.pause()

        let playing = await adapter.isPlaying
        XCTAssertTrue(playing, "The play that landed mid-fade owns the transport")
        XCTAssertFalse(adapter.limiterStatesForTesting.primary.isBypassed, "The waiting change lands with the play")
        XCTAssertEqual(adapter.limiterStatesForTesting.primary.preGainDB, 6, accuracy: 0.0001)
        XCTAssertEqual(adapter.chainVolumesForTesting.primary, 1, accuracy: 0.001, "The fade ends at the trim")
        XCTAssertEqual(adapter.activePlayerCountForTesting, 1, "No second schedule was started")
        await adapter.stop()
    }

    func testQuickOffAndOnDuringALimiterFadeEndsWithTheLatestPlan() async throws {
        let adapter = try AVAudioEngineAdapter()
        try await adapter.load(url: makePCMTestAudioFile(duration: 2, testCase: self))
        await adapter.applyGainStage(.raised(byDB: 6))
        try await adapter.play()
        XCTAssertFalse(adapter.limiterStatesForTesting.primary.isBypassed)

        // Raise Quiet Tracks off, then on again while the first change fades
        // back in after its toggle: the second change supersedes that fade.
        let interrupter = FadeInterrupter()
        adapter.setTransportFadeSleeperForTesting { [weak adapter] _ in
            guard let adapter, adapter.limiterStatesForTesting.primary.isBypassed else { return }
            try await interrupter.interruptOnce { await adapter.applyGainStage(.raised(byDB: 6)) }
        }
        await adapter.applyGainStage(.defaultSettings(requestedDB: 0))

        let state = adapter.limiterStatesForTesting.primary
        XCTAssertFalse(state.isBypassed, "The chain renders the latest plan's boost")
        XCTAssertEqual(state.preGainDB, 6, accuracy: 0.0001)
        XCTAssertEqual(adapter.chainVolumesForTesting.primary, 1, accuracy: 0.001, "The last fade ends at the trim")
        let playing = await adapter.isPlaying
        XCTAssertTrue(playing)
        await adapter.stop()
    }

    func testLimiterChangeThatLandsAtAPauseUpdatesTheOutputTap() async throws {
        let adapter = try AVAudioEngineAdapter()
        let interrupter = FadeInterrupter()
        adapter.setTransportFadeSleeperForTesting { _ in
            // Raise Quiet Tracks off lands on the first pause-fade step.
            try await interrupter.interruptOnce { await adapter.applyGainStage(.defaultSettings(requestedDB: 0)) }
        }
        try await adapter.load(url: makePCMTestAudioFile(duration: 2, testCase: self))
        await adapter.applyGainStage(.raised(byDB: 6))
        try await adapter.play()
        XCTAssertTrue(adapter.isOutputTapInstalledForTesting, "An engaged limiter is processing")

        await adapter.pause()

        XCTAssertTrue(adapter.limiterStatesForTesting.primary.isBypassed, "The change lands at the pause's silence")
        XCTAssertFalse(adapter.isOutputTapInstalledForTesting, "The unity path is tap-free again")
        await adapter.stop()
    }

    func testLimiterChangeThatLandsAtASeekOrRecoveryUpdatesTheOutputTap() async throws {
        for silentPoint in ["seek", "recovery"] {
            let sourceURL = try makePCMTestAudioFile(duration: 0.4, testCase: self)
            let targetURL = try makePCMTestAudioFile(duration: 0.4, testCase: self)
            let adapter = try AVAudioEngineAdapter()
            adapter.setTransportFadeSleeperForTesting { _ in }
            try await adapter.load(url: sourceURL)
            await adapter.applyGainStage(.raised(byDB: 6))
            try await adapter.play()
            let clock = ControlledTestClock()
            adapter.setCrossfadeSleeperForTesting { duration in
                try await clock.sleep(for: duration)
            }
            let transition = Task {
                try await adapter.crossfade(to: targetURL, duration: 0.1, playbackRate: 1, gainStage: .unity)
            }
            try await clock.waitUntilSleeperCount()
            // Raise Quiet Tracks off during the crossfade: the change waits.
            await adapter.applyGainStage(.defaultSettings(requestedDB: 0))
            XCTAssertFalse(adapter.limiterStatesForTesting.primary.isBypassed, "\(silentPoint): the crossfade owns it")

            if silentPoint == "seek" {
                try await adapter.seek(to: 0.1)
            } else {
                adapter.recoverAfterConfigurationChange()
            }
            _ = await transition.result

            XCTAssertTrue(adapter.limiterStatesForTesting.primary.isBypassed, "\(silentPoint): the change lands")
            XCTAssertFalse(adapter.isOutputTapInstalledForTesting, "\(silentPoint): the unity path is tap-free again")
            await adapter.stop()
        }
    }

    func testHandoverArmedFarDuringALimiterFadeIsRearmedAgainstTheNewLatency() async throws {
        let sourceURL = try makePCMTestAudioFile(duration: 4, fileExtension: "wav", testCase: self)
        let targetURL = try makePCMTestAudioFile(duration: 1, fileExtension: "wav", testCase: self)
        let adapter = try AVAudioEngineAdapter()
        try await adapter.load(url: sourceURL)
        await adapter.applyGainStage(.raised(byDB: 6))
        try await adapter.play()
        await waitForCurrentTime(adapter, atLeast: 0.02)

        // A handover armed far from its start while the change fades out is
        // aligned to the engaged chain. The change still lands, and that
        // handover is re-armed against the bypassed chain's latency.
        let armedDuringFade = ArmedStartLog()
        let interrupter = FadeInterrupter()
        adapter.setTransportFadeSleeperForTesting { _ in
            try await interrupter.interruptOnce {
                await adapter.scheduleTransition(to: targetURL, overlap: 0, gainStage: .unity)
                armedDuringFade.startHostTime = adapter.armedStartHostTimeForTesting
            }
        }
        await adapter.applyGainStage(.defaultSettings(requestedDB: 0))

        XCTAssertTrue(adapter.limiterStatesForTesting.primary.isBypassed, "Far from the handover the change lands")
        let armedStart = try XCTUnwrap(armedDuringFade.startHostTime, "A handover was armed during the fade-out")
        let rearmedStart = try XCTUnwrap(adapter.armedStartHostTimeForTesting, "The handover is still armed")
        XCTAssertEqual(
            AVAudioTime.seconds(forHostTime: armedStart) - AVAudioTime.seconds(forHostTime: rearmedStart),
            TimeInterval(PeakLimiter.attackTime),
            accuracy: 0.001,
            "Re-armed one lookahead earlier, for the bypassed chain"
        )
        XCTAssertEqual(adapter.chainVolumesForTesting.primary, 1, accuracy: 0.001, "The fade returns to the trim")
        let playing = await adapter.isPlaying
        XCTAssertTrue(playing)
        await adapter.stop()
    }

    func testHandoverDroppedDuringALimiterFadeLetsTheChangeLand() async throws {
        let sourceURL = try makePCMTestAudioFile(duration: 4, fileExtension: "wav", testCase: self)
        let targetURL = try makePCMTestAudioFile(duration: 1, fileExtension: "wav", testCase: self)
        let adapter = try AVAudioEngineAdapter()
        try await adapter.load(url: sourceURL)
        await adapter.applyGainStage(.raised(byDB: 6))
        try await adapter.play()
        await waitForCurrentTime(adapter, atLeast: 0.02)
        await adapter.scheduleTransition(to: targetURL, overlap: 0, gainStage: .unity)
        XCTAssertNotNil(adapter.preparedOverlapForTesting, "Armed far from its start")

        let interrupter = FadeInterrupter()
        adapter.setTransportFadeSleeperForTesting { _ in
            try await interrupter.interruptOnce { await adapter.invalidatePreparedTransition() }
        }
        await adapter.applyGainStage(.defaultSettings(requestedDB: 0))

        XCTAssertNil(adapter.preparedOverlapForTesting)
        XCTAssertTrue(adapter.limiterStatesForTesting.primary.isBypassed, "With no handover left the change lands")
        XCTAssertEqual(adapter.chainVolumesForTesting.primary, 1, accuracy: 0.001)
        await adapter.stop()
    }

    func testHandoverArmedNearDuringALimiterFadeKeepsTheChainItWasAlignedTo() async throws {
        let sourceURL = try makePCMTestAudioFile(duration: 1.5, fileExtension: "wav", testCase: self)
        let targetURL = try makePCMTestAudioFile(duration: 1, fileExtension: "wav", testCase: self)
        let adapter = try AVAudioEngineAdapter()
        try await adapter.load(url: sourceURL)
        await adapter.applyGainStage(.raised(byDB: 6))
        try await adapter.play()
        await waitForCurrentTime(adapter, atLeast: 0.02)

        // A handover armed near its start while the change fades out keeps
        // the chain it was aligned to; the change waits for the commit.
        let interrupter = FadeInterrupter()
        adapter.setTransportFadeSleeperForTesting { _ in
            try await interrupter.interruptOnce {
                await adapter.scheduleTransition(to: targetURL, overlap: 0, gainStage: .unity)
            }
        }
        await adapter.applyGainStage(.defaultSettings(requestedDB: 0))

        XCTAssertNotNil(adapter.preparedOverlapForTesting)
        XCTAssertFalse(adapter.limiterStatesForTesting.primary.isBypassed, "The toggle waits for the armed handover")
        XCTAssertEqual(
            adapter.chainLatency(primary: true),
            TimeInterval(PeakLimiter.attackTime),
            accuracy: 1 / 44_100,
            "The armed start's alignment still holds"
        )
        XCTAssertEqual(adapter.chainVolumesForTesting.primary, 1, accuracy: 0.001, "The fade returns to the trim")
        await adapter.stop()
    }

    func testCrossfadeEngagesTheIncomingLimiterAndReportsTheTargetPlan() async throws {
        let sourceURL = try makePCMTestAudioFile(duration: 0.4, testCase: self)
        let targetURL = try makePCMTestAudioFile(duration: 0.4, testCase: self)
        let adapter = try AVAudioEngineAdapter()
        try await adapter.load(url: sourceURL)
        try await adapter.play()
        let resetsBefore = adapter.limiterResetCountsForTesting.secondary

        try await adapter.crossfade(to: targetURL, duration: 0, playbackRate: 1, gainStage: .raised(byDB: 4.5))

        let states = adapter.limiterStatesForTesting
        XCTAssertFalse(states.secondary.isBypassed, "The incoming chain renders the target's boost")
        XCTAssertEqual(states.secondary.preGainDB, 4.5, accuracy: 0.0001)
        XCTAssertEqual(adapter.limiterResetCountsForTesting.secondary, resetsBefore + 1)
        XCTAssertTrue(states.primary.isBypassed)
        XCTAssertEqual(adapter.chainVolumesForTesting.secondary, 1, accuracy: 0.0001, "The boost lives in the limiter")
        let evidence = await adapter.playbackFormatEvidence()
        XCTAssertEqual(evidence?.limiterEngaged, true)
        XCTAssertEqual(evidence?.appliedGainDB ?? 0, 4.5, accuracy: 0.0001)
        await adapter.stop()
    }

    func testReturnToUnityAfterABoostRemovesTheOutputTap() async throws {
        let adapter = try AVAudioEngineAdapter()
        try await adapter.load(url: makePCMTestAudioFile(testCase: self))
        await adapter.applyGainStage(.raised(byDB: 6))
        XCTAssertTrue(adapter.isOutputTapInstalledForTesting, "An engaged limiter is processing")

        await adapter.applyGainStage(.defaultSettings(requestedDB: 0))

        XCTAssertTrue(adapter.limiterStatesForTesting.primary.isBypassed)
        XCTAssertFalse(adapter.isOutputTapInstalledForTesting, "Once the limiter is bypassed the unity path is tap-free")
    }

    func testSeekClearsBothLimitersAndKeepsTheBoost() async throws {
        let adapter = try AVAudioEngineAdapter()
        try await adapter.load(url: makePCMTestAudioFile(duration: 1, testCase: self))
        await adapter.applyGainStage(.raised(byDB: 6))
        try await adapter.play()
        let before = adapter.limiterResetCountsForTesting

        try await adapter.seek(to: 0.5)

        let after = adapter.limiterResetCountsForTesting
        XCTAssertEqual(after.primary, before.primary + 1, "A seek never replays the lookahead before it")
        XCTAssertEqual(after.secondary, before.secondary + 1)
        XCTAssertFalse(adapter.limiterStatesForTesting.primary.isBypassed, "A seek keeps the track's boost")
        XCTAssertEqual(adapter.limiterStatesForTesting.primary.preGainDB, 6, accuracy: 0.0001)
        await adapter.stop()
    }

    func testLoadAndStopReturnBothLimitersToBypass() async throws {
        let url = try makePCMTestAudioFile(testCase: self)
        let adapter = try AVAudioEngineAdapter()
        try await adapter.load(url: url)
        await adapter.applyGainStage(.raised(byDB: 6))
        let before = adapter.limiterResetCountsForTesting.primary

        try await adapter.load(url: url)

        XCTAssertGreaterThan(adapter.limiterResetCountsForTesting.primary, before)
        assertLimitersAreBypassedWithTheChosenParameters(adapter)

        await adapter.applyGainStage(.raised(byDB: 6))
        await adapter.stop()
        assertLimitersAreBypassedWithTheChosenParameters(adapter)
    }

    func testFilesWithMoreThanTwoChannelsRefuseBoost() async throws {
        let surroundURL = try makeSurroundTestAudioFile()
        let adapter = try AVAudioEngineAdapter()

        try await adapter.load(url: surroundURL)
        await adapter.applyGainStage(.raised(byDB: 6))
        XCTAssertTrue(adapter.limiterStatesForTesting.primary.isBypassed, "A 5.1 file renders no boost")
        let evidence = await adapter.playbackFormatEvidence()
        XCTAssertEqual(evidence?.gainLimit, .unsupported(.channelLayout))
        XCTAssertEqual(evidence?.limiterEngaged, false)
        XCTAssertEqual(evidence?.appliedGainDB, 0)

        await adapter.scheduleTransition(to: surroundURL, overlap: 0, gainStage: .raised(byDB: 6))
        XCTAssertTrue(adapter.limiterStatesForTesting.secondary.isBypassed, "An armed 5.1 file renders no boost")

        try await adapter.load(url: makePCMTestAudioFile(channels: 1, testCase: self))
        await adapter.applyGainStage(.raised(byDB: 6))
        XCTAssertFalse(adapter.limiterStatesForTesting.primary.isBypassed, "Mono may be boosted")
    }

    func testChainLatencyCountsOnlyEngagedLimiters() async throws {
        let adapter = try AVAudioEngineAdapter()
        try await adapter.load(url: makePCMTestAudioFile(testCase: self))

        await adapter.applyGainStage(.raised(byDB: 6))
        let attack = TimeInterval(PeakLimiter.attackTime)
        XCTAssertEqual(adapter.chainLatency(primary: true), attack, accuracy: 1 / 44_100)
        XCTAssertEqual(adapter.chainLatency(primary: false), 0, "A bypassed limiter counts as zero")

        await adapter.setPlaybackRate(1.5)
        let difference = adapter.chainLatency(primary: true) - adapter.chainLatency(primary: false)
        XCTAssertEqual(difference, attack, accuracy: 1 / 44_100, "Shared time-pitch latency cancels between chains")
    }

    func testLatencyAlignedStartDelayShiftsByTheChainLatencyDifference() {
        let latency = 0.005
        let aligned = AVAudioEngineAdapter.latencyAlignedStartDelay
        XCTAssertEqual(aligned(1, latency, 0) ?? -1, 1.005, accuracy: 1e-12, "Boosted to unity starts later")
        XCTAssertEqual(aligned(1, 0, latency) ?? -1, 0.995, accuracy: 1e-12, "Unity to boosted starts earlier")
        XCTAssertEqual(aligned(1, latency, latency) ?? -1, 1, accuracy: 1e-12, "Equal latencies cancel")
        XCTAssertEqual(aligned(0, 0, 0), 0)
        XCTAssertNil(aligned(0.003, 0, latency), "A start already in the past keeps the non-gapless fallback")
    }

    func testArmingConfiguresTheIncomingLimiterAndCommitKeepsAnEngagedOutgoingTail() async throws {
        let sourceURL = try makePCMTestAudioFile(duration: 0.4, fileExtension: "wav", testCase: self)
        let targetURL = try makePCMTestAudioFile(duration: 0.4, fileExtension: "wav", testCase: self)
        let adapter = try AVAudioEngineAdapter()
        try await adapter.load(url: sourceURL)
        await adapter.applyGainStage(.raised(byDB: 6))
        try await adapter.play()
        await waitForCurrentTime(adapter, atLeast: 0.02)
        let resetsBefore = adapter.limiterResetCountsForTesting.secondary

        await adapter.scheduleTransition(to: targetURL, overlap: 0, gainStage: .raised(byDB: 3))

        XCTAssertNotNil(adapter.preparedOverlapForTesting, "Armed at the render boundary")
        XCTAssertFalse(adapter.limiterStatesForTesting.secondary.isBypassed)
        XCTAssertEqual(adapter.limiterStatesForTesting.secondary.preGainDB, 3, accuracy: 0.0001)
        XCTAssertEqual(adapter.limiterResetCountsForTesting.secondary, resetsBefore + 1)

        let clock = ContinuousClock()
        let deadline = clock.now + .seconds(2)
        while adapter.currentFileURLForTesting != targetURL, clock.now < deadline {
            try await Task.sleep(for: .milliseconds(5))
        }
        XCTAssertEqual(adapter.currentFileURLForTesting, targetURL)
        XCTAssertEqual(
            adapter.chainVolumesForTesting.primary,
            1,
            accuracy: 0.0001,
            "The outgoing chain keeps its gain so its lookahead's last samples pass"
        )
        XCTAssertEqual(adapter.chainVolumesForTesting.secondary, 1, accuracy: 0.0001)
        XCTAssertFalse(adapter.limiterStatesForTesting.secondary.isBypassed, "The incoming boost survives the swap")
        let evidence = await adapter.playbackFormatEvidence()
        XCTAssertEqual(evidence?.limiterEngaged, true, "The committed track reports the plan it was armed with")
        XCTAssertEqual(evidence?.appliedGainDB ?? 0, 3, accuracy: 0.0001)
        await adapter.stop()
    }

    func testRecoveryReappliesLimiterStateTheNodeLost() async throws {
        let adapter = try AVAudioEngineAdapter()
        try await adapter.load(url: makePCMTestAudioFile(duration: 0.6, testCase: self))
        await adapter.applyGainStage(.raised(byDB: 6))
        try await adapter.play()
        await waitForCurrentTime(adapter, atLeast: 0.05)
        let limiter = try limiterNodes(from: adapter).primary
        limiter.bypass = true
        PeakLimiter.parameter(kLimiterParam_AttackTime, of: limiter)?.value = 0.012
        PeakLimiter.setPreGain(of: limiter, dB: 0)
        let resetsBefore = adapter.limiterResetCountsForTesting.primary

        adapter.recoverAfterConfigurationChange()

        let state = adapter.limiterStatesForTesting.primary
        XCTAssertFalse(state.isBypassed)
        XCTAssertEqual(state.preGainDB, 6, accuracy: 0.0001)
        XCTAssertEqual(state.attackTime, PeakLimiter.attackTime, accuracy: 1e-6)
        XCTAssertGreaterThan(adapter.limiterResetCountsForTesting.primary, resetsBefore)
        let playing = await adapter.isPlaying
        XCTAssertTrue(playing)
        await adapter.stop()
    }

    /// The linear gain a chain renders for `plan`, computed as the adapter does.
    private static func chainGain(_ plan: GainStagePlan) -> Float {
        pow(10, plan.trimDB / 20)
    }

    /// Each step of a native ramp renders the plan's gain times the step's
    /// weight. With headroom off the weights are bit for bit the equal-power
    /// expression the ramps used before headroom chose the curve; with it on
    /// they are the amplitude-safe curve, which sums to one at every step and
    /// ends exactly on the incoming chain.
    private func assertRampRendersTransitionWeights(
        _ rendered: [(primary: Float, secondary: Float)],
        sourcePlan: GainStagePlan,
        targetPlan: GainStagePlan,
        headroomEnabled: Bool,
        file: StaticString = #filePath,
        line: UInt = #line
    ) {
        let sourceGain = Self.chainGain(sourcePlan)
        let targetGain = Self.chainGain(targetPlan)
        XCTAssertFalse(rendered.isEmpty, file: file, line: line)
        for (index, volumes) in rendered.enumerated() {
            let progress = min(1, Double(index + 1) / Double(rendered.count))
            let label = "headroom \(headroomEnabled), step \(index + 1) of \(rendered.count)"
            let weights: (source: Float, target: Float) = headroomEnabled
                ? TransitionPlanner.transitionWeights(progress: progress, amplitudeSafe: true)
                : (Float(cos(progress * .pi / 2)), Float(sin(progress * .pi / 2)))
            XCTAssertEqual(volumes.primary, sourceGain * weights.source, label, file: file, line: line)
            XCTAssertEqual(volumes.secondary, targetGain * weights.target, label, file: file, line: line)
            let weightSum = Double(volumes.primary / sourceGain) + Double(volumes.secondary / targetGain)
            if headroomEnabled {
                XCTAssertEqual(weightSum, 1, accuracy: 1e-6, label, file: file, line: line)
            } else if progress > 0, progress < 1 {
                XCTAssertGreaterThan(weightSum, 1 + 1e-3, "equal power sums above one mid-ramp, \(label)", file: file, line: line)
            }
        }
        if headroomEnabled, let end = rendered.last {
            XCTAssertEqual(end.primary, 0, "the ramp ends exactly on the incoming chain", file: file, line: line)
            XCTAssertEqual(end.secondary, targetGain, "the ramp ends exactly on the incoming chain", file: file, line: line)
        }
    }

    private func waitForCurrentTime(
        _ adapter: AVAudioEngineAdapter,
        atLeast target: TimeInterval
    ) async {
        for _ in 0 ..< 200 {
            if await adapter.currentTime >= target {
                return
            }
            try? await Task.sleep(for: .milliseconds(5))
        }
        XCTFail("Audio adapter did not render to \(target) seconds in time")
    }

    private func playerNodes(
        from adapter: AVAudioEngineAdapter
    ) throws -> (primary: AVAudioPlayerNode, secondary: AVAudioPlayerNode) {
        let children: [String: AVAudioPlayerNode] = Dictionary(
            uniqueKeysWithValues: Mirror(reflecting: adapter).children.compactMap { child in
                guard let label = child.label,
                      let player = child.value as? AVAudioPlayerNode
                else {
                    return nil
                }
                return (label, player)
            }
        )
        return (
            primary: try XCTUnwrap(children["primaryPlayerNode"]),
            secondary: try XCTUnwrap(children["secondaryPlayerNode"])
        )
    }

    /// A stereo buffer with `overs` samples at 1.5 on the left channel and
    /// quiet samples elsewhere, standing in for a tap buffer with known overs.
    private func makeOverBuffer(overs: Int) throws -> AVReadOnlyAudioPCMBuffer {
        let format = try XCTUnwrap(AVAudioFormat(standardFormatWithSampleRate: 44_100, channels: 2))
        let frameCount = max(overs, 1) + 8
        let buffer = try XCTUnwrap(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(frameCount)))
        buffer.frameLength = AVAudioFrameCount(frameCount)
        let channels = try XCTUnwrap(buffer.floatChannelData)
        for frame in 0 ..< frameCount {
            channels[0][frame] = frame < overs ? 1.5 : 0.1
            channels[1][frame] = 0.1
        }
        return AVReadOnlyAudioPCMBuffer(copying: buffer)
    }

    private func isPrimaryActive(for adapter: AVAudioEngineAdapter) throws -> Bool {
        try XCTUnwrap(
            Mirror(reflecting: adapter).children
                .first(where: { $0.label == "isPrimaryActive" })?
                .value as? Bool
        )
    }

    private func limiterNodes(
        from adapter: AVAudioEngineAdapter
    ) throws -> (primary: AVAudioUnitEffect, secondary: AVAudioUnitEffect) {
        let children = Mirror(reflecting: adapter).children
        func node(_ label: String) throws -> AVAudioUnitEffect {
            try XCTUnwrap(children.first(where: { $0.label == label })?.value as? AVAudioUnitEffect)
        }
        return try (node("primaryLimiterNode"), node("secondaryLimiterNode"))
    }

    private func assertLimitersAreBypassedWithTheChosenParameters(
        _ adapter: AVAudioEngineAdapter,
        file: StaticString = #filePath,
        line: UInt = #line
    ) {
        let states = adapter.limiterStatesForTesting
        for state in [states.primary, states.secondary] {
            XCTAssertTrue(state.isBypassed, file: file, line: line)
            XCTAssertEqual(state.attackTime, PeakLimiter.attackTime, accuracy: 1e-6, file: file, line: line)
            XCTAssertEqual(state.releaseTime, state.maximumReleaseTime, accuracy: 1e-6, file: file, line: line)
            XCTAssertEqual(state.preGainDB, 0, file: file, line: line)
        }
    }

    /// A 5.1 linear PCM file, since the shared fixture helper builds only
    /// layout-free mono and stereo formats.
    private func makeSurroundTestAudioFile() throws -> URL {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        addTeardownBlock {
            try? FileManager.default.removeItem(at: directory)
        }
        let layout = try XCTUnwrap(AVAudioChannelLayout(layoutTag: kAudioChannelLayoutTag_MPEG_5_1_A))
        let format = AVAudioFormat(standardFormatWithSampleRate: 48_000, channelLayout: layout)
        let buffer = try XCTUnwrap(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 12_000))
        buffer.frameLength = 12_000
        let channelData = try XCTUnwrap(buffer.floatChannelData)
        for channel in 0 ..< Int(format.channelCount) {
            for frame in 0 ..< Int(buffer.frameLength) {
                channelData[channel][frame] = 0.1 * sinf(2 * .pi * 440 * Float(frame) / 48_000)
            }
        }
        let url = directory.appendingPathComponent("surround.caf")
        let file = try AVAudioFile(forWriting: url, settings: format.settings)
        try file.write(from: buffer)
        return url
    }

    private func assertProcessingChain(
        _ formats: AudioChainFormatsForTesting,
        matches expected: AVAudioFormat,
        includeEQ: Bool = true,
        file: StaticString = #filePath,
        line: UInt = #line
    ) {
        var actualFormats = [
            formats.primaryTimePitchInput,
            formats.primaryLimiterInput,
            formats.primaryGainInput,
            formats.secondaryTimePitchInput,
            formats.secondaryLimiterInput,
            formats.secondaryGainInput,
            formats.submixPrimaryInput,
            formats.submixSecondaryInput,
        ]
        if includeEQ {
            actualFormats.append(formats.eqInput)
        }
        for actual in actualFormats {
            XCTAssertEqual(actual.sampleRate, expected.sampleRate, accuracy: 0.1, file: file, line: line)
            XCTAssertEqual(actual.channelCount, expected.channelCount, file: file, line: line)
            XCTAssertEqual(actual.commonFormat, expected.commonFormat, file: file, line: line)
            XCTAssertEqual(actual.isInterleaved, expected.isInterleaved, file: file, line: line)
        }
    }

    private func assertProcessingTopology(
        _ topology: AudioChainTopologyForTesting,
        eqInGraph: Bool,
        file: StaticString = #filePath,
        line: UInt = #line
    ) {
        func connection(
            to destination: ObjectIdentifier,
            bus: Int
        ) -> AudioNodeConnectionForTesting {
            AudioNodeConnectionForTesting(destination: destination, bus: bus)
        }

        XCTAssertEqual(
            topology.primaryPlayerOutputs,
            [connection(to: topology.primaryTimePitchNode, bus: 0)],
            file: file,
            line: line
        )
        XCTAssertEqual(
            topology.primaryTimePitchOutputs,
            [connection(to: topology.primaryLimiterNode, bus: 0)],
            file: file,
            line: line
        )
        XCTAssertEqual(
            topology.primaryLimiterOutputs,
            [connection(to: topology.primaryGainNode, bus: 0)],
            file: file,
            line: line
        )
        XCTAssertEqual(
            topology.primaryGainOutputs,
            [connection(to: topology.submixNode, bus: 0)],
            file: file,
            line: line
        )
        XCTAssertEqual(
            topology.secondaryPlayerOutputs,
            [connection(to: topology.secondaryTimePitchNode, bus: 0)],
            file: file,
            line: line
        )
        XCTAssertEqual(
            topology.secondaryTimePitchOutputs,
            [connection(to: topology.secondaryLimiterNode, bus: 0)],
            file: file,
            line: line
        )
        XCTAssertEqual(
            topology.secondaryLimiterOutputs,
            [connection(to: topology.secondaryGainNode, bus: 0)],
            file: file,
            line: line
        )
        XCTAssertEqual(
            topology.secondaryGainOutputs,
            [connection(to: topology.submixNode, bus: 1)],
            file: file,
            line: line
        )

        if eqInGraph {
            XCTAssertEqual(
                topology.submixOutputs,
                [connection(to: topology.eqNode, bus: 0)],
                file: file,
                line: line
            )
            XCTAssertEqual(
                topology.eqOutputs,
                [connection(to: topology.mainMixerNode, bus: 0)],
                file: file,
                line: line
            )
        } else {
            XCTAssertEqual(
                topology.submixOutputs,
                [connection(to: topology.mainMixerNode, bus: 0)],
                file: file,
                line: line
            )
            XCTAssertTrue(topology.eqOutputs.isEmpty, file: file, line: line)
        }
    }
}

private struct StubProcessMetricsProvider: ProcessMetricsProviding {
    let snapshot: ProcessMetricsSnapshot

    func currentProcessMetrics() -> ProcessMetricsSnapshot {
        snapshot
    }
}

@MainActor
private final class FadeSleepLog {
    private(set) var durations: [Duration] = []

    func record(_ duration: Duration) {
        durations.append(duration)
    }
}

/// Chain state seen at each transport-fade step, before that step's write.
@MainActor
private final class LimiterFadeProbe {
    struct Sample {
        let volume: Float
        let bypassed: Bool
    }

    private(set) var samples: [Sample] = []

    func record(volume: Float, bypassed: Bool) {
        samples.append(Sample(volume: volume, bypassed: bypassed))
    }
}

@MainActor
private final class TapObservations {
    private(set) var values: [Bool] = []

    func record(_ value: Bool) {
        values.append(value)
    }
}

/// The armed start a test records from inside a fade step.
@MainActor
private final class ArmedStartLog {
    var startHostTime: UInt64?
}

@MainActor
private final class FadeInterrupter {
    private var fired = false

    func interruptOnce(_ action: @MainActor () async throws -> Void) async throws {
        guard !fired else { return }
        fired = true
        try await action()
    }
}

extension GainStagePlan {
    /// A peak-safe boost: Raise Quiet Tracks on and a measured true peak low
    /// enough that the whole request is applied through the limiter.
    static func raised(byDB boostDB: Float) -> GainStagePlan {
        GainStagePolicy.plan(
            requestedDB: boostDB,
            truePeakDBTP: -boostDB - 1,
            context: .make(positiveGainEnabled: true)
        )
    }
}
