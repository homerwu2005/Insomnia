import Darwin
import XCTest
@testable import Insomnia

/// Stands in for the running app at every wait of `SessionCommandLine`:
/// takes the request of `id`, records it, writes `session` when set, and
/// answers.
final class FakeRunningApp {
    var takes = true
    var answer: SessionCommandReply? = SessionCommandReply(error: nil)
    var session: Session?
    let id: String
    private(set) var requests: [String] = []
    private(set) var waits = 0

    init(id: String = "9-9") {
        self.id = id
    }

    func wait(paths: Paths) {
        waits += 1
        let file = paths.sessionCommandRequest(id)
        guard takes, let text = try? String(contentsOf: file, encoding: .utf8) else { return }
        try? FileManager.default.removeItem(at: file)
        requests.append(text.trimmingCharacters(in: .newlines))
        let store = Store(paths: paths)
        if let session { try? store.saveSession(session) }
        if let answer { try? store.write(answer, to: paths.sessionCommandReply(id)) }
    }
}

/// `Insomnia --session`: the request format, the app side (the manager runs
/// each command like its menu action and answers it; the watcher on the
/// support directory) and the command line that waits for the answer.
@MainActor
final class SessionCommandTests: XCTestCase {
    var h: Harness!
    private let utc = TimeZone(identifier: "UTC")!

    override func setUp() async throws {
        h = Harness()
        try h.home.paths.createDirectories()
    }

    override func tearDown() async throws {
        h.home.destroy()
    }

    // MARK: Request format

    func testCommandsRoundTripThroughTheirText() {
        let commands: [SessionCommand] = [.start(seconds: 7200), .status, .end]
        for command in commands {
            XCTAssertEqual(SessionCommand(text: command.text), command, command.text)
        }
        XCTAssertEqual(commands.map(\.text), ["start 7200", "status", "end"])
    }

    func testMalformedCommandsAreRefused() {
        let texts = [
            "", "start", "start 0", "start -5", "start 1.5", "start +5", "start 2147483648", "extend 600",
            "stop", "start 7200 3", "end now", "start  7200", "END", "start 1h",
        ]
        for text in texts {
            XCTAssertNil(SessionCommand(text: text), text)
        }
    }

    func testOnlyDigitAndDashIDsNameFiles() {
        XCTAssertTrue(SessionCommand.isRequestID("4242-17"))
        for id in ["", "a-b", "../x", "1/2", "1.2", String(repeating: "1", count: 33)] {
            XCTAssertFalse(SessionCommand.isRequestID(id), id)
        }
        XCTAssertEqual(Paths.sessionCommandRequestID("session-command.4242-17.request"), "4242-17")
        XCTAssertEqual(Paths.sessionCommandReplyID("session-command.4242-17.reply"), "4242-17")
        for name in ["session-command.4242-17.request.tmp", "session-command..request", "session-command.x.request", "state.json"] {
            XCTAssertNil(Paths.sessionCommandRequestID(name), name)
        }
    }

    // MARK: The app side

    func testCommandsRunLikeTheirMenuActions() async throws {
        let m = h.makeManager()
        let started = await m.run(.start(seconds: 3600))
        XCTAssertNil(started)
        let session = try XCTUnwrap(m.session)
        XCTAssertEqual(session.endsAt, h.clock.now.addingTimeInterval(3600))
        XCTAssertEqual(try h.store.loadSession(), session)

        let again = await m.run(.start(seconds: 60))
        XCTAssertEqual(again, SessionCommand.alreadyRunning)
        XCTAssertEqual(m.session, session, "a second start changes nothing")

        let ended = await m.run(.end)
        XCTAssertNil(ended)
        XCTAssertNil(m.session)
        XCTAssertNil(try h.store.loadSession())

        let endNothing = await m.run(.end)
        XCTAssertNil(endNothing, "ending with no session is already done")
    }

    func testAFailedStartAnswersWithTheReason() async throws {
        h.guardFake.throwOn = ["disablesleep 1"]
        let m = h.makeManager()
        let answer = await m.run(.start(seconds: 3600))
        let error = try XCTUnwrap(answer)
        XCTAssertTrue(error.contains("install.sh"), error)
        XCTAssertNil(m.session)
    }

