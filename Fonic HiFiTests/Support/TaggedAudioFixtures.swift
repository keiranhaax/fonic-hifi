import AVFoundation
import Foundation
import XCTest

/// One ID3v2 frame for `TaggedAudioFixture.mp3`.
enum ID3TestFrame {
    /// A text frame such as TIT2, TRCK or TPOS.
    case text(String, String)
    /// A TXXX frame, named by its description.
    case userText(description: String, value: String)
    /// A COMM frame.
    case comment(description: String, value: String)
    /// A USLT (unsynchronised lyrics) frame.
    case lyrics(String)
}

/// Real audio files with embedded tags for metadata tests. FLAC and MP3 tags
/// are written around real encoded audio (from the reference FLAC encoder and
/// LAME), so each test sets its own fields. The M4A file was encoded and
/// tagged with FFmpeg.
enum TaggedAudioFixture {
    enum FixtureError: Error {
        case notFLAC
        case malformedFLAC
    }

    /// Native FLAC with one Vorbis comment block holding `comments` in order.
    static func flac(comments: [(String, String)], testCase: XCTestCase) throws -> URL {
        let audio = try XCTUnwrap(Data(base64Encoded: flacStream, options: .ignoreUnknownCharacters))
        let url = try makeFixtureURL(fileExtension: "flac", testCase: testCase)
        try insertingVorbisComments(comments, into: audio).write(to: url)
        return url
    }

    /// MPEG audio frames behind an ID3v2.3 or ID3v2.4 tag.
    static func mp3(frames: [ID3TestFrame], version: UInt8 = 4, testCase: XCTestCase) throws -> URL {
        let audio = try XCTUnwrap(Data(base64Encoded: mp3Frames, options: .ignoreUnknownCharacters))
        let url = try makeFixtureURL(fileExtension: "mp3", testCase: testCase)
        try (id3Tag(frames: frames, version: version) + audio).write(to: url)
        return url
    }

    /// AAC in M4A tagged with title "Tagged M4A", artist "M4A Artist", album
    /// "M4A Album", genre "M4A Genre", composer "M4A Composer", comment
    /// "M4A comment", year 2019, track 3 of 12, disc 2 of 3, and two lines of
    /// lyrics separated by CRLF ("M4A lyric one", "M4A lyric two").
    static func m4a(testCase: XCTestCase) throws -> URL {
        let data = try XCTUnwrap(Data(base64Encoded: taggedM4A, options: .ignoreUnknownCharacters))
        let url = try makeFixtureURL(fileExtension: "m4a", testCase: testCase)
        try data.write(to: url)
        return url
    }

    // MARK: - FLAC

    static func insertingVorbisComments(_ comments: [(String, String)], into flac: Data) throws -> Data {
        let bytes = [UInt8](flac)
        guard bytes.count > 4, Array(bytes[0 ..< 4]) == Array("fLaC".utf8) else { throw FixtureError.notFLAC }

        var blocks: [(type: UInt8, body: [UInt8])] = []
        var offset = 4
        var isLast = false
        while !isLast {
            guard offset + 4 <= bytes.count else { throw FixtureError.malformedFLAC }
            isLast = bytes[offset] & 0x80 != 0
            let type = bytes[offset] & 0x7F
            let length = Int(bytes[offset + 1]) << 16 | Int(bytes[offset + 2]) << 8 | Int(bytes[offset + 3])
            let bodyStart = offset + 4
            guard bodyStart + length <= bytes.count else { throw FixtureError.malformedFLAC }
            // Replace any existing comment block with the requested one.
            if type != 4 {
                blocks.append((type, Array(bytes[bodyStart ..< bodyStart + length])))
            }
            offset = bodyStart + length
        }
        guard blocks.first?.type == 0 else { throw FixtureError.malformedFLAC }

        var comment: [UInt8] = []
        func appendLittleEndian(_ value: UInt32) {
            withUnsafeBytes(of: value.littleEndian) { comment.append(contentsOf: $0) }
        }
        let vendor = Array("Fonic HiFi tests".utf8)
        appendLittleEndian(UInt32(vendor.count))
        comment.append(contentsOf: vendor)
        appendLittleEndian(UInt32(comments.count))
        for (field, value) in comments {
            let entry = Array("\(field)=\(value)".utf8)
            appendLittleEndian(UInt32(entry.count))
            comment.append(contentsOf: entry)
        }
        // STREAMINFO must stay first; the comment block follows it.
        blocks.insert((4, comment), at: 1)

        var output = Array("fLaC".utf8)
        for (index, block) in blocks.enumerated() {
            let isLastBlock = index == blocks.count - 1
            output.append((isLastBlock ? 0x80 : 0) | block.type)
            let length = block.body.count
            output.append(contentsOf: [UInt8(length >> 16 & 0xFF), UInt8(length >> 8 & 0xFF), UInt8(length & 0xFF)])
            output.append(contentsOf: block.body)
        }
        output.append(contentsOf: bytes[offset...])
        return Data(output)
    }

    // MARK: - ID3

    static func id3Tag(frames: [ID3TestFrame], version: UInt8) -> Data {
        var body = Data()
        for frame in frames {
            let (identifier, payload) = encoded(frame, version: version)
            body.append(contentsOf: Array(identifier.utf8))
            body.append(version == 4 ? synchsafe(payload.count) : bigEndian(payload.count))
            body.append(contentsOf: [0, 0])
            body.append(payload)
        }
        var tag = Data("ID3".utf8)
        tag.append(contentsOf: [version, 0, 0])
        tag.append(synchsafe(body.count))
        tag.append(body)
        return tag
    }

