import AppKit
import IOKit
import IOKit.graphics

/// The lid as the registry and the display list report it. `closedAtDesk`
/// is a closed lid with an external display connected: closed-display
/// mode, the Mac in use at a desk. `closedDisplaysUnknown` is a closed lid
/// whose display list could not be read, at a desk or not.
enum LidReading: Equatable, Sendable {
    case open
    case closedAtDesk
    case closed
    case closedDisplaysUnknown

    /// Startup and the observer use the same transition. At a desk only
    /// a close caused by losing the display can be undone by its return.
    func countsAsClosed(after previous: Bool, reopenAtDesk: @autoclosure () -> Bool = false) -> Bool {
        switch self {
        case .open: false
        case .closed: true
        case .closedAtDesk: previous && !reopenAtDesk()
        case .closedDisplaysUnknown: previous
        }
    }
}

/// Spec section 3: IOKit interest notification on `IOPMrootDomain`, and
/// AppKit's screen-parameters notification for displays that come and go.
/// Missing samples never imply a transition. Retry until a reliable
/// sample arrives. Registration has a separate retry so valid samples
/// from screen events cannot accidentally cancel it.
///
/// A lid closed at a desk keeps the state delivered before it: closed with
/// an external display connected, it stays open, and the countdown and the
/// apps keep running; closed in a bag, it stays closed when a display is
/// plugged in, until the lid opens and the built-in panel can be lit
/// again. Unplugging the last external display of a lid closed at a desk
/// delivers the close (`closedByDisplayLoss`), and plugging one in again
/// the open. A closed lid whose display list cannot be read keeps the
/// state delivered before it too, and drops a change waiting out the
/// debounce, since it may be at a desk or in a bag.
@MainActor
final class LidObserver {
    nonisolated static let debounce: TimeInterval = 2
    /// Posted when a display comes, goes or changes.
    nonisolated static let displaysChanged = NSApplication.didChangeScreenParametersNotification
    nonisolated static let clamshellKey = "AppleClamshellState"

    /// Called on the main actor after the debounce, with `true` for closed.
    var onChange: ((Bool) -> Void)?
    /// Whether the journal holds a saved display or keyboard brightness.
    /// Only a lid open may restore one, so while it does, a display plugged
    /// in again leaves a lid closed by its unplugging closed.
    var brightnessJournaled: () -> Bool = { false }

    /// Last delivered state, refreshed from the registry when read. A
    /// closed lid whose display list cannot be read keeps it.
    var isClosed: Bool {
        read().map(counts) ?? lastDelivered
    }

    /// The lid is down, whether it counts as closed or not, and whether its
    /// display list reads or not: the built-in panel and keyboard are under
    /// it.
    var isShut: Bool {
        read().map { $0 != .open } ?? (displaysUnknown || pending == true || lastDelivered || lastReading == .closedAtDesk)
    }

    private let read: () -> LidReading?
    private let debounce: TimeInterval
    private var lastDelivered: Bool = false
    /// The close delivered last came from the last external display going
    /// away under a lid already shut: a display plugged in again opens it,
    /// unless a saved brightness waits for the lid to open.
    private(set) var closedByDisplayLoss = false
    private var pendingByDisplayLoss = false
    /// The last reading other than `closedDisplaysUnknown`: a display list
    /// that cannot be read tells nothing new about the lid.
    private var lastReading: LidReading?
    /// The lid has read closed at a desk since it last read open, at an
    /// event or when the debounce ended, so a close now comes from its last
    /// external display going away. Kept through unreadable display lists.
    private var atDeskSinceOpen = false
    private var pending: Bool?
    /// During startup the debounce can run, but only a committed session
    /// can accept a change. Re-read the hinge when delivery is enabled.
    private var preparing = false
    private var debounceTimer: Timer?
    private var settledWaiter: ((Bool) -> Void)?
    var waitingForSettlement: Bool { settledWaiter != nil }
    private var needsFreshReading = false
    /// The lid reads closed and its display list cannot be read: logged
    /// once when that starts and once when it ends.
    private var displaysUnknown = false
    private var retryTimer: Timer?
    private var retryTicket = 0
    private var debounceTicket = 0
    private var missingReads = 0
    private var monitoringFailed = false
    var expectsHinge: () -> Bool = { false }
    private var unknownHardware: Bool {
        lastReading == nil && !displaysUnknown && !lastDelivered && pending == nil && !expectsHinge()
    }

