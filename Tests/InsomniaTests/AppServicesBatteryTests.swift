import AppKit
import XCTest
@testable import Insomnia

/// Service-level tests with simulated power, input, lid and screen events.
@MainActor
final class AppServicesBatteryTests: XCTestCase {
    private final class Reads: @unchecked Sendable {
        private let lock = NSLock()
        private var _next: (battery: BatteryStatus, charging: Bool)
        init(_ next: (battery: BatteryStatus, charging: Bool)) { _next = next }
        var next: (battery: BatteryStatus, charging: Bool) {
            get { lock.withLock { _next } }
            set { lock.withLock { _next = newValue } }
        }
        func read() -> (battery: BatteryStatus, charging: Bool) { lock.withLock { _next } }
    }

    private func makeServices(
        h: Harness,
        reads: Reads,
        silentSubscription: Bool = false,
        thermalReader: @escaping () -> ProcessInfo.ThermalState = { .nominal },
        lid: LidObserver = LidObserver(read: { .open }, register: { true }),
        locker: FakeScreenLocker = FakeScreenLocker(),
        waits: HeldLockWaits = HeldLockWaits(),
        idle: @escaping @Sendable () -> Double = { 0 },
        reassertDelay: Duration = .seconds(3600)
    ) -> (AppServices, PowerMonitor, SessionManager) {
        let monitor = PowerMonitor(reader: { reads.read() }, thermalReader: thermalReader, recheckDelay: .seconds(3600), makeSource: { _ in
            silentSubscription ? silentPowerSource() : nil
        })
        let freezer = FakeFreezer(
            apps: [RunningApp(pid: 100, bundleId: "com.example.chat", name: "Chat")],
            processes: [ProcessEntry(pid: 100, ppid: 1, startedAt: 1000)], control: h.procs
        )
        let services = AppServices(
            paths: h.home.paths,
            notifier: h.notifier,
            audio: h.audio,
            processControl: h.procs,
            display: h.display,
            keyboard: h.keyboard,
            browser: BrowserThrottle(readArgs: { _ in "" }, processes: FakeBrowserProcesses(pids: [])),
            idleSeconds: idle,
            lid: lid,
            screenLock: locker,
            freezer: freezer,
            lidSimulation: nil,
            lidSimulationEnabled: false,
            powerMonitor: monitor
        )
        let manager = h.makeManager(lockTimeout: 0.05, acquireRecoveryLock: { try await waits.acquire($0, timeout: $1) },
                                    reassertDelay: reassertDelay)
        return (services, monitor, manager)
    }

    private func waitUntil(_ what: String, _ condition: () -> Bool) async {
        let deadline = Date().addingTimeInterval(5)
        while !condition(), Date() < deadline {
            try? await Task.sleep(for: .milliseconds(10))
        }
        XCTAssertTrue(condition(), what)
    }

    private func configureLid(_ manager: SessionManager, services: AppServices) {
        manager.services = services
        manager.config.thermalRules = false
        manager.config.lowPowerOnLidClose = false
        manager.config.lockScreenOnLidClose = true
        manager.config.muteOnLidClose = true
        manager.config.freezeList = ["com.example.chat"]
    }

    func testMissedEventsUseTheSameDebounceOnPeriodicCheckAndWake() async throws {
        let h = Harness()
        defer { h.home.destroy() }
        let locker = FakeScreenLocker()
        let lid = LidObserver(read: { h.clamshell.closed == true ? .closed : .open },
                              debounce: 0.04, register: { true })
        let (services, _, m) = makeServices(h: h, reads: Reads((.percent(80), false)), lid: lid, locker: locker)
        configureLid(m, services: services)
        defer { services.stop() }
        let center = NotificationCenter()
        let observer = DisplaySleepObserver(center: center, asleepNow: { false }, onSystemWake: {
            m.systemDidWake()
        }) { m.displaysAsleepChanged($0) }
        defer { withExtendedLifetime(observer) {} }
        await m.reconcile()
        XCTAssertEqual(h.display.reads, 0, "an idle launch needs no brightness sampling")
        await m.start(duration: 3600)
        let session = try XCTUnwrap(m.session)
        h.clamshell.closed = true
        services.refreshInstant()
        XCTAssertTrue(services.status.lidClosed)
        XCTAssertEqual(locker.calls, 0, "a menu reading cannot substitute for a confirmed change")
        await services.periodicCheck(for: session)
        XCTAssertEqual(locker.calls, 0)
        h.clamshell.closed = false
        center.post(name: NSWorkspace.screensDidWakeNotification, object: nil)
        try await Task.sleep(for: .milliseconds(85))
        XCTAssertEqual(locker.calls, 0, "a wake during the flap cancels the candidate")

        // The earlier closed menu snapshot must not suppress open-lid sampling.
        h.display.brightness = 0.4
        await services.periodicCheck(for: session)
        h.clamshell.closed = true
        h.display.brightness = 0.1
        await services.periodicCheck(for: session)
        await waitUntil("missed close") { m.lidTakenAsClosed }
        XCTAssertEqual(m.state.savedDisplayBrightness, 0.4)
        XCTAssertEqual(locker.calls, 1)
        XCTAssertTrue(h.audio.muted)
        XCTAssertEqual(h.procs.stoppedNow, [100])
        await services.periodicCheck(for: session)
        center.post(name: NSWorkspace.screensDidSleepNotification, object: nil)
        h.clamshell.closed = false
        center.post(name: NSWorkspace.didWakeNotification, object: nil)
        await waitUntil("system wake without a display wake must undo the close") { !m.lidTakenAsClosed }
        XCTAssertTrue(m.displaysAsleep)
        XCTAssertFalse(h.audio.muted)
        XCTAssertTrue(h.procs.stoppedNow.isEmpty)
        XCTAssertEqual(locker.calls, 1)
        await m.end(reason: .user)

        await m.start(duration: 3600)
        h.clamshell.closed = true
        let calls = h.guardFake.calls
        await services.periodicCheck(for: session)
        try await Task.sleep(for: .milliseconds(85))
        XCTAssertEqual(h.guardFake.calls, calls)
        XCTAssertFalse(m.lidTakenAsClosed)
        XCTAssertEqual(locker.calls, 1, "a queued tick belongs to the old session")
        await m.end(reason: .user)
    }

