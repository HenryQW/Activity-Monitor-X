import Foundation
import GRDB
import Testing
@testable import AMXCore

private struct Rig {
    let db: DatabaseQueue
    let pool: DatabasePool
    let pid: Int64
    init(lastSeen: Double, firstSeen: Double = 0, bundleId: String? = nil, teamId: String? = nil) throws {
        let path = NSTemporaryDirectory() + "amx-\(UUID().uuidString).sqlite"
        db = try Store.openWriter(path: path)
        pool = try Store.openReader(path: path)
        pid = try db.write { db in
            let p = ProcessRecord(id: nil, pid: 1, startTime: 0, name: "p", path: nil, appPath: nil, appName: nil,
                                  bundleId: bundleId, teamId: teamId, uid: 0, translated: false, firstSeen: firstSeen, lastSeen: lastSeen)
            try p.insert(db)
            return db.lastInsertedRowID
        }
    }
    func add(pid: Int32, startTime: Double, firstSeen: Double, lastSeen: Double) throws -> Int64 {
        try db.write { db in
            try ProcessRecord(id: nil, pid: pid, startTime: startTime, name: "p", path: nil, appPath: nil, appName: nil,
                              bundleId: nil, teamId: nil, uid: 0, translated: false, firstSeen: firstSeen, lastSeen: lastSeen).insert(db)
            return db.lastInsertedRowID
        }
    }
    func raw(_ ts: Double, cpu: Double, id: Int64? = nil) throws {
        try db.write {
            try ProcessSampleRecord(processId: id ?? pid, ts: ts, cpu: cpu, mem: 0, diskR: 0, diskW: 0, energy: 0, gpu: 0,
                                    netIn: 0, netOut: 0).insert($0)
        }
    }
    func tier(_ table: String, _ bucket: Double, cpu: Double = 0, mem: Double = 0, memMax: Double = 0,
              samples: Int = 1, id: Int64? = nil) throws {
        try db.write {
            try $0.execute(sql: """
                INSERT INTO \(table)(process_id, bucket, samples, cpu_avg, cpu_max, mem_avg, mem_max)
                VALUES (?, ?, ?, ?, ?, ?, ?)
                """, arguments: [id ?? pid, bucket, samples, cpu, cpu, mem, memMax])
        }
    }
    /// 60 processes of 8 apps, every third a system executable, with random hour rows and gaps across 9 days.
    func randomHours() throws {
        var seed: UInt64 = 42
        func rnd() -> Double {
            seed = seed &* 6364136223846793005 &+ 1442695040888963407
            return Double(seed >> 11) / Double(1 << 53)
        }
        try db.write { db in
            for id in 2...61 {
                let first = rnd() * 6 * 86_400, last = first + rnd() * 3 * 86_400
                let path = id % 3 == 0 ? "/usr/bin/p" : "/opt/p"
                try db.execute(sql: """
                    INSERT INTO processes(id, pid, start_time, name, path, app_path, app_name, translated, first_seen, last_seen)
                    VALUES (?, ?, ?, ?, ?, ?, ?, 0, ?, ?)
                    """, arguments: [id, id, first, "p\(id % 10)", path, "/A\(id % 8).app", "A\(id % 8)", first, last])
                var t = (first / 3600).rounded(.down) * 3600
                while t < last {
                    try db.execute(sql: "INSERT INTO process_hour(process_id, bucket, samples, cpu_avg) VALUES (?, ?, 1, ?)",
                                   arguments: [id, t, rnd() * 20])
                    t += 3600 * (1 + (rnd() * 30).rounded(.down))
                }
            }
        }
    }
    func tier(_ table: String, _ bucket: Double, diskR: Double, diskW: Double) throws {
        try db.write {
            try $0.execute(sql: """
                INSERT INTO \(table)(process_id, bucket, samples, disk_r_avg, disk_r_max, disk_w_avg, disk_w_max)
                VALUES (?, ?, 1, ?, ?, ?, ?)
                """, arguments: [pid, bucket, diskR, diskR, diskW, diskW])
        }
    }
    func tracks(_ range: HistoryRange, _ metric: Metric, end: Double, device: Device = .current) throws -> [ProcessTrack] {
        try HistoryReader(pool: pool, device: device).tracks(source: range.source, from: end - range.seconds, to: end, metric: metric)
    }
}

private func spans(_ t: ProcessTrack) -> [[Double]] { t.slices.map { [$0.start, $0.end, $0.value] } }

private let testDevice = Device(cores: 10, memory: 17_179_869_184)

private func sample(_ id: ProcessIdentity, cpu: Double) -> ProcessSample {
    ProcessSample(identity: id, cpu: cpu, mem: 0, diskR: 0, diskW: 0, energy: 0, gpu: 0, netIn: 0, netOut: 0)
}

private func new(_ id: ProcessIdentity, app: String = "A") -> (RawProcess, AppInfo, teamID: String?) {
    (RawProcess(identity: id, name: "p", path: nil, uid: 501, cpuNanos: 0, footprint: 0, diskRead: 0, diskWritten: 0,
                wakeups: 0, translated: false),
     AppInfo(appPath: "/\(app).app", appName: app, bundleID: nil), nil)
}

