import XCTest
@testable import Insomnia

/// Regressions for end-retry notification deduplication, lock-file refusals,
/// entry-level resume cleanup, and closed-lid sleep owed across a failed start.
@MainActor
final class SessionManagerCleanupTests: XCTestCase {
    var h: Harness!

    override func setUp() async throws {
        h = Harness()
    }

    override func tearDown() async throws {
        h.home.destroy()
    }

    /// Consecutive retries of a locked end post one notification; a fresh
    /// End/Quit and a successful restore start a new announcement cycle.
    func testLockedEndRetryAnnouncesOnceUntilAFreshEndOrRestore() async throws {
        let m = h.makeManager()
        await m.start(duration: 3600)
        let held = try XCTUnwrap(try RecoveryLock(url: h.home.paths.recoveryLock).tryAcquire())
        defer { held.release() }

        let first = await m.end(reason: .user)
        XCTAssertEqual(first, .locked)
        let retry = await m.end(reason: .user, isRetry: true)
        XCTAssertEqual(retry, .locked)
        XCTAssertEqual(h.notifier.posts.filter { $0.title == SessionManager.notEndedTitle }.count, 1)

        let fresh = await m.end(reason: .quit)
        XCTAssertEqual(fresh, .locked, "a fresh Quit resets the announcement")
        XCTAssertEqual(h.notifier.posts.filter { $0.title == SessionManager.notEndedTitle }.count, 2)

        held.release()
        let restoredNow = await m.end(reason: .user)
        XCTAssertEqual(restoredNow, .restored)
        XCTAssertNil(m.pendingEnd)

        // A later locked end announces again after the success.
        let heldAgain = try XCTUnwrap(try RecoveryLock(url: h.home.paths.recoveryLock).tryAcquire())
        defer { heldAgain.release() }
        let again = await m.end(reason: .user)
        XCTAssertEqual(again, .locked)
        XCTAssertEqual(h.notifier.posts.filter { $0.title == SessionManager.notEndedTitle }.count, 3)
    }

    /// Consecutive retries of an incomplete end that stays incomplete post
    /// one notification; a successful end clears the dedupe state.
    func testIncompleteEndRetryAnnouncesOncePerReason() async {
        let m = h.makeManager()
        await m.start(duration: 3600)
        h.guardFake.throwOn = ["disablesleep 0"]
        h.backstop.failArm = true

        let first = await m.end(reason: .user)
        XCTAssertEqual(first, .incomplete(agentArmed: false))
        let retry = await m.end(reason: .user, isRetry: true)
        XCTAssertEqual(retry, .incomplete(agentArmed: false))
        XCTAssertEqual(h.notifier.posts.filter { $0.title == SessionManager.incompleteTitle }.count, 1)

        h.guardFake.throwOn = []
        h.backstop.failArm = false
        let restoredNow = await m.end(reason: .user)
        XCTAssertEqual(restoredNow, .restored)

        await m.start(duration: 3600)
        XCTAssertTrue(m.isActive)
        h.guardFake.throwOn = ["disablesleep 0"]
        h.backstop.failArm = true
        let again = await m.end(reason: .user)
        XCTAssertEqual(again, .incomplete(agentArmed: false))
        XCTAssertEqual(h.notifier.posts.filter { $0.title == SessionManager.incompleteTitle }.count, 2)
    }

    /// A recovery lock file that cannot even be opened is not "busy": the
    /// end reports the specific failure and does not schedule an in-process
    /// retry that can only repeat it.
    func testUnusableLockFileFailsTheEndWithoutRetrying() async throws {
        let m = h.makeManager(retryDelay: 0.05)
        await m.start(duration: 3600)
        try FileManager.default.removeItem(at: h.home.paths.recoveryLock)
        try FileManager.default.createDirectory(at: h.home.paths.recoveryLock, withIntermediateDirectories: false)

        let before = h.notifier.posts.count
        let outcome = await m.end(reason: .user)
        XCTAssertEqual(outcome, .lockUnavailable)
        XCTAssertTrue(try XCTUnwrap(m.lastError).contains("could not open recovery lock"), m.lastError ?? "")
        XCTAssertFalse(h.guardFake.calls.contains("disablesleep 0"))
        XCTAssertEqual(h.notifier.posts.dropFirst(before).map(\.title), [SessionManager.notEndedTitle])
        XCTAssertTrue(try XCTUnwrap(h.notifier.posts.last?.body).contains("could not open recovery lock"))

        try await Task.sleep(for: .milliseconds(250))
        XCTAssertEqual(h.notifier.posts.dropFirst(before).count, 1, "no end-retry notification")
        XCTAssertNil(m.pendingEnd)
        try FileManager.default.removeItem(at: h.home.paths.recoveryLock)
        h.guardFake.sleepDisabled = false
        await m.checkSleepHeld()
        XCTAssertFalse(h.guardFake.sleepDisabled)
        XCTAssertEqual(h.guardFake.calls.filter { $0 == "disablesleep 1" }.count, 1)
        XCTAssertEqual(m.commandStatus, "recovery pending")
        let retry = await m.end(reason: .user)
        XCTAssertEqual(retry, .restored)
    }

    /// A failed start must not clear the sleep owed by an earlier closed-lid
    /// end; only a start that actually succeeds drops it.
    func testFailedStartKeepsTheClosedLidSleepOwed() async {
        let h = Harness()
        defer { h.home.destroy() }
        h.clamshell.closed = true
        let m = h.makeManager()
        await m.start(duration: 3600)
        XCTAssertTrue(m.isActive)

        h.guardFake.throwOn = ["disablesleep 0"]
        _ = await m.end(reason: .timer)
        XCTAssertFalse(m.isActive)
        XCTAssertTrue(m.closedLidSleepOwed)

        h.guardFake.throwOn = []
        h.backstop.failArm = true
        await m.start(duration: 3600)
        XCTAssertFalse(m.isActive)
        XCTAssertTrue(m.closedLidSleepOwed, "a failed start dropped the sleep owed by the timer end")

        h.backstop.failArm = false
        await m.start(duration: 3600)
        XCTAssertTrue(m.isActive)
        XCTAssertFalse(m.closedLidSleepOwed, "a successful start clears the owed sleep")
    }

