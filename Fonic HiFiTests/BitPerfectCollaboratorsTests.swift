import AVFoundation
@testable import Fonic_HiFi
import XCTest

@MainActor
final class BitPerfectCollaboratorsTests: XCTestCase {
    func testProcessingAnalyzerDetectsMultipleProcessingStages() {
        let analyzer = BitPerfectProcessingAnalyzer()
        let context = AudioSessionProcessingContext(
            isOtherAudioPlaying: true,
            outputVolume: 0.5,
            mode: .voiceChat,
            hasSpatialAudioEnabled: true,
            outputRoutes: [.usbAudio],
        )

        let detection = analyzer.detectProcessing(context: context)
        let detectedTypes = Set(detection.stages.map(\.type))

        // The validator grades system volume once; the analyzer used to
        // append a second volume stage, so it now only reports the level.
        XCTAssertTrue(detection.hasProcessing)
        XCTAssertTrue(detectedTypes.contains(.systemMixer))
        XCTAssertFalse(detectedTypes.contains(.volumeControl))
        XCTAssertTrue(detectedTypes.contains(.voiceProcessing))
        XCTAssertTrue(detectedTypes.contains(.spatialAudio))
        XCTAssertEqual(detection.stages.count, 3)
        XCTAssertEqual(detection.systemVolume, 0.5)
        XCTAssertEqual(Set(detection.stages.map(\.quality)), [.high], "processing stages are high, never lossy")
    }

    func testProcessingAnalyzerGradesSessionModesWithoutSampleChangesLossless() {
        let analyzer = BitPerfectProcessingAnalyzer()
        for mode in [AVAudioSession.Mode.moviePlayback, .spokenAudio] {
            let detection = analyzer.detectProcessing(context: AudioSessionProcessingContext(
                isOtherAudioPlaying: false,
                outputVolume: 1.0,
                mode: mode,
                hasSpatialAudioEnabled: false,
                outputRoutes: [.usbAudio],
            ))
            XCTAssertEqual(detection.stages.count, 1, "\(mode.rawValue)")
            XCTAssertEqual(detection.stages.first?.affectsBitPerfect, false, "\(mode.rawValue)")
            XCTAssertEqual(detection.stages.first?.quality, .lossless, "\(mode.rawValue)")
        }
    }

    func testProcessingAnalyzerDetectsBluetoothCodec() {
        let analyzer = BitPerfectProcessingAnalyzer()
        let context = AudioSessionProcessingContext(
            isOtherAudioPlaying: false,
            outputVolume: 1.0,
            mode: .default,
            hasSpatialAudioEnabled: false,
            outputRoutes: [.bluetooth],
        )

        let detection = analyzer.detectProcessing(context: context)

        XCTAssertTrue(detection.hasProcessing)
        XCTAssertEqual(detection.stages.map(\.type), [.bluetoothCodec])
        XCTAssertEqual(detection.stages.map(\.quality), [.lossy])
        XCTAssertEqual(detection.outputRoutes, [.bluetooth])
    }

    func testProcessingAnalyzerReportsTheRouteAndVolumeItGradedFrom() {
        let analyzer = BitPerfectProcessingAnalyzer()
        for route in OutputRouteClass.allCases where route != .bluetooth {
            let detection = analyzer.detectProcessing(context: AudioSessionProcessingContext(
                isOtherAudioPlaying: false,
                outputVolume: 0.75,
                mode: .default,
                hasSpatialAudioEnabled: false,
                outputRoutes: [route],
            ))
            XCTAssertEqual(detection.outputRoutes, [route])
            XCTAssertEqual(detection.systemVolume, 0.75)
            XCTAssertFalse(
                detection.stages.contains { $0.type == .bluetoothCodec },
                "only a lossy route adds the codec stage: \(route.rawValue)"
            )
        }
    }

    func testDeviceManagerCachesDACCompatibility() async {
        let manager = BitPerfectDeviceManager()
        let dacInfo = DACCompatibilityInfo(
            deviceIdentifier: "dac-test",
            manufacturer: "Acme",
            modelName: "Reference",
            connectionInterface: .usb,
            maxSampleRate: 192_000,
            maxBitDepth: 24,
        )

        await manager.updateDACCompatibility(dacInfo)
        let retrieved = await manager.dacCompatibility(for: "dac-test")

        XCTAssertEqual(retrieved, dacInfo)
    }

