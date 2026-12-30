@testable import AMXCore
import Foundation
import os
import Testing

@Suite struct NettopTests {
    private static let header = "time,,bytes_in,bytes_out,"

    private func id(_ pid: Int32 = 77, start: Double) -> ProcessIdentity {
        ProcessIdentity(pid: pid, startTime: start)
    }

    /// A pid 77 row of block `i`; nettop stamps block `i` at 12:00:00 + 5i s.
    private static func row(_ i: Int, _ bytesIn: UInt64, _ bytesOut: UInt64) -> String {
        String(format: "12:%02d:%02d.000000,x.77,\(bytesIn),\(bytesOut),", i * 5 / 60, i * 5 % 60)
    }

    /// Feeds blocks 5 s apart; the last header completes the final block, received `age` s before now.
    private func stream(_ counters: [(UInt64, UInt64)], age: Double = 0) -> NettopStream {
        let now = Double(counters.count - 1) * 5 + age
        let s = NettopStream(launch: { nil }, clock: { now })
        for (i, c) in counters.enumerated() {
            let t = Double(i) * 5
            s.ingest(line: Self.header, at: t)
            s.ingest(line: Self.row(i, c.0, c.1), at: t)
        }
        s.ingest(line: Self.header, at: Double(counters.count) * 5)
        return s
    }

    @Test func parsesFixtureBlock() throws {
        let path = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
            .appendingPathComponent("Fixtures/nettop-two-blocks.txt").path
        let lines = try String(contentsOfFile: path, encoding: .utf8).split(separator: "\n")
        let block = NettopParser.parseBlock(Array(lines[1..<4]))
        #expect(block.count == 3)
        #expect(block[101]?.bytesIn == 0 && block[101]?.bytesOut == 0)
        #expect(block[202]?.bytesIn == 2_620_529 && block[202]?.bytesOut == 7_151_871)
        #expect(block[303]?.bytesIn == 15 && block[303]?.bytesOut == 40)
    }

    @Test func nameWithDotsAndCommas() {
        let a = NettopParser.parseBlock(["12:00:00.000001,Foo Helper (Renderer).812,10,20,"])
        #expect(a[812]?.bytesIn == 10 && a[812]?.bytesOut == 20)
        let b = NettopParser.parseBlock(["12:00:00.000001,a,b.77,5,6,", "garbage"])
        #expect(b.count == 1 && b[77]?.bytesIn == 5 && b[77]?.bytesOut == 6)
    }

    @Test func ratesFromTwoBlocks() {
        let r = stream([(1000, 100), (6000, 600)]).rates(alive: [77: id(start: 1)])
        #expect(r[77]?.inPerSec == 1000)
        #expect(r[77]?.outPerSec == 100)
    }

    /// nettop block-buffers its pipe: several blocks arrive in one read, microseconds apart. The rate uses
    /// nettop's own sample times (5 s apart here), not receive times, and wraps at midnight.
    @Test func burstOfBlocksUsesNettopTime() {
        func rate(_ rows: [String]) -> Double? {
            let s = NettopStream(launch: { nil }, clock: { 1 })
            for (i, r) in rows.enumerated() {
                s.ingest(line: Self.header, at: Double(i) / 1000)
                s.ingest(line: r, at: Double(i) / 1000)
            }
            s.ingest(line: Self.header, at: Double(rows.count) / 1000)
            return s.rates(alive: [77: id(start: 1)])[77]?.inPerSec
        }
        #expect(rate([Self.row(0, 1000, 0), Self.row(1, 6000, 0)]) == 1000)
        #expect(rate(["23:59:58.500000,x.77,1000,0,", "00:00:03.500000,x.77,6000,0,"]) == 1000)
    }

    @Test func counterResetIsZero() {
        let r = stream([(6000, 100), (100, 50)]).rates(alive: [77: id(start: 1)])
        #expect(r[77]?.inPerSec == 0)
        #expect(r[77]?.outPerSec == 0)
    }

    @Test func fewerThanTwoBlocksIsEmpty() {
        #expect(stream([(1, 1)]).rates(alive: [77: id(start: 1)]).isEmpty)
    }

    @Test func staleBlocksGiveNoRate() {
        #expect(stream([(1000, 100), (6000, 600)], age: 12).rates(alive: [77: id(start: 1)])[77] != nil)
        #expect(stream([(1000, 100), (6000, 600)], age: 13).rates(alive: [77: id(start: 1)]).isEmpty)
    }

