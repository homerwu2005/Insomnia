import AppKit
import SwiftUI
import XCTest
@testable import Insomnia

/// The menu bar is the eye alone; the right-click menu carries the
/// countdown, status rows and actions. These tests pin the menu's order and
/// the eye's states without a live status bar.
final class UIStatusTests: XCTestCase {
    @MainActor
    func testStatusHostUsesIntrinsicSizingAndTheEyeWidth() {
        let h = Harness()
        defer { h.home.destroy() }
        let root = StatusRootView(
            manager: h.makeManager(), onTapIcon: {}, onWidthChange: { _ in }
        )
        let host = StatusItemController.makeHostingView(root)
        XCTAssertTrue(host.sizingOptions.contains(.intrinsicContentSize))
        XCTAssertEqual(host.fittingSize.width, StatusRootView.width, accuracy: 0.001)
        XCTAssertGreaterThanOrEqual(host.fittingSize.height, StatusRootView.eyeSize)
    }

    @MainActor
    func testTheBarWidthNeverChangesWithTheSession() async {
        let h = Harness()
        defer { h.home.destroy() }
        let manager = h.makeManager()
        func width() -> CGFloat {
            StatusItemController.makeHostingView(
                StatusRootView(manager: manager, onTapIcon: {}, onWidthChange: { _ in })
            ).fittingSize.width
        }
        let idle = width()
        await manager.start(duration: 3600)
        XCTAssertEqual(width(), idle, accuracy: 0.001)
        await manager.end(reason: .user)
        XCTAssertEqual(width(), idle, accuracy: 0.001)
    }

    /// The eye opens with a live session and closes when there is none,
    /// including when the session started outside the UI.
    @MainActor
    func testTheEyeOpensWithALiveSession() {
        XCTAssertFalse(StatusRootView.eyeOpen(isRunning: false))
        XCTAssertTrue(StatusRootView.eyeOpen(isRunning: true))
    }

    @MainActor
    func testTheEyeWaitingStateIsOnlyTheArmedIdleState() {
        XCTAssertTrue(StatusRootView.workdayWaiting(workdayModeEnabled: true, isActive: false))
        XCTAssertFalse(StatusRootView.workdayWaiting(workdayModeEnabled: true, isActive: true))
        XCTAssertFalse(StatusRootView.workdayWaiting(workdayModeEnabled: false, isActive: false))
    }

    func testSleepHeldLine() {
        XCTAssertEqual(
            SleepHeldLine.line(sessionActive: true, sleepHeld: true),
            SleepHeldLine.Line(text: "Sleep held per journal \u{2014} not verified live", isWarning: false)
        )
        XCTAssertEqual(
            SleepHeldLine.line(sessionActive: true, sleepHeld: false),
            SleepHeldLine.Line(text: "Sleep is not held \u{2014} this session is not keeping the Mac awake", isWarning: true)
        )
        XCTAssertEqual(
            SleepHeldLine.line(sessionActive: false, sleepHeld: true),
            SleepHeldLine.Line(text: "Sleep still held with no session", isWarning: true)
        )
        XCTAssertNil(SleepHeldLine.line(sessionActive: false, sleepHeld: false))
    }

    func testMachineAndNetworkLines() {
        XCTAssertEqual(
            StatusLines.machine(lidClosed: true, watts: 4.12, batteryPercent: nil, isCharging: false),
            "Lid: closed \u{00B7} 4.1 W"
        )
        XCTAssertEqual(
            StatusLines.machine(lidClosed: false, watts: nil, batteryPercent: 82, isCharging: true),
            "Lid: open \u{00B7} 82% charging"
        )
        XCTAssertEqual(
            StatusLines.machine(lidClosed: true, watts: 6.04, batteryPercent: 64, isCharging: false, thermal: .serious),
            "Lid: closed \u{00B7} 6.0 W \u{00B7} 64% \u{00B7} Thermal: serious"
        )
        XCTAssertEqual(StatusLines.network(wifiSSID: "iPhone"), "Wi-Fi: iPhone")
        let hidden = WiFiStatusName.display(ssid: nil, locationAuthorized: false)
        XCTAssertEqual(StatusLines.network(wifiSSID: hidden), "Wi-Fi: on (name hidden until Location is allowed)")
        XCTAssertNil(StatusLines.network(wifiSSID: nil))
    }