/// One hour of writer ticks, through the tick that rolls it, without those in `asleep`. Of the long processes, one runs on and
/// the others end 33 s before `ends`.
private func recordedHour(_ base: Double, ends: [Double], asleep: Range<Double> = 0..<0) throws -> (db: DatabaseQueue, reader: HistoryReader) {
    let path = NSTemporaryDirectory() + "amx-\(UUID().uuidString).sqlite"
    let db = try Store.openWriter(path: path)
    let writer = SampleWriter(db: db, path: path, ticksPerCommit: 1000)
    let last = ends.map { $0 - 33 } + [Double.infinity]
    let steady = last.indices.map { ProcessIdentity(pid: Int32(10 + $0), startTime: 0) }
    let changing = last.indices.map { ProcessIdentity(pid: Int32(20 + $0), startTime: 0) }
    var now = base + 2
    for i in 0...733 {
        now = base + 2 + Double(i) * 5
        if asleep.contains(now) { continue }
        let short = ProcessIdentity(pid: Int32(100 + i), startTime: now)
        var samples = [sample(short, cpu: 50)], started = [new(short, app: "C")]
        for k in last.indices {
            if now <= last[k] {
                samples.append(sample(steady[k], cpu: 10))
                samples.append(sample(changing[k], cpu: Double(i % 5) * 20 + Double(i / 12 % 2) * 40))
            }
            if i == 0 { started += [new(steady[k]), new(changing[k], app: "B")] }
        }
        var system = SystemSample()
        system.cpu = Double(i % 7) * 10
        try writer.write(now: now, processes: samples, newProcesses: started, system: system)
    }
    try writer.flush()
    try Rollup.run(db: db, now: now, policy: RetentionPolicy())
    return (db, HistoryReader(pool: try Store.openReader(path: path), isRunning: { _ in true }))
}

@Suite struct HistoryReaderTests {
    @Test func scoreTracksFromTiers() throws {
        let r = try Rig(lastSeen: 3600)
        try r.tier("process_minute", 0, cpu: 100, mem: 4_294_967_296, memMax: 4_294_967_296)
        let minute = try #require(try r.tracks(.day, .score, end: 86_400, device: testDevice).first)
        #expect(minute.slices.first?.value == 17.5)
        let raw = try Rig(lastSeen: 59)
        try raw.raw(0, cpu: 50)
        #expect(try #require(try raw.tracks(.hour, .score, end: 60, device: testDevice).first).slices.first?.value == 2.5)
    }

    @Test func tracksCarryBundleTeamAndUID() throws {
        let r = try Rig(lastSeen: 59, bundleId: "com.x", teamId: "T1")
        try r.raw(0, cpu: 1)
        let t = try #require(try r.tracks(.hour, .cpu, end: 60).first)
        #expect(t.candidate == GroupCandidate(name: "p", path: nil, bundleID: "com.x", teamID: "T1"))
        #expect(t.uid == 0)
    }

    @Test func processesWithEqualFactsShareThem() throws {
        let r = try Rig(lastSeen: 59, bundleId: "com.x")
        try r.db.write { db in
            for (pid, name) in [(2, "p"), (3, "q")] {
                try db.execute(sql: """
                    INSERT INTO processes(pid, start_time, name, bundle_id, uid, translated, first_seen, last_seen)
                    VALUES (?, 0, ?, 'com.x', 0, 0, 0, 59)
                    """, arguments: [pid, name])
            }
            try db.execute(sql: "INSERT INTO process_samples(ts, process_id, cpu) SELECT 0, id, 1 FROM processes")
        }
        let t = try r.tracks(.hour, .cpu, end: 60).sorted { $0.pid < $1.pid }
        #expect(t.map(\.name) == ["p", "p", "q"])
        #expect(t[0].facts === t[1].facts)
    }

    @Test func emptyDatabaseGivesNoTracks() throws {
        let r = try Rig(lastSeen: 0)
        #expect(try r.tracks(.day, .cpu, end: 86_400).isEmpty)
    }

    /// The hour tier is sparse: a missing hour carries the last row until `last_seen`.
    @Test func totalsPerIntervalFromHourTier() throws {
        let r = try Rig(lastSeen: 10_740)
        try r.tier("process_hour", 0, cpu: 10)
        try r.tier("process_hour", 7200, cpu: 30, samples: 3600)
        let reader = HistoryReader(pool: r.pool)
        func totals(_ bounds: [Double]) throws -> [Double?] {
            let tracks = try reader.tracks(source: .hour, from: bounds[0], to: bounds[bounds.count - 1], metric: .cpu)
            return CalendarBucket.read(tracks, bounds: bounds).map(\.total)
        }
        #expect(try totals([0, 3600, 7200, 10_800, 14_400]) == [10, 10, 30, nil])
        // Half of the interval has data, and a gap counts as 0; an interval of no width has none.
        #expect(try totals([9000, 12_600, 12_600]) == [15, nil])
    }

    /// The range before and the usual profile, which keep no tracks, against the same from tracks: for every app, and for
    /// a group whose first record is later than the Mac's.
    @Test func pastMatchesTracks() throws {
        let r = try Rig(lastSeen: 0)
        try r.randomHours()
        let reader = HistoryReader(pool: r.pool)
        let to = 8 * 86_400.0
        let all = try reader.tracks(source: .hour, from: 0, to: to, metric: .cpu)
        let from = AppSeries.recordedStart(all, from: 0)
        let group = ProcessGroup(name: "g", rule: .condition(GroupCondition(field: .name, op: .equals, value: "p1")))
        let cases: [(scope: ProcessGroup?, hideQuiet: Bool)] = [(nil, true), (nil, false), (group, false)]
        for (scope, hideQuiet) in cases {
            let tracks = scope.map { GroupScores.members(all, of: $0) } ?? all
            #expect((AppSeries.recordedStart(tracks, from: 0) > from) == (scope != nil))
            let hidden = hideQuiet ? QuietFilter.hidden(tracks, metric: .cpu, from: from, to: to) : []
            #expect(hidden.isEmpty != hideQuiet)
            let ranks = AppSeries.ranking(tracks, from: from, to: to, bucket: 3600, excluding: hidden)
            let usual = UsualProfile(tracks)
            let past = try reader.past(source: .hour, from: 0, to: to, metric: .cpu, scope: scope, hideQuiet: hideQuiet, usual: true)
            let averages = try #require(past.averages)
            #expect(!ranks.isEmpty && past.profile.days == usual.days)
            #expect(abs(averages.values.reduce(0, +) - ranks.reduce(0) { $0 + $1.average }) < 1e-9)
            for rank in ranks {
                #expect(abs(averages[rank.app, default: 0] - rank.average) < 1e-9)
                let expected = try #require(usual.usual(of: rank.app, from: to, to: to + 86_400))
                let streamed = try #require(past.profile.usual(of: rank.app, from: to, to: to + 86_400))
                #expect(abs(streamed - expected) < 1e-9)
            }
        }
        let none = try reader.past(source: .hour, from: 90 * 86_400, to: 97 * 86_400, metric: .cpu, scope: nil, hideQuiet: true, usual: true)
        #expect(none.averages == nil && none.profile.days == 0)
    }