    @Test func runEndClearsRates() throws {
        let stopped = stream([(1000, 100), (6000, 600)])
        stopped.stop()
        #expect(stopped.rates(alive: [77: id(start: 1)]).isEmpty)

        let pipe = Pipe()
        let attempts = OSAllocatedUnfairLock(initialState: 0)
        let s = NettopStream(retryDelay: 0.01) {
            attempts.withLock { $0 += 1; return $0 } == 1 ? NettopStream.Launched(handle: pipe.fileHandleForReading,
                                                                                  terminate: {}) : nil
        }
        s.start()
        defer { s.stop() }
        for t in 0...2 {
            pipe.fileHandleForWriting.write(Data("\(Self.header)\n\(Self.row(t, UInt64(t * 100), 0))\n".utf8))
            Thread.sleep(forTimeInterval: 0.05)
        }
        pipe.fileHandleForWriting.write(Data("\(Self.header)\n".utf8))
        let rates = { s.rates(alive: [77: id(start: 1)]) }
        var deadline = Date().addingTimeInterval(60)
        while rates().isEmpty && Date() < deadline { Thread.sleep(forTimeInterval: 0.02) }
        try #require(!rates().isEmpty)
        try pipe.fileHandleForWriting.close()  // EOF: the run ends
        deadline = Date().addingTimeInterval(60)
        while !rates().isEmpty && Date() < deadline { Thread.sleep(forTimeInterval: 0.02) }
        #expect(rates().isEmpty)
    }

    @Test func reusedPidGetsNoRate() {
        let s = NettopStream(launch: { nil }, clock: { 15 })
        func feed(_ i: Int, _ n: UInt64) {
            let t = Double(i) * 5
            s.ingest(line: Self.header, at: t)
            s.ingest(line: Self.row(i, n, n), at: t)
        }
        feed(0, 1000)
        feed(1, 6000)
        feed(2, 7000)
        #expect(s.rates(alive: [77: id(start: 100)])[77] != nil)
        feed(3, 8000)
        #expect(s.rates(alive: [77: id(start: 200)])[77] == nil)
    }

    @Test func failedLaunchRetriesAndThenDelivers() throws {
        let pipe = Pipe()
        let attempts = OSAllocatedUnfairLock(initialState: 0)
        let s = NettopStream(retryDelay: 0.01) {
            let n = attempts.withLock { $0 += 1; return $0 }
            return n == 1 ? nil : NettopStream.Launched(handle: pipe.fileHandleForReading,
                                         terminate: { try? pipe.fileHandleForWriting.close() })
        }
        s.start()
        defer { s.stop() }
        for t in 0...2 {  // spaced writes give blocks distinct receive times
            pipe.fileHandleForWriting.write(Data("\(Self.header)\n\(Self.row(t, UInt64(t * 100), 0))\n".utf8))
            Thread.sleep(forTimeInterval: 0.05)
        }
        pipe.fileHandleForWriting.write(Data("\(Self.header)\n".utf8))
        let r = firstRate(s)
        #expect(attempts.withLock { $0 } == 2)
        #expect(r != nil)
    }

    private func firstRate(_ s: NettopStream) -> (inPerSec: Double, outPerSec: Double)? {
        var pause = 0.02
        for _ in 1..<min(14, NettopStream.stallLimit) {
            if let r = s.rates(alive: [77: id(start: 1)])[77] { return r }
            Thread.sleep(forTimeInterval: pause)
            pause *= 2
        }
        return nil
    }

