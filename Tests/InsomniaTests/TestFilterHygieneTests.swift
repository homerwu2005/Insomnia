import Foundation
import XCTest

/// `swift test --filter` silently skips class names that no longer exist, so
/// deleting a test class can quietly shrink a daily tier. Parse the four tier
/// filters in scripts/run-tests.sh and require every name to resolve to a real
/// XCTestCase class under Tests/InsomniaTests, normally `<Name>.swift`.
final class TestFilterHygieneTests: XCTestCase {
    private static let filterKeys = ["CORE_FILTER", "UI_FILTER", "SESSION_FILTER", "SCRIPTS_FILTER"]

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

    func testEveryTierFilterNamesAnExistingTestClass() throws {
        let script = try String(contentsOf: repoRoot.appendingPathComponent("scripts/run-tests.sh"), encoding: .utf8)
        let testsDir = repoRoot.appendingPathComponent("Tests/InsomniaTests", isDirectory: true)
        let files = try Set(FileManager.default.contentsOfDirectory(atPath: testsDir.path).filter { $0.hasSuffix(".swift") })
        var bodies: [String: String] = [:]
        for file in files {
            bodies[file] = try String(contentsOf: testsDir.appendingPathComponent(file), encoding: .utf8)
        }

        for key in Self.filterKeys {
            let names = try filterNames(key, in: script)
            XCTAssertFalse(names.isEmpty, "\(key) has no class names")
            for name in names {
                XCTAssertTrue(name.allSatisfy { $0.isLetter || $0.isNumber || $0 == "_" },
                              "\(key) has a non-class token: \(name)")
                let file = Self.sharedFileClasses[name] ?? "\(name).swift"
                XCTAssertTrue(files.contains(file), "\(key): \(name) has no Tests/InsomniaTests/\(file)")
                XCTAssertTrue((bodies[file] ?? "").contains("class \(name):"),
                              "\(key): \(name) is not declared as a test class in \(file)")
            }
        }
    }
}