    /// Lid open is not a display wake: `displaysAsleep` stays true until
    /// DisplaySleepObserver reports one, while the countdown still starts.
    func testLidOpenKeepsDisplaysAsleepUntilTheWakeNotification() async {
        let h = Harness()
        defer { h.home.destroy() }
        let m = h.makeManager()
        await m.start(duration: 3600)
        m.pauseCountdown()
        m.displaysAsleepChanged(true)
        XCTAssertTrue(m.displaysAsleep)

        m.resumeCountdown()
        XCTAssertTrue(m.displaysAsleep, "the lid opening did not wake the displays")
        XCTAssertTrue(m.countdownTimerArmed, "the lid open still starts the countdown")

        m.displaysAsleepChanged(false)
        XCTAssertFalse(m.displaysAsleep)
        XCTAssertTrue(m.countdownTimerArmed)
    }

    /// Resume cleanup keeps at most one journaled entry per reported failed
    /// outcome, using the entry's identity, so duplicate entries for one pid
    /// do not all survive.
    func testResumeKeepsOnlyReportedEntriesForDuplicatePids() async throws {
        let h = Harness()
        defer { h.home.destroy() }
        let control = SelectiveResumeControl()
        let m = makeManager(h: h, processControl: control)
        let ident = ProcessIdentity(startedAt: 1000, startedAtMicros: 100, bootSession: "boot")
        let stale = FrozenProcess(pid: 77, identity: nil)
        let current = FrozenProcess(pid: 77, identity: ident)
        var st = RuntimeState()
        st.sleepDisabledByUs = true
        st.frozenProcesses = [stale, current]
        try h.store.saveState(st)

        await m.reconcile()

        XCTAssertEqual(control.resumed.count, 1)
        XCTAssertEqual(control.resumed.first?.map(\.pid), [77, 77])
        let saved = try XCTUnwrap(try h.store.loadState())
        XCTAssertEqual(saved.frozenProcesses, [stale], "only one entry per reported failure stays")
    }

    func testMixedDuplicatePidResultsRetainIdentityOrderAndMultiplicity() {
        let unknown = FrozenProcess(pid: 77, identity: nil)
        let gone = FrozenProcess(pid: 77, startedAt: 50)
        let first = FrozenProcess(pid: 77, startedAt: 100)
        let second = FrozenProcess(pid: 77, startedAt: 200)
        let report = ResumeReport(failedEntries: [second], unverifiableEntries: [unknown],
                                  unobservedEntries: [first], gone: [77, 77])
        XCTAssertEqual(report.retainedEntries(from: [first, gone, second, unknown, unknown]),
                       [first, second, unknown])
    }

    func testDuplicatePidSecondFailureKeepsTheCurrentIdentity() async throws {
        let control = SelectiveResumeControl(failureIndex: 1)
        let m = makeManager(h: h, processControl: control)
        let current = FrozenProcess(pid: 77, startedAt: 1000)
        var st = RuntimeState.clean
        st.frozenProcesses = [FrozenProcess(pid: 77, startedAt: 99), current]
        try h.store.saveState(st)
        await m.reconcile()
        XCTAssertEqual(try h.store.loadState()?.frozenProcesses, [current])
    }

    private func makeManager(h: Harness, processControl: any ProcessSignaling) -> SessionManager {
        let c = h.clock
        let lid = h.clamshell
        let table = h.processes
        return SessionManager(
            paths: h.home.paths,
            sleepGuard: h.guardFake,
            processControl: processControl,
            backstop: h.backstop,
            audio: h.audio,
            display: h.display,
            keyboard: h.keyboard,
            appNap: h.appNap,
            displayAssertions: NoopDisplayAssertions(),
            notifier: h.notifier,
            clamshell: { lid.closed },
            closedLidSleep: h.lidSleep,
            closedLidWatcher: h.lidWatcher,
            workdayLidWatcher: h.workdayLidWatcher,
            externalDisplay: { lid.externalDisplay },
            clock: { c.now },
            workdayTimeZone: { .autoupdatingCurrent },
            processLookup: { table.lookup($0) },
            recoveryLockTimeout: 0.3,
            recoveryRetryDelay: 60,
            displayNotifications: h.displayCenter
        )
    }

    private final class SelectiveResumeControl: ProcessSignaling, @unchecked Sendable {
        private let lock = NSLock()
        private var _resumed: [[FrozenProcess]] = []
        var resumed: [[FrozenProcess]] { lock.withLock { _resumed } }
        let failureIndex: Int
        init(failureIndex: Int = 0) { self.failureIndex = failureIndex }

        func suspend(_ processes: [FrozenProcess], expectedParents: [Int32: Int32]) -> SuspendReport {
            SuspendReport(suspended: processes.map(\.pid), skipped: [])
        }

        func resume(_ processes: [FrozenProcess]) -> ResumeReport {
            lock.withLock { _resumed.append(processes) }
            var report = ResumeReport()
            for (index, p) in processes.enumerated() {
                if index == failureIndex {
                    report.failedEntries.append(p)
                } else {
                    report.resumed.append(p.pid)
                }
            }
            return report
        }

        func cancelStops(_ processes: [FrozenProcess]) -> ResumeReport { ResumeReport() }
    }
}
