import AppKit
import Darwin
import Foundation

/// Spec section 5: Chromium browsers throttle occluded windows unless
/// launched with both flags. Detect, and relaunch with them on request.
enum ChromiumFlags {
    static let occluded = "--disable-backgrounding-occluded-windows"
    static let renderer = "--disable-renderer-backgrounding"
    static let required = [occluded, renderer]

    static let knownBrowsers: [String] = [
        "com.google.Chrome",
        "org.chromium.Chromium",
        "company.thebrowser.Browser",
        "ai.perplexity.comet",
    ]

    /// Known Chromium ids plus any agent-list id mentioning chrome/chromium.
    static func chromiumBundleIds(config: Config) -> [String] {
        var ids = knownBrowsers
        for id in config.agentList {
            let l = id.lowercased()
            if (l.contains("chrome") || l.contains("chromium")), !ids.contains(id) {
                ids.append(id)
            }
        }
        return ids
    }

    /// The name before `=` of a `--flag` or `--flag=value` argument.
    /// Anything else (including a path with spaces or quotes) is nil.
    private static func flagName(of argument: String) -> String? {
        guard argument.hasPrefix("--") else { return nil }
        return argument.split(separator: "=", maxSplits: 1).first.map(String.init) ?? argument
    }

    /// True when both required flags are present as their own argv elements
    /// (`--flag` or `--flag=value`). A flag string inside another argument's
    /// value, such as `--user-data-dir=/tmp/--disable-...`, is never counted.
    static func hasBothFlags(argv: [String]) -> Bool {
        let flags = Set(argv.dropFirst().prefix { $0 != "--" }.compactMap(flagName(of:)))
        return required.allSatisfy { flags.contains($0) }
    }

    /// Arguments worth carrying over on relaunch so the same profile opens.
    static func preservedArgs(argv: [String]) -> [String] {
        argv.dropFirst().prefix { $0 != "--" }.filter {
            $0.hasPrefix("--user-data-dir=") || $0.hasPrefix("--profile-directory=")
        }
    }

    /// Splits `ps -o args=` output on whitespace only. `ps` joins raw argv
    /// with spaces and emits no shell quotes, so shell-style parsing corrupts
    /// paths containing `'` or `\`. Real processes use `argv` above; this is
    /// only for string-shaped callers and the `ps` fallback.
    static func tokenize(_ args: String) -> [String] {
        args.split(whereSeparator: { $0 == " " || $0 == "\t" || $0 == "\n" || $0 == "\r" }).map(String.init)
    }

    static func hasBothFlags(args: String) -> Bool {
        hasBothFlags(argv: tokenize(args))
    }
}

/// The raw argv of a process, read from the kernel without any shell
/// quoting layer. `KERN_PROCARGS2` returns an `Int32` argc, the NUL-terminated
/// executable path, NUL padding, then `argc` NUL-terminated argv strings
/// (followed by the environment, which is deliberately ignored).
enum ProcessArgv {
    static func read(pid: Int32) -> [String]? {
        guard pid > 0 else { return nil }
        var mib: [Int32] = [CTL_KERN, KERN_PROC, KERN_PROCARGS2, pid]
        var size = 0
        guard sysctl(&mib, UInt32(mib.count), nil, &size, nil, 0) == 0, size > 0 else { return nil }
        var buffer = [UInt8](repeating: 0, count: size)
        let ok = buffer.withUnsafeMutableBytes { pointer in
            sysctl(&mib, UInt32(mib.count), pointer.baseAddress, &size, nil, 0) == 0
        }
        guard ok else { return nil }
        return parseProcArgs2(Array(buffer.prefix(size)))
    }

