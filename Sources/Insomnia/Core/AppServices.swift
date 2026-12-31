import Foundation
import Observation

/// Everything the menu shows about the machine. Updated by AppServices on
/// each OS event; `refreshOnDemand()` fills the on-demand fields (watts,
/// browser flags) when the popover opens.
@MainActor
@Observable
final class SystemStatus {
    var lidClosed: Bool = false
    var batteryPercent: Int?
    var isCharging: Bool = false
    var thermalState: ProcessInfo.ThermalState = .nominal
    var networkAvailable: Bool?
    /// Length of the last network outage this session, in seconds.
    var lastGap: TimeInterval?
    var frozenCount: Int = 0
    /// Running Chromium browsers missing the two flags.
    var throttledBrowsers: [ThrottledBrowser] = []
    /// Full detail for the relaunch item (bundle id + name).
    var browsers: [BrowserStatus] = []
    /// Why each browser's last relaunch did not happen, by bundle id: the
    /// text the notification carries, which names the browser. The menu
    /// shows each as a warning line, because a notification can be turned
    /// off for Insomnia, and one that is not presented is gone. A
    /// browser's line is cleared when its next relaunch starts, and every
    /// line when a session starts; the end of a session leaves them, since
    /// the browsers they name may still be closed.
    var relaunchProblems: [String: String] = [:]

    @ObservationIgnored var refresher: (@MainActor () async -> Void)?

    /// Fire-and-forget refresh of watts, battery and browser flags.
    func refreshOnDemand() {
        guard let refresher else { return }
        Task { @MainActor in await refresher() }
    }
}

/// Owns and wires every system integration to the SessionManager.
/// Constructed by `SessionManager.live()`; started when a session starts (or
/// is found valid at reconcile) and stopped when it ends.
@MainActor
final class AppServices {
    let status = SystemStatus()
    let notifier: any Notifying

    private let paths: Paths
    private let audio: any AudioControlling
    private let display: any DisplayDimming
    private let keyboard: any KeyboardBacklighting
    private let freezer: any Freezing
    private let screenLock: any ScreenLocking
    private let lid: LidObserver
    /// The file trigger behind scripts/simulate-lid.sh. Compiled into debug
    /// builds and INSOMNIA_LID_SIMULATION release builds only
    /// (`LidSimulationBuild`); nil in every other build, and only started
    /// when `lidSimulationEnabled` is true, so a normal release build never
    /// watches the support directory for lid events.
    private let lidSimulation: (any LidSimulating)?
    private let lidSimulationEnabled: Bool
    private let power: PowerMonitor
    var hasSeenBattery: Bool { power.hasSeenBattery }
    private let browser: BrowserThrottle
    /// Last trusted display/keyboard brightness for the lid close (spec
    /// section 4): read every 30 s while the lid is open, at start, and 3 s
    /// after each lid open (the backlight stays suppressed briefly after the
    /// wake), and given each level the manager restores (see `follow`).
    private let sampler: BrightnessSampler
    private static let sampleInterval: TimeInterval = 30
    private static let sampleLeeway: DispatchTimeInterval = .seconds(5)
    private static let postOpenSampleDelay: Duration = .seconds(3)

    private weak var manager: SessionManager?
    private var lidActions: LidActions?
    private var floors: FloorRuleDriver?
    private let network: NetworkMonitor?
    /// Queues of in-flight tasks only. Each task removes itself when it
    /// finishes, so a long session does not accumulate completed tasks;
    /// `stop()` can still cancel every task running or waiting its turn.
    private struct TrackedTask {
        let id: UInt64
        let task: Task<Void, Never>
    }
    private var nextTaskID: UInt64 = 0
    private var lidTasks: [TrackedTask] = []
    private var floorTasks: [TrackedTask] = []
    private var browserTasks: [TrackedTask] = []
    /// Relaunches started so far, and the newest one of each browser, by
    /// bundle id. Only the newest relaunch of a browser reports its outcome.
    private var relaunchCount = 0
    private var newestRelaunch: [String: Int] = [:]
    private var sampleTimer: (any DispatchSourceTimer)?
    private var postOpenSampleTask: Task<Void, Never>?
    /// The state of the last lid event, from the hinge or the simulation
    /// trigger, run or refused. `status.lidClosed` is no stand-in for it:
    /// the menu's `refreshInstant` writes the raw registry there, which
    /// can hold a change the observer then drops as a flap.
    private var lastLidEvent = false
    private var simulatedLidEvent = false
    private(set) var running = false

