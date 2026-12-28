import XCTest
@testable import Insomnia

/// S2: the menu's synchronous battery read (`refreshInstant`) must not
/// swallow a battery change that arrived before the IOKit event.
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
        reads: Reads
    ) -> (AppServices, PowerMonitor, SessionManager) {
        let monitor = PowerMonitor(reader: { reads.read() }, recheckDelay: .seconds(3600))
        let services = AppServices(
            paths: h.home.paths,
            notifier: h.notifier,
            audio: h.audio,
            processControl: h.procs,
            display: h.display,
            keyboard: h.keyboard,
            browser: BrowserThrottle(readArgs: { _ in "" }, processes: FakeBrowserProcesses(pids: [])),
            lidSimulation: nil,
            lidSimulationEnabled: false,
            powerMonitor: monitor
        )
        return (services, monitor, h.makeManager())
    }

    private func waitUntil(_ what: String, _ condition: () -> Bool) async {
        let deadline = Date().addingTimeInterval(5)
        while !condition(), Date() < deadline {
            try? await Task.sleep(for: .milliseconds(10))
        }
        XCTAssertTrue(condition(), what)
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
