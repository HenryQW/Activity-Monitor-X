@testable import ActivityMonitorX
@testable import AMXCore
import AppKit
import SwiftUI
import Testing

/// One layout and draw in an `NSHostingView` on the main actor.
@MainActor
func layoutTime(_ view: some View) throws -> Duration {
    let clock = ContinuousClock(), t = clock.now
    let host = NSHostingView(rootView: view)
    host.frame = NSRect(x: 0, y: 0, width: 300, height: 900)
    host.layoutSubtreeIfNeeded()
    let rep = try #require(host.bitmapImageRepForCachingDisplay(in: host.bounds))
    host.cacheDisplay(in: host.bounds, to: rep)
    return clock.now - t
}

@MainActor @Suite struct LaunchHistoryTests {
    private static func process(_ id: Int, _ name: String, start: Double, lastSeen: Double, exited: Bool = true) -> ProcessRank {
        ProcessRank(processID: Int64(id), pid: Int32(id), startTime: start, name: name, average: 0, peak: 0, lastSeen: lastSeen,
                    exited: exited)
    }

    /// A day of short runs of one name, evenly spread, as a busy build tool makes them.
    private static func busyDay(_ n: Int) -> [ProcessRank] {
        (0..<n).map { i in
            let s = Double(i) * 86_400 / Double(n)
            return process(i, "worker", start: s, lastSeen: s + 1)
        }
    }

