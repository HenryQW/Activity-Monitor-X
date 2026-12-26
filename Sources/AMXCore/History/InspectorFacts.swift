import Foundation

/// Each app's typical value by hour of day over a past window (hour tier): what the inspector's Average and Peak
/// compare a range against.
public struct UsualProfile: Sendable {
    /// Days from the first to the last recorded slice; under 2 the profile gives no usual value.
    public let days: Double
    private let calendar: Calendar
    /// Seconds of recorded time per hour of day: a gap in an app's slices inside it counts as 0.
    private let seconds: [Double]
    /// Each app's value × seconds per hour of day.
    private let sums: [AppKey: [Double]]

    public init(_ tracks: [ProcessTrack], calendar: Calendar = .current) {
        var builder = Builder(calendar: calendar)
        for track in tracks {
            let row = builder.row(of: track.app)
            for slice in track.slices { builder.add(slice, to: row) }
        }
        self.init(builder)
    }

    init(_ builder: Builder) {
        var seconds = Array(repeating: 0.0, count: 24)
        Self.hours(from: builder.first, to: builder.last, calendar: builder.calendar) { seconds[$0] += $1 }
        (days, calendar) = (max(builder.last - builder.first, 0) / 86_400, builder.calendar)
        (self.seconds, sums) = (seconds, builder.slot.mapValues { builder.rows[$0] })
    }

    /// Adds up slices in any order, so a stream needs no tracks.
    struct Builder {
        let calendar: Calendar
        var first = Double.infinity, last = -Double.infinity
        /// Each app's index in `rows`: a key lookup per process, not per slice.
        var slot: [AppKey: Int] = [:]
        var rows: [[Double]] = []

        mutating func row(of app: AppKey) -> Int {
            if let row = slot[app] { return row }
            slot[app] = rows.count
            rows.append(Array(repeating: 0, count: 24))
            return rows.count - 1
        }

        mutating func add(_ slice: Slice, to row: Int) {
            (first, last) = (min(first, slice.start), max(last, slice.end))
            UsualProfile.hours(from: slice.start, to: slice.end, calendar: calendar) { rows[row][$0] += slice.value * $1 }
        }
    }

    /// The app's usual mean at the hours of day of [from, to), each hour weighted by its time there; nil with under
    /// 2 days of history or none at those hours. An app absent from the history is usually 0.
    public func usual(of app: AppKey, from: Double, to: Double) -> Double? {
        guard days >= 2 else { return nil }
        let row = sums[app] ?? Array(repeating: 0, count: 24)
        var total = 0.0, weight = 0.0
        Self.hours(from: from, to: to, calendar: calendar) { hour, s in
            guard seconds[hour] > 0 else { return }
            (total, weight) = (total + s * row[hour] / seconds[hour], weight + s)
        }
        return weight > 0 ? total / weight : nil
    }

    /// "2.4× usual", "About usual" within 0.8 to 1.25 times, or "Usually idle at these hours".
    public static func describe(_ value: Double, usual: Double, locale: Locale = .current) -> String {
        guard usual > 0 else { return value > 0 ? "Usually idle at these hours" : "About usual" }
        let ratio = value / usual
        if (0.8...1.25).contains(ratio) { return "About usual" }
        return "\(ratio.formatted(.number.precision(.significantDigits(1...2)).locale(locale)))× usual"
    }

    /// Calls `body` with the hour of day and the seconds of each whole-hour step of [from, to).
    private static func hours(from: Double, to: Double, calendar: Calendar, _ body: (Int, Double) -> Void) {
        var t = from
        while t < to {
            let next = min(((t / 3600).rounded(.down) + 1) * 3600, to)
            body(calendar.component(.hour, from: Date(timeIntervalSince1970: t)), next - t)
            t = next
        }
    }
}

