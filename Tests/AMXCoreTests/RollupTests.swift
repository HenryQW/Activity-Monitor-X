import Foundation
import GRDB
import Testing
@testable import AMXCore

/// Aligned to both 60 s and 3600 s.
private let b = 1_800_000_000.0

private struct Rig {
    let db: DatabaseQueue
    let pid: Int64
    init() throws {
        db = try Store.openWriter(path: NSTemporaryDirectory() + "amx-\(UUID().uuidString).sqlite")
        pid = try Self.insertProcess(db, lastSeen: 3e9)
    }
    func addProcess(lastSeen: Double) throws -> Int64 { try Self.insertProcess(db, lastSeen: lastSeen) }
    static func insertProcess(_ db: DatabaseQueue, lastSeen: Double) throws -> Int64 {
        try db.write { db in
            let next = try Int32.fetchOne(db, sql: "SELECT IFNULL(MAX(pid), 0) + 1 FROM processes")!
            let p = ProcessRecord(id: nil, pid: next, startTime: 0, name: "p", path: nil,
                                  appPath: nil, appName: nil, bundleId: nil, teamId: nil, uid: 0, translated: false,
                                  firstSeen: 0, lastSeen: lastSeen)
            try p.insert(db)
            return db.lastInsertedRowID
        }
    }
    func raw(_ ts: Double, cpu: Double, netIn: Double = 0) throws {
        try db.write {
            try ProcessSampleRecord(processId: pid, ts: ts, cpu: cpu, mem: 0, diskR: 0, diskW: 0, energy: 0, gpu: 0,
                                    netIn: netIn, netOut: 0).insert($0)
        }
    }
    func buckets(_ table: String) throws -> [Double] {
        try db.read { try Double.fetchAll($0, sql: "SELECT bucket FROM \(table) ORDER BY bucket") }
    }
    func exec(_ sql: String) throws { try db.write { try $0.execute(sql: sql) } }
    func row(_ sql: String) throws -> Row? { try db.read { try Row.fetchOne($0, sql: sql) } }
    func count(_ table: String) throws -> Int { try db.read { try Int.fetchOne($0, sql: "SELECT COUNT(*) FROM \(table)")! } }
    /// One process row and one system row in the tier for each age, in buckets before `b`.
    func fill(_ tier: String, width: Double, ages: some Sequence<Int>) throws {
        try db.write { db in
            for age in ages {
                let bucket = b - Double(age) * width
                try db.execute(sql: "INSERT INTO process_\(tier)(process_id, bucket, samples) VALUES (?, ?, 1)", arguments: [pid, bucket])
                try db.execute(sql: "INSERT INTO system_\(tier)(bucket, samples) VALUES (?, 1)", arguments: [bucket])
            }
        }
    }
    func usedBytes() throws -> Int64 {
        try db.read {
            try Int64.fetchOne($0, sql: """
                SELECT (page_count - freelist_count) * page_size
                FROM pragma_page_count, pragma_freelist_count, pragma_page_size
                """)!
        }
    }
    func run(_ now: Double, _ policy: RetentionPolicy = RetentionPolicy()) throws {
        try Rollup.run(db: db, now: now, policy: policy)
    }
}

@Suite struct RollupTests {
    @Test func dtWeightedMinuteAverage() throws {
        let r = try Rig()
        try r.raw(b, cpu: 10)
        try r.raw(b + 5, cpu: 100)
        try r.raw(b + 60, cpu: 0)
        try r.exec("INSERT INTO system_samples(ts, cpu, pressure_level) VALUES (\(b), 10, 1), (\(b + 5), 30, 2)")
        // Bucket b is complete once now - 65 >= b + 60.
        try r.run(b + 125)
        let p = try #require(try r.row("SELECT * FROM process_minute WHERE bucket = \(b)"))
        // Hold segments: 10 holds [b, b+5), 100 holds [b+5, b+60).
        #expect(abs((p["cpu_avg"] as Double) - 92.5) < 1e-9)
        #expect(p["cpu_max"] as Double == 100 && p["samples"] as Int == 60)
        let s = try #require(try r.row("SELECT * FROM system_minute WHERE bucket = \(b)"))
        #expect(s["cpu_avg"] as Double == 20 && s["cpu_max"] as Double == 30)
        #expect(s["pressure_level_max"] as Double == 2 && s["samples"] as Int == 2)
    }