    /// Pure parser for the `KERN_PROCARGS2` payload, so the layout handling
    /// is testable without reading a live process.
    static func parseProcArgs2(_ bytes: [UInt8]) -> [String]? {
        let header = MemoryLayout<Int32>.size
        guard bytes.count > header else { return nil }
        let argc = bytes.withUnsafeBytes { $0.loadUnaligned(fromByteOffset: 0, as: Int32.self) }
        guard argc > 0 else { return nil }
        guard let pathEnd = bytes[header...].firstIndex(of: 0) else { return nil }
        var offset = pathEnd + 1
        while offset < bytes.count, bytes[offset] == 0 { offset += 1 }
        guard Int(argc) <= bytes.count - offset else { return nil }
        var argv: [String] = []
        argv.reserveCapacity(Int(argc))
        for _ in 0..<Int(argc) {
            guard offset < bytes.count else { return nil }
            guard let end = bytes[offset...].firstIndex(of: 0),
                  let argument = String(bytes: bytes[offset..<end], encoding: .utf8) else { return nil }
            argv.append(argument)
            offset = end + 1
        }
        return argv.isEmpty ? nil : argv
    }
}

struct BrowserStatus: Sendable, Equatable {
    let bundleId: String
    let name: String
    let pid: Int32
    let unthrottled: Bool
    /// True when the process's argv could not be read and there is no
    /// earlier status to carry over. It is kept in the list, but not
    /// offered for relaunch, since its flags are unknown.
    var unknown: Bool = false
    var identity: ProcessIdentity? = nil
}

/// The parts of `NSRunningApplication` a scan needs. Injected for tests.
struct BrowserApp: Sendable {
    let bundleId: String?
    let name: String?
    let pid: Int32
    var identity: ProcessIdentity? = nil
}

/// Pin the process shown by the menu across confirmation and later scans.
/// Missing or changed identity prevents the quit request.
struct ThrottledBrowser: Sendable, Hashable {
    let bundleId: String
    let name: String
    var pid: Int32? = nil
    var identity: ProcessIdentity? = nil
}

/// Waits for AppKit termination notifications with one timeout event. This
/// keeps relaunch event-driven instead of waking every few hundred ms.
/// Cancellation ends the wait at once and cleans up the observer and timer.
@MainActor
final class ApplicationTerminationWaiter {
    private let applications: [NSRunningApplication]
    private let center: NotificationCenter
    private let terminate: @MainActor (NSRunningApplication) -> Void
    private var pending: Set<Int32> = []
    private var observer: NSObjectProtocol?
    private var timer: Timer?
    private var continuation: CheckedContinuation<Bool, Never>?

    /// True while a wait is suspended on a continuation.
    var isWaiting: Bool { continuation != nil }

    init(
        applications: [NSRunningApplication],
        center: NotificationCenter = NSWorkspace.shared.notificationCenter,
        terminate: @escaping @MainActor (NSRunningApplication) -> Void = { $0.terminate() }
    ) {
        self.applications = applications
        self.center = center
        self.terminate = terminate
    }

    func terminateAndWait(timeout: TimeInterval) async -> Bool {
        pending = Set(applications.lazy.filter { !$0.isTerminated }.map(\.processIdentifier))
        guard !pending.isEmpty else { return true }

        return await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                self.continuation = continuation
                guard !Task.isCancelled else {
                    finish(allTerminated: false)
                    return
                }
                observer = center.addObserver(
                    forName: NSWorkspace.didTerminateApplicationNotification,
                    object: nil,
                    queue: .main
                ) { [weak self] notification in
                    guard let app = notification.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication else { return }
                    // Delivered on the main queue, so the wait's state can be
                    // updated synchronously, with no pending Task racing the
                    // timeout or cancellation.
                    MainActor.assumeIsolated { self?.applicationTerminated(app.processIdentifier) }
                }

                let timeoutTimer = Timer(timeInterval: timeout, repeats: false) { [weak self] _ in
                    Task { @MainActor [weak self] in self?.finish(allTerminated: false) }
                }
                RunLoop.main.add(timeoutTimer, forMode: .common)
                timer = timeoutTimer

                for application in applications where !application.isTerminated {
                    terminate(application)
                }
            }
        } onCancel: { [weak self] in
            Task { @MainActor [weak self] in self?.finish(allTerminated: false) }
        }
    }

    private func applicationTerminated(_ pid: Int32) {
        guard continuation != nil else { return }
        pending.remove(pid)
        if pending.isEmpty { finish(allTerminated: true) }
    }

    private func finish(allTerminated: Bool) {
        guard let continuation else { return }
        self.continuation = nil
        pending.removeAll()
        timer?.invalidate()
        timer = nil
        if let observer {
            center.removeObserver(observer)
            self.observer = nil
        }
        continuation.resume(returning: allTerminated)
    }
}

