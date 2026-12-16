import XCTest

/// Counts how many generated cases reach each region of the input space a rule is about, so a
/// property cannot pass because its generator rarely produces the input that rule guards.
/// Every named region must be reached by at least `minimumShare` of the cases, or by its entry in
/// `relaxed` for an edge region that is rare by nature. Each share is recorded as a `HITRATE`
/// activity in the result bundle for the step 2 report.
final class PropertyHitRates {
    private let names: [String]
    private let minimumShare: Double
    private let relaxed: [String: Double]
    private var hits: [String: Int] = [:]
    private var cases = 0

    init(_ names: [String], minimumShare: Double = 0.2, relaxed: [String: Double] = [:]) {
        self.names = names
        self.minimumShare = minimumShare
        self.relaxed = relaxed
    }

    /// Starts one generated case. Call it first in the property closure, then `hit` for each
    /// region the case reaches.
    func beginCase() {
        cases += 1
    }

    func hit(_ region: String, when condition: Bool = true) {
        assert(names.contains(region), "unknown hit-rate region \(region)")
        if condition { hits[region, default: 0] += 1 }
    }

    func assertReached(_ test: String = #function, file: StaticString = #filePath, line: UInt = #line) {
        XCTAssertGreaterThan(cases, 0, "no case ran", file: file, line: line)
        for name in names {
            let count = hits[name, default: 0]
            let share = cases == 0 ? 0 : Double(count) / Double(cases)
            XCTContext.runActivity(named: "HITRATE \(test) \(name) \(count)/\(cases) \(Int((share * 100).rounded()))%") { _ in }
            XCTAssertGreaterThanOrEqual(
                share,
                relaxed[name] ?? minimumShare,
                "\(test): only \(count) of \(cases) cases reached \(name)",
                file: file,
                line: line
            )
        }
    }
}
