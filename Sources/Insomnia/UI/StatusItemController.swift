import AppKit
import SwiftUI

/// Owns the NSStatusItem and the only two menu-bar interactions: a
/// right-click (or Control-click) opens the contextual menu, and a double
/// click toggles the session. A single left click and an Option-click do
/// nothing. The item hosts just the eye, at a fixed width; the duration is
/// whichever one Settings holds (a preset, or Workday mode).
@MainActor
final class StatusItemController: NSObject {
    /// Where the item comes from and how it is presented. Production uses
    /// the real status bar; tests pass a hidden item and their own defaults.
    typealias StatusItemFactory = @MainActor () -> NSStatusItem
    typealias StatusItemConfigurator = @MainActor (NSStatusItem) -> Void

    /// The place that puts the contextual menu on screen. Production asks
    /// AppKit; tests keep the real controls but make them invisible.
    struct Presentation {
        var popUpMenu: @MainActor (NSMenu, NSEvent, NSView) -> Void = { menu, event, view in
            NSMenu.popUpContextMenu(menu, with: event, for: view)
        }
    }

    let manager: SessionManager
    let status: any StatusSource
    let reminder: ReminderScheduler
    /// Opens the settings window. Injected because the window is owned by the
    /// app delegate, which outlives any one status item.
    private let showSettings: () -> Void
    private let playSessionSound: @MainActor (SessionSoundCue) -> Void
    /// Reads the lid from the registry before a sound plays (`playCue`):
    /// true is closed, nil is no lid. Tests pass their own.
    private let readLid: @MainActor () -> Bool?
    /// Asks before a browser is quit for a relaunch; true means go ahead.
    /// Injected so tests never see the NSAlert.
    private let confirmRelaunch: @MainActor (String) -> Bool
    /// What the Workday line and the menu read the time from. Tests inject
    /// the manager's fake clock so the text does not depend on when the
    /// menu opens.
    private let clock: @Sendable () -> Date
    private let presentation: Presentation
    /// Clock, time zone, day and locale changes can move the reminder's
    /// wall-clock fire time; re-sync on each and release the observers on deinit.
    private var timeChange: TimeChangeObserver?
    /// The modifier keys held now, read beside a click's own flags
    /// (`eyeTapped`). Tests pass their own, so a run never reads the Mac's
    /// keyboard.
    private let heldModifiers: @MainActor () -> NSEvent.ModifierFlags

    private let statusItem: NSStatusItem
    /// Stable identity across the app's life.
    var nativeStatusItem: NSStatusItem { statusItem }
    /// Template frames for `button.image`, cached per waiting/reduce-motion
    /// combination. AppKit handles appearance and per-display focus dimming.
    private var eyeFrameSets: [EyeMarkImage.FrameKey: EyeMarkImage.FrameSet] = [:]
    private var eyeFrame = 0
    private var eyeFrameKey = EyeMarkImage.FrameKey(waiting: false, reduceMotion: false)
    private var eyeAnimTimer: Timer?
    private var hostingView: StatusHostingView?
    /// Time of the first plain left click, for a tap-based double-click.
    private let clickClock: () -> ContinuousClock.Instant
    private var lastPlainIconTap: ContinuousClock.Instant?
    /// The latest start or end handed to the manager.
    private(set) var sessionRequest: Task<Void, Never>?
    /// The width the status item is heading for.
    private(set) var widthTarget: CGFloat = 0
    /// How many times the width target has changed. The item is the eye
    /// alone, so this is meant to change once on install.
    private(set) var widthTargetChangeCount = 0
    /// The width the hosting view is laid out at.
    var hostWidth: CGFloat { hostingView?.frame.width ?? 0 }

    /// Autosave name so macOS remembers where the user drags the item.
    static let autosaveName = "insomnia.status"

