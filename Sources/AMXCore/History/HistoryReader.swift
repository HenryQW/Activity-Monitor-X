import Foundation
import GRDB

public struct AppKey: Hashable, Sendable, Codable {
    public init(key: String, name: String) { (self.key, self.name) = (key, name) }
    public let key: String
    public let name: String

    /// What tells apart apps whose names differ at most in case ("Claude" and "claude"), by key: the folder of an app
    /// bundle, or "Command line" for an executable outside one. An app with a name of its own gets none.
    public static func details(for apps: [AppKey]) -> [String: String] {
        var keys: [String: Set<String>] = [:]
        for app in apps { keys[app.name.lowercased(), default: []].insert(app.key) }
        var details: [String: String] = [:]
        for app in apps where keys[app.name.lowercased()]!.count > 1 {
            details[app.key] = app.key.hasPrefix("/")
                ? ((app.key as NSString).deletingLastPathComponent as NSString).abbreviatingWithTildeInPath : "Command line"
        }
        return details
    }
}

public struct Slice: Sendable {
    public let start: Double
    public let end: Double
    public let value: Double

    public init(start: Double, end: Double, value: Double) {
        (self.start, self.end, self.value) = (start, end, value)
    }
}

/// What does not change between the runs of one executable: a day has hundreds of thousands of processes with about
/// 1,000 distinct facts, so the tracks share them.
final class ProcessFacts: Hashable, Sendable {
    let name: String
    let app: AppKey
    let path: String?
    let bundleID: String?
    let teamID: String?
    let uid: UInt32?

    init(name: String, app: AppKey, path: String?, bundleID: String?, teamID: String?, uid: UInt32?) {
        (self.name, self.app, self.path, self.bundleID, self.teamID, self.uid) = (name, app, path, bundleID, teamID, uid)
    }

    static func == (a: ProcessFacts, b: ProcessFacts) -> Bool {
        (a.name, a.app, a.path, a.bundleID, a.teamID, a.uid) == (b.name, b.app, b.path, b.bundleID, b.teamID, b.uid)
    }

    func hash(into hasher: inout Hasher) {
        hasher.combine(name)
        hasher.combine(path)
    }
}

public struct ProcessTrack: Sendable {
    public let processID: Int64
    public let pid: Int32
    /// With `pid`, the process identity: a pid alone can be reused.
    public let startTime: Double
    /// `processes.last_seen` (a minute's first tick); for Live tracks, the ts of the last snapshot holding the process.
    /// Never before `startTime`: a tick's time is taken before the processes are read, so a new one can start after it.
    public let lastSeen: Double
    public var slices: [Slice]
    let facts: ProcessFacts

    public var name: String { facts.name }
    public var app: AppKey { facts.app }
    /// Executable path; nil when unknown.
    public var path: String? { facts.path }
    /// The attributed app's bundle ID and the executable's team ID, for group rules.
    public var bundleID: String? { facts.bundleID }
    public var teamID: String? { facts.teamID }
    /// The owner's uid; nil when unknown.
    public var uid: UInt32? { facts.uid }

    public init(processID: Int64, pid: Int32, startTime: Double, name: String, app: AppKey, path: String? = nil,
                lastSeen: Double = 0, slices: [Slice], bundleID: String? = nil, teamID: String? = nil, uid: UInt32? = nil) {
        self.init(processID: processID, pid: pid, startTime: startTime, lastSeen: lastSeen, slices: slices,
                  facts: ProcessFacts(name: name, app: app, path: path, bundleID: bundleID, teamID: teamID, uid: uid))
    }

    init(processID: Int64, pid: Int32, startTime: Double, lastSeen: Double, slices: [Slice], facts: ProcessFacts) {
        (self.processID, self.pid, self.startTime, self.lastSeen, self.slices, self.facts)
            = (processID, pid, startTime, max(lastSeen, startTime), slices, facts)
    }

    public var candidate: GroupCandidate { GroupCandidate(name: name, path: path, bundleID: bundleID, teamID: teamID) }

    /// Time-weighted mean over [from, to): the slices clipped to the window, a gap counting as 0.
    public func average(from: Double, to: Double) -> Double {
        slices.reduce(0) { $0 + $1.value * max(min($1.end, to) - max($1.start, from), 0) } / (to - from)
    }
}

