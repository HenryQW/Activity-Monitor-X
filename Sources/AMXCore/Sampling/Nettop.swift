import Foundation
import os

public enum NettopParser {
    /// Parses data rows (header excluded). Row: `time,<name>.<pid>,<in>,<out>,`; the name may contain commas.
    public static func parseBlock(_ lines: [Substring]) -> [Int32: (bytesIn: UInt64, bytesOut: UInt64)] {
        var out: [Int32: (bytesIn: UInt64, bytesOut: UInt64)] = [:]
        for line in lines {
            var f = line.split(separator: ",", omittingEmptySubsequences: false)
            if f.last?.isEmpty == true { f.removeLast() }
            guard f.count >= 4, let bytesOut = UInt64(f[f.count - 1]), let bytesIn = UInt64(f[f.count - 2])
            else { continue }
            let name = f[1..<(f.count - 2)].joined(separator: ",")
            guard let dot = name.lastIndex(of: "."), let pid = Int32(name[name.index(after: dot)...]) else { continue }
            out[pid] = (bytesIn, bytesOut)
        }
        return out
    }
}

/// What one tick records. `total` is all of the Mac, so it also holds the bytes of processes that no tick saw.
public struct NetRates: Sendable {
    public var processes: [Int32: (inPerSec: Double, outPerSec: Double)] = [:]
    public var total = (inPerSec: 0.0, outPerSec: 0.0)
    /// Bytes of processes that a tick saw and that ended since: they have no rate, because they have no tick.
    public var ended: [ProcessIdentity: (bytesIn: Double, bytesOut: Double)] = [:]
}

/// One long-running `nettop`; blocks of cumulative per-pid counters arrive every 5 s.
public final class NettopStream: @unchecked Sendable {
    private typealias Counters = [Int32: (bytesIn: UInt64, bytesOut: UInt64)]
    private static let header = "time,,bytes_in,bytes_out,"

    public struct Launched {
        let handle: FileHandle
        let terminate: () -> Void
        public init(handle: FileHandle, terminate: @escaping () -> Void) {
            self.handle = handle
            self.terminate = terminate
        }
    }

    static let stallLimit = Int(180 / AMX.tick)
    private static let log = Logger(subsystem: "com.henryqw.activitymonitorx.daemon", category: "nettop")
    private let launch: () -> Launched?
    private let clock: () -> TimeInterval
    private let retryDelay: TimeInterval
    private let lock = NSLock()
    private var generation = 0
    private var running = false
    private var active: Launched?
    private var run = Run()
    private var lastCall: TimeInterval?

    private struct Run {
        var current: (at: TimeInterval, rows: [Substring])?
        var previous: (at: TimeInterval, rows: [Substring])?
        /// Kept until the first call, which can come after the second block.
        var baseline: (at: TimeInterval, rows: [Substring])?
        var usedAt: TimeInterval?
        var atBaseline: [Int32: ProcessIdentity] = [:]
        /// The last process that a tick saw for a pid, up to 60 s ago: the first row can come after its end.
        var seen: [Int32: (id: ProcessIdentity, at: TimeInterval)] = [:]
        var entries: [Int32: Entry] = [:]
        /// Bytes of all processes not yet given as a rate, and the time that all waiting bytes cover.
        var pending = (bytesIn: 0.0, bytesOut: 0.0)
        var pendingTime: TimeInterval = 0
        var callsWithoutBlock = 0
    }

    /// The row of a pid. `owner` is the process that a tick saw for it; `pending` waits for the record of that process.
    private struct Entry {
        var counter: (bytesIn: UInt64, bytesOut: UInt64)
        var rowAt: TimeInterval
        var owner: ProcessIdentity?
        var pending = (bytesIn: 0.0, bytesOut: 0.0)
    }

    public init(retryDelay: TimeInterval = 2, launch: @escaping () -> Launched? = NettopStream.launchNettop,
                clock: @escaping () -> TimeInterval = { ProcessInfo.processInfo.systemUptime }) {
        self.launch = launch
        self.clock = clock
        self.retryDelay = retryDelay
    }