    @Test func gapUsesOneTick() throws {
        let r = try Rig()
        try r.raw(b, cpu: 100)
        try r.raw(b + 8 * 3600, cpu: 0)
        try r.run(b + 8 * 3600 + 120)
        let p = try #require(try r.row("SELECT * FROM process_minute WHERE bucket = \(b)"))
        #expect(p["cpu_avg"] as Double == 100 && p["samples"] as Int == 5)
    }

    @Test func sparseRowsCarryForward() throws {
        let r = try Rig()
        try r.raw(b, cpu: 0.3)
        try r.raw(b + 50, cpu: 50)
        try r.raw(b + 110, cpu: 50)
        // Only bucket b is complete; its last row still sees the next row at b + 110.
        try r.run(b + 125)
        let p = try #require(try r.row("SELECT * FROM process_minute WHERE bucket = \(b)"))
        #expect(abs((p["cpu_avg"] as Double) - (0.3 * 50 + 50 * 10) / 60) < 1e-9)
        #expect(p["samples"] as Int == 60)
        #expect(try r.count("process_minute") == 1)
    }

    @Test func rollupBeforeNextRowThenAfter() throws {
        let r = try Rig()
        try r.raw(b + 20, cpu: 10)
        // The next row may still come at b + 80: bucket b must wait.
        try r.run(b + 70)
        #expect(try r.count("process_minute") == 0)
        try r.raw(b + 80, cpu: 10)
        try r.run(b + 60 + 65 + 60)
        let p = try #require(try r.row("SELECT * FROM process_minute WHERE bucket = \(b)"))
        #expect(p["cpu_avg"] as Double == 10 && p["samples"] as Int == 40)
    }

    @Test func carryInSegment() throws {
        let r = try Rig()
        try r.raw(b - 5, cpu: 0)
        try r.run(b + 65)
        // Bucket b - 60 is rolled; bucket b starts after the watermark, but row b - 5 still holds into it.
        try r.raw(b + 50, cpu: 100)
        try r.raw(b + 110, cpu: 100)
        try r.run(b + 125)
        let p = try #require(try r.row("SELECT * FROM process_minute WHERE bucket = \(b)"))
        #expect(abs((p["cpu_avg"] as Double) - (0.0 * 50 + 100 * 10) / 60) < 1e-9)
        #expect(p["cpu_max"] as Double == 100 && p["samples"] as Int == 60)
    }

    @Test func holdSpansThreeBuckets() throws {
        let r = try Rig()
        try r.raw(b, cpu: 0)
        try r.raw(b + 59, cpu: 10)
        try r.raw(b + 124, cpu: 30)
        try r.run(b + 180 + 65)
        // [b+59, b+124) gives 1 s, 60 s, 4 s; the row at b+124 adds one tick to bucket b+120.
        let rows = try r.db.read { try Row.fetchAll($0, sql: "SELECT samples, cpu_avg FROM process_minute ORDER BY bucket") }
        #expect(rows.map { $0["samples"] as Int } == [60, 60, 9])
        #expect(rows.map { $0["cpu_avg"] as Double } == [10.0 / 60, 10, 190.0 / 9])
    }

    @Test func nullMetricDoesNotDilute() throws {
        let r = try Rig()
        try r.exec("""
            INSERT INTO process_samples(process_id, ts, cpu, gpu)
              VALUES (\(r.pid), \(b), 1, NULL), (\(r.pid), \(b + 30), 1, 50), (\(r.pid), \(b + 60), 1, 50)
            """)
        try r.run(b + 125)
        let p = try #require(try r.row("SELECT * FROM process_minute WHERE bucket = \(b)"))
        #expect(p["gpu_avg"] as Double == 50 && p["samples"] as Int == 60)
    }