    // A second start queued behind one still in flight is not this call's
    // session: the second caller hears so instead of a false success.
    func testAStartQueuedBehindAnotherIsToldTheSessionIsAlreadyRunning() async throws {
        let gate = AsyncGate()
        h.guardFake.sleepGate = gate
        let m = h.makeManager()

        let first = Task { await m.run(.start(seconds: 3600)) }
        await gate.waitUntilStarted()
        let second = await runUntilSuspended { await m.run(.start(seconds: 32400)) }
        await gate.open()

        let firstAnswer = await first.value
        let secondAnswer = await second.value
        XCTAssertNil(firstAnswer)
        XCTAssertEqual(secondAnswer, SessionCommand.alreadyRunning)
        XCTAssertEqual(m.session?.endsAt, h.clock.now.addingTimeInterval(3600))
    }

    // An end is always a full end: one that arrives while a start is still
    // in flight abandons that start, and nothing is left running.
    func testAnEndDuringAnInFlightStartAbandonsIt() async throws {
        let gate = AsyncGate()
        h.guardFake.sleepGate = gate
        let m = h.makeManager()

        let start = Task { await m.run(.start(seconds: 3600)) }
        await gate.waitUntilStarted()
        let end = await runUntilSuspended { await m.run(.end) }
        await gate.open()

        let startAnswer = await start.value
        let endAnswer = await end.value
        XCTAssertNotNil(startAnswer, "the start did not make the session; it must not answer done")
        XCTAssertNil(endAnswer)
        XCTAssertNil(m.session)
        XCTAssertNil(try h.store.loadSession())
        XCTAssertEqual(try h.store.loadState(), RuntimeState.clean)
    }

    // Requests run oldest first: a start sent after an end that still waits
    // in the queue runs once that end has, and makes a new session, instead
    // of being refused for the session the end is about to stop.
    func testAStartSentAfterAQueuedEndStartsANewSession() async throws {
        let waits = HeldLockWaits()
        let m = h.makeManager(acquireRecoveryLock: { try await waits.acquire($0, timeout: $1) })
        let first = await m.run(.start(seconds: 3600))
        XCTAssertNil(first)
        let gate = AsyncGate()
        waits.holdNext(until: gate, then: .take)
        let end = await runUntilSuspended { await m.run(.end) }
        let start = await runUntilSuspended { await m.run(.start(seconds: 7200)) }
        await gate.open()

        let endAnswer = await end.value
        let startAnswer = await start.value
        XCTAssertNil(endAnswer)
        XCTAssertNil(startAnswer, "the start runs after the end and makes the new session")
        let session = try XCTUnwrap(m.session)
        XCTAssertEqual(session.endsAt, h.clock.now.addingTimeInterval(7200))
        XCTAssertEqual(try h.store.loadSession(), session)
    }

    // A start queued behind an end that is left to retry is refused, as one
    // sent after that end would be: the retry would stop the new session.
    func testAStartQueuedBehindAnEndLeftToRetryIsRefused() async throws {
        let m = h.makeManager()
        let first = await m.run(.start(seconds: 3600))
        XCTAssertNil(first)
        h.guardFake.throwOn = ["disablesleep 0"]
        let endArm = AsyncGate()
        h.backstop.armGate = endArm

        let end = await runUntilSuspended { await m.run(.end) }
        await endArm.waitUntilStarted()
        let start = await runUntilSuspended { await m.run(.start(seconds: 7200)) }
        // The end's arm fails, so the end is left to its retry; a later arm,
        // the start's, would succeed.
        let startArm = AsyncGate()
        h.backstop.armGate = startArm
        h.backstop.failArm = true
        await endArm.open()
        let endAnswer = await end.value
        h.backstop.failArm = false
        await startArm.open()
        let startAnswer = await start.value

        XCTAssertNotNil(endAnswer)
        XCTAssertEqual(m.pendingEnd, .user)
        XCTAssertNotNil(startAnswer, "a session started now would be stopped by the retry")
        XCTAssertNil(m.session)
        XCTAssertNil(try h.store.loadSession())
    }

    // A session.json that the app has not adopted (a launch recovery that is
    // still waiting, for example) is ended too, not answered as done.
    func testAnEndFinishesASessionTheManagerHasNotAdopted() async throws {
        let m = h.makeManager()
        try h.store.saveSession(Session(startedAt: h.clock.now, endsAt: h.clock.now.addingTimeInterval(3600)))
        XCTAssertNil(m.session)

        let answer = await m.run(.end)

        XCTAssertNil(answer)
        XCTAssertNil(try h.store.loadSession(), "a deadline left on disk would resume at the next launch")
    }

