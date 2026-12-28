import AppKit
import XCTest
@testable import Insomnia

final class BrowserThrottleTests: XCTestCase {
    let chrome = "/Applications/Google Chrome.app/Contents/MacOS/Google Chrome"

    func testBothFlagsPresent() {
        XCTAssertTrue(ChromiumFlags.hasBothFlags(argv: [
            chrome, "--disable-backgrounding-occluded-windows", "--disable-renderer-backgrounding",
        ]))
        XCTAssertTrue(ChromiumFlags.hasBothFlags(argv: [
            chrome, "--disable-renderer-backgrounding", "--foo=bar", "--disable-backgrounding-occluded-windows",
        ]))
        XCTAssertTrue(ChromiumFlags.hasBothFlags(argv: [
            chrome, "--disable-backgrounding-occluded-windows=1", "--disable-renderer-backgrounding=true",
        ]))
        // String-compatible entry points (injected ps-style reader / fallback).
        XCTAssertTrue(ChromiumFlags.hasBothFlags(args: "\(chrome) --disable-backgrounding-occluded-windows --disable-renderer-backgrounding"))
        XCTAssertTrue(ChromiumFlags.hasBothFlags(args: "\(chrome) --disable-renderer-backgrounding --foo=bar --disable-backgrounding-occluded-windows\n"))
    }

    func testSwitchTerminatorStopsDetectionAndProfileCopy() {
        let args = [chrome, "--profile-directory=Work", "--", "--user-data-dir=/tmp/ignored"] + ChromiumFlags.required
        XCTAssertFalse(ChromiumFlags.hasBothFlags(argv: args))
        XCTAssertEqual(ChromiumFlags.preservedArgs(argv: args), ["--profile-directory=Work"])
    }

    func testOneFlagIsNotEnough() {
        XCTAssertFalse(ChromiumFlags.hasBothFlags(argv: [chrome, "--disable-backgrounding-occluded-windows"]))
        XCTAssertFalse(ChromiumFlags.hasBothFlags(argv: [chrome, "--disable-renderer-backgrounding"]))
        XCTAssertFalse(ChromiumFlags.hasBothFlags(args: "\(chrome) --disable-backgrounding-occluded-windows"))
        XCTAssertFalse(ChromiumFlags.hasBothFlags(args: "\(chrome) --disable-renderer-backgrounding"))
    }

    func testNoFlags() {
        XCTAssertFalse(ChromiumFlags.hasBothFlags(argv: [chrome]))
        XCTAssertFalse(ChromiumFlags.hasBothFlags(argv: []))
        XCTAssertFalse(ChromiumFlags.hasBothFlags(args: chrome))
        XCTAssertFalse(ChromiumFlags.hasBothFlags(args: ""))
    }

    /// A flag string inside the value of another argv element is not a flag.
    func testFlagsInsideAnotherArgumentDoNotCount() {
        let path = "--user-data-dir=/tmp/--disable-backgrounding-occluded-windows --disable-renderer-backgrounding"
        XCTAssertFalse(ChromiumFlags.hasBothFlags(argv: [chrome, path]))
        XCTAssertFalse(ChromiumFlags.hasBothFlags(argv: [
            chrome, "--note='--disable-backgrounding-occluded-windows --disable-renderer-backgrounding'",
        ]))
        XCTAssertFalse(ChromiumFlags.hasBothFlags(args: "\(chrome) --user-data-dir=\"/tmp/--disable-backgrounding-occluded-windows --disable-renderer-backgrounding\""))
    }

    /// M12: real argv elements containing `'`, `\` and spaces stay intact,
    /// and flags beside them are still recognised.
    func testRealArgvWithQuotesBackslashesAndSpaces() {
        let profileWithFlags = "--user-data-dir=/Users/O'Brien/My\\ Profile/--disable-backgrounding-occluded-windows --disable-renderer-backgrounding"
        XCTAssertFalse(ChromiumFlags.hasBothFlags(argv: [chrome, profileWithFlags]))
        XCTAssertEqual(ChromiumFlags.preservedArgs(argv: [chrome, profileWithFlags]), [profileWithFlags])

        let argv = [
            chrome,
            "--user-data-dir=/Users/O'Brien/My Profile",
            "--profile-directory=Profile 2",
            "--disable-backgrounding-occluded-windows",
            "--disable-renderer-backgrounding",
        ]
        XCTAssertTrue(ChromiumFlags.hasBothFlags(argv: argv))
        XCTAssertEqual(
            ChromiumFlags.preservedArgs(argv: argv),
            ["--user-data-dir=/Users/O'Brien/My Profile", "--profile-directory=Profile 2"]
        )
    }