    /// Runs of one lane that overlap or touch share one bar that counts them; a gap or another lane keeps them apart.
    @Test func overlappingRunsShareOneBar() {
        let processes = [Self.process(1, "a", start: 100, lastSeen: 500), Self.process(2, "a", start: 400, lastSeen: 900),
                         Self.process(3, "b", start: 450, lastSeen: 600), Self.process(4, "a", start: 2_000, lastSeen: 2_100),
                         Self.process(5, "a", start: 2_300, lastSeen: 2_400)]
        let runs = LaunchHistoryCard.runs(processes, lanes: ["a", "b"], from: 0, to: 10_000, bucket: 300)
        #expect(runs == [.init(name: "a", start: 100, end: 900, barEnd: 900, count: 2),
                         .init(name: "b", start: 450, end: 600, barEnd: 750),
                         .init(name: "a", start: 2_000, end: 2_400, barEnd: 2_600, count: 2)])
    }

    /// A short run's bar is one bucket wide, but its end and length are the recorded ones.
    @Test func shortRunKeepsItsEnd() {
        let processes = [Self.process(1, "a", start: 100, lastSeen: 100), Self.process(2, "b", start: 100, lastSeen: 130)]
        let runs = LaunchHistoryCard.runs(processes, lanes: ["a", "b"], from: 0, to: 86_400, bucket: 300)
            .sorted { $0.name < $1.name }
        #expect(runs.map(\.end) == [100, 130])
        #expect(runs.map(\.barEnd) == [400, 400])
        #expect(LaunchHistoryCard.length(runs[0]) == "up to 1 min")
        #expect(LaunchHistoryCard.length(runs[1]).hasPrefix("30"))
    }

    /// A process that starts after the window (it came in after the load) is a zero-width run at the window's end.
    @Test func processStartingAfterTheWindowEndsAtIt() {
        let processes = [Self.process(1, "a", start: 20_000, lastSeen: 20_100, exited: false),
                         Self.process(2, "b", start: 5_000, lastSeen: 5_100)]
        let runs = LaunchHistoryCard.runs(processes, lanes: ["a", "b"], from: 0, to: 10_000, bucket: 300)
        #expect(runs.contains(.init(name: "a", start: 10_000, end: 10_000, barEnd: 10_000)))
        #expect(runs.allSatisfy { $0.start <= $0.end })
    }

    /// 9,300 short runs over a day at the 24H bucket: at most one bar a bucket, and every run is counted.
    @Test func busyLaneHasAtMostOneBarABucket() {
        let runs = LaunchHistoryCard.runs(Self.busyDay(9_300), lanes: ["worker"], from: 0, to: 86_400, bucket: 300)
        #expect(runs.count <= 86_400 / 300)
        #expect(runs.reduce(0) { $0 + $1.count } == 9_300)
    }

    /// Each click adds one page of 100 rows; the label counts the next page and the rows left.
    @Test func showMoreAddsOnePage() {
        let key = LaunchHistoryCard.ListKey(app: "a", range: .week, custom: nil, spanEnd: nil)
        func clicks(_ total: Int) -> [String] {
            var stored: (key: LaunchHistoryCard.ListKey, count: Int)?, steps: [String] = []
            while true {
                let (shown, next) = LaunchHistoryCard.listPage(stored, key: key, total: total)
                guard let (more, left) = next else { steps.append("\(shown)"); return steps }
                steps.append("\(shown) +\(more) of \(left)")
                stored = (key, shown + more)
            }
        }
        #expect(clicks(0) == ["0"])
        #expect(clicks(1) == ["0 +1 of 1", "1"])
        #expect(clicks(100) == ["0 +100 of 100", "100"])
        #expect(clicks(101) == ["0 +100 of 101", "100 +1 of 1", "101"])
        #expect(clicks(200) == ["0 +100 of 200", "100 +100 of 100", "200"])
        let all = clicks(980)
        #expect(all.count == 11 && all.first == "0 +100 of 980" && all[9] == "900 +80 of 80" && all.last == "980")
    }

    /// Another app, range, custom window or span starts again at one page, so a click never lays out more than 100 rows.
    @Test func showMoreResetsOnAnotherList() {
        let key = LaunchHistoryCard.ListKey(app: "a", range: .week, custom: nil, spanEnd: nil)
        let stored = (key: key, count: 200)
        #expect(LaunchHistoryCard.listPage(stored, key: key, total: 980).shown == 200)
        for other in [LaunchHistoryCard.ListKey(app: "b", range: .week, custom: nil, spanEnd: nil),
                      LaunchHistoryCard.ListKey(app: "a", range: .day, custom: nil, spanEnd: nil),
                      LaunchHistoryCard.ListKey(app: "a", range: .week, custom: 0...86_400, spanEnd: nil),
                      LaunchHistoryCard.ListKey(app: "a", range: .week, custom: nil, spanEnd: 3600)] {
            let (shown, next) = LaunchHistoryCard.listPage(stored, key: other, total: 980)
            #expect(shown == 0 && next?.more == 100)
        }
    }

    /// A time outside the loaded range (a new model has none) selects a valid span instead of trapping.
    @Test func selectTimeOutsideLoadedRange() throws {
        let history = HistoryModel()
        history.selectTime(around: 1_000_000)
        let span = try #require(history.span)
        #expect(span.lowerBound <= span.upperBound)
    }

    /// After one Show More click the list holds one page; timed as one layout and draw of those rows in a grouped Form.
    @Test func onePageOfLaunchRows() throws {
        let launches = (0..<980).map { (i: Int) -> LaunchEvent in
            LaunchEvent(ts: 86_400 - Double(i) * 60, processID: Int64(i), pid: Int32(i), name: "worker", isQuit: i % 2 == 0)
        }
        let page = launches.prefix(LaunchHistoryCard.page)
        #expect(page.count <= 100)
        let rows = { (n: Int) in
            Form { Section("Launch History") { LaunchRows(launches: launches.prefix(n), format: HistoryRange.week.timeFormat) } }
                .formStyle(.grouped).frame(width: 260, height: 800)
                .environment(HistoryModel()).environment(Selection())
        }
        _ = try layoutTime(rows(10))
        print("PERF C4 Launch History rows after one click (\(page.count) of \(launches.count)): \(try layoutTime(rows(page.count)))")
    }

    /// The card with 9,300 short runs in one lane over a day, timed as one layout and draw.
    @Test func busyLaneCard() throws {
        let processes = Self.busyDay(9_300)
        let history = HistoryModel()
        history.span = 0...86_400
        let card = { (processes: [ProcessRank]) in
            Form { LaunchHistoryCard(app: AppKey(key: "/Applications/A1.app", name: "A1"), processes: processes, color: .blue) }
                .formStyle(.grouped).frame(width: 300, height: 400)
                .environment(history).environment(Selection())
        }
        _ = try layoutTime(card(Array(processes.prefix(10))))
        let bars = LaunchHistoryCard.runs(processes, lanes: ["worker"], from: 0, to: 86_400, bucket: history.loadedBucket).count
        print("PERF C5 Launch History card, 9300 runs in \(bars) bars: \(try layoutTime(card(processes)))")
    }
}