    /// The Calendar's read, which keeps no tracks, against the buckets of tracks: for every app and for a filter.
    @Test func streamedCalendarBucketsMatchTracks() throws {
        let r = try Rig(lastSeen: 0)
        try r.randomHours()
        let reader = HistoryReader(pool: r.pool)
        let bounds = Array(stride(from: 0.0, through: 8 * 86_400, by: 3600))
        let tracks = try reader.tracks(source: .hour, from: 0, to: 8 * 86_400, metric: .cpu)
        let filters: [(ProcessTrack) -> Bool] = [{ _ in true }, { $0.name == "p1" }, { _ in false }]
        for keeps in filters {
            let expected = CalendarBucket.read(tracks.filter(keeps), bounds: bounds)
            let read = try reader.calendarBuckets(metric: .cpu, everyApp: false, source: .hour, bounds: bounds, bucket: 3600, keeps: keeps)
            #expect(read.recorded && read.buckets.count == expected.count)
            for (a, b) in zip(read.buckets, expected) {
                #expect((a.total == nil) == (b.total == nil) && a.apps.keys == b.apps.keys)
                #expect(b.apps.allSatisfy { abs(a.apps[$0.key, default: -1] - $0.value) < 1e-9 })
            }
        }
        // An old day has hour rows only: the total of a shorter bar stays the sum of its apps.
        try r.tier("process_hour", 0, cpu: 20)
        try r.db.write { try $0.execute(sql: "INSERT INTO system_hour(bucket, samples, cpu_avg) VALUES (0, 720, 50)") }
        let old = try reader.calendarBuckets(metric: .cpu, everyApp: true, source: .hour, bounds: [0, 300], bucket: 300, keeps: { _ in true })
        let bar = try #require(old.buckets.first), total = try #require(bar.total)
        #expect(abs(total - bar.apps.values.reduce(0, +)) < 1e-9)
        let later = try reader.calendarBuckets(metric: .cpu, everyApp: false, source: .hour, bounds: [90 * 86_400, 91 * 86_400],
                                               bucket: 86_400, keeps: { _ in true })
        #expect(!later.recorded && later.buckets.map(\.total) == [nil])
    }

    @Test func rawRowsHoldUntilNextRow() throws {
        let r = try Rig(lastSeen: 59)
        try r.raw(0, cpu: 10)
        try r.raw(30, cpu: 50)
        let t = try #require(try r.tracks(.hour, .cpu, end: 60).first)
        #expect(spans(t) == [[0, 30, 10], [30, 60, 50]])
    }

    @Test func endedProcessLastRowCoversOneTick() throws {
        let r = try Rig(lastSeen: 0)
        try r.raw(10, cpu: 50)
        #expect(try r.tracks(.hour, .cpu, end: 60).map(spans) == [[[10, 15, 50]]])
        try r.raw(40, cpu: 20)
        #expect(try r.tracks(.hour, .cpu, end: 30).map(spans) == [[[10, 30, 50]]])
    }

    @Test func openProcessHoldsOnlyWhileItsPidRuns() throws {
        let r = try Rig(lastSeen: .infinity)
        try r.db.write { try $0.execute(sql: "INSERT INTO system_samples(ts) VALUES (0), (55)") }
        try r.raw(0, cpu: 3)
        func read(pidRuns: Bool) throws -> [[[Double]]] {
            try HistoryReader(pool: r.pool, isRunning: { _ in pidRuns }).tracks(source: .raw, from: 0, to: 60, metric: .cpu).map(spans)
        }
        #expect(try read(pidRuns: false) == [[[0, 5, 3]]])
        #expect(try read(pidRuns: true) == [[[0, 60, 3]]])
    }

    /// pid 1 belongs to root.
    @Test func isRunningSeesOwnAndOtherUsersProcesses() {
        #expect(HistoryReader.isRunning(getpid()))
        #expect(HistoryReader.isRunning(1))
        #expect(!HistoryReader.isRunning(.max))
    }

    @Test func manyShortProcessesAddUpToTheirSamples() throws {
        let r = try Rig(lastSeen: 0)
        for i in 0..<12 {
            let ts = Double(i) * 5
            try r.raw(ts, cpu: 40, id: r.add(pid: Int32(100 + i), startTime: ts, firstSeen: ts, lastSeen: ts))
        }
        let tracks = try HistoryReader(pool: r.pool).tracks(source: .raw, from: 0, to: 60, metric: .cpu)
        let ranks = AppSeries.ranking(tracks, from: 0, to: 60, bucket: 15)
        #expect(ranks.count == 1 && ranks[0].processes.count == 12)
        #expect(abs(ranks[0].average - 40) < 1e-9 && abs(ranks[0].peak - 40) < 1e-9)
    }