    private func updateMonitoringWarning() {
        guard !preparing else { return }
        // Neither successful registration nor one good sample proves
        // both the event stream and the sensor are working.
        let failed = registrationTimer != nil || (missingReads >= 2 && !unknownHardware)
        guard failed != monitoringFailed else { return }
        monitoringFailed = failed
        onMonitoringFailure?(failed)
    }

    private var registrationTimer: Timer?
    private var generation = 0
    var onMonitoringFailure: ((Bool) -> Void)?
    private let register: (() -> Bool)?

    private var port: IONotificationPortRef?
    private var service: io_service_t = 0
    private var notification: io_object_t = 0
    private var screensObserver: NSObjectProtocol?

    /// `read` and `debounce` are injectable for tests; the app uses the
    /// registry and the 2 s debounce.
    init(read: @escaping () -> LidReading? = LidObserver.readLid, debounce: TimeInterval = LidObserver.debounce,
         register: (() -> Bool)? = nil, physicalOnly: Bool = false) {
        self.register = register
        // Workday eligibility follows the hinge even at a desk, including
        // when macOS cannot enumerate external displays.
        if physicalOnly {
            self.read = { read().map { $0 == .open ? .open : .closed } }
        } else {
            self.read = read
        }
        self.debounce = debounce
    }

    /// Registry and display list; nil when the lid is unavailable. The
    /// display list is read for a closed lid only.
    nonisolated static func readLid() -> LidReading? {
        let closed = readClamshellState()
        return reading(closed: closed, externalDisplay: closed == true ? readExternalDisplay() : nil)
    }

    /// Pure registry read: true = closed, false = open, nil = unavailable
    /// (no IOPMrootDomain or no clamshell, e.g. a desktop). A lid closed at
    /// a desk reads closed here.
    nonisolated static func readClamshellState() -> Bool? {
        readRootDomainBool(clamshellKey)
    }

    /// A boolean property of IOPMrootDomain; nil when the service or the
    /// property is missing.
    nonisolated static func readRootDomainBool(_ key: String) -> Bool? {
        let service = IOServiceGetMatchingService(kIOMainPortDefault, IOServiceMatching("IOPMrootDomain"))
        guard service != 0 else { return nil }
        defer { IOObjectRelease(service) }
        guard let value = IORegistryEntryCreateCFProperty(service, key as CFString, kCFAllocatorDefault, 0)?.takeRetainedValue() else {
            return nil
        }
        return (value as? Bool) ?? ((value as? NSNumber)?.boolValue)
    }

    /// `externalDisplay` nil is a display list that could not be read.
    nonisolated static func reading(closed: Bool?, externalDisplay: Bool?) -> LidReading? {
        guard let closed else { return nil }
        guard closed else { return .open }
        switch externalDisplay {
        case true?: return .closedAtDesk
        case false?: return .closed
        case nil: return .closedDisplaysUnknown
        }
    }

    /// A display other than the built-in panel is online, asleep or not;
    /// nil when the display list cannot be read. With the lid closed and
    /// nothing plugged in, macOS keeps a stand-in display online, of vendor
    /// `kDisplayVendorIDUnknown` (`unkn`): it is not one.
    nonisolated static func readExternalDisplay() -> Bool? {
        guard let ids = DisplayPower.onlineDisplayIDs() else { return nil }
        return ids.contains { isExternal(builtIn: CGDisplayIsBuiltin($0) != 0, vendor: CGDisplayVendorNumber($0)) }
    }