/// One running copy of a browser, as the running list showed it. A quit
/// goes to `process`, never to a fresh lookup of `pid`: by the time the
/// quit goes out the pid may belong to another app, while the object
/// stands for this one process and quits nothing once it has exited.
struct BrowserInstance {
    let pid: Int32
    /// The workspace's `NSRunningApplication` in the app; the fake's own
    /// object in tests.
    let process: AnyObject
    /// The kernel's start time for `pid` when the list was read, which a
    /// later process given the same pid cannot share; nil when it could
    /// not be read, and then nothing read by pid can be tied to this
    /// process.
    let identity: ProcessIdentity?
}

/// The process side of a relaunch: which instances of a browser are
/// running, quitting them, launching one. The app's implementation is
/// NSWorkspace and `open -b`; tests inject a fake, so nothing real is quit.
@MainActor
protocol BrowserProcessControlling: AnyObject {
    /// Every running application with this bundle id.
    func runningInstances(bundleId: String) -> [BrowserInstance]
    /// Whether `instance` is still the process the list showed: it has not
    /// exited, and its pid has not gone to a later process. False when
    /// that cannot be confirmed.
    func isRunning(_ instance: BrowserInstance) -> Bool
    /// Ask each instance to quit and wait: true once all have quit, false
    /// when `timeout` passes first.
    func terminateAndWait(_ instances: [BrowserInstance], timeout: TimeInterval) async -> Bool
    /// `open -b <bundleId> --args <arguments>`; throws when `open` fails.
    func launch(bundleId: String, arguments: [String]) async throws
    /// Wait for an application with this bundle id to appear in the running
    /// list: true as soon as one does, false when `timeout` passes first.
    /// Throws CancellationError, and nothing else, when the task is
    /// cancelled during the wait.
    func waitUntilRunning(bundleId: String, timeout: TimeInterval) async throws -> Bool
}

struct BrowserProcessError: Error, LocalizedError, Equatable {
    let detail: String
    var errorDescription: String? { detail }
}

@MainActor
final class WorkspaceBrowserProcesses: BrowserProcessControlling {
    func runningInstances(bundleId: String) -> [BrowserInstance] {
        NSWorkspace.shared.runningApplications
            .filter { $0.bundleIdentifier == bundleId && !$0.isTerminated }
            .map { BrowserInstance(pid: $0.processIdentifier, process: $0, identity: Self.identity(of: $0.processIdentifier)) }
    }

    /// `isTerminated` changes when the workspace's notification arrives,
    /// which can trail the exit; the kernel's start time for the pid says
    /// at once whether it is still this process. Without a recorded start
    /// time, or with one that cannot be read now, nothing confirms it, so
    /// the answer is no.
    func isRunning(_ instance: BrowserInstance) -> Bool {
        guard let application = instance.process as? NSRunningApplication else { return false }
        return Self.isRunning(terminated: application.isTerminated, recorded: instance.identity, pid: instance.pid)
    }

    /// The check itself, apart from the application object, so a test can
    /// run it on the test process's own pid, which stays alive throughout.
    static func isRunning(terminated: Bool, recorded: ProcessIdentity?, pid: Int32) -> Bool {
        guard !terminated, let recorded else { return false }
        return identity(of: pid) == recorded
    }

    /// Quits the application objects the list returned, as found. One whose
    /// process has exited since is skipped, and nothing is looked up again
    /// by pid.
    func terminateAndWait(_ instances: [BrowserInstance], timeout: TimeInterval) async -> Bool {
        let applications = instances.compactMap { $0.process as? NSRunningApplication }
        return await ApplicationTerminationWaiter(applications: applications).terminateAndWait(timeout: timeout)
    }

    func launch(bundleId: String, arguments: [String]) async throws {
        let r = try await Shell.run("/usr/bin/open", ["-b", bundleId, "--args"] + arguments, timeout: 15)
        guard r.succeeded else {
            throw BrowserProcessError(detail: "open exited with status \(r.status)")
        }
    }