    /// M12: the KERN_PROCARGS2 payload is argc + executable path + NUL
    /// padding + argv + environment. Environment entries must not be parsed
    /// as argv, and exact argument bytes must survive.
    func testParseProcArgs2PreservesQuotesBackslashesAndSpaces() {
        let argv = [
            chrome,
            "--user-data-dir=/Users/O'Brien/My\\ Profile",
            "--profile-directory=Profile 2",
            "--disable-backgrounding-occluded-windows",
            "--disable-renderer-backgrounding",
        ]
        var bytes: [UInt8] = []
        withUnsafeBytes(of: Int32(argv.count)) { bytes.append(contentsOf: $0) }
        func append(_ string: String) {
            bytes.append(contentsOf: string.utf8)
            bytes.append(0)
        }
        append(chrome)
        bytes.append(contentsOf: [0, 0, 0]) // padding between the path and argv[0]
        for argument in argv { append(argument) }
        XCTAssertNil(ProcessArgv.parseProcArgs2(Array(bytes.dropLast())))
        XCTAssertNil(ProcessArgv.parseProcArgs2(Array(bytes.dropLast()) + [255, 0]))
        append("PATH=/usr/bin")
        append("--user-data-dir=/tmp/env-only")

        let parsed = ProcessArgv.parseProcArgs2(bytes)
        XCTAssertEqual(parsed, argv)
        XCTAssertTrue(ChromiumFlags.hasBothFlags(argv: parsed ?? []))
        XCTAssertEqual(
            ChromiumFlags.preservedArgs(argv: parsed ?? []),
            ["--user-data-dir=/Users/O'Brien/My\\ Profile", "--profile-directory=Profile 2"]
        )
        XCTAssertNil(ProcessArgv.parseProcArgs2([]))
        XCTAssertNil(ProcessArgv.parseProcArgs2(Array("junk".utf8)))
    }

    /// When the kernel sysctl is available, reading the test process's own
    /// argv returns its real executable path.
    func testProcessArgvReadOfOwnProcessWhenAvailable() {
        guard let argv = ProcessArgv.read(pid: ProcessInfo.processInfo.processIdentifier) else { return }
        XCTAssertTrue(argv.first?.hasPrefix("/") == true)
    }

    func testPrefixLookalikesDoNotCount() {
        XCTAssertFalse(ChromiumFlags.hasBothFlags(argv: [
            chrome, "--disable-backgrounding-occluded-windows-x", "--disable-renderer-backgrounding",
        ]))
        XCTAssertFalse(ChromiumFlags.hasBothFlags(args: "\(chrome) --disable-backgrounding-occluded-windows-x --disable-renderer-backgrounding"))
    }

    /// `ps` joins raw argv with spaces and emits no shell quotes, so the
    /// string helper splits on whitespace only.
    func testTokenizer() {
        XCTAssertEqual(ChromiumFlags.tokenize("a  b\t'c d' \"e f\" g\\ h"), ["a", "b", "'c", "d'", "\"e", "f\"", "g\\", "h"])
        XCTAssertEqual(ChromiumFlags.tokenize(""), [])
    }

    func testPreservedArgs() {
        XCTAssertEqual(
            ChromiumFlags.preservedArgs(argv: [chrome, "--user-data-dir=/tmp/p", "--profile-directory=Profile 2", "--no-first-run"]),
            ["--user-data-dir=/tmp/p", "--profile-directory=Profile 2"]
        )
    }

    func testChromiumBundleIdsFromAgentList() {
        var c = Config()
        c.agentList = ["com.example.chromeagent", "dev.some.Chromium-Fork", "com.apple.Safari"]
        let ids = ChromiumFlags.chromiumBundleIds(config: c)
        XCTAssertTrue(ids.contains("com.google.Chrome"))
        XCTAssertTrue(ids.contains("org.chromium.Chromium"))
        XCTAssertTrue(ids.contains("company.thebrowser.Browser"))
        XCTAssertTrue(ids.contains("ai.perplexity.comet"))
        XCTAssertTrue(ids.contains("com.example.chromeagent"))
        XCTAssertTrue(ids.contains("dev.some.Chromium-Fork"))
        XCTAssertFalse(ids.contains("com.apple.Safari"))
    }

    // MARK: Relaunch

    @MainActor
    private func throttle(args: String, processes: FakeBrowserProcesses) -> BrowserThrottle {
        BrowserThrottle(argvReader: { _ in [args] }, processes: processes)
    }

    /// The happy path: one instance is asked to quit, the wait ends with
    /// none running, and `open` gets both flags plus the profile arguments.
    @MainActor
    func testRelaunchQuitsWaitsThenLaunchesWithTheFlagsAndTheProfile() async {
        let processes = FakeBrowserProcesses(pids: [42])
        let original = processes.processes.first
        let throttle = BrowserThrottle(argvReader: { [chrome] _ in
            [chrome, "--user-data-dir=/tmp/p", "--profile-directory=Work", "--no-first-run"]
        }, processes: processes)

        let outcome = await throttle.relaunchUnthrottled(.confirmedChrome)

        XCTAssertEqual(outcome, .relaunched)
        XCTAssertTrue(processes.quitRequests.first?.first === original)
        XCTAssertEqual(processes.terminated, [[42]])
        XCTAssertEqual(processes.launches.map(\.bundleId), ["com.google.Chrome"])
        XCTAssertEqual(processes.startWaits, ["com.google.Chrome"])
        XCTAssertEqual(
            processes.launches.first?.arguments,
            ChromiumFlags.required + ["--user-data-dir=/tmp/p", "--profile-directory=Work"]
        )
    }