public struct HistoryReader {
    public let pool: DatabasePool

    public let device: Device

    /// A process that ended in the writer's last minute is still open in the database.
    private let pidRuns: @Sendable (Int32) -> Bool

    public init(pool: DatabasePool, device: Device = .current,
                isRunning: @escaping @Sendable (Int32) -> Bool = { HistoryReader.isRunning($0) }) {
        self.pool = pool
        self.device = device
        pidRuns = isRunning
    }

    /// Another user's process gives EPERM.
    // shortcut: a pid reused within the writer's last minute keeps the hold, compare start times if that shows.
    public static func isRunning(_ pid: Int32) -> Bool { kill(pid, 0) == 0 || errno == EPERM }

    private struct Tier {
        let table: String, system: String, time: String, width: Double, hold: Double
        var isRaw: Bool { width == AMX.tick }

        static let raw = Tier(table: "process_samples", system: "system_samples", time: "ts", width: AMX.tick, hold: 65)
        static let minute = Tier(table: "process_minute", system: "system_minute", time: "bucket", width: 60, hold: 3660)
        static let hour = Tier(table: "process_hour", system: "system_hour", time: "bucket", width: 3600, hold: 90_000)
    }

    /// The part [from, to) of a read, from one tier.
    private struct Part {
        let tier: Tier, from: Double, to: Double
    }

    /// Where a dense system tier has no bucket, the Mac slept or the helper was stopped (D103). The bucket before is alive from its
    /// start, the one after up to its end: for its longest process row (at least its ticks less one), or its ticks with no row.
    // shortcut: a sleep that leaves no whole bucket empty is not seen, compare `samples` of neighbours if that shows.
    private static func gaps(_ db: Database, _ tier: Tier, from: Double, to: Double) throws -> [Range<Double>] {
        func alive(_ bucket: String, _ ticks: String) -> String {
            "MIN(\(tier.width), MAX((\(ticks) - 1) * \(AMX.tick), IFNULL((SELECT MAX(samples) FROM \(tier.table) WHERE bucket = \(bucket)), \(ticks) * \(AMX.tick))))"
        }
        var gaps: [Range<Double>] = [], before: Double?
        let rows = try Row.fetchCursor(db, sql: """
            SELECT b, next, \(alive("b", "n")), \(alive("next", "nextN"))
            FROM (SELECT bucket AS b, samples AS n, LEAD(bucket) OVER w AS next, LEAD(samples) OVER w AS nextN FROM \(tier.system)
                  WHERE bucket >= IFNULL((SELECT MAX(bucket) FROM \(tier.system) WHERE bucket <= ?1), ?1)
                    AND bucket <= IFNULL((SELECT MIN(bucket) FROM \(tier.system) WHERE bucket >= ?2), ?2)
                  WINDOW w AS (ORDER BY bucket))
            WHERE next > b + \(tier.width) ORDER BY b
            """, arguments: [from, to])
        while let r = try rows.next() {
            let bucket: Double = r[0], next: Double = r[1], start = bucket + (r[2] as Double)
            // A bucket alone between two gaps: its ticks could be anywhere, so count them from its start.
            if bucket == before { gaps[gaps.count - 1] = gaps[gaps.count - 1].lowerBound..<bucket }
            gaps.append(start..<(next + tier.width - (r[3] as Double)))
            before = next
        }
        return gaps
    }

    public func tracks(source: HistorySource, from start: Double, to end: Double, metric: Metric) throws -> [ProcessTrack] {
        var result: [ProcessTrack] = []
        try stream(source: source, from: start, to: end, metric: metric, process: { track in
            result.append(track)
            return result.count - 1
        }, slice: { result[$0].slices.append($1) })
        return result.filter { !$0.slices.isEmpty }
    }

