/// Processes stored without a team ID, resolved with the tick's unused lookup budget. Each path waits in the queue at
/// most once, with every process that runs it: one lookup serves them all, and their rows are updated by identity.
public struct TeamIDBackfill: Sendable {
    private var queue: [String] = []
    private var waiting: [String: [ProcessIdentity]] = [:]

    public init() {}

    public mutating func enqueue(_ path: String, _ identity: ProcessIdentity) {
        if waiting[path] == nil { queue.append(path) }
        waiting[path, default: []].append(identity)
    }

    public mutating func take(_ n: Int) -> [(path: String, identities: [ProcessIdentity])] {
        let taken = queue.prefix(n).map { (path: $0, identities: waiting.removeValue(forKey: $0)!) }
        queue.removeFirst(taken.count)
        return taken
    }
}