    @Test func quietLiveProcessHoldsBesideAnEndedOne() throws {
        let r = try Rig(lastSeen: .infinity)
        try r.db.write { try $0.execute(sql: "INSERT INTO system_samples(ts) VALUES (0), (55)") }
        try r.raw(0, cpu: 3)
        try r.raw(0, cpu: 80, id: r.add(pid: 100, startTime: 0, firstSeen: 0, lastSeen: 0))
        let tracks = try r.tracks(.hour, .cpu, end: 60).sorted { $0.pid < $1.pid }
        #expect(tracks.map(spans) == [[[0, 60, 3]], [[0, 5, 80]]])
    }

    /// The Mac slept from 35 to 3000.
    @Test func processGoneAfterSleepCoversOneTick() throws {
        let r = try Rig(lastSeen: 0)
        try r.raw(0, cpu: 10)
        try r.raw(30, cpu: 20)
        let woke = try r.add(pid: 100, startTime: 0, firstSeen: 0, lastSeen: 3000)
        try r.raw(30, cpu: 1, id: woke)
        try r.raw(3000, cpu: 2, id: woke)
        let tracks = try r.tracks(.hour, .cpu, end: 3600).sorted { $0.pid < $1.pid }
        #expect(tracks.map(spans) == [[[0, 30, 10], [30, 35, 20]], [[30, 35, 1], [3000, 3005, 2]]])
    }

    @Test func reusedPidDoesNotOverlap() throws {
        let r = try Rig(lastSeen: 0)
        try r.raw(0, cpu: 10, id: r.add(pid: 100, startTime: 0, firstSeen: 0, lastSeen: 0))
        try r.raw(20, cpu: 30, id: r.add(pid: 100, startTime: 18, firstSeen: 20, lastSeen: 20))
        let tracks = try r.tracks(.hour, .cpu, end: 60).sorted { $0.startTime < $1.startTime }
        #expect(tracks.map(spans) == [[[0, 5, 10]], [[20, 25, 30]]])
    }

    /// The last row covers its `samples` seconds from the bucket or the first tick; a row carried into a later bucket
    /// ends one tick after `last_seen`.
    @Test func endedProcessLastTierRowCoversItsSamples() throws {
        let r = try Rig(lastSeen: 0)
        let whole = try r.add(pid: 100, startTime: 0, firstSeen: 0, lastSeen: 7200)
        let late = try r.add(pid: 101, startTime: 7322, firstSeen: 7325, lastSeen: 7325)
        let carried = try r.add(pid: 102, startTime: 0, firstSeen: 0, lastSeen: 14_400)
        let tiers: [(table: String, source: HistorySource, late: Double, carried: Double, samples: Int)] = [
            ("process_minute", .minute, 7320, 14_340, 60), ("process_hour", .hour, 7200, 7200, 3600),
        ]
        for tier in tiers {
            try r.tier(tier.table, 7200, cpu: 10, samples: 40, id: whole)
            try r.tier(tier.table, tier.late, cpu: 20, samples: 15, id: late)
            try r.tier(tier.table, tier.carried, cpu: 30, samples: tier.samples, id: carried)
            let tracks = try HistoryReader(pool: r.pool).tracks(source: tier.source, from: 0, to: 20_000, metric: .cpu)
                .sorted { $0.pid < $1.pid }
            #expect(tracks.map(spans) == [[[7200, 7240, 10]], [[7325, 7340, 20]], [[tier.carried, 14_405, 30]]])
        }
    }

    @Test func rawAndMinuteTotalsAgree() throws {
        let path = NSTemporaryDirectory() + "amx-\(UUID().uuidString).sqlite"
        let db = try Store.openWriter(path: path)
        let writer = SampleWriter(db: db, path: path)
        let base = 1_800_000_000.0
        let quiet = ProcessIdentity(pid: 1, startTime: 0)
        for i in 0...24 {
            let now = base + Double(i) * 5
            let short = ProcessIdentity(pid: Int32(100 + i), startTime: now)
            try writer.write(now: now, processes: [sample(quiet, cpu: 10), sample(short, cpu: 50)],
                             newProcesses: i == 0 ? [new(quiet), new(short)] : [new(short)], system: SystemSample())
        }
        // The first two minutes are complete 65 s after their end.
        try Rollup.run(db: db, now: base + 185, policy: RetentionPolicy())
        let reader = HistoryReader(pool: try Store.openReader(path: path))
        for source in [HistorySource.raw, .minute] {
            let total = try reader.tracks(source: source, from: base, to: base + 120, metric: .cpu)
                .flatMap(\.slices).reduce(0.0) { $0 + $1.value * ($1.end - $1.start) }
            #expect(abs(total - 7200) < 1e-6)  // 24 x 5 s x 50 % + 120 s x 10 %
        }
    }