    func testPeriodicCorrectionKeepsDisplayLossHistoryAcrossUnknownSamples() async throws {
        let h = Harness()
        defer { h.home.destroy() }
        h.clamshell.closed = true
        h.clamshell.atDesk = true
        h.display.builtInIsOnline = false
        let locker = FakeScreenLocker()
        let lid = LidObserver(read: {
            LidObserver.reading(closed: h.clamshell.closed, externalDisplay: h.clamshell.externalDisplay)
        }, debounce: 0.02, register: { true })
        let (services, _, m) = makeServices(h: h, reads: Reads((.percent(80), false)), lid: lid, locker: locker)
        configureLid(m, services: services)
        defer { services.stop() }
        await m.start(duration: 3600)
        let session = try XCTUnwrap(m.session)
        h.clamshell.atDesk = false
        h.clamshell.displayListFails = true
        await services.periodicCheck(for: session)
        XCTAssertEqual(locker.calls, 0)
        h.clamshell.displayListFails = false
        await waitUntil("unknown display list must retry") { m.lidPosition == .displayLoss }
        XCTAssertEqual(locker.calls, 1)
        h.clamshell.atDesk = true
        await services.periodicCheck(for: session)
        await waitUntil("display return should reopen at desk") { m.lidPosition == .open }
        XCTAssertFalse(h.audio.muted)
        XCTAssertEqual(locker.calls, 1)
        await m.end(reason: .user)
    }

    func testCloseDuringStartOrResumeIsDeliveredOnceAfterCommit() async throws {
        for resume in [false, true] {
            let h = Harness()
            defer { h.home.destroy() }
            var closedReads = 0
            let lid = LidObserver(read: {
                if h.clamshell.closed == true { closedReads += 1; return .closed }
                return .open
            }, debounce: 0.01, register: { true })
            let locker = FakeScreenLocker()
            let (services, _, manager) = makeServices(h: h, reads: Reads((.percent(80), false)), lid: lid, locker: locker)
            configureLid(manager, services: services)
            defer { services.stop() }
            let gate = AsyncGate()
            if resume {
                let now = h.clock.now
                try h.store.saveSession(Session(startedAt: now, endsAt: now.addingTimeInterval(3600), id: UUID()))
                h.guardFake.sleepGate = gate
            } else {
                h.backstop.armGate = gate
            }
            let start = Task {
                if resume { await manager.reconcile() }
                else { await manager.start(duration: 3600) }
            }
            await gate.waitUntilStarted()
            h.clamshell.closed = true
            lid.handleInterest()
            await waitUntil("debounce did not run during startup") { closedReads >= 2 }
            XCTAssertEqual(locker.calls, 0)
            XCTAssertFalse(services.running)
            XCTAssertTrue(h.procs.stoppedNow.isEmpty)
            await gate.open()
            await start.value
            XCTAssertEqual(locker.calls, 1)
            await waitUntil("confirmed close was lost") { manager.lidTakenAsClosed }
            XCTAssertEqual(h.procs.stoppedNow, [100])
            XCTAssertTrue(h.audio.muted)
            XCTAssertFalse(manager.countdownTimerArmed)
            let id = try XCTUnwrap(manager.session?.id)
            XCTAssertEqual(try h.store.loadState()?.lidPosition(for: id), .closed)
            h.clamshell.closed = false
            lid.handleInterest()
            await waitUntil("open did not restore") { !manager.lidTakenAsClosed }
            XCTAssertFalse(h.audio.muted)
            XCTAssertTrue(h.procs.stoppedNow.isEmpty)
            XCTAssertEqual(locker.calls, 1)
            await manager.end(reason: .user)
        }
    }

