import OSLog
import XCTest
@testable import Insomnia

/// What reaches the unified log is readable by every program running as
/// the user. Omit sensitive fields at the source, and also mark the
/// remaining diagnostic text private in the unified log.
final class LogPrivacyTests: XCTestCase {
    var home: TempHome!

    override func setUp() { home = TempHome() }
    override func tearDown() { home.destroy() }

    func testLogAbbreviatesHomeDirectoryInErrors() throws {
        Log.error("could not read \(NSHomeDirectory())/Library/example")
        let file = try String(contentsOf: home.paths.logFile, encoding: .utf8)
        XCTAssertTrue(file.contains("~/Library/example"))
        XCTAssertFalse(file.contains(NSHomeDirectory() + "/"))
    }

    func testUnifiedLogRedactsMessageBodiesWhileTheFileKeepsThem() throws {
        let token = "probe-\(UUID().uuidString)"
        let since = Date()
        Log.info("diagnostic \(token)")
        Log.error("failure \(token)")
        // A line that is private by construction shows whether this Mac has
        // private data logging enabled: then the store returns every body
        // in clear and the redaction cannot be observed, whatever Log does.
        let probe = Logger(subsystem: Paths.bundleIdentifier, category: "privacy-probe")
        probe.info("probe \(token, privacy: .private)")

        // The process reads its own entries back the way `log show` would.
        let store = try OSLogStore(scope: .currentProcessIdentifier)
        let predicate = NSPredicate(format: "subsystem == %@", Paths.bundleIdentifier)
        var entries: [OSLogEntryLog] = []
        let deadline = Date().addingTimeInterval(10)
        repeat {
            entries = try store.getEntries(at: store.position(date: since), matching: predicate)
                .compactMap { $0 as? OSLogEntryLog }
            if entries.count >= 3 { break }
            Thread.sleep(forTimeInterval: 0.1)
        } while Date() < deadline
        if entries.contains(where: { $0.category == "privacy-probe" && $0.composedMessage.contains(token) }) {
            throw XCTSkip("private data logging is enabled on this Mac, so the unified log returns message bodies in clear")
        }
        let messages = entries.filter { $0.category == "core" }.map(\.composedMessage)
        if messages.isEmpty {
            throw XCTSkip("the unified log delivered no entries for this process within 10 s")
        }

        XCTAssertGreaterThanOrEqual(messages.count, 2, "only \(messages.count) of the two lines reached the unified log")
        for m in messages {
            XCTAssertFalse(m.contains(token), "unified log carries the message body: \(m)")
        }
        XCTAssertTrue(messages.contains("<private>"), "no entry was redacted: \(messages)")

        let file = try String(contentsOf: home.paths.logFile, encoding: .utf8)
        XCTAssertTrue(file.contains("[info] insomnia: diagnostic \(token)"), file)
        XCTAssertTrue(file.contains("[error] insomnia: failure \(token)"), file)
    }