    func testActionsLine() {
        XCTAssertNil(StatusLines.actions(frozenCount: 0, dockerPaused: false, lastGap: nil))
        XCTAssertEqual(StatusLines.actions(frozenCount: 3, dockerPaused: true, lastGap: nil),
                       "3 apps frozen \u{00B7} Docker paused")
        XCTAssertEqual(StatusLines.actions(frozenCount: 1, dockerPaused: false, lastGap: 12.4),
                       "1 app frozen \u{00B7} last gap 12s")
        XCTAssertEqual(StatusLines.actions(frozenCount: 0, dockerPaused: false, lastGap: nil, lowPower: true),
                       "Low Power Mode set by Insomnia")
    }

    func testThrottleWarning() {
        func line(_ names: [String]) -> String? {
            let browsers = names.map { ThrottledBrowser(bundleId: "test.\($0)", name: $0) }
            return StatusMenu.items(sessionActive: false, sleepHeld: false, machine: nil, actions: nil,
                                    throttledBrowsers: browsers, error: nil)
                .first { $0.kind == .warning }?.title
        }
        XCTAssertNil(line([]))
        XCTAssertEqual(line(["Chrome"]), "\u{26A0} Chrome is throttled")
        XCTAssertEqual(line(["Chrome", "Arc"]), "\u{26A0} Chrome and Arc are throttled")
        XCTAssertEqual(line(["Chrome", "Arc", "Chromium"]), "\u{26A0} Chrome, Arc, and Chromium are throttled")
    }

    func testIdleMenuIsJustStartSettingsAndQuitWithNoLeadingSeparator() {
        let items = StatusMenu.items(sessionActive: false, sleepHeld: false, machine: nil, actions: nil,
                                     throttledBrowsers: [], error: "")
        XCTAssertEqual(items, [
            StatusMenu.Item(title: StatusMenu.startSessionTitle, kind: .startSession),
            StatusMenu.Item(title: StatusMenu.settingsTitle, kind: .settings),
            StatusMenu.Item(title: StatusMenu.quitTitle, kind: .quit),
        ])
    }

    func testRunningMenuCarriesCountdownThenStatusThenActions() {
        let chrome = ThrottledBrowser(bundleId: "com.google.Chrome", name: "Chrome")
        let items = StatusMenu.items(
            sessionActive: true, sleepHeld: true, machine: "Lid: closed · 82%",
            network: "Wi-Fi: iPhone", actions: "3 apps frozen",
            throttledBrowsers: [chrome], error: nil, remaining: "2h 14m"
        )
        XCTAssertEqual(items, [
            StatusMenu.Item(title: StatusMenu.countdownLine("2h 14m"), kind: .info),
            StatusMenu.Item(title: "Sleep held per journal \u{2014} not verified live", kind: .info),
            StatusMenu.Item(title: "Lid: closed · 82%", kind: .info),
            StatusMenu.Item(title: "Wi-Fi: iPhone", kind: .info),
            StatusMenu.Item(title: "3 apps frozen", kind: .info),
            StatusMenu.Item(title: "\u{26A0} Chrome is throttled", kind: .warning),
            StatusMenu.Item(title: "Relaunch Chrome unthrottled", kind: .relaunchBrowser(chrome)),
            StatusMenu.Item(title: "", kind: .separator),
            StatusMenu.Item(title: StatusMenu.endSessionTitle, kind: .endSession),
            StatusMenu.Item(title: StatusMenu.settingsTitle, kind: .settings),
            StatusMenu.Item(title: StatusMenu.quitTitle, kind: .quit),
        ])
    }

    func testCountdownLineIsTheOnlyTimeLineInTheMenu() {
        XCTAssertEqual(StatusMenu.countdownLine("2h 14m"), "Countdown: 2h 14m")
        let items = StatusMenu.items(
            sessionActive: false, sleepHeld: false, machine: nil, actions: nil,
            throttledBrowsers: [], error: nil, remaining: "2h 14m"
        )
        XCTAssertFalse(items.contains { $0.title.hasPrefix("Countdown:") })
        XCTAssertTrue(items.contains { $0.kind == .startSession })
    }