    func testCloseWhileWaitingForLockUsesOnlyThisRequestsBrightness() async throws {
        for trusted in [true, false] {
            let h = Harness()
            defer { h.home.destroy() }
            let waits = HeldLockWaits()
            let lid = LidObserver(read: { h.clamshell.closed == true ? .closed : .open },
                                  debounce: 0.01, register: { true })
            let (services, _, m) = makeServices(h: h, reads: Reads((.percent(80), false)), lid: lid, waits: waits)
            configureLid(m, services: services)
            defer { services.stop() }
            h.display.brightness = 0.8
            h.keyboard.brightness = 0.7
            await m.start(duration: 3600)
            await m.end(reason: .user)

            // A failed attempt must not supply either device's next level.
            h.display.brightness = 0.6
            h.keyboard.brightness = 0.6
            h.guardFake.throwOn = ["disablesleep 1"]
            await m.start(duration: 3600)
            XCTAssertFalse(m.isActive)
            h.guardFake.throwOn = []

            h.display.asleep = !trusted
            h.keyboard.suppressedOrDimmed = !trusted
            h.display.brightness = 0.3
            h.keyboard.brightness = 0.4
            let gate = AsyncGate()
            waits.holdNext(until: gate, then: .take)
            let start = Task { await m.start(duration: 3600) }
            await gate.waitUntilStarted()
            h.clamshell.closed = true
            h.display.brightness = 0.12
            h.keyboard.brightness = 0.15
            h.keyboard.suppressedOrDimmed = true
            await gate.open()
            await start.value
            await waitUntil("new session did not close") { m.lidTakenAsClosed }
            let journal = try XCTUnwrap(try h.store.loadState())
            XCTAssertEqual(journal.savedDisplayBrightness, trusted ? 0.3 : 0.12)
            XCTAssertEqual(journal.savedKeyboardBrightness, trusted ? 0.4 : nil,
                           "a suppressed keyboard without a fresh sample is left alone")
            h.clamshell.closed = false
            h.display.asleep = false
            h.keyboard.suppressedOrDimmed = false
            lid.handleInterest()
            await waitUntil("new session did not restore") { !m.lidTakenAsClosed }
            XCTAssertEqual(h.display.brightness, trusted ? 0.3 : 0.12)
            XCTAssertEqual(h.keyboard.brightness, trusted ? 0.4 : 0.15)
            await m.end(reason: .user)
        }
    }

    func testDelayedWriteProtectsOnlyTheAdjustedDeviceAndSeedsTheNextClose() async throws {
        for device in ["display", "keyboard", "powerd", "drift"] {
            let h = Harness()
            defer { h.home.destroy() }
            let lid = LidObserver(read: { h.clamshell.closed == true ? .closed : .open },
                                  debounce: 0.01, register: { true })
            let idle = Locked<Double>(5)
            let (services, _, m) = makeServices(h: h, reads: Reads((.percent(80), false)), lid: lid,
                                               idle: { idle.value }, reassertDelay: .milliseconds(150))
            configureLid(m, services: services)
            defer { services.stop() }
            await m.start(duration: 3600)
            h.clamshell.closed = true
            lid.handleInterest()
            await waitUntil("close") { m.lidTakenAsClosed }
            h.clamshell.closed = false
            lid.handleInterest()
            await waitUntil("open") { !m.lidTakenAsClosed }
            XCTAssertEqual(h.display.sets, [0, 0.7])
            XCTAssertEqual(h.keyboard.sets, [0, 0.5])
            idle.value = device == "powerd" ? 60 : 0
            h.display.brightness = device == "keyboard" ? 0.7 : (device == "drift" ? 0.68 : 0.3)
            h.keyboard.brightness = device == "keyboard" ? 0.2 : 0.5
            await waitUntil("second write for unchanged device") {
                device == "keyboard" ? h.display.sets.count == 3 : h.keyboard.sets.count == 3
            }
            XCTAssertEqual(h.display.brightness, device == "display" ? 0.3 : 0.7, device)
            XCTAssertEqual(h.keyboard.brightness, device == "keyboard" ? 0.2 : 0.5, device)

            h.clamshell.closed = true
            h.display.brightness = 0.1
            h.keyboard.suppressedOrDimmed = true
            h.keyboard.brightness = 0.1
            lid.handleInterest()
            await waitUntil("second close") { m.lidTakenAsClosed }
            XCTAssertEqual(m.state.savedDisplayBrightness, device == "display" ? 0.3 : 0.7, device)
            XCTAssertEqual(m.state.savedKeyboardBrightness, device == "keyboard" ? 0.2 : 0.5, device)
            await m.end(reason: .user)
        }
    }

