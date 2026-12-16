import XCTest

/// A property that did not hold for one generated input.
struct PropertyViolation: Error, CustomStringConvertible {
    let description: String
}

extension UUID {
    /// A UUID drawn from `generator`, so generated inputs replay from their seed.
    static func random(using generator: inout QueueSeededRandomNumberGenerator) -> UUID {
        var bytes = (generator.next(), generator.next())
        return withUnsafeBytes(of: &bytes) { UUID(uuid: $0.loadUnaligned(as: uuid_t.self)) }
    }
}

extension Collection {
    /// One element drawn from `generator`. The collection must not be empty.
    func pick(using generator: inout QueueSeededRandomNumberGenerator) -> Element {
        self[index(startIndex, offsetBy: Int.random(in: 0 ..< count, using: &generator))]
    }
}

/// Throws a `PropertyViolation` carrying `message` when `condition` is false.
func require(_ condition: Bool, _ message: @autoclosure () -> String) throws {
    guard condition else { throw PropertyViolation(description: message()) }
}

/// Checks `property` against `cases` inputs drawn from `generate`, for XCTest cases.
///
/// Each case draws from its own SplitMix64 seed derived from `seed`, so a failure names the
/// case seed and input that replay it. Only a failing input is described, regenerated from its
/// seed, so a type whose description traps on unusual values cannot fail a passing case.
/// Checking stops at the first counterexample.
func forAll<Input>(
    cases: Int = 200,
    seed: UInt64 = 0x5EED_F0C1,
    isolation: isolated (any Actor)? = #isolation,
    file: StaticString = #filePath,
    line: UInt = #line,
    _ generate: (inout QueueSeededRandomNumberGenerator) -> Input,
    _ property: (Input) async throws -> Void
) async {
    var seeds = QueueSeededRandomNumberGenerator(seed: seed)
    for index in 0 ..< cases {
        let caseSeed = seeds.next()
        var generator = QueueSeededRandomNumberGenerator(seed: caseSeed)
        let input = generate(&generator)
        do {
            try await property(input)
        } catch {
            var replay = QueueSeededRandomNumberGenerator(seed: caseSeed)
            XCTFail("Counterexample at case \(index), seed \(caseSeed): \(generate(&replay))\n\(error)", file: file, line: line)
            return
        }
    }
}