    func testAnEndWhoseRestoreFailsAnswersWithAReason() async throws {
        let m = h.makeManager()
        let started = await m.run(.start(seconds: 3600))
        XCTAssertNil(started)
        h.guardFake.throwOn = ["disablesleep 0"]

        let answer = await m.run(.end)

        XCTAssertNotNil(answer, "sleep is still disabled, so the end must not read as done")
        XCTAssertEqual(try h.store.loadState()?.sleepDisabledByUs, true, "the entry stays journaled for the retry")
    }

    func testExpiredEndDoesNotInvalidateActiveSession() async throws {
        let m = h.makeManager()
        await m.start(duration: 3600)
        await m.serve(SessionRequest(command: .end, id: "7-7", deadline: .now))
        XCTAssertEqual(try reply("7-7")?.error, SessionCommand.expired)
        XCTAssertTrue(m.isActive)
    }

    func testStartExpiresWhileWaitingForRecoveryLock() async throws {
        let deadline = ContinuousClock.now + .milliseconds(100)
        let m = h.makeManager(acquireRecoveryLock: { lock, timeout in
            try await ContinuousClock().sleep(until: deadline)
            return try await lock.acquire(timeout: timeout)
        })
        let result = await m.run(.start(seconds: 600), deadline: deadline)
        XCTAssertEqual(result, SessionCommand.expired)
        XCTAssertNil(try h.store.loadSession())
        XCTAssertTrue(h.guardFake.calls.isEmpty)
    }

    func testStatusReplyAndMenuReportFailedHoldUntilVerifiedWithoutExtraPowerCommands() async throws {
        let m = h.makeManager()
        await m.start(duration: 3600)
        let summary = m.commandStatus
        h.guardFake.sleepDisabled = false
        h.guardFake.throwOn = ["disablesleep 1"]
        await m.checkSleepHeld()
        let before = h.guardFake.calls
        await m.serve(SessionRequest(command: .status, id: "8-1"))
        XCTAssertEqual(try reply("8-1"), SessionCommandReply(error: nil, status: summary + " · sleep is not held"))
        withLanguage(.chinese) {
            let items = StatusItemController.menuItems(manager: m, status: PlaceholderStatus())
            XCTAssertTrue(items.contains(.init(title: "防休眠未生效，此会话无法让 Mac 保持唤醒", kind: .warning)))
        }
        XCTAssertEqual(h.guardFake.calls, before)
        h.guardFake.throwOn = []
        await m.checkSleepHeld()
        await m.serve(SessionRequest(command: .status, id: "8-2"))
        XCTAssertEqual(try reply("8-2")?.status, summary + " · sleep correction awaiting verification")
        await m.checkSleepHeld()
        await m.serve(SessionRequest(command: .status, id: "8-3"))
        XCTAssertEqual(try reply("8-3")?.status, summary)
        await m.end(reason: .user)
    }

    func testIdleSleepFailureHasLiveAndOfflineStatusAndAnIndependentRetry() async throws {
        let m = h.makeManager()
        await m.start(duration: 3600)
        h.guardFake.throwOn = ["disablesleep 0"]
        let outcome = await m.end(reason: .timer)
        XCTAssertEqual(outcome, .incomplete(agentArmed: true))
        XCTAssertEqual(m.sessionPhase, .idle)
        let before = h.guardFake.calls
        let expected = "no session is running · sleep not restored"
        await m.serve(SessionRequest(command: .status, id: "8-4"))
        XCTAssertEqual(try reply("8-4")?.status, expected)
        XCTAssertEqual(commandLine(["status"]), .init(lines: [expected], status: 0))
        var items: [StatusMenu.Item] { StatusItemController.menuItems(manager: m, status: PlaceholderStatus()) }
        withLanguage(.chinese) {
            XCTAssertTrue(items.contains(.init(title: "重试恢复", kind: .retryRecovery)))
            XCTAssertTrue(items.contains { $0.kind == .startSession })
        }
        XCTAssertEqual(h.guardFake.calls, before)

        h.guardFake.throwOn = []
        let retried = await m.retryRecovery()
        XCTAssertEqual(retried, .restored)
        XCTAssertFalse(h.guardFake.sleepDisabled)
        XCTAssertEqual(m.commandStatus, "no session is running")
        XCTAssertFalse(items.contains { $0.kind == .retryRecovery })
        await m.start(duration: 3600)
        let stale = await m.retryRecovery()
        XCTAssertNil(stale)
        XCTAssertTrue(m.isActive)
        await m.end(reason: .user)
    }

