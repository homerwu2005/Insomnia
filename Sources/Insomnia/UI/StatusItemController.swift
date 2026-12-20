import AppKit
import SwiftUI

/// Owns the NSStatusItem and drives every state change of the Compact menu
/// bar UI. The status bar button hosts a SwiftUI view with the eye alone;
/// the dropdown holds time entry, the countdown and the end control.
///
/// The status bar button hosts a SwiftUI view and the item's length is
/// written once to whatever that view fits into (`StatusWidthWriter`). A
/// click on the eye opens the arrowless AppKit panel; a right click opens
/// the contextual menu. Keyboard input never reaches a text field inside a
/// status bar window, so the dropdown installs its own key responder while
/// it is presented.
@MainActor
final class StatusItemController: NSObject {
    /// Builds the width writer over `apply` (which sets the item's length);
    /// tests inject one that records every write.
    typealias WidthWriterFactory = @MainActor (_ apply: @escaping (CGFloat) -> Void) -> StatusWidthWriter
    /// Where the item comes from and how it is presented. Production uses
    /// the real status bar; tests pass a hidden item and their own defaults.
    typealias StatusItemFactory = @MainActor () -> NSStatusItem
    typealias StatusItemConfigurator = @MainActor (NSStatusItem) -> Void

    /// The places that put UI on screen. Production uses AppKit; tests keep
    /// the real controls and their state but make them invisible.
    struct Presentation {
        var popUpMenu: @MainActor (NSMenu, NSEvent, NSView) -> Void = { menu, event, view in
            NSMenu.popUpContextMenu(menu, with: event, for: view)
        }
        var showCompactDropdown: @MainActor (CompactDropdownController, NSView) -> Void = { dropdown, anchor in
            dropdown.show(relativeTo: anchor)
        }
        /// Whether the dropdown's window counts as key. Production asks AppKit;
        /// tests can pin it because the test process cannot activate a window.
        var compactWindowIsKey: @MainActor (NSWindow?) -> Bool = { $0?.isKeyWindow == true }
    }

    let manager: SessionManager
    let status: any StatusSource
    let model = MenuBarModel()
    let compactModel = CompactMenuModel()
    let reminder = ReminderScheduler()
    /// Whether the hotspot password is readable, for the failover row;
    /// checked on each open (`recheckHotspotPassword`).
    let hotspotPassword = HotspotPasswordCheck()
    /// Where that check reads; nil leaves the failover row out.
    private let secrets: (any HotspotSecretStore)?
    /// Opens the settings window. Injected because the window is owned by the
    /// app delegate, which outlives any one status item.
    private let showSettings: () -> Void
    private let makeWidthWriter: WidthWriterFactory?
    private let playSessionSound: @MainActor (SessionSoundCue) -> Void
    /// Reads the lid from the registry before a sound plays (`playCue`):
    /// true is closed, nil is no lid. Tests pass their own.
    private let readLid: @MainActor () -> Bool?
    /// Asks before a browser is quit for a relaunch; true means go ahead.
    /// Injected so tests never see the NSAlert.
    private let confirmRelaunch: @MainActor (String) -> Bool
    /// What the projected countdown reads the time from. Tests inject the
    /// manager's fake clock so the text does not depend on when the tick
    /// happens to run.
    private let clock: @Sendable () -> Date
    private let presentation: Presentation
    /// How the dropdown moves focus between apps. Tests pass a recorder, so
    /// a run neither reads nor changes the app in front on the Mac.
    private let appFocus: CompactDropdownController.AppFocus
    /// The modifier keys held now, read beside a click's own flags
    /// (`eyeTapped`). Tests pass their own, so a run never reads the Mac's
    /// keyboard.
    private let heldModifiers: @MainActor () -> NSEvent.ModifierFlags

    private let statusItem: NSStatusItem
    /// Stable identity across the app's life.
    var nativeStatusItem: NSStatusItem { statusItem }
    private var hostingView: StatusHostingView?
    /// Time of the first plain left click, for a tap-based double-click.
    private var lastPlainIconTap: Date?
    private var widthWriter: StatusWidthWriter?
    private(set) var compactDropdown: CompactDropdownController?

    /// Keep clicks disabled through restoration even when the manager has
    /// already cleared its session. The Compact panel gets it too, since a
    /// Compact end leaves the panel's own busy flag alone.
    private var sessionEndPending = false {
        didSet {
            model.isEnding = sessionEndPending
            syncCompactEnding()
        }
    }

