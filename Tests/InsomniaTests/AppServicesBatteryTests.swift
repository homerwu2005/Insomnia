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
        lid: LidObserver = LidObserver(read: { .open }, register: { true }),
        locker: FakeScreenLocker = FakeScreenLocker()
    ) -> (AppServices, PowerMonitor, SessionManager) {
        let monitor = PowerMonitor(reader: { reads.read() }, recheckDelay: .seconds(3600), makeSource: { _ in nil })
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
            idleSeconds: { 0 },
            lid: lid,
            screenLock: locker,
            freezer: freezer,
            lidSimulation: nil,
            lidSimulationEnabled: false,
            powerMonitor: monitor
        )
        return (services, monitor, h.makeManager(lockTimeout: 0.05))
    }

    private func waitUntil(_ what: String, _ condition: () -> Bool) async {
        let deadline = Date().addingTimeInterval(5)
        while !condition(), Date() < deadline {
            try? await Task.sleep(for: .milliseconds(10))
        }
        XCTAssertTrue(condition(), what)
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
        XCTAssertTrue(h.notifier.posts.contains { $0.title == "Low Power Mode on" && $0.body.contains("35%") })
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
            h.notifier.posts.contains { $0.title == "Low Power Mode on" }
        }
        XCTAssertEqual(h.notifier.posts.map(\.title), ["Low Power Mode on"])
        XCTAssertTrue(h.notifier.posts[0].body.contains("35%"))
        XCTAssertEqual(try? h.store.loadState()?.lowPowerSetByUs, true)
        XCTAssertEqual(h.guardFake.calls.filter { $0 == "lowpowermode 1" }.count, 1)

        monitor.handleBattery()
        await settleQueuedRequests()
        XCTAssertEqual(h.notifier.posts.map(\.title), ["Low Power Mode on"], "the later IOKit event repeated the floor")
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

        await waitUntil("end floor never ran") { !manager.isActive }
        XCTAssertEqual(h.notifier.posts.map(\.title), ["Session ended"])
        XCTAssertTrue(h.notifier.posts[0].body.contains("10%"))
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