    func testIdleVerificationRetryPreservesWorkdayAndNeverRepeatsTheWrite() async throws {
        h.clock.now = try XCTUnwrap(ISO8601DateFormatter().date(from: "2026-12-19T12:00:00Z"))
        let m = h.makeManager(workdayTimeZone: { TimeZone(identifier: "UTC")! })
        await m.start(duration: 3600)
        h.guardFake.restoreUnconfirmed = true
        await m.end(reason: .timer)
        m.updateConfig { $0.defaultEndsWorkday = true }
        m.startWorkdayMode()
        let waiting = "workday waiting until 2026-12-21 07:00"
        let warning = " · sleep restoration awaiting verification"
        XCTAssertEqual(m.commandStatus, waiting + warning)
        XCTAssertEqual(commandLine(["status"])?.lines, ["no session is running" + warning])
        let items = StatusItemController.menuItems(manager: m, status: PlaceholderStatus())
        XCTAssertEqual(items.filter { $0.kind == .retryRecovery }.count, 1)
        XCTAssertTrue(items.contains { $0.kind == .endSession })
        let failed = await m.retryRecovery()
        XCTAssertEqual(failed, .incomplete(agentArmed: true))
        XCTAssertTrue(try XCTUnwrap(h.store.loadState()).sleepRestorePendingVerification)
        h.guardFake.restoreUnconfirmed = false
        let verified = await m.retryRecovery()
        XCTAssertEqual(verified, .restored)
        XCTAssertEqual(m.commandStatus, waiting)
        XCTAssertEqual(h.guardFake.calls.filter { $0 == "disablesleep 0" }.count, 1)
        m.stopWorkdayMode()
    }

    func testIdleRecoveryKeepsThePendingWorkdayLidRetry() async throws {
        h.clock.now = try XCTUnwrap(ISO8601DateFormatter().date(from: "2026-12-21T10:00:00Z"))
        let m = h.makeManager(workdayTimeZone: { TimeZone(identifier: "UTC")! })
        await m.start(duration: 3600)
        h.guardFake.throwOn = ["disablesleep 0"]
        await m.end(reason: .timer)
        h.clamshell.closed = nil
        m.updateConfig { $0.defaultEndsWorkday = true }
        m.startWorkdayMode()
        let check = SessionManager.WorkdayCheck.lidRetry(h.clock.now.addingTimeInterval(SessionManager.workdayStartRetryDelay))
        XCTAssertEqual(m.workdayCheck, check)
        h.guardFake.throwOn = []
        let outcome = await m.retryRecovery()
        XCTAssertEqual(outcome, .restored)
        XCTAssertEqual(m.workdayCheck, check)
        m.stopWorkdayMode()
    }

    func testStatusNoticesAnAgentRestoreWithoutOpeningTheMenu() async throws {
        let m = h.makeManager()
        await m.start(duration: 3600)
        h.guardFake.throwOn = ["disablesleep 0"]
        await m.end(reason: .timer)
        XCTAssertEqual(m.sleepHoldStatus, .unrestored)
        try h.store.saveState(.clean)
        let before = h.guardFake.calls
        await m.serve(SessionRequest(command: .status, id: "8-5"))
        XCTAssertEqual(try reply("8-5")?.status, "no session is running")
        XCTAssertEqual(m.sleepHoldStatus, .inactive)
        let stale = await m.retryRecovery()
        XCTAssertNil(stale)
        XCTAssertEqual(h.guardFake.calls, before)
    }

    func testServeAnswersInTheRequestsReplyFile() async throws {
        let m = h.makeManager()
        await m.serve(SessionRequest(command: .start(seconds: 60), id: "7-7"))
        XCTAssertNotNil(m.session)
        XCTAssertEqual(try reply("7-7"), SessionCommandReply(error: nil, status: m.commandStatus))

        await m.serve(SessionRequest(command: .start(seconds: 60), id: "7-8"))
        XCTAssertEqual(try reply("7-8"), SessionCommandReply(error: SessionCommand.alreadyRunning))
    }

    // MARK: The watcher