    func testDeviceManagerSupportsBitPerfectForHighQualityDevices() async {
        let manager = BitPerfectDeviceManager()
        let usbDevice = AudioDevice(
            id: "usb",
            name: "USB DAC",
            type: .usb,
            isOutput: true,
            connectionType: .usb,
            supportedSampleRates: [44100],
            supportedBitDepths: [16],
            supportsBitPerfect: true,
        )
        let builtInDevice = AudioDevice(
            id: "builtin",
            name: "Built-in Speaker",
            type: .builtIn,
            isOutput: true,
            connectionType: .builtin,
            supportedSampleRates: [44100],
            supportedBitDepths: [16],
            supportsBitPerfect: false,
        )

        let usbSupports = await manager.supportsBitPerfectPlayback(device: usbDevice)
        let builtInSupports = await manager.supportsBitPerfectPlayback(device: builtInDevice)

        XCTAssertTrue(usbSupports)
        XCTAssertFalse(builtInSupports)
    }

    func testWiredHeadphoneBitDepthComesFromTheRouteClassNotThePortName() {
        let capabilities = BitPerfectDeviceManager.estimatedCapabilities(for: .wiredHeadphones)
        XCTAssertEqual(BitPerfectDeviceManager.estimatedOutputBitDepth(for: .wiredHeadphones, capabilities: capabilities), 24)
        XCTAssertEqual(capabilities.maxBitDepth, 24, "the table and the estimate agree")
        XCTAssertEqual(capabilities.supportedSampleRates, [44100, 48000])
    }

    func testEstimatedCapabilitiesKeepTheirPerRouteValues() {
        for route in [OutputRouteClass.builtIn, .bluetooth] {
            let capabilities = BitPerfectDeviceManager.estimatedCapabilities(for: route)
            XCTAssertEqual(capabilities.supportedSampleRates, [44100, 48000], route.rawValue)
            XCTAssertEqual(capabilities.maxBitDepth, 16, route.rawValue)
            XCTAssertEqual(BitPerfectDeviceManager.estimatedOutputBitDepth(for: route, capabilities: capabilities), 16)
        }
        let usb = BitPerfectDeviceManager.estimatedCapabilities(for: .usbAudio)
        XCTAssertEqual(usb.supportedSampleRates, [44100, 48000, 88200, 96000, 176_400, 192_000])
        XCTAssertEqual(BitPerfectDeviceManager.estimatedOutputBitDepth(for: .usbAudio, capabilities: usb), 24)
    }

    func testRecommendationEngineProducesOptimalSettings() {
        let engine = BitPerfectRecommendationEngine()
        let format = AudioFileInfo(
            url: URL(fileURLWithPath: "/music/test.flac"),
            format: .flac,
            duration: 180,
            bitDepth: 24,
            sampleRate: 96000,
            channels: 2,
            fileSize: 42_000_000,
        )
        let capabilities = DeviceCapabilities(
            supportedSampleRates: [44100, 48000, 96000],
            maxBitDepth: 32,
            maxChannels: 2,
            supportsHardwareVolume: false,
            bypassesSystemMixer: true,
            bufferSizeRange: 128 ... 1024,
            supportsExclusiveMode: true,
        )

        let settings = engine.recommendedSettings(sourceFormat: format, deviceCapabilities: capabilities)

        XCTAssertEqual(settings.sampleRate, 96000)
        XCTAssertEqual(settings.bitDepth, 24)
        XCTAssertEqual(settings.bufferSize, 128)
        XCTAssertTrue(settings.useExclusiveMode)
        XCTAssertTrue(settings.bypassSystemVolume)
        XCTAssertEqual(settings.sessionCategory, AVAudioSession.Category.playback.rawValue)
    }

    func testRecommendationEngineProvidesAlternativesAndConversionAnalysis() {
        let engine = BitPerfectRecommendationEngine()
        let format = AudioFileInfo(
            url: URL(fileURLWithPath: "/music/highres.flac"),
            format: .flac,
            duration: 240,
            bitDepth: 24,
            sampleRate: 192_000,
            channels: 2,
            fileSize: 80_000_000,
        )
        let capabilities = DeviceCapabilities(
            supportedSampleRates: [44100, 48000],
            maxBitDepth: 16,
            maxChannels: 2,
        )

        let alternatives = engine.alternatives(sourceFormat: format, deviceCapabilities: capabilities)
        let analysis = engine.conversionAnalysis(sourceFormat: format, outputCapabilities: capabilities)
        let processingStages = [
            AudioProcessingStage(type: .volumeControl, description: "Volume", affectsBitPerfect: true, performanceImpact: 0.1),
        ]
        let impact = engine.performanceImpact(processingStages: processingStages, sourceFormat: format)
        let improvement = engine.expectedImprovementDescription(for: [
            ConfigurationChange(setting: "System Volume", currentValue: "80%", recommendedValue: "100%", reason: "Prevent scaling"),
        ])

        XCTAssertFalse(alternatives.isEmpty)
        XCTAssertTrue(analysis.conversionRequired)
        XCTAssertTrue(analysis.conversionTypes.contains(.sampleRate))
        XCTAssertTrue(analysis.conversionTypes.contains(.bitDepth))
        XCTAssertEqual(impact, .high)
        XCTAssertTrue(improvement.contains("remove digital volume scaling"))
    }
}