    init(
        paths: Paths,
        notifier: any Notifying,
        audio: any AudioControlling,
        processControl: any ProcessSignaling,
        display: any DisplayDimming = NoopDisplayDimmer(),
        keyboard: any KeyboardBacklighting = NoopKeyboardBacklight(),
        browser: BrowserThrottle? = nil,
        idleSeconds: @escaping @Sendable () -> Double = { UserInput.secondsSinceLastInput() },
        lid: LidObserver = LidObserver(),
        screenLock: any ScreenLocking = LoginFrameworkScreenLocker(),
        freezer: (any Freezing)? = nil,
        lidSimulation: (any LidSimulating)? = LidSimulationBuild.makeWatcher(),
        lidSimulationEnabled: Bool = LidSimulationBuild.isCompiledIn,
        powerMonitor: PowerMonitor? = nil,
        network: NetworkMonitor? = nil
    ) {
        self.paths = paths
        self.notifier = notifier
        self.audio = audio
        self.display = display
        self.keyboard = keyboard
        self.lid = lid
        self.lidSimulation = lidSimulation
        self.lidSimulationEnabled = lidSimulationEnabled
        self.sampler = BrightnessSampler(display: display, keyboard: keyboard, idleSeconds: idleSeconds)
        self.screenLock = screenLock
        self.freezer = freezer ?? Freezer(control: processControl)
        self.browser = browser ?? BrowserThrottle()
        self.power = powerMonitor ?? PowerMonitor()
        self.network = network
        network?.onRecovered = { [weak self] in self?.status.lastGap = $0 }
        network?.onAvailability = { [weak self] in self?.status.networkAvailable = $0 }
        status.refresher = { [weak self] in await self?.refreshOnDemand() }
    }

    func hadInput(since uptime: TimeInterval) -> Bool {
        sampler.hadInput(since: uptime)
    }

    func brightnessAtRequest() -> BrightnessSample? {
        guard !running else { return nil }
        return sampler.readTrusted()
    }

    /// Start with this request's readings only. Follow restoration before
    /// activation so an undo during recovery supersedes the initial sample.
    func prepareSession(for manager: SessionManager, brightness: BrightnessSample?) {
        guard !running else { return }
        sampler.follow(manager)
        sampler.reset(initial: brightness)
    }

    /// Only the hinge observer runs before publication. No lock, mute,
    /// freeze or power action is dispatched until start(for:) takes over.
    func prepareLid(initial: LidReading?) {
        guard !running else { return }
        lid.prepareForSession(initial: initial)
    }

    func discardPendingSession() {
        guard !running else { return }
        lid.stop()
        sampler.reset()
    }

