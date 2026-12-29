import XCTest
@testable import Insomnia

/// Pure `StatusMenu.items` checks that need no status item. The menu's
/// other model tests live in UIStatusTests beside the status item tests;
/// these are kept apart so they can run anywhere.
@MainActor
final class StatusMenuWarningTests: XCTestCase {
    override func setUp() async throws {
        resetTestGlobals()
    }

    /// A restore that failed and a SleepDisabled bit someone else set can
    /// come out of the same reconcile. Each gets its own warning line, the
    /// error first.
    func testForeignSleepLineIsShownBesideTheLastError() {
        let items = StatusMenu.items(
            phase: .idle,
            sleepStatus: .inactive,
            machine: nil,
            actions: nil,
            throttledBrowsers: [],
            error: "could not clear low power mode: sudo: a password is required",
            foreignSleep: SessionManager.foreignSleepLine
        )
        XCTAssertEqual(items.map(\.kind), [.warning, .warning, .separator, .startSession, .settings, .quit])
        XCTAssertEqual(items[0].title, "\u{26A0} could not clear low power mode: sudo: a password is required")
        XCTAssertEqual(items[1].title, "\u{26A0} \(SessionManager.foreignSleepLine)")
    }

    func testLidWarningsSurviveJournalErrorsAndDoNotRepeat() {
        for error in ["lock failed", "journal failed"] {
            let items = StatusMenu.items(
                phase: .idle, sleepStatus: .inactive, machine: nil, actions: nil,
                throttledBrowsers: [], error: error,
                lidWarnings: ["lock failed", "monitor unavailable"])
            let warnings = items.filter { $0.kind == .warning }
            XCTAssertEqual(warnings.filter { $0.title.contains("lock failed") }.count, 1)
            XCTAssertTrue(warnings.contains { $0.title.contains("monitor unavailable") })
            XCTAssertTrue(warnings.contains { $0.title.contains(error) })
        }
    }

    func testStatusTextDropsControlCharactersAndCapsLength() {
        let raw = "wifi\u{1B}[31m\u{202E}" + String(repeating: "x", count: StatusMenu.maxTitleLength + 50)
        let cleaned = StatusMenu.displayText(raw)

        XCTAssertEqual(cleaned.count, StatusMenu.maxTitleLength)
        XCTAssertTrue(cleaned.hasPrefix("wifi[31m"), cleaned)
        XCTAssertFalse(cleaned.unicodeScalars.contains { $0.value < 0x20 || (0x7F...0x9F).contains($0.value) })
        XCTAssertEqual(StatusMenu.Item(title: raw, kind: .warning).title, cleaned)
    }

    /// Bidi isolation and marks cannot sneak into a menu row, and combining
    /// marks cannot stretch a 512-scalar cap into an arbitrarily long line.
    func testStatusTextDropsBidiMarksAndCapsScalarsNotGraphemes() {
        let raw = "a\u{200E}b\u{200F}c\u{061C}d\u{202A}"
            + String(repeating: "e\u{0301}", count: StatusMenu.maxTitleLength + 20)
        let cleaned = StatusMenu.displayText(raw)

        XCTAssertEqual(cleaned.unicodeScalars.count, StatusMenu.maxTitleLength)
        XCTAssertTrue(cleaned.hasPrefix("abcd"), cleaned)
        for scalar in cleaned.unicodeScalars {
            XCTAssertFalse([0x200E, 0x200F, 0x061C, 0x202A].contains(scalar.value))
        }
    }

    func testForeignSleepLineAloneIsAWarning() {
        let items = StatusMenu.items(
            phase: .idle,
            sleepStatus: .inactive,
            machine: nil,
            actions: nil,
            throttledBrowsers: [],
            error: nil,
            foreignSleep: SessionManager.foreignSleepLine
        )
        XCTAssertEqual(items.map(\.kind), [.warning, .separator, .startSession, .settings, .quit])
        XCTAssertEqual(items[0].title, "\u{26A0} \(SessionManager.foreignSleepLine)")
    }