    func testMissingReadingAtActivationRetriesWithoutAnotherLidEvent() async {
        let h = Harness()
        defer { h.home.destroy() }
        var reading: LidReading? = .open
        var reads = 0
        let lid = LidObserver(read: { reads += 1; return reading }, debounce: 0.01, register: { true })
        let locker = FakeScreenLocker()
        let (services, _, manager) = makeServices(h: h, reads: Reads((.percent(80), false)), lid: lid, locker: locker)
        configureLid(manager, services: services)
        defer { services.stop() }
        let gate = AsyncGate()
        h.guardFake.sleepGate = gate
        let start = Task { await manager.start(duration: 3600) }
        await gate.waitUntilStarted()
        let before = reads
        reading = .closed
        lid.handleInterest()
        await waitUntil("close reached confirmation") { reads >= before + 2 }
        reading = nil
        h.clamshell.closed = nil
        await gate.open()
        await start.value
        XCTAssertEqual(locker.calls, 0)
        XCTAssertFalse(manager.lidTakenAsClosed)
        h.clamshell.closed = true
        reading = .closed
        await waitUntil("observer did not retry") { manager.lidTakenAsClosed }
        XCTAssertEqual(locker.calls, 1)
        XCTAssertTrue(h.audio.muted)
        await manager.end(reason: .user)
    }

    func testUnplugDuringStartLockWaitRetainsItsCauseAndReopensAtDesk() async throws {
        let h = Harness()
        defer { h.home.destroy() }
        h.clamshell.closed = true
        h.clamshell.atDesk = true
        h.display.builtInIsOnline = false
        let waits = HeldLockWaits()
        let gate = AsyncGate()
        waits.holdNext(until: gate, then: .take)
        let lid = LidObserver(read: { h.clamshell.atDesk ? .closedAtDesk : .closed }, debounce: 0.01, register: { true })
        let locker = FakeScreenLocker()
        let (services, _, manager) = makeServices(h: h, reads: Reads((.percent(80), false)), lid: lid, locker: locker, waits: waits)
        configureLid(manager, services: services)
        defer { services.stop() }
        let start = Task { await manager.start(duration: 3600) }
        await gate.waitUntilStarted()
        h.clamshell.atDesk = false
        await gate.open()
        await start.value
        await waitUntil("unplug before registration") { manager.lidPosition == .displayLoss }
        XCTAssertEqual(locker.calls, 1)
        h.clamshell.atDesk = true
        lid.handleInterest()
        await waitUntil("return must undo the close") { !manager.lidTakenAsClosed }
        XCTAssertTrue(h.procs.stoppedNow.isEmpty)
        await manager.end(reason: .user)
    }

    func testStartupCloseIsDiscardedOnFailureOrReopenAndNeverReplayedByNextStart() async throws {
        let h = Harness()
        defer { h.home.destroy() }
        var closedReads = 0
        var registrations = 0
        let lid = LidObserver(read: {
            if h.clamshell.closed == true { closedReads += 1; return .closed }
            return .open
        }, debounce: 0.01, register: { registrations += 1; return true })
        let locker = FakeScreenLocker()
        let (services, _, manager) = makeServices(h: h, reads: Reads((.percent(80), false)), lid: lid, locker: locker)
        configureLid(manager, services: services)
        defer { services.stop() }
        for fail in [true, false] {
            h.clamshell.closed = false
            closedReads = 0
            let gate = AsyncGate()
            h.backstop.armGate = gate
            h.backstop.failArm = fail
            let start = Task { await manager.start(duration: 3600) }
            await gate.waitUntilStarted()
            h.clamshell.closed = true
            lid.handleInterest()
            await waitUntil("pending close") { closedReads >= 2 }
            if !fail { h.clamshell.closed = false } // No new notification before commit.
            await gate.open()
            await start.value
            XCTAssertEqual(services.running, !fail)
            XCTAssertEqual(locker.calls, 0)
            XCTAssertFalse(manager.lidTakenAsClosed)
            XCTAssertEqual(h.audio.mutes, 0)
        }
        XCTAssertEqual(registrations, 2)
        await manager.end(reason: .user)
        h.clamshell.closed = true
        await manager.start(duration: 3600)
        XCTAssertTrue(manager.lidTakenAsClosed)
        XCTAssertEqual(locker.calls, 0, "already closed at the request")
        await manager.end(reason: .user)
    }

    func testOpenDuringLidPowerCheckCancelsThePendingEnable() async {
        let h = Harness()
        defer { h.home.destroy() }
        let lid = LidObserver(read: { h.clamshell.closed == true ? .closed : .open }, debounce: 0.01, register: { true })
        let (services, _, manager) = makeServices(h: h, reads: Reads((.percent(80), false)), lid: lid)
        configureLid(manager, services: services)
        manager.config.lowPowerOnLidClose = true
        defer { services.stop() }
        await manager.start(duration: 3600)
        let read = AsyncGate()
        h.guardFake.modeReadGate = read
        h.clamshell.closed = true
        lid.handleInterest()
        await read.waitUntilStarted()
        h.clamshell.closed = false
        lid.handleInterest()
        await waitUntil("open was not accepted") { !services.status.lidClosed }
        await read.open()
        await waitUntil("open did not undo") { !manager.lidTakenAsClosed }
        XCTAssertFalse(h.guardFake.calls.contains("lowpowermode 1"))
        XCTAssertFalse(h.guardFake.lowPowerOn)
        await manager.end(reason: .user)
    }