    func testUnsafeMessagesAreNotServedOrRecursivelyRemoved() throws {
        let paths = h.home.paths
        let fm = FileManager.default
        let watcher = SessionCommandWatcher()
        var requests: [SessionRequest] = []
        watcher.onRequest = { requests.append($0) }
        let target = paths.appSupport.appendingPathComponent("other")
        try Data("end".utf8).write(to: target)
        try fm.createSymbolicLink(at: paths.sessionCommandRequest("1"), withDestinationURL: target)
        try fm.linkItem(at: target, to: paths.sessionCommandRequest("2"))
        XCTAssertEqual(mkfifo(paths.sessionCommandRequest("3").path, 0o600), 0)
        let directories = [paths.sessionCommandRequest("4"), paths.sessionCommandReply("5")]
        for dir in directories {
            try fm.createDirectory(at: dir, withIntermediateDirectories: false)
            try Data().write(to: dir.appendingPathComponent("keep"))
        }
        try drop("end" + String(repeating: " ", count: Store.messageLimit), id: "6")
        try drop("status", id: "7")
        watcher.start(paths: paths)
        defer { watcher.stop() }
        XCTAssertEqual(requests.map(\.id), ["7"])
        XCTAssertEqual(requests.map(\.command), [.status])
        for dir in directories { XCTAssertTrue(exists(dir.appendingPathComponent("keep"))) }
        for id in ["1", "2", "3"] { XCTAssertTrue(exists(paths.sessionCommandRequest(id))) }
        XCTAssertFalse(exists(paths.sessionCommandRequest("6")))
    }

    func testLinkedReplyIsNotAcceptedOrRemoved() throws {
        let app = FakeRunningApp()
        app.answer = nil
        let paths = h.home.paths
        let file = paths.sessionCommandReply(app.id)
        let target = paths.appSupport.appendingPathComponent("other")
        try Data("{}".utf8).write(to: target)
        try FileManager.default.createSymbolicLink(at: file, withDestinationURL: target)
        XCTAssertEqual(commandLine(["end"], app: app)?.status, 1)
        XCTAssertTrue(OwnerOnly.isSymlink(file.path))
    }

    func testTheWatcherServesFreshRequestsOldestFirstAndRemovesThem() throws {
        let watcher = SessionCommandWatcher()
        var got: [SessionRequest] = []
        watcher.onRequest = { got.append($0) }
        watcher.start(paths: h.home.paths)
        defer { watcher.stop() }

        try drop("end", id: "2-2", age: 1)
        try drop("start 60", id: "1-1", age: 2)
        watcher.consume()

        XCTAssertEqual(got.map(\.id), ["1-1", "2-2"])
        XCTAssertEqual(got.map(\.command), [.start(seconds: 60), .end])
        XCTAssertFalse(exists(h.home.paths.sessionCommandRequest("1-1")))
        XCTAssertFalse(exists(h.home.paths.sessionCommandRequest("2-2")))
    }

    func testClockRollbackRejectsFutureRequestsAndCleansFutureReplies() throws {
        let watcher = SessionCommandWatcher()
        var got: [SessionRequest] = []
        watcher.onRequest = { got.append($0) }
        watcher.start(paths: h.home.paths)
        defer { watcher.stop() }
        let reply = h.home.paths.sessionCommandReply("12")
        try h.store.write(SessionCommandReply(error: nil), to: reply)
        try FileManager.default.setAttributes([.modificationDate: Date().addingTimeInterval(3600)], ofItemAtPath: reply.path)
        try drop("start 60", id: "13", age: -3600)
        try drop("status", id: "14", age: -0.25)
        watcher.consume()
        XCTAssertEqual(got.map(\.id), ["14"])
        XCTAssertEqual(got.map(\.command), [.status])
        XCTAssertFalse(exists(reply))
        XCTAssertFalse(exists(h.home.paths.sessionCommandRequest("13")))
    }

    func testFutureReplyCannotConfirmACommand() throws {
        let app = FakeRunningApp()
        let paths = h.home.paths
        let result = SessionCommandLine.run(["--session", "end"], paths: paths, id: app.id, runningApp: { .current }) { _ in
            app.wait(paths: paths)
            try? FileManager.default.setAttributes([.modificationDate: Date().addingTimeInterval(3600)],
                                                   ofItemAtPath: paths.sessionCommandReply(app.id).path)
        }
        XCTAssertEqual(result?.status, 1)
        XCTAssertTrue(result?.lines.first?.contains("timestamp") == true)
    }