    /// Returns nil when nettop cannot start; the caller retries.
    public static func launchNettop() -> Launched? {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/usr/bin/nettop")
        p.arguments = ["-P", "-x", "-J", "bytes_in,bytes_out", "-L", "0", "-s", "5"]
        // Without it nettop fills a pipe buffer of 16 KB before it writes, so its blocks come late and in bursts.
        p.environment = ProcessInfo.processInfo.environment.merging(["NSUnbufferedIO": "YES"]) { $1 }
        let pipe = Pipe()
        p.standardOutput = pipe
        p.standardError = FileHandle.nullDevice
        let stdin = Pipe()  // nettop spins at 100%+ CPU when stdin is at EOF (/dev/null under launchd)
        p.standardInput = stdin
        do { try p.run() } catch {
            log.error("cannot launch nettop: \(error.localizedDescription, privacy: .public)")
            return nil
        }
        return Launched(handle: pipe.fileHandleForReading, terminate: {
            p.terminate()
            try? stdin.fileHandleForWriting.close()  // Foundation keeps an ended Process, and so its pipes
        })
    }

    public func start() {
        lock.lock()
        guard !running else { lock.unlock(); return }
        running = true
        generation += 1
        let gen = generation
        lock.unlock()
        DispatchQueue.global(qos: .utility).async { [self] in readLoop(gen) }
    }

    public func stop() {
        lock.lock()
        running = false
        generation += 1
        run = Run()
        let a = active
        lock.unlock()
        a?.terminate()  // EOF follows; the reader closes its own handle
    }

