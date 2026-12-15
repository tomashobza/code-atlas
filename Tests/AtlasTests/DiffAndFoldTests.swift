import AppKit
import Testing
@testable import Atlas

@Suite("Diff Marks & Foldable Focus Blocks")
struct DiffAndFoldTests {
    private func makeIndex() -> AtlasIndex {
        var lines = ["function helper() {", "  return 1;", "}", "function user() {"]
        lines += (1...40).map { "  const v\($0) = \($0);" }
        lines += ["  return helper();", "}"]
        // display line 2 is a removed line, so real numbering is one behind from line 3 on
        var marks = Array(repeating: Character(" "), count: lines.count)
        marks[1] = "-"
        marks[44] = "+"
        let real = (1...lines.count).map { $0 == 2 ? 0 : ($0 < 2 ? $0 : $0 - 1) }
        let file = AtlasFile(
            path: "src/diffed.ts", lines: lines,
            symbols: [
                AtlasSymbol(id: "src/diffed.ts#helper", name: "helper", kind: "function", startLine: 1, endLine: 3),
                AtlasSymbol(id: "src/diffed.ts#user", name: "user", kind: "function", startLine: 4, endLine: 46),
            ],
            diff: String(marks), realLines: real)
        let ref = AtlasReference(
            from: "src/diffed.ts#user", to: "src/diffed.ts#helper", file: "src/diffed.ts", line: 45, column: 9, endColumn: 15)
        return AtlasIndex(files: [file], calls: [], refs: [ref])
    }

    @Test("Blocks carry diff marks and labels use real line numbers")
    func diffMarksAndRealLines() {
        let graph = SymbolGraphIndex(index: makeIndex())
        let nodes = graph.neighborhood(for: "src/diffed.ts#helper")!.nodes
        #expect(nodes[0].sourceBlock?.diffMarks == Array(" - ".utf8))
        let site = nodes[1]
        let block = site.sourceBlock!
        #expect(block.diffMarks[45 - block.firstLine] == 43)
        #expect(site.fileTag.hasSuffix(":44"))
        #expect(ContextualSourceSheetRenderer.headerLabel(file: "src/diffed.ts", highlightLine: 45).hasSuffix(":44"))
    }

    @Test("A long block opens as a context window and expands in place from the viewer")
    @MainActor
    func foldToggle() {
        let viewer = Viewer(index: makeIndex())
        viewer.frame = NSRect(x: 0, y: 0, width: 1000, height: 700)
        viewer.layoutSubtreeIfNeeded()
        viewer.openSymbolGraph(for: "src/diffed.ts#helper")
        viewer.cancelTransition()

        let scene = viewer.scnView.scene!
        func sheetHeights() -> [CGFloat] {
            scene.rootNode.childNode(withName: "graphRoot", recursively: false)!.childNodes
                .filter { $0.childNode(withName: "sheetBackdrop", recursively: false) != nil && $0.parent != nil }
                .map { CGFloat($0.boundingBox.max.y - $0.boundingBox.min.y) }
                .sorted()
        }
        let graph = SymbolGraphIndex(index: makeIndex())
        let site = graph.neighborhood(for: "src/diffed.ts#helper")!.nodes[1]
        #expect(site.fold == .collapsed(hidden: 43 - SymbolGraphIndex.collapsedSiteLines))
        let before = sheetHeights()

        viewer.toggleFold([site.id], anchor: site.id)
        let after = sheetHeights()
        #expect(after.last! > before.last! + 300)

        viewer.toggleFold([site.id], anchor: site.id)
        #expect(sheetHeights() == before)
    }
}