    /// M12: with the real argv array, a profile path containing `'`, `\`
    /// and spaces is carried over verbatim without tokenizing it.
    @MainActor
    func testRelaunchPreservesRealArgvWithQuotesBackslashesAndSpaces() async {
        let processes = FakeBrowserProcesses(pids: [42])
        let profile = "--user-data-dir=/Users/O'Brien/My\\ Profile"
        let throttle = BrowserThrottle(argvReader: { [chrome] _ in
            [chrome, profile, "--profile-directory=Profile 2", "--no-first-run"]
        }, processes: processes)

        let outcome = await throttle.relaunchUnthrottled(.confirmedChrome)

        XCTAssertEqual(outcome, .relaunched)
        XCTAssertEqual(
            processes.launches.first?.arguments,
            ChromiumFlags.required + [profile, "--profile-directory=Profile 2"]
        )
    }

    @MainActor
    func testReplacementWithReusedPIDIsNotQuit() async {
        let processes = FakeBrowserProcesses(pids: [42])
        let browser = throttle(args: chrome, processes: processes)
        processes.exit(pid: 42)
        processes.start(pid: 42)
        let result = await browser.relaunchUnthrottled(.confirmedChrome)
        XCTAssertEqual(result, .instanceChanged)
        XCTAssertTrue(processes.quitRequests.isEmpty)
    }

    @MainActor
    func testTerminationWaitsForCommittedOpenAndRejectsNewQuit() async {
        let processes = FakeBrowserProcesses(pids: [42])
        processes.holdsNextQuit = true
        let browser = throttle(args: chrome, processes: processes)
        let relaunch = Task { await browser.relaunchUnthrottled(.confirmedChrome) }
        await fulfillment(of: [processes.insideQuitWait], timeout: 60)
        relaunch.cancel()
        let release = Task { @MainActor in
            let second = await browser.relaunchUnthrottled(.confirmedChrome)
            XCTAssertEqual(second, .cancelled)
            processes.releaseQuit()
        }
        await browser.finishForTermination()
        XCTAssertEqual(processes.launches.count, 1)
        await release.value
        _ = await relaunch.value
        XCTAssertEqual(processes.terminated, [[42]])
    }

    @MainActor
    func testCancellationDuringQuitWaitStillOpensBrowser() async {
        let processes = FakeBrowserProcesses(pids: [42])
        processes.holdsNextQuit = true
        let throttle = throttle(args: chrome, processes: processes)

        let relaunch = Task { await throttle.relaunchUnthrottled(.confirmedChrome) }
        await fulfillment(of: [processes.insideQuitWait], timeout: 60)
        relaunch.cancel()
        processes.releaseQuit()
        let outcome = await relaunch.value
        XCTAssertEqual(outcome, .cancelled)
        XCTAssertEqual(processes.terminated, [[42]])
        XCTAssertEqual(processes.launches.count, 1)
        XCTAssertEqual(processes.startWaits, [])
    }

    /// M13: the AppKit waiter's continuation is cancelled right away rather
    /// than waiting for the full (60 s) timeout, and releases its observer
    /// and timer.
    @MainActor
    func testTerminateAndWaitEndsPromptlyOnCancellation() async throws {
        guard let app = NSWorkspace.shared.runningApplications.first(where: { !$0.isTerminated }) else {
            throw XCTSkip("no running application to stand in for a terminating browser")
        }
        let center = NotificationCenter()
        let waiting = expectation(description: "the waiter asked the app to terminate")
        let terminateCalls = Locked(0)
        let waiter = ApplicationTerminationWaiter(applications: [app], center: center, terminate: { _ in
            terminateCalls.value += 1
            waiting.fulfill()
        })
        let wait = Task { @MainActor in await waiter.terminateAndWait(timeout: 60) }
        await fulfillment(of: [waiting], timeout: 5)
        XCTAssertTrue(waiter.isWaiting)

        let started = Date()
        wait.cancel()
        let finished = await wait.value
        let elapsed = Date().timeIntervalSince(started)

        XCTAssertFalse(finished)
        XCTAssertLessThan(elapsed, 5, "the waiter waited for the timeout instead of cancelling")
        XCTAssertFalse(waiter.isWaiting)
        XCTAssertEqual(terminateCalls.value, 1)
        // A notification arriving after cancellation is harmless.
        center.post(name: NSWorkspace.didTerminateApplicationNotification, object: nil,
                    userInfo: [NSWorkspace.applicationUserInfoKey: app])
    }