    func waitUntilRunning(bundleId: String, timeout: TimeInterval) async throws -> Bool {
        try await Self.poll(timeout: timeout) { !runningInstances(bundleId: bundleId).isEmpty }
    }

    /// Check `condition` every `interval` until it holds (true) or
    /// `timeout` has been slept through (false). The wait is counted in
    /// sleeps, so `sleep` is the only clock, and tests pass one they
    /// control. In a cancelled task `Task.sleep` throws at once, and the
    /// error is passed on: ignoring it would turn this loop into a spin on
    /// the main actor.
    static func poll(
        timeout: TimeInterval,
        every interval: Duration = .milliseconds(250),
        sleep: (Duration) async throws -> Void = { try await Task.sleep(for: $0) },
        until condition: () -> Bool
    ) async throws -> Bool {
        let sleeps = interval > .zero ? Int((.seconds(timeout) / interval).rounded(.up)) : 0
        for _ in 0..<sleeps {
            if condition() { return true }
            try await sleep(interval)
        }
        return condition()
    }

    nonisolated static func identity(of pid: Int32) -> ProcessIdentity? {
        guard case let .present(state) = SignalProcessControl.kernelState(pid: pid) else { return nil }
        return state.identity
    }
}

/// What "Relaunch <browser> unthrottled" did. Anything but `.relaunched`
/// and `.cancelled` is reported to the user in a notification; the
/// browser was quit only in `.launchFailed`, `.didNotStart` and
/// `.cancelled`.
enum RelaunchOutcome: Equatable, Sendable {
    /// Every instance quit, `open` returned 0, and an instance was running
    /// within `startTimeout`.
    case relaunched
    /// No instance was running; nothing to quit.
    case notRunning
    case instanceChanged
    case multipleInstances
    /// The main process's arguments could not be read, so the profile
    /// could not have been carried over. Nothing was quit.
    case argumentsUnreadable
    /// An instance was still running after the wait. Nothing was launched:
    /// `open` would have put a second copy beside it.
    case stillRunning
    /// Every instance quit, then `open` failed. The browser is not running.
    case launchFailed
    /// Every instance quit and `open` returned 0, but no instance was
    /// running `startTimeout` later. The browser is not running.
    case didNotStart
    /// Every instance quit and `open` returned 0, then the task was
    /// cancelled during the start wait because the session ended. Not
    /// reported: the user ended the session, and whether the browser came
    /// up is not known.
    case cancelled

    /// The notification body, naming the browser; nil when the relaunch
    /// happened.
    func explanation(browser name: String) -> String? {
        switch self {
        case .relaunched, .cancelled:
            nil
        case .notRunning:
            "\(name) is not running. Nothing was quit or relaunched."
        case .instanceChanged:
            L10n.tr("The %@ instance changed or could not be verified. Reopen the menu and try again.", name)
        case .multipleInstances:
            L10n.tr("Multiple instances of %@ are running. Leave only one running and try again.", name)
        case .argumentsUnreadable:
            L10n.tr("Could not read %@'s profile arguments. The browser was left running.", name)
        case .stillRunning:
            "\(name) did not quit within \(Int(BrowserThrottle.quitTimeout)) s, so nothing was relaunched. It may still quit later. If it does, open it again yourself."
        case .launchFailed:
            L10n.tr("%@ quit but could not be relaunched. Open it yourself.", name)
        case .didNotStart:
            "\(name) quit and was asked to open again, but it was not running after \(Int(BrowserThrottle.startTimeout)) s. Open it yourself."
        }
    }
}

@MainActor
final class BrowserThrottle {
    typealias ArgsReader = @Sendable (_ pid: Int32) async throws -> String
    typealias ArgvReader = @Sendable (_ pid: Int32) async throws -> [String]

    /// How long a browser gets to quit before the relaunch gives up.
    nonisolated static let quitTimeout: TimeInterval = 10
    /// How long a relaunched browser gets to show up in the running list
    /// before the relaunch is reported as failed.
    nonisolated static let startTimeout: TimeInterval = 5

    // Session cancellation can discard the caller while quit/open is in flight.
    // Keep those operations until application termination can await them.
    private var committed: [UUID: Task<RelaunchOutcome?, Never>] = [:]
    private var terminating = false

