@testable import Fonic_HiFi
import AVFoundation
import Synchronization
import XCTest

final class OutputOverCounterTests: XCTestCase {
    func testKnownOversGiveTheExactCountAndPeak() throws {
        let counter = OutputOverCounter()

        try counter.record(makeBuffer(channels: [[0.5, 1.25, -1.5, 0.9, 2.0, -0.25]]))

        XCTAssertEqual(counter.sampleCount, 3)
        XCTAssertEqual(counter.peakMagnitude, 2.0)
        let summary = try XCTUnwrap(counter.summary(isCounting: true))
        XCTAssertEqual(summary.sampleCount, 3)
        XCTAssertEqual(try XCTUnwrap(summary.peakDBFS), 20 * log10(Float(2)), accuracy: 0.0001)
        XCTAssertTrue(summary.isCounting)
    }

    func testCountAndPeakAccumulateAcrossBuffers() throws {
        let counter = OutputOverCounter()

        try counter.record(makeBuffer(channels: [[1.1, 0.2]]))
        try counter.record(makeBuffer(channels: [[0.3, -1.05, 1.02]]))

        XCTAssertEqual(counter.sampleCount, 3)
        XCTAssertEqual(counter.peakMagnitude, 1.1, "A later, lower buffer does not lower the peak")
    }

    func testSamplesAtFullScaleAreNotOvers() throws {
        let counter = OutputOverCounter()

        try counter.record(makeBuffer(channels: [[1.0, -1.0, 0.5, -1.0]]))

        XCTAssertEqual(counter.sampleCount, 0)
        let summary = try XCTUnwrap(counter.summary(isCounting: true))
        XCTAssertEqual(summary.sampleCount, 0)
        XCTAssertEqual(try XCTUnwrap(summary.peakDBFS), 0, accuracy: 0.0001)
    }

    func testNaNIsSkippedAndDoesNotHideOvers() throws {
        let counter = OutputOverCounter()

        try counter.record(makeBuffer(channels: [[.nan, 0.4, 1.5, .nan, -0.2]]))
        XCTAssertEqual(counter.sampleCount, 1, "NaN is not an over, and it must not mask the real one")
        XCTAssertEqual(counter.peakMagnitude, 1.5)

        try counter.record(makeBuffer(channels: [[.nan, 0.5]]))
        XCTAssertEqual(counter.sampleCount, 1)
        XCTAssertEqual(counter.peakMagnitude, 1.5)
        XCTAssertFalse(counter.peakMagnitude.isNaN)
    }

    func testInfiniteSamplesCountAsOversWithoutBecomingThePeak() throws {
        let counter = OutputOverCounter()

        try counter.record(makeBuffer(channels: [[.infinity, -.infinity, 1.25]]))

        XCTAssertEqual(counter.sampleCount, 3)
        XCTAssertEqual(counter.peakMagnitude, 1.25, "The reported peak is the highest finite level")
    }

    func testSilenceHasNoPeak() throws {
        let counter = OutputOverCounter()

        try counter.record(makeBuffer(channels: [[0, 0, 0]]))

        let summary = try XCTUnwrap(counter.summary(isCounting: true))
        XCTAssertEqual(summary.sampleCount, 0)
        XCTAssertNil(summary.peakDBFS)
    }

    func testResetClearsCountAndPeak() throws {
        let counter = OutputOverCounter()
        try counter.record(makeBuffer(channels: [[1.5, -2.5]]))
        XCTAssertEqual(counter.sampleCount, 2)

        counter.reset()

        XCTAssertEqual(counter.sampleCount, 0)
        XCTAssertEqual(counter.peakMagnitude, 0)
        XCTAssertNil(counter.summary(isCounting: false))
        try counter.record(makeBuffer(channels: [[0.25]]))
        XCTAssertEqual(counter.peakMagnitude, 0.25, "The new track's peak starts from silence")
    }