    /// The waiter still finishes on a termination notification and on a
    /// timeout, cleaning up in both cases.
    @MainActor
    func testTerminateAndWaitFinishesOnNotificationAndTimeout() async throws {
        guard let app = NSWorkspace.shared.runningApplications.first(where: { !$0.isTerminated }) else {
            throw XCTSkip("no running application to stand in for a terminating browser")
        }
        let center = NotificationCenter()
        let terminateCalled = expectation(description: "terminate called")
        let waiter = ApplicationTerminationWaiter(applications: [app], center: center, terminate: { _ in terminateCalled.fulfill() })
        let wait = Task { @MainActor in await waiter.terminateAndWait(timeout: 60) }
        await fulfillment(of: [terminateCalled], timeout: 5)
        center.post(name: NSWorkspace.didTerminateApplicationNotification, object: nil,
                    userInfo: [NSWorkspace.applicationUserInfoKey: app])
        let notified = await wait.value
        XCTAssertTrue(notified)
        XCTAssertFalse(waiter.isWaiting)

        let timedOut = ApplicationTerminationWaiter(applications: [app], center: center, terminate: { _ in })
        let timedOutResult = await timedOut.terminateAndWait(timeout: 0.05)
        XCTAssertFalse(timedOutResult)
        XCTAssertFalse(timedOut.isWaiting)
    }

    /// The finding: a browser still running when the wait ends must not be
    /// launched again, or a second copy opens beside the first.
    @MainActor
    func testAStillRunningBrowserIsNotLaunchedAgain() async {
        let processes = FakeBrowserProcesses(pids: [42])
        processes.quits = false
        let throttle = throttle(args: chrome, processes: processes)

        let outcome = await throttle.relaunchUnthrottled(.confirmedChrome)

        XCTAssertEqual(outcome, .stillRunning)
        XCTAssertEqual(processes.terminated, [[42]])
        XCTAssertEqual(processes.launches.count, 0)
    }

    /// The waiter's verdict is not enough on its own: the running list is
    /// read again after the wait, and an instance there blocks the launch.
    @MainActor
    func testAnInstanceSeenAfterTheWaitAlsoBlocksTheLaunch() async {
        let processes = FakeBrowserProcesses(pids: [42])
        processes.pidsAfterQuit = [77]
        let throttle = throttle(args: chrome, processes: processes)

        let outcome = await throttle.relaunchUnthrottled(.confirmedChrome)

        XCTAssertEqual(outcome, .stillRunning)
        XCTAssertEqual(processes.launches.count, 0)
    }

    /// Unreadable arguments stop the relaunch before anything is quit; a
    /// relaunch without them could open another profile. Empty argv
    /// counts as unreadable.
    @MainActor
    func testUnreadableArgumentsStopBeforeAnythingIsQuit() async {
        let failing = FakeBrowserProcesses(pids: [42])
        let throttle = BrowserThrottle(argvReader: { _ in throw BrowserProcessError(detail: "ps timed out") }, processes: failing)

        let outcome = await throttle.relaunchUnthrottled(.confirmedChrome)

        XCTAssertEqual(outcome, .argumentsUnreadable)
        XCTAssertEqual(failing.terminated.count, 0)
        XCTAssertEqual(failing.launches.count, 0)

        let empty = FakeBrowserProcesses(pids: [42])
        let outcomeOfEmpty = await BrowserThrottle(argvReader: { _ in [] }, processes: empty).relaunchUnthrottled(.confirmedChrome)

        XCTAssertEqual(outcomeOfEmpty, .argumentsUnreadable)
        XCTAssertEqual(empty.terminated.count, 0)
        XCTAssertEqual(empty.launches.count, 0)
    }

    @MainActor
    func testNothingHappensWhenTheBrowserIsNotRunning() async {
        let processes = FakeBrowserProcesses(pids: [])
        let throttle = throttle(args: chrome, processes: processes)

        let outcome = await throttle.relaunchUnthrottled(.confirmedChrome)

        XCTAssertEqual(outcome, .notRunning)
        XCTAssertEqual(processes.terminated.count, 0)
        XCTAssertEqual(processes.launches.count, 0)
    }

    /// `open` failing after the quit is the one outcome that leaves the
    /// browser down, and it says so.
    @MainActor
    func testAFailedOpenIsReportedAfterTheQuit() async {
        let processes = FakeBrowserProcesses(pids: [42])
        processes.launchFailure = "LSOpenURLsWithRole() failed with error -10810"
        let throttle = throttle(args: chrome, processes: processes)

        let outcome = await throttle.relaunchUnthrottled(.confirmedChrome)

        XCTAssertEqual(outcome, .launchFailed)
        XCTAssertEqual(processes.terminated, [[42]])
        XCTAssertEqual(processes.launches.count, 1)
        XCTAssertEqual(processes.startWaits, [])
    }

    /// `open` returning 0 only means LaunchServices accepted the request.
    /// A browser that is not in the running list afterwards is reported,
    /// not announced as relaunched.
    @MainActor
    func testABrowserThatDoesNotShowUpAfterOpenIsReported() async {
        let processes = FakeBrowserProcesses(pids: [42])
        processes.startWait = .neverAppears
        let throttle = throttle(args: chrome, processes: processes)

        let outcome = await throttle.relaunchUnthrottled(.confirmedChrome)

        XCTAssertEqual(outcome, .didNotStart)
        XCTAssertEqual(processes.terminated, [[42]])
        XCTAssertEqual(processes.launches.count, 1)
        XCTAssertEqual(processes.startWaits, ["com.google.Chrome"])
    }

