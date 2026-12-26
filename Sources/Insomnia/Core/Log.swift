import Foundation
import os

/// Unified logging plus a plain-text line appended to insomnia.log, which is
/// shared with backstop.sh so one file tells the whole story.
///
/// The unified log is readable by every program running as the user (and
/// by anyone with a sysdiagnose), so message bodies go there as private
/// data. Omit sensitive fields at the call site before either sink sees
/// them. The app abbreviates the home directory prefix in messages.
enum Log {
    static let logger = Logger(subsystem: Paths.bundleIdentifier, category: "core")
    private static let lock = NSLock()
    private static let homePrefix = NSHomeDirectory() + "/"

    private static func removingHomePath(_ message: String) -> String {
        message.replacingOccurrences(of: homePrefix, with: "~/")
    }

    /// Never interpolate a tool's stderr, arguments or output into either sink.
    static func commandFailure(_ operation: String, _ error: Error) -> String {
        if let failure = error as? SleepGuardError {
            return "\(operation) (status \(failure.status))"
        }
        return "\(operation) (code \((error as NSError).code))"
    }

    static func info(_ message: String) {
        let message = removingHomePath(message)
        logger.info("\(message, privacy: .private)")
        append(level: "info", message)
    }

    static func error(_ message: String) {
        let message = removingHomePath(message)
        logger.error("\(message, privacy: .private)")
        append(level: "error", message)
    }

    /// An external error can contain control characters.
    /// Keep each message on one line in the plain-text
    /// file and make ANSI, bidi and other control characters visible, so a
    /// message cannot repaint a terminal or spoof a line. Both sinks receive
    /// the same home-abbreviated message above; only the plain-text file gets
    /// this escaping, and the unified log marks its body private.
    static func escapedForFile(_ message: String) -> String {
        var result = ""
        for scalar in message.unicodeScalars {
            switch scalar.value {
            case 0x0A: result += #"\n"#
            case 0x0D: result += #"\r"#
            case 0x09: result += #"\t"#
            case 0x1B: result += #"\e"#
            case 0x7F: result += #"\u{7f}"#
            case 0x00...0x1F, 0x80...0x9F,
                 0x061C, 0x200E, 0x200F, 0x2028, 0x2029,
                 0x202A...0x202E, 0x2066...0x2069:
                result += String(format: #"\u{%x}"#, scalar.value)
            default: result.unicodeScalars.append(scalar)
            }
        }
        return result
    }

    static func append(level: String, _ message: String, paths: Paths = .fromEnvironment()) {
        // Short local date-time, matching the backstop and LaunchAgent lines
        // in the same file.
        let now = SessionMath.formatLocalDateTime(Date(), includeSeconds: true)
        let line = "\(now) [\(level)] insomnia: \(escapedForFile(message))\n"
        lock.lock()
        defer { lock.unlock() }
        do {
            // Owner-only, and rotated to insomnia.log.1 past OwnerOnly.maxLogBytes.
            // A chmod or rotation that fails is thrown after the line is
            // written, so it reaches the unified log below.
            try OwnerOnly.appendToLog(line, at: paths.logFile)
        } catch {
            // The description carries a path under the home directory.
            logger.error("insomnia.log: \(removingHomePath(error.localizedDescription), privacy: .private)")
        }
    }
}
