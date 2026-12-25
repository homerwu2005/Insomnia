import XCTest
@testable import Insomnia

@MainActor
final class NetworkMonitorTests: XCTestCase {
    override func setUp() async throws { resetTestGlobals() }

    func testOnlyChangesNotifyAndEachRecoveryRecordsOneGap() throws {
        let home = TempHome()
        defer { home.destroy() }
        let notifier = RecordingNotifier()
        let monitor = NetworkMonitor(paths: home.paths, notifier: notifier)
        var states: [Bool] = []
        var gaps: [TimeInterval] = []
        monitor.onAvailability = { states.append($0) }
        monitor.onRecovered = { gaps.append($0) }
        let start = Date(timeIntervalSince1970: 1_800_000_000)
        monitor.update(available: true, at: start)
        XCTAssertTrue(notifier.posts.isEmpty)
        monitor.update(available: false, at: start)
        monitor.update(available: false, at: start.addingTimeInterval(5))
        monitor.update(available: true, at: start.addingTimeInterval(65))
        monitor.update(available: true, at: start.addingTimeInterval(66))
        monitor.update(available: false, at: start.addingTimeInterval(67))
        monitor.update(available: true, at: start.addingTimeInterval(69))
        XCTAssertEqual(states, [true, false, true, false, true])
        XCTAssertEqual(gaps, [65, 2])
        XCTAssertEqual(notifier.posts.map(\.title), [
            "Network unavailable", "Network recovered", "Network unavailable", "Network recovered",
        ])
        XCTAssertEqual(notifier.posts.last?.body, "Network was down 2s.")
        let log = try String(contentsOf: home.paths.handoffsLog, encoding: .utf8)
        XCTAssertEqual(log.split(separator: "\n").count, 2)
        XCTAssertTrue(log.contains("gap=65s"))
        XCTAssertTrue(log.contains("gap=2s"))
    }

    func testStartingOfflineAndStoppingBeforeRecovery() {
        let home = TempHome()
        defer { home.destroy() }
        let notifier = RecordingNotifier()
        let monitor = NetworkMonitor(paths: home.paths, notifier: notifier)
        monitor.update(available: false, at: Date())
        monitor.stop()
        monitor.update(available: true, at: Date())
        XCTAssertEqual(notifier.posts.map(\.title), ["Network unavailable"])
        XCTAssertFalse(FileManager.default.fileExists(atPath: home.paths.handoffsLog.path))
    }
}