    @Test func clockStepBackStillRolls() throws {
        let r = try Rig()
        try r.raw(b, cpu: 10)
        try r.run(b + 3665)
        // The clock goes back a day; the next rollup comes within 60 s of the step.
        let back = b - 86_400
        try r.raw(back, cpu: 20)
        try r.run(back + 30)
        try r.raw(back + 60, cpu: 20)
        try r.run(back + 3665)
        #expect(try r.buckets("process_minute") == [back, b])
        #expect(try r.buckets("process_hour") == [back, b])
    }

    @Test func yearGapRollsInFewStatements() throws {
        let r = try Rig()
        let year = 365 * 86_400.0
        try r.raw(b, cpu: 10)
        try r.raw(b + year, cpu: 20)
        final class Count: @unchecked Sendable { var statements = 0 }
        let count = Count()
        r.db.writeWithoutTransaction { $0.trace { _ in count.statements += 1 } }
        try r.run(b + year + 3665)
        // Retention then drops the year-old buckets.
        #expect(try r.buckets("process_minute") == [b + year])
        #expect(try r.buckets("process_hour") == [b + year])
        // One minute and one hour bucket per row, not one statement per empty bucket.
        #expect(count.statements < 100)
    }

    @Test func retentionRunsWhenTheRollFails() throws {
        let r = try Rig()
        let now = 2_000_000_030.0
        try r.exec("INSERT INTO process_minute(process_id, bucket, samples) VALUES (\(r.pid), \(now - RetentionPolicy().minute - 1), 1)")
        try r.raw(now - 600, cpu: 1)
        // As on a full disk, the roll's inserts fail.
        try r.exec("CREATE TRIGGER full BEFORE INSERT ON process_minute BEGIN SELECT RAISE(FAIL, 'database or disk is full'); END")
        #expect(throws: (any Error).self) { try r.run(now) }
        #expect(try r.count("process_minute") == 0)
    }

    @Test func retentionDefaults() {
        let p = RetentionPolicy()
        #expect(p.raw == 86_400 && p.minute == 2_592_000 && p.hour == 7_776_000)
    }

    /// Rows every 60 s: each one holds one full minute bucket, so a bucket's average is that row's value.
    @Test func minuteTierIsSparse() throws {
        let r = try Rig()
        // 10.4 is within 0.5 of the last written 10; 10.8 is not (it would be within 0.5 of 10.4).
        let cpu = [10, 10.4, 10.8, 10.8] + Array(repeating: 10.8, count: 63)
        for (i, v) in cpu.enumerated() { try r.raw(b + Double(i) * 60, cpu: v, netIn: i == 4 ? 1 : 0) }
        try r.run(b + 66 * 60 + 65)
        // 0: first row; 2: cpu moved 0.8; 4 and 5: net_in_max crossed zero; 65: 60 min heartbeat after 5.
        #expect(try r.buckets("process_minute") == [0, 2, 4, 5, 65].map { b + Double($0) * 60 })
    }

    @Test func hourTierFromRawAndSparse() throws {
        let r = try Rig()
        for i in 0...120 { try r.raw(b + Double(i) * 60, cpu: 10) }
        try r.run(b + 7200 + 65)
        // The minute tier holds one row for both hours, so the hour must come from raw rows.
        #expect(try r.buckets("process_minute") == [b, b + 3600])
        let h = try r.db.read { try Row.fetchAll($0, sql: "SELECT * FROM process_hour") }
        // Hour b + 3600 equals hour b, so it is not written.
        #expect(h.count == 1)
        #expect(h.first?["bucket"] as Double? == b && h.first?["samples"] as Int? == 3600)
        #expect(h.first?["cpu_avg"] as Double? == 10 && h.first?["cpu_max"] as Double? == 10)
    }

