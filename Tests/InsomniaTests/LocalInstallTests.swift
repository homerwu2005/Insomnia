import Foundation
import XCTest

/// Static checks on the local source-build path. Insomnia has no hosted CI
/// and no release channels: the scripts ad-hoc sign a build from this
/// checkout, and the README, install page and install skill describe that
/// one path. RecoveryScriptTests covers what the scripts do.
final class LocalInstallTests: XCTestCase {
    private var repoRoot: URL {
        URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
    }

    private func text(_ relative: String) throws -> String {
        try String(contentsOf: repoRoot.appendingPathComponent(relative), encoding: .utf8)
    }

    private func normalized(_ relative: String) throws -> String {
        try text(relative).split(whereSeparator: \.isWhitespace).joined(separator: " ")
    }

    private func readmeInstallSection() throws -> String {
        let readme = try text("README.md")
        let install = try XCTUnwrap(readme.range(of: "\n## Install\n"), "README has no Install section")
        let end = readme.range(of: "\n## ", range: install.upperBound..<readme.endIndex)?.lowerBound ?? readme.endIndex
        return String(readme[install.upperBound..<end])
    }

    /// Local builds are ad-hoc signed and not notarized. build-app.sh has no
    /// Developer ID path (no signing identity from the environment, no
    /// hardened runtime, no timestamp), and install.sh has no Developer ID
    func testBuildAndInstallScriptsOnlyAdHocSign() throws {
        let build = try text("scripts/build-app.sh")
        for absent in ["INSOMNIA_SIGN_IDENTITY", "--options", "--timestamp"] {
            XCTAssertFalse(build.contains(absent), "build-app.sh contains \(absent)")
        }
        XCTAssertTrue(build.contains(#""$CODESIGN" --force --sign - "$APP""#), "build-app.sh signs ad-hoc")
        let install = try text("scripts/install.sh")
        for absent in ["spctl", "SPCTL", "EXPECTED_TEAM_ID", "TeamIdentifier"] {
            XCTAssertFalse(install.contains(absent), "install.sh contains \(absent)")
        }
    }

    /// Builds are arm64 only, so the README's Install section says a build
    /// needs an Apple Silicon Mac.
    func testTheReadmeStatesTheAppleSiliconRequirement() throws {
        XCTAssertTrue(try readmeInstallSection().contains("Apple Silicon"), "the README's Install section")
    }

    /// The README's Install section gives the source-build steps in full, so
    /// a coding agent need not fetch instructions from a branch, and sends
    /// the reader to docs/install.md rather than a release page.
    func testTheReadmeDescribesOnlyTheSourceBuild() throws {
        let install = try readmeInstallSection().split(whereSeparator: \.isWhitespace).joined(separator: " ")
        for phrase in ["no release archives or nightly builds",
                       "git clone https://github.com/homerwu2005/Insomnia.git",
                       "./scripts/install.sh", "](docs/install.md)"] {
            XCTAssertTrue(install.contains(phrase), "the README's Install section lacks: \(phrase)")
        }
        XCTAssertFalse(install.contains("gh release download"), "the README still describes a release download")
        XCTAssertFalse(install.contains("attestation"), "the README still describes an attestation check")
    }

    /// docs/install.md and the install skill use the same checkout-only path:
    /// no channels, no downloaded zip, no checksum or attestation step.
    func testTheInstallDocsAndSkillDescribeOnlyTheSourceBuild() throws {
        let guide = try normalized("docs/install.md")
        for phrase in ["Install from source", "git clone https://github.com/homerwu2005/Insomnia.git",
                       "./scripts/install.sh", "There are no release archives, nightly builds or channels"] {
            XCTAssertTrue(guide.contains(phrase), "docs/install.md lacks: \(phrase)")
        }
        for absent in ["gh release download", "SHA256SUMS", "attestation", "nightly-<"] {
            XCTAssertFalse(guide.contains(absent), "docs/install.md still contains: \(absent)")
        }
        let skill = try normalized("skills/install-insomnia/SKILL.md")
        XCTAssertTrue(skill.contains("from source"), "the install skill is source-only")
        XCTAssertFalse(skill.contains("Pick the channel"), "the install skill still offers channels")
        XCTAssertTrue(skill.contains("docs/install.md"), "the install skill follows docs/install.md")
    }

    /// RecoveryScriptTests patches tool paths to fakes, so a wrong absolute
    /// path in a production script would pass every behavioural test and
    /// fail only on a real Mac. Check that every fixed tool a script calls
    /// exists on this machine.
    func testFixedToolPathsExistOnThisMac() throws {
        let fm = FileManager.default
        for path in ["scripts/install.sh", "scripts/uninstall.sh", "scripts/backstop.sh", "scripts/build-app.sh"] {
            let script = try text(path)
            for line in script.split(separator: "\n") {
                let assignment = line.trimmingCharacters(in: .whitespaces)
                guard assignment.hasPrefix("/") == false,
                      let equal = assignment.firstIndex(of: "=") else { continue }
                let name = String(assignment[..<equal])
                let value = String(assignment[assignment.index(after: equal)...])
                let toolDirectories = ["/bin/", "/usr/bin/", "/usr/sbin/", "/sbin/"]
                guard name.allSatisfy({ $0.isUppercase || $0 == "_" }),
                      toolDirectories.contains(where: value.hasPrefix),
                      !value.contains(" ") else { continue }
                XCTAssertTrue(fm.isExecutableFile(atPath: value), "\(path): \(name)=\(value) does not exist or is not executable")
            }
        }
    }

    /// SwiftUI's @State macros need the plugin from full Xcode, not from the
    /// Command Line Tools. build-app.sh must detect that plugin and select a
    /// Developer directory that has it before it calls swift.
    func testBuildAppSelectsFullXcodeForSwiftUIMacros() throws {
        let build = try text("scripts/build-app.sh")
        XCTAssertTrue(build.contains("libSwiftUIMacros.dylib"), "build-app.sh has no plugin check")
        XCTAssertTrue(build.contains("export DEVELOPER_DIR=\"$XCODE_APP_DEVELOPER\""), "build-app.sh does not switch to full Xcode")
    }

    /// The CLT's framework search path warning is harmless but noisy in the
    /// IDE. Keep the linker suppression on the test target only.
    func testTestsSuppressTheHarmlessCLTFrameworkSearchPathWarning() throws {
        let package = try text("Package.swift")
        XCTAssertTrue(package.contains(#".unsafeFlags(["-Xlinker", "-w"])"#), "Package.swift has no test linker warning suppression")
    }

    /// Localization keys are the English source strings. Every call must have
    /// a Chinese mapping, or the selected language silently falls back.
    func testEveryLocalizationKeyHasChineseCopy() throws {
        let sourceRoot = repoRoot.appendingPathComponent("Sources/Insomnia", isDirectory: true)
        let files = try FileManager.default.subpathsOfDirectory(atPath: sourceRoot.path)
            .filter { $0.hasSuffix(".swift") }
            .map { sourceRoot.appendingPathComponent($0) }
        let l10n = try text("Sources/Insomnia/UI/L10n.swift")
        let dictionary = try XCTUnwrap(l10n.range(of: "private static let zh: [String: String] = ["))
        let table = String(l10n[dictionary.upperBound...])
        var used: Set<String> = []
        for file in files {
            let body = try String(contentsOf: file, encoding: .utf8)
            for pattern in [#"L10n\.tr\(\s*"((?:[^"\\]|\\.)*)""#, ##""((?:[^"\\]|\\.)*)"\s*\.l10n"##] {
                let regex = try NSRegularExpression(pattern: pattern)
                for match in regex.matches(in: body, range: NSRange(body.startIndex..., in: body)) {
                    if let range = Range(match.range(at: 1), in: body) {
                        used.insert(String(body[range]))
                    }
                }
            }
        }
        for key in used {
            XCTAssertTrue(table.contains("\"\(key)\":"), "no Chinese copy for \(key)")
        }
    }

    /// A static let translates at first access, which can pin English before
    /// a user selects Chinese. User-facing copy must be computed.
    func testNoStaticLocalizedStrings() throws {
        let sourceRoot = repoRoot.appendingPathComponent("Sources/Insomnia", isDirectory: true)
        let files = try FileManager.default.subpathsOfDirectory(atPath: sourceRoot.path)
            .filter { $0.hasSuffix(".swift") }
        let regex = try NSRegularExpression(pattern: #"static\s+(?:nonisolated\s+)?let[^\n]*(?:\.l10n|L10n\.tr\()"#)
        for relative in files {
            let body = try text("Sources/Insomnia/\(relative)")
            XCTAssertEqual(regex.matches(in: body, range: NSRange(body.startIndex..., in: body)).count, 0, "\(relative) caches localized copy in a static let")
        }
    }

    /// AppKit-backed Pickers cache labels on first use. The Settings form must
    /// change identity when the language changes so every option is rebuilt.
    func testSettingsFormRebuildsWhenLanguageChanges() throws {
        let settings = try text("Sources/Insomnia/UI/SettingsView.swift")
        XCTAssertTrue(settings.contains(".id(manager.config.language)"), "SettingsView does not rebuild its Pickers on language change")
    }

    /// The test runner uses domain names only. Duration-based aliases hide
    /// what a tier verifies and make the interface look larger than it is.
    func testRunTestsHasNoLegacyAliases() throws {
        let runner = try text("scripts/run-tests.sh")
        for legacy in ["core|fast", "session|integration", "scripts|slow", "full|all", "Legacy aliases"] {
            XCTAssertFalse(runner.contains(legacy), "run-tests.sh still has \(legacy)")
        }
    }

    /// The scripts take sibling scripts from their own folder only; a path
    /// built from the parent of the script's folder would run whatever
    /// another account put there. RecoveryScriptTests runs both from a zip
    /// layout.
    func testScriptsTakeNothingFromTheFolderAboveTheirOwn() throws {
        for path in ["scripts/install.sh", "scripts/uninstall.sh"] {
            let script = try text(path)
            XCTAssertFalse(script.contains(#"BASH_SOURCE[0]}")/.."#), "\(path) resolves a path from the parent of its folder")
            XCTAssertTrue(script.contains(#"SCRIPT_DIR="$(cd "$("$DIRNAME" "${BASH_SOURCE[0]}")" && pwd)""#), "\(path) has no SCRIPT_DIR")
        }
    }
}