    func finishForTermination() async {
        terminating = true
        // Each pair is already bounded by the quit and open timeouts.
        for operation in committed.values { _ = await operation.value }
    }

    private(set) var statuses: [BrowserStatus] = []
    /// Running Chromium browsers missing either flag.
    var throttledBrowsers: [ThrottledBrowser] {
        statuses.filter { !$0.unthrottled && !$0.unknown }.map { ThrottledBrowser(bundleId: $0.bundleId, name: $0.name, pid: $0.pid, identity: $0.identity) }
    }

    /// Bumped at the start of every scan. Only the newest scan may publish
    /// `statuses`, so an older scan whose argv reads finished later cannot
    /// overwrite a newer result.
    private var scanGeneration = 0

    private let readArgs: ArgsReader?
    private let argvReader: ArgvReader?
    private let processes: any BrowserProcessControlling
    private let useKernelIdentity: Bool
    private let runningApps: @Sendable () -> [BrowserApp]

    init(
        readArgs: ArgsReader? = nil,
        argvReader: ArgvReader? = nil,
        processes: (any BrowserProcessControlling)? = nil,
        runningApps: (@Sendable () -> [BrowserApp])? = nil
    ) {
        self.readArgs = readArgs
        self.argvReader = argvReader
        self.processes = processes ?? WorkspaceBrowserProcesses()
        self.useKernelIdentity = runningApps == nil
        self.runningApps = runningApps ?? {
            NSWorkspace.shared.runningApplications.map {
                BrowserApp(bundleId: $0.bundleIdentifier, name: $0.localizedName, pid: $0.processIdentifier)
            }
        }
    }

