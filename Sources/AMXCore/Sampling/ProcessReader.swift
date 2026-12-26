// MIT License. See Packaging/Credits.html.
import CAMX
import Darwin
import Foundation

enum ProcessReader {
    private static let timebase: (numer: UInt32, denom: UInt32) = {
        var info = mach_timebase_info_data_t()
        mach_timebase_info(&info)
        return (info.numer, max(info.denom, 1))
    }()

    static func listPIDs() -> [Int32] {
        let needed = proc_listallpids(nil, 0)
        guard needed > 0 else { return [] }
        let capacity = Int(needed) + 512
        var pids = [pid_t](repeating: 0, count: capacity)
        let ret = proc_listallpids(&pids, Int32(capacity * MemoryLayout<pid_t>.size))
        guard ret > 0 else { return [] }
        return pids[0..<min(Int(ret), capacity)].filter { $0 > 0 }
    }

    /// nil when the process is gone or unreadable. `known` holds the last pass's processes, so only a new process
    /// pays for its path and translated flag (see `facts`).
    static func read(pid: Int32, known: [ProcessIdentity: RawProcess] = [:]) -> RawProcess? {
        var info = proc_bsdinfo()
        let size = Int32(MemoryLayout<proc_bsdinfo>.size)
        let ret = withUnsafeMutablePointer(to: &info) { proc_pidinfo(pid, PROC_PIDTBSDINFO, 0, $0, size) }
        guard ret == size else { return nil }

        var footprint: UInt64 = 0, diskRead: UInt64 = 0, diskWritten: UInt64 = 0, wakeups: UInt64 = 0, cpu: UInt64 = 0
        guard camx_rusage(pid, &footprint, &diskRead, &diskWritten, &wakeups, &cpu) == 0 else { return nil }
        let readAt = ProcessInfo.processInfo.systemUptime

        let name = cString(info.pbi_name).nonEmpty ?? cString(info.pbi_comm)
        let identity = ProcessIdentity(
            pid: pid, startTime: Double(info.pbi_start_tvsec) + Double(info.pbi_start_tvusec) / 1e6)
        let stable = facts(of: identity, name: name, known: known) { (path(pid: pid), camx_is_translated(pid) == 1) }

        return RawProcess(
            identity: identity,
            name: name,
            path: stable.path,
            uid: info.pbi_uid,
            cpuNanos: CPUMath.machToNanos(cpu, numer: timebase.numer, denom: timebase.denom),
            footprint: footprint,
            diskRead: diskRead,
            diskWritten: diskWritten,
            wakeups: wakeups,
            translated: stable.translated,
            readAt: readAt)
    }

    /// Path and translated flag cannot change for one identity (pid + start time) unless the process calls exec,
    /// which also changes its name. So they are reused from `known` and `read` runs only for a new or exec'd process.
    static func facts(of id: ProcessIdentity, name: String, known: [ProcessIdentity: RawProcess],
                      read: () -> (path: String?, translated: Bool)) -> (path: String?, translated: Bool) {
        if let k = known[id], k.name == name { return (k.path, k.translated) }
        return read()
    }

    /// nil when the process is gone or its path is unreadable.
    static func path(pid: Int32) -> String? {
        var buf = [CChar](repeating: 0, count: 4 * Int(MAXPATHLEN))
        guard proc_pidpath(pid, &buf, UInt32(buf.count)) > 0 else { return nil }
        return String(decoding: buf.prefix { $0 != 0 }.map { UInt8(bitPattern: $0) }, as: UTF8.self)
    }

    private static func cString<T>(_ tuple: T) -> String {
        withUnsafeBytes(of: tuple) { String(cString: $0.bindMemory(to: CChar.self).baseAddress!) }
    }
}

private extension String {
    var nonEmpty: String? { isEmpty ? nil : self }
}
