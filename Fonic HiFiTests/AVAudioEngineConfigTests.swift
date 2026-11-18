import AVFoundation
@testable import Fonic_HiFi
import XCTest

final class AVAudioEngineConfigTests: XCTestCase {
    func testOptimalBufferSizeMatchesPerformanceModeIntent() {
        XCTAssertEqual(AVAudioEngineConfig.optimalBufferSize(for: .efficiency), 4096)
        XCTAssertEqual(AVAudioEngineConfig.optimalBufferSize(for: .balanced), 512)
        XCTAssertEqual(AVAudioEngineConfig.optimalBufferSize(for: .quality), 2048)
    }

    func testFormatSupportDecisions() {
        XCTAssertTrue(AVAudioEngineConfig.isFormatNativelySupported(.aac))
        XCTAssertTrue(AVAudioEngineConfig.isFormatNativelySupported(.flac))
        XCTAssertFalse(AVAudioEngineConfig.isFormatNativelySupported(.ape))
        XCTAssertFalse(AVAudioEngineConfig.isFormatNativelySupported(.dsd))
        XCTAssertFalse(AVAudioEngineConfig.isFormatNativelySupported(.unknown))
    }
}