    /// The finding: a session that ends during the start wait cancels the
    /// relaunch task. The wait must end at once rather than keep checking,
    /// and the outcome is not a failure to report. The test waits for the
    /// relaunch to be inside the wait, not for a time; the wait's own
    /// sleeps last until cancelled, so no deadline can end it instead.
    @MainActor
    func testACancelledStartWaitEndsAtOnceAndIsNotAFailure() async {
        let processes = FakeBrowserProcesses(pids: [42])
        processes.startWait = .pollsUntilCancelled
        let throttle = throttle(args: chrome, processes: processes)

        let relaunch = Task { await throttle.relaunchUnthrottled(.confirmedChrome) }
        await fulfillment(of: [processes.insideStartWait], timeout: 60)
        let checksAtCancel = processes.startChecks
        relaunch.cancel()
        let outcome = await relaunch.value

        XCTAssertEqual(outcome, .cancelled)
        XCTAssertLessThanOrEqual(processes.startChecks, checksAtCancel + 1, "the wait kept checking after the cancel")
        XCTAssertEqual(processes.launches.count, 1)
    }

    /// The loop itself: once its task is cancelled it checks at most once
    /// more and throws, where ignoring the sleep's error kept it checking
    /// as fast as it could. The sleep is the test's: it reports that the
    /// loop is asleep and then lasts until the task is cancelled.
    @MainActor
    func testThePollStopsCheckingWhenItsTaskIsCancelled() async {
        let checks = Locked(0)
        let asleep = expectation(description: "the poll is asleep")
        asleep.assertForOverFulfill = false
        let poll = Task { @MainActor in
            try await WorkspaceBrowserProcesses.poll(timeout: 60, every: .milliseconds(20), sleep: { _ in
                asleep.fulfill()
                try await Task.sleep(for: .seconds(3600))
            }) {
                checks.value += 1
                return false
            }
        }
        await fulfillment(of: [asleep], timeout: 60)
        let checksAtCancel = checks.value
        poll.cancel()
        let result = await poll.result

        XCTAssertThrowsError(try result.get()) { XCTAssertTrue($0 is CancellationError, "\($0)") }
        XCTAssertLessThanOrEqual(checks.value, checksAtCancel + 1)
    }

    /// Without a cancel the poll gives up after `timeout` worth of sleeps,
    /// and stops as soon as the condition holds; no clock is read.
    @MainActor
    func testThePollCountsItsSleeps() async throws {
        let slept = Locked<[Duration]>([])
        let gaveUp = try await WorkspaceBrowserProcesses.poll(timeout: 1, every: .milliseconds(250), sleep: { slept.value.append($0) }) { false }
        XCTAssertFalse(gaveUp)
        XCTAssertEqual(slept.value, Array(repeating: .milliseconds(250), count: 4))

        let checks = Locked(0)
        let found = try await WorkspaceBrowserProcesses.poll(timeout: 1, sleep: { _ in }) {
            checks.value += 1
            return checks.value == 3
        }
        XCTAssertTrue(found)
        XCTAssertEqual(checks.value, 3)
    }

    /// The main process exits while its arguments are read and another app
    /// gets its pid. The read may return that app's arguments, so nothing is
    /// quit, and the app now holding the pid is left alone.
    @MainActor
    func testAMainProcessThatExitsDuringTheReadStopsTheRelaunch() async {
        let processes = FakeBrowserProcesses(pids: [42])
        let throttle = BrowserThrottle(argvReader: { _ in
            await MainActor.run {
                processes.exit(pid: 42)
                processes.start(bundleId: "com.apple.finder", pid: 42)
            }
            return ["/System/Library/CoreServices/Finder.app/Contents/MacOS/Finder"]
        }, processes: processes)

        let outcome = await throttle.relaunchUnthrottled(.confirmedChrome)

        XCTAssertEqual(outcome, .argumentsUnreadable)
        XCTAssertEqual(processes.terminated, [])
        XCTAssertEqual(processes.launches.count, 0)
        XCTAssertEqual(processes.processes.filter { $0.bundleId == "com.apple.finder" }.map(\.running), [true])
    }

    /// A main process whose start time could not be read cannot be tied to
    /// the kernel arguments for its pid, so its arguments are not read at all
    /// and nothing is quit; the user is told, as for any unreadable read.
    @MainActor
    func testAMainProcessWithoutAStartTimeIsNotReadOrQuit() async {
        let processes = FakeBrowserProcesses(pids: [42])
        processes.processes[0].identity = nil
        let reads = Locked(0)
        let throttle = BrowserThrottle(argvReader: { [chrome] _ in
            reads.value += 1
            return [chrome]
        }, processes: processes)

        let outcome = await throttle.relaunchUnthrottled(.confirmedChrome)

        XCTAssertEqual(outcome, .argumentsUnreadable)
        XCTAssertEqual(reads.value, 0)
        XCTAssertEqual(processes.terminated, [])
        XCTAssertEqual(processes.launches.count, 0)
        XCTAssertEqual(
            outcome.explanation(browser: "Chrome"),
            "Could not read Chrome's profile arguments. The browser was left running."
        )
    }

