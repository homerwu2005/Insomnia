import XCTest
@testable import Insomnia

/// Failure-path guarantees for recovery: what stays journaled, what is
/// reported, and what is never touched.
@MainActor
final class RecoverySafetyTests: XCTestCase {
    var h: Harness!

    override func setUp() async throws { h = Harness() }
    override func tearDown() async throws { h.home.destroy() }

    private func seedExpiredSession() throws {
        let now = h.clock.now
        try h.store.saveSession(Session(startedAt: now.addingTimeInterval(-7200), endsAt: now.addingTimeInterval(-60)))
    }

    func testAgentHandoffCannotHideFailedRestoreBehindNewSession() async throws {
        let m = h.makeManager()
        await m.start(duration: 3600)
        let entry = FrozenProcess(pid: 111, startedAt: 5)
        var st = try XCTUnwrap(try h.store.loadState())
        st.frozenProcesses = [entry]
        try h.store.saveState(st)
        h.procs.stoppedNow = [111]
        h.procs.failResume = [111]
        let result = await m.end(reason: .user)
        XCTAssertEqual(result, .incomplete(agentArmed: true))
        await m.start(duration: 3600)
        XCTAssertNil(m.session)
        XCTAssertNil(try h.store.loadSession())
        XCTAssertEqual(try h.store.loadState()?.frozenProcesses, [entry])
        XCTAssertFalse(h.guardFake.sleepDisabled)
        h.procs.failResume = []
        await m.start(duration: 3600)
        XCTAssertTrue(m.isActive)
        XCTAssertEqual(h.procs.signaled, [111])
        XCTAssertEqual(try h.store.loadState()?.frozenProcesses, [])
    }

    // MARK: Frozen process recovery

    func testFailedResumptionStaysJournaledAndIsReported() async throws {
        try seedExpiredSession()
        var st = RuntimeState()
        st.sleepDisabledByUs = true
        st.frozenProcesses = [FrozenProcess(pid: 111, startedAt: 5), FrozenProcess(pid: 222, startedAt: 6)]
        try h.store.saveState(st)
        h.procs.stoppedNow = [111, 222]
        h.procs.failResume = [222]

        let m = h.makeManager()
        await m.reconcile()

        XCTAssertEqual(h.procs.resumed, [[111, 222]])
        XCTAssertEqual(h.procs.signaled, [111])
        let after = try XCTUnwrap(try h.store.loadState())
        XCTAssertEqual(after.frozenProcesses, [FrozenProcess(pid: 222, startedAt: 6)])
        XCTAssertFalse(after.sleepDisabledByUs, "a stuck pid must not hold sleep disabled")
        XCTAssertTrue(after.isDirty)
        XCTAssertEqual(m.state, after)
        let err = try XCTUnwrap(m.lastError)
        XCTAssertTrue(err.contains("222"), err)
    }