    func testSuspendedCallerGetsExpiryOnFirstPoll() throws {
        let paths = h.home.paths
        let watcher = SessionCommandWatcher(now: { Date().addingTimeInterval(SessionCommandLine.staleAfter + 1) })
        watcher.onRequest = { _ in XCTFail("expired request was dispatched") }
        watcher.start(paths: paths)
        defer { watcher.stop() }
        var polls = 0
        let output = try XCTUnwrap(SessionCommandLine.run(["--session", "end"], paths: paths,
                                                         id: "4-4", runningApp: { .current }) { _ in
            polls += 1
            watcher.consume()
        })
        XCTAssertEqual(polls, 1)
        XCTAssertEqual(output.status, 1)
        XCTAssertTrue(output.lines.first?.contains(SessionCommand.expired) == true)
        XCTAssertNil(try reply("4-4"))
    }

    func testWatcherAnswersExpiredRequestsWithoutExecutingThem() throws {
        let watcher = SessionCommandWatcher()
        var got: [SessionRequest] = []
        watcher.onRequest = { got.append($0) }
        watcher.start(paths: h.home.paths)
        defer { watcher.stop() }

        // A suspended caller may still be waiting when the watcher claims it.
        try drop("start 60", id: "1-1", age: SessionCommandLine.staleAfter + 1)
        try drop("end", id: "3-3", age: -5)
        try drop("start sixty", id: "2-2")
        watcher.consume()

        XCTAssertEqual(got, [])
        XCTAssertFalse(exists(h.home.paths.sessionCommandRequest("1-1")))
        XCTAssertFalse(exists(h.home.paths.sessionCommandRequest("2-2")))
        XCTAssertEqual(try reply("1-1")?.error, SessionCommand.expired)
        XCTAssertEqual(try reply("3-3")?.error, SessionCommand.expired)
        XCTAssertNil(try reply("2-2"))
    }

    func testARequestWrittenBeforeTheWatchStartsIsServedAndOldAnswersAreCleared() throws {
        let recent = h.home.paths.sessionCommandReply("3-4")
        try h.store.write(SessionCommandReply(error: nil, status: "running"), to: recent)
        let leftover = h.home.paths.sessionCommandReply("3-3")
        try h.store.write(SessionCommandReply(error: nil), to: leftover)
        try FileManager.default.setAttributes(
            [.modificationDate: Date().addingTimeInterval(-SessionCommandLine.replyTimeout - 1)],
            ofItemAtPath: leftover.path)
        try drop("end", id: "5-5")
        let watcher = SessionCommandWatcher()
        var got: [SessionRequest] = []
        watcher.onRequest = { got.append($0) }

        watcher.start(paths: h.home.paths)
        defer { watcher.stop() }

        XCTAssertEqual(got.map(\.id), ["5-5"])
        XCTAssertEqual(got.map(\.command), [.end])
        XCTAssertFalse(exists(leftover))
        XCTAssertEqual(try reply("3-4")?.status, "running", "a caller may still be polling across restart")
    }

    // MARK: The command line

    func testAnAnsweredStartPrintsTheSessionItStarted() {
        let app = FakeRunningApp()
        let now = h.clock.now
        app.session = Session(startedAt: now, endsAt: now.addingTimeInterval(7200))

        let output = commandLine(["start", "7200"], app: app)

        XCTAssertEqual(app.requests, ["start 7200"])
        XCTAssertEqual(output, .init(lines: ["running until \(SessionMath.formatLocalDateTime(now.addingTimeInterval(7200), timeZone: utc)) (2h left)"], status: 0))
        XCTAssertFalse(exists(h.home.paths.sessionCommandReply("9-9")), "the answer is removed once read")
    }

    func testARefusalIsPrintedAndExitsOne() {
        let app = FakeRunningApp()
        app.answer = SessionCommandReply(error: SessionCommand.alreadyRunning)

        XCTAssertEqual(commandLine(["start", "60"], app: app), .init(lines: [SessionCommand.alreadyRunning], status: 1))
    }

    /// The request is private before the app reads it, even when the
    /// command line starts under a umask that would make a plain write
    /// world-readable. rename preserves the mode, so the mode seen at the
    /// first wait is the one the temp file had.
    func testThePublishedRequestIsOwnerOnlyUnderAWideUmask() {
        let previous = umask(0)
        defer { _ = umask(previous) }
        let app = FakeRunningApp()
        let request = h.home.paths.sessionCommandRequest(app.id)
        var mode: mode_t?
        let output = SessionCommandLine.run(
            ["--session", "end"], paths: h.home.paths, now: { h.clock.now }, timeZone: utc,
            id: app.id, runningApp: { .none }
        ) { _ in
            if mode == nil {
                let attributes = try? FileManager.default.attributesOfItem(atPath: request.path)
                mode = (attributes?[.posixPermissions] as? NSNumber).map { mode_t($0.uint16Value) }
            }
            app.wait(paths: h.home.paths)
        }

        XCTAssertEqual(output?.status, 0)
        XCTAssertEqual(mode, OwnerOnly.fileMode)
    }

