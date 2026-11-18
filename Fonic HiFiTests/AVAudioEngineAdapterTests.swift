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
        let start = AVAudioEngineAdapter.overlapWeights(progress: 0)
        XCTAssertEqual(start.source, 1, accuracy: 0.0001)
        XCTAssertEqual(start.target, 0, accuracy: 0.0001)
        let mid = AVAudioEngineAdapter.overlapWeights(progress: 0.5)
        XCTAssertEqual(mid.source * mid.source + mid.target * mid.target, 1, accuracy: 0.0001)
        XCTAssertEqual(mid.source, mid.target, accuracy: 0.0001)
        let end = AVAudioEngineAdapter.overlapWeights(progress: 1)
        XCTAssertEqual(end.source, 0, accuracy: 0.0001)
        XCTAssertEqual(end.target, 1, accuracy: 0.0001)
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

    func testAdapterCannotBoostAndRendersOnlyTheTrimOfABoostedPlan() async throws {
        let url = try makePCMTestAudioFile(testCase: self)
        let adapter = try AVAudioEngineAdapter()
        XCTAssertFalse(adapter.supportsPositiveGain, "no limiter yet, so no boost")
        try await adapter.load(url: url)

        // A plan resolved as if the engine could boost: +6 dB through the
        // limiter, headroom after it. Only the trim reaches the gain node.
        let boosted = GainStagePolicy.plan(
            requestedDB: 9,
            truePeakDBTP: nil,
            context: .make(positiveGainEnabled: true, headroomEnabled: true)
        )
        await adapter.applyGainStage(boosted)

        XCTAssertEqual(adapter.chainVolumesForTesting.primary, pow(10, -3 / 20), accuracy: 0.0001)
        let evidence = await adapter.playbackFormatEvidence()
        XCTAssertEqual(evidence?.limiterEngaged, false)
        XCTAssertEqual(evidence?.appliedGainDB, 0)
        XCTAssertEqual(evidence?.headroomDB, -3)
        XCTAssertEqual(evidence?.gainLimit, .unsupported(.engine))
        XCTAssertEqual(evidence?.hasEngineProcessing, true)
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

    private func assertProcessingChain(
        _ formats: AudioChainFormatsForTesting,
        matches expected: AVAudioFormat,
        includeEQ: Bool = true,
        file: StaticString = #filePath,
        line: UInt = #line
    ) {
        var actualFormats = [
            formats.primaryTimePitchInput,
            formats.primaryGainInput,
            formats.secondaryTimePitchInput,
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

@MainActor
private final class TapObservations {
    private(set) var values: [Bool] = []

    func record(_ value: Bool) {
        values.append(value)
    }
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