    /// Reads the processes and their slices and stores neither. `process` gets each process once, without slices, and
    /// returns the caller's index for it, or nil to get none of its slices. `slice` then gets each slice with that index:
    /// in time order for one process, mixed between processes. Returns the earliest slice start over all processes, the
    /// skipped ones too; nil when no process has data. Minute rows fill a raw window before `rawStart`.
    @discardableResult
    func stream(source: HistorySource, from start: Double, to end: Double, metric: Metric,
                process: (ProcessTrack) -> Int?, slice: (Int, Slice) -> Void) throws -> Double? {
        let tier: Tier
        switch source {
        case .live: preconditionFailure("live range is served over XPC, not the database")
        case .raw: tier = .raw
        case .minute: tier = .minute
        case .hour: tier = .hour
        }
        // A slice reaching `start` needs `last_seen + 60 > start`, and a slice before `end` needs `first_seen < end`,
        // so other processes are skipped. An open process was last seen in the writer's last minute.
        let metaSQL = """
            SELECT id, pid, start_time, name, app_path, app_name, first_seen,
                   \(Schema.lastSeenSQL), path,
                   bundle_id, team_id, uid, last_seen = 9e999
            FROM processes WHERE last_seen > ? AND first_seen < ?
            """
        struct Builder {
            let index: Int?
            let pid: Int32, isOpen: Bool
            let firstSeen: Double, lastSeen: Double
            /// `covered`: the seconds that the row has data for.
            var last: (t: Double, v: Double, covered: Double)?
        }
        var first: Double?
        /// The times without a tick in the part, in order; empty for raw rows, which end by the raw rule.
        var gaps: [Range<Double>] = []
        func close(_ b: Builder, next: Double, in part: Part) {
            let tier = part.tier
            guard let (t, v, covered) = b.last, t < part.to else { return }
            var low = 0, high = gaps.count
            while low < high {
                let middle = (low + high) / 2
                if gaps[middle].upperBound > t { high = middle } else { low = middle + 1 }
            }
            // A bucket row averages alive time only, so it starts no earlier than the process, and not inside a gap.
            var rowStart = max(t, b.firstSeen)
            if low < gaps.count, gaps[low].lowerBound <= t, gaps[low].upperBound < t + tier.width {
                rowStart = max(rowStart, gaps[low].upperBound)
                low += 1
            }
            // A bucket gives its seconds, not where they are: gaps and `last_seen` never cut what the row recorded.
            let recorded = min(rowStart + covered, t + tier.width)
            let sliceStart = max(rowStart, part.from)
            let stop: Double
            if tier.isRaw && next.isFinite {
                // Raw rows follow the rollup: a gap past the hold means the row covered one 5 s tick.
                stop = next - t <= tier.hold ? next : t + AMX.tick
            } else if next.isFinite || (b.isOpen && pidRuns(b.pid)) {
                stop = max(recorded, min(next, t + tier.hold, b.lastSeen + 60))  // last_seen is a minute's first tick
            } else {
                // Ends where the rollup ends it; `last_seen` is later when the last buckets have no row.
                stop = max(recorded, min(b.lastSeen + AMX.tick, t + tier.hold))
            }
            let sliceEnd = min(stop, part.to)
            func emit(_ from: Double, _ to: Double) {
                guard from < to else { return }
                first = min(first ?? from, from)
                if let index = b.index { slice(index, Slice(start: from, end: to, value: v)) }
            }
            var from = sliceStart
            while low < gaps.count, gaps[low].lowerBound < sliceEnd {
                emit(from, min(max(gaps[low].lowerBound, recorded), sliceEnd))
                from = max(from, gaps[low].upperBound)
                low += 1
            }
            emit(from, sliceEnd)
        }
        // Stream with positional access: name-based Row copies dominated the 90-day query.
        var builders: [Builder] = []
        try pool.read { db in
            var parts = [Part(tier: tier, from: start, to: end)]
            if tier.isRaw, let join = try Self.rawStart(db), join > start {
                parts = [Part(tier: .minute, from: start, to: min(join, end))]
                if join < end { parts.append(Part(tier: .raw, from: join, to: end)) }
            }
            var slot: [Int64: Int] = [:], known: Set<ProcessFacts> = []
            let metas = try Row.fetchCursor(db, sql: metaSQL, arguments: [start - 60, end])
            while let r = try metas.next() {
                let id: Int64 = r[0], name: String = r[3], appPath: String? = r[4], appName: String? = r[5]
                slot[id] = builders.count
                let facts = known.insert(ProcessFacts(name: name, app: AppKey(key: appPath ?? name, name: appName ?? name), path: r[8],
                                                      bundleID: r[9], teamID: r[10], uid: r[11])).memberAfterInsert
                let track = ProcessTrack(processID: id, pid: r[1], startTime: r[2], lastSeen: r[7], slices: [], facts: facts)
                builders.append(Builder(index: process(track), pid: track.pid, isOpen: r[12], firstSeen: r[6], lastSeen: r[7]))
            }
            for part in parts {
                let tier = part.tier, suffix = tier.isRaw ? "" : "_avg"
                gaps = tier.isRaw ? [] : try Self.gaps(db, tier, from: part.from - tier.hold, to: part.to)
                // Stored rows can hold a wrapped write counter (2^64 bytes in one tick): 1 TB/s or more counts as 0.
                func column(_ name: String) -> String {
                    name == "disk_w" ? "IIF(t.disk_w\(suffix) < 1e12, t.disk_w\(suffix), 0)" : "IFNULL(t.\(name)\(suffix), 0)"
                }
                let value = metric == .score
                    ? "0.5 * IFNULL(t.cpu\(suffix), 0) / \(device.cores) + 50.0 * IFNULL(t.mem\(suffix), 0) / \(device.memory)"
                    : metric.columns.map(column).joined(separator: " + ")
                // In time order the key serves the order and each process folds its rows as they come:
                // no join and no sort over the (up to ~900k) rows.
                let sql = """
                    SELECT t.process_id, t.\(tier.time), \(value), \(tier.isRaw ? "\(AMX.tick)" : "t.samples")
                    FROM \(tier.table) t
                    WHERE t.\(tier.time) >= ? AND t.\(tier.time) < ?
                    ORDER BY t.\(tier.time)
                    """
                // A raw row just past the window starts no slice, but shows that the row before it is not the last one.
                let rows = try Row.fetchCursor(db, sql: sql, arguments: [part.from - tier.hold, tier.isRaw ? part.to + tier.hold : part.to])
                while let r = try rows.next() {
                    guard let i = slot[r[0]] else { continue }
                    let t: Double = r[1]
                    close(builders[i], next: t, in: part)
                    builders[i].last = (t, r[2], r[3])
                }
                for i in builders.indices {
                    close(builders[i], next: .infinity, in: part)
                    builders[i].last = nil
                }
            }
        }
        return first
    }
}