    init(
        manager: SessionManager,
        status: any StatusSource,
        showSettings: @escaping () -> Void,
        confirmRelaunch: (@MainActor (String) -> Bool)? = nil,
        clock: @escaping @Sendable () -> Date = { Date() },
        clickClock: @escaping () -> ContinuousClock.Instant = { .now },
        heldModifiers: @escaping @MainActor () -> NSEvent.ModifierFlags = { NSEvent.modifierFlags },
        readLid: @escaping @MainActor () -> Bool? = { LidObserver.readClamshellState() },
        playSessionSound: @escaping @MainActor (SessionSoundCue) -> Void = { _ in },
        makeStatusItem: StatusItemFactory = { NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength) },
        configureStatusItem: StatusItemConfigurator = { item in
            item.autosaveName = StatusItemController.autosaveName
            item.behavior = [.terminationOnRemoval]
            item.isVisible = true
        },
        defaults: UserDefaults = .standard,
        presentation: Presentation = Presentation()
    ) {
        self.manager = manager
        self.reminder = ReminderScheduler(candidate: { [weak manager] in manager?.reminderCandidate }) {
            [weak manager] in manager?.reminderDeadline
        }
        self.heldModifiers = heldModifiers
        self.status = status
        self.showSettings = showSettings
        self.confirmRelaunch = confirmRelaunch ?? Self.askBeforeRelaunch
        self.clock = clock
        self.clickClock = clickClock
        self.playSessionSound = playSessionSound
        self.readLid = readLid
        self.presentation = presentation
        Self.seedPreferredPositionIfNeeded(defaults: defaults)
        statusItem = makeStatusItem()
        configureStatusItem(statusItem)
        super.init()
        timeChange = TimeChangeObserver { [weak self] _ in
            guard let self else { return }
            self.reminder.sync(endsAt: self.manager.reminderCandidate?.endsAt)
        }
        installHostingView()
        observeManager()
    }

    // MARK: Status item

    /// New status items are appended at the left of the existing group. On a
    /// crowded menu bar (notch Macs) that lands in the hidden overflow, so the
    /// item exists but is never seen. Seed a position near the right end the
    /// first time only; after that macOS keeps whatever the user drags to.
    static func seedPreferredPositionIfNeeded(defaults: UserDefaults = .standard) {
        let key = "NSStatusItem Preferred Position \(autosaveName)"
        guard defaults.object(forKey: key) == nil else { return }
        defaults.set(40, forKey: key)
    }

    private func installHostingView() {
        guard let button = statusItem.button else { return }
        let root = StatusRootView(
            manager: manager,
            onTapIcon: { [weak self] in self?.eyeTapped() },
            onWidthChange: { [weak self] width in self?.widthChanged(width) },
            onActivateIcon: { [weak self] in _ = self?.iconDoubleTapped() }
        )
        let host = Self.makeHostingView(root)
        host.onRightMouseDown = { [weak self] event in self?.showMenu(event: event) }
        host.heldModifiers = heldModifiers
        host.translatesAutoresizingMaskIntoConstraints = true
        // The item's length comes from the view's fitting width, never from
        // the button (whose width is the item's length): the content is laid
        // out once at its own width, anchored at the leading edge.
        host.frame = NSRect(x: 0, y: 0, width: StatusRootView.width, height: button.bounds.height)
        button.addSubview(host)
        button.title = ""
        // SwiftUI handles the clicks; the cell must not paint a highlight.
        (button.cell as? NSButtonCell)?.highlightsBy = []
        hostingView = host
        host.frame.size.width = max(widthTarget, host.fittingSize.width.rounded(.up), 24)
        widthChanged(host.fittingSize.width)
        syncEye(animated: false)
    }

    /// Renders the eye into `button.image` so AppKit applies the menu bar's
    /// appearance and per-display focus dimming to every screen's copy.
    private func syncEye(animated: Bool = true) {
        let running = manager.sessionPhase == .running
        let waiting = !running && StatusRootView.workdayWaiting(
            workdayModeEnabled: manager.workdayModeEnabled, isActive: running
        )
        let reduceMotion = NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
        let key = EyeMarkImage.FrameKey(waiting: waiting, reduceMotion: reduceMotion)
        let target = running ? EyeMarkImage.frameCount - 1 : 0
        eyeFrameKey = key
        eyeAnimTimer?.invalidate()
        eyeAnimTimer = nil
        guard animated, eyeFrame != target else {
            setEyeFrame(target)
            return
        }
        let from = CGFloat(eyeFrame) / CGFloat(EyeMarkImage.frameCount - 1)
        let to = CGFloat(target) / CGFloat(EyeMarkImage.frameCount - 1)
        let duration: TimeInterval = reduceMotion ? Motion.reducedBlinkDuration : 0.55
        let start = Date()
        eyeAnimTimer = Timer.scheduledTimer(withTimeInterval: 1.0 / 45.0, repeats: true) { [weak self] _ in
            Task { @MainActor in
                guard let self else { return }
                let t = min(Date().timeIntervalSince(start) / duration, 1)
                let eased = reduceMotion ? t : t * t * (3 - 2 * t)
                self.setEyeFrame(EyeMarkImage.frameIndex(for: from + (to - from) * eased))
                if t >= 1 {
                    self.eyeAnimTimer?.invalidate()
                    self.eyeAnimTimer = nil
                }
            }
        }
    }

    private func setEyeFrame(_ frame: Int) {
        eyeFrame = frame
        if eyeFrameSets[eyeFrameKey] == nil {
            eyeFrameSets[eyeFrameKey] = EyeMarkImage.FrameSet(
                waiting: eyeFrameKey.waiting, reduceMotion: eyeFrameKey.reduceMotion
            )
        }
        statusItem.button?.image = eyeFrameSets[eyeFrameKey]?.image(at: frame)
    }

    /// Centralizes the AppKit/SwiftUI boundary so its sizing contract can be
    /// regression-tested independently of a live menu bar.
    static func makeHostingView(_ root: StatusRootView) -> StatusHostingView {
        let host = StatusHostingView(rootView: root)
        host.sizingOptions = [.intrinsicContentSize]
        host.autoresizingMask = [.height]
        return host
    }

    private var button: NSStatusBarButton? { statusItem.button }

    /// The layout reported a width: send the item to it, once.
    private func widthChanged(_ width: CGFloat) {
        let w = max(width.rounded(.up), 24)
        if w != widthTarget {
            widthTarget = w
            widthTargetChangeCount += 1
        }
        statusItem.length = w
    }

    // MARK: Manager observation

    /// Sessions can start or end without the UI (reconcile at launch, the
    /// deadline timer, the battery floor). Keep the reminder in step with
    /// the manager; the eye observes the same session phase as the menu.
    private func observeManager() {
        withObservationTracking {
            reminder.sync(endsAt: manager.reminderCandidate?.endsAt)
            if !manager.config.doubleClickToggles { lastPlainIconTap = nil }
            _ = manager.sessionPhase
            _ = manager.workdayModeEnabled
        } onChange: { [weak self] in
            Task { @MainActor in
                guard let self else { return }
                self.observeManager()
                self.syncEye()
            }
        }
    }

    // MARK: Clicks

    /// A tap on the eye. SwiftUI calls it on the release, and the keys held
    /// by then can already be up: a person lets go of Option as they let go
    /// of the button. The click's keys are the press's and the release's
    /// flags, which the host kept, with the keys held now. Only a plain
    /// double click acts; a single click, Option-click and Control-click do
    /// nothing (Control-click is taken by the menu before it gets here).
    func eyeTapped() {
        let click = hostingView?.takeClickModifiers() ?? []
        let modifiers = click.union(heldModifiers())
        guard !modifiers.contains(.option), !modifiers.contains(.control) else {
            lastPlainIconTap = nil
            return
        }
        guard manager.config.doubleClickToggles else {
            lastPlainIconTap = nil
            return
        }
        let now = clickClock()
        if let first = lastPlainIconTap, now >= first,
           first.duration(to: now) <= .seconds(NSEvent.doubleClickInterval) {
            lastPlainIconTap = nil
            _ = iconDoubleTapped()
        } else {
            lastPlainIconTap = now
        }
    }

    /// The double click: starts the configured default mode from idle, and
    /// ends a session or Workday mode. Both go through the same paths the
    /// right-click menu uses, so a duration typed nowhere can change them.
    @discardableResult
    func iconDoubleTapped(modifiers: NSEvent.ModifierFlags = []) -> Bool {
        guard manager.config.doubleClickToggles else { return false }
        lastPlainIconTap = nil
        guard !modifiers.contains(.option), !modifiers.contains(.control) else { return false }
        if manager.launchRecoveryPending, manager.sessionPhase == .recoveryPending {
            performMenuAction(.retryRecovery)
        } else if manager.sessionPhase != .idle || manager.workdayModeEnabled {
            endSession()
        } else {
            startDefaultLength()
        }
        return true
    }

    /// A hand-edited config cannot make the manager record a session it
    /// cannot end. Settings bounds the preset, but a default start checks it
    /// once more before handing it over.
    static func canRequest(_ duration: TimeInterval) -> Bool {
        duration.isFinite && duration > 0 && duration < Double(Int.max)
    }

    /// The menu's Start and the double click share this path. Workday mode
    /// asks the manager to arm its local system time zone window; otherwise the session
    /// runs for the preset chosen in Settings.
    func startDefaultLength() {
        if manager.config.defaultEndsWorkday {
            manager.startWorkdayMode()
            return
        }
        let duration = manager.config.defaultPreset
        guard Self.canRequest(duration) else { return }
        sessionRequest = Task { @MainActor [weak self] in
            guard let self else { return }
            let started = await self.manager.tryStart(duration: duration)
            if started { self.playCue(.activated) }
        }
    }

    /// The menu's End and the double click share this path: the manager's
    /// normal end, with its restoration and retry, and the end sound only
    /// for a session that was running and is restored.
    func endSession() {
        guard manager.sessionPhase != .idle || manager.workdayModeEnabled else { return }
        sessionRequest = Task { @MainActor [weak self] in
            guard let self else { return }
            let wasActive = self.manager.isActive
            let outcome = await self.manager.end(reason: .user)
            self.playEndCue(wasActive: wasActive, outcome: outcome)
        }
    }

    // MARK: Sounds

    /// The start and end sounds (Settings, "Play a sound when you start or
    /// end a session"). Nothing plays while the displays sleep or the lid is
    /// closed either. With the switch on, this reads the lid from the
    /// registry; with no lid to read, as on a desktop, `status.lidClosed`
    /// decides.
    private func playCue(_ cue: SessionSoundCue) {
        guard manager.config.sessionSounds, !manager.displaysAsleep else { return }
        guard !(readLid() ?? status.lidClosed) else { return }
        playSessionSound(cue)
    }

    private func playEndCue(wasActive: Bool, outcome: EndOutcome) {
        guard wasActive, !manager.isActive, outcome == .restored, manager.lastEndReason == .user else { return }
        playCue(.deactivated)
    }

    // MARK: Right-click menu

    /// Secondary clicks use a contextual menu. Assigning `statusItem.menu`
    /// instead selects the regular menu-bar presentation and its material.
    private func showMenu(event: NSEvent) {
        guard let button else { return }
        showMenu(from: button, event: event)
    }

    func showMenu(from button: NSView, event: NSEvent) {
        // The lid, the battery and the watts are read right here, so the menu
        // opens on current readings. Browser results come from the last scan.
        refreshMenuStatus()
        let menu = StatusMenu.menu(
            Self.menuItems(manager: manager, status: status, now: clock()),
            target: self,
            endSession: #selector(menuEndSession),
            retryRecovery: #selector(menuRetryRecovery),
            startSession: #selector(menuStartSession),
            settings: #selector(menuOpenSettings),
            quit: #selector(menuQuit),
            relaunchBrowser: #selector(menuRelaunchBrowser(_:)),
            stopWaitingForOutput: #selector(menuStopWaitingForOutput(_:))
        )
        // Pass the original event so AppKit chooses contextual-menu chrome
        // and placement, including Control-click and mirrored menu bars.
        presentation.popUpMenu(menu, event, button)
    }

    /// Refresh the status sources before the menu opens, including the
    /// upstream recovery status that may change outside Insomnia.
    func refreshMenuStatus() {
        status.refreshInstant()
        status.refreshOnDemand()
        // An open AppKit menu blocks the main actor; this scan updates the
        // next opening if the foreign sleep setting has since been cleared.
        Task { await manager.recheckForeignSleep() }
        // A journal entry the backstop cleared takes its line with it.
        manager.recheckUnclearedEntry()
        // The time left is read now too: the redraw timer stops while the
        // lid is closed, and the menu can open then on an external display.
        manager.refreshCountdown()
    }

    func menuItems() -> [StatusMenu.Item] {
        Self.menuItems(manager: manager, status: status, now: clock())
    }

    /// Show the scheduled Workday check in the same short local format as the
    /// rest of the UI (`yyyy-MM-dd HH:mm`).
    static func workdayStatus(manager: SessionManager, now: Date) -> String? {
        let zone = manager.workdayTimeZone()
        switch manager.workdayStatus(at: now) {
        case .off: return nil
        case .starting: return L10n.tr("Workday starting")
        case .waiting: return L10n.tr("Workday waiting")
        case let .lidRetry(date):
            return L10n.tr("Workday lid state unknown · retry at %@", SessionMath.formatLocalDateTime(date, timeZone: zone))
        case let .retry(date):
            return L10n.tr("Workday start failed · retry at %@", SessionMath.formatLocalDateTime(date, timeZone: zone))
        case let .next(date):
            return L10n.tr("Workday on · next %@", SessionMath.formatLocalDateTime(date, timeZone: zone))
        }
    }

    /// The menu's lines from what the session and the status source report
    /// now. Static, so a test can check them without a status item. The
    /// countdown lives only here: while a session runs the manager's
    /// `countdownText` heads the status block, in the configured style.
    static func menuItems(
        manager: SessionManager,
        status: any StatusSource,
        now: Date = Date()
    ) -> [StatusMenu.Item] {
        let phase = manager.sessionPhase
        return StatusMenu.items(
            phase: phase,
            workdayModeEnabled: manager.workdayModeEnabled,
            workdayStatus: phase == .idle || phase == .running ? Self.workdayStatus(manager: manager, now: now) : nil,
            sleepStatus: manager.sleepHoldStatus,
            machine: StatusLines.machine(
                lidClosed: status.lidClosed,
                watts: status.instantWatts(),
                batteryPercent: status.batteryPercent,
                isCharging: status.isCharging,
                thermal: status.thermalState
            ),
            network: StatusLines.network(available: status.networkAvailable),
            actions: StatusLines.actions(
                frozenCount: status.frozenCount,
                lastGap: status.lastGap,
                lowPower: manager.effectiveState.lowPowerSetByUs
            ),
            throttledBrowsers: status.throttledBrowsers,
            relaunchProblems: status.relaunchProblems,
            error: manager.lastError,
            lidWarnings: [manager.lockSettingWarning, manager.screenLockWarning, manager.monitoringWarning].compactMap { $0 },
            commandRunning: manager.commandWarning,
            foreignSleep: manager.foreignSleepWarning,
            outputsWaiting: manager.outputsWaitingForRestore,
            lidSimulationBuild: LidSimulationBuild.isCompiledIn,
            remaining: phase == .running ? manager.countdownText : nil
        )
    }

    func stopWaitingForOutput(_ waiting: SavedAudioOutput) {
        Task { await manager.stopWaitingForOutput(waiting) }
    }

    @objc private func menuStopWaitingForOutput(_ sender: NSMenuItem) {
        guard let waiting = sender.representedObject as? SavedAudioOutput else { return }
        performMenuAction(.stopWaitingForOutput(waiting))
    }

    @objc private func menuRelaunchBrowser(_ sender: NSMenuItem) {
        guard let browser = sender.representedObject as? ThrottledBrowser else { return }
        performMenuAction(.relaunchBrowser(browser))
    }

    /// Every menu action dispatches here so a presentation change cannot
    /// bypass confirmation or recovery actions.
    func performMenuAction(_ kind: StatusMenu.Item.Kind) {
        switch kind {
        case .info, .warning, .separator:
            break
        case .startSession:
            startDefaultLength()
        case .retryRecovery:
            let ticket = manager.endTicket
            sessionRequest = Task { @MainActor [weak self] in
                guard let self, self.manager.endTicket == ticket else { return }
                let wasActive = self.manager.isActive
                if let outcome = await self.manager.retryRecovery() {
                    self.playEndCue(wasActive: wasActive, outcome: outcome)
                }
            }
        case .endSession:
            endSession()
        case .settings:
            showSettings()
        case .quit:
            NSApplication.shared.terminate(nil)
        case let .relaunchBrowser(browser):
            relaunchBrowser(browser)
        case let .stopWaitingForOutput(waiting):
            stopWaitingForOutput(waiting)
        }
    }

    /// The relaunch item: ask first, since the browser is quit and its
    /// windows come back only through its own session restore. Cancel does
    /// nothing. Confirming hands on the bundle id and name the item
    /// carried; a scan that replaced the browser list while the alert was
    /// up does not change them.
    func relaunchBrowser(_ browser: ThrottledBrowser) {
        guard confirmRelaunch(browser.name) else { return }
        status.relaunchUnthrottled(browser)
    }

    private static func askBeforeRelaunch(_ name: String) -> Bool {
        let prompt = RelaunchPrompt(browser: name)
        let alert = NSAlert()
        alert.messageText = prompt.title
        alert.informativeText = prompt.message
        alert.alertStyle = .warning
        alert.addButton(withTitle: RelaunchPrompt.confirmTitle)
        alert.addButton(withTitle: RelaunchPrompt.cancelTitle)
        // A menu bar app has no window to carry the alert; bring the app
        // forward so the alert is not behind whatever is frontmost.
        NSApp.activate(ignoringOtherApps: true)
        return alert.runModal() == .alertFirstButtonReturn
    }

    /// A menu kept open after timer expiry must not end an idle session.
    @objc func menuEndSession() {
        performMenuAction(.endSession)
    }

    @objc func menuRetryRecovery() {
        performMenuAction(.retryRecovery)
    }

    @objc func menuStartSession() {
        performMenuAction(.startSession)
    }

    @objc func menuQuit() {
        performMenuAction(.quit)
    }

    @objc func menuOpenSettings() {
        performMenuAction(.settings)
    }
}

