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

    func testDeviceManagerReturnsOnlySuppliedDACRecords() async {
        let dacInfo = DACCompatibilityInfo(
            deviceIdentifier: "dac-test",
            manufacturer: "Acme",
            modelName: "Reference",
            connectionInterface: .usb,
            maxSampleRate: 192_000,
            maxBitDepth: 24,
        )
        let supplied = BitPerfectDeviceManager(dacCompatibilityCache: ["dac-test": dacInfo])
        let retrieved = await supplied.dacCompatibility(for: "dac-test")
        XCTAssertEqual(retrieved, dacInfo)

        let shipped = BitPerfectDeviceManager()
        for placeholder in ["apple_builtin", "generic_usb_dac", "dac-test"] {
            let record = await shipped.dacCompatibility(for: placeholder)
            XCTAssertNil(record, "no records ship with the app: \(placeholder)")
        }
    }

    func testValidationConfidenceFollowsTheDeviceAndSession() {
        let engine = BitPerfectRecommendationEngine()
        let optimal = AudioSessionAnalysis(isOptimal: true, currentSettings: [:], issues: [], recommendations: [])
        let unknownDevice = DeviceValidationInfo(
            id: "x", name: "x", type: .unknown, isDefault: true,
            capabilities: DeviceCapabilities(supportedSampleRates: [44100], maxBitDepth: 16, maxChannels: 2),
            connectionType: .unknown
        )

        XCTAssertEqual(engine.validationConfidence(deviceInfo: nil, sessionAnalysis: optimal, hasKnownDAC: false), 0.8, accuracy: 0.0001)
        XCTAssertEqual(engine.validationConfidence(deviceInfo: nil, sessionAnalysis: optimal, hasKnownDAC: true), 0.9, accuracy: 0.0001)
        XCTAssertEqual(
            engine.validationConfidence(deviceInfo: unknownDevice, sessionAnalysis: optimal, hasKnownDAC: false), 0.6, accuracy: 0.0001
        )
    }

    // The estimate was briefly 24-bit; an unmeasured estimate may only narrow
    // eligibility, so wired headphones stay at the conservative 16 bits.
    func testWiredHeadphoneBitDepthComesFromTheRouteClassNotThePortName() {
        let capabilities = BitPerfectDeviceManager.estimatedCapabilities(for: .wiredHeadphones)
        XCTAssertEqual(BitPerfectDeviceManager.estimatedOutputBitDepth(for: .wiredHeadphones, capabilities: capabilities), 16)
        XCTAssertEqual(capabilities.maxBitDepth, 16, "the table and the estimate agree")
        XCTAssertEqual(capabilities.supportedSampleRates, [44100, 48000])
    }

    func testHDMIHasOneBitDepthEstimate() {
        let hdmi = BitPerfectDeviceManager.estimatedCapabilities(for: .hdmi)
        XCTAssertEqual(hdmi.maxBitDepth, 24)
        XCTAssertEqual(
            BitPerfectDeviceManager.estimatedOutputBitDepth(for: .hdmi, capabilities: hdmi),
            hdmi.maxBitDepth,
            "a 24-bit source no longer passes the depth check and fails device support"
        )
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
}