    /// Called by SessionManager once a session is active.
    func start(for manager: SessionManager) {
        guard !running else { return }
        running = true
        self.manager = manager
        status.lastGap = nil
        status.relaunchProblems = [:]

        (notifier as? Notifier)?.requestAuthorizationIfNeeded()

        lidActions = LidActions(manager: manager, freezer: freezer, audio: audio, display: display, keyboard: keyboard, screenLock: screenLock, sampler: sampler)
        floors = FloorRuleDriver(manager: manager, notifier: notifier)
        // The panel under Insomnia's own Low Power Mode reads the mode's
        // rescaled value: sample once more just before the mode goes on
        // and keep that sample until it is off (spec section 4).
        manager.willEnableLowPower = { [weak self] in self?.sampleBrightnessIfLidOpen() }
        // A power command left running refuses lid and floor transactions
        // until it exits; the manager calls back then.
        manager.resyncAfterCommand = { [weak self] replayLid in self?.resyncAfterCommand(replayLid: replayLid) }
        // A floor input changed in Settings applies now, not at the next
        // battery, thermal or lid event.
        manager.floorInputsChanged = { [weak self] in self?.reevaluateFloors() }
        sampler.follow(manager)

        lid.onChange = { [weak self] closed in self?.lidChanged(closed) }
        lid.brightnessJournaled = { [weak manager] in manager?.effectiveState.brightnessJournaled ?? false }
        lid.expectsHinge = { [weak self] in self?.hasSeenBattery == true }
        lid.onMonitoringFailure = { [weak manager] in manager?.monitoringFailed($0) }
        lastLidEvent = manager.lidTakenAsClosed
        lid.start(position: manager.lidPosition)
        status.lidClosed = lid.isClosed
        sampleBrightnessIfLidOpen()
        let timer = DispatchSource.makeTimerSource(queue: .main)
        timer.schedule(deadline: .now() + Self.sampleInterval, repeating: Self.sampleInterval, leeway: Self.sampleLeeway)
        let session = manager.session
        timer.setEventHandler { [weak self] in
            Task { @MainActor in
                if let session { await self?.periodicCheck(for: session) }
            }
        }
        sampleTimer = timer
        timer.resume()
        startLidSimulation()

        power.onChange = { [weak self] in self?.powerChanged() }
        power.start()
        syncPower()
        // Apply the floors once: the battery may already be below one.
        powerChanged()

        network?.start()

        enqueueTask(in: \.browserTasks, waitForPrevious: false, requiresRunning: false) {
            await self.refreshBrowsers()
        }
        syncState()
    }

    /// A queued tick can outlive its timer. Never let it sample a new session.
    func periodicCheck(for session: Session) async {
        guard running, let manager, manager.session == session else { return }
        recheckSessionInputs()
        sampleBrightnessIfLidOpen()
        await manager.checkSleepHeld()
    }

    /// Catch silent battery, thermal and lid observers on the shared session
    /// tick and on wake. Adjacent checks preserve the battery miss count.
    func recheckSessionInputs() {
        guard running, manager?.canApplySessionActions == true else { return }
        power.refreshBatteryNotifyingIfChanged(includingThermal: true)
        if !simulatedLidEvent { lid.handleInterest() }
    }

    func stop() {
        guard running else { return }
        running = false
        sampler.reset()
        manager?.didSettleBrightness = nil
        lid.stop()
        lid.onChange = nil
        lastLidEvent = false
        simulatedLidEvent = false
        stopLidSimulation()
        power.stop()
        power.onChange = nil
        sampleTimer?.cancel()
        sampleTimer = nil
        postOpenSampleTask?.cancel()
        postOpenSampleTask = nil
        cancelTrackedTasks(in: \.lidTasks)
        cancelTrackedTasks(in: \.floorTasks)
        cancelBrowserTasks()
        network?.stop()
        status.networkAvailable = nil
        status.lastGap = nil
        lidActions = nil
        floors = nil
        syncState()
    }

    /// One-shot launch diagnostics. This does not start any observer or retry
    /// timer, so system integrations remain active only during a session.
    func logStartupSnapshot() {
        if let closed = LidObserver.readClamshellState() {
            status.lidClosed = closed
            Log.info("startup lid state \(closed ? "closed" : "open")")
        } else {
            Log.info("startup lid state unavailable")
        }

        power.refreshBattery()
        syncPower()
        Log.info("startup battery \(PowerMonitor.describe(power.battery))")
        Log.info("startup thermal state \(PowerMonitor.name(status.thermalState))")
    }