/// The SwiftUI host covers the status bar button, so the right click has to
/// be caught here rather than on the button. Ctrl-click is the same gesture
/// on a one-button mouse. The host also keeps a left click's own flags for
/// the tap, which runs on the release when the keys held now can be up.
private struct EventBox: @unchecked Sendable {
    let event: NSEvent?
    init(_ event: NSEvent?) { self.event = event }
}

/// Holds the 60 Hz release timer so its own closure can invalidate it once
/// the view is gone, and `deinit` can invalidate it too.
private final class ReleaseWatch: @unchecked Sendable {
    private let lock = NSLock()
    private var stored: Timer?

    var timer: Timer? {
        get { lock.withLock { stored } }
        set { lock.withLock { stored = newValue } }
    }

    func invalidate() {
        let current = lock.withLock { () -> Timer? in
            let current = stored
            stored = nil
            return current
        }
        current?.invalidate()
    }
}

/// Holds the local event monitor so its closure can remove it once the view
/// is gone, even though it only captures `self` weakly.
private final class PointerMonitorBox: @unchecked Sendable {
    private let lock = NSLock()
    private var stored: Any?

    var monitor: Any? {
        get { lock.withLock { stored } }
        set { lock.withLock { stored = newValue } }
    }
}

final class StatusHostingView: NSHostingView<StatusRootView> {
    var onRightMouseDown: ((NSEvent) -> Void)?
    /// Where the pointer really is, in the window's coordinates. A test
    /// replaces it; the app reads the live pointer.
    var pointerInWindow: (NSWindow) -> NSPoint = { $0.convertPoint(fromScreen: NSEvent.mouseLocation) }
    /// Whether the left button is physically down right now.
    var buttonIsDown: () -> Bool = { NSEvent.pressedMouseButtons & 1 != 0 }
    /// The system's major version. A test replaces it.
    var osMajorVersion = ProcessInfo.processInfo.operatingSystemVersion.majorVersion
    /// The modifier keys held right now. The controller passes its own.
    var heldModifiers: @MainActor () -> NSEvent.ModifierFlags = { NSEvent.modifierFlags }
    /// How long after a press the keys held still count as its keys.
    /// A person rarely lets go of Option within 50 ms of the press.
    static let pressKeysWindow: TimeInterval = 0.05
    /// `nonisolated(unsafe)` so `deinit` can release both without running
    /// an isolated deinit (which aborts on macOS 26.2).
    nonisolated(unsafe) private var pointerMonitor: Any?
    nonisolated(unsafe) private var releaseWatch: ReleaseWatch?

