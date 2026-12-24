import AppKit
@testable import Insomnia
import SwiftUI
import XCTest

/// What the Settings window shows: hotspot name suggestions, app names and
/// icons, and session lengths.
@MainActor
final class SettingsTests: XCTestCase {
    /// A supplied time zone injected into the manager so Workday tests do
    /// not depend on the machine's OS time zone.
    nonisolated private static let workdayZone = TimeZone(identifier: "Asia/Shanghai")!

    /// An iPhone names its hotspot with a curly apostrophe and a keyboard
    /// types a straight one; the suggestion fills in the exact name.
    func testHotspotSuggestionsMatchEitherApostrophe() {
        let known = ["Home Wi-Fi", "Avery\u{2019}s iPhone", "Avery\u{2019}s iPad"]
        XCTAssertEqual(
            HotspotSSID.suggestions(for: "avery's iph", among: known),
            ["Avery\u{2019}s iPhone"])
        XCTAssertEqual(
            HotspotSSID.suggestions(for: "Avery\u{2019}s", among: known),
            ["Avery\u{2019}s iPhone", "Avery\u{2019}s iPad"])
    }

    /// An empty field offers every joined network once, in auto-join
    /// order, without blank names; case and accents don't hide a match.
    func testHotspotSuggestionsListEachNetworkOnce() {
        let known = ["Office", "", "Café", "Office", "  "]
        XCTAssertEqual(HotspotSSID.suggestions(for: "", among: known), ["Office", "Café"])
        XCTAssertEqual(HotspotSSID.suggestions(for: " CAFE ", among: known), ["Café"])
        XCTAssertEqual(HotspotSSID.suggestions(for: "Lab", among: known), [])
    }

    /// The summary names up to three installed apps and counts the rest;
    /// a listed app this Mac doesn't have is left out.
    func testAppSummaryNamesUpToThreeInstalledApps() {
        XCTAssertEqual(RunningApps.summary(of: []), "None on this Mac")
        XCTAssertEqual(RunningApps.summary(of: ["test.insomnia.missing"]), "None on this Mac")
        // The name the system gives Finder, which is localized.
        XCTAssertEqual(
            RunningApps.summary(of: ["test.insomnia.missing", "com.apple.finder"]),
            RunningApps.displayName(for: "com.apple.finder"))
        let four = [
            "com.apple.finder", "com.apple.calculator", "com.apple.TextEdit",
            "com.apple.Preview", "test.insomnia.missing",
        ]
        XCTAssertTrue(RunningApps.summary(of: four).hasSuffix(" and 1 more"))
        XCTAssertFalse(RunningApps.isInstalled("test.insomnia.missing"))
        XCTAssertTrue(RunningApps.isInstalled("com.apple.finder"))
    }

    /// Choose… reads the picked app's bundle ID; an app that isn't
    /// installed still gets an icon.
    func testChosenAppsGiveTheirBundleIDAndEveryRowHasAnIcon() {
        let calculator = URL(fileURLWithPath: "/System/Applications/Calculator.app")
        XCTAssertEqual(RunningApps.bundleID(ofAppAt: calculator), "com.apple.calculator")
        XCTAssertNil(RunningApps.bundleID(ofAppAt: URL(fileURLWithPath: "/nonexistent.app")))
        XCTAssertNotEqual(RunningApps.icon(for: "test.insomnia.missing").size, .zero)
        XCTAssertNotEqual(RunningApps.icon(for: "com.apple.finder").size, .zero)
    }

