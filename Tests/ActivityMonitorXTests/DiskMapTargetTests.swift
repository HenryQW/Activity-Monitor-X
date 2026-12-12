@testable import ActivityMonitorX
@testable import AMXCore
import Foundation
import Testing

@MainActor @Suite struct DiskMapTargetTests {
    private static func leaf(_ name: String, _ size: UInt64) -> DiskTree.Node {
        .init(name: name, kind: .file, size: size, items: 1, children: [], count: 1)
    }

    /// The treemap menu acts on the item drawn under a still pointer after the tree changes. A kept index path named
    /// the next sibling: here `c`, while `b` is under the pointer.
    @Test func menuTargetIsTheItemUnderAStillPointer() throws {
        let root = DiskTree.Node(name: "/r", kind: .folder, size: 100, items: 5,
                                 children: [Self.leaf("a", 30), Self.leaf("b", 30), Self.leaf("c", 20), Self.leaf("d", 20)],
                                 count: 5)
        var tree = DiskTree(rootPath: "/r", root: root, refused: [], refusedCount: 0, partial: false, simplified: false)
        let bounds = CGRect(x: 0, y: 0, width: 600, height: 400)
        let b = try #require(Treemap.cells(tree.root, in: bounds).first { $0.name == "b" })
        let point = CGPoint(x: b.rect.midX, y: b.rect.midY)
        #expect(TreemapCanvas.menuItem(at: point, in: Treemap.cells(tree.root, in: bounds), base: []).flatMap(tree.path) == "/r/b")
        // `a` goes to the Trash; the pointer does not move.
        tree.remove(at: [0])
        let cells = Treemap.cells(tree.root, in: bounds)
        #expect(TreemapCanvas.menuItem(at: point, in: cells, base: []).flatMap(tree.path) == "/r/b")
        #expect(TreemapCanvas.menuItem(at: CGPoint(x: -1, y: -1), in: cells, base: []) == nil)
        #expect(TreemapCanvas.menuItem(at: nil, in: cells, base: []) == nil)
    }

    /// The Rename sheet with an index path that the tree no longer has (it became smaller) must not trap.
    @Test func renameSheetWithStaleID() async throws {
        let root = FileManager.default.temporaryDirectory.appending(path: "amx-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        for name in ["a", "b"] { try Data(count: 2 << 20).write(to: root.appending(path: name)) }
        let model = DiskMapModel(volumeSource: VolumeSource())
        model.open(.folder(root))
        while model.isScanning { try await Task.sleep(for: .milliseconds(20)) }
        try #require(model.tree?.root.children.count == 2)
        _ = DiskRenameSheet(model: model, id: [2])
        #expect(model.path([2]) == nil)
    }
}
