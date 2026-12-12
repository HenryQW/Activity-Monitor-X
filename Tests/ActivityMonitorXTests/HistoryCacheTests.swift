@testable import ActivityMonitorX
@testable import AMXCore
import Foundation
import GRDB
import Observation
import Testing

/// A week of 1,160 long-lived processes over 120 apps (400 write every hour), plus `n` short processes of one app, one
/// hour row each.
@MainActor @Suite(.serialized) struct HistoryCacheTests {
    private final class Flag: @unchecked Sendable { var on = false }

    static let app = AppKey(key: "/Applications/A1.app", name: "A1")
    static let week = 7 * 86_400.0
    /// On the hour, so rows fill the hour tier's buckets; 2 days back, so a window a day later is still in the past.
    static let end = ((Date().timeIntervalSince1970 - 2 * 86_400) / 3600).rounded(.down) * 3600

    /// The fixture's path; the short processes spread evenly from a week before `end` over `days`.
    private static func fixture(n: Int, names: Int, days: Double) throws -> String {
        let path = NSTemporaryDirectory() + "amx-cache-\(UUID().uuidString).sqlite"
        let start = end - week
        try Store.openWriter(path: path).write { db in
            let process = try db.makeStatement(sql: """
                INSERT INTO processes(id, pid, start_time, name, app_path, app_name, translated, first_seen, last_seen)
                VALUES (?, ?, ?, ?, ?, ?, 0, ?, ?)
                """)
            let row = try db.makeStatement(sql: "INSERT INTO process_hour(process_id, bucket, samples, cpu_avg, cpu_max) VALUES (?, ?, 60, ?, ?)")
            for id in 1...1160 {
                try process.execute(arguments: [id, id, 0, "p\(id)", "/Applications/A\(id % 120).app", "A\(id % 120)", 0, end + 86_400])
                if id <= 400 { for h in 0..<192 { try row.execute(arguments: [id, start + Double(h) * 3600, Double(h % 50), 60]) } }
            }
            for i in 0..<n {
                let id = 1161 + i, s = start + Double(i) * days * 86_400 / Double(n)
                try process.execute(arguments: [id, id, s, "t\(i % names)", "/Applications/A1.app", "A1", s, s + 20])
                try row.execute(arguments: [id, (s / 3600).rounded(.down) * 3600, 1, 5])
            }
        }
        return path
    }

    private static func remove(_ path: String) {
        for suffix in ["", "-wal", "-shm"] { try? FileManager.default.removeItem(atPath: path + suffix) }
    }

    /// Waits until the load for a window ending at `to` has landed.
    private static func land(_ history: HistoryModel, to: Double) async throws {
        let clock = ContinuousClock(), deadline = clock.now + .seconds(300)
        while history.end != to || history.state != .ready {
            try #require(clock.now < deadline, "no load landed: \(history.state)")
            try await Task.sleep(for: .milliseconds(20))
        }
    }

    /// A new model on `path`, showing the window once its load has landed.
    private static func model(_ path: String, from: Double, to: Double) async throws -> HistoryModel {
        let history = HistoryModel()
        history.pool = try Store.openReader(path: path)
        history.show(from: from, to: to)
        try await land(history, to: to)
        return history
    }

    private static func values(_ series: [SeriesPoint]) -> [[Double]] { series.map { [$0.bucket, $0.value] } }
    private static func ids(_ launches: [LaunchEvent]) -> [String] { launches.map(\.id) }
    /// The same processes and totals: the totals add in dictionary order, so their last bits vary from one ranking to the next.
    private static func same(_ a: AppRank?, _ b: AppRank?) -> Bool {
        guard let a, let b else { return a == nil && b == nil }
        return a.processes == b.processes && abs(a.average - b.average) <= 1e-9 * b.average && abs(a.peak - b.peak) <= 1e-9 * b.peak
    }