    /// The app's check, run on the test process's own pid, which stays
    /// alive for the whole test: confirmed only when the application has
    /// not terminated and a start time was recorded that still matches.
    /// Another app could exit between two reads and fail the test for no
    /// fault of the check. Read-only; nothing is signalled, quit or
    /// launched.
    @MainActor
    func testTheWorkspaceCheckFailsClosedWithoutAStartTime() throws {
        let pid = ProcessInfo.processInfo.processIdentifier
        guard case let .present(state) = SignalProcessControl.kernelState(pid: pid) else {
            return XCTFail("the test process's own start time could not be read")
        }
        let identity = state.identity
        let other = ProcessIdentity(startedAt: identity.startedAt - 1, startedAtMicros: 0, bootSession: identity.bootSession)

        XCTAssertTrue(WorkspaceBrowserProcesses.isRunning(terminated: false, recorded: identity, pid: pid))
        XCTAssertFalse(WorkspaceBrowserProcesses.isRunning(terminated: false, recorded: nil, pid: pid), "no start time recorded")
        XCTAssertFalse(WorkspaceBrowserProcesses.isRunning(terminated: false, recorded: other, pid: pid), "another process's start time")
        XCTAssertFalse(WorkspaceBrowserProcesses.isRunning(terminated: true, recorded: identity, pid: pid), "the workspace says it terminated")
        XCTAssertFalse(
            WorkspaceBrowserProcesses().isRunning(BrowserInstance(pid: pid, process: NSObject(), identity: identity)),
            "not an application object"
        )
    }

    @MainActor
    func testFlattenedProfileCannotBeUsedForRelaunch() async {
        let processes = FakeBrowserProcesses(pids: [42])
        let browser = BrowserThrottle(
            readArgs: { _ in "Chrome --profile-directory=Profile 2 --disable-renderer-backgrounding --disable-backgrounding-occluded-windows" },
            processes: processes,
            runningApps: { [BrowserApp(bundleId: "com.google.Chrome", name: "Chrome", pid: 42)] }
        )
        let status = await browser.scan(config: Config())
        XCTAssertEqual(status.first?.unthrottled, true)
        let outcome = await browser.relaunchUnthrottled(.confirmedChrome)
        XCTAssertEqual(outcome, .argumentsUnreadable)
        XCTAssertTrue(processes.quitRequests.isEmpty)
        XCTAssertTrue(processes.launches.isEmpty)
    }

    @MainActor
    func testMultipleInstancesBeforeOrDuringReadAreLeftAlone() async {
        for late in [false, true] {
            let processes = FakeBrowserProcesses(pids: late ? [42] : [42, 43])
            let browser = BrowserThrottle(argvReader: { [chrome] _ in
                if late { await MainActor.run { _ = processes.start(bundleId: "com.google.Chrome", pid: 43) } }
                return [chrome]
            }, processes: processes)
            let outcome = await browser.relaunchUnthrottled(.confirmedChrome)
            XCTAssertEqual(outcome, .multipleInstances)
            XCTAssertTrue(processes.quitRequests.isEmpty)
            XCTAssertTrue(processes.launches.isEmpty)
        }
    }

    /// Every outcome short of a relaunch has a notification body naming the
    /// browser and saying what was and was not done.
    func testOutcomeMessagesNameTheBrowser() {
        XCTAssertTrue(RelaunchOutcome.multipleInstances.explanation(browser: "Chrome")?.contains("Chrome") == true)
        XCTAssertNil(RelaunchOutcome.relaunched.explanation(browser: "Chrome"))
        XCTAssertNil(RelaunchOutcome.cancelled.explanation(browser: "Chrome"))
        XCTAssertEqual(
            RelaunchOutcome.stillRunning.explanation(browser: "Chrome"),
            "Chrome did not quit within 10 s, so nothing was relaunched. It may still quit later. If it does, open it again yourself."
        )
        XCTAssertEqual(
            RelaunchOutcome.notRunning.explanation(browser: "Arc"),
            "Arc is not running. Nothing was quit or relaunched."
        )
        XCTAssertEqual(
            RelaunchOutcome.argumentsUnreadable.explanation(browser: "Arc"),
            "Could not read Arc's profile arguments. The browser was left running."
        )
        XCTAssertEqual(
            RelaunchOutcome.launchFailed.explanation(browser: "Chromium"),
            "Chromium quit but could not be relaunched. Open it yourself."
        )
        XCTAssertEqual(
            RelaunchOutcome.didNotStart.explanation(browser: "Chromium"),
            "Chromium quit and was asked to open again, but it was not running after 5 s. Open it yourself."
        )
    }

    @MainActor
    func testScanNeverReadsOrCachesInvalidOrAmbiguousPids() async {
        let apps = [42, 42, -1, 0, 1, 56].map { BrowserApp(bundleId: "com.google.Chrome", name: "Chrome", pid: Int32($0)) }
        let throttle = BrowserThrottle(argvReader: { pid in
            XCTAssertEqual(pid, 56)
            return ["Chrome"]
        }, runningApps: { apps })
        for _ in 0..<2 {
            let statuses = await throttle.scan(config: Config())
            XCTAssertEqual(statuses.map(\.pid), [56])
        }
    }