    /// The part of the refresh that reads straight out of the system: battery,
    /// thermal state and lid. Split out so a caller that cannot await (the
    /// right-click menu, which blocks the main actor once it is up) still
    /// opens on these, and so the menu bar popover, which reads them as it
    /// opens, does not wait on the scans to show them.
    /// Watts are not read here: the menu and the popover call
    /// `instantWatts()` themselves.
    /// During a session the lid is the observer's, so a lid closed at a desk
    /// reads as the session takes it.
    func refreshInstant() {
        // A menu refresh can see the battery or charger change before the
        // IOKit event (or with no event at all). During a session, feed that
        // change through `power.onChange` so the floor rules run on the new
        // state; the later event sees no change and does not run them twice.
        // Outside a session, only the hardware snapshot is taken and no
        // session rules are triggered.
        if running {
            power.refreshBatteryNotifyingIfChanged()
        } else {
            power.refreshBattery()
        }
        syncPower()
        // A menu-only thermal reading must leave the monitor's last
        // reported state intact for the next notification, tick or wake.
        status.thermalState = ProcessInfo.processInfo.thermalState
        if running {
            status.lidClosed = lid.isClosed
        } else if let now = LidObserver.readClamshellState() {
            status.lidClosed = now
        }
        syncState()
    }

    /// Battery + lid + browser flags. The menu kicks this off for the
    /// next opening, since browser flags have to be awaited.
    func refreshOnDemand() async {
        refreshInstant()
        await refreshBrowsers()
    }

    /// Instant battery power, read only when requested by the UI.
    func instantWatts() -> Double? {
        power.instantWatts()
    }

    func finishBrowsersForTermination() async {
        cancelBrowserTasks()
        await browser.finishForTermination()
    }

    /// Cancel browser scans and relaunches in flight. `stop()` calls this
    /// when the session ends; a relaunch waiting for the browser to start
    /// then returns at once and posts nothing.
    func cancelBrowserTasks() {
        cancelTrackedTasks(in: \.browserTasks)
    }

    /// Quit and relaunch a Chromium browser with both anti-throttle flags.
    /// The outcome lands seconds after the menu click, so anything short of
    /// a relaunch goes out as a notification naming the browser, and stays
    /// in the menu in `status.relaunchProblems` until that browser's next
    /// relaunch. The bundle id and name are the ones the user confirmed,
    /// never looked up again in `status.browsers`, which a scan can replace
    /// at any point. The throttle checks the running processes itself, and
    /// a browser that is gone by then is reported as not running.
    ///
    /// A committed quit/open continues across session end. Warn about a
    /// failure even then, without writing into a later session's menu.
    /// Only the newest attempt for this browser may report an outcome.
    func relaunchUnthrottled(_ target: ThrottledBrowser) async {
        let task = enqueueTask(in: \.browserTasks, waitForPrevious: false, requiresRunning: false) { [weak self] in
            guard let self else { return }
            self.relaunchCount += 1
            let relaunch = self.relaunchCount
            self.newestRelaunch[target.bundleId] = relaunch
            self.status.relaunchProblems[target.bundleId] = nil
            let outcome = await self.browser.relaunchUnthrottled(target)
            guard self.newestRelaunch[target.bundleId] == relaunch else {
                Log.info("browser relaunch outlived its session or a newer relaunch; its outcome is dropped")
                return
            }
            if Task.isCancelled {
                // A failed quit/open still needs a warning, without adding
                // stale menu state to a later session.
                switch outcome {
                case .launchFailed, .stillRunning, .didNotStart:
                    if let body = outcome.explanation(browser: target.name) {
                        self.notifier.post(title: "Browser not relaunched".l10n, body: body)
                    }
                default: break
                }
                return
            }
            if let body = outcome.explanation(browser: target.name) {
                self.status.relaunchProblems[target.bundleId] = body
                self.notifier.post(title: "Browser not relaunched".l10n, body: body)
            }
            guard !Task.isCancelled else { return }
            try? await Task.sleep(for: .seconds(2))
            guard !Task.isCancelled else { return }
            await self.refreshBrowsers()
        }
        await task.value
    }

    /// Re-run the floors with the current inputs. A change to a floor input
    /// (the lid option, either battery floor, the thermal rules) calls this
    /// through `SessionManager.floorInputsChanged`, so it applies now, not
    /// at the next battery, thermal or lid event. Queued on the floor chain
    /// like a power event; a no-op outside a session.
    func reevaluateFloors() {
        powerChanged()
    }

