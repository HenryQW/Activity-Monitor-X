import Foundation
import Testing

/// Under heavy load, the helper gets CPU time only with both settings (D108).
struct HelperPriorityTests {
    private func repoFile(_ path: String) throws -> String {
        let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            .deletingLastPathComponent()
        return try String(contentsOf: root.appendingPathComponent(path), encoding: .utf8)
    }

    @Test(arguments: [
        "Packaging/com.henryqw.activitymonitorx.daemon.plist",
        "Packaging/homebrew/amx.rb",
        "website/public/install.sh",
    ])
    func launchdDoesNotHoldTheHelperAtBackgroundPriority(path: String) throws {
        let type = try #/<key>ProcessType</key>\s*<string>(\w+)</string>/#.firstMatch(in: repoFile(path))
        #expect(type?.1 == "Standard")
    }

    @Test func samplingQueueRunsAboveDefaultPriority() throws {
        #expect(try repoFile("Sources/amxd/Daemon.swift")
            .contains("DispatchQueue(label: AMX.daemonLabel, qos: .userInitiated)"))
    }
}
