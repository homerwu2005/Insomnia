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
        let instant = ContinuousClock.now
        monitor.update(available: true, at: start, instant: instant)
        XCTAssertTrue(notifier.posts.isEmpty)
        monitor.update(available: false, at: start, instant: instant)
        monitor.update(available: false, at: start.addingTimeInterval(5), instant: instant.advanced(by: .seconds(5)))
        monitor.update(available: true, at: start.addingTimeInterval(65), instant: instant.advanced(by: .seconds(65)))
        monitor.update(available: true, at: start.addingTimeInterval(66), instant: instant.advanced(by: .seconds(66)))
        monitor.update(available: false, at: start.addingTimeInterval(67), instant: instant.advanced(by: .seconds(67)))
        monitor.update(available: true, at: start.addingTimeInterval(69), instant: instant.advanced(by: .seconds(69)))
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

extension NetworkMonitorTests {
    func testClockCorrectionsDoNotChangeElapsedTime() throws {
        let home = TempHome()
        defer { home.destroy() }
        let notifier = RecordingNotifier()
        let monitor = NetworkMonitor(paths: home.paths, notifier: notifier)
        var gaps: [TimeInterval] = []
        monitor.onRecovered = { gaps.append($0) }
        let start = Date(timeIntervalSince1970: 1_800_000_000)
        let instant = ContinuousClock.now
        for (index, jump) in [-3600.0, 3600.0].enumerated() {
            let tick = instant.advanced(by: .seconds(index * 20))
            monitor.update(available: false, at: start, instant: tick)
            monitor.update(available: true, at: start.addingTimeInterval(jump), instant: tick.advanced(by: .seconds(12)))
        }
        XCTAssertEqual(gaps, [12, 12])
        XCTAssertEqual(notifier.posts.last?.body, "Network was down 12s.")
        let log = try String(contentsOf: home.paths.handoffsLog, encoding: .utf8)
        XCTAssertEqual(log.components(separatedBy: "gap=12s").count, 3)
    }
}
