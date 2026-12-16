import Foundation
import SceneKit
import Testing
@testable import Atlas

@Suite("Flow Graph", .serialized)
struct FlowTests {
    private func makeGraph() -> SymbolGraphIndex {
        let gatewayLines = (1...30).map { "  const g\($0) = step\($0)();" }
        let engineLines = (1...10).map { "  const e\($0) = run\($0)();" }
        let index = AtlasIndex(
            files: [
                AtlasFile(path: "src/gateway.ts", lines: gatewayLines, symbols: []),
                AtlasFile(path: "src/engine.ts", lines: engineLines, symbols: []),
            ],
            calls: []
        )
        return SymbolGraphIndex(index: index)
    }

    private func withFlowJSON(_ json: String?, body: () throws -> Void) rethrows {
        let prev = ProcessInfo.processInfo.environment["ATLAS_FLOW"]
        var tempURL: URL?
        defer {
            if let prev {
                setenv("ATLAS_FLOW", prev, 1)
            } else {
                unsetenv("ATLAS_FLOW")
            }
            if let tempURL {
                try? FileManager.default.removeItem(at: tempURL)
            }
        }

        if let json {
            let url = FileManager.default.temporaryDirectory
                .appendingPathComponent("atlas-flow-\(UUID().uuidString).json")
            try! Data(json.utf8).write(to: url)
            tempURL = url
            setenv("ATLAS_FLOW", url.path, 1)
        } else {
            unsetenv("ATLAS_FLOW")
        }

        try body()
    }

    @Test("Builds nodes, edges, metadata, and layout modes from ATLAS_FLOW")
    func buildsValidFlow() {
        let json = """
        [
          {"file":"src/gateway.ts","worker":"gateway","name":"handleFetch","via":"HTTP","start":1,"end":30,"line":18},
          {"file":"src/engine.ts","worker":"engine","name":"dispatch","via":"RPC","start":1,"end":10,"line":5},
          {"file":"src/gateway.ts","worker":"gateway","name":"respond","via":"","start":20,"end":30,"line":25}
        ]
        """
        let graph = makeGraph()

        withFlowJSON(json) {
            let row = graph.flow(mode: "row", expanded: [])
            #expect(row != nil)
            guard let row else { return }

            #expect(row.focusID == "atlas:flow:row")
            #expect(row.nodes.map(\.id) == ["flow:0", "flow:1", "flow:2"])
            #expect(row.nodes.map(\.name) == ["handleFetch", "dispatch", "respond"])
            #expect(row.nodes.map(\.kind) == ["gateway", "engine", "gateway"])
            #expect(row.nodes.map(\.badgeText) == ["HTTP", "RPC", nil])
            #expect(row.nodes[0].subtitle == "gateway · handleFetch")
            #expect(row.nodes[1].subtitle == "engine · dispatch")
            #expect(row.nodes[0].line == 18)
            #expect(row.nodes[1].line == 5)
            #expect(row.nodes[0].sourceBlock?.highlightLine == 18)
            #expect(row.nodes[1].sourceBlock?.highlightLine == 5)

            #expect(row.edges.count == 2)
            #expect(row.edges[0].fromIndex == 0 && row.edges[0].toIndex == 1)
            #expect(row.edges[1].fromIndex == 1 && row.edges[1].toIndex == 2)

            // Row places hops left to right.
            #expect(row.nodes[0].frame.minX < row.nodes[1].frame.minX)
            #expect(row.nodes[1].frame.minX < row.nodes[2].frame.minX)

            // Lanes groups hops with the same worker ("gateway") into the same column.
            let lanes = graph.flow(mode: "lanes", expanded: [])
            #expect(lanes?.focusID == "atlas:flow:lanes")
            #expect(lanes?.nodes[0].frame.minX == lanes?.nodes[2].frame.minX)
            #expect(lanes!.nodes[0].frame.minX < lanes!.nodes[1].frame.minX)
        }
    }