public struct SystemPoint: Sendable {
    public let bucket: Double
    public let cpu: Double
    public let memUsed: Double
    /// The highest swap used in the bucket, in bytes.
    public let swapUsed: Double
    public let pressureLevel: Int
    public let thermalState: Int
    public let diskR: Double
    public let diskW: Double
    public let diskIOPS: Double
    public let diskLatMs: Double
    public let diskUtil: Double
    /// Bytes free on the startup volume; nil when the bucket has no value.
    public let diskFree: Double?
    public let load1: Double
    public let memCompressed: Double
    /// The pressure index, 0 to 100.
    public let pressurePct: Double
    public let gpu: Double
    public let netIn: Double
    public let netOut: Double
    /// Degrees Celsius; nil when the Mac reports none.
    public let tempCPU: Double?
    public let tempGPU: Double?
}

/// Words for a stored memory pressure level (the kernel's 1, 2, 4) and thermal state (0 to 3).
public enum SystemState {
    public static func pressure(_ level: Int) -> String {
        [1: "normal", 2: "warning", 4: "critical"][level] ?? "level \(level)"
    }

    public static func thermal(_ state: Int) -> String {
        let words = ["nominal", "fair", "serious", "critical"]
        return words.indices.contains(state) ? words[state] : "state \(state)"
    }

    /// 0 normal, 1 warning, 2 critical, for the status colours.
    public static func pressureSeverity(_ level: Int) -> Int { level >= 4 ? 2 : level >= 2 ? 1 : 0 }

    public static func thermalSeverity(_ state: Int) -> Int { state >= 3 ? 2 : state >= 2 ? 1 : 0 }
}

public struct EventMark: Sendable, Identifiable {
    public let id: Int64
    public let ts: Double
    public let kind: String
    public let severity: Int
    public let message: String
    public let app: AppKey?
    /// Set on an alert (M4-D2).
    public let rule: String?