    @Test func systemTiersAreDense() throws {
        let r = try Rig()
        try r.exec("""
            INSERT INTO system_samples(ts, cpu, thermal_state)
              VALUES (\(b), 10, 1), (\(b + 60), 40, 3), (\(b + 120), 40, 3), (\(b + 3600), 40, 3)
            """)
        // The hour rolls only once the minute watermark reaches b + 3600.
        try r.run(b + 3610)
        #expect(try r.count("system_hour") == 0)
        try r.run(b + 3665)
        #expect(try r.buckets("system_minute") == [b, b + 60, b + 120])
        let s = try #require(try r.row("SELECT * FROM system_hour WHERE bucket = \(b)"))
        #expect(s["cpu_avg"] as Double == 30 && s["cpu_max"] as Double == 40 && s["samples"] as Int == 3)
        #expect(s["thermal_state_max"] as Double == 3)
    }

    @Test func rollsDiskFree() throws {
        let r = try Rig()
        try r.exec("INSERT INTO system_samples(ts, disk_free) VALUES (\(b), 100), (\(b + 5), 300)")
        try r.run(b + 125)
        let s = try #require(try r.row("SELECT * FROM system_minute WHERE bucket = \(b)"))
        #expect(s["disk_free_avg"] as Double == 200 && s["disk_free_max"] as Double == 300)
    }

    @Test func rollupIsIdempotent() throws {
        let r = try Rig()
        for (i, cpu) in [5.0, 50, 20, 80].enumerated() { try r.raw(b + Double(i) * 17, cpu: cpu) }
        try r.exec("INSERT INTO system_samples(ts, cpu) VALUES (\(b), 10), (\(b + 70), 30)")
        let snapshot = {
            try r.db.read { db in
                try ["process_minute", "process_hour", "system_minute", "system_hour"].map {
                    try Row.fetchAll(db, sql: "SELECT * FROM \($0) ORDER BY 1, 2")
                }
            }
        }
        try r.run(b + 3700)
        let first = try snapshot()
        #expect(first.allSatisfy { !$0.isEmpty })
        try r.run(b + 3700)
        #expect(try snapshot() == first)
        // Rewinding the watermarks re-rolls the same buckets; the upsert overwrites stale values.
        try r.exec("DELETE FROM meta; UPDATE process_minute SET cpu_avg = -1; UPDATE system_hour SET cpu_avg = -1")
        try r.run(b + 3700)
        #expect(try snapshot() == first)
    }

    @Test func trimRespectsWindows() throws {
        let r = try Rig()
        let now = 2_000_000_030.0
        let p = RetentionPolicy()
        let cases: [(table: String, column: String, window: Double, extra: String, values: String)] = [
            ("process_samples", "ts", p.raw, "process_id, ", "\(r.pid), "),
            ("system_samples", "ts", p.raw, "", ""),
            ("process_minute", "bucket", p.minute, "process_id, samples, ", "\(r.pid), 1, "),
            ("system_minute", "bucket", p.minute, "samples, ", "1, "),
            ("process_hour", "bucket", p.hour, "process_id, samples, ", "\(r.pid), 1, "),
            ("system_hour", "bucket", p.hour, "samples, ", "1, "),
            ("events", "ts", p.hour, "kind, severity, message, ", "'k', 1, 'm', "),
        ]
        for c in cases {
            for t in [now - c.window - 1, now - c.window + 1] {
                try r.exec("INSERT INTO \(c.table)(\(c.extra)\(c.column)) VALUES (\(c.values)\(t))")
            }
        }
        try r.run(now)
        for c in cases {
            let kept = try r.db.read {
                try Double.fetchAll($0, sql: "SELECT \(c.column) FROM \(c.table) WHERE \(c.column) IN (?, ?)",
                                    arguments: [now - c.window - 1, now - c.window + 1])
            }
            #expect(kept == [now - c.window + 1], "\(c.table)")
        }
    }