    @Test func stalledRunEndsAndTheNextStartsFromABaseline() throws {
        let pipes = [Pipe(), Pipe()]
        let launches = OSAllocatedUnfairLock(initialState: 0)
        let ended = OSAllocatedUnfairLock(initialState: false)
        let clock = OSAllocatedUnfairLock(initialState: (now: 0.0, reads: 0))
        let s = NettopStream(retryDelay: 0.01, launch: {
            let n = launches.withLock { $0 += 1; return $0 }
            guard n <= pipes.count else { return nil }
            return NettopStream.Launched(handle: pipes[n - 1].fileHandleForReading, terminate: {
                ended.withLock { $0 = true }
                try? pipes[n - 1].fileHandleForWriting.close()
            })
        }, clock: { clock.withLock { $0.reads += 1; return $0.now } })
        func write(_ run: Int, _ lines: String...) {
            pipes[run].fileHandleForWriting.write(Data(lines.map { $0 + "\n" }.joined().utf8))
        }
        func wait(_ done: () -> Bool) {
            let deadline = Date().addingTimeInterval(60)
            while !done() && Date() < deadline { Thread.sleep(forTimeInterval: 0.02) }
        }
        s.start()
        defer { s.stop() }

        write(0, Self.header, Self.row(0, 1000, 100), Self.header, Self.row(1, 6000, 600), Self.header)
        try #require(firstRate(s)?.inPerSec == 1000)
        clock.withLock { $0.now += 13 }
        for _ in 1..<NettopStream.stallLimit { #expect(s.rates(alive: [77: id(start: 1)]).isEmpty) }
        #expect(!ended.withLock { $0 })
        #expect(s.rates(alive: [77: id(start: 1)]).isEmpty)
        try #require(ended.withLock { $0 })
        wait { launches.withLock { $0 } == 2 }
        try #require(launches.withLock { $0 } == 2)

        let firstBlockTaken = clock.withLock { $0.reads } + 4
        write(1, Self.header, Self.row(2, 1_000_000, 500_000), Self.header, Self.row(3, 1_010_000, 501_000))
        wait { clock.withLock { $0.reads } >= firstBlockTaken }
        try #require(clock.withLock { $0.reads } >= firstBlockTaken)
        #expect(s.rates(alive: [77: id(start: 1)]).isEmpty)
        write(1, Self.header)
        let r = firstRate(s)
        #expect(r?.inPerSec == 2000)
        #expect(r?.outPerSec == 200)
    }

    @Test func endedNettopsLeaveNoOpenPipe() {
        func openPipes() -> Int {
            (0..<getdtablesize()).count { fd in
                var st = stat()
                return fstat(fd, &st) == 0 && st.st_mode & S_IFMT == S_IFIFO
            }
        }
        func wait(_ done: () -> Bool) {
            let deadline = Date().addingTimeInterval(60)
            while !done() && Date() < deadline { Thread.sleep(forTimeInterval: 0.02) }
        }
        let before = openPipes()
        let launches = OSAllocatedUnfairLock(initialState: 0)
        let s = NettopStream(retryDelay: 0.01) {
            guard launches.withLock({ $0 += 1; return $0 }) <= 5, let l = NettopStream.launchNettop() else { return nil }
            l.terminate()
            return l
        }
        s.start()
        defer { s.stop() }
        wait { launches.withLock { $0 } > 5 }
        // Pipes of earlier tests can still close here, so the count can go below `before`.
        wait { openPipes() <= before }
        #expect(openPipes() <= before)
    }
}

extension NettopTests {
    /// Blocks with nettop's local sample times, received microseconds apart; pid 77 receives 5000 bytes in each 5 s.
    /// The rate after each block from the second on.
    private func ratesAcross(_ times: [String]) -> [Double?] {
        let s = NettopStream(launch: { nil }, clock: { 1 })
        var out: [Double?] = []
        for (i, time) in times.enumerated() {
            s.ingest(line: Self.header, at: Double(i) / 1000)
            s.ingest(line: "\(time),x.77,\(1000 + 5000 * i),0,", at: Double(i) / 1000)
            s.ingest(line: Self.header, at: (Double(i) + 0.5) / 1000)
            if i > 0 { out.append(s.rates(alive: [77: id(start: 1)])[77]?.inPerSec) }
        }
        return out
    }

    /// Spring DST change: 01:59:58 is followed 5 s later by 03:00:03. No rate for that tick, then 1000 again.
    @Test func nettopRateAcrossDSTSpringForward() {
        #expect(ratesAcross(["01:59:58.000000", "03:00:03.000000", "03:00:08.000000"]) == [nil, 1000])
    }

    /// Autumn DST change: 01:59:58 is followed 5 s later by 01:00:03.
    @Test func nettopRateAcrossDSTFallBack() {
        #expect(ratesAcross(["01:59:58.000000", "01:00:03.000000", "01:00:08.000000"]) == [nil, 1000])
    }

    /// A clock step back of 4.5 s between two blocks 5 s apart leaves a gap of 0.5 s.
    @Test func nettopRateAcrossSmallBackStep() {
        #expect(ratesAcross(["12:00:00.000000", "12:00:00.500000", "12:00:05.500000"]) == [nil, 1000])
    }
}

/// Blocks and ticks of one run on a clock that the test moves. `total` is what the daemon stores: rate x tick time.
private final class Feed {
    private var now = 0.0
    private(set) var total: [ProcessIdentity: Double] = [:]
    private(set) var peak = 0.0
    private lazy var stream = NettopStream(launch: { nil }, clock: { [unowned self] in now })

