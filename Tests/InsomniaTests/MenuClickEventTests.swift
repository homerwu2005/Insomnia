import AppKit
import XCTest
@testable import Insomnia

/// The status item has only two interactions: a right-click (or
/// Control-click) opens the contextual menu, and a plain double click starts
/// or ends the default session. A single click and an Option-click do
/// nothing. The host keeps a click's keys until the eye's tap, including a
/// macOS 27 click whose flags were lost by the time it was handled.
@MainActor
final class MenuClickEventTests: XCTestCase {
    private final class Counts {
        var instant = ContinuousClock.now
        var menus = 0
        var held: NSEvent.ModifierFlags = []
    }

    @MainActor
    private struct Rig {
        let h: Harness
        let manager: SessionManager
        let controller: StatusItemController
        let window: NSWindow
        let host: StatusHostingView
        let counts: Counts

        var middle: NSPoint { NSPoint(x: window.frame.width / 2, y: window.frame.height / 2) }

        func tearDown() {
            window.orderOut(nil)
            h.home.destroy()
        }
    }

    private func makeRig(osMajorVersion: Int = 26) async -> Rig {
        _ = NSApplication.shared
        let h = Harness()
        let manager = h.makeManager()
        manager.config.doubleClickToggles = true
        let counts = Counts()
        var presentation = TestUIPresentation.value
        presentation.popUpMenu = { _, _, _ in counts.menus += 1 }
        let controller = StatusItemController(
            manager: manager, status: PlaceholderStatus(), showSettings: {},
            clock: { h.clock.now },
            clickClock: { counts.instant },
            heldModifiers: { counts.held },
            makeStatusItem: TestStatusItem.make,
            configureStatusItem: TestStatusItem.configure,
            defaults: TestStatusItem.defaults,
            presentation: presentation
        )
        let host = controller.nativeStatusItem.button!.subviews.compactMap { $0 as? StatusHostingView }.first!
        host.removeFromSuperview()
        host.osMajorVersion = osMajorVersion
        let size = host.fittingSize
        host.frame = NSRect(origin: .zero, size: size)
        host.pointerInWindow = { _ in NSPoint(x: size.width / 2, y: size.height / 2) }
        host.buttonIsDown = { false }
        host.heldModifiers = { counts.held }
        let window = NSWindow(
            contentRect: NSRect(x: -4000, y: -4000, width: size.width, height: size.height),
            styleMask: [.borderless], backing: .buffered, defer: false
        )
        window.isReleasedWhenClosed = false
        window.contentView = host
        window.orderFrontRegardless()
        try? await Task.sleep(for: .milliseconds(100))
        return Rig(h: h, manager: manager, controller: controller, window: window, host: host, counts: counts)
    }

    private func post(_ type: NSEvent.EventType, modifiers: NSEvent.ModifierFlags = [],
                      age: TimeInterval = 0, at point: NSPoint? = nil, _ rig: Rig) {
        let event = NSEvent.mouseEvent(
            with: type, location: point ?? rig.middle, modifierFlags: modifiers,
            timestamp: ProcessInfo.processInfo.systemUptime - age,
            windowNumber: rig.window.windowNumber, context: nil,
            eventNumber: 1, clickCount: 1, pressure: type == .leftMouseUp ? 0 : 1
        )!
        NSApp.sendEvent(event)
    }

    func testRightAndControlClicksOnlyOpenTheMenu() async {
        for os in [26, 27] {
            let rig = await makeRig(osMajorVersion: os)
            post(.rightMouseDown, at: rig.middle, rig)
            post(.rightMouseUp, at: rig.middle, rig)
            post(.leftMouseDown, modifiers: .control, at: rig.middle, rig)
            post(.leftMouseUp, modifiers: .control, at: rig.middle, rig)
            XCTAssertEqual(rig.counts.menus, 2, "macOS \(os)")
            XCTAssertNil(rig.controller.sessionRequest, "macOS \(os)")
            XCTAssertFalse(rig.manager.isActive, "macOS \(os)")
            rig.tearDown()
        }
    }