    /// 1 Hz redraw of the projected countdown while a start is pending, so
    /// it does not sit frozen for the seconds the recovery agent and pmset
    /// take and then jump on confirmation. The end time has nothing to tick.
    private var pendingTick: Timer?
    var pendingTickArmed: Bool { pendingTick != nil }
    /// The latest start, extend or end handed to the manager. The task
    /// finishes once its result is shown; tests wait for it.
    private(set) var sessionRequest: Task<Void, Never>?
    /// Identifies the run whose completion is allowed to touch the UI. The
    /// manager answers in order, so an older completion can land while a
    /// newer run is still pending (extend, then extend again through the
    /// countdown); it must not clear what the newer one is showing.
    private var startGeneration = 0
    /// The width the status item is heading for.
    private(set) var widthTarget: CGFloat = 0
    /// How many times the width target has changed. The layout is meant to
    /// change once on install and never again: the item is the eye alone.
    private(set) var widthTargetChangeCount = 0
    /// The width the hosting view is laid out at (the widest content it has held).
    var hostWidth: CGFloat { hostingView?.frame.width ?? 0 }

    /// Autosave name so macOS remembers where the user drags the item.
    static let autosaveName = "insomnia.status"

    init(
        manager: SessionManager,
        status: any StatusSource,
        showSettings: @escaping () -> Void,
        makeWidthWriter: WidthWriterFactory? = nil,
        confirmRelaunch: (@MainActor (String) -> Bool)? = nil,
        clock: @escaping @Sendable () -> Date = { Date() },
        secrets: (any HotspotSecretStore)? = nil,
        appFocus: CompactDropdownController.AppFocus = CompactDropdownController.AppFocus(),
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
        self.secrets = secrets
        self.appFocus = appFocus
        self.heldModifiers = heldModifiers
        self.status = status
        self.showSettings = showSettings
        self.makeWidthWriter = makeWidthWriter
        self.confirmRelaunch = confirmRelaunch ?? Self.askBeforeRelaunch
        self.clock = clock
        self.playSessionSound = playSessionSound
        self.readLid = readLid
        self.presentation = presentation
        Self.seedPreferredPositionIfNeeded(defaults: defaults)
        statusItem = makeStatusItem()
        configureStatusItem(statusItem)
        super.init()
        installHostingView()
        observeManager()
        observeCountdownStyle()
        observeDisplaySleep()
        observeEnding()
        recheckHotspotPassword()
    }

    /// Peeks at the hotspot password for the failover row, without a
    /// keychain prompt. The row stays out until the first answer.
    private func recheckHotspotPassword() {
        guard let secrets else { return }
        let ssid = manager.config.hotspotSSID
        Task { [hotspotPassword] in await hotspotPassword.refresh(ssid: ssid, peek: secrets.peek) }
    }

    // MARK: Compact dropdown

    func makeCompactDropdown() -> CompactDropdownController {
        if let compactDropdown { return compactDropdown }
        let content = CompactMenuView(
            model: compactModel, menuBar: model, manager: manager,
            onSubmit: { [weak self] in self?.compactSubmit() },
            onEnd: { [weak self] in self?.compactEnd() },
            onDismiss: { [weak self] in self?.closeCompactDropdown() },
            onContentSizeChange: { [weak self] size in self?.compactDropdown?.updateContentSize(size) },
            windowIsKey: presentation.compactWindowIsKey
        )
        let menu = CompactStatusMenu(
            manager: manager, status: status,
            performAction: { [weak self] in self?.performMenuAction($0) },
            refresh: { [weak self] in self?.refreshMenuStatus() }
        )
        let dropdown = CompactDropdownController(
            content: AnyView(content.contextMenu { menu }),
            focus: appFocus
        ) { [weak self] in
            self?.compactModel.setPresented(false)
            self?.button?.highlight(false)
        }
        compactDropdown = dropdown
        return dropdown
    }

    func closeCompactDropdown(returnFocus: Bool = true) {
        compactDropdown?.close(returnFocus: returnFocus)
        compactModel.setPresented(false)
        button?.highlight(false)
    }

    func compactSubmit() {
        guard !compactModel.isBusy, !compactModel.isEnding, model.phase != .starting else { return }
        let mode: MenuBarModel.Mode = manager.isActive ? .extend : .start
        if mode == .start, compactModel.entry.submittedTotal == nil, manager.config.defaultEndsWorkday {
            manager.startWorkdayMode()
            return
        }
        switch MenuBarModel.commitAction(
            mode: mode,
            typed: compactModel.entry.submittedTotal,
            defaultPreset: defaultDuration
        ) {
        case let .run(duration):
            compactModel.error = nil
            model.input = compactModel.entry.input
            model.keptRequest = compactModel.entry.keptRequest
            run(mode: mode, duration: duration)
        case .reject:
            compactModel.entry.rejectBounce += 1
        }
    }

