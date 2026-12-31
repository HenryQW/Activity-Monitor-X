import Foundation
import GRDB
import Testing
@testable import AMXCore

private func id(_ pid: Int32) -> ProcessIdentity { ProcessIdentity(pid: pid, startTime: 1) }

/// Row n of `rig` is the process `id(n)`, from 1.
@Suite struct TeamIDBackfillTests {
    private func rig(_ rows: [(path: String?, team: String?)]) throws -> (DatabaseQueue, SampleWriter) {
        let path = NSTemporaryDirectory() + "amx-\(UUID().uuidString).sqlite"
        let db = try Store.openWriter(path: path)
        let writer = SampleWriter(db: db, path: path)
        try db.write { db in
            for (i, row) in rows.enumerated() {
                try ProcessRecord(pid: Int32(i + 1), startTime: 1, name: "p", path: row.path, teamId: row.team,
                                  translated: false, firstSeen: 1, lastSeen: 2).insert(db)
            }
        }
        return (db, writer)
    }

    private func teams(_ db: DatabaseQueue) throws -> [String?] {
        try db.read { try String?.fetchAll($0, sql: "SELECT team_id FROM processes ORDER BY pid") }
    }

    @Test func queueDedupesAndTakesInOrder() {
        var q = TeamIDBackfill()
        q.enqueue("/a", id(1))
        q.enqueue("/b", id(2))
        q.enqueue("/a", id(3))
        let first = q.take(1)
        #expect(first.map(\.path) == ["/a"])
        #expect(first.map(\.identities) == [[id(1), id(3)]])
        // A taken path can wait again, behind the others.
        q.enqueue("/a", id(4))
        let rest = q.take(5)
        #expect(rest.map(\.path) == ["/b", "/a"])
        #expect(rest.map(\.identities) == [[id(2)], [id(4)]])
        #expect(q.take(5).isEmpty)
    }

    @Test func backfillFillsOnlyNullRows() throws {
        let (db, writer) = try rig([("/a", nil), ("/a", "OLD"), ("/b", nil), ("/a", nil)])
        writer.backfillTeamIDs([id(1): "TEAM1", id(2): "TEAM1", id(4): "TEAM1"])
        try writer.flush()
        #expect(try teams(db) == ["TEAM1", "OLD", nil, "TEAM1"])
    }

    @Test func existingRowGetsTheTeamIDOfItsProcess() throws {
        let (db, writer) = try rig([("/a", nil)])
        let raw = RawProcess(identity: id(1), name: "p", path: "/a", uid: 501, cpuNanos: 0, footprint: 0, diskRead: 0,
                             diskWritten: 0, wakeups: 0, translated: false)
        let sample = ProcessSample(identity: id(1), cpu: 1, mem: 1, diskR: 0, diskW: 0, energy: 0, gpu: 0, netIn: 0, netOut: 0)
        try writer.write(now: 1000, processes: [sample],
                         newProcesses: [(raw, AppInfo(appPath: nil, appName: "p", bundleID: nil), "TEAM1")], system: SystemSample())
        #expect(try teams(db) == ["TEAM1"])
    }

    @Test func flushDoesNotScanProcesses() throws {
        let (db, writer) = try rig([("/a", nil)])
        final class Log: @unchecked Sendable { var sql: [String] = [] }
        let log = Log()
        writer.backfillTeamIDs([id(1): "TEAM1"])
        db.writeWithoutTransaction { $0.trace { if case .statement(let s) = $0 { log.sql.append(s.expandedSQL) } } }
        try writer.flush()
        db.writeWithoutTransaction { $0.trace(nil) }
        // GRDB takes an explained COMMIT for a real one.
        let sql = log.sql.filter { !$0.hasPrefix("BEGIN") && !$0.hasPrefix("COMMIT") }
        #expect(sql.contains { $0.contains("team_id") })
        let plans = try db.read { db in
            try sql.flatMap { try Row.fetchAll(db, sql: "EXPLAIN QUERY PLAN \($0)").map { $0["detail"] as String } }
        }
        #expect(plans.filter { $0.hasPrefix("SCAN processes") } == [])
    }
}
