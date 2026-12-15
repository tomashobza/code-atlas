import AppKit
import SceneKit
import Testing
@testable import Atlas

@Suite("Focus Transition Tests")
struct FocusTransitionTests {
    @MainActor
    private func makeViewer() -> Viewer {
        let lines = (1...60).map { "  const v\($0) = helper(\($0));" }
        let file = AtlasFile(
            path: "src/a.ts",
            lines: ["function helper(x: number) {", "  return x;", "}"] + ["function user() {"] + lines + ["}"],
            symbols: [
                AtlasSymbol(id: "src/a.ts#helper", name: "helper", kind: "function", startLine: 1, endLine: 3),
                AtlasSymbol(id: "src/a.ts#user", name: "user", kind: "function", startLine: 4, endLine: 65),
            ])
        let refs = [
            AtlasReference(from: "src/a.ts#user", to: "src/a.ts#helper", file: "src/a.ts", line: 40, column: 14, endColumn: 20)
        ]
        let viewer = Viewer(index: AtlasIndex(files: [file], calls: [], refs: refs))
        viewer.reduceMotionOverride = false
        viewer.frame = NSRect(x: 0, y: 0, width: 1000, height: 700)
        viewer.layoutSubtreeIfNeeded()
        return viewer
    }

    @MainActor
    private func sheets(_ viewer: Viewer) -> [SCNNode] {
        viewer.scnView.scene!.rootNode.childNode(withName: "graphRoot", recursively: false)!.childNodes
            .filter { $0.childNode(withName: "sheetBackdrop", recursively: false) != nil }
    }

    @Test("Opening focus keeps the atlas visible and moves real sheets toward the neighborhood")
    @MainActor
    func sheetsTravelAndAtlasFades() {
        let viewer = makeViewer()
        viewer.openSymbolGraph(for: "src/a.ts#helper")
        #expect(viewer.isTransitionActive)
        let atlasRoot = viewer.scnView.scene!.rootNode.childNode(withName: "atlasRoot", recursively: false)!

        viewer.setTransitionProgressForTesting(0)
        let start = sheets(viewer).map(\.position)
        #expect(!atlasRoot.isHidden)
        #expect(atlasRoot.opacity == 1)
        #expect(start.count == 2)

        viewer.setTransitionProgressForTesting(0.5)
        let mid = sheets(viewer).map(\.position)
        #expect(atlasRoot.opacity < 1 && atlasRoot.opacity > 0)

        viewer.cancelTransition()
        let end = sheets(viewer).map(\.position)
        #expect(!viewer.isTransitionActive)
        #expect(atlasRoot.isHidden)
        #expect(sheets(viewer).allSatisfy { $0.opacity == 1 && $0.scale.x == 1 })

        let moved = zip(start, end).contains { hypot($0.x - $1.x, $0.y - $1.y) > 20 }
        let between = zip(zip(start, mid), end).allSatisfy { pair, e in
            let (s, m) = pair
            return hypot(m.x - e.x, m.y - e.y) <= hypot(s.x - e.x, s.y - e.y) + 0.001
        }
        #expect(moved && between)
    }

    @Test("Reduce Motion dissolves without moving sheets, and Back restores the atlas")
    @MainActor
    func reducedMotionAndBack() {
        let viewer = makeViewer()
        viewer.reduceMotionOverride = true
        viewer.openSymbolGraph(for: "src/a.ts#helper")
        viewer.setTransitionProgressForTesting(0)
        let start = sheets(viewer).map(\.position)
        viewer.cancelTransition()
        let end = sheets(viewer).map(\.position)
        #expect(zip(start, end).allSatisfy { $0.x == $1.x && $0.y == $1.y })

        viewer.jumpBack()
        #expect(viewer.focusedGraphSymbol == nil)
        viewer.cancelTransition()
        let atlasRoot = viewer.scnView.scene!.rootNode.childNode(withName: "atlasRoot", recursively: false)!
        #expect(!atlasRoot.isHidden && atlasRoot.opacity == 1 && atlasRoot.scale.x == 1)
    }
}
