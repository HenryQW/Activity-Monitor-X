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

    /// Minutes, not seconds: a loaded Mac can delay the blocks.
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

    /// What one nettop sent. A new run starts empty: its blocks must not pair with those of the run before.
    private struct Run {
        /// The block that arrives now, and the one before it. `at` is the receive time.
        var current: (at: TimeInterval, rows: [Substring])?
        var previous: (at: TimeInterval, rows: [Substring])?
        var usedAt: TimeInterval?
        /// The processes alive when the last block was used.
        var alive: [Int32: ProcessIdentity] = [:]
        var counters: Counters = [:]
        var atBaseline: Set<ProcessIdentity> = []
        /// Bytes not yet given as a rate, and the time that they cover.
        var pending: [ProcessIdentity: (bytesIn: Double, bytesOut: Double)] = [:]
        var pendingTime: TimeInterval = 0
        var callsWithoutBlock = 0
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
            run.current = (time, [])
        } else if !line.isEmpty {
            run.current?.rows.append(Substring(line))
        }
    }

    /// Bytes per second since the previous call. The first block of a run is only a baseline. Bytes that cover more
    /// time than the call wait for the next calls, which give them at no more than twice real time. After `stallLimit`
    /// calls in a row without a new block, ends nettop, and the read loop starts a new one.
    public func rates(alive: [Int32: ProcessIdentity]) -> [Int32: (inPerSec: Double, outPerSec: Double)] {
        lock.lock()
        defer { lock.unlock() }
        let now = clock()
        let dt = now - (lastCall ?? now)
        lastCall = now
        // All rows of a block are in after 1 s.
        let newest = run.current.flatMap { now - $0.at >= 1 ? $0 : nil } ?? run.previous
        if let newest, newest.at > run.usedAt ?? -.infinity {
            run.callsWithoutBlock = 0
            use(newest, alive: alive)
        } else {
            run.callsWithoutBlock += 1
            if run.callsWithoutBlock == Self.stallLimit {
                Self.log.error("no new block in \(Self.stallLimit) calls, ending nettop")
                run.callsWithoutBlock = 0
                active?.terminate()
            }
        }
        run.pending = run.pending.filter { alive[$0.key.pid] == $0.key }

        guard dt > 0, run.pendingTime > 0 else { return [:] }
        // Calls and blocks both come each 5 s, so a call can see 0 or 2 blocks: one waiting block evens that out.
        let take = min(run.pendingTime, max(dt, min(2 * dt, run.pendingTime - dt)))
        let share = take / run.pendingTime
        run.pendingTime -= take
        var out: [Int32: (inPerSec: Double, outPerSec: Double)] = [:]
        for (id, bytes) in run.pending {
            out[id.pid] = (bytes.bytesIn * share / dt, bytes.bytesOut * share / dt)
            run.pending[id] = (bytes.bytesIn * (1 - share), bytes.bytesOut * (1 - share))
        }
        return out
    }

    /// Adds the bytes since the last used block to `pending`.
    private func use(_ block: (at: TimeInterval, rows: [Substring]), alive: [Int32: ProcessIdentity]) {
        let rows = NettopParser.parseBlock(block.rows)
        if let usedAt = run.usedAt {
            run.pendingTime += block.at - usedAt
            for (pid, now) in rows {
                // A process that started after `alive` was read counts from its next block.
                guard alive[pid] != nil || run.counters[pid] != nil else { continue }
                let was = run.counters.updateValue(now, forKey: pid)
                guard let id = alive[pid], run.alive[pid] ?? id == id, was != nil || !run.atBaseline.contains(id)
                else { continue }
                let from = was ?? (0, 0), sum = run.pending[id] ?? (0, 0)
                run.pending[id] = (sum.bytesIn + Double(now.bytesIn - min(from.bytesIn, now.bytesIn)),
                                   sum.bytesOut + Double(now.bytesOut - min(from.bytesOut, now.bytesOut)))
            }
            // A block can be cut short, so a live process keeps its counter when its row is missing.
            run.counters = run.counters.filter { alive[$0.key] != nil || rows[$0.key] != nil }
        } else {
            run.counters = rows
            run.atBaseline = Set(alive.values)
        }
        run.usedAt = block.at
        run.alive = alive
    }
}
