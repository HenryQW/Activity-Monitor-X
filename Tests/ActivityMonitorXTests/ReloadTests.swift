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
        #expect(!HistorySource.minute.isDue(now: 1119, requestedAt: 1000, hourEnd: 0))
        #expect(HistorySource.minute.isDue(now: 1120, requestedAt: 1000, hourEnd: 0))
        #expect(HistorySource.raw.isDue(now: 1015, requestedAt: 1000, hourEnd: 0))
    }

    /// 7D waits for the hour after the one it holds. When the helper has not rolled that hour (the Mac slept), it looks again
    /// every 5 min.
    @Test func weekReloadsWithANewHour() async throws {
        let now = Date().timeIntervalSince1970
        func loadWeek(hourEnd: Double) async throws {
            try await writer.write {
                try $0.execute(sql: "INSERT OR REPLACE INTO meta(key, value) VALUES ('hour_watermark', ?)", arguments: [hourEnd])
                try $0.execute(sql: "INSERT OR IGNORE INTO process_hour(process_id, bucket, samples, cpu_avg, cpu_max) VALUES (1, ?, 720, 5, 9)",
                               arguments: [(now / 3600).rounded(.down) * 3600 - 7200])
            }
            try await load()
        }
        history.range = .week
        try await loadWeek(hourEnd: now)
        #expect(!history.isDue(now: now + 3600 + 179))
        #expect(history.isDue(now: now + 3600 + 181))
        try await loadWeek(hourEnd: now - 7200)
        #expect(!history.isDue(now: now + 290))
        #expect(history.isDue(now: now + 320))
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

    private func snapshot(_ ts: Double, cpu: Double) -> LiveSnapshot {
        LiveSnapshot(ts: ts, system: LiveSystem(cpu: 0, memUsed: 0, pressureLevel: 1, thermalState: 0),
                     processes: [LiveProcess(pid: 100, startTime: 0, name: "a", appKey: app.key, appName: app.name, path: nil, cpu: cpu,
                                             mem: 0, diskR: 0, diskW: 0, netIn: 0, netOut: 0, gpu: 0, energy: 0)])
    }

    /// Live draws every second snapshot, and the one it does not draw at once still counts in the average and the peak.
    @Test func liveDrawsEveryTwoSeconds() async throws {
        let live = LiveModel(history: history, selection: Selection())
        // A little off the second, as the helper's timer is. Every snapshot of 90 % is one that waits for the next draw.
        var draws: [Double] = []
        for (i, ts) in [1000, 1001.05, 1001.95, 1003, 1004.02, 1005].enumerated() {
            await live.take(snapshot(ts, cpu: i % 2 == 1 ? 90 : 10))
            if draws.last != live.end { draws.append(live.end) }
        }
        #expect(draws == [1001, 1002.95, 1005.02])
        #expect(live.state == .ready)
        let rank = try #require(live.rank(of: app))
        #expect(rank.peak == 90)
        #expect(abs(rank.average - 42) < 4)

        // The window closes in Live: its task ends, and its data goes.
        history.range = .live
        let window = Task { await live.run() }
        window.cancel()
        await window.value
        #expect(live.state == .loading && live.stacked.isEmpty && live.ranking.isEmpty && live.rank(of: app) == nil)
    }

    /// Live at 50 % CPU, with 50 % recorded for the last 10 min. The helper answers the first poll, two minutes ago, and
    /// holds its reply to the next one until `reply` is called.
    @MainActor private final class LateReply {
        let live: LiveModel
        private(set) var polls = 0
        private var held: CheckedContinuation<LiveSnapshot?, Never>?
        var isHeld: Bool { held != nil }

        init(_ test: ReloadTests) throws {
            live = LiveModel(history: test.history, selection: Selection())
            let now = Date().timeIntervalSince1970
            try test.writer.write { db in
                for i in 0..<120 {
                    try db.execute(sql: "INSERT INTO process_samples(process_id, ts, cpu) VALUES (1, ?, 50)", arguments: [now - Double(i) * 5])
                }
            }
            test.history.range = .live
            live.windowShown = { true }
            live.fetch = { [unowned self, unowned test] in
                polls += 1
                if polls == 1 { return test.snapshot(now - 122, cpu: 50) }
                return await withCheckedContinuation { held = $0 }
            }
        }

        func reply(_ snapshot: LiveSnapshot) {
            held?.resume(returning: snapshot)
            held = nil
        }
    }

    /// The next visit starts two minutes later: its average has no gap from the visit before.
    private func expectFreshVisit(_ live: LiveModel) async throws {
        history.range = .live
        await live.take(snapshot(Date().timeIntervalSince1970, cpu: 50))
        let rank = try #require(live.rank(of: app))
        #expect(abs(rank.average - 50) < 1)
    }

    /// Live is paused while a poll waits: the new `run()` clears the data, then the old one's reply lands.
    @Test func lateReplyToAPausedRunIsDropped() async throws {
        let late = try LateReply(self), live = late.live
        let run = Task { await live.run() }
        try await wait("the second poll waits") { late.isHeld }
        history.range = .day
        run.cancel()
        await live.run()
        late.reply(snapshot(Date().timeIntervalSince1970 - 121, cpu: 50))
        await run.value
        #expect(live.state == .loading)
        try await expectFreshVisit(live)
    }

    /// The refresh after a Quit waits while Live is paused, or while the window closes (the range stays Live).
    @Test(arguments: [false, true]) func lateReplyToARefreshIsDropped(windowCloses: Bool) async throws {
        let late = try LateReply(self), live = late.live
        let run = Task { await live.run() }
        try await wait("Live draws") { live.state == .ready }
        let refresh = Task { await live.refresh() }
        try await wait("the refresh waits") { late.isHeld }
        if !windowCloses { history.range = .day }
        run.cancel()
        await run.value
        if !windowCloses { await live.run() }
        late.reply(snapshot(Date().timeIntervalSince1970 - 121, cpu: 50))
        await refresh.value
        #expect(live.state == .loading)
        try await expectFreshVisit(live)
    }

    private var isEmpty: Bool {
        history.state == .loading && history.rank(of: app) == nil && history.stacked.isEmpty && history.ranking.isEmpty
            && history.system.isEmpty && history.events.isEmpty && history.sparklines.isEmpty
    }

    /// `run()` is the window's task: it is cancelled when the window closes.
    @Test func closedWindowHoldsNoHistory() async throws {
        let open = Task { await history.run() }
        try await wait("the open window loads") { history.state == .ready && history.rank(of: app) != nil }
        open.cancel()
        await open.value
        #expect(isEmpty)

        // This window closes while its load is in flight, and an alert's metric is set with no window.
        let short = Task { await history.run() }
        short.cancel()
        await short.value
        history.metric = .memory
        history.metric = .cpu
        try await Task.sleep(for: .milliseconds(500))
        #expect(isEmpty)

        let again = Task { await history.run() }
        try await wait("the window opened again loads") { history.state == .ready && history.rank(of: app) != nil }

        // A new time zone draws the window again: the old task ends after the new one started.
        let redrawn = Task { await history.run() }
        try await Task.sleep(for: .milliseconds(200))
        again.cancel()
        await again.value
        #expect(history.state == .ready && history.rank(of: app) != nil)
        redrawn.cancel()
        await redrawn.value
        #expect(isEmpty)
    }
}