    func compactEnd() {
        guard compactModel.endIsEnabled else { return }
        endPresentedSession()
    }

    /// The panel shows every end, not only one this controller asked for:
    /// the timer's, a floor's or `--session end`'s, and one the manager
    /// left to its retry after it cleared the session.
    private func observeEnding() {
        withObservationTracking {
            _ = manager.isEnding
            _ = manager.endIsWaiting
        } onChange: { [weak self] in
            Task { @MainActor in self?.observeEnding() }
        }
        syncCompactEnding()
    }

    /// `model.isEnding` mirrors `sessionEndPending`, set before this runs.
    private func syncCompactEnding() {
        compactModel.isEnding = model.endUnderway(manager)
        compactModel.endCanBeRetried = model.endCanBeRetried(manager)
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
        let apply: (CGFloat) -> Void = { [weak statusItem] width in statusItem?.length = width }
        widthWriter = makeWidthWriter?(apply) ?? StatusWidthWriter(apply: apply)
        if let widthWriter {
            model.widthMotion = StatusItemWidthMotion(writer: widthWriter)
        }
        let root = StatusRootView(
            model: model,
            manager: manager,
            onTapIcon: { [weak self] in self?.eyeTapped() },
            onWidthChange: { [weak self] width in self?.widthChanged(width) },
            onActivateIcon: { [weak self] in self?.eyeActivated() }
        )
        let host = Self.makeHostingView(root)
        host.onRightMouseDown = { [weak self] event in self?.showMenu(event: event) }
        host.heldModifiers = heldModifiers
        host.translatesAutoresizingMaskIntoConstraints = true
        // The height follows the button; the width is set from the layout
        // (`retargetWidth`) and never from the button, whose width is the
        // item's length: the content is laid out once at its own width,
        // anchored at the leading edge.
        host.frame = NSRect(x: 0, y: 0, width: 0, height: button.bounds.height)
        button.addSubview(host)
        button.title = ""
        button.image = nil
        // SwiftUI handles the clicks; the cell must not paint a highlight.
        (button.cell as? NSButtonCell)?.highlightsBy = []
        hostingView = host
        // The layout may already have reported through `onGeometryChange`
        // while the host was measured above, before `hostingView` was set,
        // in which case `retargetWidth` treats the fitting width as a
        // repeat and never grows the frame: size the host here.
        host.frame.size.width = max(widthTarget, host.fittingSize.width.rounded(.up), 24)
        widthChanged(host.fittingSize.width)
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

    /// The layout reported a new width: send the item to it.
    private func widthChanged(_ width: CGFloat) {
        let w = max(width.rounded(.up), 24)
        if w != widthTarget {
            widthTarget = w
            widthTargetChangeCount += 1
            if let host = hostingView, host.frame.width < w {
                host.frame.size.width = w
            }
        }
        model.widthMotion?.retarget(w, reduceMotion: reduceMotion)
    }

    private var reduceMotion: Bool { Motion.reduceMotion }

    // MARK: Manager observation

    /// Sessions can start or end without the UI (reconcile at launch, the
    /// deadline timer, the battery floor). Keep the phase and the reminder
    /// in step with the manager.
    private func observeManager() {
        withObservationTracking {
            _ = manager.session
        } onChange: { [weak self] in
            Task { @MainActor in
                guard let self else { return }
                self.managerChanged()
                self.observeManager()
            }
        }
        managerChanged()
    }

    /// Settings can change the countdown style while a start or an extension
    /// is pending; the projected text and its tick follow it at once.
    private func observeCountdownStyle() {
        withObservationTracking {
            _ = manager.config.countdownStyle
        } onChange: { [weak self] in
            Task { @MainActor in
                guard let self else { return }
                self.restylePendingCountdown()
                self.observeCountdownStyle()
            }
        }
    }

    /// The projected countdown stops redrawing while the displays sleep,
    /// like the manager's, and catches up as soon as one wakes.
    private func observeDisplaySleep() {
        withObservationTracking {
            _ = manager.displaysAsleep
        } onChange: { [weak self] in
            Task { @MainActor in
                guard let self else { return }
                if !self.manager.displaysAsleep {
                    self.refreshPendingCountdown()
                }
                self.syncPendingTick()
                self.observeDisplaySleep()
            }
        }
    }

    private func restylePendingCountdown() {
        let style = manager.config.countdownStyle
        guard let projection = model.pendingProjection, projection.style != style else { return }
        let restyled = MenuBarModel.StartProjection(endsAt: projection.endsAt, shape: projection.shape, style: style)
        model.pendingProjection = restyled
        model.pendingCountdown = pendingText(restyled, at: clock())
        syncPendingTick()
    }

    private func managerChanged() {
        reminder.sync(endsAt: manager.session?.endsAt)
        guard let next = Self.phase(forActive: manager.isActive, phase: model.phase) else { return }
        switch next {
        case .idle, .running, .starting:
            // Outside any animation: the phase changes the eye's open state.
            stopPendingTick()
            // The session can land a hop before its countdown text does;
            // the projection stays up until the live text is there to
            // replace it (the run's completion clears it otherwise).
            if !manager.countdownText.isEmpty {
                model.pendingCountdown = nil
                model.pendingProjection = nil
            }
            model.phase = next
        case .entering:
            break
        }
    }

    /// The phase a manager-side change puts the UI in, or nil to leave it
    /// alone. Pure so the transitions can be checked without a status item.
    static func phase(forActive active: Bool, phase: MenuBarModel.Phase) -> MenuBarModel.Phase? {
        switch (active, phase) {
        case (true, .idle), (true, .starting):
            // A pending start is confirmed the moment the session lands. A
            // start that stays inactive is the controller's to report: the
            // manager does not change under a refusal.
            .running
        case (false, .running):
            .idle
        default:
            nil
        }
    }

    /// Where the Compact dropdown lands after an end: a live session keeps
    /// the open eye, otherwise the closed one.
    static func collapseTarget(sessionActive: Bool) -> MenuBarModel.Phase {
        sessionActive ? .running : .idle
    }

    // MARK: Clicks

    /// The eye's tap. SwiftUI calls it on the release, and the keys held by
    /// then can already be up: a person lets go of Option as they let go of
    /// the button. The click's keys are the press's and the release's flags,
    /// which the host kept, with the keys held now.
    func eyeTapped() {
        let click = hostingView?.takeClickModifiers() ?? []
        let modifiers = click.union(heldModifiers())
        if modifiers.contains(.option) || modifiers.contains(.control) || !manager.config.doubleClickToggles {
            lastPlainIconTap = nil
            iconTapped(modifiers: modifiers)
            return
        }
        // A plain left click does not open the menu. Two plain taps inside
        // the system double-click interval toggle the session.
        let now = clock()
        if let first = lastPlainIconTap,
           now.timeIntervalSince(first) <= NSEvent.doubleClickInterval {
            lastPlainIconTap = nil
            _ = iconDoubleTapped(modifiers: modifiers)
        } else {
            lastPlainIconTap = now
        }
    }

    /// A double click starts the default session from idle and ends a
    /// running session. Option and Control keep the duration controls.
    @discardableResult
    func iconDoubleTapped(modifiers: NSEvent.ModifierFlags = NSEvent.modifierFlags) -> Bool {
        guard manager.config.doubleClickToggles else { return false }
        lastPlainIconTap = nil
        guard !modifiers.contains(.option), !modifiers.contains(.control) else { return false }
        if manager.isActive || manager.workdayModeEnabled || model.phase == .running {
            endPresentedSession()
            return true
        }
        guard model.phase == .idle, !sessionEndPending, !compactModel.isBusy else { return false }
        return startDefaultLength()
    }

    /// VoiceOver's press on the eye. No mouse click made it, so it reads
    /// only the keys held now, never the keys the host kept from a click
    /// that made no tap.
    private func eyeActivated() {
        iconTapped(modifiers: heldModifiers())
    }

    /// `modifiers` are the keys held for the click: Option keeps a
    /// one-click start from taking it.
    func iconTapped(modifiers: NSEvent.ModifierFlags = NSEvent.modifierFlags) {
        guard button != nil else { return }
        if makeCompactDropdown().isShown {
            closeCompactDropdown()
        } else if !(clickStartsASession(modifiers) && startDefaultLength()) {
            showCompactDropdown()
        }
    }

    /// Whether a click starts the default length (Settings, "Start a
    /// session with one click"). Only with the switch on, without Option or
    /// Control, and with no session running, starting or ending. A
    /// Control-click is the menu's; if one reaches the tap anyway, it starts
    /// nothing. Any other click does what it does with the switch off; none
    /// of them ends a session.
    private func clickStartsASession(_ modifiers: NSEvent.ModifierFlags) -> Bool {
        manager.config.oneClickStart
            && !modifiers.contains(.option) && !modifiers.contains(.control)
            && !manager.isActive && model.phase == .idle
            && !sessionEndPending && !compactModel.isBusy
    }

    /// The default length for a click or bare Enter: a preset or the next
    /// Beijing `hour:00` when Workday is selected. The calendar is fixed to
    /// Asia/Shanghai, so the machine's time zone cannot move the deadline.
    private var defaultDuration: TimeInterval {
        SessionMath.defaultDuration(
            endsWorkday: manager.config.defaultEndsWorkday,
            hour: manager.config.workdayEndHour,
            preset: manager.config.defaultPreset,
            now: clock(),
            timeZone: Self.beijing
        )
    }

    static let beijing = TimeZone(identifier: "Asia/Shanghai") ?? .gmt

    /// A request not typed into the panel puts its duration in the entry, so
    /// a refusal keeps the exact length for a retry: a 90 s preset asks for
    /// 90 s, not the 1m the fields show, until the entry is edited.
    private func keepForRetry(_ duration: TimeInterval) {
        let input = DurationInput.from(seconds: min(duration, TimeInterval(DurationInput.maxDays) * 86400))
        model.input = input
        model.keptRequest = MenuBarModel.KeptRequest(input: input, seconds: duration)
    }

    /// Settings cannot produce a length the manager cannot record, but a
    /// hand-edited config can. Every start a click makes without typing
    /// checks it.
    static func canRequest(_ duration: TimeInterval) -> Bool {
        duration.isFinite && duration > 0 && duration < Double(Int.max)
    }

    /// One click starts the default length. A refusal opens the dropdown
    /// with that value kept for a retry.
    private func startDefaultLength() -> Bool {
        if manager.config.defaultEndsWorkday {
            manager.startWorkdayMode()
            return true
        }
        let duration = defaultDuration
        guard Self.canRequest(duration) else { return false }
        keepForRetry(duration)
        model.focused = manager.config.defaultFocusField
        compactModel.entry.input = model.input
        compactModel.entry.keptRequest = model.keptRequest
        compactModel.entry.focused = model.focused
        model.startError = nil
        compactModel.error = nil
        run(mode: .start, duration: duration, showsRefusal: true)
        return true
    }

    func showCompactDropdown() {
        guard let button else { return }
        let dropdown = makeCompactDropdown()
        guard !dropdown.isShown else { return }
        compactModel.focusDefaultFieldIfUntouched(manager.config.defaultFocusField)
        compactModel.setPresented(true)
        presentation.showCompactDropdown(dropdown, button)
        button.highlight(dropdown.isShown)
    }

    // MARK: Starting and ending

    /// Enter in the panel, a double click or the menu's Start session.
    /// `showsRefusal` is for a start with no entry open to say why it was
    /// refused (a one-click start): the dropdown then opens with the reason.
    private func run(mode: MenuBarModel.Mode, duration: TimeInterval, showsRefusal: Bool = false) {
        guard !sessionEndPending else { return }
        compactModel.error = nil
        compactModel.isBusy = true
        removePendingWork()
        startGeneration += 1
        let generation = startGeneration
        let now = clock()
        let projection: MenuBarModel.StartProjection
        if mode == .extend, let s = manager.session {
            let extended = SessionMath.extended(s, by: duration, now: now, maxDuration: manager.config.maxDuration)
            projection = MenuBarModel.StartProjection(
                endsAt: extended.endsAt,
                shape: extended.countdownShape,
                style: manager.config.countdownStyle
            )
        } else {
            projection = MenuBarModel.projectedStart(
                now: now,
                duration: duration,
                maxDuration: manager.config.maxDuration,
                style: manager.config.countdownStyle
            )
        }
        model.pendingProjection = projection
        model.pendingCountdown = pendingText(projection, at: now)
        model.phase = mode == .extend && manager.isActive ? .running : .starting
        syncPendingTick()

        sessionRequest = Task { @MainActor in
            guard generation == self.startGeneration else { return }
            var started = false
            switch mode {
            case .start: started = await self.manager.tryStart(duration: duration)
            case .extend: await self.manager.extend(by: duration)
            }
            guard generation == self.startGeneration else { return }
            self.compactModel.isBusy = false
            if started { self.playCue(.activated) }
            self.removePendingWork()
            if self.manager.isActive {
                // Normally `managerChanged` has already done this; a session
                // that was live before the start never changes and never
                // fires it.
                if self.model.phase == .starting { self.model.phase = .running }
                if self.manager.lastError == nil || (started && showsRefusal) {
                    self.compactModel.isEditing = false
                    self.compactModel.entry.input = DurationInput()
                    self.compactModel.entry.keptRequest = nil
                    self.compactModel.entry.focused = self.manager.config.defaultFocusField
                }
            } else if self.model.phase == .starting {
                // Start refused: keep the value for a retry and say why.
                self.model.phase = .idle
                self.compactModel.error = self.manager.lastError
                if showsRefusal { self.showCompactDropdown() }
            }
        }
    }

    /// Compact exposes cancellation as soon as a start is submitted. The
    /// manager invalidates the pending transaction and restores its journal;
    /// a second submission stays blocked until that operation returns.
    func endPresentedSession() {
        guard !sessionEndPending,
              manager.isActive || manager.workdayModeEnabled || model.phase == .starting else { return }
        // Also invalidate a run whose Task has not entered the manager yet.
        // Otherwise it could start after this end captured the lifecycle queue.
        startGeneration += 1
        sessionEndPending = true
        compactModel.isBusy = true
        compactModel.error = nil
        stopPendingTick()
        sessionRequest = Task { @MainActor [weak self] in
            guard let self else { return }
            let wasActive = self.manager.isActive
            let outcome = await self.manager.end(reason: .user)
            self.playEndCue(wasActive: wasActive, outcome: outcome)
            self.model.pendingCountdown = nil
            self.model.pendingProjection = nil
            self.model.phase = Self.collapseTarget(sessionActive: self.manager.isActive)
            if !self.manager.isActive {
                self.compactModel.isEditing = false
                self.compactModel.entry.input = DurationInput()
                self.compactModel.entry.keptRequest = nil
                self.compactModel.entry.focused = self.manager.config.defaultFocusField
            }
            self.sessionEndPending = false
            self.compactModel.isBusy = false
        }
    }

    private func removePendingWork() {
        stopPendingTick()
        model.pendingCountdown = nil
        model.pendingProjection = nil
    }

    // MARK: Projected countdown

    /// 1 Hz redraw of the projected countdown, aligned to whole wall-clock
    /// seconds like the manager's live one. Runs only while the phase is
    /// `.starting` and the countdown shows the time left with a display
    /// awake; stopped on confirmation, refusal or wake.
    private func armPendingTick() {
        stopPendingTick()
        let first = SessionMath.nextSecondBoundary(after: Date())
        let timer = Timer(fire: first, interval: 1, repeats: true) { [weak self] _ in
            Task { @MainActor in self?.refreshPendingCountdown() }
        }
        timer.tolerance = 0.1
        RunLoop.main.add(timer, forMode: .common)
        pendingTick = timer
    }

    private func stopPendingTick() {
        pendingTick?.invalidate()
        pendingTick = nil
    }

    private func syncPendingTick() {
        if model.phase == .starting, manager.config.countdownStyle == .remaining, !manager.displaysAsleep {
            armPendingTick()
        } else {
            stopPendingTick()
        }
    }

    private func refreshPendingCountdown() {
        guard model.phase == .starting, let projection = model.pendingProjection else {
            stopPendingTick()
            return
        }
        let text = pendingText(projection, at: clock())
        if model.pendingCountdown != text { model.pendingCountdown = text }
    }

    /// What the projected countdown reads at `now` in the current style.
    private func pendingText(_ projection: MenuBarModel.StartProjection, at now: Date) -> String {
        projection.countdown(at: now)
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

    /// The end sound plays for an end the user asked for that found the
    /// session running and restored everything.
    private func playEndCue(wasActive: Bool, outcome: EndOutcome) {
        guard wasActive, !manager.isActive, outcome == .restored, manager.lastEndReason == .user else { return }
        playCue(.deactivated)
    }

    // MARK: Status rows

    /// The status rows from what the session and the status source report
    /// now. Static, so a test can check them without a status item.
    static func statusItems(
        manager: SessionManager,
        status: any StatusSource,
        power: MenuBarModel.PopoverPower? = nil,
        startError: String? = nil,
        starting: Bool = false,
        hotspotPassword: HotspotPasswordCheck? = nil
    ) -> [StatusMenu.Item] {
        let power = power ?? MenuBarModel.PopoverPower(
            watts: status.instantWatts(),
            timeRemaining: status.batteryTimeRemaining(),
            thermal: status.instantThermalState()
        )
        let ssid = manager.config.hotspotSSID
        let locationAuthorized = (status as? LiveStatusSource)?.locationPermission.isAuthorized ?? true
        let hotspotWarning = status.hotspotPasswordReport?.problem(for: ssid)?.menuLine
        let failover = hotspotPassword.flatMap { check in
            hotspotWarning == nil
                ? HotspotFailoverRow.item(ssid: ssid, password: check.reading(for: ssid), locationAuthorized: locationAuthorized)
                : nil
        }
        return StatusMenu.detailItems(
            sessionActive: manager.isActive,
            sleepHeld: manager.state.sleepDisabledByUs && !manager.sleepNotHeld && !(starting && !manager.isActive),
            machine: StatusLines.machine(
                lidClosed: status.lidClosed,
                watts: power.watts,
                wifi: WiFiStatusName.row(ssid: status.wifiSSID, locationAuthorized: locationAuthorized),
                batteryPercent: status.batteryPercent,
                isCharging: status.isCharging,
                timeRemaining: power.timeRemaining,
                thermal: power.thermal,
                failover: failover
            ),
            actions: StatusLines.actionRows(
                frozenCount: status.frozenCount,
                dockerPaused: status.dockerPaused,
                lastGap: status.lastGap,
                lowPower: manager.effectiveState.lowPowerSetByUs
            ),
            throttledBrowsers: status.throttledBrowsers,
            relaunchProblems: status.relaunchProblems,
            hotspotWarning: hotspotWarning,
            error: manager.lastError,
            shownStartError: startError,
            commandRunning: manager.commandWarning,
            foreignSleep: manager.foreignSleepWarning,
            outputsWaiting: manager.outputsWaitingForRestore
        )
    }

    func stopWaitingForOutput(_ waiting: SavedAudioOutput) {
        Task { await manager.stopWaitingForOutput(waiting) }
    }

    /// What the panel says about a refused start: the manager's reason, or a
    /// short line when it left none.
    static func startErrorText(_ lastError: String?) -> String {
        guard let lastError, !lastError.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            return MenuBarModel.startFailedText
        }
        return lastError
    }

    // MARK: Right-click menu

    /// Secondary clicks use a contextual menu. Assigning `statusItem.menu`
    /// instead selects the regular menu-bar presentation and its material.
    private func showMenu(event: NSEvent) {
        guard let button else { return }
        showMenu(from: button, event: event)
    }

    private func showMenu(from button: NSView, event: NSEvent) {
        let dropdown = compactDropdown?.isShown == true ? compactDropdown : nil
        closeCompactDropdown(returnFocus: false)
        defer {
            if NSApp.keyWindow == nil { dropdown?.returnFocus() }
        }
        // The lid, the battery and the watts are read right here, so the menu
        // opens on what the machine is doing now. The SSID and the throttled
        // browser list are whatever the last scan found: both have to be
        // awaited, and an open NSMenu blocks the main actor, so there is no
        // moment at which they could be filled into a menu that is already up.
        refreshMenuStatus()
        let menu = StatusMenu.menu(
            Self.menuItems(manager: manager, status: status, now: clock()),
            target: self,
            endSession: #selector(menuEndSession),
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

    /// Refresh the status sources through the same path the dropdown uses,
    /// including the upstream recovery status that may change outside
    /// Insomnia.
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

    /// The Workday line under the session: the configured next start, in
    /// Beijing time and the app's language.
    static func workdayStatus(manager: SessionManager, now: Date) -> String? {
        guard manager.workdayModeEnabled else { return nil }
        let next = SessionMath.nextWorkdayStart(after: now, timeZone: beijing)
        let formatter = DateFormatter()
        formatter.timeZone = beijing
        formatter.locale = Locale(identifier: L10n.language == .chinese ? "zh_CN" : "en_US_POSIX")
        formatter.dateFormat = L10n.language == .chinese ? "EEE HH:mm" : "EEE HH:mm"
        return L10n.tr("Workday on · next %@", formatter.string(from: next))
    }

    /// The menu's lines from what the session and the status source report
    /// now. Static, so a test can check them without a status item.
    /// Compact keeps the countdown in its dropdown, so the right-click menu
    /// always carries the manager's `countdownText` while a session runs.
    /// That respects the configured countdown style: a time left or the
    /// clock time the session ends at.
    static func menuItems(
        manager: SessionManager,
        status: any StatusSource,
        now: Date = Date()
    ) -> [StatusMenu.Item] {
        StatusMenu.items(
            sessionActive: manager.isActive,
            workdayModeEnabled: manager.workdayModeEnabled,
            workdayStatus: Self.workdayStatus(manager: manager, now: now),
            sleepHeld: manager.state.sleepDisabledByUs,
            machine: StatusLines.machine(
                lidClosed: status.lidClosed,
                watts: status.instantWatts(),
                batteryPercent: status.batteryPercent,
                isCharging: status.isCharging,
                thermal: status.thermalState
            ),
            network: StatusLines.network(
                wifiSSID: WiFiStatusName.display(
                    ssid: status.wifiSSID,
                    locationAuthorized: (status as? LiveStatusSource)?.locationPermission.isAuthorized ?? true
                )
            ),
            actions: StatusLines.actions(
                frozenCount: status.frozenCount,
                dockerPaused: status.dockerPaused,
                lastGap: status.lastGap,
                lowPower: manager.effectiveState.lowPowerSetByUs
            ),
            throttledBrowsers: status.throttledBrowsers,
            relaunchProblems: status.relaunchProblems,
            // A report about an SSID edited away since is not shown.
            hotspotWarning: status.hotspotPasswordReport?.problem(for: manager.config.hotspotSSID)?.menuLine,
            error: manager.lastError,
            commandRunning: manager.commandWarning,
            foreignSleep: manager.foreignSleepWarning,
            outputsWaiting: manager.outputsWaitingForRestore,
            lidSimulationBuild: LidSimulationBuild.isCompiledIn,
            remaining: manager.isActive ? manager.countdownText : nil
        )
    }

    @objc private func menuStopWaitingForOutput(_ sender: NSMenuItem) {
        guard let waiting = sender.representedObject as? SavedAudioOutput else { return }
        performMenuAction(.stopWaitingForOutput(waiting))
    }

    @objc private func menuRelaunchBrowser(_ sender: NSMenuItem) {
        guard let browser = sender.representedObject as? ThrottledBrowser else { return }
        performMenuAction(.relaunchBrowser(browser))
    }

    /// Both the AppKit menu and the compact SwiftUI menu dispatch here so a
    /// presentation change cannot bypass confirmation or recovery actions.
    func performMenuAction(_ kind: StatusMenu.Item.Kind) {
        switch kind {
        case .info, .warning, .separator:
            break
        case .startSession:
            _ = startDefaultLength()
        case .endSession:
            guard manager.isActive || manager.workdayModeEnabled else { break }
            endPresentedSession()
        case .settings:
            openSettings()
            showSettings()
        case .quit:
            NSApplication.shared.terminate(nil)
        case let .relaunchBrowser(browser):
            relaunchBrowser(browser)
        case let .stopWaitingForOutput(waiting):
            Task { await manager.stopWaitingForOutput(waiting) }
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

    /// A normal menu click ends through the same restoration path as the
    /// dropdown's hold control. A menu kept open after timer expiry must not
    /// end an idle session.
    @objc func menuEndSession() {
        performMenuAction(.endSession)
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

    // MARK: Settings

    private func openSettings() {
        // Settings takes focus next; yielding it to another app first could
        // leave the window behind that app.
        closeCompactDropdown(returnFocus: false)
    }
}

/// The SwiftUI host covers the status bar button, so the right click has to
/// be caught here rather than on the button. Ctrl-click is the same gesture
/// on a one-button mouse.
private struct EventBox: @unchecked Sendable {
    let event: NSEvent?
    init(_ event: NSEvent?) { self.event = event }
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
    private var pointerMonitor: Any?
    private var releaseWatch: Timer?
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
        pointerMonitor = NSEvent.addLocalMonitorForEvents(matching: events) { [weak self] event in
            let incoming = EventBox(event)
            return MainActor.assumeIsolated {
                guard let self else { return incoming }
                let event = incoming.event!
                self.notePress(event)
                if self.takesMenuGesture(event) { return EventBox(nil) }
                let handed = self.osMajorVersion >= 27 ? self.route(event) : event
                if let handed { self.noteRelease(handed) }
                return EventBox(handed)
            }.event
        }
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
    /// lost (`keysAreLost`) counts as an Option-click: it opens the controls
    /// and starts nothing.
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
        let timer = Timer(timeInterval: 1.0 / 60, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self, let window = self.window else { return }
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
        RunLoop.main.add(timer, forMode: .common)
        releaseWatch = timer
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
