@testable import AMXCore
import Foundation
import os
import Testing

@Suite struct NettopTests {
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

    @Test func ratesFromTwoBlocks() throws {
        let p = PipedRuns(1)
        p.block(0, 1000, 100)
        #expect(p.rate(2) == nil)
        p.block(5, 6000, 600)
        let r = try #require(p.rate(7))
        #expect(r == (1000, 100))
    }

    @Test func counterResetIsZero() throws {
        let p = PipedRuns(1)
        p.block(0, 6000, 100)
        #expect(p.rate(2) == nil)
        p.block(5, 100, 50)
        let r = try #require(p.rate(7))
        #expect(r == (0, 0))
    }

    @Test func fewerThanTwoBlocksIsEmpty() {
        let p = PipedRuns(1)
        p.block(0, 1, 1)
        #expect(p.rate(2) == nil)
        #expect(p.rate(7) == nil)
    }

    /// The gap of 20 s leaves bytes for later ticks; the end of the run drops them.
    @Test func runEndClearsRates() throws {
        func waiting() throws -> PipedRuns {
            let p = PipedRuns(1)
            p.block(0, 1000)
            for t in [2.0, 7, 12, 17] { #expect(p.rate(t) == nil) }
            p.block(20, 21_000)
            try #require(p.rate(22) != nil)
            return p
        }
        #expect(try waiting().rate(27) != nil)

        let stopped = try waiting()
        stopped.stream.stop()
        #expect(stopped.rate(27) == nil)

        let ended = try waiting()
        ended.close(0)
        ended.wait { ended.launches == 2 }
        #expect(ended.rate(27) == nil)
    }

    @Test func reusedPidGetsNoRate() {
        let new = ProcessIdentity(pid: 77, startTime: 9)
        let f = Feed()
        f.block(0, [77: 1000])
        f.tick(2, Self.a)
        f.block(5, [77: 6000])
        f.tick(7, Self.a)
        f.block(10, [77: 7000])
        f.tick(12, new)
        #expect(f.received(Self.a) == 5000)
        #expect(f.received(new) == 0)
    }

    @Test func failedLaunchRetriesAndThenDelivers() {
        let p = PipedRuns(1, failed: 1)
        p.block(0, 1000)
        #expect(p.rate(2) == nil)
        p.block(5, 6000)
        #expect(p.rate(7)?.inPerSec == 1000)
        #expect(p.launches == 2)
    }

    @Test func stalledRunEndsAndTheNextStartsFromABaseline() throws {
        let p = PipedRuns(2)
        p.block(0, 1000, 100)
        #expect(p.rate(2) == nil)
        p.block(5, 6000, 600)
        try #require(p.rate(7)?.inPerSec == 1000)
        for i in 1..<NettopStream.stallLimit { #expect(p.rate(7 + Double(i) * 5) == nil) }
        #expect(!p.ended)
        #expect(p.rate(187) == nil)
        try #require(p.ended)
        p.wait { p.launches == 2 }

        p.block(190, run: 1, 1_000_000, 500_000)
        #expect(p.rate(192) == nil)
        p.block(195, run: 1, 1_010_000, 501_000)
        let r = try #require(p.rate(197))
        #expect(r == (2000, 200))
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