    @Test func trimRunsAtMostEvery600s() throws {
        let r = try Rig()
        let now = 2_000_000_030.0
        func addExpired(at t: Double) throws {
            try r.exec("INSERT INTO system_minute(bucket, samples) VALUES (\(t - RetentionPolicy().minute - 1), 1)")
        }
        try addExpired(at: now)
        try r.run(now)
        #expect(try r.count("system_minute") == 0)
        try addExpired(at: now + 599)
        try r.run(now + 599)
        #expect(try r.count("system_minute") == 1)
        try r.run(now + 600)
        #expect(try r.count("system_minute") == 0)
    }

    @Test func pruneDropsStaleProcessesWithoutRows() throws {
        let r = try Rig()
        let now = 2_000_000_030.0
        let stale = now - RetentionPolicy().hour - 1
        let gone = try r.addProcess(lastSeen: stale)
        let kept = try r.addProcess(lastSeen: stale)
        // Its last row, in its last minute, is still within the hour tier's window.
        try r.exec("INSERT INTO process_hour(process_id, bucket, samples) VALUES (\(kept), \(stale + 1), 1)")
        try r.run(now)
        let ids = try r.db.read { try Int64.fetchSet($0, sql: "SELECT id FROM processes") }
        #expect(!ids.contains(gone) && ids.contains(kept))
        // Pruning runs at most every 600 s.
        let later = try r.addProcess(lastSeen: stale)
        try r.run(now + 599)
        #expect(try r.db.read { try ProcessRecord.exists($0, key: later) })
    }

    @Test func vacuumKeepsReusablePagesFree() throws {
        let r = try Rig()
        func free(after pages: Int) throws -> Int {
            try r.exec("""
                CREATE TABLE junk(x);
                WITH RECURSIVE n(i) AS (SELECT 1 UNION ALL SELECT i + 1 FROM n WHERE i < \(pages))
                INSERT INTO junk SELECT randomblob(3000) FROM n;
                DROP TABLE junk;
                """)
            try r.run(b)
            return try r.db.read { try Int.fetchOne($0, sql: "PRAGMA freelist_count")! }
        }
        #expect(try free(after: 100) > 90)
        #expect(try free(after: 3000) == Rollup.reusable)
    }

    @Test func trimKeepsRawTheHourNeeds() throws {
        let r = try Rig()
        for i in 0..<30 { try r.raw(b + Double(i) * 60, cpu: Double(i)) }
        var policy = RetentionPolicy()
        policy.raw = 60
        // Minutes up to b + 1800 are rolled, but hour b is not: its raw rows must stay.
        try r.run(b + 1800 + 65, policy)
        #expect(try r.count("process_minute") == 30)
        #expect(try r.count("process_samples") == 30)
    }

    @Test func sizeCapKeepsUnrolledRaw() throws {
        let r = try Rig()
        let minute = 2_000_000_040.0
        for i in 0..<50 {
            try r.exec("INSERT INTO process_hour(process_id, bucket, samples) VALUES (\(r.pid), \(minute - Double(i) * 3600), 60)")
        }
        // 15_000 rows in the current, incomplete minute: no tier has them yet.
        try r.db.write { db in
            for i in 0..<15_000 {
                try ProcessSampleRecord(processId: r.pid, ts: minute + Double(i) * 0.003, cpu: 1, mem: 0, diskR: 0,
                                        diskW: 0, energy: 0, gpu: 0, netIn: 0, netOut: 0).insert(db)
            }
        }
        let used = "SELECT (SELECT page_count FROM pragma_page_count) - (SELECT freelist_count FROM pragma_freelist_count)"
        let pageSize = try r.db.read { try Int64.fetchOne($0, sql: "PRAGMA page_size")! }
        let baseline = try r.db.read { try Int64.fetchOne($0, sql: used)! } * pageSize
        for i in 1...15_000 {
            try r.exec("INSERT INTO process_minute(process_id, bucket, samples) VALUES (\(r.pid), \(minute - Double(i) * 60), 60)")
        }
        var policy = RetentionPolicy()
        policy.maxBytes = baseline + 4 * pageSize
        #expect(try r.db.read { try Int64.fetchOne($0, sql: used)! } * pageSize > policy.maxBytes)
        try r.run(minute + 50, policy)
        // Minute rows go before hour rows; the raw rows are never deleted.
        #expect(try r.count("process_minute") == 0)
        #expect(try r.count("process_hour") == 50)
        #expect(try r.count("process_samples") == 15_000)
        policy.maxBytes = 1
        try r.run(minute + 55, policy)
        #expect(try r.count("process_hour") == 0)
        #expect(try r.count("process_samples") == 15_000)
    }