    /// Plain-text log lines use the OS current time zone in a short
    /// `yyyy-MM-dd HH:mm:ss` format, with no T, Z, or UTC offset.
    func testPlainTextLogTimestampIsShortLocalTime() throws {
        let before = Date()
        Log.append(level: "info", "local time", paths: home.paths)
        let after = Date()
        let line = try XCTUnwrap(try String(contentsOf: home.paths.logFile, encoding: .utf8)
            .components(separatedBy: "\n").first)
        let parts = line.split(separator: " ", maxSplits: 3)
        XCTAssertEqual(parts.count, 4, line)
        let stamp = "\(parts[0]) \(parts[1])"
        XCTAssertNotNil(stamp.range(of: #"^\d{4}-\d{2}-\d{2} \d{2}:\d{2}:\d{2}$"#, options: .regularExpression),
                        "expected short local date-time, got \(stamp)")
        XCTAssertFalse(stamp.contains("T") || stamp.contains("Z") || stamp.contains("+"), stamp)
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.timeZone = .autoupdatingCurrent
        f.dateFormat = "yyyy-MM-dd HH:mm:ss"
        let parsed = try XCTUnwrap(f.date(from: stamp))
        XCTAssertGreaterThanOrEqual(parsed.timeIntervalSince(before), -1)
        XCTAssertLessThanOrEqual(parsed.timeIntervalSince(after), 1)
    }

    /// Config strings can contain line breaks. They stay one line in
    /// insomnia.log, so a value in a message cannot forge a log level.
    func testPlainTextLogEscapesCarriageReturnsAndNewlines() throws {
        Log.append(level: "info", "forged\r\n[error] insomnia: fake\nthen\rmore", paths: home.paths)
        let file = try String(contentsOf: home.paths.logFile, encoding: .utf8)
        let lines = file.components(separatedBy: "\n")
        XCTAssertEqual(lines.count, 2, file)
        XCTAssertEqual(lines[1], "")
        XCTAssertTrue(
            lines[0].hasSuffix(#"[info] insomnia: forged\r\n[error] insomnia: fake\nthen\rmore"#),
            file
        )
        XCTAssertFalse(file.contains("\r"), file)
    }

    /// Terminal escapes and bidi marks must be stored as visible text, not
    /// interpreted when the log is read in a terminal or editor.
    func testPlainTextLogEscapesAnsiAndDirectionMarks() throws {
        Log.append(level: "info", "bad\u{1B}[31m\u{202E}\u{2028}\u{9B}end", paths: home.paths)
        let file = try String(contentsOf: home.paths.logFile, encoding: .utf8)
        XCTAssertTrue(file.contains(#"[info] insomnia: bad\e[31m\u{202e}\u{2028}\u{9b}end"#), file)
        XCTAssertFalse(file.unicodeScalars.contains { $0.value == 0x1B }, file)
        XCTAssertFalse(file.unicodeScalars.contains { $0.value == 0x202E }, file)
        XCTAssertFalse(file.unicodeScalars.contains { $0.value == 0x2028 }, file)
    }
}

extension LogPrivacyTests {
    @MainActor
    func testPowerDiagnosticsDiscardPathsAndRawOutput() {
        let sensitive = "/Users/example-person/private\nextra diagnostic"
        let error = SleepGuardError(status: 13, stderr: "sudo: " + sensitive)
        XCTAssertTrue(error.localizedDescription.contains("install.sh"))
        XCTAssertTrue(error.localizedDescription.contains("13"))
        XCTAssertFalse(error.localizedDescription.contains("example-person"))
        XCTAssertFalse(error.localizedDescription.contains("extra diagnostic"))
        XCTAssertFalse(PmsetSleepGuard.lowPowerModeUnreadable("Battery Power:\n lowpowermode " + sensitive).contains("example-person"))
        XCTAssertFalse(ShellError.launchFailed(exe: sensitive, underlying: sensitive).localizedDescription.contains("example-person"))
    }

    @MainActor
    func testSleepFailureStillExplainsTheFixWithoutLoggingStderr() async throws {
        let h = Harness()
        defer { h.home.destroy() }
        h.guardFake.throwOn = ["disablesleep 1"]
        let m = h.makeManager()
        await m.start(duration: 3600)
        XCTAssertTrue(m.lastError?.contains("install.sh") == true)
        let log = try String(contentsOf: h.home.paths.logFile, encoding: .utf8)
        XCTAssertTrue(log.contains("could not disable sleep (status 1)"))
        XCTAssertFalse(log.contains("sudo: a password is required"))
    }

    func testCommandDiagnosticsDoNotInterpolateArgumentsOrOutput() {
        let error = SleepGuardError(status: 72, stderr: "private-stderr")
        XCTAssertEqual(Log.commandFailure("probe failed", error), "probe failed (status 72)")
        let failure = BackstopError(message: "launchctl private-stderr")
        XCTAssertFalse(Log.commandFailure("bootstrap failed", failure).contains("private-stderr"))
    }
}