    @MainActor
    func testUnknownProcessIdentityCannotInheritStatusByPidAlone() async {
        let readable = Locked(true)
        let throttle = BrowserThrottle(argvReader: { _ in
            guard readable.value else { throw BrowserProcessError(detail: "read failed") }
            return ["Chrome"]
        }, runningApps: { [BrowserApp(bundleId: "com.google.Chrome", name: "Chrome", pid: 42)] })
        _ = await throttle.scan(config: Config())
        readable.value = false
        let result = await throttle.scan(config: Config())
        XCTAssertEqual(result.first?.unknown, true)
        XCTAssertTrue(throttle.throttledBrowsers.isEmpty)
    }

    /// L20: a transient `ps` failure must not make a running browser
    /// disappear from the list or lose the status already known about it.
    @MainActor
    func testScanKeepsTheLastKnownStatusWhenArgsCannotBeRead() async {
        let chromePath = chrome
        let identity = ProcessIdentity(startedAt: 100, startedAtMicros: 5, bootSession: "test")
        let apps = [BrowserApp(bundleId: "com.google.Chrome", name: "Chrome", pid: 42, identity: identity)]
        let readable = Locked(true)
        let throttle = BrowserThrottle(
            argvReader: { [chromePath] _ in
                guard readable.value else { throw BrowserProcessError(detail: "ps timed out") }
                return [chromePath, ChromiumFlags.occluded, ChromiumFlags.renderer]
            },
            runningApps: { apps }
        )

        let first = await throttle.scan(config: Config())
        let expected = BrowserStatus(bundleId: "com.google.Chrome", name: "Chrome", pid: 42, unthrottled: true, identity: identity)
        XCTAssertEqual(first, [expected])

        readable.value = false
        let second = await throttle.scan(config: Config())
        XCTAssertEqual(second, [expected])
        XCTAssertEqual(throttle.statuses, [expected])
        XCTAssertEqual(throttle.throttledBrowsers, [])
    }

    /// With no earlier status to carry over, an unreadable browser is kept
    /// as unknown rather than removed, and is not offered for relaunch.
    @MainActor
    func testAScanThatCannotReadArgsKeepsTheBrowserAsUnknown() async {
        let apps = [BrowserApp(bundleId: "com.google.Chrome", name: "Chrome", pid: 42)]
        let throttle = BrowserThrottle(
            argvReader: { _ in throw BrowserProcessError(detail: "ps timed out") },
            runningApps: { apps }
        )

        let got = await throttle.scan(config: Config())

        XCTAssertEqual(
            got,
            [BrowserStatus(bundleId: "com.google.Chrome", name: "Chrome", pid: 42, unthrottled: false, unknown: true)]
        )
        XCTAssertEqual(throttle.throttledBrowsers, [])
    }

    /// L20: overlapping scans finish in arbitrary order. Only the scan
    /// started last may publish `statuses`, and a stale scan must not hand
    /// its old result back to its caller either.
    @MainActor
    func testAnOlderScanCannotOverwriteANewerOne() async {
        let chromePath = chrome
        let apps = [BrowserApp(bundleId: "com.google.Chrome", name: "Chrome", pid: 42)]
        let enteredOldScan = expectation(description: "the older scan reached its argv read")
        let releaseOldScan = Locked<CheckedContinuation<Void, Never>?>(nil)
        let scanOrder = Locked(0)
        let throttle = BrowserThrottle(
            argvReader: { [chromePath] _ in
                let order = scanOrder.value
                scanOrder.value += 1
                if order == 0 {
                    enteredOldScan.fulfill()
                    await withCheckedContinuation { releaseOldScan.value = $0 }
                    return [chromePath]
                }
                return [chromePath, ChromiumFlags.occluded, ChromiumFlags.renderer]
            },
            runningApps: { apps }
        )

        let older = Task { await throttle.scan(config: Config()) }
        await fulfillment(of: [enteredOldScan], timeout: 5)
        let newer = await throttle.scan(config: Config())
        XCTAssertEqual(
            newer,
            [BrowserStatus(bundleId: "com.google.Chrome", name: "Chrome", pid: 42, unthrottled: true)]
        )

        releaseOldScan.value?.resume()
        let stale = await older.value
        XCTAssertEqual(stale, newer, "a stale scan returned its old result to its caller")
        XCTAssertEqual(throttle.statuses, newer, "the older scan overwrote the newer result")
    }
}

/// A running list of fake processes; records what the relaunch asked for.
/// Nothing real is quit or launched.
@MainActor
final class FakeBrowserProcesses: BrowserProcessControlling {
    /// One process. The object is its identity: a later process given the
    /// same pid is another object.
    final class Process {
        let bundleId: String
        let pid: Int32
        fileprivate(set) var running = true
        /// What the list reports as the kernel start time; nil plays an
        /// unreadable one.
        var identity: ProcessIdentity?