    /// An app Launch Services hasn't seen, such as one just unzipped, has
    /// no URL for its bundle ID until Choose… registers it, so its row
    /// would be left out. Launch Services ignores apps in temporary
    /// folders, so the stand-in sits next to the test bundle, and the test
    /// unregisters it afterwards.
    func testChoosingAnAppLaunchServicesHasNotSeenListsIt() throws {
        let id = "test.insomnia.chosen.\(UUID().uuidString)"
        let app = Bundle(for: Self.self).bundleURL.deletingLastPathComponent()
            .appendingPathComponent("\(id).app")
        defer {
            let lsregister = Process()
            lsregister.executableURL = URL(
                fileURLWithPath: "/System/Library/Frameworks/CoreServices.framework/Frameworks/"
                    + "LaunchServices.framework/Support/lsregister")
            lsregister.arguments = ["-u", app.path]
            let exit = ProcessExit(lsregister)
            if (try? lsregister.run()) != nil { exit.wait() }
            try? FileManager.default.removeItem(at: app)
        }
        // Launch Services lists a bundle as an app only with an executable,
        // here named after the bundle.
        let executable = app.appendingPathComponent("Contents/MacOS/\(id)")
        try FileManager.default.createDirectory(
            at: executable.deletingLastPathComponent(), withIntermediateDirectories: true)
        try FileManager.default.copyItem(at: URL(fileURLWithPath: "/usr/bin/true"), to: executable)
        try PropertyListEncoder().encode(["CFBundleIdentifier": id])
            .write(to: app.appendingPathComponent("Contents/Info.plist"))

        XCTAssertFalse(RunningApps.isInstalled(id))
        XCTAssertEqual(RunningApps.bundleID(ofAppAt: app), id)
        XCTAssertTrue(RunningApps.isInstalled(id))
    }

    /// On a screen shorter than the form, AppKit fits the window to the
    /// screen, which it does only for a resizable window, and the form can
    /// be shorter than its rows, so it scrolls. The window keeps one width,
    /// so the longest notice wraps instead of widening it, and minimize and
    /// zoom stay dimmed.
    func testTheWindowFitsAScreenShorterThanTheForm() throws {
        let h = Harness()
        defer { h.home.destroy() }
        let manager = h.makeManager()
        manager.config.lidCloseDefaultsNotice = LidCloseDefaultsChange(
            turnedOffFreezeAll: true, turnedOnMute: true)
        let loginItem = LoginItem(
            service: FakeLoginItemService(status: .notRegistered), install: "test",
            activity: NotificationCenter())
        let window = SettingsWindow {
            SettingsView(
                manager: manager, secrets: InMemoryHotspotSecretStore(),
                locationPermission: LocationPermission(authorizationStatus: .notDetermined),
                loginItem: loginItem)
        }.make()
        // What showing it does first: the hosting controller sets the
        // window's content size limits from the form.
        window.updateConstraintsIfNeeded()
        let screen = try XCTUnwrap(NSScreen.main)
        let tall = NSRect(x: 0, y: 0, width: window.frame.width, height: screen.frame.height * 2)

        XCTAssertLessThanOrEqual(
            window.constrainFrameRect(tall, to: screen).height, screen.visibleFrame.height)
        XCTAssertLessThan(window.contentMinSize.height, screen.visibleFrame.height)
        XCTAssertEqual(window.contentMinSize.width, 490)
        XCTAssertEqual(window.contentMaxSize.width, 490)
        XCTAssertFalse(window.styleMask.contains(.miniaturizable))
        XCTAssertEqual(window.standardWindowButton(.zoomButton)?.isEnabled, false)
    }

    /// The hotspot sheet has no fixed height, so macOS can make it shorter
    /// than its rows when they would pass the bottom of the Settings window,
    /// such as a long tmux list, and the form scrolls.
    func testTheHotspotSheetCanBeShorterThanItsRows() {
        let h = Harness()
        defer { h.home.destroy() }
        let sheet = NSHostingController(
            rootView: HotspotSheet(
                manager: h.makeManager(), secrets: InMemoryHotspotSecretStore(),
                locationPermission: LocationPermission(authorizationStatus: .notDetermined)))
        let short = sheet.sizeThatFits(in: NSSize(width: 470, height: 120))
        XCTAssertLessThanOrEqual(short.height, 120)
    }