    func testErrorAndForeignSleepLinesKeepTheirOrder() {
        let items = StatusMenu.items(
            phase: .idle,
            sleepStatus: .inactive,
            machine: nil,
            actions: nil,
            throttledBrowsers: [],
            error: "sudo: a password is required",
            foreignSleep: SessionManager.foreignSleepLine
        )
        XCTAssertEqual(items.map(\.kind), [.warning, .warning, .separator, .startSession, .settings, .quit])
        XCTAssertEqual(items.prefix(2).map(\.title), [
            "\u{26A0} sudo: a password is required",
            "\u{26A0} \(SessionManager.foreignSleepLine)",
        ])
    }

    func testBlankForeignSleepLineIsDropped() {
        let items = StatusMenu.items(
            phase: .idle,
            sleepStatus: .inactive,
            machine: nil,
            actions: nil,
            throttledBrowsers: [],
            error: nil,
            foreignSleep: " "
        )
        XCTAssertEqual(items.map(\.kind), [.startSession, .settings, .quit])
    }

    /// The sudo pmset left running has its own line, above an unrelated
    /// error, so its exit can remove it and leave the error in place.
    func testCommandLineIsShownAboveTheLastError() {
        let command = "`/usr/bin/sudo -n /usr/bin/pmset lowpowermode 1` (pid 4242) did not stop on SIGTERM; Insomnia holds the recovery lock and will not quit until it exits (sudo kill 4242 to stop it by hand)"
        let items = StatusMenu.items(
            phase: .idle,
            sleepStatus: .inactive,
            machine: nil,
            actions: nil,
            throttledBrowsers: [],
            error: "could not remove session.json: permission denied",
            commandRunning: command
        )
        XCTAssertEqual(items.map(\.kind), [.warning, .warning, .separator, .startSession, .settings, .quit])
        XCTAssertEqual(items[0].title, "\u{26A0} \(command)")
        XCTAssertEqual(items[1].title, "\u{26A0} could not remove session.json: permission denied")

        let afterExit = StatusMenu.items(
            phase: .idle,
            sleepStatus: .inactive,
            machine: nil,
            actions: nil,
            throttledBrowsers: [],
            error: "could not remove session.json: permission denied",
            commandRunning: nil
        )
        XCTAssertEqual(afterExit.map(\.kind), [.warning, .separator, .startSession, .settings, .quit])
        XCTAssertEqual(afterExit[0].title, "\u{26A0} could not remove session.json: permission denied")
    }

    /// The relaunch entry holds the browser itself, not just its name, so
    /// the click hands on the bundle id the menu was built with. Builds the
    /// NSMenu only; nothing is shown.
    func testTheRelaunchEntryCarriesTheBundleIDAndName() {
        let arc = ThrottledBrowser(bundleId: "company.thebrowser.Browser", name: "Arc")
        let items = StatusMenu.items(phase: .running, sleepStatus: .held, machine: nil, actions: nil, throttledBrowsers: [arc], error: nil)
        let menu = StatusMenu.menu(
            items,
            target: nil,
            endSession: #selector(NSObject.description),
            startSession: #selector(NSObject.description),
            settings: #selector(NSObject.description),
            quit: #selector(NSObject.description),
            relaunchBrowser: #selector(NSObject.description),
            stopWaitingForOutput: #selector(NSObject.description)
        )
        let entry = menu.items.first { $0.title == "Relaunch Arc unthrottled" }
        XCTAssertEqual(entry?.representedObject as? ThrottledBrowser, arc)
    }