        init(bundleId: String, pid: Int32, startedAt: Int64) {
            self.bundleId = bundleId
            self.pid = pid
            identity = ProcessIdentity(startedAt: startedAt, startedAtMicros: 0, bootSession: "fake")
        }
    }

    /// Every process the fake has known, running or not.
    private(set) var processes: [Process]
    /// Whether a quit request makes the instances exit.
    var quits = true
    /// Pids of new instances that appear during the quit wait.
    var pidsAfterQuit: [Int32]?
    /// Makes `launch` throw with this detail.
    var launchFailure: String?
    /// Runs during the quit wait, before it ends.
    var duringQuit: (@MainActor () -> Void)?
    /// Holds the next quit wait until `releaseQuit()`, cancelled or not,
    /// the way the app's wait for a browser to quit goes on after a
    /// cancel. `insideQuitWait` is fulfilled once it holds.
    var holdsNextQuit = false
    let insideQuitWait: XCTestExpectation = {
        let e = XCTestExpectation(description: "the relaunch is inside the quit wait")
        e.assertForOverFulfill = false
        return e
    }()
    private var heldQuit: CheckedContinuation<Void, Never>?
    enum StartWait {
        /// An instance is running as soon as the wait begins.
        case appears
        /// The wait reports that none appeared.
        case neverAppears
        /// The app's own poll loop runs against a list that stays empty,
        /// with sleeps that last until the task is cancelled, so only a
        /// cancel ends the wait. `insideStartWait` is fulfilled at the
        /// first sleep.
        case pollsUntilCancelled
    }

    /// What the wait after `launch` sees.
    var startWait = StartWait.appears
    /// Pids of each quit request, in order.
    var terminated: [[Int32]] { quitRequests.map { $0.map(\.pid) } }
    private(set) var quitRequests: [[Process]] = []
    private(set) var launches: [(bundleId: String, arguments: [String])] = []
    private(set) var startWaits: [String] = []
    /// How often the `.pollsUntilCancelled` wait has checked the list.
    private(set) var startChecks = 0
    let insideStartWait: XCTestExpectation = {
        let e = XCTestExpectation(description: "the relaunch is inside the start wait")
        e.assertForOverFulfill = false
        return e
    }()

    init(pids: [Int32], bundleId: String = "com.google.Chrome") {
        processes = pids.enumerated().map { Process(bundleId: bundleId, pid: $1, startedAt: Int64($0)) }
    }

    @discardableResult
    func start(bundleId: String = "com.google.Chrome", pid: Int32) -> Process {
        let process = Process(bundleId: bundleId, pid: pid, startedAt: Int64(processes.count))
        processes.append(process)
        return process
    }

    func exit(pid: Int32) {
        for process in processes where process.pid == pid { process.running = false }
    }

    func runningInstances(bundleId: String) -> [BrowserInstance] {
        processes.filter { $0.bundleId == bundleId && $0.running }
            .map { BrowserInstance(pid: $0.pid, process: $0, identity: $0.identity) }
    }

    /// Fails closed like the app's: no start time, no confirmation.
    func isRunning(_ instance: BrowserInstance) -> Bool {
        guard let process = instance.process as? Process, instance.identity != nil else { return false }
        return process.running && process.identity == instance.identity
    }

    func terminateAndWait(_ instances: [BrowserInstance], timeout: TimeInterval) async -> Bool {
        let asked = instances.compactMap { $0.process as? Process }
        quitRequests.append(asked)
        let quit = quits
        if quit { asked.forEach { $0.running = false } }
        for pid in pidsAfterQuit ?? [] { start(pid: pid) }
        duringQuit?()
        if holdsNextQuit {
            holdsNextQuit = false
            await withTaskCancellationHandler {
                await withCheckedContinuation { heldQuit = $0; insideQuitWait.fulfill() }
            } onCancel: { [weak self] in
                Task { @MainActor [weak self] in self?.releaseQuit() }
            }
        }
        return quit
    }

    func releaseQuit() {
        guard let heldQuit else { return }
        heldQuit.resume()
        self.heldQuit = nil
    }

    func launch(bundleId: String, arguments: [String]) async throws {
        launches.append((bundleId, arguments))
        if let launchFailure { throw BrowserProcessError(detail: launchFailure) }
    }

    func waitUntilRunning(bundleId: String, timeout: TimeInterval) async throws -> Bool {
        startWaits.append(bundleId)
        switch startWait {
        case .appears: return true
        case .neverAppears: return false
        case .pollsUntilCancelled:
            return try await WorkspaceBrowserProcesses.poll(timeout: 3600, sleep: { [insideStartWait] _ in
                insideStartWait.fulfill()
                try await Task.sleep(for: .seconds(3600))
            }) {
                startChecks += 1
                return false
            }
        }
    }
}

extension ThrottledBrowser {
    static let confirmedChrome = ThrottledBrowser(bundleId: "com.google.Chrome", name: "Chrome", pid: 42,
        identity: ProcessIdentity(startedAt: 0, startedAtMicros: 0, bootSession: "fake"))
}