    @MainActor
    func testWorkdayStatusLineAndMenuAction() {
        withLanguage(.english) {
            let h = Harness()
            defer { h.home.destroy() }
            let manager = h.makeManager()
            manager.updateConfig { $0.language = .english; $0.defaultEndsWorkday = true }
            let status = PlaceholderStatus()
            XCTAssertNil(StatusItemController.workdayStatus(manager: manager, now: h.clock.now))
            XCTAssertTrue(StatusItemController.menuItems(manager: manager, status: status)
                .contains { $0.kind == .startSession })

            manager.startWorkdayMode()
            let line = StatusItemController.workdayStatus(manager: manager, now: h.clock.now)
            let zone = manager.workdayTimeZone()
            let next = SessionMath.nextWorkdayStart(after: h.clock.now, timeZone: zone)
            XCTAssertEqual(line, "Workday on · next \(SessionMath.formatLocalDateTime(next, timeZone: zone))")
            let items = StatusItemController.menuItems(manager: manager, status: status, now: h.clock.now)
            XCTAssertTrue(items.contains { $0.kind == .info && $0.title == line })
            XCTAssertFalse(items.contains { $0.kind == .startSession })
            XCTAssertTrue(items.contains { $0.kind == .endSession })
        }
    }

    @MainActor
    func testMenuShowsInsomniasLowPowerModeAndTheThermalState() async {
        let h = Harness()
        defer { h.home.destroy() }
        let manager = h.makeManager()
        await manager.start(duration: 3600)
        let source = RecordingStatusSource()
        source.thermalState = .serious
        var titles: [String] { StatusItemController.menuItems(manager: manager, status: source).map(\.title) }
        XCTAssertTrue(titles.contains("Lid: open \u{00B7} Thermal: serious"))
        XCTAssertFalse(titles.contains("Low Power Mode set by Insomnia"))

        await manager.setLowPower(true)
        XCTAssertTrue(titles.contains("Low Power Mode set by Insomnia"))
        await manager.end(reason: .user)
        XCTAssertFalse(titles.contains("Low Power Mode set by Insomnia"))
    }

    /// The relaunch item asks first, since the browser is quit and its
    /// windows come back only through its own session restore. Cancel hands
    /// nothing on; confirming hands on the bundle id and name the item carried.
    @MainActor
    func testRelaunchAsksBeforeQuittingAndCancelDoesNothing() {
        _ = NSApplication.shared
        let h = Harness()
        defer { h.home.destroy() }
        let source = RecordingStatusSource()
        let chrome = ThrottledBrowser(bundleId: "com.google.Chrome", name: "Chrome")
        let arc = ThrottledBrowser(bundleId: "company.thebrowser.Browser", name: "Arc")
        source.throttledBrowsers = [chrome, arc]
        let asked = Locked<[String]>([])
        let answer = Locked(false)
        let controller = StatusItemController(
            manager: h.makeManager(), status: source, showSettings: {},
            confirmRelaunch: { name in
                asked.value.append(name)
                source.throttledBrowsers = []
                return answer.value
            },
            makeStatusItem: TestStatusItem.make,
            configureStatusItem: TestStatusItem.configure,
            defaults: TestStatusItem.defaults,
            presentation: TestUIPresentation.value
        )

        controller.relaunchBrowser(chrome)
        XCTAssertEqual(asked.value, ["Chrome"])
        XCTAssertEqual(source.relaunched, [])

        answer.value = true
        controller.relaunchBrowser(arc)
        XCTAssertEqual(asked.value, ["Chrome", "Arc"])
        XCTAssertEqual(source.relaunched, [arc])
    }

    func testRelaunchPromptCopy() {
        let prompt = RelaunchPrompt(browser: "Chrome")
        XCTAssertEqual(prompt.title, "Quit and relaunch Chrome?")
        XCTAssertEqual(RelaunchPrompt.confirmTitle, "Quit and relaunch")
        XCTAssertEqual(RelaunchPrompt.cancelTitle, "Cancel")
    }
}

/// A status source that records relaunch requests and reports nothing else.
@MainActor
@Observable
final class RecordingStatusSource: StatusSource {
    var lidClosed = false
    var batteryPercent: Int? = nil
    var isCharging = false
    var thermalState: ProcessInfo.ThermalState = .nominal
    var wifiSSID: String? = nil
    var lastGap: TimeInterval? = nil
    var frozenCount = 0
    var dockerPaused = false
    var throttledBrowsers: [ThrottledBrowser] = []
    var relaunchProblems: [String] = []
    var hotspotPasswordReport: HotspotPasswordReport? = nil
    private(set) var relaunched: [ThrottledBrowser] = []

    func refreshOnDemand() {}
    func refreshInstant() {}
    func instantWatts() -> Double? { nil }
    func relaunchUnthrottled(_ browser: ThrottledBrowser) { relaunched.append(browser) }
}
