import Foundation
import XCTest

/// `swift test --filter` silently skips class names that no longer exist, so
/// deleting a test class can quietly shrink a daily tier. Parse the four tier
/// filters in scripts/run-tests.sh, require every name to resolve to a real
/// XCTestCase class under Tests/InsomniaTests, and require each tier's case
/// branch to actually pass that filter to `swift test`.
final class TestFilterHygieneTests: XCTestCase {
    private static let tierFilters: [(tier: String, key: String)] = [
        ("core", "CORE_FILTER"),
        ("ui", "UI_FILTER"),
        ("session", "SESSION_FILTER"),
        ("scripts", "SCRIPTS_FILTER"),
    ]

    /// One class lives inside another file: keep the host explicit, and still
    /// verify the class is declared there.
    private static let sharedFileClasses = ["AppEncodedJournalScriptTests": "RecoveryScriptTests.swift"]

    private var repoRoot: URL {
        URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
    }

    private func filterNames(_ key: String, in script: String) throws -> [String] {
        let regex = try NSRegularExpression(pattern: "^\(key)='([^']+)'$", options: [.anchorsMatchLines])
        guard let match = regex.firstMatch(in: script, range: NSRange(script.startIndex..., in: script)),
              let range = Range(match.range(at: 1), in: script) else {
            XCTFail("scripts/run-tests.sh has no \(key)")
            return []
        }
        return String(script[range]).split(separator: "|").map(String.init)
    }

    /// The body of one `case "<tier>"` branch in run-tests.sh, up to its `;;`.
    private func caseBranch(_ tier: String, in script: String) -> String? {
        let pattern = #"^\s+\#(tier)\)\s*$"#
        guard let regex = try? NSRegularExpression(pattern: pattern, options: [.anchorsMatchLines]),
              let match = regex.firstMatch(in: script, range: NSRange(script.startIndex..., in: script)),
              let start = Range(match.range, in: script) else { return nil }
        let tail = script[start.upperBound...]
        let end = tail.range(of: ";;")?.lowerBound ?? tail.endIndex
        return String(tail[..<end])
    }

    func testEveryTierFilterNamesAnExistingTestClass() throws {
        let script = try String(contentsOf: repoRoot.appendingPathComponent("scripts/run-tests.sh"), encoding: .utf8)
        let testsDir = repoRoot.appendingPathComponent("Tests/InsomniaTests", isDirectory: true)
        let files = try Set(FileManager.default.contentsOfDirectory(atPath: testsDir.path).filter { $0.hasSuffix(".swift") })
        var bodies: [String: String] = [:]
        for file in files {
            bodies[file] = try String(contentsOf: testsDir.appendingPathComponent(file), encoding: .utf8)
        }

        for (_, key) in Self.tierFilters {
            let names = try filterNames(key, in: script)
            XCTAssertFalse(names.isEmpty, "\(key) has no class names")
            for name in names {
                XCTAssertTrue(name.allSatisfy { $0.isLetter || $0.isNumber || $0 == "_" },
                              "\(key) has a non-class token: \(name)")
                let file = Self.sharedFileClasses[name] ?? "\(name).swift"
                XCTAssertTrue(files.contains(file), "\(key): \(name) has no Tests/InsomniaTests/\(file)")
                let body = bodies[file] ?? ""
                let declaration = try NSRegularExpression(pattern: #"\bclass \#(name): XCTestCase\b"#)
                XCTAssertEqual(declaration.matches(in: body, range: NSRange(body.startIndex..., in: body)).count, 1,
                               "\(key): \(name) is not declared as an XCTestCase subclass in \(file)")
            }
        }
    }

    func testEveryTierCaseBranchUsesItsFilter() throws {
        let script = try String(contentsOf: repoRoot.appendingPathComponent("scripts/run-tests.sh"), encoding: .utf8)
        for (tier, key) in Self.tierFilters {
            let branch = try XCTUnwrap(caseBranch(tier, in: script), "run-tests.sh has no \(tier) case branch")
            XCTAssertTrue(branch.contains(#""$SWIFT" test --disable-sandbox --filter "$\#(key)""#),
                          "the \(tier) branch must run swift test with --filter \"$\(key)\": \(branch)")
        }
        let full = try XCTUnwrap(caseBranch("full", in: script), "run-tests.sh has no full case branch")
        XCTAssertTrue(full.contains("run_full"), "the full branch must call run_full")
    }

    /// TestIsolationTests deliberately inherits XCTestCase directly and is not
    /// listed in any tier filter: isolation must not depend on a base class or
    /// on which classes a `--filter` selects. `full` runs the unfiltered suite,
    /// so it is always included there.
    func testTestIsolationTestsIsIntentionallyFullOnly() throws {
        let script = try String(contentsOf: repoRoot.appendingPathComponent("scripts/run-tests.sh"), encoding: .utf8)
        let body = try String(contentsOf: repoRoot.appendingPathComponent("Tests/InsomniaTests/TestIsolationTests.swift"), encoding: .utf8)
        let declaration = try NSRegularExpression(pattern: #"\bclass TestIsolationTests: XCTestCase\b"#)
        XCTAssertEqual(declaration.matches(in: body, range: NSRange(body.startIndex..., in: body)).count, 1,
                       "TestIsolationTests must be an XCTestCase subclass")
        let normalizedBody = body.replacingOccurrences(of: "///", with: " ")
            .split(whereSeparator: \.isWhitespace).joined(separator: " ")
        XCTAssertTrue(normalizedBody.contains("This class extends XCTestCase directly on purpose"),
                      "TestIsolationTests must document why it is untiered")
        for (_, key) in Self.tierFilters {
            XCTAssertFalse(try filterNames(key, in: script).contains("TestIsolationTests"),
                           "\(key) must not tier TestIsolationTests: isolation must not depend on a --filter")
        }
        XCTAssertTrue(script.contains("\"$SWIFT\" test --disable-sandbox\n"),
                      "full must run an unfiltered swift test so untiered isolation tests still run")
    }
}