extension HistoryReader {
    /// What a range is compared with, from one read that stores no track or slice: each app's average over the recorded
    /// part of [from, to), as `AppSeries.ranking` gives it (with `hideQuiet`, without the quiet processes: 0 for an app with
    /// only those; nil when no process has data, in the scope or not), and, with `usual`, the profile of the apps in scope.
    public func past(source: HistorySource, from: Double, to: Double, metric: Metric, scope: ProcessGroup?, hideQuiet: Bool,
                     usual: Bool) throws -> (averages: [AppKey: Double]?, profile: UsualProfile) {
        struct Process {
            let app: Int, isSystem: Bool
            var sum = 0.0
        }
        var processes: [Process] = [], builder = UsualProfile.Builder(calendar: .current)
        let start = try stream(source: source, from: from, to: to, metric: metric, process: { track in
            if let scope, !GroupMatcher.matches(track.candidate, scope.rule) { return nil }
            processes.append(Process(app: builder.row(of: track.app), isSystem: QuietFilter.isSystem(path: track.path)))
            return processes.count - 1
        }, slice: { i, slice in
            processes[i].sum += slice.value * (slice.end - slice.start)
            if usual { builder.add(slice, to: processes[i].app) }
        })
        // The recorded part starts at the earliest slice, known only after the read, so quiet is judged here.
        let averages = start.map { start in
            var averages = Array(repeating: 0.0, count: builder.rows.count)
            for process in processes {
                let average = process.sum / (to - start)
                if hideQuiet, process.isSystem, average < QuietFilter.threshold(metric) { continue }
                averages[process.app] += average
            }
            return builder.slot.mapValues { averages[$0] }
        }
        return (averages, UsualProfile(builder))
    }
}

/// An app's average in a range against the range of the same length before it.
public struct AppChange: Sendable, Identifiable {
    public var id: String { app.key }
    public let app: AppKey
    public let now: Double
    public let before: Double
    public var delta: Double { now - before }

    /// The `count` apps whose average rose most, and the `count` whose average fell most; an app absent from one
    /// window counts 0 there.
    public static func biggest(_ current: [AppRank], previous: [AppKey: Double], count: Int = 3) -> (up: [AppChange], down: [AppChange]) {
        var pairs: [AppKey: (now: Double, before: Double)] = [:]
        for rank in current { pairs[rank.app, default: (0, 0)].now = rank.average }
        for (app, average) in previous { pairs[app, default: (0, 0)].before = average }
        let all = pairs.map { AppChange(app: $0.key, now: $0.value.now, before: $0.value.before) }
            .sorted { ($1.delta, $0.app.key) < ($0.delta, $1.app.key) }
        return (Array(all.filter { $0.delta > 0 }.prefix(count)), Array(all.filter { $0.delta < 0 }.reversed().prefix(count)))
    }
}

/// A process start or quit inside a window.
public struct LaunchEvent: Sendable, Identifiable {
    public var id: String { "\(processID) \(isQuit)" }
    public let ts: Double
    public let processID: Int64
    public let pid: Int32
    public let name: String
    public let isQuit: Bool

    /// Each process's start when in [from, to), and its quit when in [from, to) and the process was gone before
    /// `exitedBefore`; newest first. The quit is `lastSeen`, a minute's first tick or the start when that is later, as the
    /// inspector's process rows and the run bars show it: the process ended before the next minute's first tick, and the
    /// history holds nothing closer.
    public static func list(_ tracks: [ProcessTrack], from: Double, to: Double, exitedBefore: Double) -> [LaunchEvent] {
        tracks.flatMap { track -> [LaunchEvent] in
            var events: [LaunchEvent] = []
            if track.startTime >= from && track.startTime < to {
                events.append(LaunchEvent(ts: track.startTime, processID: track.processID, pid: track.pid, name: track.name, isQuit: false))
            }
            if track.lastSeen < exitedBefore, track.lastSeen >= from && track.lastSeen < to {
                events.append(LaunchEvent(ts: track.lastSeen, processID: track.processID, pid: track.pid, name: track.name, isQuit: true))
            }
            return events
        }
        .sorted { ($1.ts, $1.processID, $1.isQuit ? 1 : 0) < ($0.ts, $0.processID, $0.isQuit ? 1 : 0) }
    }
}