    /// Only scans can use flattened ps output. A relaunch must preserve
    /// argument boundaries, including spaces in profile paths.
    private func readArgv(pid: Int32, forRelaunch: Bool = false) async throws -> [String] {
        let exact: [String]?
        if let argvReader {
            exact = try await argvReader(pid)
        } else {
            exact = readArgs == nil ? ProcessArgv.read(pid: pid) : nil
        }
        if let exact, exact.first?.isEmpty == false { return exact }
        guard !forRelaunch else { throw BrowserProcessError(detail: "complete argv unavailable") }
        let line = try await (readArgs ?? Self.psArgs)(pid)
        guard !line.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            throw BrowserProcessError(detail: "ps printed nothing for pid \(pid)")
        }
        return ChromiumFlags.tokenize(line)
    }

    /// Inspect every running Chromium browser's main process. Overlapping
    /// scans are serialised by generation: only the one started last
    /// publishes its result. An unreadable argv keeps the browser's last
    /// known status (or marks it unknown), so a transient `ps` failure does
    /// not make it vanish from the list.
    @discardableResult
    func scan(config: Config) async -> [BrowserStatus] {
        scanGeneration += 1
        let generation = scanGeneration
        let ids = ChromiumFlags.chromiumBundleIds(config: config)
        let previous = Dictionary(uniqueKeysWithValues: statuses.map { ($0.pid, $0) })
        var out: [BrowserStatus] = []
        let apps = runningApps()
        // An exiting process can have an invalid PID. Ambiguous entries
        // cannot identify a relaunch target or key the next scan's cache.
        let counts = Dictionary(grouping: apps, by: \.pid)
        for app in apps {
            guard app.pid > 1, counts[app.pid]?.count == 1,
                  let id = app.bundleId, ids.contains(id) else { continue }
            let pid = app.pid
            let name = app.name ?? id
            let identity = useKernelIdentity ? WorkspaceBrowserProcesses.identity(of: pid) : app.identity
            do {
                let argv = try await readArgv(pid: pid)
                out.append(BrowserStatus(bundleId: id, name: name, pid: pid, unthrottled: ChromiumFlags.hasBothFlags(argv: argv), identity: identity))
            } catch {
                Log.error("browser throttle: could not read arguments")
                if let identity, let last = previous[pid], last.bundleId == id, last.identity == identity {
                    out.append(BrowserStatus(bundleId: id, name: name, pid: pid, unthrottled: last.unthrottled, unknown: last.unknown, identity: identity))
                } else {
                    out.append(BrowserStatus(bundleId: id, name: name, pid: pid, unthrottled: false, unknown: true))
                }
            }
        }
        guard generation == scanGeneration, !Task.isCancelled else { return statuses }
        statuses = out
        if !throttledBrowsers.isEmpty {
            Log.info("throttled browsers: \(throttledBrowsers.count)")
        }
        return out
    }

    /// Require one instance, ask it to quit and wait up to `quitTimeout` for it to
    /// exit, and only then launch it with both flags and the profile
    /// arguments it had. The arguments are read first: a browser whose
    /// arguments cannot be read is not quit, since a relaunch without them
    /// could open another profile. The kernel lookup uses a pid, so the read counts
    /// only if the kernel's start time for that pid was read before it and
    /// matches after it; a main process that exits during the read, or
    /// whose start time cannot be read, counts as unreadable too, since
    /// the pid may have named another process. The quit goes to the
    /// instances the list returned, not to their pids. After the wait the
    /// running list is read again, and an instance still there (the waiter
    /// timed out, or one appeared meanwhile) means nothing is launched.
    /// `open` returning 0 is not the end either: the running list is
    /// polled for up to `startTimeout`, and a browser that has not appeared
    /// by then is reported, so the user is not left without a browser and
    /// without a word.
    func relaunchUnthrottled(_ target: ThrottledBrowser) async -> RelaunchOutcome {
        guard !terminating else { return .cancelled }
        let bundleId = target.bundleId
        let instances = processes.runningInstances(bundleId: bundleId)
        guard let main = instances.first else {
            Log.info("relaunch: browser is not running")
            return .notRunning
        }
        guard instances.count == 1 else { return .multipleInstances }
        let extra: [String]
        do {
            guard main.identity != nil else {
                throw BrowserProcessError(detail: "the start time of pid \(main.pid) could not be read to check them")
            }
            guard target.pid == main.pid, target.identity == main.identity else { return .instanceChanged }
            let argv = try await readArgv(pid: main.pid, forRelaunch: true)
            guard processes.isRunning(main) else {
                throw BrowserProcessError(detail: "pid \(main.pid) exited while they were read, or could not be checked")
            }
            guard processes.runningInstances(bundleId: bundleId).count == 1 else { return .multipleInstances }
            extra = ChromiumFlags.preservedArgs(argv: argv)
        } catch {
            Log.error("relaunch: could not read browser arguments; not quitting")
            return .argumentsUnreadable
        }
        guard !terminating, !Task.isCancelled else { return .cancelled }
        // Once committed, keep the bounded quit/open pair together even
        // if the session ends. Only the subsequent status poll is cancellable.
        let id = UUID()
        let operation = Task { @MainActor [processes] () -> RelaunchOutcome? in
            guard processes.isRunning(main) else { return .instanceChanged }
            guard processes.runningInstances(bundleId: bundleId).count == 1 else { return .multipleInstances }
            let quit = await processes.terminateAndWait(instances, timeout: Self.quitTimeout)
            guard quit, processes.runningInstances(bundleId: bundleId).isEmpty else { return .stillRunning }
            do {
                try await processes.launch(bundleId: bundleId, arguments: ChromiumFlags.required + extra)
                return nil
            } catch {
                Log.error("browser launch failed (code \((error as NSError).code))")
                return .launchFailed
            }
        }
        committed[id] = operation
        let failure = await operation.value
        committed[id] = nil
        if let failure { return failure }
        guard !Task.isCancelled else { return .cancelled }
        let started: Bool
        do {
            started = try await processes.waitUntilRunning(bundleId: bundleId, timeout: Self.startTimeout)
        } catch {
            Log.info("relaunch: start check cancelled after open returned; not reporting")
            return .cancelled
        }
        guard started else {
            Log.error("relaunch: browser not running \(Int(Self.startTimeout)) s after open returned")
            return .didNotStart
        }
        Log.info("relaunched browser unthrottled")
        return .relaunched
    }

    static let psArgs: ArgsReader = { pid in
        let r = try await Shell.run("/bin/ps", ["-ww", "-o", "args=", "-p", String(pid)], timeout: 5)
        return r.stdout
    }
}