    /// 12 min without a tick, from the 5th tick of a minute to the 6th place of another one. One long process of each
    /// kind ends at the first tick after the sleep.
    @Test func sleepStaysEmptyInMinuteRows() throws {
        let base = 1_800_000_000.0, from = base + 60, to = base + 3600
        let (sleep, wake) = (base + 1227, base + 1947)
        let (db, reader) = try recordedHour(base, ends: [base + 1980], asleep: sleep..<wake)
        func total(_ tracks: [ProcessTrack], _ app: String) -> Double {
            tracks.filter { $0.app.name == app }.flatMap(\.slices).reduce(0) { $0 + $1.value * ($1.end - $1.start) }
        }
        func cpu() throws -> [Double] { try reader.system(source: .raw, from: from, to: to, bucket: 5).map(\.cpu) }
        let raw = try reader.tracks(source: .raw, from: from, to: to, metric: .cpu), system = try cpu()
        let day = try reader.tracks(source: .minute, from: from, to: to, metric: .cpu)
        try db.write { db in
            for table in ["process_samples", "system_samples"] {
                try db.execute(sql: "DELETE FROM \(table) WHERE ts < ?", arguments: [base + 2960])
            }
        }
        for tracks in [day, try reader.tracks(source: .raw, from: from, to: to, metric: .cpu)] {
            #expect(tracks.flatMap(\.slices).allSatisfy { $0.end <= sleep || $0.start >= wake })
            for app in ["B", "C"] { #expect(abs(total(tracks, app) - total(raw, app)) < 1e-6) }
            // The raw rule ends a quiet process 5 s after its last row, which is 20 s before the last tick here.
            #expect(abs(total(tracks, "A") - total(raw, "A") - 2 * 20 * 10) < 1e-6)
            let quiet = try #require(tracks.first { $0.pid == 11 })
            #expect(quiet.slices.contains { $0.end == sleep } && quiet.slices.contains { $0.start == wake })
            #expect(quiet.slices.last?.end == to)
        }
        let filled = try cpu()
        #expect(filled.count == system.count)
        #expect(abs(filled.reduce(0, +) - system.reduce(0, +)) / Double(system.count) < 0.1)
    }

    /// A bucket alone between two gaps shows its ticks from its start on.
    @Test(arguments: [(HistorySource.minute, "minute", 60.0), (.hour, "hour", 3600)])
    func quietProcessSkipsMissingBuckets(source: HistorySource, tier: String, width: Double) throws {
        let r = try Rig(lastSeen: 1e9)
        let half = Int(width / 10)
        try r.tier("process_\(tier)", 0, cpu: 10, samples: Int(width))
        try r.db.write { db in
            for (bucket, ticks) in [(0, 2 * half), (1, half), (3, 1), (5, half), (6, 2 * half)] {
                try db.execute(sql: "INSERT INTO system_\(tier)(bucket, samples) VALUES (?, ?)", arguments: [Double(bucket) * width, ticks])
            }
        }
        let tracks = try HistoryReader(pool: r.pool).tracks(source: source, from: 0, to: 7 * width, metric: .cpu)
        #expect(tracks.map(spans) == [[[0, 1.5 * width, 10], [3 * width, 3 * width + 5, 10], [5.5 * width, 7 * width, 10]]])
    }

    /// Awake from half to 55/60 of a bucket, and a process that starts 2/60 after the wake: its row is as long as it recorded.
    @Test(arguments: [(HistorySource.minute, "minute", 60.0), (.hour, "hour", 3600)])
    func lateStartBeforeAGapKeepsItsRow(source: HistorySource, tier: String, width: Double) throws {
        let start = width * 32 / 60, end = width * 55 / 60, wake = width * 3.5
        let r = try Rig(lastSeen: 1e9, firstSeen: start)
        try r.tier("process_\(tier)", 0, cpu: 100, samples: Int(end - start))
        try r.db.write { db in
            for (bucket, ticks) in [(0, width / 12), (3, width / 10)] {
                try db.execute(sql: "INSERT INTO system_\(tier)(bucket, samples) VALUES (?, ?)", arguments: [Double(bucket) * width, Int(ticks)])
            }
        }
        let tracks = try HistoryReader(pool: r.pool).tracks(source: source, from: 0, to: 4 * width, metric: .cpu)
        #expect(tracks.map(spans) == [[[start, end, 100], [wake, 4 * width, 100]]])
    }

    /// Minutes awake of a 6 h recording: early, middle and late in their hours and minutes, with one and with many gaps.
    private static let awakePatterns: [[Range<Double>]] = [
        [30..<55, 180..<200],
        [0..<5, 50..<59, 125..<130],
        [0..<20, 185..<190, 355..<360],
        [0.5..<2.3, 5.1..<5.4, 9..<10.9, 13.7..<14.2, 17..<17.2, 110..<121, 240..<240.1, 299.5..<300.5],
    ] + (0..<8).map { seed in
        var state = UInt64(seed), at = 0.0, ranges: [Range<Double>] = []
        func rnd() -> Double {
            state = state &* 6364136223846793005 &+ 1442695040888963407
            return Double(state >> 11) / Double(1 << 53)
        }
        while true {
            let start = at + rnd() * rnd() * 150, end = start + 0.1 + rnd() * rnd() * 25
            guard end < 360 else { return ranges }
            ranges.append(start..<end)
            at = end
        }
    }

    /// No row loses recorded seconds to a gap, and nothing is held in a bucket without data: the last tick before a gap can reach
    /// into the next bucket, which then has process rows only.
    @Test(arguments: awakePatterns) func tiersKeepWhatTheyRecordedAroundGaps(awake: [Range<Double>]) throws {
        let base = 1_800_000_000.0, end = base + 6 * 3600
        let path = NSTemporaryDirectory() + "amx-\(UUID().uuidString).sqlite"
        let db = try Store.openWriter(path: path)
        let writer = SampleWriter(db: db, path: path, ticksPerCommit: 1000)
        // In each range, processes that start at its start, 2 min later, in its middle and in its last seconds. Of each
        // pair, one ends in the range and the other runs on.
        var lives = [0..<Double.infinity]
        for r in awake {
            let (from, to) = (r.lowerBound * 60, r.upperBound * 60)
            for start in [from, from + 120, (from + to) / 2, to - 12] where start >= from && start < to {
                lives += [start..<((start + to) / 2), start..<Double.infinity]
            }
        }
        var started: Set<Int> = []
        for tick in 0..<(6 * 720) {
            let at = Double(tick) * 5 + 2
            guard awake.contains(where: { $0.contains(at / 60) }) else { continue }
            var samples: [ProcessSample] = [], new: [(RawProcess, AppInfo, teamID: String?)] = []
            for i in lives.indices where lives[i].contains(at) {
                let id = ProcessIdentity(pid: Int32(i + 1), startTime: 0)
                samples.append(sample(id, cpu: i % 3 == 0 ? 10 : Double((i + tick) % 7) * 15))
                if started.insert(i).inserted { new.append(AMXCoreTests.new(id)) }
            }
            try writer.write(now: base + at, processes: samples, newProcesses: new, system: SystemSample())
        }
        try writer.flush()
        try Rollup.run(db: db, now: end + 65, policy: RetentionPolicy())

        let reader = HistoryReader(pool: try Store.openReader(path: path), isRunning: { _ in true })
        for (source, tier, width) in [(HistorySource.minute, "minute", 60.0), (.hour, "hour", 3600)] {
            let (rows, recorded) = try db.read { db in
                (try Row.fetchAll(db, sql: "SELECT process_id, bucket, samples, cpu_avg FROM process_\(tier)"),
                 Set(try Double.fetchAll(db, sql: "SELECT bucket FROM system_\(tier)")))
            }
            let tracks = try reader.tracks(source: source, from: base, to: end, metric: .cpu)
            let slices = Dictionary(uniqueKeysWithValues: tracks.map { ($0.processID, $0.slices) })
            #expect(!rows.isEmpty)
            var expected: [Int64: Double] = [:], lost = 0
            for row in rows {
                let id: Int64 = row[0], bucket: Double = row[1], seconds: Double = row[2]
                expected[id, default: 0] += seconds * (row[3] as Double)
                let shown = slices[id, default: []].reduce(0) { $0 + max(0, min($1.end, bucket + width) - max($1.start, bucket)) }
                if shown < seconds - 1e-6 { lost += 1 }
            }
            #expect(lost == 0, "\(tier) rows shorter than their recorded seconds, of \(rows.count)")
            #expect(expected.allSatisfy { id, sum in slices[id, default: []].reduce(0) { $0 + $1.value * ($1.end - $1.start) } >= sum - 1e-6 })
            let empty = stride(from: base, to: end, by: width).filter { b in !recorded.contains(b) && !rows.contains { $0[1] == b } }
            #expect(source == .hour || !empty.isEmpty)
            let last = recorded.max()!
            #expect(tracks.flatMap(\.slices).allSatisfy { s in !empty.contains { $0 < last && s.start < $0 + width && s.end > $0 } })
        }
    }

    /// The size cap deletes the raw rows that the tiers hold, from the oldest on, and can stop inside a tick: 65 s before the
    /// hour are left directly after its roll, and more when it stops in the middle of an hour.
    @Test(arguments: [3535.0, 1760]) func fullHourAfterRawRowsAreDeleted(cut: Double) throws {
        let base = 1_800_000_000.0, from = base + 60, to = base + 3660
        // `rawStart` is 3600 and 1860 for the two cuts: processes end around it.
        let (db, reader) = try recordedHour(base, ends: [base + 1860, base + 3600])
        func read() throws -> (tracks: [ProcessTrack], system: [SystemPoint]) {
            (try reader.tracks(source: .raw, from: from, to: to, metric: .cpu).sorted { $0.processID < $1.processID },
             try reader.system(source: .raw, from: from, to: to, bucket: 15))
        }
        func averages(_ tracks: [ProcessTrack]) -> [AppKey: Double] {
            Dictionary(uniqueKeysWithValues: AppSeries.ranking(tracks, from: from, to: to, bucket: 15).map { ($0.app, $0.average) })
        }
        let whole = try read()
        try db.write { db in
            for table in ["process_samples", "system_samples"] {
                try db.execute(sql: "DELETE FROM \(table) WHERE ts < ?", arguments: [base + cut])
            }
            try db.execute(sql: """
                DELETE FROM process_samples
                WHERE (ts, process_id) IN (SELECT ts, process_id FROM process_samples ORDER BY ts, process_id LIMIT 1)
                """)
        }
        let filled = try read()

        #expect(AppSeries.recordedStart(whole.tracks, from: 0) == from && AppSeries.recordedStart(filled.tracks, from: 0) == from)
        let (expected, apps) = (averages(whole.tracks), averages(filled.tracks))
        #expect(expected.count == 3 && apps.keys == expected.keys)
        #expect(apps.allSatisfy { abs($0.value - expected[$0.key, default: -1]) < 1e-6 })
        #expect(filled.tracks.map(\.processID) == whole.tracks.map(\.processID))
        for (a, b) in zip(filled.tracks, whole.tracks) {
            #expect(abs(a.average(from: from, to: to) - b.average(from: from, to: to)) < 1e-6)
            #expect(a.slices.first?.start == b.slices.first?.start && a.slices.last?.end == b.slices.last?.end)
            #expect(zip(a.slices, a.slices.dropFirst()).allSatisfy { $0.end == $1.start })
        }

        #expect(filled.system.map(\.bucket) == (0..<240).map { from + Double($0) * 15 })
        func mean(_ points: [SystemPoint]) -> Double { points.reduce(0) { $0 + $1.cpu } / Double(points.count) }
        #expect(abs(mean(filled.system) - mean(whole.system)) < 1e-6)
    }

    @Test func rawStartIsNilWhereRecordingBegan() throws {
        let r = try Rig(lastSeen: 1e9)
        let reader = HistoryReader(pool: r.pool)
        try r.raw(90, cpu: 1)
        try r.db.write {
            try $0.execute(sql: """
                INSERT INTO system_samples(ts) VALUES (90);
                INSERT INTO system_minute(bucket, samples) VALUES (60, 6);
                INSERT OR REPLACE INTO meta(key, value) VALUES ('minute_watermark', 600);
                """)
        }
        #expect(try reader.rawStart() == nil)
        try r.db.write { try $0.execute(sql: "INSERT INTO system_minute(bucket, samples) VALUES (0, 12)") }
        #expect(try reader.rawStart() == 180)
    }

    @Test func tracksCarryLastSeen() throws {
        let r = try Rig(lastSeen: 100)
        try r.raw(0, cpu: 10)
        #expect(try r.tracks(.hour, .cpu, end: 200).first?.lastSeen == 100)
    }

    @Test func endedProcessStopsAtLastSeen() throws {
        let r = try Rig(lastSeen: 100)
        try r.tier("process_minute", 0, cpu: 20)
        try r.tier("process_minute", 60, cpu: 20)
        let t = try #require(try r.tracks(.day, .cpu, end: 3600).first)
        #expect(t.slices.last?.end == 105)
    }

    @Test func openProcessStopsAtWritersLastMinute() throws {
        let r = try Rig(lastSeen: .infinity)
        try r.tier("process_minute", 0, cpu: 20)
        // The writer's last ticks; it stopped at 125, in the minute that 121 opened.
        try r.db.write { try $0.execute(sql: "INSERT INTO system_samples(ts) VALUES (116), (121), (125)") }
        let t = try #require(try r.tracks(.day, .cpu, end: 3600).first)
        #expect(t.slices.last?.end == 181)
    }

    @Test func carryInFromBeforeRange() throws {
        let r = try Rig(lastSeen: 1e9)
        try r.tier("process_minute", -1800, cpu: 7)
        let t = try #require(try r.tracks(.day, .cpu, end: 86_400).first)
        #expect(spans(t) == [[0, 1860, 7]])
    }

    @Test func idleHeartbeatHolds() throws {
        let r = try Rig(lastSeen: 1e9)
        let end = 7 * 86_400.0
        for d in 0..<7 { try r.tier("process_hour", Double(d) * 86_400, cpu: 3) }
        let t = try #require(try r.tracks(.week, .cpu, end: end).first)
        // Each hour row holds 90 000 s, so consecutive slices abut with no gap.
        #expect(t.slices.count == 7)
        #expect(t.slices.first?.start == 0 && t.slices.last?.end == end)
        for (a, b) in zip(t.slices, t.slices.dropFirst()) { #expect(a.end == b.start) }
    }

    @Test func shortLivedProcessHoldsHourRowOnlyWhileAlive() throws {
        let b = 7200.0
        let r = try Rig(lastSeen: b + 1800, firstSeen: b + 1800)
        try r.tier("process_hour", b, cpu: 50, samples: 40)
        let t = try #require(try r.tracks(.week, .cpu, end: 7 * 86_400).first)
        #expect(spans(t) == [[b + 1800, b + 1840, 50]])
    }

    @Test func processStartingAtRangeEndGivesNoTrack() throws {
        let r = try Rig(lastSeen: 1e9, firstSeen: 3599)
        try r.tier("process_minute", 3540, cpu: 5)
        #expect(try r.tracks(.day, .cpu, end: 3599).isEmpty)
        #expect(try r.tracks(.day, .cpu, end: 3600).map(spans) == [[[3599, 3600, 5]]])
    }

    @Test func memoryUsesFootprintAvg() throws {
        let r = try Rig(lastSeen: 1e9)
        try r.tier("process_hour", 0, mem: 1e9, memMax: 2e9)
        let s = try #require(try r.tracks(.week, .memory, end: 3600).first?.slices.first)
        #expect(s.value == 1e9)
    }

    @Test func rawGapPastHeartbeatCoversOneTick() throws {
        let r = try Rig(lastSeen: 100)
        try r.raw(0, cpu: 1)
        try r.raw(100, cpu: 2)
        let t = try #require(try r.tracks(.hour, .cpu, end: 200).first)
        #expect(spans(t) == [[0, 5, 1], [100, 105, 2]])
    }

    @Test func lastRowCappedAtHold() throws {
        let r = try Rig(lastSeen: 1e9)
        try r.tier("process_minute", 0, cpu: 4)
        let t = try #require(try r.tracks(.day, .cpu, end: 86_400).first)
        #expect(spans(t) == [[0, 3660, 4]])
    }

    @Test func carryInAfterGapLongerThanHeartbeat() throws {
        let r = try Rig(lastSeen: 1e9)
        try r.tier("process_minute", 86_400 - 86_400 - 3630, cpu: 9)
        let t = try #require(try r.tracks(.day, .cpu, end: 86_400).first)
        #expect(spans(t) == [[0, 30, 9]])
    }

    @Test func diskSumsReadAndWrite() throws {
        let r = try Rig(lastSeen: 1e9)
        try r.tier("process_hour", 0, diskR: 3, diskW: 4)
        let s = try #require(try r.tracks(.week, .disk, end: 3600).first?.slices.first)
        #expect(s.value == 7)
    }

    /// An older helper could store 2^64 bytes in 5 s; the highest real rate seen is 3.3e9.
    @Test func impossibleWriteRateCountsAsZero() throws {
        for (table, range, rate) in [("process_minute", HistoryRange.day, 4.2e17), ("process_hour", HistoryRange.week, 5e15)] {
            let r = try Rig(lastSeen: 1e9)
            try r.tier(table, 0, diskR: 3, diskW: rate)
            try r.tier(table, 3600, diskR: 3, diskW: 3.3e9)
            let t = try #require(try r.tracks(range, .disk, end: range.seconds).first)
            #expect(t.slices.map(\.value) == [3, 3.3e9 + 3])
        }
    }

    @Test func systemSeriesUsesTierForRange() throws {
        let r = try Rig(lastSeen: 0)
        try r.db.write {
            try $0.execute(sql: "INSERT INTO system_samples(ts, cpu, mem_used, swap_used, pressure_level, thermal_state) VALUES (0, 10, 100, 7, 1, 0), (5, 30, 300, 9, 2, 1), (20, 50, 500, 0, 1, 0)")
            try $0.execute(sql: "INSERT INTO system_minute(bucket, samples, cpu_avg, cpu_max, mem_used_avg, mem_used_max, swap_used_max, pressure_level_max, thermal_state_max) VALUES (0, 12, 40, 90, 400, 450, 8, 4, 2), (60, 12, 60, 90, 600, 650, 3, 1, 0), (900, 12, 20, 90, 200, 250, 0, 1, 0)")
        }
        let reader = HistoryReader(pool: r.pool)
        let raw = try reader.system(source: .raw, from: 0, to: 3600, bucket: 15)
        #expect(raw.map(\.bucket) == [0, 15].map { $0 + 0.0 })
        #expect(raw[0].cpu == 20 && raw[0].memUsed == 200 && raw[0].swapUsed == 9 && raw[0].pressureLevel == 2 && raw[0].thermalState == 1)
        #expect(raw[1].cpu == 50)
        let day = try reader.system(source: .minute, from: 0, to: 86_400, bucket: 300)
        #expect(day.map(\.bucket) == [0, 900])
        #expect(day[0].cpu == 50 && day[0].swapUsed == 8 && day[0].pressureLevel == 4 && day[0].thermalState == 2)
    }

    /// CB1: with every app shown a CPU total is the Mac's (share of all cores times the cores) where recorded, else the
    /// processes' sum; with a filter it stays the processes' sum.
    @Test func calendarCPUTotalsAreTheMacs() throws {
        let r = try Rig(lastSeen: 600)
        try r.tier("process_minute", 0, cpu: 100)
        try r.tier("process_minute", 300, cpu: 50)
        try r.db.write { try $0.execute(sql: "INSERT INTO system_minute(bucket, samples, cpu_avg) VALUES (0, 12, 30)") }
        let reader = HistoryReader(pool: r.pool, device: testDevice)
        let tracks = try reader.tracks(source: .minute, from: 0, to: 600, metric: .cpu)
        func totals(_ everyApp: Bool) throws -> [Double?] {
            try reader.calendarBuckets(tracks, metric: .cpu, everyApp: everyApp, source: .minute, bounds: [0, 300, 600], bucket: 300).map(\.total)
        }
        let (mac, apps) = (try totals(true), try totals(false))
        #expect(mac == [300, 50])
        #expect(apps == [100, 50])
    }

    @Test func systemSeriesCarriesDisk() throws {
        let r = try Rig(lastSeen: 0)
        try r.db.write {
            try $0.execute(sql: """
                INSERT INTO system_samples(ts, disk_r, disk_lat_ms, disk_free, net_in, temp_cpu)
                VALUES (0, 10, 1, 100, 4, NULL), (5, 30, 3, NULL, 8, 60)
                """)
            try $0.execute(sql: "INSERT INTO system_minute(bucket, samples, disk_util_avg, disk_free_avg, gpu_avg) VALUES (0, 12, 40, NULL, 7)")
        }
        let reader = HistoryReader(pool: r.pool)
        let raw = try reader.system(source: .raw, from: 0, to: 3600, bucket: 15)
        #expect(raw[0].diskR == 20 && raw[0].diskLatMs == 2 && raw[0].diskFree == 100)
        #expect(raw[0].netIn == 6 && raw[0].tempCPU == 60 && raw[0].tempGPU == nil)
        let day = try reader.system(source: .minute, from: 0, to: 86_400, bucket: 300)
        #expect(day[0].diskUtil == 40 && day[0].diskFree == nil && day[0].gpu == 7)
    }

    @Test func eventsInRangeWithApp() throws {
        let r = try Rig(lastSeen: 0)
        try r.db.write {
            try $0.execute(sql: "UPDATE processes SET app_path = '/A.app', app_name = 'A' WHERE id = ?", arguments: [r.pid])
            try $0.execute(sql: """
                INSERT INTO events(ts, kind, severity, process_id, message) VALUES
                (10, 'pressure', 2, ?, 'hi'), (20, 'thermal', 1, NULL, 'warm'), (30, 'pressure', 0, NULL, 'out')
                """, arguments: [r.pid])
        }
        let e = try HistoryReader(pool: r.pool).events(from: 10, to: 30)
        #expect(e.map(\.ts) == [10, 20])
        #expect(e[0].app == AppKey(key: "/A.app", name: "A") && e[1].app == nil)
    }

    @Test func alertsAreRuleRows() throws {
        let r = try Rig(lastSeen: 0)
        let reader = HistoryReader(pool: r.pool)
        #expect(try reader.latestEventID() == 0)
        try r.db.write {
            try $0.execute(sql: "UPDATE processes SET app_path = '/Applications/Safari.app', app_name = 'Safari' WHERE id = ?",
                           arguments: [r.pid])
            try $0.execute(sql: """
                INSERT INTO events(id, ts, kind, severity, process_id, rule, message) VALUES
                (1, 10, 'pressure', 1, NULL, NULL, 'step'), (2, 20, 'pressure', 1, NULL, 'pressure', 'alert'),
                (3, 30, 'alert', 1, ?, 'sustained_cpu', 'busy')
                """, arguments: [r.pid])
        }
        let newest = try reader.alerts(limit: 10)
        #expect(newest.map(\.id) == [3, 2])
        #expect(newest[0].app?.key == "/Applications/Safari.app" && newest[0].rule == "sustained_cpu")
        #expect(try reader.alerts(after: 2).map(\.id) == [3])
        #expect(try reader.alerts(limit: 1).map(\.id) == [3])
        #expect(try reader.latestEventID() == 3)
    }
}

@Test func trackCarriesExecutablePath() throws {
    let rig = try Rig(lastSeen: 100)
    try rig.db.write { try $0.execute(sql: "UPDATE processes SET path = '/usr/bin/p' WHERE id = ?", arguments: [rig.pid]) }
    try rig.raw(10, cpu: 5)
    #expect(try rig.tracks(.hour, .cpu, end: 100).first?.path == "/usr/bin/p")
    try rig.db.write { try $0.execute(sql: "UPDATE processes SET path = NULL") }
    #expect(try rig.tracks(.hour, .cpu, end: 100).first?.path == nil)
}
