import AVFoundation

/// The one classification of an output port that route grading, device
/// descriptions and capability estimates share.
///
/// A class says how far Fonic can see into the route, not what the hardware
/// does: no route is measured at the physical output.
public enum OutputRouteClass: String, Sendable, CaseIterable, Codable {
    /// The built-in speaker or receiver. iOS processes this output itself.
    case builtIn
    /// Wired headphones. On iPhone these always pass through a Lightning or
    /// USB-C digital-to-analog converter.
    case wiredHeadphones
    /// A dock or line-level output.
    case lineOut
    /// A USB audio device, such as an external DAC.
    case usbAudio
    /// A Thunderbolt audio device.
    case thunderbolt
    /// Bluetooth A2DP, HFP or LE audio: a perceptual codec is in the path.
    case bluetooth
    /// An AirPlay receiver, which decides the format and processing.
    case airPlay
    /// A CarPlay or car audio system, which decides the format and processing.
    case carAudio
    /// HDMI or DisplayPort, where the display or receiver decides.
    case hdmi
    /// Any other or unrecognized port.
    case other

    public init(portType: AVAudioSession.Port) {
        switch portType {
        case .builtInSpeaker, .builtInReceiver:
            self = .builtIn
        case .headphones:
            self = .wiredHeadphones
        case .lineOut:
            self = .lineOut
        case .usbAudio:
            self = .usbAudio
        case .thunderbolt:
            self = .thunderbolt
        case .bluetoothA2DP, .bluetoothHFP, .bluetoothLE:
            self = .bluetooth
        case .airPlay:
            self = .airPlay
        case .carAudio:
            self = .carAudio
        case .HDMI, .displayPort:
            self = .hdmi
        default:
            self = .other
        }
    }

    /// The device type an output of this class is described with.
    public var deviceType: AudioDeviceType {
        switch self {
        case .builtIn: .builtIn
        case .wiredHeadphones: .headphones
        case .lineOut: .speakers
        case .usbAudio: .usb
        case .thunderbolt: .thunderbolt
        case .bluetooth: .bluetooth
        case .airPlay: .airPlay
        case .hdmi: .hdmi
        case .carAudio, .other: .unknown
        }
    }

    /// The connection an output of this class is described with.
    public var connectionType: AudioConnectionType {
        switch self {
        case .builtIn: .builtin
        case .wiredHeadphones: .headphoneJack
        case .usbAudio: .usb
        case .thunderbolt: .thunderbolt
        case .bluetooth: .bluetooth
        case .airPlay: .airPlay
        case .lineOut, .carAudio, .hdmi, .other: .unknown
        }
    }

    /// How far Fonic can see into this route.
    public var verification: OutputRouteVerification {
        switch self {
        case .wiredHeadphones, .lineOut, .usbAudio, .thunderbolt:
            .softwareVerifiable
        case .bluetooth:
            .lossyCodec
        case .builtIn, .airPlay, .carAudio, .hdmi, .other:
            .unverifiable
        }
    }
}

/// How far Fonic can see into an output route. Ordered from the most to the
/// least verifiable, so the worst output of a route decides.
public enum OutputRouteVerification: Int, Sendable, Comparable {
    /// The route takes the engine output without processing iOS reports, so
    /// the software path decides eligibility. The hardware is not measured.
    case softwareVerifiable
    /// iOS, the receiver or the connected system can process the signal in
    /// ways Fonic cannot observe, so eligibility cannot be assessed.
    case unverifiable
    /// A perceptual codec sits in the route, so the path is lossy.
    case lossyCodec

    public static func < (lhs: Self, rhs: Self) -> Bool {
        lhs.rawValue < rhs.rawValue
    }
}

public extension Collection<OutputRouteClass> {
    /// The verification of the route as a whole: its least verifiable output
    /// decides, and a route with no output cannot be verified.
    var verification: OutputRouteVerification {
        map(\.verification).max() ?? .unverifiable
    }
}
