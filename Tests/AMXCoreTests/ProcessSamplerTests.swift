@testable import AMXCore
import Foundation
import Testing

@Suite struct ProcessSamplerTests {
    private func raw(pid: Int32 = 100, cpu: UInt64 = 0, disk: UInt64 = 0, written: UInt64? = nil, wakeups: UInt64 = 0,
                     translated: Bool = false, readAt: Double = 0) -> RawProcess {
        RawProcess(identity: ProcessIdentity(pid: pid, startTime: 1), name: "p", path: nil, uid: 0,
                   cpuNanos: cpu, footprint: 10, diskRead: disk, diskWritten: written ?? disk, wakeups: wakeups,
                   translated: translated, readAt: readAt)
    }

    @Test func machToNanosAppleSilicon() {
        #expect(CPUMath.machToNanos(3, numer: 125, denom: 3) == 125)
        _ = CPUMath.machToNanos(UInt64.max / 2, numer: 125, denom: 3)
    }

    @Test func cpuPercentOneCore() {
        #expect(CPUMath.percent(cpuDelta: 500_000_000, wallDelta: 1.0) == 50)
        #expect(CPUMath.delta(5, 10) == 0)
    }

    @Test func firstSightingHasZeroRates() {
        let r = ProcessSampler().sample(uptime: 100, raw: [raw(cpu: 9_000_000_000, disk: 5, wakeups: 5)], gpuNanos: [:])
        #expect(r.new.count == 1)
        let s = r.samples[0]
        #expect(s.cpu == 0 && s.diskR == 0 && s.diskW == 0 && s.energy == 0)
    }

    @Test(arguments: [97.0, 161.0])
    func wallClockJumpGivesZeroRates(second: Double) {
        let sampler = ProcessSampler()
        _ = sampler.sample(uptime: 100, raw: [raw(readAt: 100)], gpuNanos: [:])
        let s = sampler.sample(uptime: second, raw: [raw(cpu: 1_000_000_000, disk: 100, wakeups: 10, readAt: second)],
                               gpuNanos: [:]).samples[0]
        #expect(s.cpu == 0 && s.diskR == 0 && s.diskW == 0 && s.energy == 0 && s.gpu == 0)
    }

    @Test func steadyTickGivesRates() {
        let sampler = ProcessSampler()
        _ = sampler.sample(uptime: 100, raw: [raw(readAt: 100)], gpuNanos: [:])
        let s = sampler.sample(uptime: 105, raw: [raw(cpu: 2_500_000_000, disk: 500, readAt: 105)], gpuNanos: [:]).samples[0]
        #expect(s.cpu == 50 && s.diskR == 100 && s.diskW == 100)
    }

    /// The reads of the process are 5 s apart, whatever the time between the passes; GPU uses that time.
    @Test(arguments: [100.5, 105.0, 110.0])
    func stalledPassGivesNoFalseRates(secondPass: Double) {
        let sampler = ProcessSampler()
        _ = sampler.sample(uptime: 100, raw: [raw(readAt: 100)], gpuNanos: [100: 0])
        let s = sampler.sample(uptime: secondPass,
                               raw: [raw(cpu: 5_000_000_000, disk: 500, wakeups: 100, readAt: 105)],
                               gpuNanos: [100: UInt64((secondPass - 100) * 500_000_000)]).samples[0]
        #expect(s.cpu == 100 && s.diskR == 100 && s.diskW == 100 && s.energy == 102)
        #expect(s.gpu == 50)
    }

    @Test func writtenBelowZeroCountsAsNoChange() {
        let belowZero = UInt64(bitPattern: -16_384)
        let sampler = ProcessSampler()
        func diskW(at second: Double, pid: Int32, written: UInt64) -> Double {
            sampler.sample(uptime: second, raw: [raw(pid: pid, written: written, readAt: second)],
                           gpuNanos: [:]).samples[0].diskW
        }
        #expect(diskW(at: 100, pid: 100, written: 4096) == 0)
        #expect(diskW(at: 105, pid: 100, written: belowZero) == 0)
        #expect(diskW(at: 110, pid: 100, written: 12_288) == Double(12_288 - 4096) / 5)
        // A new process has no earlier count to keep.
        #expect(diskW(at: 115, pid: 101, written: belowZero) == 0)
        #expect(diskW(at: 120, pid: 101, written: 5000) == 1000)
    }

    @Test func ownProcessIdentityIsStable() throws {
        let a = try #require(ProcessReader.read(pid: getpid()))
        let b = try #require(ProcessReader.read(pid: getpid()))
        #expect(a.identity == b.identity)
        #expect(a.identity.startTime > 0)
        #expect(a.readAt > 0 && b.readAt >= a.readAt)
    }

    @Test func staticFactsReadOnlyForNewOrExecdProcess() {
        let known = [ProcessIdentity(pid: 100, startTime: 1): raw(translated: true)]
        var reads = 0
        func facts(pid: Int32, start: Double, name: String) -> (path: String?, translated: Bool) {
            ProcessReader.facts(of: ProcessIdentity(pid: pid, startTime: start), name: name, known: known) {
                reads += 1
                return ("/new", false)
            }
        }
        #expect(facts(pid: 100, start: 1, name: "p") == (nil, true))
        #expect(reads == 0)
        #expect(facts(pid: 101, start: 1, name: "p") == ("/new", false))  // new pid, same name
        #expect(facts(pid: 100, start: 2, name: "p") == ("/new", false))  // reused pid
        #expect(facts(pid: 100, start: 1, name: "q") == ("/new", false))  // exec
        #expect(reads == 3)
    }

    @Test func energyFormula() {
        #expect(CPUMath.energy(cpu: 50, wakeupsPerSec: 20, translated: true) == 62)
    }

    @Test func gpuPercentFromNanos() {
        let id = Int32(100)
        let sampler = ProcessSampler()
        _ = sampler.sample(uptime: 100, raw: [raw()], gpuNanos: [id: 0])
        #expect(sampler.sample(uptime: 105, raw: [raw()], gpuNanos: [id: 2_500_000_000]).samples[0].gpu == 50)
        let capped = ProcessSampler()
        _ = capped.sample(uptime: 100, raw: [raw()], gpuNanos: [id: 0])
        #expect(capped.sample(uptime: 105, raw: [raw()], gpuNanos: [id: 10_000_000_000]).samples[0].gpu == 100)
    }
}