    func testWallTimeChangesDoNotJoinOrSplitClicks() async {
        let rig = await makeRig()
        defer { rig.tearDown() }
        rig.controller.eyeTapped()
        rig.h.clock.advance(-3600)
        rig.counts.instant += .seconds(NSEvent.doubleClickInterval + 1)
        rig.controller.eyeTapped()
        XCTAssertNil(rig.controller.sessionRequest)
        rig.h.clock.advance(3600)
        rig.controller.eyeTapped()
        await rig.controller.sessionRequest?.value
        XCTAssertTrue(rig.manager.isActive)
        await rig.manager.end(reason: .user)
    }

    /// Two taps are one double click: the first starts the configured
    /// default, the next ends it. Both go through the same paths as the
    /// menu's Start and End.
    func testDoubleClickStartsAndStopsTheDefaultLength() async {
        let rig = await makeRig()
        rig.controller.eyeTapped()
        rig.controller.eyeTapped()
        XCTAssertNotNil(rig.controller.sessionRequest)
        await rig.controller.sessionRequest?.value
        XCTAssertTrue(rig.manager.isActive)
        XCTAssertEqual(rig.counts.menus, 0)

        rig.controller.eyeTapped()
        rig.controller.eyeTapped()
        await rig.controller.sessionRequest?.value
        XCTAssertFalse(rig.manager.isActive)
        rig.tearDown()
    }

    func testOptionClickDoesNothing() async {
        for os in [26, 27] {
            let rig = await makeRig(osMajorVersion: os)
            post(.leftMouseDown, modifiers: .option, at: rig.middle, rig)
            post(.leftMouseUp, modifiers: .option, at: rig.middle, rig)
            XCTAssertNil(rig.controller.sessionRequest, "macOS \(os)")
            XCTAssertFalse(rig.manager.isActive, "macOS \(os)")
            XCTAssertEqual(rig.counts.menus, 0, "macOS \(os)")
            rig.tearDown()
        }
    }

    /// On macOS 27 a status item's event can arrive with no flags after a
    /// stall, by which time Option is up. The host counts that as an
    /// Option-click: nothing is started.
    func testAClickHandledLateOnMacOS27DoesNothing() async {
        let rig = await makeRig(osMajorVersion: 27)
        post(.leftMouseDown, age: 0.2, at: rig.middle, rig)
        post(.leftMouseUp, age: 0.2, at: rig.middle, rig)
        XCTAssertNil(rig.controller.sessionRequest)
        XCTAssertFalse(rig.manager.isActive)
        XCTAssertEqual(rig.counts.menus, 0)
        rig.tearDown()
    }

    func testAPlainSingleClickDoesNothing() async {
        let rig = await makeRig()
        post(.leftMouseDown, at: rig.middle, rig)
        post(.leftMouseUp, at: rig.middle, rig)
        XCTAssertNil(rig.controller.sessionRequest)
        XCTAssertFalse(rig.manager.isActive)
        XCTAssertEqual(rig.counts.menus, 0)
        rig.tearDown()
    }

    func testDoubleClickTogglesOffIgnoresTheEye() async {
        let rig = await makeRig()
        rig.manager.config.doubleClickToggles = false
        rig.controller.eyeTapped()
        rig.controller.eyeTapped()
        XCTAssertNil(rig.controller.sessionRequest)
        XCTAssertFalse(rig.manager.isActive)
        rig.tearDown()
    }

    /// The eye lives in `button.image` as a template so macOS dims each
    /// display's menu bar by its own focus state, not a shared custom view.
    func testStatusItemInstallsATemplateEyeImage() async {
        let rig = await makeRig()
        let image = rig.controller.nativeStatusItem.button?.image
        XCTAssertNotNil(image)
        XCTAssertEqual(image?.isTemplate, true)
        rig.tearDown()
    }
}