    /// Each output device still muted from a lid close gets a warning line
    /// and a live item that carries the save the menu showed, its save ID
    /// included, so the click drops that save and no later one. Builds the
    /// NSMenu only.
    func testEachWaitingOutputHasALineAndAStopWaitingItem() {
        let headset = SavedAudioOutput(deviceUID: "usb-headset", name: "USB Headset", volume: 0.3, muted: false, saveID: "save-2")
        let unnamed = SavedAudioOutput(deviceUID: "70-8C-F2:output", name: nil, volume: 0.5, muted: false, saveID: nil)
        let items = StatusMenu.items(phase: .idle, sleepStatus: .inactive, machine: nil, actions: nil, throttledBrowsers: [], error: nil, outputsWaiting: [headset, unnamed])
        XCTAssertEqual(Array(items.prefix(4)), [
            StatusMenu.Item(title: "\u{26A0} USB Headset is still muted from a lid close; Insomnia restores it when it reconnects", kind: .warning),
            StatusMenu.Item(title: "Stop waiting for USB Headset", kind: .stopWaitingForOutput(headset)),
            StatusMenu.Item(title: "\u{26A0} 70-8C-F2:output is still muted from a lid close; Insomnia restores it when it reconnects", kind: .warning),
            StatusMenu.Item(title: "Stop waiting for 70-8C-F2:output", kind: .stopWaitingForOutput(unnamed)),
        ])
        let menu = StatusMenu.menu(
            items,
            target: nil,
            endSession: #selector(NSObject.description),
            startSession: #selector(NSObject.description),
            settings: #selector(NSObject.description),
            quit: #selector(NSObject.description),
            relaunchBrowser: #selector(NSObject.description),
            stopWaitingForOutput: #selector(NSObject.description)
        )
        let entry = menu.items.first { $0.title == "Stop waiting for USB Headset" }
        XCTAssertEqual(entry?.representedObject as? SavedAudioOutput, headset)
        XCTAssertEqual(entry?.isEnabled, true)
    }

    /// The reasons relaunches stopped short, one line per browser, follow
    /// the browser lines and come before the session error. They are shown
    /// with no throttled browser left too: a browser that quit and did not
    /// open again is in no browser line.
    func testTheRelaunchProblemsFollowTheBrowserLines() throws {
        let arc = ThrottledBrowser(bundleId: "company.thebrowser.Browser", name: "Arc")
        let problem = "Arc did not quit within 10 s, so nothing was relaunched."
        let other = "Chrome quit but could not be relaunched. Open it yourself."
        let items = StatusMenu.items(phase: .running, sleepStatus: .held, machine: nil, actions: nil, throttledBrowsers: [arc], relaunchProblems: [problem, other], error: "restore failed")
        let throttle = try XCTUnwrap(StatusLines.throttleWarning(["Arc"]))
        XCTAssertEqual(items.map(\.title).filter { $0.contains("Arc") || $0.contains("Chrome") || $0.contains("restore") }, [
            "\u{26A0} \(throttle)",
            "Relaunch Arc unthrottled",
            "\u{26A0} \(problem)",
            "\u{26A0} \(other)",
            "\u{26A0} restore failed",
        ])

        let closed = StatusMenu.items(phase: .idle, sleepStatus: .inactive, machine: nil, actions: nil, throttledBrowsers: [], relaunchProblems: [problem], error: nil)
        XCTAssertEqual(closed.filter { $0.kind == .warning }.map(\.title), ["\u{26A0} \(problem)"])
    }

    func testTheMenuShowsTheCountdownWhileASessionIsActive() {
        let items = StatusMenu.items(phase: .running, sleepStatus: .held, machine: nil, actions: nil, throttledBrowsers: [], error: nil, remaining: "2h 14m")
        XCTAssertEqual(items.map(\.kind), [.info, .info, .separator, .endSession, .settings, .quit])
        XCTAssertEqual(items[0].title, "Countdown: 2h 14m")
        XCTAssertEqual(items[1].title, "Sleep prevention confirmed at last check")
    }

    func testTheMenuHasNoCountdownLineWithoutASession() {
        let items = StatusMenu.items(phase: .idle, sleepStatus: .inactive, machine: nil, actions: nil, throttledBrowsers: [], error: nil, remaining: "2h 14m")
        XCTAssertEqual(items.map(\.kind), [.startSession, .settings, .quit])
        XCTAssertFalse(items.contains { $0.title.hasPrefix("Countdown:") })
    }