    /// The General group uses the shared Time and Run Mode pickers: Time
    /// offers the default length, and Run Mode offers Hours and Workday.
    func testTheGeneralGroupShowsTimeAndRunMode() throws {
        let h = Harness()
        defer { h.home.destroy() }
        let manager = h.makeManager()
        let titles = try popUpTitles(manager)
        XCTAssertTrue(titles.contains(SettingsView.lengthLabel(manager.config.defaultPreset)), "\(titles)")
        XCTAssertTrue(titles.contains("Hours"), "\(titles)")
        XCTAssertTrue(titles.contains("Workday"), "\(titles)")
        XCTAssertFalse(titles.contains("Pills"), "\(titles)")
        XCTAssertFalse(titles.contains("Minimal"), "\(titles)")
        XCTAssertFalse(titles.contains("Popover"), "\(titles)")
    }

    /// The double-click switch's line says what a click does with it on:
    /// double-click toggles, a plain click does nothing, right-click opens
    /// the menu.
    func testTheDoubleClickLineSaysWhatAClickDoes() {
        withLanguage(.english) {
            let line = SettingsView.doubleClickDescription
            XCTAssertTrue(line.hasPrefix("On: "), line)
            XCTAssertTrue(line.contains("double-click"), line)
            XCTAssertTrue(line.contains("Right-click opens the menu"), line)
            XCTAssertTrue(line.contains("plain single click does nothing"), line)
        }
    }

    @MainActor
    func testChangingConfigLanguageChangesLiveCopy() {
        let h = Harness()
        defer { h.home.destroy() }
        let manager = h.makeManager()
        manager.updateConfig { $0.language = .english }
        manager.updateConfig { $0.language = .chinese }
        XCTAssertEqual(L10n.language, .chinese)
        let description = SettingsView.doubleClickDescription
        XCTAssertTrue(description.hasPrefix("开启：双击启动或结束当前配置模式"), description)
        XCTAssertTrue(description.contains("左键单击不执行操作"), description)
        XCTAssertTrue(description.contains("右键打开菜单"), description)
        manager.updateConfig { $0.language = .english }
        XCTAssertEqual(L10n.language, .english)
        XCTAssertEqual(StatusMenu.endSessionTitle, "End session")
    }

    @MainActor
    func testMenuAndStaticCopyFollowLanguageSwitch() {
        let previous = L10n.language
        defer { L10n.language = previous }
        L10n.language = .chinese
        XCTAssertEqual(SessionManager.incompleteTitle, "恢复未完成")
        XCTAssertEqual(SettingsView.lengthLabel(4 * 3600), "4小时")
        XCTAssertTrue(ErrorSummary.known.contains { $0.summary == "低电量模式可能仍然开启。" })
        L10n.language = .english
        XCTAssertEqual(SessionManager.incompleteTitle, "Restore incomplete")
        XCTAssertEqual(SettingsView.lengthLabel(4 * 3600), "4 hours")
        L10n.language = .chinese
    }

