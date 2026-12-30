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

/// Blocks and ticks on a clock that the test moves; `total` is what the daemon stores, rate x tick time.
private final class Feed {
    private var now = 0.0
    private(set) var total: [ProcessIdentity: Double] = [:]
    private(set) var mac = 0.0
    private(set) var peak = 0.0
    private lazy var stream = NettopStream(launch: { nil }, clock: { [unowned self] in now })

    func block(_ at: Double, _ bytesIn: [Int32: UInt64]) {
        stream.ingest(line: "time,,bytes_in,bytes_out,", at: at)
        for (pid, n) in bytesIn {
            stream.ingest(line: "12:00:00.000000,x.\(pid),\(n),0,", at: at)
        }
    }

    @discardableResult func tick(_ at: Double, _ alive: ProcessIdentity...) -> Bool {
        let dt = at - now
        now = at
        let rates = stream.rates(alive: Dictionary(uniqueKeysWithValues: alive.map { ($0.pid, $0) }))
        mac += rates.total.inPerSec * dt
        for (id, bytes) in rates.ended { total[id, default: 0] += bytes.bytesIn }
        for id in alive {
            guard let r = rates.processes[id.pid]?.inPerSec else { continue }
            total[id, default: 0] += r * dt
            peak = max(peak, r)
        }
        return !rates.processes.isEmpty
    }

    func received(_ id: ProcessIdentity) -> Double { (total[id] ?? 0).rounded() }
    var receivedByMac: Double { mac.rounded() }
}

private final class PipedRuns {
    private let pipes: [Pipe]
    private let state = OSAllocatedUnfairLock(initialState: (now: 0.0, reads: 0, launches: 0, ended: false))
    let stream: NettopStream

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

    func block(_ at: Double, run: Int = 0, _ bytesIn: UInt64, _ bytesOut: UInt64 = 0) {
        let before = state.withLock { $0.now = at; return $0.reads }
        let row = String(format: "12:%02d:%02d.000000,x.77,\(bytesIn),\(bytesOut),", Int(at) / 60, Int(at) % 60)
        pipes[run].fileHandleForWriting.write(Data("time,,bytes_in,bytes_out,\n\(row)\n\n".utf8))
        wait { state.withLock { $0.reads } >= before + 3 }
    }

    func rate(_ at: Double) -> (inPerSec: Double, outPerSec: Double)? {
        state.withLock { $0.now = at }
        return stream.rates(alive: [77: ProcessIdentity(pid: 77, startTime: 1)]).processes[77]
    }

    func close(_ run: Int) { try? pipes[run].fileHandleForWriting.close() }
}

extension NettopTests {
    private static let a = ProcessIdentity(pid: 77, startTime: 1)
    private static let b = ProcessIdentity(pid: 88, startTime: 2)

    @Test func burstBetweenTwoTicksLosesNothing() {
        let f = Feed()
        f.block(0, [77: 1000])
        f.tick(2, Self.a)
        f.block(5, [77: 6000])
        for t in [7.0, 12, 17] { f.tick(t, Self.a) }
        for i in 2...4 { f.block(20 + Double(i) / 1000, [77: UInt64(1000 + 5000 * i)]) }
        f.tick(22, Self.a)
        for t in [25.0, 30] {
            f.block(t, [77: 21_000])
            f.tick(t + 2, Self.a)
        }
        for t in [37.0, 42] { f.tick(t, Self.a) }
        #expect(f.received(Self.a) == 20_000)
        #expect(f.peak <= 2000)
    }

    @Test func jitterBetweenBlocksAndTicksLosesNothing() {
        let f = Feed()
        f.block(0, [77: 0])
        f.tick(2, Self.a)
        var empty = 0
        for (i, n) in [(1, 5000), (2, 25_000), (4, 29_000), (5, 37_000), (6, 39_000)] as [(Int, UInt64)] {
            if i == 4 {
                if !f.tick(17, Self.a) { empty += 1 }
                f.block(17.5, [77: 26_000])
            }
            f.block(Double(i) * 5, [77: n])
            if !f.tick(Double(i) * 5 + 2, Self.a) { empty += 1 }
        }
        for t in [37.0, 42] { f.tick(t, Self.a) }
        #expect(f.received(Self.a) == 39_000)
        #expect(empty <= 1)
    }