    nonisolated static func isExternal(builtIn: Bool, vendor: UInt32) -> Bool {
        !builtIn && vendor != UInt32(kDisplayVendorIDUnknown)
    }

    /// Whether `reading` counts as closed: a lid closed at a desk keeps the
    /// state delivered last, unless the display going away closed it, and
    /// so does a closed lid whose display list cannot be read.
    private func counts(_ reading: LidReading) -> Bool {
        reading.countsAsClosed(after: lastDelivered, reopenAtDesk: closedByDisplayLoss && !brightnessJournaled())
    }

    /// Seed only the state already handled by the caller. Never swallow
    /// a transition that happened between its read and registration.
    func seed(closed: Bool) {
        seed(position: closed ? .closed : .open)
    }

    func seed(position: LidPosition) {
        lastDelivered = position != .open
        closedByDisplayLoss = position == .displayLoss
        atDeskSinceOpen = closedByDisplayLoss || (preparing && atDeskSinceOpen)
        handleInterest()
        if displaysUnknown && !lastDelivered { atDeskSinceOpen = true }
    }

    /// The caller already acted on this baseline. Even the first
    /// sample after registration can represent a new hinge event.
    func start(closed: Bool = false) {
        start(position: closed ? .closed : .open)
    }

    /// An open baseline can still become a close while the backstop or
    /// pmset is starting. Preserve a desk seen before the lock wait, too.
    func prepareForSession(initial: LidReading?) {
        guard screensObserver == nil else { return }
        preparing = true
        atDeskSinceOpen = initial == .closedAtDesk || initial == .closedDisplaysUnknown
        beginMonitoring(position: .open)
    }

    func start(position: LidPosition) {
        if preparing {
            preparing = false
            handleInterest()
            updateMonitoringWarning()
            return
        }
        beginMonitoring(position: position)
    }

