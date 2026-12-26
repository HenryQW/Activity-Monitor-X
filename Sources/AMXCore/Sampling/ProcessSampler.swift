import Foundation

/// Turns cumulative per-process counters into per-second rates between ticks. Rates divide by the time between the
/// two reads of a process (`readAt`), so a slow pass gives no false rate. GPU time is read once before the pass, so
/// GPU divides by the time between pass starts. Both use the monotonic clock (`systemUptime`), so a wall clock step
/// gives no false rate.
public final class ProcessSampler {
    public init() {}

    private var previous: [ProcessIdentity: RawProcess] = [:]
    private var previousGPU: [ProcessIdentity: UInt64] = [:]
    private var previousUptime: Double?

    public func sample(gpuNanos: [Int32: UInt64] = [:]) -> (samples: [ProcessSample], new: [RawProcess]) {
        let uptime = ProcessInfo.processInfo.systemUptime
        // `previous` holds only processes alive at the last pass, so an exited process drops out of the cache.
        let raw = ProcessReader.listPIDs().compactMap { ProcessReader.read(pid: $0, known: previous) }
        return sample(uptime: uptime, raw: raw, gpuNanos: gpuNanos)
    }

    func sample(uptime: Double, raw: [RawProcess], gpuNanos: [Int32: UInt64])
        -> (samples: [ProcessSample], new: [RawProcess]) {
        let gpuWall = previousUptime.map { uptime - $0 } ?? 0
        var samples: [ProcessSample] = []
        var new: [RawProcess] = []
        var next: [ProcessIdentity: RawProcess] = [:]
        var nextGPU: [ProcessIdentity: UInt64] = [:]

        for var cur in raw {
            let id = cur.identity
            // Written bytes are total minus read, and the kernel does not update the two together: a read can give below zero.
            if Int64(bitPattern: cur.diskWritten) < 0 { cur.diskWritten = previous[id]?.diskWritten ?? 0 }
            next[id] = cur
            let gpuNow = gpuNanos[id.pid]
            if let gpuNow { nextGPU[id] = gpuNow }
            var cpu = 0.0, diskR = 0.0, diskW = 0.0, energy = 0.0, gpu = 0.0
            if let prev = previous[id] {
                let wall = cur.readAt - prev.readAt
                if Self.isValid(wall) {
                    cpu = CPUMath.percent(cpuDelta: CPUMath.delta(cur.cpuNanos, prev.cpuNanos), wallDelta: wall)
                    diskR = Double(CPUMath.delta(cur.diskRead, prev.diskRead)) / wall
                    diskW = Double(CPUMath.delta(cur.diskWritten, prev.diskWritten)) / wall
                    let wakeups = Double(CPUMath.delta(cur.wakeups, prev.wakeups)) / wall
                    energy = CPUMath.energy(cpu: cpu, wakeupsPerSec: wakeups, translated: cur.translated)
                }
                if Self.isValid(gpuWall), let gpuNow, let gpuPrev = previousGPU[id] {
                    gpu = min(100, Double(CPUMath.delta(gpuNow, gpuPrev)) / (gpuWall * 1e9) * 100)
                }
            } else {
                new.append(cur)
            }
            samples.append(ProcessSample(identity: id, cpu: cpu, mem: cur.footprint, diskR: diskR, diskW: diskW,
                                         energy: energy, gpu: gpu, netIn: 0, netOut: 0))
        }

        previous = next
        previousGPU = nextGPU
        previousUptime = uptime
        return (samples, new)
    }

    private static func isValid(_ interval: Double) -> Bool { interval > 0 && interval <= 60 }
}