    /// The last bytes arrive at 242 s. At real time they would be out at 360 s.
    @Test func blocksTwoMinutesApartLoseNothing() {
        let f = Feed()
        var outAt: Double?
        for t in stride(from: 2.0, to: 480, by: 5) {
            if t.truncatingRemainder(dividingBy: 120) == 2, t < 400 {
                f.block(t - 2, [77: UInt64(1000 + min(t - 2, 240) * 10_000)])
            }
            f.tick(t, Self.a)
            if outAt == nil, f.received(Self.a) == 2_400_000 { outAt = t }
        }
        #expect(f.received(Self.a) == 2_400_000)
        #expect(f.peak <= 20_001)
        #expect(outAt.map { $0 < 340 } == true)
    }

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

    @Test func oneBlockStartsTheStallLimitAgain() {
        let p = PipedRuns(1)
        p.block(0, 1000)
        _ = p.rate(2)
        for i in 1..<NettopStream.stallLimit { _ = p.rate(2 + Double(i) * 5) }
        p.block(180, 2000)
        for i in 0..<NettopStream.stallLimit { _ = p.rate(182 + Double(i) * 5) }
        #expect(!p.ended)
        _ = p.rate(362)
        #expect(p.ended)
    }

    /// b was in one tick and c in none; nettop shows both after their end.
    @Test func endedProcessesCountOnceForTheMacAndOnceForTheirRecord() {
        let f = Feed()
        f.block(0, [77: 1])
        f.tick(2, Self.a)
        f.block(5, [77: 1])
        f.tick(7, Self.a, Self.b)
        f.block(10, [77: 1, 88: 5_000_000, 99: 3_000_000])
        f.tick(12, Self.a)
        f.block(15, [77: 1, 88: 6_000_000, 99: 3_000_000])
        for t in [17.0, 22, 27] { f.tick(t, Self.a) }
        #expect(f.received(Self.b) == 6_000_000)
        #expect(f.receivedByMac == 9_000_000)
    }

    /// With jitter one block waits; a process that ends then still gets its part of it.
    @Test func waitingBytesGoToTheEndedProcess() {
        let f = Feed()
        f.block(0, [77: 1000])
        f.tick(2, Self.a)
        f.tick(7, Self.a)
        f.tick(12, Self.a)
        f.block(15, [77: 31_000])
        f.tick(17, Self.a)
        #expect(f.received(Self.a) == 20_000)
        f.tick(22)
        f.tick(27)
        #expect(f.received(Self.a) == 30_000)
        #expect(f.receivedByMac == 30_000)
    }

    /// The Mac total must not add the old bytes of c, which ran before the baseline and ended before its first row.
    @Test func oldProcessThatEndsAddsNoOldBytes() {
        let c = ProcessIdentity(pid: 99, startTime: 1)
        let f = Feed()
        f.block(0, [77: 1])
        f.tick(2, Self.a, c)
        f.block(5, [77: 1, 99: 5_000_000])
        f.tick(7, Self.a)
        f.block(10, [77: 1, 99: 5_001_000])
        for t in [12.0, 17, 22] { f.tick(t, Self.a) }
        #expect(f.receivedByMac == 1000)
    }

    /// The row of an ended process can miss one block and return: its whole counter must not count again.
    @Test func endedRowThatReturnsCountsOnce() {
        let f = Feed()
        for (t, rows) in [(0, [77: 1]), (5, [77: 1, 88: 5_000_000]), (10, [77: 1]), (15, [77: 1, 88: 5_000_000]), (20, [77: 1])]
            as [(Double, [Int32: UInt64])] {
            f.block(t, rows)
            f.tick(t + 2, Self.a)
        }
        #expect(f.receivedByMac == 5_000_000)
    }

    /// The pid of an ended process goes to a new one: each keeps its own bytes.
    @Test func reusedPidKeepsTheBytesOfBothApart() {
        let new = ProcessIdentity(pid: 88, startTime: 9)
        let f = Feed()
        f.block(0, [77: 1])
        f.tick(2, Self.a)
        f.tick(7, Self.a, Self.b)
        f.block(10, [77: 1, 88: 5_000_000])
        f.tick(12, Self.a, Self.b)  // half of the bytes still wait when the pid gets its new process
        f.block(15, [77: 1, 88: 100])
        f.tick(17, Self.a, new)
        f.block(20, [77: 1, 88: 2100])
        for t in [22.0, 27, 32] { f.tick(t, Self.a, new) }
        #expect(f.received(Self.b) == 5_000_000)
        #expect(f.received(new) == 2000)
        #expect(f.receivedByMac == 5_002_000)
    }