    /// `sent` is nettop's own time of a block that arrives late.
    func block(_ at: Double, sent: Int? = nil, _ bytesIn: [Int32: UInt64]) {
        let sent = sent ?? Int(at)
        stream.ingest(line: "time,,bytes_in,bytes_out,", at: at)
        for (pid, n) in bytesIn {
            stream.ingest(line: String(format: "12:%02d:%02d.000000,x.\(pid),\(n),0,", sent / 60, sent % 60), at: at)
        }
    }

    /// False when the tick gets no rates.
    @discardableResult func tick(_ at: Double, _ alive: ProcessIdentity...) -> Bool {
        let dt = at - now
        now = at
        let rates = stream.rates(alive: Dictionary(uniqueKeysWithValues: alive.map { ($0.pid, $0) }))
        for id in alive {
            guard let r = rates[id.pid]?.inPerSec else { continue }
            total[id, default: 0] += r * dt
            peak = max(peak, r)
        }
        return !rates.isEmpty
    }

    func received(_ id: ProcessIdentity) -> Double { (total[id] ?? 0).rounded() }
}

/// Runs of nettop over pipes, with a clock that the test moves.
private final class PipedRuns {
    private let pipes: [Pipe]
    private let state = OSAllocatedUnfairLock(initialState: (now: 0.0, reads: 0, launches: 0, ended: false))
    let stream: NettopStream

    /// The first `failed` launches and those after the last run give nil.
    init(_ runs: Int, failed: Int = 0) {
        let pipes = (0..<runs).map { _ in Pipe() }
        self.pipes = pipes
        stream = NettopStream(retryDelay: 0.01, launch: { [state] in
            let n = state.withLock { $0.launches += 1; return $0.launches } - failed - 1
            guard pipes.indices.contains(n) else { return nil }
            return NettopStream.Launched(handle: pipes[n].fileHandleForReading, terminate: {
                state.withLock { $0.ended = true }
                try? pipes[n].fileHandleForWriting.close()
            })
        }, clock: { [state] in state.withLock { $0.reads += 1; return $0.now } })
        stream.start()
    }

    deinit { stream.stop() }

    var launches: Int { state.withLock { $0.launches } }
    var ended: Bool { state.withLock { $0.ended } }

    func wait(_ done: () -> Bool) {
        let deadline = Date().addingTimeInterval(60)
        while !done() && Date() < deadline { Thread.sleep(forTimeInterval: 0.02) }
    }

    /// Returns when the stream has the whole block: it reads the clock for the empty line only after the row.
    func block(_ at: Double, run: Int = 0, _ bytesIn: UInt64, _ bytesOut: UInt64 = 0) {
        let before = state.withLock { $0.now = at; return $0.reads }
        let row = String(format: "12:%02d:%02d.000000,x.77,\(bytesIn),\(bytesOut),", Int(at) / 60, Int(at) % 60)
        pipes[run].fileHandleForWriting.write(Data("time,,bytes_in,bytes_out,\n\(row)\n\n".utf8))
        wait { state.withLock { $0.reads } >= before + 3 }
    }

    func rate(_ at: Double) -> (inPerSec: Double, outPerSec: Double)? {
        state.withLock { $0.now = at }
        return stream.rates(alive: [77: ProcessIdentity(pid: 77, startTime: 1)])[77]
    }

    /// The end of the output of a run that nobody terminated.
    func close(_ run: Int) { try? pipes[run].fileHandleForWriting.close() }
}

extension NettopTests {
    private static let a = ProcessIdentity(pid: 77, startTime: 1)
    private static let b = ProcessIdentity(pid: 88, startTime: 2)

    /// Under load, several blocks arrive in one read, after ticks that saw none.
    @Test func burstBetweenTwoTicksLosesNothing() {
        let f = Feed()
        f.block(0, [77: 1000])
        f.tick(2, Self.a)
        f.block(5, [77: 6000])
        for t in [7.0, 12, 17] { f.tick(t, Self.a) }
        for i in 2...4 { f.block(20 + Double(i) / 1000, sent: i * 5, [77: UInt64(1000 + 5000 * i)]) }
        f.tick(22, Self.a)
        for t in [25.0, 30] {
            f.block(t, [77: 21_000])
            f.tick(t + 2, Self.a)
        }
        for t in [37.0, 42] { f.tick(t, Self.a) }
        #expect(f.received(Self.a) == 20_000)
        #expect(f.peak <= 2000)
    }