    func testMultiChannelBuffersCountEveryChannel() throws {
        let counter = OutputOverCounter()

        try counter.record(makeBuffer(channels: [
            [0.1, 1.2, 0.3],
            [-1.4, 0.2, -1.1],
            [0.0, 0.0, 0.0],
            [0.5, 0.5, 3.0],
            [1.0, 1.0, 1.0],
            [-0.9, 1.01, 0.2],
        ]))

        XCTAssertEqual(counter.sampleCount, 5)
        XCTAssertEqual(counter.peakMagnitude, 3.0)
    }

    func testInterleavedBuffersReadEachChannelAtItsStride() throws {
        let counter = OutputOverCounter()

        try counter.record(makeBuffer(channels: [[1.5, 0.1, 0.2], [0.3, -2.0, 1.25]], interleaved: true))

        XCTAssertEqual(counter.sampleCount, 3)
        XCTAssertEqual(counter.peakMagnitude, 2.0)
    }

    func testSummaryIsNilOnlyWhenNotCountingAndNoOversWereCounted() throws {
        let counter = OutputOverCounter()
        XCTAssertNil(counter.summary(isCounting: false), "Nothing counted and not counting: not measured")
        XCTAssertEqual(counter.summary(isCounting: true)?.sampleCount, 0)

        try counter.record(makeBuffer(channels: [[1.25]]))
        let stopped = try XCTUnwrap(
            counter.summary(isCounting: false),
            "Overs that happened earlier in the track stay reported after counting stops"
        )
        XCTAssertEqual(stopped.sampleCount, 1)
        XCTAssertFalse(stopped.isCounting)
    }

    /// Precondition for the over counter's placement (§7): a tap on the main
    /// mixer's bus 0 must see the mixer's output after `outputVolume`, which
    /// carries the EQ preamp. Rendered offline through the production tap.
    func testMainMixerTapSeesTheOutputAfterOutputVolume() throws {
        let unity = try renderThroughMainMixerTap(outputVolume: 1, level: 1.5)
        XCTAssertEqual(unity.renderedPeak, 1.5, accuracy: 0.0001, "The float mixer does not clip at full scale")
        XCTAssertGreaterThan(unity.renderedOvers, 0)
        XCTAssertEqual(unity.tapOvers, unity.renderedOvers, "The tap counts exactly the rendered overs")
        XCTAssertEqual(unity.tapPeak, unity.renderedPeak, accuracy: 0.0001)

        let halved = try renderThroughMainMixerTap(outputVolume: 0.5, level: 1.5)
        XCTAssertEqual(halved.renderedPeak, 0.75, accuracy: 0.0001)
        XCTAssertEqual(halved.tapPeak, 0.75, accuracy: 0.0001, "The tap sees the level after outputVolume")
        XCTAssertEqual(halved.tapOvers, 0)
        XCTAssertEqual(halved.renderedOvers, 0)
    }

    private struct TapRenderResult {
        let renderedPeak: Float
        let renderedOvers: Int
        let tapPeak: Float
        let tapOvers: Int
    }

    private func renderThroughMainMixerTap(outputVolume: Float, level: Float) throws -> TapRenderResult {
        let format = try XCTUnwrap(AVAudioFormat(standardFormatWithSampleRate: 48_000, channels: 2))
        let engine = AVAudioEngine()
        try engine.enableManualRenderingMode(.offline, format: format, maximumFrameCount: 4_096)
        let player = AVAudioPlayerNode()
        engine.attach(player)
        try engine.connectNode(player, to: engine.mainMixerNode, format: format)
        engine.mainMixerNode.outputVolume = outputVolume

        let sourceFrames = 24_000
        let source = try XCTUnwrap(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(sourceFrames)))
        source.frameLength = AVAudioFrameCount(sourceFrames)
        let sourceChannels = try XCTUnwrap(source.floatChannelData)
        for channel in 0 ..< 2 {
            for frame in 0 ..< sourceFrames {
                sourceChannels[channel][frame] = frame.isMultiple(of: 2) ? level : -level
            }
        }