    func testRecloseWhileOpenWaitsForLockNeverRestoresOrThaws() async throws {
        let h = Harness()
        defer { h.home.destroy() }
        let waits = HeldLockWaits()
        let lid = LidObserver(read: { h.clamshell.closed == true ? .closed : .open }, debounce: 0.01, register: { true })
        let locker = FakeScreenLocker()
        let (services, _, manager) = makeServices(h: h, reads: Reads((.percent(80), false)), lid: lid, locker: locker, waits: waits)
        configureLid(manager, services: services)
        defer { services.stop() }
        await manager.start(duration: 3600)
        h.clamshell.closed = true
        lid.handleInterest()
        await waitUntil("initial close") { manager.lidTakenAsClosed }
        let saved = try XCTUnwrap(try h.store.loadState())
        let open = AsyncGate()
        waits.holdNext(until: open, then: .take)
        h.clamshell.closed = false
        lid.handleInterest()
        await open.waitUntilStarted()
        let close = AsyncGate()
        waits.holdNext(until: close, then: .take)
        h.clamshell.closed = true
        lid.handleInterest()
        await waitUntil("new close must lock immediately") { locker.calls == 2 }
        await open.open()
        await close.waitUntilStarted()
        XCTAssertEqual(try h.store.loadState(), saved)
        XCTAssertFalse(manager.countdownTimerArmed)
        XCTAssertTrue(h.procs.resumed.isEmpty)
        XCTAssertTrue(h.audio.applied.isEmpty)
        XCTAssertEqual(h.display.wakes, 0)
        XCTAssertTrue(manager.lidTakenAsClosed)
        await close.open()
        await manager.waitForQueuedWork()
        h.clamshell.closed = false
        lid.handleInterest()
        await waitUntil("latest open must still restore") { !manager.lidTakenAsClosed }
        XCTAssertEqual(h.procs.resumed, [[100]])
        XCTAssertFalse(h.audio.muted)
        XCTAssertTrue(manager.countdownTimerArmed)
        await manager.end(reason: .user)
    }

    func testPowerRetriesInBothDirectionsWhileLidReplayWaitsForAReading() async throws {
        let h = Harness()
        defer { h.home.destroy() }
        var reading: LidReading? = .open
        let lid = LidObserver(read: { reading }, debounce: 0.01, register: { true })
        let reads = Reads((.percent(80), false))
        let (services, monitor, manager) = makeServices(h: h, reads: reads, lid: lid)
        manager.config.thermalRules = false
        await manager.start(duration: 3600)
        services.start(for: manager)
        defer { services.stop() }
        await settleQueuedRequests()
        reading = nil
        for charging in [false, true] {
            let lock = try XCTUnwrap(try RecoveryLock(url: h.home.paths.recoveryLock).tryAcquire())
            await manager.runExclusive("lid open") { XCTFail("recovery lock is busy") }
            await manager.setLowPower(!charging)
            lock.release()
            reads.next = (.percent(35), charging)
            monitor.refreshBattery() // Quiet snapshot. Only the retry can apply it.
            await manager.checkSleepHeld()
            await waitUntil("power retry blocked by lid") { h.guardFake.lowPowerOn == !charging }
            XCTAssertTrue(lid.waitingForSettlement)
            XCTAssertEqual(try h.store.loadState()?.lowPowerSetByUs, !charging)
        }
        reading = .open
        await waitUntil("lid replay was lost") { !lid.waitingForSettlement }
        XCTAssertEqual(h.guardFake.calls.filter { $0.hasPrefix("lowpowermode") }, ["lowpowermode 1", "lowpowermode 0"])
    }

    func testWaitingReplayCannotSwitchOnLowPowerFromAStaleClose() async throws {
        let h = Harness()
        defer { h.home.destroy() }
        h.clamshell.closed = true
        var reading: LidReading? = .closed
        let lid = LidObserver(read: { reading }, debounce: 0.01, register: { true })
        let reads = Reads((.percent(80), false))
        let (services, _, manager) = makeServices(h: h, reads: reads, lid: lid)
        manager.config.thermalRules = false
        manager.config.lowPowerOnLidClose = false
        await manager.start(duration: 3600)
        services.start(for: manager)
        defer { services.stop() }
        await settleQueuedRequests()
        XCTAssertTrue(manager.lidTakenAsClosed)
        let lock = try XCTUnwrap(try RecoveryLock(url: h.home.paths.recoveryLock).tryAcquire())
        await manager.runExclusive("lid close") { XCTFail("recovery lock is busy") }
        lock.release()
        reading = .closedDisplaysUnknown
        await manager.checkSleepHeld()
        XCTAssertTrue(lid.waitingForSettlement)

        // Two inputs queue in order. Only a battery-caused enable posts
        // this notification. An earlier lid-caused enable would be silent.
        manager.config.lowPowerOnLidClose = true
        reads.next = (.percent(35), false)
        services.refreshInstant()
        await waitUntil("battery floor never ran") { h.guardFake.lowPowerOn }
        XCTAssertTrue(h.notifier.posts.contains { $0.title == "Low Power Mode on for battery use" && $0.body.contains("35%") })
        reading = .open
        await waitUntil("a later open did not supersede the close") { !manager.lidTakenAsClosed }
        XCTAssertEqual(h.audio.mutes, 0)
        XCTAssertTrue(h.display.sets.isEmpty)
    }