    /// A journal from an older build lists bare pids. One that is still
    /// stopped cannot be proven ours: it is not signaled, stays journaled,
    /// and the user is told exactly what to do. One that is running or gone
    /// needs nothing and is cleared.
    func testLegacyEntryStillStoppedStaysJournaledWithGuidance() async throws {
        try seedExpiredSession()
        try Data(#"{"sleepDisabledByUs": true, "frozenPids": [111, 222]}"#.utf8).write(to: h.home.paths.stateFile)
        h.procs.stoppedNow = [111]

        let m = h.makeManager()
        await m.reconcile()

        let after = try XCTUnwrap(try h.store.loadState())
        XCTAssertEqual(after.frozenProcesses, [FrozenProcess(pid: 111, startedAt: nil)])
        XCTAssertFalse(after.sleepDisabledByUs, "sleep restore must not be held back by an unverifiable pid")
        XCTAssertTrue(after.isDirty)
        let err = try XCTUnwrap(m.lastError)
        XCTAssertTrue(err.contains("111"), err)
        XCTAssertTrue(err.contains("kill -CONT"), err)
    }

    // MARK: Lifecycle under suspended operations (release the hold, then await)

    /// Reconcile's final pmset check is answered late, after a new session
    /// started. It must not clear that session's sleep guard. The stale bit
    /// had no journal claim, so it is reported as someone else's before the
    /// start; the start then clears the warning line.
    func testLateReconcileMustNotClearNewSessionSleepGuard() async throws {
        let gate = AsyncGate()
        h.guardFake.readGate = gate
        h.guardFake.sleepDisabled = true // stale flag from a crashed run
        let m = h.makeManager()

        let reconcile = Task { await m.reconcile() }
        await gate.waitUntilStarted()
        let start = await runUntilSuspended { await m.start(duration: 3600) }
        await gate.open()
        await reconcile.value
        await start.value

        XCTAssertTrue(m.isActive)
        XCTAssertTrue(h.guardFake.sleepDisabled, "the new session's sleep guard was cleared by the late reconcile")
        XCTAssertEqual(h.guardFake.calls, ["pmset -g", "disablesleep 1"])
        XCTAssertEqual(try h.store.loadState()?.sleepDisabledByUs, true)
        XCTAssertEqual(h.notifier.posts.map(\.title), [SessionManager.foreignSleepTitle])
        XCTAssertNil(m.foreignSleepWarning)
        XCTAssertNil(m.lastError)
    }

    /// `lowpowermode 1` completes after the session ended. The mode must not
    /// stay on outside the journal.
    func testLowPowerCompletionAfterEndMustNotEscapeJournal() async throws {
        let gate = AsyncGate()
        h.guardFake.lowPowerGate = gate
        let m = h.makeManager()
        await m.start(duration: 3600)

        let lowPower = Task { await m.setLowPower(true) }
        await gate.waitUntilStarted()
        let end = await runUntilSuspended { await m.end(reason: .user) }
        await gate.open()
        let changed = await lowPower.value
        _ = await end.value

        XCTAssertFalse(changed, "a Low Power change that lands after an end request must not be announced as ours")
        XCTAssertFalse(h.guardFake.lowPowerOn, "Low Power Mode left on with a clean journal")
        XCTAssertEqual(h.guardFake.calls, ["disablesleep 1", "pmset -g custom", "lowpowermode 1", "disablesleep 0", "lowpowermode 0"])
        XCTAssertEqual(try h.store.loadState(), RuntimeState.clean)
        XCTAssertNil(m.session)
    }

    /// End requested while start's `disablesleep 1` is in flight. After both
    /// finish, sleep must be back to normal and nothing journaled.
    func testEndDuringStartMustNotDisableSleepAfterCleanup() async throws {
        let gate = AsyncGate()
        h.guardFake.sleepGate = gate
        let m = h.makeManager()

        let start = Task { await m.start(duration: 3600) }
        await gate.waitUntilStarted()
        let end = await runUntilSuspended { await m.end(reason: .user) }
        await gate.open()
        await start.value
        _ = await end.value

        XCTAssertNil(m.session)
        XCTAssertFalse(h.guardFake.sleepDisabled, "sleep left disabled after the end completed")
        XCTAssertEqual(h.guardFake.calls, ["disablesleep 1", "disablesleep 0"])
        XCTAssertNil(try h.store.loadSession())
        XCTAssertEqual(try h.store.loadState(), RuntimeState.clean)
    }

    /// The deadline passes while reconcile's `disablesleep 1` for the
    /// session on disk is still running. The end waits for it, so its
    /// `disablesleep 0` lands last and nothing stays journaled.
    func testEndDuringReconcileMustNotLeaveSleepDisabled() async throws {
        let now = h.clock.now
        try h.store.saveSession(Session(startedAt: now.addingTimeInterval(-600), endsAt: now.addingTimeInterval(60)))
        let gate = AsyncGate()
        h.guardFake.sleepGate = gate
        let m = h.makeManager()

        let reconcile = Task { await m.reconcile() }
        await gate.waitUntilStarted()
        let held = try XCTUnwrap(m.session)
        h.clock.advance(120)
        let ticket = m.endTicket
        let end = await runUntilSuspended { await m.end(reason: .timer) }
        XCTAssertEqual(m.endTicket, ticket + 1, "the end was not requested while reconcile held pmset")
        // performEnd clears the session and deletes session.json before its
        // first await, so an end that ran here instead of queuing shows now.
        XCTAssertEqual(m.session, held, "the end ran inside the reconcile")
        XCTAssertEqual(try h.store.loadSession(), held, "the end ran inside the reconcile")
        XCTAssertEqual(h.guardFake.calls, ["disablesleep 1"])
        await gate.open()
        await reconcile.value
        let outcome = await end.value

        XCTAssertEqual(outcome, .restored)
        XCTAssertNil(m.session)
        XCTAssertNil(m.scheduledDeadline)
        XCTAssertFalse(h.guardFake.sleepDisabled, "sleep left disabled after the end completed")
        XCTAssertEqual(h.guardFake.calls, ["disablesleep 1", "disablesleep 0"])
        XCTAssertNil(try h.store.loadSession())
        XCTAssertEqual(try h.store.loadState(), RuntimeState.clean)
    }

    /// `isActive` goes false as soon as an end starts, while its
    /// `disablesleep 0` is still running (pmset takes about 0.1 s). A test
    /// that waits for `isActive` and then reads the fake or the journal reads
    /// this window. The end still finishes first, and a start requested
    /// inside the window runs after it: the only `disablesleep 1` that
    /// follows belongs to a new session with its own session.json, journal
    /// entry and deadline.
    func testStartRequestedWhileAnEndRestoresRunsAfterIt() async throws {
        let m = h.makeManager()
        await m.start(duration: 3600)
        let first = try XCTUnwrap(m.session)
        let gate = AsyncGate()
        h.guardFake.restoreGate = gate

        let end = Task { await m.end(reason: .timer) }
        await gate.waitUntilStarted()
        XCTAssertFalse(m.isActive, "the session leaves memory when the end starts")
        XCTAssertNil(try h.store.loadSession(), "session.json goes before the restore")
        XCTAssertTrue(h.guardFake.sleepDisabled, "sleep is still disabled while pmset runs")
        XCTAssertEqual(try h.store.loadState()?.sleepDisabledByUs, true, "the entry stays until pmset confirms")

        h.clock.advance(60)
        let start = await runUntilSuspended { await m.start(duration: 600) }
        // No new start can commit or change power during the restore.
        XCTAssertNil(try h.store.loadSession(), "the start ran inside the end")
        XCTAssertNil(m.session, "the start ran inside the end")
        XCTAssertEqual(h.guardFake.calls, ["disablesleep 1", "disablesleep 0"], "the start ran inside the end")
        await gate.open()
        let outcome = await end.value
        await start.value

        XCTAssertEqual(outcome, .restored)
        XCTAssertEqual(h.guardFake.calls, ["disablesleep 1", "disablesleep 0", "disablesleep 1"])
        let second = try XCTUnwrap(m.session)
        XCTAssertNotEqual(second, first)
        XCTAssertEqual(second.startedAt, h.clock.now)
        XCTAssertEqual(second.endsAt, h.clock.now.addingTimeInterval(600))
        XCTAssertEqual(m.scheduledDeadline, second.endsAt)
        XCTAssertEqual(try h.store.loadSession(), second)
        XCTAssertEqual(try h.store.loadState()?.sleepDisabledByUs, true)
    }

    /// A valid session on disk whose agent cannot be armed is ended, never
    /// held: sleep is not disabled without something guaranteed to release it.
    func testReconcileMustNotHoldSleepWithoutBackstop() async throws {
        let now = h.clock.now
        let s = Session(startedAt: now.addingTimeInterval(-600), endsAt: now.addingTimeInterval(3600))
        try h.store.saveSession(s)
        var st = RuntimeState()
        st.sleepDisabledByUs = true
        try h.store.saveState(st)
        h.guardFake.sleepDisabled = true
        h.backstop.failArm = true

        let m = h.makeManager()
        await m.reconcile()

        XCTAssertFalse(h.guardFake.calls.contains("disablesleep 1"), "sleep held with no agent to release it")
        XCTAssertNil(m.session)
        XCTAssertNil(try h.store.loadSession())
        XCTAssertFalse(h.guardFake.sleepDisabled)
        XCTAssertEqual(try h.store.loadState(), RuntimeState.clean)
        let err = try XCTUnwrap(m.lastError)
        XCTAssertTrue(err.contains("backstop") || err.contains("recovery agent"), err)
    }

    /// When `disablesleep 0` fails at end, the user must be told recovery is
    /// incomplete, not that sleep is back to normal.
    func testFailedRestoreMustNotPromiseNormalSleep() async throws {
        let m = h.makeManager()
        await m.start(duration: 3600)
        h.guardFake.throwOn = ["disablesleep 0"]
        let outcome = await m.end(reason: .user)

        XCTAssertEqual(outcome, .incomplete(agentArmed: true))
        XCTAssertTrue(h.guardFake.sleepDisabled)
        XCTAssertEqual(try h.store.loadState()?.sleepDisabledByUs, true)
        XCTAssertFalse(h.notifier.posts.contains { $0.body.contains("back to normal") }, "\(h.notifier.posts)")
        let last = try XCTUnwrap(h.notifier.posts.last)
        XCTAssertEqual(last.title, SessionManager.incompleteTitle)
        XCTAssertTrue(last.body.contains("could not restore sleep"), last.body)
        XCTAssertNotNil(m.lastError)
    }

    // MARK: Ambiguous power-command failures keep ownership

    /// `disablesleep 1` applied the setting and then failed (a timeout). The
    /// journal already says sleep is ours, so the start is undone from it,
    /// not rolled back from memory.
    func testStartWhoseSleepCommandFailsAfterTakingEffectIsUndoneFromTheJournal() async throws {
        h.guardFake.throwAfterEffect = ["disablesleep 1"]
        let m = h.makeManager()
        await m.start(duration: 3600)

        XCTAssertNil(m.session)
        XCTAssertFalse(h.guardFake.sleepDisabled, "sleep left disabled after a failed start")
        XCTAssertEqual(h.guardFake.calls, ["disablesleep 1", "disablesleep 0"])
        XCTAssertNil(try h.store.loadSession())
        XCTAssertEqual(try h.store.loadState(), RuntimeState.clean)
        XCTAssertTrue(try XCTUnwrap(m.lastError).contains("disable sleep"), m.lastError ?? "")
        XCTAssertEqual(h.notifier.posts.last?.title, "Session not started")
    }

    /// Same failure, and the undo fails too: the entry stays journaled and
    /// the agent is re-confirmed, so something will retry it.
    func testStartWhoseSleepCommandFailsAmbiguouslyKeepsOwnershipUntilUndoIsConfirmed() async throws {
        h.guardFake.throwAfterEffect = ["disablesleep 1"]
        h.guardFake.throwOn = ["disablesleep 0"]
        let m = h.makeManager()
        await m.start(duration: 3600)

        XCTAssertNil(m.session)
        XCTAssertNil(try h.store.loadSession())
        XCTAssertTrue(h.guardFake.sleepDisabled)
        XCTAssertEqual(try h.store.loadState()?.sleepDisabledByUs, true, "journal dropped the entry while sleep is still disabled")
        XCTAssertEqual(h.backstop.arms, 2, "agent not re-confirmed for the dirty journal")
        XCTAssertEqual(h.notifier.posts.last?.title, SessionManager.incompleteTitle)
        XCTAssertFalse(h.notifier.posts.contains { $0.body.contains("back to normal") }, "\(h.notifier.posts)")
    }

    // MARK: Fresh journal under the lock

    /// A previous restore failed and left sleep journaled as Insomnia's. A
    /// new start that cannot arm the agent must preserve this evidence.
    func testFailedStartMustNotEraseOwnershipLeftByAnEarlierFailedRestore() async throws {
        var old = RuntimeState()
        old.sleepDisabledByUs = true
        old.frozenProcesses = [FrozenProcess(pid: 111, startedAt: 5)]
        try h.store.saveState(old)
        h.guardFake.sleepDisabled = true
        h.backstop.failArm = true
        let m = h.makeManager()

        await m.start(duration: 3600)

        XCTAssertNil(m.session)
        XCTAssertNil(try h.store.loadSession())
        XCTAssertEqual(try h.store.loadState(), old, "rollback erased ownership this start did not create")
        XCTAssertEqual(m.state, old)
        XCTAssertEqual(h.guardFake.calls, [], "pmset ran without an agent")
        XCTAssertTrue(h.guardFake.sleepDisabled)
        XCTAssertNotNil(m.lastError)
    }

    /// Same old ownership; the start is abandoned because an end was
    /// requested while launchd was slow. The end that runs next must still
    /// find the old entry and restore it.
    func testStartAbandonedForAnEndKeepsOldOwnershipForThatEnd() async throws {
        var old = RuntimeState()
        old.sleepDisabledByUs = true
        try h.store.saveState(old)
        h.guardFake.sleepDisabled = true
        let gate = AsyncGate()
        h.backstop.armGate = gate
        let m = h.makeManager()

        let start = Task { await m.start(duration: 3600) }
        await gate.waitUntilStarted()
        let end = await runUntilSuspended { await m.end(reason: .user) }
        await gate.open()
        await start.value
        _ = await end.value

        XCTAssertNil(m.session)
        XCTAssertFalse(h.guardFake.sleepDisabled, "old ownership erased by the abandoned start, so the end never restored it")
        XCTAssertEqual(h.guardFake.calls, ["disablesleep 0"])
        XCTAssertEqual(try h.store.loadState(), RuntimeState.clean)
    }

    /// backstop.sh (or an older run) writes the journal between two of the
    /// app's transactions. The next transaction must build on what is on
    /// disk, not on the copy cached at initialization.
    func testJournalWrittenByAnotherProcessIsHonouredByTheNextTransaction() async throws {
        let m = h.makeManager()
        var external = RuntimeState()
        external.lowPowerSetByUs = true
        external.savedOutputVolume = 0.4
        external.savedMuted = false
        try h.store.saveState(external)
        h.guardFake.lowPowerOn = true

        await m.start(duration: 3600)
        let after = try XCTUnwrap(try h.store.loadState())
        XCTAssertTrue(after.sleepDisabledByUs)
        XCTAssertFalse(after.lowPowerSetByUs)
        XCTAssertNil(after.savedOutputVolume)
        XCTAssertEqual(h.audio.applied.first?.volume, 0.4, "restore the disk journal before publishing")
        XCTAssertEqual(h.guardFake.calls.filter { $0.hasPrefix("lowpowermode ") || $0 == "disablesleep 1" },
                       ["lowpowermode 0", "disablesleep 1"])
        XCTAssertEqual(m.state, after)

        await m.end(reason: .user)
        XCTAssertTrue(h.guardFake.calls.contains("lowpowermode 0"), "\(h.guardFake.calls)")
        XCTAssertFalse(h.guardFake.lowPowerOn)
        XCTAssertEqual(h.audio.applied.first?.volume, 0.4)
        XCTAssertEqual(try h.store.loadState(), RuntimeState.clean)
    }

    // MARK: session.json that will not go away

    /// The retained file is marked before restoring sleep. Quit and new
    /// starts still wait for a retry to finish cleaning it up.
    func testSessionFileThatCannotBeRemovedKeepsTheEndPendingAndRefusesQuit() async throws {
        let m = h.makeManager()
        await m.start(duration: 3600)
        let file = h.home.paths.sessionFile.path
        try FileManager.default.setAttributes([.immutable: true], ofItemAtPath: file)
        defer { try? FileManager.default.setAttributes([.immutable: false], ofItemAtPath: file) }

        let outcome = await m.end(reason: .quit)

        XCTAssertEqual(outcome, .sessionRetained)
        XCTAssertNotNil(try h.store.loadSession(), "fixture did not keep session.json")
        XCTAssertTrue(h.store.sessionRetired)
        XCTAssertThrowsError(try h.store.loadSession(validatingAt: h.clock.now))
        XCTAssertFalse(h.guardFake.sleepDisabled, "the machine must still be restored")
        XCTAssertEqual(try h.store.loadState(), RuntimeState.clean)
        XCTAssertEqual(m.pendingEnd, .quit)
        XCTAssertFalse(m.quitRequested)
        let last = try XCTUnwrap(h.notifier.posts.last)
        XCTAssertEqual(last.title, SessionManager.incompleteTitle)
        XCTAssertTrue(last.body.contains("session.json"), last.body)
        XCTAssertFalse(h.notifier.posts.contains { $0.body.contains("back to normal") }, "\(h.notifier.posts)")

        await m.start(duration: 60)
        XCTAssertNil(m.session, "a new session started over a pending end")

        try FileManager.default.setAttributes([.immutable: false], ofItemAtPath: file)
        let second = await m.end(reason: .user)
        XCTAssertEqual(second, .restored)
        XCTAssertNil(try h.store.loadSession())
        XCTAssertNil(m.pendingEnd)

        // A fresh launch finds nothing to hold.
        let again = h.makeManager()
        await again.reconcile()
        XCTAssertNil(again.session)
        XCTAssertFalse(h.guardFake.calls.dropFirst(2).contains("disablesleep 1"), "\(h.guardFake.calls)")
    }

    // MARK: Cross-process lock: fail closed

    /// The backstop holds the recovery lock. An end must change nothing:
    /// no pmset, no journal write, session intact, failure reported.
    func testEndUnderLockContentionChangesNothingAndReports() async throws {
        let m = h.makeManager()
        await m.start(duration: 3600)
        let session = try XCTUnwrap(m.session)
        let stateBefore = try XCTUnwrap(try h.store.loadState())
        let held = try XCTUnwrap(try RecoveryLock(url: h.home.paths.recoveryLock).tryAcquire())

        let outcome = await m.end(reason: .user)

        XCTAssertEqual(outcome, .locked)
        XCTAssertEqual(h.guardFake.calls, ["disablesleep 1"], "pmset ran without the lock")
        XCTAssertTrue(h.guardFake.sleepDisabled)
        XCTAssertEqual(try h.store.loadSession(), session, "session.json touched without the lock")
        XCTAssertEqual(try h.store.loadState(), stateBefore, "journal written without the lock")
        XCTAssertEqual(m.session, session, "session dropped from memory while still live on disk")
        XCTAssertEqual(h.notifier.posts.last?.title, SessionManager.notEndedTitle)
        XCTAssertTrue(try XCTUnwrap(m.lastError).contains("lock"), m.lastError ?? "")
        XCTAssertEqual(m.pendingEnd, .user)

        // Lock freed: the next end completes normally.
        held.release()
        let second = await m.end(reason: .user)
        XCTAssertEqual(second, .restored)
        XCTAssertEqual(try h.store.loadState(), RuntimeState.clean)
        XCTAssertNil(m.pendingEnd)
    }

    func testStartUnderLockContentionMakesNoJournalOrPowerChange() async throws {
        let held = try XCTUnwrap(try RecoveryLock(url: h.home.paths.recoveryLock).tryAcquire())
        defer { held.release() }
        let m = h.makeManager()
        await m.start(duration: 3600)

        XCTAssertNil(m.session)
        XCTAssertNil(try h.store.loadSession())
        XCTAssertEqual(h.guardFake.calls, [])
        XCTAssertEqual(h.backstop.arms, 0)
        XCTAssertEqual((try h.store.loadState()) ?? .clean, RuntimeState.clean)
        XCTAssertNotNil(m.lastError)
    }

    /// A locked end is retried in process once the lock frees, so a quit
    /// that was refused does not leave a live session with nobody ending it.
    func testLockedEndRetryDetachesFromReplacementWithoutRestoringItsJournal() async throws {
        let m = h.makeManager(lockTimeout: 0.03, retryDelay: 0.15)
        await m.start(duration: 3600)
        let lock = try XCTUnwrap(RecoveryLock(url: h.home.paths.recoveryLock).tryAcquire())
        let result = await m.end(reason: .user)
        XCTAssertEqual(result, .locked)
        let first = try XCTUnwrap(h.store.loadSession())
        let next = Session(startedAt: first.startedAt, endsAt: first.endsAt, id: UUID())
        try h.store.saveSession(next)
        let journal = try Data(contentsOf: h.home.paths.stateFile)
        lock.release()
        for _ in 0..<300 where m.pendingEnd != nil { try await Task.sleep(for: .milliseconds(10)) }
        XCTAssertNil(m.pendingEnd)
        XCTAssertNil(m.session)
        XCTAssertEqual(try h.store.loadSession(), next)
        XCTAssertEqual(try Data(contentsOf: h.home.paths.stateFile), journal)
        XCTAssertEqual(h.guardFake.calls, ["disablesleep 1"])
    }

    func testLockedEndIsRetriedInProcessOnceTheLockFrees() async throws {
        let m = h.makeManager(retryDelay: 0.3)
        await m.start(duration: 3600)
        let held = try XCTUnwrap(try RecoveryLock(url: h.home.paths.recoveryLock).tryAcquire())
        let locked = await m.end(reason: .quit)
        XCTAssertEqual(locked, .locked)
        XCTAssertFalse(m.quitRequested, "quit stays requested although the app has to stay for the retry")
        held.release()

        // Wait for the retried end to finish, not for it to start: `isActive`
        // goes false at the top of the end, before `disablesleep 0` and the
        // journal write. Clearing `pendingEnd` is the end's last step.
        for _ in 0..<1000 where m.pendingEnd != nil {
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTAssertNil(m.pendingEnd, "pending end was never retried")
        XCTAssertFalse(m.isActive)
        XCTAssertEqual(h.guardFake.calls, ["disablesleep 1", "disablesleep 0"])
        XCTAssertFalse(h.guardFake.sleepDisabled)
        XCTAssertEqual(try h.store.loadState(), RuntimeState.clean)
        XCTAssertNil(try h.store.loadSession())
        XCTAssertEqual(h.notifier.posts.last?.title, "Session ended")
    }

    /// While an end is pending, a new session would be ended by the retry;
    /// starts are refused until it resolves.
    func testStartIsRefusedWhileAnEndIsPending() async throws {
        let m = h.makeManager()
        await m.start(duration: 3600)
        let held = try XCTUnwrap(try RecoveryLock(url: h.home.paths.recoveryLock).tryAcquire())
        let locked = await m.end(reason: .user)
        XCTAssertEqual(locked, .locked)
        held.release()

        await m.start(duration: 60)
        XCTAssertEqual(h.guardFake.calls, ["disablesleep 1"], "a second session started over a pending end")
        XCTAssertEqual(h.backstop.arms, 1)
    }


    /// The lines the right-click menu shows, without the warning sign the
    /// menu draws in front of an error.
    private func shownLines(_ m: SessionManager) -> [String] {
        StatusItemController.menuItems(manager: m, status: RecordingStatusSource()).map { item in
            item.title.hasPrefix("\u{26A0} ") ? String(item.title.dropFirst(2)) : item.title
        }
    }

    /// The refusal says the end is retried. Once the retry restores sleep
    /// it is not, and the line goes from the right-click menu.
    func testAStartRefusedForAPendingEndIsClearedWhenItsRetryRestoresSleep() async throws {
        let m = h.makeManager()
        await m.start(duration: 3600)
        let held = try XCTUnwrap(try RecoveryLock(url: h.home.paths.recoveryLock).tryAcquire())
        let locked = await m.end(reason: .user)
        XCTAssertEqual(locked, .locked)
        held.release()
        let started = await m.tryStart(duration: 1800)
        XCTAssertFalse(started)
        XCTAssertEqual(shownLines(m).filter { $0 == SessionManager.endPendingRefusal }.count, 1)

        // What the retry timer runs.
        let retried = await m.end(reason: .user)
        XCTAssertEqual(retried, .restored)
        XCTAssertNil(m.pendingEnd)
        XCTAssertFalse(m.isActive)
        XCTAssertFalse(h.guardFake.sleepDisabled)
        XCTAssertNil(m.lastError, "the refusal outlived the end it waited for")
        XCTAssertEqual(shownLines(m).filter { $0 == SessionManager.endPendingRefusal }, [])
    }

    /// The retry's `disablesleep 0` fails and the end is left to the
    /// recovery agent. That failure took the refusal's place and stays.
    func testTheRetrysOwnFailureStaysWhenItLeavesTheEndToTheAgent() async throws {
        let m = h.makeManager()
        await m.start(duration: 3600)
        let held = try XCTUnwrap(try RecoveryLock(url: h.home.paths.recoveryLock).tryAcquire())
        let locked = await m.end(reason: .user)
        XCTAssertEqual(locked, .locked)
        held.release()
        let started = await m.tryStart(duration: 1800)
        XCTAssertFalse(started)
        XCTAssertEqual(m.lastError, SessionManager.endPendingRefusal)

        h.guardFake.throwOn = ["disablesleep 0"]
        let retried = await m.end(reason: .user)
        XCTAssertEqual(retried, .incomplete(agentArmed: true))
        XCTAssertNil(m.pendingEnd)
        XCTAssertFalse(m.isActive)
        let line = try XCTUnwrap(m.lastError, "the end's own failure was cleared with the refusal")
        XCTAssertTrue(line.hasPrefix("could not restore sleep:"), line)
        XCTAssertEqual(shownLines(m).filter { $0 == line }.count, 1)
    }

    /// An end that took the session down but could neither restore sleep
    /// nor confirm the agent stays pending with no session left, and a
    /// start is refused. The retry that restores sleep takes the refusal
    /// down.
    func testAStartRefusedOnceTheSessionIsGoneIsClearedWhenTheEndFinishes() async throws {
        let m = h.makeManager()
        await m.start(duration: 3600)
        h.guardFake.throwOn = ["disablesleep 0"]
        h.backstop.failArm = true
        let first = await m.end(reason: .user)
        XCTAssertEqual(first, .incomplete(agentArmed: false))
        XCTAssertFalse(m.isActive)
        XCTAssertEqual(m.pendingEnd, .user)

        await m.start(duration: 3600)
        XCTAssertFalse(m.isActive)
        XCTAssertEqual(shownLines(m).filter { $0 == SessionManager.endPendingRefusal }.count, 1)

        h.guardFake.throwOn = []
        h.backstop.failArm = false
        let retried = await m.end(reason: .user)
        XCTAssertEqual(retried, .restored)
        XCTAssertNil(m.pendingEnd)
        XCTAssertFalse(h.guardFake.sleepDisabled)
        XCTAssertNil(m.lastError, "the refusal outlived the end it waited for")
        XCTAssertEqual(shownLines(m).filter { $0 == SessionManager.endPendingRefusal }, [])
    }

    // MARK: Quit

    func testQuitBlocksNewStarts() async throws {
        let m = h.makeManager()
        await m.start(duration: 3600)
        let outcome = await m.end(reason: .quit)
        XCTAssertEqual(outcome, .restored)
        await m.start(duration: 3600)
        XCTAssertNil(m.session)
        XCTAssertNil(try h.store.loadSession())
        XCTAssertEqual(h.guardFake.calls, ["disablesleep 1", "disablesleep 0"])
    }

    /// A start that is queued when the quit arrives must not run through
    /// the restoration and leave a fresh session behind.
    func testStartQueuedBehindQuitNeverRuns() async throws {
        let gate = AsyncGate()
        h.guardFake.sleepGate = gate
        let m = h.makeManager()
        let first = Task { await m.start(duration: 3600) }
        await gate.waitUntilStarted()
        let quit = await runUntilSuspended { await m.end(reason: .quit) }
        let second = await runUntilSuspended { await m.start(duration: 3600) }
        await gate.open()
        await first.value
        _ = await quit.value
        await second.value

        XCTAssertNil(m.session)
        XCTAssertNil(try h.store.loadSession())
        XCTAssertFalse(h.guardFake.sleepDisabled)
        XCTAssertEqual(h.guardFake.calls, ["disablesleep 1", "disablesleep 0"])
    }

    // MARK: Corrupt journal

    /// An unreadable state.json is the only record of what a previous run
    /// changed. It stays exactly where it is, every transaction refuses to
    /// run, nothing touches pmset or launchd, and the user is told once.
    func testCorruptJournalIsLeftInPlaceAndBlocksEveryTransaction() async throws {
        let bytes = Data("{not json".utf8)
        try bytes.write(to: h.home.paths.stateFile)
        h.guardFake.sleepDisabled = true
        let m = h.makeManager()
        XCTAssertTrue(try XCTUnwrap(m.lastError).contains(h.home.paths.stateFile.path), m.lastError ?? "")

        await m.reconcile()
        await m.start(duration: 3600)

        XCTAssertEqual(h.guardFake.calls, [], "pmset ran against an unreadable journal")
        XCTAssertEqual(h.backstop.arms, 0)
        XCTAssertNil(m.session)
        XCTAssertNil(try h.store.loadSession())
        XCTAssertEqual(try Data(contentsOf: h.home.paths.stateFile), bytes, "the corrupt journal was rewritten or moved")
        XCTAssertThrowsError(try h.store.loadState(), "the next reader must still see the corruption")
        let names = try FileManager.default.contentsOfDirectory(atPath: h.home.paths.appSupport.path)
        XCTAssertFalse(names.contains { $0.contains("corrupt") }, "\(names)")
        XCTAssertEqual(h.notifier.posts.filter { $0.title == SessionManager.journalTitle }.count, 1, "\(h.notifier.posts)")
        XCTAssertTrue(try XCTUnwrap(m.lastError).contains("refused"), m.lastError ?? "")
    }

    /// The journal breaks while a session is live. The end must not guess:
    /// nothing is undone, nothing is claimed restored, and the session stays
    /// until a person repairs the file, after which the next end restores.
    func testJournalCorruptedAfterStartStopsEndWithoutSideEffectsOrRestoredClaim() async throws {
        let m = h.makeManager()
        await m.start(duration: 3600)
        let session = try XCTUnwrap(m.session)
        let bytes = Data(#"{"sleepDisabledByUs": tru"#.utf8)
        try bytes.write(to: h.home.paths.stateFile)

        let outcome = await m.end(reason: .quit)

        XCTAssertEqual(outcome, .journalUnreadable)
        XCTAssertEqual(m.session, session, "session dropped although nothing was undone")
        XCTAssertEqual(try h.store.loadSession(), session)
        XCTAssertEqual(h.guardFake.calls, ["disablesleep 1"], "pmset ran against an unreadable journal")
        XCTAssertTrue(h.guardFake.sleepDisabled)
        XCTAssertEqual(try Data(contentsOf: h.home.paths.stateFile), bytes, "the corrupt journal was rewritten")
        XCTAssertFalse(h.notifier.posts.contains { $0.body.contains("back to normal") }, "\(h.notifier.posts)")
        XCTAssertEqual(h.notifier.posts.last?.title, SessionManager.journalTitle)
        XCTAssertEqual(m.pendingEnd, .quit)
        XCTAssertFalse(m.quitRequested)

        // Repaired by hand: the next end restores from what it says.
        var repaired = RuntimeState()
        repaired.sleepDisabledByUs = true
        try h.store.saveState(repaired)
        let second = await m.end(reason: .user)
        XCTAssertEqual(second, .restored)
        XCTAssertEqual(h.guardFake.calls, ["disablesleep 1", "disablesleep 0"])
        XCTAssertFalse(h.guardFake.sleepDisabled)
        XCTAssertNil(m.pendingEnd)
    }
}

extension RecoverySafetyTests {
    func testLostJournalIsRebuiltBeforeEndWithOrWithoutSleepCheck() async throws {
        for periodicCheck in [false, true] {
            let m = h.makeManager()
            await m.start(duration: 3600)
            let session = try XCTUnwrap(h.store.loadSession())
            XCTAssertTrue(session.sleepClaim)
            try m.journal { $0.savedDisplayBrightness = 0.62 }
            try FileManager.default.removeItem(at: h.home.paths.stateFile)
            if periodicCheck {
                await m.checkSleepHeld()
                XCTAssertEqual(try h.store.loadState()?.savedDisplayBrightness, 0.62)
                XCTAssertTrue(h.guardFake.sleepDisabled)
            }
            let outcome = await m.end(reason: .user)
            XCTAssertEqual(outcome, .restored)
            XCTAssertFalse(h.guardFake.sleepDisabled)
            XCTAssertEqual(h.display.sets.last, 0.62)
            XCTAssertNil(try h.store.loadSession())
            XCTAssertEqual(try h.store.loadState(), .clean)
        }
    }

    func testLiveOwnerCanOnlyUndoWhenBothFilesDisappear() async throws {
        let m = h.makeManager()
        await m.start(duration: 3600)
        try m.journal { $0.savedDisplayBrightness = 0.64 }
        try h.store.deleteSession()
        try FileManager.default.removeItem(at: h.home.paths.stateFile)
        let changed = await m.setLowPower(true)
        XCTAssertFalse(changed)
        XCTAssertNil(try h.store.loadState())
        await m.checkSleepHeld()
        XCTAssertFalse(m.isActive)
        XCTAssertNil(m.pendingEnd)
        XCTAssertFalse(h.guardFake.sleepDisabled)
        XCTAssertEqual(h.display.sets.last, 0.64)
        XCTAssertEqual(try h.store.loadState(), .clean)
        XCTAssertNil(try h.store.loadSession())
        XCTAssertEqual(h.guardFake.calls, ["disablesleep 1", "disablesleep 0"])
    }

    func testMissingJournalNeverRebuiltForAReplacement() async throws {
        let m = h.makeManager()
        await m.start(duration: 3600)
        let first = try XCTUnwrap(m.session)
        let replacement = Session(startedAt: first.startedAt, endsAt: first.endsAt, id: UUID())
        try h.store.saveSession(replacement)
        try FileManager.default.removeItem(at: h.home.paths.stateFile)
        await m.checkSleepHeld()
        XCTAssertFalse(m.isActive)
        XCTAssertNil(try h.store.loadState())
        XCTAssertEqual(try h.store.loadSession(), replacement)
        XCTAssertEqual(h.guardFake.calls, ["disablesleep 1"])
    }

    func testLostJournalAndFailedRestoreLeaveRetryableClaimAfterRestart() async throws {
        let m = h.makeManager()
        await m.start(duration: 300)
        try FileManager.default.removeItem(at: h.home.paths.stateFile)
        h.clock.advance(600)
        h.guardFake.throwOn = ["disablesleep 0"]
        await h.makeManager().reconcile()
        XCTAssertTrue(h.guardFake.sleepDisabled)
        XCTAssertEqual(try h.store.loadState()?.sleepDisabledByUs, true)
        XCTAssertNil(try h.store.loadSession())
        h.clock.advance(-600)
        h.guardFake.throwOn = []
        let next = h.makeManager()
        await next.reconcile()
        XCTAssertFalse(next.isActive)
        XCTAssertFalse(h.guardFake.sleepDisabled)
    }

    func testNoResumableSessionDuringArmOrUnconfirmedSleepChange() async throws {
        let m = h.makeManager()
        let arm = AsyncGate()
        h.backstop.armGate = arm
        h.backstop.failArm = true
        let first = Task { await m.start(duration: 3600) }
        await arm.waitUntilStarted()
        XCTAssertNil(try h.store.loadSession())
        XCTAssertNil(try h.store.loadState())
        await arm.open()
        await first.value
        h.backstop.failArm = false
        h.backstop.armGate = nil
        await m.reconcile()
        XCTAssertFalse(m.isActive)
        let power = AsyncGate()
        h.guardFake.sleepGate = power
        let second = Task { await m.start(duration: 3600) }
        await power.waitUntilStarted()
        XCTAssertNil(try h.store.loadSession())
        XCTAssertEqual(try h.store.loadState()?.sleepDisabledByUs, true)
        await power.open()
        await second.value
        XCTAssertTrue(try XCTUnwrap(h.store.loadSession()).sleepClaim)
        await m.end(reason: .user)
    }

    func testFailedPublicationRestoresSleepAndCannotResumeAfterRelaunch() async throws {
        let m = h.makeManager()
        let gate = AsyncGate()
        h.guardFake.sleepGate = gate
        let attempt = Task { await m.tryStart(duration: 3600) }
        await gate.waitUntilStarted()
        let directory = h.home.paths.appSupport.path
        try FileManager.default.setAttributes([.posixPermissions: 0o500], ofItemAtPath: directory)
        defer { try? FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: directory) }
        await gate.open()
        let started = await attempt.value
        XCTAssertFalse(started)
        XCTAssertFalse(h.guardFake.sleepDisabled)
        XCTAssertEqual(h.guardFake.calls, ["disablesleep 1", "disablesleep 0"])
        XCTAssertNil(try h.store.loadSession())
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: directory)
        h.guardFake.sleepGate = nil
        let next = h.makeManager()
        await next.reconcile()
        XCTAssertNil(next.session)
        XCTAssertEqual(try h.store.loadState(), .clean)
        XCTAssertEqual(h.guardFake.calls.filter { $0 == "disablesleep 1" }.count, 1)
    }

    func testDelayedUndoCannotTouchAnotherSessionEvenAtTheSameDeadline() async throws {
        let m = h.makeManager()
        await m.start(duration: 3600)
        let first = try XCTUnwrap(h.store.loadSession())
        let next = Session(startedAt: first.startedAt, endsAt: first.endsAt, id: UUID())
        try h.store.saveSession(next)
        var journal = try XCTUnwrap(h.store.loadState())
        journal.lowPowerSetByUs = true
        journal.frozenProcesses = [FrozenProcess(pid: 111, startedAt: 5)]
        try h.store.saveState(journal)
        h.procs.stoppedNow = [111]
        let calls = h.guardFake.calls
        await m.undoLidActions()
        let changed = await m.setLowPower(false)
        XCTAssertFalse(changed)
        XCTAssertTrue(h.procs.resumed.isEmpty)
        XCTAssertEqual(h.guardFake.calls, calls)
        XCTAssertEqual(try h.store.loadState(), journal)
        XCTAssertEqual(try h.store.loadSession(), next)
    }

    func testBlockedLaunchStatusAndRetryResumeInsteadOfEndingSession() async throws {
        let first = h.makeManager()
        await first.start(duration: 3600)
        let held = try XCTUnwrap(RecoveryLock(url: h.home.paths.recoveryLock).tryAcquire())
        let next = h.makeManager(lockTimeout: 0.03)
        await next.reconcile()
        XCTAssertEqual(next.sessionPhase, .recoveryPending)
        XCTAssertEqual(next.commandStatus, "recovery pending")
        held.release()
        _ = await next.retryRecovery()
        XCTAssertEqual(next.sessionPhase, .running)
        XCTAssertEqual(next.session, first.session)
        await next.end(reason: .user)
    }
}
