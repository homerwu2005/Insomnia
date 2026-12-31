import AppKit
import SwiftUI
import XCTest
@testable import Insomnia

/// The menu bar is the eye alone; the right-click menu carries the
/// countdown, status rows and actions. These tests pin the menu's order and
/// the eye's states without a live status bar.
final class UIStatusTests: XCTestCase {
    @MainActor
    override func setUp() async throws {
        resetTestGlobals()
    }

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

    func testSleepHeldLine() {
        XCTAssertEqual(
            SleepHeldLine.line(.held),
            SleepHeldLine.Line(text: "Sleep prevention confirmed at last check", isWarning: false)
        )
        XCTAssertEqual(
            SleepHeldLine.line(.failed),
            SleepHeldLine.Line(text: "Sleep is not held \u{2014} this session is not keeping the Mac awake", isWarning: true)
        )
        XCTAssertEqual(
            SleepHeldLine.line(.unrestored),
            SleepHeldLine.Line(text: "Sleep still held with no session", isWarning: true)
        )
        XCTAssertNil(SleepHeldLine.line(.inactive))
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
        XCTAssertEqual(StatusLines.network(available: true), "Network available")
        XCTAssertEqual(StatusLines.network(available: false), "Network unavailable")
        XCTAssertNil(StatusLines.network(available: nil))
    }

    func testActionsLine() {
        XCTAssertNil(StatusLines.actions(frozenCount: 0, lastGap: nil))
        XCTAssertEqual(StatusLines.actions(frozenCount: 3, lastGap: nil),
                       "3 apps frozen")
        XCTAssertEqual(StatusLines.actions(frozenCount: 1, lastGap: 12.4),
                       "1 app frozen \u{00B7} last gap 12s")
        XCTAssertEqual(StatusLines.actions(frozenCount: 0, lastGap: nil, lowPower: true),
                       "Insomnia set Low Power Mode for battery use")
    }

    func testThrottleWarning() {
        func line(_ names: [String]) -> String? {
            let browsers = names.map { ThrottledBrowser(bundleId: "test.\($0)", name: $0) }
            return StatusMenu.items(phase: .idle, sleepStatus: .inactive, machine: nil, actions: nil,
                                    throttledBrowsers: browsers, error: nil)
                .first { $0.kind == .warning }?.title
        }
        XCTAssertNil(line([]))
        XCTAssertEqual(line(["Chrome"]), "\u{26A0} Chrome is throttled")
        XCTAssertEqual(line(["Chrome", "Arc"]), "\u{26A0} Chrome and Arc are throttled")
        XCTAssertEqual(line(["Chrome", "Arc", "Chromium"]), "\u{26A0} Chrome, Arc, and Chromium are throttled")
    }

    func testIdleMenuIsJustStartSettingsAndQuitWithNoLeadingSeparator() {
        let items = StatusMenu.items(phase: .idle, sleepStatus: .inactive, machine: nil, actions: nil,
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
            phase: .running, sleepStatus: .held, machine: "Lid: closed · 82%",
            network: "Network available", actions: "3 apps frozen",
            throttledBrowsers: [chrome], error: nil, remaining: "2h 14m"
        )
        XCTAssertEqual(items, [
            StatusMenu.Item(title: StatusMenu.countdownLine("2h 14m"), kind: .info),
            StatusMenu.Item(title: "Sleep prevention confirmed at last check", kind: .info),
            StatusMenu.Item(title: "Lid: closed · 82%", kind: .info),
            StatusMenu.Item(title: "Network available", kind: .info),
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
            phase: .idle, sleepStatus: .inactive, machine: nil, actions: nil,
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

            h.clock.now = Date(timeIntervalSince1970: 1_798_272_000) // Saturday UTC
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
        XCTAssertFalse(titles.contains("Insomnia set Low Power Mode for battery use"))

        await manager.setLowPower(true)
        XCTAssertTrue(titles.contains("Insomnia set Low Power Mode for battery use"))
        await manager.end(reason: .user)
        XCTAssertFalse(titles.contains("Insomnia set Low Power Mode for battery use"))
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

    /// The eye is rendered into a template `NSImage` for `NSStatusBarButton`,
    /// which is the only way macOS dims each display's menu bar independently.
    @MainActor
    func testEyeMarkImageIsATemplateImageInEveryState() {
        XCTAssertEqual(EyeMarkImage.progress(for: 0), 0)
        XCTAssertEqual(EyeMarkImage.progress(for: EyeMarkImage.frameCount - 1), 1)
        XCTAssertEqual(EyeMarkImage.frameIndex(for: 0), 0)
        XCTAssertEqual(EyeMarkImage.frameIndex(for: 1), EyeMarkImage.frameCount - 1)
        XCTAssertEqual(EyeMarkImage.frameIndex(for: 0.5), EyeMarkImage.frameCount / 2)

        for waiting in [false, true] {
            for reduceMotion in [false, true] {
                let frames = EyeMarkImage.FrameSet(waiting: waiting, reduceMotion: reduceMotion)
                for index in [0, EyeMarkImage.frameCount / 2, EyeMarkImage.frameCount - 1] {
                    let image = frames.image(at: index)
                    XCTAssertNotNil(image, "frame \(index) waiting=\(waiting) reduceMotion=\(reduceMotion)")
                    XCTAssertTrue(image?.isTemplate == true, "the eye must be a template image")
                    XCTAssertEqual(image?.size, NSSize(width: StatusRootView.eyeSize, height: StatusRootView.eyeSize))
                }
                XCTAssertIdentical(frames.image(at: 0), frames.image(at: 0), "frames are cached")
            }
        }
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
    var networkAvailable: Bool? = nil
    var lastGap: TimeInterval? = nil
    var frozenCount = 0
    var throttledBrowsers: [ThrottledBrowser] = []
    var relaunchProblems: [String] = []
    private(set) var relaunched: [ThrottledBrowser] = []

    func refreshOnDemand() {}
    func refreshInstant() {}
    func instantWatts() -> Double? { nil }
    func relaunchUnthrottled(_ browser: ThrottledBrowser) { relaunched.append(browser) }
}