    func testWaitingHeadsetDoesNotHideDisplayLossAndReturnSurvivesRelaunch() async throws {
        let h = Harness()
        defer { h.home.destroy() }
        // Left behind when an earlier session ended with the headset unplugged.
        var state = RuntimeState()
        state.savedAudioOutputs = [.init(deviceUID: "headset", name: nil, volume: 0.3, muted: false, saveID: "previous")]
        try h.store.saveState(state)
        h.clamshell.closed = true
        h.clamshell.atDesk = true
        h.display.builtInIsOnline = false
        let first = h.makeManager()
        await first.reconcile()
        await first.start(duration: 3600)
        let id = try XCTUnwrap(first.session?.id)
        var reading: LidReading? = .closedAtDesk
        let reads = Reads((.percent(80), false))
        let locker = FakeScreenLocker()
        let lid = LidObserver(read: { reading }, debounce: 0.01, register: { true })
        let (services, _, resumed) = makeServices(h: h, reads: reads, lid: lid, locker: locker)
        await resumed.reconcile()
        XCTAssertEqual(resumed.lidPosition, .open)
        resumed.config.lockScreenOnLidClose = true
        resumed.config.muteOnLidClose = true
        resumed.config.freezeList = ["com.example.chat"]
        resumed.config.lowPowerOnLidClose = false
        services.start(for: resumed)
        defer { services.stop() }
        reading = .closed
        h.clamshell.atDesk = false
        lid.handleInterest()
        await waitUntil("disconnect did not close") { resumed.lidTakenAsClosed }
        XCTAssertEqual(locker.calls, 1)
        XCTAssertTrue(h.audio.muted)
        XCTAssertEqual(h.procs.stoppedNow, [100])
        let saved = try XCTUnwrap(try h.store.loadState())
        XCTAssertEqual(saved.lidPosition(for: id), .displayLoss)
        XCTAssertEqual(saved.lidPosition(for: UUID()), .open)
        services.stop()

        // Display already reconnected when the next process registers.
        h.clamshell.atDesk = true
        let nextLid = LidObserver(read: { .closedAtDesk }, debounce: 0.01, register: { true })
        let (next, _, restored) = makeServices(h: h, reads: reads, lid: nextLid, locker: locker)
        await restored.reconcile()
        XCTAssertEqual(restored.lidPosition, .displayLoss)
        restored.config.lowPowerOnLidClose = false
        next.start(for: restored)
        defer { next.stop() }
        await waitUntil("display return did not undo close") { !restored.lidTakenAsClosed }
        XCTAssertFalse(h.audio.muted)
        XCTAssertTrue(h.procs.stoppedNow.isEmpty)
        XCTAssertTrue(restored.countdownTimerArmed)
        XCTAssertEqual(locker.calls, 1)
        let reopened = try XCTUnwrap(try h.store.loadState())
        XCTAssertEqual(reopened.lidPosition(for: id), .open)
        XCTAssertEqual(reopened.savedAudioOutputs.map(\.deviceUID), ["headset"])
    }

    func testRawMenuLidSnapshotNeverSwitchesLowPowerMode() async {
        let h = Harness()
        defer { h.home.destroy() }
        let reads = Reads((.percent(80), false))
        let (services, _, manager) = makeServices(h: h, reads: reads)
        manager.config.thermalRules = false
        manager.config.lowPowerOnLidClose = true
        await manager.start(duration: 3600)
        services.start(for: manager)
        defer { services.stop() }
        // As if the menu sampled a close the observer never confirmed.
        services.status.lidClosed = true
        services.reevaluateFloors()
        // A later, independent battery event proves the queue drained.
        reads.next = (.percent(8), false)
        services.refreshInstant()
        await waitUntil("battery end never ran") { !manager.isActive && !manager.isEnding }
        XCTAssertEqual(h.guardFake.calls, ["disablesleep 1", "disablesleep 0"])
    }

    func testSilentBatterySubscriptionCannotHideTheEndFloorFromTickOrWake() async throws {
        for wake in [false, true] {
            let h = Harness()
            defer { h.home.destroy() }
            let reads = Reads((.percent(80), false))
            let (services, monitor, m) = makeServices(h: h, reads: reads, silentSubscription: true)
            configureLid(m, services: services)
            defer { services.stop() }
            await m.start(duration: 3600)
            let session = try XCTUnwrap(m.session)
            reads.next = (.percent(6), false)
            if wake { m.systemDidWake() } else { await services.periodicCheck(for: session) }
            XCTAssertEqual(services.status.batteryPercent, 6)
            await waitUntil("missed end floor, wake=\(wake)") { !m.isActive && !m.isEnding }
            XCTAssertEqual(m.lastEndReason, .batteryFloor)
            XCTAssertEqual(h.guardFake.calls.filter { $0 == "disablesleep 0" }.count, 1)

            reads.next = (.percent(80), false)
            await m.start(duration: 3600)
            reads.next = (.percent(6), false)
            await services.periodicCheck(for: session)
            XCTAssertEqual(monitor.percent, 80, "a tick for the previous session must not sample this one")
            await m.end(reason: .user)
        }
    }