    // MARK: Lid simulation

    /// scripts/simulate-lid.sh drives the same action path as the hinge.
    /// The hardware reading in refreshInstant/reconcile still reflects the
    /// real lid; the trigger only runs the close/open actions. Nothing is
    /// wired unless the build compiled the watcher in: a release build
    /// without INSOMNIA_LID_SIMULATION has no watcher and leaves the
    /// trigger file alone. Called by `start`; internal so a test can drive
    /// it with an injected watcher.
    func startLidSimulation() {
        guard lidSimulationEnabled, let lidSimulation else { return }
        lidSimulation.onEvent = { [weak self] closed in self?.lidChanged(closed, simulated: true) }
        lidSimulation.start(directory: paths.appSupport, file: paths.simulateLidFile)
    }

    /// Called by `stop`; internal for the same reason.
    func stopLidSimulation() {
        guard let lidSimulation else { return }
        lidSimulation.stop()
        lidSimulation.onEvent = nil
    }

    // MARK: Private

    /// Runs `body` as a tracked task on `queue`. By default it waits for the
    /// queue's tail first, preserving the lid and floor chains' serialization.
    /// The task removes itself from the array on completion (including
    /// cancellation), so only in-flight work stays in memory.
    @discardableResult
    private func enqueueTask(
        in queue: ReferenceWritableKeyPath<AppServices, [TrackedTask]>,
        waitForPrevious: Bool = true,
        requiresRunning: Bool = true,
        _ body: @escaping @MainActor () async -> Void
    ) -> Task<Void, Never> {
        let previous = waitForPrevious ? self[keyPath: queue].last?.task : nil
        nextTaskID += 1
        let id = nextTaskID
        let task = Task { @MainActor [weak self] in
            defer { self?.removeTrackedTask(id, in: queue) }
            if let previous { await previous.value }
            guard !Task.isCancelled else { return }
            if requiresRunning, self?.running != true { return }
            await body()
        }
        self[keyPath: queue].append(TrackedTask(id: id, task: task))
        return task
    }

    private func removeTrackedTask(_ id: UInt64, in queue: ReferenceWritableKeyPath<AppServices, [TrackedTask]>) {
        self[keyPath: queue].removeAll { $0.id == id }
    }

    private func cancelTrackedTasks(in queue: ReferenceWritableKeyPath<AppServices, [TrackedTask]>) {
        for entry in self[keyPath: queue] { entry.task.cancel() }
        self[keyPath: queue].removeAll()
    }

    /// An unfinished power command has exited and the manager has checked
    /// Low Power Mode against the journal. A lid event refused while it ran
    /// is replayed for the state of the latest lid event. If that has to
    /// wait, power and thermal rules still run on the corrected journal.
    ///
    /// The replay waits for a hinge change still in the observer's 2 s
    /// debounce. Delivered, that change runs the actions for the new state
    /// itself, and a replay before it would run them for the state it
    /// replaces (darken and freeze with the lid open, or restore with it
    /// closed). Dropped as a flap, the replay runs then.
    private func resyncAfterCommand(replayLid: Bool) {
        guard replayLid else {
            powerChanged()
            return
        }
        lid.whenSettled(requireReading: !simulatedLidEvent) { [weak self] delivered in
            guard let self, self.running, !delivered else { return }
            self.lidChanged(self.lastLidEvent, replay: true)
        }
        if lid.waitingForSettlement { powerChanged() }
    }