    @Test("Folds long hops around line by default and expands when requested")
    func foldsAndExpands() {
        let json = """
        [
          {"file":"src/gateway.ts","worker":"gateway","name":"handleFetch","via":"RPC","start":1,"end":30,"line":20},
          {"file":"src/engine.ts","worker":"engine","name":"dispatch","via":"DO","start":1,"end":10,"line":4}
        ]
        """
        let graph = makeGraph()

        withFlowJSON(json) {
            let collapsed = graph.flow(mode: "row", expanded: [])!
            let hop0 = collapsed.nodes[0]
            let hop1 = collapsed.nodes[1]

            #expect(hop0.fold == .collapsed(hidden: 30 - SymbolGraphIndex.collapsedFlowLines))
            #expect(hop0.sourceBlock?.lines.count == SymbolGraphIndex.collapsedFlowLines)
            #expect(hop0.sourceBlock?.highlightLine == 20)
            if let b = hop0.sourceBlock {
                #expect((b.firstLine...b.lastLine).contains(20))
            }
            #expect(hop1.fold == .none)
            #expect(hop1.sourceBlock?.lines.count == 10)

            let expanded = graph.flow(mode: "row", expanded: ["flow:0"])!
            let expandedHop0 = expanded.nodes[0]
            #expect(expandedHop0.fold == .expanded)
            #expect(expandedHop0.sourceBlock?.lines.count == 30)
            #expect(expandedHop0.sourceBlock?.firstLine == 1)
            #expect(expandedHop0.sourceBlock?.highlightLine == 20)
            #expect(expandedHop0.frame.height > hop0.frame.height)

            // Scene edge geometry must rebuild on expand and again on collapse.
            let index = AtlasIndex(
                files: [
                    AtlasFile(path: "src/gateway.ts", lines: (1...30).map { "  const g\($0) = step\($0)();" }, symbols: []),
                    AtlasFile(path: "src/engine.ts", lines: (1...10).map { "  const e\($0) = run\($0)();" }, symbols: []),
                ],
                calls: []
            )
            let scene = AtlasScene(index: index)
            let viewport = CGSize(width: 1200, height: 800)
            let edgesNode = scene.scene.rootNode
                .childNode(withName: "graphRoot", recursively: false)!
                .childNodes.first { abs($0.position.z - 0.01) < 0.001 }!
            scene.update(center: .zero, scale: 0.5, viewport: viewport, graphSymbol: "atlas:flow:lanes")
            let collapsedGeom = edgesNode.geometry
            scene.expandedGraphNodes.insert("flow:0")
            scene.update(center: .zero, scale: 0.5, viewport: viewport, graphSymbol: "atlas:flow:lanes")
            let expandedGeom = edgesNode.geometry
            scene.expandedGraphNodes.remove("flow:0")
            scene.update(center: .zero, scale: 0.5, viewport: viewport, graphSymbol: "atlas:flow:lanes")
            let recollapsedGeom = edgesNode.geometry
            #expect(collapsedGeom != nil && expandedGeom != nil && recollapsedGeom != nil)
            #expect(expandedGeom !== collapsedGeom)
            #expect(recollapsedGeom !== expandedGeom)
        }
    }

    @Test("Fails closed on missing, malformed, or out-of-range input")
    func failsClosedOnInvalidInput() {
        let graph = makeGraph()

        withFlowJSON(nil) {
            #expect(graph.flow(mode: "row", expanded: []) == nil)
        }

        let invalidPayloads = [
            "not json",
            "[]",
            #"[{"file":"missing.ts","worker":"w","name":"f","via":"RPC","start":1,"end":5,"line":2}]"#,
            #"[{"file":"src/engine.ts","worker":"w","name":"f","via":"RPC","start":0,"end":5,"line":2}]"#,
            #"[{"file":"src/engine.ts","worker":"w","name":"f","via":"RPC","start":6,"end":5,"line":5}]"#,
            #"[{"file":"src/engine.ts","worker":"w","name":"f","via":"RPC","start":1,"end":11,"line":5}]"#,
            #"[{"file":"src/engine.ts","worker":"w","name":"f","via":"RPC","start":3,"end":8,"line":2}]"#,
            #"[{"file":"src/engine.ts","worker":"w","name":"f","via":"RPC","start":3,"end":8,"line":9}]"#,
        ]

        for payload in invalidPayloads {
            withFlowJSON(payload) {
                #expect(graph.flow(mode: "row", expanded: []) == nil)
            }
        }

        // Non-existent file path in ATLAS_FLOW
        let prev = ProcessInfo.processInfo.environment["ATLAS_FLOW"]
        defer {
            if let prev { setenv("ATLAS_FLOW", prev, 1) } else { unsetenv("ATLAS_FLOW") }
        }
        setenv("ATLAS_FLOW", "/nonexistent/atlas-flow-\(UUID().uuidString).json", 1)
        #expect(graph.flow(mode: "row", expanded: []) == nil)
    }
}