    @Test func sizeCapDeletesEndedProcessesWithoutRowsFirst() throws {
        let r = try Rig()
        try r.fill("minute", width: 60, ages: [1, 2000])
        try r.fill("hour", width: 3600, ages: [1, 200])
        let oldest = b - 201 * 3600
        // A process's rows can end up to 65 s after its `last_seen`.
        let withRow = try r.addProcess(lastSeen: oldest - 60)
        try r.exec("INSERT INTO process_hour(process_id, bucket, samples) VALUES (\(withRow), \(oldest), 1)")
        let running = try r.addProcess(lastSeen: .infinity)
        let tables = ["process_minute", "system_minute", "process_hour", "system_hour"]
        let history = try tables.map { try r.buckets($0) }
        var policy = RetentionPolicy()
        policy.maxBytes = try r.usedBytes() + 8 * 4096
        try r.exec("""
            WITH RECURSIVE n(i) AS (SELECT 1 UNION ALL SELECT i + 1 FROM n WHERE i < 2000)
            INSERT INTO processes(pid, start_time, name, path, first_seen, last_seen)
            SELECT i, 1, 'p', hex(zeroblob(100)), 1, \(oldest - 121) FROM n
            """)
        #expect(try r.usedBytes() > policy.maxBytes)
        try r.run(b, policy)
        #expect(try r.usedBytes() <= policy.maxBytes)
        #expect(try r.db.read { try Int64.fetchSet($0, sql: "SELECT id FROM processes") } == [r.pid, withRow, running])
        #expect(try tables.map { try r.buckets($0) } == history)
    }

    @Test func sizeCapKeepsRecentMinutesAndHours() throws {
        let r = try Rig()
        // The oldest kept ages: 24 h and 7 days, plus the reader's holds of 61 min and 25 h.
        try r.fill("minute", width: 60, ages: [1, 1501])
        try r.fill("hour", width: 3600, ages: [1, 193])
        let recent = try r.usedBytes()
        try r.fill("hour", width: 3600, ages: 194..<1194)
        let withOldHours = try r.usedBytes()
        try r.fill("minute", width: 60, ages: 1502..<2502)
        var policy = RetentionPolicy()
        policy.maxBytes = withOldHours + 4 * 4096
        #expect(try r.usedBytes() > policy.maxBytes)
        try r.run(b, policy)
        for table in ["process_minute", "system_minute"] {
            #expect(try r.buckets(table) == [b - 1501 * 60, b - 60], "\(table)")
        }
        for table in ["process_hour", "system_hour"] { #expect(try r.count(table) == 1002, "\(table)") }
        policy.maxBytes = recent + 4 * 4096
        try r.run(b, policy)
        for table in ["process_minute", "system_minute"] {
            #expect(try r.buckets(table) == [b - 1501 * 60, b - 60], "\(table)")
        }
        for table in ["process_hour", "system_hour"] {
            #expect(try r.buckets(table) == [b - 193 * 3600, b - 3600], "\(table)")
        }
    }
}

/// History that age deletes would take, 2 h to 80 days before `b`.
extension RollupTests {
    private static func history() throws -> Rig {
        let r = try Rig()
        _ = try r.addProcess(lastSeen: b - 3600)
        try r.db.write { db in
            for h in 0..<(24 * 80) {
                for table in ["process_hour", "system_hour"] {
                    let process = table == "process_hour" ? "process_id, " : "", id = table == "process_hour" ? "1, " : ""
                    try db.execute(sql: "INSERT INTO \(table)(\(process)bucket, samples, cpu_avg, cpu_max) VALUES (\(id)?, 60, 5, 5)",
                                   arguments: [b - Double(h + 2) * 3600])
                }
            }
            try db.execute(sql: "INSERT INTO events(ts, kind, severity, message) VALUES (?, 'k', 1, 'm')", arguments: [b - 86_400])
            try db.execute(sql: "INSERT INTO meta(key, value) VALUES ('minute_watermark', ?), ('hour_watermark', ?)",
                           arguments: [b - 120, b - 3600])
        }
        return r
    }