    /// The rows above `notified` that are under 10 min old, in order (M4-D8): older new rows only raise the badge,
    /// so an app closed for a week posts nothing old.
    public static func toNotify(_ rows: [EventMark], after notified: Int64, now: Double) -> [EventMark] {
        rows.filter { $0.id > notified && now - $0.ts < 600 }
    }
}

extension HistoryReader {
    /// The end of the last hour the helper has rolled into the hour tier; 0 with none.
    public func hourEnd() throws -> Double {
        try pool.read { try MetaRecord.fetchOne($0, key: "hour_watermark")?.value ?? 0 }
    }

    /// The time from which the raw rows hold every process, when older ones are deleted (D103); the minute tier
    /// holds the time before it. nil when nothing was deleted: the raw rows begin where the recording did.
    public func rawStart() throws -> Double? { try pool.read { try Self.rawStart($0) } }

    private static func rawStart(_ db: Database) throws -> Double? {
        guard let processes = try Double.fetchOne(db, sql: "SELECT MIN(ts) FROM process_samples"),
              let system = try Double.fetchOne(db, sql: "SELECT MIN(ts) FROM system_samples") else { return nil }
        let minute = (max(processes, system) / 60).rounded(.down) * 60
        guard try Bool.fetchOne(db, sql: "SELECT EXISTS(SELECT 1 FROM system_minute WHERE bucket < ?)", arguments: [minute])!
        else { return nil }
        // The oldest tick can be incomplete. The minute after it has a row of each live process, which reaches the minute that follows.
        return min(minute + 120, try MetaRecord.fetchOne(db, key: "minute_watermark")?.value ?? 0)
    }

    /// System tiers are dense, so each chart bucket averages the rows inside it; empty buckets are omitted. Minute rows fill a
    /// raw window before `rawStart`.
    public func system(source: HistorySource, from start: Double, to end: Double, bucket: Double) throws -> [SystemPoint] {
        let table: String, time: String, cpu: String, mem: String, swap: String, pressure: String, thermal: String
        switch source {
        case .live: preconditionFailure("live range is served over XPC, not the database")
        case .raw:
            (table, time, cpu, mem, swap, pressure, thermal) =
                ("system_samples", "ts", "cpu", "mem_used", "swap_used", "pressure_level", "thermal_state")
        case .minute, .hour:
            table = source == .minute ? "system_minute" : "system_hour"
            (time, cpu, mem, swap, pressure, thermal) =
                ("bucket", "cpu_avg", "mem_used_avg", "swap_used_max", "pressure_level_max", "thermal_state_max")
        }
        let suffix = source == .raw ? "" : "_avg"
        func sql(from table: String) -> String { """
            SELECT CAST((\(time) - ?1) / ?3 AS INTEGER) AS b,
                   AVG(\(cpu)) AS cpu, AVG(\(mem)) AS mem, MAX(\(swap)) AS swap, MAX(\(pressure)) AS pressure, MAX(\(thermal)) AS thermal,
                   AVG(disk_r\(suffix)) AS diskR, AVG(disk_w\(suffix)) AS diskW, AVG(disk_iops\(suffix)) AS diskIOPS,
                   AVG(disk_lat_ms\(suffix)) AS diskLatMs, AVG(disk_util\(suffix)) AS diskUtil,
                   AVG(disk_free\(suffix)) AS diskFree, AVG(load1\(suffix)) AS load1,
                   AVG(mem_compressed\(suffix)) AS memCompressed, AVG(pressure_pct\(suffix)) AS pressurePct,
                   AVG(gpu\(suffix)) AS gpu, AVG(net_in\(suffix)) AS netIn, AVG(net_out\(suffix)) AS netOut,
                   AVG(temp_cpu\(suffix)) AS tempCPU, AVG(temp_gpu\(suffix)) AS tempGPU
            FROM \(table) WHERE \(time) >= ?1 AND \(time) < ?2
            GROUP BY b ORDER BY b
            """ }
        return try pool.read { db in
            var from = table, arguments: StatementArguments = [start, end, bucket]
            if source == .raw, let join = try Self.rawStart(db), join > start {
                // A minute row counts as its 12 ticks, less those with their middle in a gap, so each chart bucket has
                // a point and each point the same weight.
                let awake = try Self.gaps(db, .minute, from: start - 60, to: join)
                    .map { " AND NOT (bucket + tick.column1 + 2.5 >= \($0.lowerBound) AND bucket + tick.column1 + 2.5 < \($0.upperBound))" }.joined()
                let ticks = stride(from: 0, to: 60, by: 5).map { "(\($0))" }.joined(separator: ", ")
                let averages = Schema.sysMetrics.map { $0 + (Schema.maxOnly.contains($0) || $0 == "swap_used" ? "_max" : "_avg") }
                from = """
                    (SELECT ts, \(Schema.sysMetrics.joined(separator: ", ")) FROM system_samples WHERE ts >= ?4 AND ts < ?2
                     UNION ALL
                     SELECT bucket + tick.column1, \(averages.joined(separator: ", ")) FROM system_minute, (VALUES \(ticks)) AS tick
                     WHERE bucket > ?1 - 60 AND bucket < ?4\(awake))
                    """
                arguments += [join]
            }
            return try Row.fetchAll(db, sql: sql(from: from), arguments: arguments).map {
                SystemPoint(bucket: start + Double($0["b"] as Int) * bucket,
                            cpu: $0["cpu"] ?? 0, memUsed: $0["mem"] ?? 0, swapUsed: $0["swap"] ?? 0,
                            pressureLevel: $0["pressure"] ?? 0, thermalState: $0["thermal"] ?? 0,
                            diskR: $0["diskR"] ?? 0, diskW: $0["diskW"] ?? 0, diskIOPS: $0["diskIOPS"] ?? 0,
                            diskLatMs: $0["diskLatMs"] ?? 0, diskUtil: $0["diskUtil"] ?? 0, diskFree: $0["diskFree"],
                            load1: $0["load1"] ?? 0, memCompressed: $0["memCompressed"] ?? 0, pressurePct: $0["pressurePct"] ?? 0,
                            gpu: $0["gpu"] ?? 0, netIn: $0["netIn"] ?? 0, netOut: $0["netOut"] ?? 0,
                            tempCPU: $0["tempCPU"], tempGPU: $0["tempGPU"])
            }
        }
    }