    func testSilentCriticalHeatEndsSessionOnTickOrWake() async throws {
        for wake in [false, true] {
            let h = Harness()
            defer { h.home.destroy() }
            var thermal = ProcessInfo.ThermalState.nominal
            // Exercise a plugged-in tick and a wake on battery power.
            let reads = Reads((.percent(80), !wake))
            let (services, monitor, m) = makeServices(h: h, reads: reads, silentSubscription: true,
                                                      thermalReader: { thermal })
            m.services = services
            defer { services.stop() }
            await m.start(duration: 3600)
            let session = try XCTUnwrap(m.session)
            thermal = .critical
            if wake { m.systemDidWake() } else { await services.periodicCheck(for: session) }
            XCTAssertEqual(monitor.thermalState, .critical)
            XCTAssertEqual(services.status.thermalState, .critical)
            await waitUntil("missed critical heat, wake=\(wake)") { !m.isActive && !m.isEnding }
            XCTAssertEqual(m.lastEndReason, .thermalCritical)
            XCTAssertEqual(h.guardFake.calls.filter { $0.hasPrefix("disablesleep") }, ["disablesleep 1", "disablesleep 0"])
            XCTAssertFalse(h.guardFake.sleepDisabled)
            XCTAssertNil(try h.store.loadSession())
            XCTAssertEqual(try h.store.loadState(), .clean)
        }
    }

    func testSilentThermalChangesRespectTheHoldAndRestoreLowPowerOnce() async throws {
        let h = Harness()
        defer { h.home.destroy() }
        var thermal = ProcessInfo.ThermalState.nominal
        let (services, _, m) = makeServices(h: h, reads: Reads((.percent(80), false)), thermalReader: { thermal })
        m.services = services
        defer { services.stop() }
        await m.start(duration: 3600)
        let session = try XCTUnwrap(m.session)

        thermal = .serious
        await services.periodicCheck(for: session)
        m.systemDidWake()
        await waitUntil("missed serious heat") { h.guardFake.lowPowerOn }
        thermal = .fair
        m.systemDidWake()
        XCTAssertEqual(services.status.thermalState, .fair)
        await settleQueuedRequests()
        XCTAssertTrue(h.guardFake.lowPowerOn)
        thermal = .nominal
        await services.periodicCheck(for: session)
        await waitUntil("missed cooldown") { !h.guardFake.lowPowerOn && !m.state.lowPowerSetByUs }
        XCTAssertEqual(h.guardFake.calls.filter { $0.hasPrefix("lowpowermode") }, ["lowpowermode 1", "lowpowermode 0"])
        XCTAssertTrue(m.isActive)
        await m.end(reason: .user)
    }

    func testThermalRecheckRespectsDisabledRulesAndIgnoresOldSessionTicks() async throws {
        let h = Harness()
        defer { h.home.destroy() }
        var thermal = ProcessInfo.ThermalState.nominal
        let reads = Reads((.percent(80), false))
        let (services, monitor, m) = makeServices(h: h, reads: reads, thermalReader: { thermal })
        m.services = services
        defer { services.stop() }
        await m.start(duration: 3600)
        let old = try XCTUnwrap(m.session)
        await m.end(reason: .user)
        m.config.thermalRules = false
        await m.start(duration: 3600)
        thermal = .critical
        await services.periodicCheck(for: old)
        XCTAssertEqual(monitor.thermalState, .nominal)

        reads.next = (.percent(35), false)
        m.systemDidWake()
        await waitUntil("battery rule did not run") { h.guardFake.lowPowerOn }
        XCTAssertTrue(m.isActive)
        XCTAssertEqual(monitor.thermalState, .critical)
        m.config.thermalRules = true
        await waitUntil("re-enabling protection missed the latest reading") { !m.isActive && !m.isEnding }
        XCTAssertEqual(m.lastEndReason, .thermalCritical)
    }