    private static func rows(_ r: Rig) throws -> [Int] {
        try ["process_hour", "system_hour", "events", "processes"].map { try r.count($0) }
    }

    private static let year = 365 * 86_400.0

    @Test func forwardStepHoldsAgeDeletes() throws {
        let r = try Self.history()
        try Rollup.markClockStep(db: r.db, at: b + Self.year)
        try r.run(b + Self.year)
        try r.run(b + Self.year + 86_000)
        #expect(try Self.rows(r) == [1920, 1920, 1, 2])
    }

    /// The Mac slept: both clocks moved, so there is no step and the age deletes run.
    @Test func longSleepTrimsAsUsual() throws {
        #expect(!Rollup.isForwardStep(wall: 8 * 3600, elapsed: 8 * 3600))
        let r = try Self.history()
        try r.run(b + Self.year)
        #expect(try Self.rows(r) == [0, 0, 0, 1])
    }

    @Test func ageDeletesResume25HoursAfterAStep() throws {
        let r = try Self.history()
        try Rollup.markClockStep(db: r.db, at: b + Self.year)
        try r.run(b + Self.year)
        try r.run(b + Self.year + 25 * 3600)
        #expect(try Self.rows(r) == [0, 0, 0, 1])
    }

    @Test func sizeCapRunsAfterAStep() throws {
        let r = try Self.history()
        try Rollup.markClockStep(db: r.db, at: b + Self.year)
        var policy = RetentionPolicy()
        policy.maxBytes = 1
        try r.run(b + Self.year + 60, policy)
        #expect(try Self.rows(r) == [0, 0, 1, 2])
    }

    @Test func forwardStepIsWallTimeOverElapsedTime() {
        #expect(Rollup.isForwardStep(wall: Self.year, elapsed: 5))
        #expect(Rollup.isForwardStep(wall: 3605 + 1, elapsed: 5))
        #expect(!Rollup.isForwardStep(wall: 3605, elapsed: 5))
        #expect(!Rollup.isForwardStep(wall: 5, elapsed: 5))
        #expect(!Rollup.isForwardStep(wall: -3600, elapsed: 5))
    }
}

/// The daemon's clock check over several ticks: `elapsed` is a clock that counts sleep.
extension RollupTests {
    private static func ticks(_ watch: inout ClockWatch, _ r: Rig, _ clock: [(wall: Double, elapsed: Double)]) throws {
        for c in clock { try watch.tick(db: r.db, wall: c.wall, elapsed: c.elapsed) }
    }

    @Test func partialBackStepKeepsTheHold() throws {
        let r = try Self.history()
        var watch = ClockWatch()
        let back = b + Self.year - 3600 + 10
        try Self.ticks(&watch, r, [(b, 0), (b + Self.year, 5), (back, 10)])
        try r.run(back)
        try r.run(back + 23 * 3600)
        #expect(try Self.rows(r) == [1920, 1920, 1, 2])
    }

    @Test func backToTheTrueTimeResumesAgeDeletes() throws {
        let r = try Self.history()
        // Past the hour tier's window at the true time: the only row that goes.
        try r.exec("INSERT INTO system_hour(bucket, samples) VALUES (\(b - 100 * 86_400), 1)")
        var watch = ClockWatch()
        try Self.ticks(&watch, r, [(b, 0), (b + Self.year, 5), (b + 10, 10)])
        try r.run(b + 10)
        #expect(try Self.rows(r) == [1920, 1920, 1, 2])
    }