    /// A new range clears the series at once: before its load lands, the series has the new range's bucket.
    @Test func rangeChangeClearsTheSeries() async throws {
        let path = try Self.fixture(n: 1_000, names: 1, days: 7)
        defer { Self.remove(path) }
        let history = try await Self.model(path, from: Self.end - Self.week, to: Self.end)
        let week = history.series(of: Self.app)
        try #require(week.count > 2 && history.range != .day)
        history.range = .day
        let day = history.series(of: Self.app)
        #expect(day.count > 2 && day[1].bucket - day[0].bucket == HistoryRange.day.chartBucket)
        #expect(day[1].bucket - day[0].bucket != week[1].bucket - week[0].bucket)
    }

    /// A second call is a cache hit; a new span, and a new window with other data, give what a new model computes.
    @Test func appValuesAreCachedUntilAnInputChanges() async throws {
        let path = try Self.fixture(n: 30_000, names: 10, days: 8)
        defer { Self.remove(path) }
        let (app, start) = (Self.app, Self.end - Self.week)
        let history = try await Self.model(path, from: start, to: Self.end)
        let (rank, series, launches) = (history.rank(of: app), history.series(of: app), history.launches(of: app))
        let clock = ContinuousClock(), t = clock.now
        let again = (history.rank(of: app), history.series(of: app), history.launches(of: app))
        #expect(clock.now - t < .milliseconds(5))
        #expect(Self.same(again.0, rank) && Self.values(again.1) == Self.values(series) && Self.ids(again.2) == Self.ids(launches))

        // A span changes the rank and the launches, not the series (it covers the range).
        let span = (Self.end - 86_400)...Self.end
        history.span = span
        let fresh = try await Self.model(path, from: start, to: Self.end)
        fresh.span = span
        #expect(!Self.same(fresh.rank(of: app), rank) && fresh.launches(of: app).count < launches.count)
        #expect(Self.same(history.rank(of: app), fresh.rank(of: app)))
        #expect(Self.ids(history.launches(of: app)) == Self.ids(fresh.launches(of: app)))
        #expect(Self.values(history.series(of: app)) == Self.values(series))

        // A view that got a value from the cache still updates when an input of that value changes.
        let flags = [Flag(), Flag(), Flag()]
        withObservationTracking { _ = history.rank(of: app) } onChange: { flags[0].on = true }
        withObservationTracking { _ = history.series(of: app) } onChange: { flags[1].on = true }
        withObservationTracking { _ = history.launches(of: app) } onChange: { flags[2].on = true }

        // A window a day later has other data; a view that reads the values while it loads still gets the new ones.
        history.show(from: start + 86_400, to: Self.end + 86_400)
        _ = (history.rank(of: app), history.series(of: app), history.launches(of: app))
        try await Self.land(history, to: Self.end + 86_400)
        #expect(flags.map(\.on) == [true, true, true])
        let later = try await Self.model(path, from: start + 86_400, to: Self.end + 86_400)
        #expect(Self.values(later.series(of: app)) != Self.values(series))
        #expect(Self.same(history.rank(of: app), later.rank(of: app)))
        #expect(Self.values(history.series(of: app)) == Self.values(later.series(of: app)))
        #expect(Self.ids(history.launches(of: app)) == Self.ids(later.launches(of: app)))
    }

    /// The busiest week: 163,000 short processes of one app with 69 names. Prints the first and second calls.
    @Test func busyWeekCallTimes() async throws {
        let path = try Self.fixture(n: 163_000, names: 69, days: 7)
        defer { Self.remove(path) }
        let history = try await Self.model(path, from: Self.end - Self.week, to: Self.end)
        let clock = ContinuousClock()
        func timed(_ body: () -> Void) -> Duration {
            let t = clock.now
            body()
            return clock.now - t
        }
        for call in ["first", "second"] {
            let rank = timed { _ = history.rank(of: Self.app) }
            let series = timed { _ = history.series(of: Self.app) }
            let launches = timed { _ = history.launches(of: Self.app) }
            print("PERF C6 7D 163000 short processes, \(call) call: rank \(rank), series \(series), launches \(launches)")
        }
    }
}