    private func isCurrent(_ gen: Int) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        return generation == gen
    }

    private func readLoop(_ gen: Int) {
        while isCurrent(gen) {
            if let l = launch() {
                lock.lock()
                let ok = generation == gen
                if ok {
                    active = l
                    run = Run()
                }
                lock.unlock()
                guard ok else {
                    l.terminate()
                    try? l.handle.close()
                    return
                }
                var buffer = Data()
                while isCurrent(gen), case let chunk = l.handle.availableData, !chunk.isEmpty {
                    buffer.append(chunk)
                    while isCurrent(gen), let nl = buffer.firstIndex(of: 0x0A) {
                        ingest(line: String(decoding: buffer[buffer.startIndex..<nl], as: UTF8.self), at: clock())
                        buffer.removeSubrange(buffer.startIndex...nl)
                    }
                }
                l.terminate()
                try? l.handle.close()
                lock.lock()
                if generation == gen {
                    active = nil
                    run = Run()
                }
                lock.unlock()
            }
            guard isCurrent(gen) else { return }
            Thread.sleep(forTimeInterval: retryDelay)
        }
    }

    func ingest(line: String, at time: TimeInterval) {
        lock.lock()
        defer { lock.unlock() }
        if line == Self.header {
            run.previous = run.current
            if run.usedAt == nil, run.baseline == nil { run.baseline = run.current }
            run.current = (time, [])
        } else if !line.isEmpty {
            run.current?.rows.append(Substring(line))
        }
    }

    /// Bytes per second since the previous call. The first block of a run is only a baseline. Bytes that cover more
    /// time than the call wait for the next calls, which give them at no more than twice real time. After `stallLimit`
    /// calls in a row without a new block, ends nettop, and the read loop starts a new one.
    public func rates(alive: [Int32: ProcessIdentity]) -> NetRates {
        lock.lock()
        defer { lock.unlock() }
        var out = NetRates()
        let now = clock()
        let dt = now - (lastCall ?? now)
        lastCall = now
        for (pid, id) in alive { run.seen[pid] = (id, now) }
        run.seen = run.seen.filter { now - $0.value.at <= 60 }
        // All rows of a block are in after 1 s.
        let newest = run.current.flatMap { now - $0.at >= 1 ? $0 : nil } ?? run.previous
        if let newest, newest.at > run.usedAt ?? -.infinity {
            run.callsWithoutBlock = 0
            if run.usedAt == nil, let first = run.baseline, first.at < newest.at {
                use(first, alive: alive, ended: &out.ended)
            }
            run.baseline = nil
            use(newest, alive: alive, ended: &out.ended)
        } else {
            run.callsWithoutBlock += 1
            if run.callsWithoutBlock == Self.stallLimit {
                Self.log.error("no new block in \(Self.stallLimit) calls, ending nettop")
                run.callsWithoutBlock = 0
                active?.terminate()
            }
        }
        for (pid, e) in run.entries where e.owner != nil && alive[pid] != e.owner { hand(pid, to: &out.ended) }

        guard dt > 0, run.pendingTime > 0 else { return out }
        // Calls and blocks both come each 5 s, so a call can see 0 or 2 blocks: one waiting block evens that out.
        let take = min(run.pendingTime, max(dt, min(2 * dt, run.pendingTime - dt)))
        let share = take / run.pendingTime
        run.pendingTime -= take
        func drain(_ waiting: inout (bytesIn: Double, bytesOut: Double)) -> (inPerSec: Double, outPerSec: Double) {
            defer { waiting = (waiting.bytesIn * (1 - share), waiting.bytesOut * (1 - share)) }
            return (waiting.bytesIn * share / dt, waiting.bytesOut * share / dt)
        }
        out.total = drain(&run.pending)
        for (pid, e) in run.entries where e.owner != nil && alive[pid] == e.owner {
            out.processes[pid] = drain(&run.entries[pid]!.pending)
        }
        return out
    }

    /// Moves the waiting bytes of a pid to the process that they belong to, which ended.
    private func hand(_ pid: Int32, to ended: inout [ProcessIdentity: (bytesIn: Double, bytesOut: Double)]) {
        guard let e = run.entries[pid], let owner = e.owner, e.pending != (0, 0) else { return }
        let sum = ended[owner] ?? (0, 0)
        ended[owner] = (sum.bytesIn + e.pending.bytesIn, sum.bytesOut + e.pending.bytesOut)
        run.entries[pid]!.pending = (0, 0)
    }

    /// Adds the bytes since the last used block to what waits.
    private func use(_ block: (at: TimeInterval, rows: [Substring]), alive: [Int32: ProcessIdentity],
                     ended: inout [ProcessIdentity: (bytesIn: Double, bytesOut: Double)]) {
        let rows = NettopParser.parseBlock(block.rows)
        if let usedAt = run.usedAt { run.pendingTime += block.at - usedAt } else { run.atBaseline = alive }
        for (pid, counter) in rows {
            let id = run.seen[pid]?.id
            var from = counter
            if let e = run.entries[pid] {
                // A new owner starts at its first row: nettop can still show the row of the old one.
                if let id, let owner = e.owner, id != owner { hand(pid, to: &ended) } else { from = e.counter }
            } else if run.usedAt != nil, run.atBaseline[pid].map({ id != nil && id != $0 }) ?? true {
                from = (0, 0)  // it started after the baseline
            }
            let new = (bytesIn: Double(counter.bytesIn - min(from.bytesIn, counter.bytesIn)),
                       bytesOut: Double(counter.bytesOut - min(from.bytesOut, counter.bytesOut)))
            run.pending = (run.pending.bytesIn + new.bytesIn, run.pending.bytesOut + new.bytesOut)
            var e = run.entries[pid] ?? Entry(counter: counter, rowAt: block.at)
            // Without an owner only the bytes of this block wait, and a lower counter is a new process: a process must
            // not get the bytes of an earlier one with its pid.
            let reset = counter.bytesIn < e.counter.bytesIn || counter.bytesOut < e.counter.bytesOut
            let kept = e.owner == nil && (id == nil || reset) ? (bytesIn: 0, bytesOut: 0) : e.pending
            e.pending = (kept.bytesIn + new.bytesIn, kept.bytesOut + new.bytesOut)
            (e.counter, e.rowAt, e.owner) = (counter, block.at, id ?? e.owner)
            run.entries[pid] = e
        }
        // A row that returns without its entry would count from 0 again, so an entry stays 60 s after the last row.
        run.entries = run.entries.filter { alive[$0.key] != nil || block.at - $0.value.rowAt <= 60 }
        run.usedAt = block.at
    }
}