    private func lidChanged(_ closed: Bool, replay: Bool = false, simulated: Bool = false) {
        if !replay { simulatedLidEvent = simulated }
        lastLidEvent = closed
        status.lidClosed = closed
        guard let actions = lidActions else { return }
        // Invalidate queued actions in both directions at delivery time.
        postOpenSampleTask?.cancel()
        let event = closed && !replay ? actions.recordClose() : actions.lidEventArrived()
        let byDisplayLoss = !simulatedLidEvent && lid.closedByDisplayLoss
        enqueueTask(in: \.lidTasks) {
            guard actions.lidEvents == event else { return }
            if closed {
                await actions.onClose(event: event, byDisplayLoss: byDisplayLoss)
            } else {
                await actions.onOpen(event: event)
            }
            guard !Task.isCancelled, self.running, actions.lidEvents == event else { return }
            self.syncState()
            // The lid is a Low Power Mode cause (spec section 4): re-run the
            // floors now that the lid transaction is done. Queued on the
            // floor chain, so it stays serialized with battery events.
            self.powerChanged()
            if !closed { self.scheduleSampleAfterOpen() }
        }
    }

    /// A reading taken while the lid is closed is the darkened value, never
    /// the user's, so the sampler only runs with the lid open, not under a
    /// lid closed at a desk that counts as open. The sampler itself skips
    /// anything not trustworthy at that moment.
    private func sampleBrightnessIfLidOpen() {
        guard running, !lastLidEvent, lid.isPhysicallyOpen else { return }
        sampler.sample()
    }

    /// The keyboard backlight stays suppressed for a moment after the wake
    /// on lid open; a sample right then would be skipped, so wait 3 s. Off
    /// the lid chain so the next lid event is not held behind the wait.
    private func scheduleSampleAfterOpen() {
        postOpenSampleTask?.cancel()
        postOpenSampleTask = Task { @MainActor [weak self] in
            try? await Task.sleep(for: Self.postOpenSampleDelay)
            guard !Task.isCancelled else { return }
            self?.sampleBrightnessIfLidOpen()
        }
    }

    // A menu snapshot may still fail the debounce. During a pending replay
    // a previous close can keep our mode on, but cannot enable it again.
    private var lidClosedForPower: Bool {
        lastLidEvent && (!lid.waitingForSettlement || manager?.state.lowPowerSetByUs == true)
    }

    private func powerChanged() {
        syncPower()
        guard let floors else { return }
        let battery = power.battery
        let charging = power.isCharging
        let thermal = power.thermalState
        enqueueTask(in: \.floorTasks) {
            let closed = self.lidClosedForPower
            await floors.run(battery: battery, isCharging: charging, thermal: thermal, lidClosed: closed) {
                self.running && self.lidClosedForPower == closed
            }
            guard !Task.isCancelled, self.running else { return }
            self.syncState()
        }
    }

    private func syncPower() {
        status.batteryPercent = power.percent
        status.isCharging = power.isCharging
        status.thermalState = power.thermalState
    }

    private func syncState() {
        let s = manager?.effectiveState ?? .clean
        status.frozenCount = s.frozenPids.count
    }

    private func refreshBrowsers() async {
        let config = manager?.config ?? Config()
        let statuses = await browser.scan(config: config)
        status.browsers = statuses
        status.throttledBrowsers = browser.throttledBrowsers
    }
}

extension BrightnessSampler {
    /// Ties the sampler to `manager`'s journal (spec section 4). A device
    /// whose brightness is journaled is not read: it is at the 0 a lid
    /// close left, or at a level not yet decided, until its restore. An
    /// entry the manager settled but the journal has not taken yet does not
    /// count (`effectiveState`): the device is the user's again. The
    /// display is also not read while the journal on disk says Insomnia's
    /// own Low Power Mode is on, even once the mode is known off with that
    /// clear owed: the panel may still be on its way back from the mode,
    /// and the level written after it stays the sample until the clear
    /// lands. Each level the manager writes from the journal, or finds set
    /// since in place of a kept value, becomes the sample, so a lid close
    /// soon after journals that level and not a reading from before it.
    func follow(_ manager: SessionManager) {
        displayHeld = { [weak manager] in
            guard let manager else { return false }
            return manager.state.lowPowerSetByUs || manager.effectiveState.savedDisplayBrightness != nil
        }
        keyboardHeld = { [weak manager] in manager?.effectiveState.savedKeyboardBrightness != nil }
        manager.didSettleBrightness = { [weak self] display, keyboard in
            self?.record(display: display, keyboard: keyboard)
        }
    }
}
