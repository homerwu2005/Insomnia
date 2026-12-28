import Foundation
import UserNotifications

/// One `Timer` at endsAt − 5 min that posts the "5 minutes left" reminder.
/// Cancelled on end. Running unbundled (`swift run`)
/// there is no notification center to talk to; the reminder is logged.
@MainActor
final class ReminderScheduler {
    static let lead: TimeInterval = 5 * 60

    /// `nonisolated(unsafe)` so `deinit` is not isolated: on macOS 26.2 the
    /// Swift runtime aborts when running an isolated deinit.
    nonisolated(unsafe) private var timer: Timer?
    private(set) var scheduledFor: Date?
    private var authorizationRequested = false
    private let currentDeadline: () -> Date?
    private let candidate: () -> Session?
    private var scheduledSession: Session?
    private var delivered: Session?
    private(set) var generation: UInt64 = 0

    init(candidate: @escaping () -> Session? = { nil }, currentDeadline: @escaping () -> Date?) {
        self.candidate = candidate
        self.currentDeadline = currentDeadline
    }

    /// A one-shot timer with a weak self would keep firing after the
    /// controller is gone; invalidate it on deinit.
    deinit {
        timer?.invalidate()
        timer = nil
    }

    /// Bundled apps only: `UNUserNotificationCenter.current()` traps when
    /// there is no bundle proxy for the process.
    static var canNotify: Bool {
        Bundle.main.bundleIdentifier != nil && Bundle.main.bundleURL.pathExtension == "app"
    }

    /// Keep the timer in step with the session deadline.
    func sync(endsAt: Date?) {
        guard let endsAt else {
            cancel()
            return
        }
        let fireAt = endsAt.addingTimeInterval(-Self.lead)
        let target = candidate()
        if scheduledFor == fireAt && scheduledSession == target { return }
        cancel()
        if let target, delivered == target { return }
        guard fireAt > Date() else {
            // Less than five minutes to go: nothing to remind about.
            return
        }
        scheduledSession = target
        scheduledFor = fireAt
        schedule(at: fireAt, endsAt: endsAt)
        requestAuthorizationIfNeeded()
    }

    private func schedule(at date: Date, endsAt: Date) {
        let token = generation
        let t = Timer(fire: date, interval: 0, repeats: false) { [weak self] _ in
            Task { @MainActor in
                guard let self, self.consume(token, endsAt: endsAt, now: Date()) else { return }
                self.fire(endsAt: endsAt)
            }
        }
        t.tolerance = 5
        RunLoop.main.add(t, forMode: .common)
        timer = t
    }

    func cancel() {
        generation &+= 1
        timer?.invalidate()
        timer = nil
        scheduledFor = nil
        scheduledSession = nil
    }

    /// An invalidated timer may already have queued a main-actor task.
    /// After waking, only announce "5 minutes" during that minute.
    func consume(_ token: UInt64, endsAt: Date, now: Date) -> Bool {
        guard token == generation, let fireAt = scheduledFor else { return false }
        let target = scheduledSession
        cancel()
        guard now < endsAt, now.timeIntervalSince(fireAt) < 60,
              candidate() == target else { return false }
        let confirmed = currentDeadline()
        if now < fireAt {
            sync(endsAt: endsAt)
            return false
        }
        // Only an already armed reminder for this exact session can retry.
        // Keep its original due time so retries never extend the window.
        if confirmed == nil, let target {
            scheduledSession = target
            scheduledFor = fireAt
            schedule(at: now.addingTimeInterval(3), endsAt: endsAt)
            return false
        }
        guard confirmed == endsAt else { return false }
        delivered = target
        return true
    }

    private func fire(endsAt: Date) {
        let body = L10n.tr(
            "Sleep is restored at %@.",
            SessionMath.formatLocalDateTime(endsAt))
        Log.info("reminder: 5 minutes left")
        guard Self.canNotify else {
            Log.info("reminder not posted: not running from an app bundle")
            return
        }
        let content = UNMutableNotificationContent()
        content.title = L10n.tr("5 minutes left")
        content.body = body
        content.sound = .default
        let request = UNNotificationRequest(identifier: "insomnia.reminder", content: content, trigger: nil)
        UNUserNotificationCenter.current().add(request) { error in
            if let error {
                Log.error(Log.commandFailure("reminder notification failed", error))
            }
        }
    }

    private func requestAuthorizationIfNeeded() {
        guard !authorizationRequested, Self.canNotify else { return }
        authorizationRequested = true
        UNUserNotificationCenter.current().requestAuthorization(options: [.alert, .sound]) { granted, error in
            if let error {
                Log.error(Log.commandFailure("notification authorization failed", error))
            } else if !granted {
                Log.info("notifications not granted")
            }
        }
    }
}