    @Test func restartInsideTheHoldKeepsIt() throws {
        let r = try Self.history()
        var before = ClockWatch()
        try Self.ticks(&before, r, [(b, 0), (b + Self.year, 5)])
        var after = ClockWatch()
        try Self.ticks(&after, r, [(b + Self.year + 3600, 100), (b + Self.year + 3605, 105)])
        try r.run(b + Self.year + 23 * 3600)
        #expect(try Self.rows(r) == [1920, 1920, 1, 2])
        try r.run(b + Self.year + 25 * 3600)
        #expect(try Self.rows(r) == [0, 0, 0, 1])
    }

    /// After a restart there is no true timeline: a step back inside the hold starts it again.
    @Test func restartThenBackStepHoldsAgain() throws {
        let r = try Self.history()
        var before = ClockWatch()
        try Self.ticks(&before, r, [(b, 0), (b + Self.year, 5)])
        var after = ClockWatch()
        let back = b + Self.year - 10 * 86_400
        try Self.ticks(&after, r, [(b + Self.year + 60, 100), (back, 105)])
        try r.run(back + 23 * 3600)
        #expect(try Self.rows(r) == [1920, 1920, 1, 2])
    }

    @Test func secondForwardStepStartsTheHoldAgain() throws {
        let r = try Self.history()
        var watch = ClockWatch()
        let second = b + Self.year + 30 * 86_400
        try Self.ticks(&watch, r, [(b, 0), (b + Self.year, 5), (b + Self.year + 20 * 3600, 5 + 20 * 3600),
                                   (second, 10 + 20 * 3600)])
        try r.run(second + 23 * 3600)
        #expect(try Self.rows(r) == [1920, 1920, 1, 2])
    }
}

/// Small steps back inside the hold: each is under the 60 s jitter, but the clock goes below the mark.
extension RollupTests {
    @Test func smallBackStepKeepsTheHold() throws {
        let r = try Self.history()
        var watch = ClockWatch()
        let back = b + Self.year - 25
        try Self.ticks(&watch, r, [(b, 0), (b + Self.year, 5), (back, 10)])
        try r.run(back)
        try r.run(back + 23 * 3600)
        #expect(try Self.rows(r) == [1920, 1920, 1, 2])
    }

    /// The mark write fails on the step's tick: the next tick must still see the step, or age deletes take the history.
    @Test func failedMarkWriteSeesTheStepAgain() throws {
        let r = try Self.history()
        var watch = ClockWatch()
        try watch.tick(db: r.db, wall: b, elapsed: 0)
        for op in ["INSERT", "UPDATE"] {
            try r.exec("CREATE TRIGGER fail_\(op) BEFORE \(op) ON meta WHEN NEW.key = 'clock_step_at' BEGIN SELECT RAISE(ABORT, 'disk full'); END")
        }
        #expect(throws: (any Error).self) { try watch.tick(db: r.db, wall: b + Self.year, elapsed: 5) }
        try r.exec("DROP TRIGGER fail_INSERT; DROP TRIGGER fail_UPDATE")
        try watch.tick(db: r.db, wall: b + Self.year + 5, elapsed: 10)
        try r.run(b + Self.year + 5)
        let rows = try Self.rows(r)
        #expect(rows == [1920, 1920, 1, 2])
    }

    /// 100 steps of 55 s back: over 1 h in sum, and still far from the true time.
    @Test func manySmallBackStepsKeepTheHold() throws {
        let r = try Self.history()
        var watch = ClockWatch()
        let steps = (1...100).map { (wall: b + Self.year - 50 * Double($0), elapsed: 5 + 5 * Double($0)) }
        try Self.ticks(&watch, r, [(b, 0), (b + Self.year, 5)] + steps)
        let last = steps.last!.wall
        try r.run(last)
        try r.run(last + 23 * 3600)
        #expect(try Self.rows(r) == [1920, 1920, 1, 2])
    }
}