    @MainActor
    private func waitUntil(_ timeout: TimeInterval = 2, _ condition: @MainActor () -> Bool) async -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if condition() { return true }
            await Task.yield()
        }
        return condition()
    }

    @MainActor
    func testWorkdayModeStartsInWindowAndStaysOnAfterTimerEnd() async throws {
        let h = Harness()
        defer { h.home.destroy() }
        let monday = Calendar(identifier: .gregorian).date(from: DateComponents(
            timeZone: Self.workdayZone, year: 2026, month: 12, day: 21, hour: 10
        ))!
        h.clock.now = monday
        let m = h.makeManager(workdayTimeZone: { Self.workdayZone })
        m.updateConfig { $0.defaultEndsWorkday = true }

        m.startWorkdayMode()
        XCTAssertTrue(m.workdayModeEnabled)
        let started = await waitUntil { m.isActive }
        XCTAssertTrue(started)
        let endsAt = try XCTUnwrap(m.session?.endsAt)
        XCTAssertEqual(endsAt, Calendar(identifier: .gregorian).date(from: DateComponents(
            timeZone: Self.workdayZone, year: 2026, month: 12, day: 21, hour: 19
        ))!)

        _ = await m.end(reason: .timer)
        XCTAssertFalse(m.isActive)
        XCTAssertTrue(m.workdayModeEnabled, "timer end closes the day, not the mode")
    }

    @MainActor
    func testWorkdayModeWaitsOutsideWindowAndOnLidOpen() async throws {
        let h = Harness()
        defer { h.home.destroy() }
        let monday = Calendar(identifier: .gregorian).date(from: DateComponents(
            timeZone: Self.workdayZone, year: 2026, month: 12, day: 21, hour: 6
        ))!
        h.clock.now = monday
        let m = h.makeManager(workdayTimeZone: { Self.workdayZone })
        m.updateConfig { $0.defaultEndsWorkday = true }

        m.startWorkdayMode()
        await settleQueuedRequests()
        XCTAssertTrue(m.workdayModeEnabled)
        XCTAssertFalse(m.isActive)

        h.clock.now = Calendar(identifier: .gregorian).date(from: DateComponents(
            timeZone: Self.workdayZone, year: 2026, month: 12, day: 21, hour: 10
        ))!
        h.workdayLidWatcher.deliver(closed: false)
        let started = await waitUntil { m.isActive }
        XCTAssertTrue(started)
    }

    @MainActor
    func testWorkdayWaitingMenuShowsEndInsteadOfStart() {
        let h = Harness()
        defer { h.home.destroy() }
        let early = Calendar(identifier: .gregorian).date(from: DateComponents(
            timeZone: Self.workdayZone, year: 2026, month: 12, day: 21, hour: 6
        ))!
        h.clock.now = early
        let m = h.makeManager(workdayTimeZone: { Self.workdayZone })
        m.updateConfig { $0.defaultEndsWorkday = true }
        let idle = StatusItemController.menuItems(manager: m, status: PlaceholderStatus())
        XCTAssertTrue(idle.contains { $0.kind == .startSession })
        XCTAssertFalse(idle.contains { $0.kind == .endSession })

        m.startWorkdayMode()
        let waiting = StatusItemController.menuItems(manager: m, status: PlaceholderStatus(), now: early)
        XCTAssertFalse(waiting.contains { $0.kind == .startSession })
        XCTAssertTrue(waiting.contains { $0.kind == .endSession })
        XCTAssertTrue(waiting.contains { $0.kind == .info && $0.title.contains("工作日") })
    }

    @MainActor
    func testManualStopAndQuitCloseWorkdayMode() async {
        let h = Harness()
        defer { h.home.destroy() }
        let m = h.makeManager()
        m.updateConfig { $0.defaultEndsWorkday = true }
        m.startWorkdayMode()
        XCTAssertTrue(m.workdayModeEnabled)
        _ = await m.end(reason: .user)
        XCTAssertFalse(m.workdayModeEnabled)
        m.startWorkdayMode()
        XCTAssertTrue(m.workdayModeEnabled)
        _ = await m.end(reason: .quit)
        XCTAssertFalse(m.workdayModeEnabled)
    }

    func testLanguageNamesAreLocalized() {
        withLanguage(.english) {
            XCTAssertEqual(SettingsView.languageName(.english), "English")
            XCTAssertEqual(SettingsView.languageName(.chinese), "简体中文")
        }
        withLanguage(.chinese) {
            XCTAssertEqual(SettingsView.languageName(.english), "English", "the app name and language name stay in English")
            XCTAssertEqual(SettingsView.languageName(.chinese), "简体中文")
        }
    }

    func testChineseMenuAndOptionCopy() {
        withLanguage(.chinese) {
            XCTAssertEqual(StatusMenu.endSessionTitle, "结束防休眠")
            XCTAssertEqual(StatusMenu.settingsTitle, "设置…")
            XCTAssertEqual(StatusMenu.quitTitle, "退出 Insomnia")
            XCTAssertEqual(StatusMenu.countdownLine("2h 14m"), "倒计时：2h 14m")
            XCTAssertEqual(L10n.tr("Run Mode"), "运行模式")
            XCTAssertEqual(L10n.tr("Time"), "时间")
            XCTAssertEqual("Done".l10n, "完成")
        }
    }

    /// The version row links to the project page and shows the Info.plist
    /// version, or a plain fallback when a `swift run` build has none.
    func testVersionRowShowsTheBuildAndLinksToTheProject() {
        withLanguage(.english) {
            XCTAssertEqual(
                SettingsView.gitHubPage.absoluteString,
                "https://github.com/homerwu2005/Insomnia")
            XCTAssertEqual(
                AppBuild(info: ["CFBundleShortVersionString": "1.2.3", "CFBundleVersion": "4"]).label,
                "1.2.3")
            XCTAssertEqual(
                AppBuild(info: [:]).label,
                "no version: this build has no Info.plist")
        }
    }

    func testTodayHourLabelIsLocal24Hour() {
        XCTAssertEqual(SettingsView.hourLabel(0), "00:00")
        XCTAssertEqual(SettingsView.hourLabel(19), "19:00")
        XCTAssertEqual(SettingsView.hourLabel(23), "23:00")
        XCTAssertEqual(SettingsView.hourLabel(24), "23:00")
    }

    /// The titles of the Settings window's menus, top to bottom. On macOS 27
    /// SwiftUI draws a form's pickers itself, with no NSPopUpButton and no
    /// Accessibility element to read in the test process, so the tests that
    /// need the titles skip there. They still run on macOS 26.
    private func popUpTitles(_ manager: SessionManager) throws -> [String] {
        let loginItem = LoginItem(
            service: FakeLoginItemService(status: .notRegistered), install: "test",
            activity: NotificationCenter())
        let window = SettingsWindow {
            SettingsView(
                manager: manager, secrets: InMemoryHotspotSecretStore(),
                locationPermission: LocationPermission(authorizationStatus: .notDetermined),
                loginItem: loginItem)
        }.make()
        // Tall enough for every row, so none is left out of the layout.
        window.setContentSize(NSSize(width: 490, height: 3000))
        window.layoutIfNeeded()
        var popUps: [NSPopUpButton] = []
        func collect(_ view: NSView) {
            if let popUp = view as? NSPopUpButton { popUps.append(popUp) }
            view.subviews.forEach(collect)
        }
        collect(try XCTUnwrap(window.contentView))
        if popUps.isEmpty, ProcessInfo.processInfo.operatingSystemVersion.majorVersion >= 27 {
            throw XCTSkip("SwiftUI on macOS 27 draws the form's pickers without NSPopUpButton")
        }
        return popUps
            .sorted { $0.convert($0.bounds, to: nil).maxY > $1.convert($1.bounds, to: nil).maxY }
            .map(\.title)
    }

    /// Session lengths read as words. The test passes an English locale, so
    /// it also passes on a Mac set to another language.
    func testSessionLengthsReadAsWords() {
        let english = Locale(identifier: "en_US_POSIX")
        XCTAssertEqual(SettingsView.lengthLabel(30 * 60, locale: english), "30 minutes")
        XCTAssertEqual(SettingsView.lengthLabel(3600, locale: english), "1 hour")
        XCTAssertEqual(SettingsView.lengthLabel(4 * 3600, locale: english), "4 hours")
        XCTAssertEqual(SettingsView.lengthLabel(3 * 86_400, locale: english), "3 days")
    }

    /// Placeholders are substituted in one pass over the template: an
    /// argument containing `%@` or `%d` is never interpreted as a template.
    func testFormatArgumentsAreNotRescanned() {
        withLanguage(.chinese) {
            XCTAssertEqual(L10n.tr("%@ and %@", "%@ injected", "%d"), "%@ injected 和 %d")
            XCTAssertEqual(L10n.tr("Battery at %d%, below the %d% floor.", 20, 40), "电量 20%，低于 40% 阈值。")
            XCTAssertEqual(L10n.tr("5 minutes left"), "剩余 5 分钟")
            XCTAssertEqual(
                L10n.tr("Sleep is restored at %@. Extend from the menu bar.", "2027-01-15 18:30"),
                "睡眠将在 2027-01-15 18:30 恢复。可从菜单栏延长。")
        }
    }

    /// The eye's tooltip and VoiceOver value follow the UI language.
    func testStatusRootCopyIsLocalized() {
        withLanguage(.chinese) {
            XCTAssertEqual(
                StatusRootView.eyeAccessibilityValue(running: false, style: .remaining, endTime: ""),
                "未运行")
            XCTAssertEqual(
                StatusRootView.eyeAccessibilityValue(running: true, style: .endTime, endTime: "18:30"),
                "结束于 18:30")
            XCTAssertEqual(
                StatusRootView.eyeAccessibilityValue(running: true, style: .remaining, endTime: ""),
                "保持唤醒")
        }
    }

    /// A visible Settings window refits when a row appears (language,
    /// Workday picker, notice), instead of keeping the initial height.
    func testTheVisibleWindowRefitsWhenRowsChange() async throws {
        let h = Harness()
        defer { h.home.destroy() }
        let manager = h.makeManager()
        let loginItem = LoginItem(
            service: FakeLoginItemService(status: .notRegistered), install: "test",
            activity: NotificationCenter())
        let window = SettingsWindow {
            SettingsView(
                manager: manager, secrets: InMemoryHotspotSecretStore(),
                locationPermission: LocationPermission(authorizationStatus: .notDetermined),
                loginItem: loginItem)
        }.make()
        window.setContentSize(NSSize(width: 490, height: 200))
        window.orderFrontRegardless()
        defer { window.orderOut(nil) }
        XCTAssertTrue(window.isVisible)

        manager.updateConfig {
            $0.lidCloseDefaultsNotice = LidCloseDefaultsChange(
                turnedOffFreezeAll: true, turnedOnMute: true)
        }
        let deadline = Date().addingTimeInterval(3)
        while Date() < deadline, window.contentLayoutRect.height <= 200 {
            try await Task.sleep(for: .milliseconds(20))
        }
        XCTAssertGreaterThan(window.contentLayoutRect.height, 200)
    }

    /// Hotspot and tmux input follows the same bounds as Config decoding, so
    /// a value accepted in Settings is never truncated on the next launch.
    func testHotspotSheetInputsMatchConfigBounds() {
        let rawSSID = "a\u{1B}[31m\u{202E}\u{200E}" + String(repeating: "x", count: Config.maxTextLength + 10)
        let ssid = HotspotSheet.boundedSSID(rawSSID)
        XCTAssertEqual(ssid.unicodeScalars.count, Config.maxTextLength)
        XCTAssertEqual(ssid.prefix(4), "a[31")
        XCTAssertFalse(ssid.unicodeScalars.contains { [0x1B, 0x202E, 0x200E].contains($0.value) })
        XCTAssertEqual(Config.boundedText(ssid, fallback: "", limit: Config.maxTextLength), ssid)

        let rawTarget = " \u{061C}\u{202E}" + String(repeating: "p", count: Config.maxIdentifierLength + 10)
        let target = HotspotSheet.boundedTmuxTarget(rawTarget)
        XCTAssertEqual(target.unicodeScalars.count, Config.maxIdentifierLength)
        XCTAssertFalse(target.unicodeScalars.contains { [0x061C, 0x202E].contains($0.value) })
        XCTAssertEqual(Config.boundedIdentifiers([target], fallback: []), [target])
    }
}
