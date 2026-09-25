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

    @Test("crossfade uses engine configuration without arming a gapless transition")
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
        #expect(harness.engine.preparedURLs.isEmpty)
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
            Array(sessionManager.eventLog.prefix(2)) == [
                "setPreferredSampleRate",
                "activateAudioSession",
            ]
        )
    }

    @Test("Route renegotiation reuses the active source sample rate")
    @MainActor
    func renegotiatePreferredSampleRateUsesActiveSourceRate() async throws {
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
        await harness.controller.renegotiatePreferredSampleRate()

        #expect(sessionManager.preferredSampleRates == [96_000, 96_000])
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
        artworkDataProvider: PlaybackArtworkDataProvider? = nil
    ) -> PlaybackControllerHarness {
        let stateManager = PlaybackStateManager(enableTransitionValidation: false)
        let queueManager = AudioQueueManager()
        let uiState = AudioUIState()
        let engine = PlaybackControllerEngineStub()
        let factory = PlaybackControllerEngineFactoryStub(
            engine: replacementEngine ?? engine
        )
        let monitor = PlaybackControllerMonitorStub()
        let manager = AudioEngineManager(
            configuration: configuration,
            engineFactory: factory,
            monitor: monitor
        )
        manager.overrideCurrentEngine(engine, type: .avAudioEngine, format: .flac)

        let resolvedSessionManager = sessionManager ?? AudioSessionManager()
        let controller = PlaybackController(
            sessionManager: resolvedSessionManager,
            formatDetectionManager: formatDetectionManager ?? AudioFormatDetectionManager(),
            validator: BitPerfectValidator(),
            stateManager: stateManager,
            queueManager: queueManager,
            engineManager: manager,
            progressTimer: ProgressTimerManager(),
            uiState: uiState,
            diagnosticsHandler: { _, _ in },
            artworkDataProvider: artworkDataProvider
        )

        return PlaybackControllerHarness(
            controller: controller,
            stateManager: stateManager,
            queueManager: queueManager,
            uiState: uiState,
            engine: engine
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

    init(engine: AudioEngineService) {
        self.engine = engine
    }

    func selectEngineType(for _: AudioFormat, configuration _: AudioEngineConfiguration) -> AudioEngineType {
        .avAudioEngine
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
        let gainDB: Float
    }

    var currentTimeValue: TimeInterval = 0
    var durationValue: TimeInterval = 120
    var isPlayingValue = false
    var volumeValue: Float = 1
    var stopCallCount = 0
    var pauseCallCount = 0
    var loadedURLs: [URL] = []
    var seekPositions: [TimeInterval] = []
    var preparedURLs: [URL] = []
    var crossfadeCalls: [CrossfadeCall] = []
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
        isPlayingValue = false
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
    func applyReplayGain(_: Float) async {}
    func configure(with _: AudioEngineConfiguration) async throws {}

    func prepareNext(url: URL) async {
        preparedURLs.append(url)
    }

    func invalidatePreparedTransition() async {}

    func crossfade(to url: URL, duration: TimeInterval, playbackRate: Double, gainDB: Float) async throws {
        crossfadeCalls.append(
            CrossfadeCall(url: url, duration: duration, playbackRate: playbackRate, gainDB: gainDB)
        )
        currentTimeValue = 0
        isPlayingValue = true
    }

    var metricsAvailability: AudioMetricsAvailability { .available }

    func availableMetrics() async -> AudioMetrics? {
        .empty
    }

    func collectMetrics() async {}
}