    func testSilentChargerChangesAreAppliedOnceAndWakeDoesNotDoubleCountAMiss() async throws {
        let h = Harness()
        defer { h.home.destroy() }
        let reads = Reads((.percent(35), true))
        let (services, monitor, m) = makeServices(h: h, reads: reads, silentSubscription: true)
        configureLid(m, services: services)
        defer { services.stop() }
        await m.start(duration: 3600)
        let session = try XCTUnwrap(m.session)
        reads.next = (.percent(35), false)
        await services.periodicCheck(for: session)
        monitor.handleBattery()
        await waitUntil("missed unplug") { h.guardFake.lowPowerOn }
        reads.next = (.percent(35), true)
        m.systemDidWake()
        monitor.handleBattery()
        await waitUntil("missed charger") { !h.guardFake.lowPowerOn }
        XCTAssertEqual(h.guardFake.calls.filter { $0.hasPrefix("lowpowermode") }, ["lowpowermode 1", "lowpowermode 0"])
        XCTAssertTrue(services.status.isCharging)

        reads.next = (.unreadable(misses: 1), false)
        await services.periodicCheck(for: session)
        m.systemDidWake()
        XCTAssertEqual(monitor.battery, .unreadable(misses: 1))
        XCTAssertTrue(m.isActive)
        monitor.handleBattery()
        await waitUntil("second miss did not end the session") { !m.isActive && !m.isEnding }
        XCTAssertEqual(m.lastEndReason, .batteryUnreadable)
    }

    /// The menu opens and sees the battery cross the low power floor before
    /// IOKit sends its event. The floor rules must apply on the new state
    /// from the synchronous read, and the later event must not repeat them.
    func testMenuRefreshBeforeIOKitEventRunsLowPowerFloorOnce() async {
        let h = Harness()
        defer { h.home.destroy() }
        let reads = Reads((.percent(80), false))
        let (services, monitor, manager) = makeServices(h: h, reads: reads)
        await manager.start(duration: 3600)
        services.start(for: manager)
        defer { services.stop() }
        await waitUntil("initial floor run never settled") { h.guardFake.calls.contains("disablesleep 1") }
        XCTAssertEqual(h.notifier.posts.count, 0)

        reads.next = (.percent(35), false)
        services.refreshInstant()
        XCTAssertEqual(services.status.batteryPercent, 35, "the menu did not read the new snapshot synchronously")

        await waitUntil("low power floor never ran") {
            h.notifier.posts.contains { $0.title == "Low Power Mode on for battery use" }
        }
        XCTAssertEqual(h.notifier.posts.map(\.title), ["Low Power Mode on for battery use"])
        XCTAssertTrue(h.notifier.posts[0].body.contains("35%"))
        XCTAssertEqual(try? h.store.loadState()?.lowPowerSetByUs, true)
        XCTAssertEqual(h.guardFake.calls.filter { $0 == "lowpowermode 1" }.count, 1)

        monitor.handleBattery()
        await settleQueuedRequests()
        XCTAssertEqual(h.notifier.posts.map(\.title), ["Low Power Mode on for battery use"], "the later IOKit event repeated the floor")
        XCTAssertEqual(h.guardFake.calls.filter { $0 == "lowpowermode 1" }.count, 1)

        await manager.end(reason: .user)
    }

    /// A battery that recovers from `.unreadable` straight to a level below
    /// `endFloor` during a menu refresh must end the session, even if no
    /// IOKit event follows.
    func testMenuRefreshFromUnreadableAppliesEndFloorOnce() async {
        let h = Harness()
        defer { h.home.destroy() }
        let reads = Reads((.unreadable(misses: 1), false))
        let (services, monitor, manager) = makeServices(h: h, reads: reads)
        await manager.start(duration: 3600)
        services.start(for: manager)
        defer { services.stop() }
        await waitUntil("initial floor run never settled") { h.guardFake.calls.contains("disablesleep 1") }
        XCTAssertTrue(manager.isActive)
        XCTAssertEqual(h.notifier.posts.count, 0)

        reads.next = (.percent(8), false)
        services.refreshInstant()
        XCTAssertEqual(services.status.batteryPercent, 8)

        // The end clears `session` before restoring sleep, so the last step
        // is the notification; waiting on `isActive` races that post.
        await waitUntil("Session ended notification never posted") {
            h.notifier.posts.contains { $0.title == "Session ended" }
        }
        XCTAssertEqual(h.notifier.posts.map(\.title), ["Session ended"])
        XCTAssertTrue(h.notifier.posts.first?.body.contains("10%") ?? false)
        XCTAssertEqual(h.guardFake.calls.last, "disablesleep 0")

        monitor.handleBattery()
        await settleQueuedRequests()
        XCTAssertEqual(h.notifier.posts.map(\.title), ["Session ended"], "the later IOKit event repeated the end")
    }

    /// `refreshInstant` also runs outside a session for the startup snapshot
    /// and the menu: it must update the hardware snapshot without ever
    /// running session rules.
    func testMenuRefreshOutsideASessionDoesNotRunFloorRules() {
        let h = Harness()
        defer { h.home.destroy() }
        let reads = Reads((.percent(8), false))
        let (services, monitor, manager) = makeServices(h: h, reads: reads)
        XCTAssertFalse(services.running)

        services.refreshInstant()

        XCTAssertEqual(services.status.batteryPercent, 8)
        XCTAssertEqual(h.notifier.posts.count, 0)
        XCTAssertEqual(h.guardFake.calls, [])
        XCTAssertFalse(manager.isActive)
        monitor.handleBattery()
        XCTAssertEqual(h.notifier.posts.count, 0)
    }
}
