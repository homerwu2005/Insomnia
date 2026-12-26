import Foundation
import Network

/// Follow the default path across all interfaces. macOS owns network selection.
@MainActor
final class NetworkMonitor {
    private let paths: Paths
    private let notifier: any Notifying
    private var monitor: NWPathMonitor?
    private var outageStart: (wall: Date, instant: ContinuousClock.Instant)?
    private var available: Bool?
    var onAvailability: ((Bool) -> Void)?
    var onRecovered: ((TimeInterval) -> Void)?

    init(paths: Paths, notifier: any Notifying) {
        self.paths = paths
        self.notifier = notifier
    }

    func start() {
        guard monitor == nil else { return }
        let source = NWPathMonitor()
        monitor = source
        source.pathUpdateHandler = { [weak self, weak source] path in
            let satisfied = path.status == .satisfied
            DispatchQueue.main.async {
                guard let self, let source, self.monitor === source else { return }
                self.update(available: satisfied, at: Date())
            }
        }
        source.start(queue: .main)
    }

    func stop() {
        monitor?.cancel()
        monitor = nil
        outageStart = nil
        available = nil
    }

    func update(available nowAvailable: Bool, at now: Date, instant: ContinuousClock.Instant = .now) {
        guard available != nowAvailable else { return }
        available = nowAvailable
        onAvailability?(nowAvailable)
        guard nowAvailable else {
            outageStart = (now, instant)
            notifier.post(title: "Network unavailable".l10n, body: "Waiting for macOS to restore connectivity.".l10n)
            return
        }
        guard let start = outageStart else { return }
        outageStart = nil
        // Wall time can jump during an outage. ContinuousClock includes sleep.
        let elapsed = start.instant.duration(to: instant).components
        let gap = max(0, Double(elapsed.seconds) + Double(elapsed.attoseconds) / 1e18)
        onRecovered?(gap)
        notifier.post(title: "Network recovered".l10n, body: L10n.tr("Network was down %@.", Self.humanGap(gap)))
        do {
            try OwnerOnly.appendToLog(Self.logLine(start: start.wall, end: now, gap: gap) + "\n", at: paths.handoffsLog)
        } catch {
            Log.error("handoffs.log write failed (code \((error as NSError).code))")
        }
    }

    /// One handoffs.log line per outage, with short local date-times.
    static func logLine(start: Date, end: Date, gap: TimeInterval) -> String {
        let endText = SessionMath.formatLocalDateTime(end, includeSeconds: true)
        let startText = SessionMath.formatLocalDateTime(start, includeSeconds: true)
        return "\(endText) outage start=\(startText) end=\(endText) gap=\(Int(gap.rounded()))s"
    }

    /// "2m 10s", "45s", "1h 2m 3s".
    static func humanGap(_ gap: TimeInterval) -> String {
        let total = Int(gap.rounded())
        let h = total / 3600, m = (total % 3600) / 60, s = total % 60
        var parts: [String] = []
        if h > 0 { parts.append("\(h)h") }
        if m > 0 { parts.append("\(m)m") }
        if s > 0 || parts.isEmpty { parts.append("\(s)s") }
        return parts.joined(separator: " ")
    }
}