    /// The idle menu's Start and the running menu's End are both live
    /// actions, wired to the selectors the controller passes in.
    func testTheMenuWiresStartAndEndActions() {
        let idle = StatusMenu.items(phase: .idle, sleepStatus: .inactive, machine: nil, actions: nil,
                                    throttledBrowsers: [], error: nil)
        let idleMenu = StatusMenu.menu(
            idle, target: nil,
            endSession: #selector(NSObject.description),
            startSession: NSSelectorFromString("testAction"),
            settings: #selector(NSObject.description), quit: #selector(NSObject.description),
            relaunchBrowser: #selector(NSObject.description),
            stopWaitingForOutput: #selector(NSObject.description)
        )
        let start = try? XCTUnwrap(idleMenu.items.first { $0.title == StatusMenu.startSessionTitle })
        XCTAssertEqual(start?.action, NSSelectorFromString("testAction"))
        XCTAssertEqual(start?.isEnabled, true)

        let running = StatusMenu.items(phase: .running, sleepStatus: .failed, machine: nil, actions: nil,
                                       throttledBrowsers: [], error: nil)
        let runningMenu = StatusMenu.menu(
            running, target: nil,
            endSession: NSSelectorFromString("testAction"),
            startSession: #selector(NSObject.description),
            settings: #selector(NSObject.description), quit: #selector(NSObject.description),
            relaunchBrowser: #selector(NSObject.description),
            stopWaitingForOutput: #selector(NSObject.description)
        )
        let end = try? XCTUnwrap(runningMenu.items.first { $0.title == StatusMenu.endSessionTitle })
        XCTAssertEqual(end?.action, NSSelectorFromString("testAction"))
        XCTAssertEqual(end?.isEnabled, true)
    }

    /// Raw errors with paths read as one short line; the original is kept
    /// for the tooltip and the expanded row, and is not changed.
    func testKnownErrorsReadAsAShortHumanLine() {
        let sealed = "could not arm backstop: backstop.sh is not sealed in the app bundle at /Users/me/Applications/Insomnia.app/Contents/Resources/backstop.sh; run scripts/install.sh"
        XCTAssertEqual(ErrorSummary.summarize(sealed), ErrorSummary.Summary(
            short: "Couldn\u{2019}t arm the recovery backstop. Reinstall with scripts/install.sh.",
            full: sealed
        ))
        XCTAssertEqual(
            ErrorSummary.summarize("could not clear low power mode: sudo: a password is required").short,
            "Couldn\u{2019}t turn Low Power Mode back off. sudo asked for a password."
        )
        XCTAssertEqual(ErrorSummary.summarize("could not confirm backstop: fake launchd refused").short, "Couldn\u{2019}t confirm the recovery backstop.")
        // The longer of two matching prefixes wins.
        XCTAssertEqual(
            ErrorSummary.summarize("start refused, nothing changed: session.json could not be read").short,
            "Couldn\u{2019}t start: the saved session can\u{2019}t be read."
        )
    }

    /// Anything else keeps its first sentence, cut to about two lines; the
    /// full text only rides along when something was left out.
    func testUnknownErrorsKeepTheirFirstSentence() {
        XCTAssertEqual(ErrorSummary.summarize("Chrome is throttled"), ErrorSummary.Summary(short: "Chrome is throttled", full: nil))
        let two = "Arc did not quit within 10 s. Nothing was relaunched."
        XCTAssertEqual(ErrorSummary.summarize(two), ErrorSummary.Summary(short: "Arc did not quit within 10 s.", full: two))
        let long = String(repeating: "word ", count: 60)
        let summary = ErrorSummary.summarize(long)
        XCTAssertLessThanOrEqual(summary.short.count, ErrorSummary.maxLength)
        XCTAssertTrue(summary.short.hasSuffix("\u{2026}"))
        XCTAssertEqual(summary.full, long.trimmingCharacters(in: .whitespaces))
    }
}