    func testNothingTakingTheRequestMeansTheAppIsNotRunningAndTheRequestIsTakenBack() throws {
        let app = FakeRunningApp()
        app.takes = false

        let output = try XCTUnwrap(commandLine(["end"], app: app))

        XCTAssertEqual(output.status, 1)
        XCTAssertTrue(output.lines.first?.contains("not running") == true, "\(output.lines)")
        XCTAssertFalse(exists(h.home.paths.sessionCommandRequest("9-9")), "a request left behind could run at the next launch")
        XCTAssertEqual(Double(app.waits) * SessionCommandLine.pollInterval, SessionCommandLine.claimTimeout, accuracy: 0.5)
    }

    func testARunningAppThatTakesNothingIsNamedAsAnOlderVersion() throws {
        let app = FakeRunningApp()
        app.takes = false

        let output = try XCTUnwrap(commandLine(["end"], app: app, runningApp: .older))

        XCTAssertEqual(output.status, 1)
        XCTAssertTrue(output.lines.first?.contains("incompatible version of --session") == true, "\(output.lines)")
        XCTAssertFalse(exists(h.home.paths.sessionCommandRequest("9-9")))
    }

    func testACurrentAppThatTakesNothingInTimeMayStillBeStarting() throws {
        let app = FakeRunningApp()
        app.takes = false

        let output = try XCTUnwrap(commandLine(["end"], app: app, runningApp: .current))

        XCTAssertEqual(output.status, 1)
        XCTAssertTrue(output.lines.first?.contains("may still be starting, so try again") == true, "\(output.lines)")
    }

    func testATakenRequestWithNoAnswerTimesOut() throws {
        let app = FakeRunningApp()
        app.answer = nil

        let output = try XCTUnwrap(commandLine(["start", "600"], app: app))

        XCTAssertEqual(output.status, 1)
        XCTAssertTrue(output.lines.first?.contains("Result unknown") == true)
        XCTAssertTrue(output.lines.first?.contains("did not answer") == true, "\(output.lines)")
    }

    // Another command line's request, waiting or left behind by one that was
    // killed, has its own file: this one neither waits on it nor touches it.
    func testAnotherCommandLinesRequestIsLeftAlone() throws {
        try drop("start 60", id: "1-1", age: SessionCommandLine.staleAfter + 1)
        let app = FakeRunningApp()

        let output = try XCTUnwrap(commandLine(["end"], app: app))

        XCTAssertEqual(output.status, 0, "\(output.lines)")
        XCTAssertEqual(app.requests, ["end"])
        XCTAssertEqual(try String(contentsOf: h.home.paths.sessionCommandRequest("1-1"), encoding: .utf8), "start 60")
    }

    func testStatusTracksWorkdayWaitingAndStopping() async throws {
        h.clock.now = try XCTUnwrap(ISO8601DateFormatter().date(from: "2026-12-19T12:00:00Z"))
        let m = h.makeManager(workdayTimeZone: { TimeZone(identifier: "UTC")! })
        m.updateConfig { $0.defaultEndsWorkday = true }
        let app = FakeRunningApp()
        let request = SessionRequest(command: .status, id: "1-2")
        await m.serve(request)
        XCTAssertEqual(try reply("1-2")?.status, "no session is running")
        m.startWorkdayMode()
        await m.serve(request)
        app.answer = try reply("1-2")
        XCTAssertEqual(commandLine(["status"], app: app, runningApp: .current),
                       .init(lines: ["workday waiting until 2026-12-21 07:00"], status: 0))
        XCTAssertEqual(app.requests, ["status"])
        XCTAssertNil(try h.store.loadSession())
        XCTAssertTrue(h.guardFake.calls.isEmpty)
        _ = await m.run(.end)
        await m.serve(request)
        XCTAssertEqual(try reply("1-2")?.status, "no session is running")
    }

    func testLiveStatusReportsActiveSession() async throws {
        let m = h.makeManager(workdayTimeZone: { TimeZone(identifier: "UTC")! })
        await m.start(duration: 3600)
        await m.serve(SessionRequest(command: .status, id: "1-2"))
        let end = SessionMath.formatLocalDateTime(h.clock.now.addingTimeInterval(3600), timeZone: utc)
        XCTAssertEqual(try reply("1-2")?.status, "running until \(end) (1h left)")
        _ = await m.run(.end)
    }