    /// A pid that no tick saw gets a process one minute later, which must not get the bytes of the first.
    @Test func lateOwnerOfAPidGetsNoOlderBytes() {
        let f = Feed()
        f.block(0, [77: 1])
        f.tick(2, Self.a)
        f.block(5, [77: 1, 88: 5_000_000])
        f.tick(7, Self.a)
        f.block(10, [77: 1, 88: 5_000_000])
        f.tick(12, Self.a)
        f.block(15, [77: 1, 88: 5_002_000])  // no drop, so only the time says that the 5 MB are older
        for t in [17.0, 22] { f.tick(t, Self.a, Self.b) }
        #expect(f.received(Self.b) == 2000)
        #expect(f.receivedByMac == 5_002_000)
    }

    @Test func bytesOfAnUnseenProcessStayOutOfTheNextOneWithItsPid() {
        let f = Feed()
        f.block(0, [77: 1])
        f.tick(2, Self.a)
        f.block(5, [77: 1, 88: 5_000_000])
        f.tick(7, Self.a)
        f.block(10, [77: 1, 88: 100])
        f.tick(12, Self.a, Self.b)
        f.block(15, [77: 1, 88: 2100])
        for t in [17.0, 22] { f.tick(t, Self.a, Self.b) }
        #expect(f.received(Self.b) == 2000)
        #expect(f.receivedByMac == 5_002_000)
    }

    @Test func lateFirstCallCountsFromTheFirstBlock() {
        let f = Feed()
        f.block(0, [77: 1000])
        f.block(5, [77: 6000])
        for t in [7.0, 12, 17] { f.tick(t, Self.a) }
        #expect(f.received(Self.a) == 5000)
        #expect(f.receivedByMac == 5000)
    }

    @Test func processInOnlyOneOfTwoBlocksCounts() {
        let f = Feed()
        f.block(0, [77: 1])
        f.tick(2, Self.a)
        f.block(5, [77: 1, 88: 5_000_000])
        f.block(10, [77: 1])
        for t in [12.0, 17, 22] { f.tick(t, Self.a) }
        #expect(f.receivedByMac == 5_000_000)
    }

    /// No tick sees the new process of pid 88. Pid 99 is an old process all the time, with its first socket at 155 s.
    @Test func unseenProcessOnThePidOfAnEndedOldOneCountsFromZero() {
        let c = ProcessIdentity(pid: 99, startTime: 1)
        let f = Feed()
        f.block(0, [77: 1])
        f.tick(2, Self.a, Self.b, c)
        for t in stride(from: 5.0, through: 150, by: 5) {
            f.block(t, [77: 1])
            f.tick(t + 2, Self.a, c)
        }
        f.block(155, [77: 1, 88: 2_000_000, 99: 9_000_000])
        f.tick(157, Self.a, c)
        f.block(160, [77: 1, 88: 2_000_000, 99: 9_001_000])
        for t in [162.0, 167, 172] { f.tick(t, Self.a, c) }
        #expect(f.received(c) == 1000)
        #expect(f.receivedByMac == 2_001_000)
    }

    /// Its rows can still be on the way.
    @Test func blockUnderOneSecondOldWaits() {
        let f = Feed()
        f.block(0, [77: 1])
        f.tick(2, Self.a)
        f.block(5, [77: 5001])
        f.tick(5.5, Self.a)
        #expect(f.receivedByMac == 0)
        for t in [10.5, 15.5] { f.tick(t, Self.a) }
        #expect(f.receivedByMac == 5000)
    }

    /// An unflushed pipe gives its first bytes only when nettop has filled a 16 KB buffer.
    @Test func realNettopSendsEachBlockAtOnce() throws {
        let l = try #require(NettopStream.launchNettop())
        defer { l.terminate() }
        let first = l.handle.availableData.count
        #expect(first > 0 && first < 16_384)
    }
}