    /// The newest executable path of a process outside any `.app` (its app key is its name); nil with no record.
    public func executablePath(ofBare name: String) throws -> String? {
        try pool.read {
            try String.fetchOne($0, sql: "SELECT path FROM processes WHERE app_path IS NULL AND name = ? AND path IS NOT NULL ORDER BY id DESC LIMIT 1",
                                arguments: [name])
        }
    }

    public func events(from: Double, to: Double) throws -> [EventMark] {
        try marks("WHERE e.ts >= ? AND e.ts < ? ORDER BY e.ts, e.id", [from, to])
    }

    /// Alerts (rows with a rule), newest first.
    public func alerts(limit: Int) throws -> [EventMark] {
        try marks("WHERE e.rule IS NOT NULL ORDER BY e.id DESC LIMIT ?", [limit])
    }

    /// Alerts newer than `id`, oldest first.
    public func alerts(after id: Int64) throws -> [EventMark] {
        try marks("WHERE e.rule IS NOT NULL AND e.id > ? ORDER BY e.id", [id])
    }

    /// 0 when there are no events.
    public func latestEventID() throws -> Int64 {
        try pool.read { try Int64.fetchOne($0, sql: "SELECT COALESCE(MAX(id), 0) FROM events") ?? 0 }
    }

    private func marks(_ clause: String, _ arguments: StatementArguments) throws -> [EventMark] {
        try pool.read { db in
            try Row.fetchAll(db, sql: """
                SELECT e.id, e.ts, e.kind, e.severity, e.rule, e.message, p.name, p.app_path, p.app_name
                FROM events e LEFT JOIN processes p ON p.id = e.process_id \(clause)
                """, arguments: arguments).map { row in
                let name: String? = row["name"]
                let app = name.map { AppKey(key: row["app_path"] ?? $0, name: row["app_name"] ?? $0) }
                return EventMark(id: row["id"], ts: row["ts"], kind: row["kind"], severity: row["severity"],
                                 message: row["message"], app: app, rule: row["rule"])
            }
        }
    }
}
