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
    private(set) var generation: UInt64 = 0

    init(currentDeadline: @escaping () -> Date?) {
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
        if scheduledFor == fireAt { return }
        cancel()
        guard fireAt > Date() else {
            // Less than five minutes to go: nothing to remind about.
            return
        }
        let token = generation
        let t = Timer(fire: fireAt, interval: 0, repeats: false) { [weak self] _ in
            Task { @MainActor in
                guard let self, self.consume(token, endsAt: endsAt, now: Date()) else { return }
                self.fire(endsAt: endsAt)
            }
        }
        t.tolerance = 5
        RunLoop.main.add(t, forMode: .common)
        timer = t
        scheduledFor = fireAt
        requestAuthorizationIfNeeded()
    }

    func cancel() {
        generation &+= 1
        timer?.invalidate()
        timer = nil
        scheduledFor = nil
    }

    /// An invalidated timer may already have queued a main-actor task.
    /// After waking, only announce "5 minutes" during that minute.
    func consume(_ token: UInt64, endsAt: Date, now: Date) -> Bool {
        guard token == generation, let fireAt = scheduledFor else { return false }
        cancel()
        guard currentDeadline() == endsAt else { return false }
        if now < fireAt {
            sync(endsAt: endsAt)
            return false
        }
        return now < endsAt && now.timeIntervalSince(fireAt) < 60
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
                Log.error("reminder notification failed: \(error.localizedDescription)")
            }
        }
    }

    private func requestAuthorizationIfNeeded() {
        guard !authorizationRequested, Self.canNotify else { return }
        authorizationRequested = true
        UNUserNotificationCenter.current().requestAuthorization(options: [.alert, .sound]) { granted, error in
            if let error {
                Log.error("notification authorization failed: \(error.localizedDescription)")
            } else if !granted {
                Log.info("notifications not granted")
            }
        }
    }
}