    deinit {
        releaseWatch?.invalidate()
        if let monitor = pointerMonitor { NSEvent.removeMonitor(monitor) }
        pointerMonitor = nil
    }
    /// The drags and release a menu gesture still takes: those of the
    /// button of a right click's or a Control-click's press on this view,
    /// until that button's release or the next press. Empty with none
    /// underway.
    private var menuGestureTakes: [NSEvent.EventType] = []
    /// The modifier keys of a left click on this view, for the eye's tap.
    /// The tap runs on the release, when the keys held now can be up
    /// already (`StatusItemController.eyeTapped`). `pressKeys` are a left
    /// press's flags and the keys held as it is handled, until its release
    /// reaches the window, which adds its own flags and moves them to
    /// `releasedKeys`. On macOS 27 a status item's press and release reach
    /// the app with no flags at all, so there the keys held at the press are
    /// all a click has. A right press keeps `pressKeys`: the left click is
    /// still underway, and its release can still come. A Control-click and
    /// a move to another window drop both.
    private var pressKeys: NSEvent.ModifierFlags?
    private var releasedKeys: NSEvent.ModifierFlags?

    /// On macOS 27 a click on a status item reaches the app with its location
    /// at the middle of the item's window, wherever the pointer was. SwiftUI
    /// hit-tests that point, so the event has to be replaced before dispatch.
    /// The release has the same problem: the system sends the mouse-up at
    /// once, while the button is still down, so a press-and-hold never lasts.
    /// That release is held back, and sent when the button really comes up,
    /// with the pointer's movement in between sent as drags.
    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        stopWatchingRelease()
        menuGestureTakes = []
        forgetClick()
        if let monitor = pointerMonitor { NSEvent.removeMonitor(monitor) }
        pointerMonitor = nil
        guard window != nil else { return }
        let events: NSEvent.EventTypeMask = [
            .leftMouseDown, .leftMouseDragged, .leftMouseUp, .rightMouseDown, .rightMouseDragged, .rightMouseUp,
        ]
        let box = PointerMonitorBox()
        box.monitor = NSEvent.addLocalMonitorForEvents(matching: events) { [weak self] event in
            let incoming = EventBox(event)
            return MainActor.assumeIsolated {
                guard let self else {
                    if let monitor = box.monitor {
                        NSEvent.removeMonitor(monitor)
                        box.monitor = nil
                    }
                    return incoming
                }
                let event = incoming.event!
                self.notePress(event)
                if self.takesMenuGesture(event) { return EventBox(nil) }
                let handed = self.osMajorVersion >= 27 ? self.route(event) : event
                if let handed { self.noteRelease(handed) }
                return EventBox(handed)
            }.event
        }
        pointerMonitor = box.monitor
    }

    /// A right click or a Control-click opens the menu, and none of it may
    /// reach SwiftUI. SwiftUI takes a press from the window before
    /// `mouseDown` runs, so with only `mouseDown` sending a Control-click to
    /// the menu, the eye's tap still fired on the release. The press opens
    /// the menu here, before dispatch, with the event as it came, and its
    /// button's drags and release go nowhere.
    private func takesMenuGesture(_ event: NSEvent) -> Bool {
        let isPress = event.type == .leftMouseDown || event.type == .rightMouseDown
        if isPress {
            menuGestureTakes = []
        } else if menuGestureTakes.contains(event.type) {
            if event.type == .leftMouseUp || event.type == .rightMouseUp { menuGestureTakes = [] }
            return true
        }
        let keys = event.type == .leftMouseDown ? pressKeys ?? event.modifierFlags : event.modifierFlags
        guard isPress, event.type == .rightMouseDown || keys.contains(.control),
              isOnThisView(event) else { return false }
        if event.type == .leftMouseDown {
            stopWatchingRelease()
            menuGestureTakes = [.leftMouseDragged, .leftMouseUp]
            // The Control-click is the menu's, and no tap answers it.
            pressKeys = nil
        } else {
            menuGestureTakes = [.rightMouseDragged, .rightMouseUp]
        }
        onRightMouseDown?(event)
        return true
    }

    /// Whether a press lands on this view, which takes it.
    private func isOnThisView(_ event: NSEvent) -> Bool {
        guard let window, event.window === window else { return false }
        return bounds.contains(convert(event.locationInWindow, from: nil))
    }

    /// A press drops the keys of the click released before it. A left
    /// press on this view keeps its own and the keys held as it is handled
    /// (`pressKeys`); one anywhere else keeps none. A press whose keys are
    /// lost (`keysAreLost`) counts as an Option-click, which does nothing.
    private func notePress(_ event: NSEvent) {
        switch event.type {
        case .leftMouseDown:
            releasedKeys = nil
            guard isOnThisView(event) else {
                pressKeys = nil
                return
            }
            var keys = event.modifierFlags.union(heldModifiers())
            if keysAreLost(event) {
                keys.insert(.option)
                Log.info("status item: a click handled late counts as an Option-click")
            }
            pressKeys = keys
        case .rightMouseDown:
            releasedKeys = nil
        default:
            break
        }
    }

    /// A left release on its way to the window ends its press's click.
    /// On this view it keeps the keys for the tap (`releasedKeys`); off
    /// it, dragged away, no tap can come, and it keeps none.
    private func noteRelease(_ event: NSEvent) {
        guard event.type == .leftMouseUp, let keys = pressKeys else { return }
        pressKeys = nil
        releasedKeys = isOnThisView(event) ? keys.union(event.modifierFlags) : nil
    }

    /// Whether the keys of `press` are lost. On macOS 27 a press carries
    /// no keys, so the keys held as it is handled are all it has. Handled
    /// late, after a stall, they are the keys of a later moment, and
    /// Option and the button can be up by then.
    func keysAreLost(_ press: NSEvent) -> Bool {
        osMajorVersion >= 27
            && ProcessInfo.processInfo.systemUptime - press.timestamp > Self.pressKeysWindow
    }

    /// The keys of the click released last, read once by the eye's tap.
    /// None once another press has come: the tap answers no other click.
    func takeClickModifiers() -> NSEvent.ModifierFlags {
        defer { releasedKeys = nil }
        return releasedKeys ?? []
    }

    func forgetClick() {
        pressKeys = nil
        releasedKeys = nil
    }

    /// What the monitor hands on for `event`: nil holds a release back.
    /// Only the left button is relocated: a right press on this view went
    /// to the menu, and any other right event passes as it came.
    private func route(_ event: NSEvent) -> NSEvent? {
        guard let window, event.window === window,
              [.leftMouseDown, .leftMouseDragged, .leftMouseUp].contains(event.type) else { return event }
        switch event.type {
        case .leftMouseDown:
            stopWatchingRelease()
        case .leftMouseUp:
            if buttonIsDown() {
                watchRelease(like: event, in: window)
                return nil
            }
            stopWatchingRelease()
        default:
            break
        }
        return atPointer(event, in: window)
    }

    private func atPointer(_ event: NSEvent, in window: NSWindow) -> NSEvent {
        let reported = event.locationInWindow
        // Only the relayed click: it sits at the exact middle of the window.
        // An event anywhere else is accurate (macOS 26), and the pointer may
        // have moved since it was queued, so it passes through as it is.
        let middle = NSPoint(x: window.frame.width / 2, y: window.frame.height / 2)
        guard abs(reported.x - middle.x) < 1.5, abs(reported.y - middle.y) < 1.5 else { return event }
        let real = pointerInWindow(window)
        guard hypot(real.x - reported.x, real.y - reported.y) > 2 else { return event }
        return mouseEvent(event.type, at: real, like: event) ?? event
    }

    private func mouseEvent(_ type: NSEvent.EventType, at point: NSPoint, like event: NSEvent) -> NSEvent? {
        NSEvent.mouseEvent(
            with: type, location: point, modifierFlags: event.modifierFlags,
            timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: event.windowNumber, context: nil,
            eventNumber: event.eventNumber, clickCount: event.clickCount, pressure: type == .leftMouseUp ? 0 : 1
        )
    }

    /// Poll the button and the pointer until the button is really released.
    private func watchRelease(like event: NSEvent, in window: NSWindow) {
        stopWatchingRelease()
        var last = pointerInWindow(window)
        let template = EventBox(event)
        let watch = ReleaseWatch()
        watch.timer = Timer(timeInterval: 1.0 / 60, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self, let window = self.window else {
                    watch.invalidate()
                    return
                }
                let now = self.pointerInWindow(window)
                if !self.buttonIsDown() {
                    self.stopWatchingRelease()
                    if let up = self.mouseEvent(.leftMouseUp, at: now, like: template.event!) { NSApp.sendEvent(up) }
                } else if hypot(now.x - last.x, now.y - last.y) >= 1 {
                    last = now
                    if let drag = self.mouseEvent(.leftMouseDragged, at: now, like: template.event!) { NSApp.sendEvent(drag) }
                }
            }
        }
        RunLoop.main.add(watch.timer!, forMode: .common)
        releaseWatch = watch
    }

    private func stopWatchingRelease() {
        releaseWatch?.invalidate()
        releaseWatch = nil
    }

    override func mouseDown(with event: NSEvent) {
        if event.modifierFlags.contains(.control) {
            onRightMouseDown?(event)
            return
        }
        super.mouseDown(with: event)
    }

    override func rightMouseDown(with event: NSEvent) {
        releasedKeys = nil
        onRightMouseDown?(event)
    }
}