    private static func encoded(_ frame: ID3TestFrame, version: UInt8) -> (String, Data) {
        // ID3v2.4 allows UTF-8 (0x03); ID3v2.3 uses UTF-16 with a byte order mark (0x01).
        let encoding: UInt8 = version == 4 ? 0x03 : 0x01
        let terminator = version == 4 ? Data([0]) : Data([0, 0])
        func text(_ value: String) -> Data {
            guard version != 4 else { return Data(value.utf8) }
            var data = Data([0xFF, 0xFE])
            for unit in value.utf16 {
                withUnsafeBytes(of: unit.littleEndian) { data.append(contentsOf: $0) }
            }
            return data
        }

        switch frame {
        case let .text(identifier, value):
            return (identifier, Data([encoding]) + text(value))
        case let .userText(description, value):
            return ("TXXX", Data([encoding]) + text(description) + terminator + text(value))
        case let .comment(description, value):
            return ("COMM", Data([encoding]) + Data("eng".utf8) + text(description) + terminator + text(value))
        case let .lyrics(value):
            return ("USLT", Data([encoding]) + Data("eng".utf8) + text("") + terminator + text(value))
        }
    }

    private static func synchsafe(_ value: Int) -> Data {
        Data([UInt8(value >> 21 & 0x7F), UInt8(value >> 14 & 0x7F), UInt8(value >> 7 & 0x7F), UInt8(value & 0x7F)])
    }

    private static func bigEndian(_ value: Int) -> Data {
        Data([UInt8(value >> 24 & 0xFF), UInt8(value >> 16 & 0xFF), UInt8(value >> 8 & 0xFF), UInt8(value & 0xFF)])
    }

    private static func makeFixtureURL(fileExtension: String, testCase: XCTestCase) throws -> URL {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        testCase.addTeardownBlock {
            try? FileManager.default.removeItem(at: directory)
        }
        return directory.appendingPathComponent("tagged").appendingPathExtension(fileExtension)
    }

    /// 0.1 s of 8 kHz mono 16-bit FLAC from the reference encoder, without padding.
    private static let flacStream = """
            ZkxhQwAAACIQABAAAAGTAAGTAfQA8AAAAyAQwjlZxu/PiF5P0MPupVblhAAAKCAAAAByZWZlcmVuY2UgbGliRkxBQyAxLjUuMCAy
            MDI1MDIxMQAAAAD/+HQIAAMf90gAAAVrCjINxQ+2tK+tV/n5vnSgBEmGxCZJPSrK7JDEQma3FXP5GxDMRE18df7MhEERGkjrXqpo
            YmM2a3vevS4yMImIuh4qy7MghMhvc61Z0SCEhm28V+tsRsYjMmlWlt+2MRDISzOsfzojGRiNUj3lsUkw2ITJJ6VZXZIYiEzW4q5/
            I2IZiImvjr/ZkIgiI0kda9VNDExmzW9716XGRhExF0PFWXZkEJkN7nWrOiQQkM23iv1tiNjEZk0q0tv2xiIZCWZ1j+dEYyMRqke8
            tikmGxCZJPSrK7JDEQma3FXP5GxDMRE18df7MhEERGkjrXqpoYmM2a3vevS4yMImIuh4qy7MghMhvc61Z0SCEhm28V+tsRsYjMml
            Wlt+2MRDISzOsfzojGRiNUj3lsUkw2ITJJ6VZXZIYiEzW4q5/I2IZiImvjr/ZkIgiI0kda9VNDExmzW9716XGRhExF0PFWXZkEJk
            N7nWrOiQQkM23iv1tiNjEZk0q0tv2xiIZCWZ1j+dEYyMRqkegIM6
            """

    /// 0.2 s of 8 kHz mono MPEG audio from LAME, without any tag.
    private static let mp3Frames = """
            /+MYxAAK+I7FuUMAAqoFKLbQHd3d3P4iIifu7u//1wMDA3NQQOIg+D78EHXf4Y4DfpDHLv5zp93SJoc4WcQ3/GVEJRyhC3+D/+MY
            xA8QmUKQAZRQAG8H6ge5ABlxEnAPiYDmR1gd6mHvgGgCQCorCKC6//IR6KpEPh8ab//5CgNCUJA1/4lOg1UCBgAACQAM/+MYxAcO
            oJZOUZYAAAAw/1f9f4CwXgNmtNgMNQNIBgcwMwl7QMFoNYGBEOwGSq/QGAUFT92/7e3//2///////oX//995qMzU/+MYxAcOoSqg
            AZk4AK41///M6+URiEOul8RNf+K2H0Oih82RoZILM//Rjz3YBwLQoRGw//mfzh0owVK/+wKoYPUA7h/5SlLx/+MYxAcNWKJkWckY
            AFUO3GMfJEijSyJFqoVBFpVCzntCh1ChQjAaPA0eWGp3/8t/iL/T/////7erzvLKTEFNRTMuMTAwqqqq
            """

    private static let taggedM4A = """
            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
            ABhkYXRhAAAAAAAAAAAAAAACAAMAAA==
            """
}
