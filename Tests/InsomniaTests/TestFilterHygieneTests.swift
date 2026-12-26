import Foundation
import XCTest

/// `swift test --filter` silently skips class names that no longer exist, so
/// deleting or renaming a test class can quietly shrink a daily tier. Parse
/// the four tier filters in scripts/run-tests.sh, require every name to
/// resolve to a real XCTestCase class under Tests/InsomniaTests, require the
/// filters to be anchored so one name cannot accidentally match another,
/// require every tiered class to belong to exactly one tier, and require each
/// tier's case branch to actually pass that filter to `swift test`.
final class TestFilterHygieneTests: XCTestCase {
    private static let tierFilters: [(tier: String, key: String)] = [
        ("core", "CORE_FILTER"),
        ("ui", "UI_FILTER"),
        ("session", "SESSION_FILTER"),
        ("scripts", "SCRIPTS_FILTER"),
    ]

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
        let filter = String(script[range])
        let token = try NSRegularExpression(pattern: #"\^InsomniaTests\\\.([A-Za-z0-9_]+)\(\$\|/\)"#)
        let names = token.matches(in: filter, range: NSRange(filter.startIndex..., in: filter)).compactMap { match -> String? in
            guard let r = Range(match.range(at: 1), in: filter) else { return nil }
            return String(filter[r])
        }
        let expected = names.map { name in #"^InsomniaTests\.\#(name)($|/)"# }.joined(separator: "|")
        XCTAssertEqual(filter, expected, "\(key) must be a | of anchored class filters, with no extra tokens")
        return names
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

    private func declaredClasses() throws -> [String: String] {
        let testsDir = repoRoot.appendingPathComponent("Tests/InsomniaTests", isDirectory: true)
        let files = try Set(FileManager.default.contentsOfDirectory(atPath: testsDir.path).filter { $0.hasSuffix(".swift") })
        let declaration = try NSRegularExpression(pattern: #"\bclass ([A-Za-z0-9_]+): XCTestCase\b"#)
        var classes: [String: String] = [:]
        for file in files {
            let body = try String(contentsOf: testsDir.appendingPathComponent(file), encoding: .utf8)
            for match in declaration.matches(in: body, range: NSRange(body.startIndex..., in: body)) {
                guard let r = Range(match.range(at: 1), in: body) else { continue }
                classes[String(body[r])] = file
            }
        }
        return classes
    }

    func testEveryTierFilterNamesAnExistingTestClass() throws {
        let script = try String(contentsOf: repoRoot.appendingPathComponent("scripts/run-tests.sh"), encoding: .utf8)
        let classes = try declaredClasses()
        for (_, key) in Self.tierFilters {
            let names = try filterNames(key, in: script)
            XCTAssertFalse(names.isEmpty, "\(key) has no class names")
            for name in names {
                XCTAssertNotNil(classes[name], "\(key): \(name) is not declared as an XCTestCase in Tests/InsomniaTests")
            }
        }
    }

    /// Every XCTestCase class except the documented full-only ones must be
    /// tiered exactly once, so a new or renamed class cannot silently drop out
    /// of the daily gates or get picked up by two tiers.
    func testEveryTieredTestCaseBelongsToExactlyOneTier() throws {
        let script = try String(contentsOf: repoRoot.appendingPathComponent("scripts/run-tests.sh"), encoding: .utf8)
        let classes = try declaredClasses()
        var tierOf: [String: String] = [:]
        for (tier, key) in Self.tierFilters {
            for name in try filterNames(key, in: script) {
                XCTAssertNotNil(classes[name], "\(key) names unknown class \(name)")
                if let previous = tierOf[name] {
                    XCTFail("\(name) appears in both \(previous) and \(tier)")
                }
                tierOf[name] = tier
            }
        }
        let fullOnly = Set(["TestIsolationTests"])
        for name in classes.keys.sorted() where !fullOnly.contains(name) {
            XCTAssertNotNil(tierOf[name], "\(name) (\(classes[name] ?? "?")) is missing from every tier filter")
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
        XCTAssertTrue(script.contains("\"$SWIFT\" test --disable-sandbox || test_rc=$?\n"),
                      "full must run an unfiltered swift test so untiered isolation tests still run")
    }
}