    func testOfflineStatusReadsTheSessionFileAndSendsNothing() throws {
        XCTAssertEqual(commandLine(["status"]), .init(lines: ["no session is running"], status: 0))

        let now = h.clock.now
        try h.store.saveSession(Session(startedAt: now, endsAt: now.addingTimeInterval(90 * 60)))

        XCTAssertEqual(commandLine(["status"]), .init(lines: ["running until \(SessionMath.formatLocalDateTime(now.addingTimeInterval(5400), timeZone: utc)) (1h 30m left)"], status: 0))
        XCTAssertFalse(exists(h.home.paths.sessionCommandRequest("9-9")))
    }

    func testTheRemainingTimeIsRoundedUpToTheMinute() {
        let now = h.clock.now
        let session = Session(startedAt: now, endsAt: now.addingTimeInterval(119))
        XCTAssertEqual(SessionCommandLine.describe(session, now: now, timeZone: utc), "running until \(SessionMath.formatLocalDateTime(now.addingTimeInterval(119), timeZone: utc)) (2m left)")
    }

    func testUsageErrorsExit64AndOtherArgumentsAreNotThisMode() {
        for words in [[], ["extend", "600"], ["start"], ["start", "0"], ["start", "1h"], ["stop"], ["status", "now"], ["end", "now"]] {
            XCTAssertEqual(commandLine(words)?.status, SessionCommandLine.usageStatus, "\(words)")
        }
        XCTAssertNil(SessionCommandLine.run(["--resume-frozen", "5"], paths: h.home.paths))
        XCTAssertNil(SessionCommandLine.run([], paths: h.home.paths))
    }

    /// Scripts read the bundle's key before they run the binary.
    func testTheBundleDeclaresTheSessionCommandVersion() throws {
        // .../Tests/InsomniaTests/SessionCommandTests.swift -> .../Resources/Info.plist
        let info = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("Resources/Info.plist")
        let plist = try XCTUnwrap(try PropertyListSerialization.propertyList(from: Data(contentsOf: info), format: nil) as? [String: Any])
        XCTAssertEqual(plist["InsomniaSessionCommandVersion"] as? Int, SessionCommandLine.version)
    }

    // MARK: Helpers

    private func commandLine(
        _ words: [String], app: FakeRunningApp = FakeRunningApp(), runningApp: SessionCommandLine.RunningApp = .none
    ) -> SessionCommandLine.Output? {
        let paths = h.home.paths
        let now = h.clock.now
        return SessionCommandLine.run(
            ["--session"] + words, paths: paths, now: { now }, timeZone: utc, id: app.id, runningApp: { runningApp }
        ) { _ in
            app.wait(paths: paths)
        }
    }

    /// Writes a request file the way a command line does, written `age`
    /// seconds ago.
    private func drop(_ text: String, id: String, age: TimeInterval = 0) throws {
        let file = h.home.paths.sessionCommandRequest(id)
        try Data(text.utf8).write(to: file)
        try FileManager.default.setAttributes([.modificationDate: Date().addingTimeInterval(-age)], ofItemAtPath: file.path)
    }

    private func reply(_ id: String) throws -> SessionCommandReply? {
        try h.store.read(SessionCommandReply.self, from: h.home.paths.sessionCommandReply(id))
    }

    private func exists(_ url: URL) -> Bool {
        FileManager.default.fileExists(atPath: url.path)
    }
}

extension SessionCommandTests {
    func testLegacyStartCannotConfirmAnUnreadableSession() throws {
        let app = FakeRunningApp()
        let paths = h.home.paths
        try Data("invalid".utf8).write(to: paths.sessionFile)
        let result = try XCTUnwrap(commandLine(["start", "3600"], app: app))
        XCTAssertEqual(result.status, 1)
        XCTAssertTrue(result.lines.first?.contains("could not confirm") == true)
    }

    func testStartPrefersLiveReplyOverUnreadableSession() throws {
        let app = FakeRunningApp()
        try Data("invalid".utf8).write(to: h.home.paths.sessionFile)
        app.answer = SessionCommandReply(error: nil, status: "running until tomorrow")
        XCTAssertEqual(commandLine(["start", "3600"], app: app),
                       .init(lines: ["running until tomorrow"], status: 0))
    }
}