    private func beginMonitoring(position: LidPosition) {
        guard screensObserver == nil else { return }
        screensObserver = NotificationCenter.default.addObserver(forName: Self.displaysChanged, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.handleInterest() }
        }
        install(baseline: position)
    }

    private func install(baseline: LidPosition? = nil) {
        let installed = register?() ?? registerInterest()
        if !installed {
            unregister()
            let ticket = generation
            let timer = Timer(timeInterval: debounce, repeats: false) { [weak self] _ in
                Task { @MainActor in
                    guard let self, self.generation == ticket else { return }
                    self.registrationTimer = nil
                    self.install()
                }
            }
            registrationTimer = timer
            RunLoop.main.add(timer, forMode: .common)
        }
        if let baseline { seed(position: baseline) } else { handleInterest() }
        updateMonitoringWarning()
    }

    private func registerInterest() -> Bool {
        service = IOServiceGetMatchingService(kIOMainPortDefault, IOServiceMatching("IOPMrootDomain"))
        guard service != 0 else {
            Log.error("lid observer: IOPMrootDomain not found")
            return false
        }
        guard let p = IONotificationPortCreate(kIOMainPortDefault) else {
            Log.error("lid observer: IONotificationPortCreate failed")
            IOObjectRelease(service)
            service = 0
            return false
        }
        port = p
        let source = IONotificationPortGetRunLoopSource(p).takeUnretainedValue()
        CFRunLoopAddSource(CFRunLoopGetMain(), source, .commonModes)

        let refcon = Unmanaged.passUnretained(self).toOpaque()
        let kr = IOServiceAddInterestNotification(p, service, kIOGeneralInterest, Self.callback, refcon, &notification)
        guard kr == KERN_SUCCESS else {
            Log.error("lid observer: IOServiceAddInterestNotification failed (\(kr))")
            return false
        }
        return true
    }

    func stop() {
        preparing = false
        if let screensObserver {
            NotificationCenter.default.removeObserver(screensObserver)
            self.screensObserver = nil
        }
        generation += 1
        registrationTimer?.invalidate()
        registrationTimer = nil
        debounceTicket += 1
        debounceTimer?.invalidate()
        debounceTimer = nil
        pending = nil
        settledWaiter = nil
        needsFreshReading = false
        retryTimer?.invalidate()
        retryTimer = nil
        displaysUnknown = false
        missingReads = 0
        lastReading = nil
        atDeskSinceOpen = false
        closedByDisplayLoss = false
        unregister()
        updateMonitoringWarning()
    }

    private func unregister() {
        if notification != 0 {
            IOObjectRelease(notification)
            notification = 0
        }
        if let p = port {
            let source = IONotificationPortGetRunLoopSource(p).takeUnretainedValue()
            CFRunLoopRemoveSource(CFRunLoopGetMain(), source, .commonModes)
            IONotificationPortDestroy(p)
            port = nil
        }
        if service != 0 {
            IOObjectRelease(service)
            service = 0
        }
    }

    /// Runs `body` once no lid change is waiting out the debounce: at once
    /// if none is, otherwise when the change is delivered (`true`, after
    /// `onChange` has run) or dropped as a flap (`false`). A caller that
    /// acts on the lid state waits here so it never acts on the state a
    /// pending change is about to replace. One waiter at a time: a newer
    /// one replaces it. `stop` drops it.
    func whenSettled(requireReading: Bool = false, _ body: @escaping (_ delivered: Bool) -> Void) {
        settledWaiter = body
        needsFreshReading = requireReading
        if requireReading {
            // A deferred action may outlive its original hinge event.
            // Keep the waiter across unknown samples until a fresh reading
            // confirms the target or the observer delivers its replacement.
            handleInterest()
        } else if pending == nil {
            settled(delivered: false)
        }
    }

    /// Any message from IOPMrootDomain, or a change of screens: re-read and
    /// debounce. Internal so a test can deliver one.
    func handleInterest() {
        guard let reading = read() else {
            retryRead()
            return
        }
        guard reading != .closedDisplaysUnknown else {
            readDisplaysAgainLater()
            return
        }
        endDisplaysUnknown(reading)
        if let pending, debounceTimer == nil {
            // Keep a mature candidate until activation. A reversal still
            // drops it immediately so the next close gets a full debounce.
            if preparing, counts(reading) == pending {
                record(reading)
                return
            }
            confirm(pending, reading: reading)
            return
        }
        let displayLoss = record(reading)
        let now = counts(reading)
        guard now != lastDelivered else {
            // Flapped back to the delivered state; drop the pending change.
            dropPending()
            return
        }
        guard pending != now else { return }
        pending = now
        pendingByDisplayLoss = displayLoss
        debounceTimer?.invalidate()
        debounceTicket += 1
        let ticket = debounceTicket
        let timer = Timer(timeInterval: debounce, repeats: false) { [weak self] _ in
            Task { @MainActor in
                guard let self, self.debounceTicket == ticket, self.debounceTimer != nil else { return }
                self.debounceTimer = nil
                self.handleInterest()
            }
        }
        RunLoop.main.add(timer, forMode: .common)
        debounceTimer = timer
    }

    // MARK: Private

    private static let callback: IOServiceInterestCallback = { refcon, _, _, _ in
        guard let refcon else { return }
        let observer = Unmanaged<LidObserver>.fromOpaque(refcon).takeUnretainedValue()
        MainActor.assumeIsolated { observer.handleInterest() }
    }

    private func confirm(_ candidate: Bool, reading: LidReading) {
        pending = nil
        record(reading)
        let now = counts(reading)
        guard now == candidate, now != lastDelivered else {
            Log.info("lid observer: change flapped within \(Int(debounce)) s, ignored")
            settled(delivered: false)
            return
        }
        lastDelivered = now
        closedByDisplayLoss = now && pendingByDisplayLoss
        Log.info("lid \(now ? "closed" : "open")")
        onChange?(now)
        settled(delivered: true)
    }

    /// Takes a reading other than `closedDisplaysUnknown` into the lid's
    /// history, at an event or when the debounce ends, whether the reading
    /// keeps a waiting change or drops it. Returns whether a close now
    /// comes from the lid's last external display going away.
    @discardableResult
    private func record(_ reading: LidReading) -> Bool {
        let displayLoss = reading == .closed && atDeskSinceOpen
        if reading == .closedAtDesk, lastReading != .closedAtDesk {
            Log.info("lid \(Self.atDesk(counted: counts(.closedAtDesk)))")
        } else if displayLoss, lastReading != .closed {
            Log.info("lid closed, and its last external display is gone")
        }
        switch reading {
        case .open: atDeskSinceOpen = false
        case .closedAtDesk: atDeskSinceOpen = true
        case .closed, .closedDisplaysUnknown: break
        }
        lastReading = reading
        return displayLoss
    }

    /// The lid reads closed and its display list cannot be read, so it may
    /// be at a desk or in a bag: the observer keeps the state delivered
    /// last, drops a change waiting out the debounce, and reads the lid
    /// again after the debounce with no event needed. It keeps a read
    /// already armed, so events that keep coming do not put it off.
    private func readDisplaysAgainLater() {
        if !displaysUnknown {
            displaysUnknown = true
            Log.info("lid closed, display list unreadable; reading it again in \(Int(debounce)) s")
        }
        dropPending()
        retryRead()
    }

    private func retryRead() {
        guard retryTimer == nil else { return }
        // Desktops may never report a hinge. Back off only while no
        // physical lid has been seen and there is no change to confirm.
        missingReads = min(missingReads + 1, 6)
        updateMonitoringWarning()
        let delay = unknownHardware ? min(60, debounce * Double(1 << max(0, missingReads - 1))) : debounce
        retryTicket += 1
        let ticket = retryTicket
        let timer = Timer(timeInterval: delay, repeats: false) { [weak self] _ in
            Task { @MainActor in self?.retryTimerFired(ticket) }
        }
        RunLoop.main.add(timer, forMode: .common)
        retryTimer = timer
    }

    private func retryTimerFired(_ ticket: Int) {
        guard ticket == retryTicket, retryTimer != nil else { return }
        retryTimer = nil
        handleInterest()
    }

    /// A conclusive reading cancels both kinds of sample retry.
    private func endDisplaysUnknown(_ reading: LidReading) {
        missingReads = 0
        updateMonitoringWarning()
        retryTimer?.invalidate()
        retryTimer = nil
        guard displaysUnknown else { return }
        displaysUnknown = false
        Log.info(reading == .open ? "lid opened before its display list could be read" : "lid display list readable again")
    }

    /// Drops a change waiting out the debounce and tells the waiter.
    private func dropPending() {
        guard pending != nil || needsFreshReading else { return }
        pending = nil
        debounceTimer?.invalidate()
        debounceTimer = nil
        settled(delivered: false)
    }

    private static func atDesk(counted closed: Bool) -> String {
        "closed with an external display connected: \(closed ? "still counted as closed until it opens" : "counted as open")"
    }

    private func settled(delivered: Bool) {
        guard !needsFreshReading || !displaysUnknown else { return }
        needsFreshReading = false
        let waiter = settledWaiter
        settledWaiter = nil
        waiter?(delivered)
    }
}

/// Lid changes that held through the debounce, delivered on the main
/// actor. `SessionManager` watches the lid with one while a closed lid's
/// sleep is owed, apart from the session's own observer, which stops with
/// the end.
@MainActor
protocol LidWatching: AnyObject {
    /// Called with `true` for closed.
    var onChange: ((Bool) -> Void)? { get set }
    /// `closed`: whether a lid closed at a desk counts as closed to start
    /// with (`LidObserver.seed`).
    func start(closed: Bool)
    func stop()
}

extension LidObserver: LidWatching {}

/// Delivers nothing, for a manager built without a lid.
@MainActor
final class NoopLidWatcher: LidWatching {
    var onChange: ((Bool) -> Void)?
    func start(closed: Bool) {}
    func stop() {}
}