    /// Block 3 arrives after its tick, so one tick sees no block and the next sees two.
    @Test func jitterBetweenBlocksAndTicksLosesNothing() {
        let f = Feed()
        f.block(0, [77: 0])
        f.tick(2, Self.a)
        var empty = 0
        for (i, n) in [(1, 5000), (2, 25_000), (4, 29_000), (5, 37_000), (6, 39_000)] as [(Int, UInt64)] {
            if i == 4 {
                if !f.tick(17, Self.a) { empty += 1 }
                f.block(17.5, sent: 15, [77: 26_000])
            }
            f.block(Double(i) * 5, [77: n])
            if !f.tick(Double(i) * 5 + 2, Self.a) { empty += 1 }
        }
        for t in [37.0, 42] { f.tick(t, Self.a) }
        #expect(f.received(Self.a) == 39_000)
        #expect(empty <= 1)
    }

    @Test func blocksTwoMinutesApartLoseNothing() {
        let f = Feed()
        for t in stride(from: 2.0, to: 480, by: 5) {
            if t.truncatingRemainder(dividingBy: 120) == 2, t < 400 {
                f.block(t - 2, [77: UInt64(1000 + min(t - 2, 240) * 10_000)])
            }
            f.tick(t, Self.a)
        }
        #expect(f.received(Self.a) == 2_400_000)
        #expect(f.peak <= 20_001)
    }

    /// b starts after the baseline, so all its bytes are new. c ran before it, so its first row holds old bytes.
    @Test func newProcessCountsFromZero() {
        let c = ProcessIdentity(pid: 99, startTime: 1)
        let f = Feed()
        f.block(0, [77: 1])
        f.tick(2, Self.a, c)
        f.block(5, [77: 1])
        f.tick(7, Self.a, c)
        f.block(10, [77: 1, 88: 20_000_000, 99: 5_000_000])
        f.tick(12, Self.a, Self.b, c)
        for t in [15.0, 20] {
            f.block(t, [77: 1, 88: 20_000_000, 99: 5_001_000])
            f.tick(t + 2, Self.a, Self.b, c)
        }
        #expect(f.received(Self.b) == 20_000_000)
        #expect(f.received(c) == 1000)
    }

    /// A slow process pass can end before a process starts, and its row can still come before the tick.
    @Test func rowBeforeItsProcessIsSampledIsNoBaseline() {
        let f = Feed()
        f.block(0, [77: 1])
        f.tick(2, Self.a)
        f.block(5, [77: 1, 88: 20_000_000])
        f.tick(7, Self.a)
        for t in [10.0, 15] {
            f.block(t, [77: 1, 88: 20_000_000])
            f.tick(t + 2, Self.a, Self.b)
        }
        #expect(f.received(Self.b) == 20_000_000)
    }

    @Test func missingRowThatReturnsCountsOnce() {
        let f = Feed()
        for (t, rows) in [(0, [77: 1000]), (5, [77: 6000]), (10, [88: 1]), (15, [77: 16_000]), (20, [77: 16_000])]
            as [(Double, [Int32: UInt64])] {
            f.block(t, rows)
            f.tick(t + 2, Self.a)
        }
        #expect(f.received(Self.a) == 15_000)
    }

    /// The pid changes hands on a tick without a new block; the next row must not count from the old process.
    @Test func reusedPidStartsAtItsFirstRow() {
        let new = ProcessIdentity(pid: 77, startTime: 9)
        let f = Feed()
        f.block(0, [77: 1_000_000])
        f.tick(2, Self.a)
        f.block(5, [77: 1_005_000])
        f.tick(7, Self.a)
        f.tick(12, new)
        f.block(12.5, [77: 3_000_000])
        f.tick(17, new)
        for t in [20.0, 25] {
            f.block(t, [77: 3_001_000])
            f.tick(t + 2, new)
        }
        for t in [32.0, 37] { f.tick(t, new) }
        #expect(f.received(new) == 1000)
    }

    /// The clock goes back 1 h and nettop stalls: the last rate must not repeat, and the run must end.
    @Test func stallAfterBackStepOfTheClockEndsTheRun() throws {
        let p = PipedRuns(1)
        for i in 0...2 {
            p.block(Double(i) * 5, UInt64(1000 + 5000 * i))
            if i < 2 { _ = p.rate(Double(i) * 5 + 2) }
        }
        try #require(p.rate(12)?.inPerSec == 1000)
        let rates = (1...NettopStream.stallLimit).compactMap { p.rate(Double($0) * 5 - 3588) }
        #expect(rates.isEmpty)
        #expect(p.ended)
    }

    /// An unflushed pipe gives its first bytes only when nettop has filled a 16 KB buffer.
    @Test func realNettopSendsEachBlockAtOnce() throws {
        let l = try #require(NettopStream.launchNettop())
        defer { l.terminate() }
        let first = l.handle.availableData.count
        #expect(first > 0 && first < 16_384)
    }
}
