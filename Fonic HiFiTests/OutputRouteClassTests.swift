import AVFoundation
@testable import Fonic_HiFi
import XCTest

final class OutputRouteClassTests: XCTestCase {
    func testEveryPortTypeMapsToOneRouteClass() {
        let expected: [(AVAudioSession.Port, OutputRouteClass)] = [
            (.builtInSpeaker, .builtIn),
            (.builtInReceiver, .builtIn),
            (.headphones, .wiredHeadphones),
            (.lineOut, .lineOut),
            (.usbAudio, .usbAudio),
            (.thunderbolt, .thunderbolt),
            (.bluetoothA2DP, .bluetooth),
            (.bluetoothHFP, .bluetooth),
            (.bluetoothLE, .bluetooth),
            (.airPlay, .airPlay),
            (.carAudio, .carAudio),
            (.HDMI, .hdmi),
            (.displayPort, .hdmi),
            (.AVB, .other),
            (.PCI, .other),
            (.fireWire, .other),
            (.virtual, .other),
        ]
        for (port, routeClass) in expected {
            XCTAssertEqual(OutputRouteClass(portType: port), routeClass, port.rawValue)
        }
    }

    func testOnlyWiredRoutesAreSoftwareVerifiable() {
        let verifiable = OutputRouteClass.allCases.filter { $0.verification == .softwareVerifiable }
        XCTAssertEqual(Set(verifiable), [.wiredHeadphones, .lineOut, .usbAudio, .thunderbolt])
        XCTAssertEqual(OutputRouteClass.bluetooth.verification, .lossyCodec)
        for routeClass in [OutputRouteClass.builtIn, .airPlay, .carAudio, .hdmi, .other] {
            XCTAssertEqual(routeClass.verification, .unverifiable, routeClass.rawValue)
        }
    }

    func testOneClassificationDescribesTheDevice() {
        let expected: [(OutputRouteClass, AudioDeviceType, AudioConnectionType)] = [
            (.builtIn, .builtIn, .builtin),
            (.wiredHeadphones, .headphones, .headphoneJack),
            (.lineOut, .speakers, .unknown),
            (.usbAudio, .usb, .usb),
            (.thunderbolt, .thunderbolt, .thunderbolt),
            (.bluetooth, .bluetooth, .bluetooth),
            (.airPlay, .airPlay, .airPlay),
            (.carAudio, .unknown, .unknown),
            (.hdmi, .hdmi, .unknown),
            (.other, .unknown, .unknown),
        ]
        XCTAssertEqual(expected.count, OutputRouteClass.allCases.count)
        for (route, deviceType, connection) in expected {
            XCTAssertEqual(route.deviceType, deviceType, route.rawValue)
            XCTAssertEqual(route.connectionType, connection, route.rawValue)
        }
    }

    func testTheLeastVerifiableOutputDecidesTheRoute() {
        XCTAssertEqual([OutputRouteClass.usbAudio].verification, .softwareVerifiable)
        XCTAssertEqual([OutputRouteClass.usbAudio, .hdmi].verification, .unverifiable)
        XCTAssertEqual([OutputRouteClass.airPlay, .bluetooth].verification, .lossyCodec)
        XCTAssertEqual([OutputRouteClass]().verification, .unverifiable, "No output cannot be verified")
    }
}
