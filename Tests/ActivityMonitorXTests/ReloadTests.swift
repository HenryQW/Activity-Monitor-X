@testable import ActivityMonitorX
@testable import AMXCore
import Foundation
import GRDB
import Testing

/// When the history loads again, and what a load does to the span.
@MainActor @Suite(.serialized) final class ReloadTests {
    private let path = NSTemporaryDirectory() + "amx-reload-\(UUID().uuidString).sqlite"
    private let writer: DatabaseQueue
    private let history = HistoryModel()
    private let app = AppKey(key: "/Applications/A.app", name: "A")

    /// One process with a value every minute for the last 25 hours.
    init() throws {
        writer = try Store.openWriter(path: path)
        let now = Date().timeIntervalSince1970
        try writer.write { db in
            try db.execute(sql: """
                INSERT INTO processes(id, pid, start_time, name, app_path, app_name, translated, first_seen, last_seen)
                VALUES (1, 100, 0, 'a', '/Applications/A.app', 'A', 0, 0, ?)
                """, arguments: [now])
            for m in 0..<1500 {
                try db.execute(sql: "INSERT INTO process_minute(process_id, bucket, samples, cpu_avg, cpu_max) VALUES (1, ?, 12, ?, 60)",
                               arguments: [(now / 60).rounded(.down) * 60 - Double(m) * 60, Double(m % 50)])
            }
        }
        history.pool = try Store.openReader(path: path)
    }

    deinit { for suffix in ["", "-wal", "-shm"] { try? FileManager.default.removeItem(atPath: path + suffix) } }

    private func wait(_ what: Comment, until done: () -> Bool) async throws {
        let clock = ContinuousClock(), deadline = clock.now + .seconds(10)
        while !done() {
            try #require(clock.now < deadline, what)
            try await Task.sleep(for: .milliseconds(20))
        }
    }

    /// Loads the range ending now.
    private func load() async throws {
        let before = history.end
        history.reload()
        try await wait("the load lands") { history.end > before && history.state == .ready }
    }

    @Test func dayReloadsEveryTwoMinutes() {
        #expect(!HistorySource.minute.isDue(now: 1119, requestedAt: 1000))
        #expect(HistorySource.minute.isDue(now: 1120, requestedAt: 1000))
        #expect(HistorySource.raw.isDue(now: 1015, requestedAt: 1000))
    }

    /// The alert came after the load, and its range and metric are the ones on the screen.
    @Test func newerAlertLoadsAtOnce() async throws {
        try await load()
        var rules = AlertRules()
        rules.systemCPU.minutes = 90
        let ts = Date().timeIntervalSince1970
        try await writer.write { db in
            try db.execute(sql: "INSERT INTO events(id, ts, kind, severity, message, rule) VALUES (7, ?, 'alert', 1, 'CPU', ?)",
                           arguments: [ts, RuleName.systemCPU])
        }
        let event = EventMark(id: 7, ts: ts, kind: "alert", severity: 1, message: "CPU", app: app, rule: RuleName.systemCPU)
        Selection().reveal(event, history: history, rules: rules)
        #expect(history.range == .day && history.metric == .cpu)
        try await wait("the alert's mark shows") { history.events.contains { $0.id == 7 } }
        #expect(history.span?.contains(ts) == true)
        #expect(history.rank(of: app) != nil)
    }

    /// 24H moves on with each load: a span at its old edge keeps the part inside, one outside it goes.
    @Test func spanStaysInsideTheRange() async throws {
        try await load()
        let first = history.start
        history.span = first...(first + 3600)
        try await load()
        #expect(history.start > first)
        #expect(history.span == history.start...(first + 3600))
        history.span = (history.start - 60)...(history.start - 1)
        try await load()
        #expect(history.span == nil)
        #expect(history.ranking.map(\.app.key) == [app.key])
    }
}
