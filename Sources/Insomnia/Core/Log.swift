import Foundation
import os

/// Unified logging plus a plain-text line appended to insomnia.log, which is
/// shared with backstop.sh so one file tells the whole story.
///
/// The unified log is readable by every program running as the user (and
/// by anyone with a sysdiagnose), so message bodies go there as private
/// data: `log show` prints `<private>` in their place. The bodies name
/// SSIDs, tmux targets, process names and bundle ids. insomnia.log keeps
/// the full text for the user; its permissions are its own protection.
enum Log {
    static let logger = Logger(subsystem: Paths.bundleIdentifier, category: "core")
    private static let lock = NSLock()

    static func info(_ message: String) {
        logger.info("\(message, privacy: .private)")
        append(level: "info", message)
    }

    static func error(_ message: String) {
        logger.error("\(message, privacy: .private)")
        append(level: "error", message)
    }

    /// A hand-edited config can put control characters in an SSID, tmux
    /// target or app id. Keep each message on one line in the plain-text
    /// file and make ANSI, bidi and other control characters visible, so a
    /// message cannot repaint a terminal or spoof a line. The unified log
    /// still receives the original private message above.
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
                 0x200E, 0x200F, 0x2028, 0x2029,
                 0x202A...0x202E, 0x2066...0x2069:
                result += String(format: #"\u{%x}"#, scalar.value)
            default: result.unicodeScalars.append(scalar)
            }
        }
        return result
    }

    static func append(level: String, _ message: String, paths: Paths = .fromEnvironment()) {
        // Local OS time zone with an explicit UTC offset, matching the
        // backstop and LaunchAgent lines in the same file.
        var formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = .autoupdatingCurrent
        formatter.dateFormat = "yyyy-MM-dd'T'HH:mm:ssZ"
        let now = formatter.string(from: Date())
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
            logger.error("insomnia.log: \(error.localizedDescription, privacy: .private)")
        }
    }
}
