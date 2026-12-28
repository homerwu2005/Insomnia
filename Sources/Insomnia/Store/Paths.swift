import Foundation

/// In-process test fixtures can opt in to a relocated tree. The executable
/// rejects the test environment before session commands or app startup,
/// matching the production install, uninstall and recovery scripts.
///
/// Default layout:
///   ~/Applications/Insomnia.app/Contents/Resources/backstop.sh
///   ~/Library/Application Support/Insomnia/{session.json,state.json,config.json,unfinished-command.json}
///   ~/Library/Logs/Insomnia/{insomnia.log,handoffs.log}
///   ~/Library/LaunchAgents/com.insomnia.backstop.plist
///
/// With INSOMNIA_HOME=/x:
///   /x/Insomnia.app/Contents/Resources/backstop.sh
///   /x/{session.json,state.json,config.json,unfinished-command.json}
///   /x/Logs/{insomnia.log,handoffs.log}
///   /x/LaunchAgents/com.insomnia.backstop.plist
struct Paths: Sendable, Equatable {
    static let environmentKey = "INSOMNIA_HOME"
    /// Explicit test-harness opt-in for a relocated tree.
    static let relocatedEnvironmentKey = "INSOMNIA_RELOCATED_HOME"
    static let backstopLabel = "com.insomnia.backstop"
    static let bundleIdentifier = "com.kgarg.insomnia"

    let appSupport: URL
    let logs: URL
    let launchAgents: URL
    /// Where install.sh puts the app bundle. backstop.sh is sealed inside it.
    let appBundle: URL

    init(appSupport: URL, logs: URL, launchAgents: URL, appBundle: URL) {
        self.appSupport = appSupport
        self.logs = logs
        self.launchAgents = launchAgents
        self.appBundle = appBundle
    }

    /// Relocated layout rooted at one directory (used for INSOMNIA_HOME).
    init(root: URL) {
        self.init(
            appSupport: root,
            logs: root.appendingPathComponent("Logs", isDirectory: true),
            launchAgents: root.appendingPathComponent("LaunchAgents", isDirectory: true),
            appBundle: root.appendingPathComponent("Insomnia.app", isDirectory: true)
        )
    }

    /// The standard per-user layout under ~/Library.
    static var standard: Paths {
        let home = FileManager.default.homeDirectoryForCurrentUser
        let library = home.appendingPathComponent("Library", isDirectory: true)
        return Paths(
            appSupport: library.appendingPathComponent("Application Support/Insomnia", isDirectory: true),
            logs: library.appendingPathComponent("Logs/Insomnia", isDirectory: true),
            launchAgents: library.appendingPathComponent("LaunchAgents", isDirectory: true),
            appBundle: home.appendingPathComponent("Applications/Insomnia.app", isDirectory: true)
        )
    }

    static func requestsRelocation(_ env: [String: String] = ProcessInfo.processInfo.environment) -> Bool {
        env[relocatedEnvironmentKey] == "1" || env[environmentKey]?.isEmpty == false
    }

    /// `INSOMNIA_HOME` when the test harness has explicitly opted in, else
    /// `standard`. A production process must not be redirected by an
    /// environment variable alone.
    static func fromEnvironment(_ env: [String: String] = ProcessInfo.processInfo.environment) -> Paths {
        guard env[relocatedEnvironmentKey] == "1",
              let root = env[environmentKey], !root.isEmpty else {
            return .standard
        }
        return Paths(root: URL(fileURLWithPath: root, isDirectory: true))
    }

    var sessionFile: URL { appSupport.appendingPathComponent("session.json") }
    /// Where an unreadable session.json goes: this prefix, an OS-local short
    /// stamp (yyyyMMdd-HHmmss) and, if that name is taken, -1, -2, ... The
    /// same shape is produced by backstop.sh and removed by `uninstall.sh --purge`.
    static let unreadableSessionPrefix = "session.json.unreadable-"
    var stateFile: URL { appSupport.appendingPathComponent("state.json") }
    var configFile: URL { appSupport.appendingPathComponent("config.json") }
    /// Where an unreadable config.json goes: the same locally stamped, never
    /// overwritten shape as session.json, so a bad file is kept as evidence
    /// before defaults are written in its place.
    static let unreadableConfigPrefix = "config.json.unreadable-"
    /// scripts/backstop.sh as install.sh seals it into a bundle, under
    /// Contents/Resources, before the bundle is signed. The LaunchAgent
    /// verifies the bundle's signature before running it (LaunchdBackstop).
    static func backstopScript(inBundle bundle: URL) -> URL {
        bundle.appendingPathComponent("Contents/Resources/backstop.sh")
    }
    /// The sealed backstop.sh of the installed bundle.
    var backstopScript: URL { Self.backstopScript(inBundle: appBundle) }
    /// flock(2) file shared with backstop.sh (`lockf -k` on the same path).
    /// Created once, never unlinked, so both sides lock the same inode.
    var recoveryLock: URL { appSupport.appendingPathComponent(".recovery.lock") }
    /// The `sudo pmset` left running that holds the recovery lock, written
    /// while it runs so a relaunch after a crash can name it. Removed when
    /// it exits, and by the next transaction that takes the lock.
    var unfinishedCommandFile: URL { appSupport.appendingPathComponent("unfinished-command.json") }
    /// Written by scripts/simulate-lid.sh ("closed" or "open") to drive the
    /// lid-close action path without touching the hinge. See LidSimulation.
    var simulateLidFile: URL { appSupport.appendingPathComponent("simulate-lid") }
    /// `Insomnia --session` writes each request to its own file, named by
    /// the command line's id, for the running app (`SessionCommandWatcher`),
    /// and the app answers next to it.
    func sessionCommandRequest(_ id: String) -> URL {
        appSupport.appendingPathComponent("session-command.\(id).request")
    }
    func sessionCommandReply(_ id: String) -> URL {
        appSupport.appendingPathComponent("session-command.\(id).reply")
    }
    /// The id in a request or answer file name; nil for any other name.
    static func sessionCommandRequestID(_ name: String) -> String? { sessionCommandID(name, suffix: ".request") }
    static func sessionCommandReplyID(_ name: String) -> String? { sessionCommandID(name, suffix: ".reply") }
    private static func sessionCommandID(_ name: String, suffix: String) -> String? {
        let prefix = "session-command."
        guard name.hasPrefix(prefix), name.hasSuffix(suffix), name.count > prefix.count + suffix.count else { return nil }
        let id = String(name.dropFirst(prefix.count).dropLast(suffix.count))
        return SessionCommand.isRequestID(id) ? id : nil
    }

    /// Both logs are owner-only and rotate to `<name>.1` past
    /// `OwnerOnly.maxLogBytes`; uninstall.sh --purge removes the `.1` too.
    var logFile: URL { logs.appendingPathComponent("insomnia.log") }
    var handoffsLog: URL { logs.appendingPathComponent("handoffs.log") }

    var backstopPlist: URL { launchAgents.appendingPathComponent("\(Paths.backstopLabel).plist") }

    /// Create every directory Insomnia writes into. Its own two are made
    /// 0700 (an existing one is tightened); the LaunchAgents directory is
    /// shared with every other login agent, so it is only created.
    func createDirectories() throws {
        if let problem = try OwnerOnly.createDirectory(appSupport) { OwnerOnly.reportOnce(problem) }
        if let problem = try OwnerOnly.createDirectory(logs) { OwnerOnly.reportOnce(problem) }
        try FileManager.default.createDirectory(at: launchAgents, withIntermediateDirectories: true)
    }
}