        let discontinuities = RenderDiscontinuityCounter()
        let overs = OutputOverCounter()
        let delivered = DeliveredFrames()
        let productionTap = AVAudioEngineAdapter.makeOutputTap(discontinuities: discontinuities, overs: overs)
        try engine.mainMixerNode.installAudioTap(
            onBus: 0,
            bufferSize: 4_096,
            format: engine.mainMixerNode.outputFormat(forBus: 0)
        ) { buffer, when in
            productionTap(buffer, when)
            delivered.add(buffer.frameLength)
        }
        defer { engine.mainMixerNode.removeTap(onBus: 0) }

        try engine.start()
        player.scheduleBuffer(AVReadOnlyAudioPCMBuffer(copying: source))
        try player.playAudio()

        let output = try XCTUnwrap(
            AVAudioPCMBuffer(pcmFormat: engine.manualRenderingFormat, frameCapacity: 4_096)
        )
        var renderedFrames = 0
        var renderedPeak: Float = 0
        var renderedOvers = 0
        while renderedFrames < sourceFrames + 4_096 {
            let status = try engine.renderOffline(4_096, to: output)
            XCTAssertEqual(status, .success)
            guard status == .success else { break }
            let channels = try XCTUnwrap(output.floatChannelData)
            for channel in 0 ..< Int(output.format.channelCount) {
                for frame in 0 ..< Int(output.frameLength) {
                    let magnitude = abs(channels[channel][frame])
                    renderedPeak = max(renderedPeak, magnitude)
                    if magnitude > 1 {
                        renderedOvers += 1
                    }
                }
            }
            renderedFrames += Int(output.frameLength)
        }

        // The tap delivers whole buffers, so the trailing partial buffer of
        // silence may stay undelivered; every frame carrying the source must
        // arrive.
        let deadline = Date().addingTimeInterval(2)
        while delivered.frames < sourceFrames, Date() < deadline {
            Thread.sleep(forTimeInterval: 0.01)
        }
        engine.stop()
        XCTAssertGreaterThanOrEqual(delivered.frames, sourceFrames, "The tap saw every frame of the source")

        return TapRenderResult(
            renderedPeak: renderedPeak,
            renderedOvers: renderedOvers,
            tapPeak: overs.peakMagnitude,
            tapOvers: overs.sampleCount
        )
    }

    /// Fills the buffer list directly: `AVReadOnlyAudioPCMBuffer(copying:)`
    /// drops the tail of an interleaved buffer in the iOS 27.1 SDK.
    private func makeBuffer(channels: [[Float]], interleaved: Bool = false) throws -> AVReadOnlyAudioPCMBuffer {
        let frameCount = try XCTUnwrap(channels.first?.count)
        let layout = try XCTUnwrap(
            AVAudioChannelLayout(layoutTag: kAudioChannelLayoutTag_DiscreteInOrder | AudioChannelLayoutTag(channels.count))
        )
        let format = AVAudioFormat(
            commonFormat: .pcmFormatFloat32,
            sampleRate: 48_000,
            interleaved: interleaved,
            channelLayout: layout
        )
        return try AVReadOnlyAudioPCMBuffer(format: format, frameCapacity: frameCount) { list in
            let buffers = UnsafeMutableAudioBufferListPointer(list)
            for (index, audioBuffer) in buffers.enumerated() {
                guard let data = audioBuffer.mData?.assumingMemoryBound(to: Float.self) else { continue }
                if interleaved {
                    for frame in 0 ..< frameCount {
                        for channel in channels.indices {
                            data[frame * channels.count + channel] = channels[channel][frame]
                        }
                    }
                } else {
                    for frame in 0 ..< frameCount {
                        data[frame] = channels[index][frame]
                    }
                }
                buffers[index].mDataByteSize = UInt32(
                    frameCount * Int(audioBuffer.mNumberChannels) * MemoryLayout<Float>.size
                )
            }
        }
    }
}

private final class DeliveredFrames: Sendable {
    private let count = Atomic<Int>(0)

    func add(_ frames: Int) {
        count.wrappingAdd(frames, ordering: .relaxed)
    }

    var frames: Int {
        count.load(ordering: .relaxed)
    }
}