/// Renders `EyeMarkView` into template images for `NSStatusBarButton.image`.
///
/// On multi-display Macs macOS clones a status item's custom view into every
/// menu bar, sharing a single drawing across all of them. Only `button.image`
/// is drawn per menu bar with that display's own focus state and appearance,
/// so the eye must be an image to dim exactly when the system icons do.
@MainActor
enum EyeMarkImage {
    /// Discrete closed-to-open frames: enough for a smooth 17 pt blink
    /// without running `ImageRenderer` on every animation tick.
    static let frameCount = 13

    struct FrameKey: Hashable {
        let waiting: Bool
        let reduceMotion: Bool
    }

    static func progress(for frame: Int) -> CGFloat {
        CGFloat(min(max(frame, 0), frameCount - 1)) / CGFloat(frameCount - 1)
    }

    static func frameIndex(for progress: CGFloat) -> Int {
        min(max(Int((progress * CGFloat(frameCount - 1)).rounded()), 0), frameCount - 1)
    }

    /// A template image uses only its alpha channel: AppKit supplies the
    /// label colour for light/dark bars and the dimmed level for non-focused
    /// displays, matching the system's own status icons.
    static func image(progress: CGFloat, waiting: Bool, reduceMotion: Bool,
                      size: CGFloat = StatusRootView.eyeSize, scale: CGFloat = 2) -> NSImage? {
        let view = EyeMarkView(progress: progress, reduceMotion: reduceMotion, size: size, waiting: waiting)
            .environment(\.colorScheme, .light)
        let renderer = ImageRenderer(content: view)
        renderer.scale = scale
        guard let cg = renderer.cgImage else { return nil }
        let image = NSImage(cgImage: cg, size: NSSize(width: size, height: size))
        image.isTemplate = true
        return image
    }

    /// Lazily rendered frames for one waiting/reduce-motion combination.
    @MainActor
    final class FrameSet {
        let waiting: Bool
        let reduceMotion: Bool
        private var images: [NSImage?] = Array(repeating: nil, count: EyeMarkImage.frameCount)

        init(waiting: Bool, reduceMotion: Bool) {
            self.waiting = waiting
            self.reduceMotion = reduceMotion
        }

        func image(at frame: Int) -> NSImage? {
            let index = min(max(frame, 0), EyeMarkImage.frameCount - 1)
            if images[index] == nil {
                images[index] = EyeMarkImage.image(
                    progress: EyeMarkImage.progress(for: index),
                    waiting: waiting, reduceMotion: reduceMotion
                )
            }
            return images[index]
        }
    }
}
