import AppKit
import Metal
import SceneKit
import Testing
@testable import Atlas

@Suite("Code Atlas GPU Geometry & Performance Tests")
struct CodeAtlasGeometryTests {
    private func makeTabbedSampleIndex() -> AtlasIndex {
        AtlasIndex(
            files: [
                AtlasFile(
                    path: "src/engine.ts",
                    lines: [
                        "// Engine entry point",
                        "export async function runEngine(count: number) {",
                        "\tconst label = \"hello world\";",
                        "\tif (count > 42) {",
                        "\t\treturn computeNext(count);",
                        "\t}",
                        "\treturn 0;",
                        "}",
                        "",
                        "export function computeNext(value: number) {",
                        "\treturn value + 1;",
                        "}",
                    ],
                    symbols: [
                        AtlasSymbol(id: "src/engine.ts::runEngine", name: "runEngine", kind: "function", startLine: 2, endLine: 8),
                        AtlasSymbol(id: "src/engine.ts::computeNext", name: "computeNext", kind: "function", startLine: 10, endLine: 12),
                    ]
                )
            ],
            calls: [
                // "\t\treturn computeNext(count);" -> UTF-16 col 9..20 ("computeNext")
                AtlasCall(from: "src/engine.ts::runEngine", to: "src/engine.ts::computeNext", file: "src/engine.ts", line: 5, column: 9, endColumn: 20)
            ]
        )
    }

    @Test("Persistent code strips stay visible at overview zoom and crossfade continuously into glyphs")
    @MainActor
    func continuousStripToGlyphTransition() {
        let index = makeTabbedSampleIndex()
        let atlasScene = AtlasScene(index: index)
        let viewport = CGSize(width: 1180, height: 780)
        let filePos = atlasScene.position(of: "src/engine.ts", graphSymbol: nil)!

        let atlasRoot = atlasScene.scene.rootNode.childNode(withName: "atlasRoot", recursively: false)!
        let stripsRoot = atlasRoot.childNode(withName: "atlasStrips", recursively: false)!

        // Overview zoom: persistent strip geometry is present and opaque, no glyph chunks needed
        atlasScene.update(center: filePos, scale: 0.05, viewport: viewport, graphSymbol: nil)
        #expect(!stripsRoot.isHidden)
        #expect(!stripsRoot.childNodes.isEmpty)
        let overviewStripAlpha = stripsRoot.childNodes[0].geometry?.firstMaterial?.transparency ?? 0
        #expect(overviewStripAlpha > 0.99)

        // Mid crossfade zoom: both strips and glyphs are partially visible
        let midScale = (CodeLayoutMetrics.glyphFadeStart + CodeLayoutMetrics.glyphFadeEnd) * 0.5
        atlasScene.update(center: filePos, scale: midScale, viewport: viewport, graphSymbol: nil)
        #expect(!stripsRoot.isHidden)
        let midStripAlpha = stripsRoot.childNodes[0].geometry?.firstMaterial?.transparency ?? 0
        #expect(midStripAlpha > 0.2 && midStripAlpha < 0.8)

        let glyphNodesMid = atlasRoot.childNodes.filter {
            ($0.geometry?.firstMaterial?.diffuse.contents as AnyObject?) === GlyphAtlas.shared.cgImage
        }
        #expect(!glyphNodesMid.isEmpty)
        let midGlyphAlpha = glyphNodesMid[0].geometry?.firstMaterial?.transparency ?? 0
        #expect(midGlyphAlpha > 0.2 && midGlyphAlpha < 0.8)

        // Full readable source zoom: glyphs are opaque, strips hidden
        atlasScene.update(center: filePos, scale: 1.0, viewport: viewport, graphSymbol: nil)
        #expect(stripsRoot.isHidden)
        let glyphNodesFull = atlasRoot.childNodes.filter {
            ($0.geometry?.firstMaterial?.diffuse.contents as AnyObject?) === GlyphAtlas.shared.cgImage
        }
        #expect(!glyphNodesFull.isEmpty)
        let fullGlyphAlpha = glyphNodesFull[0].geometry?.firstMaterial?.transparency ?? 0
        #expect(fullGlyphAlpha > 0.99)
    }

    @Test("Tab-indented call-site hit testing aligns with visual columns")
    @MainActor
    func tabbedCallSiteHitTesting() {
        let index = makeTabbedSampleIndex()
        let atlasScene = AtlasScene(index: index)
        let viewport = CGSize(width: 1180, height: 780)
        let symPos = atlasScene.position(of: "src/engine.ts::runEngine", graphSymbol: nil)!
        atlasScene.update(center: symPos, scale: 1.0, viewport: viewport, graphSymbol: nil)

        // Compute expected visual X of "computeNext" on line 5 ("\t\treturn computeNext(count);")
        // Two tabs -> 4 visual cols, "return " -> 7 cols, so visual col 11..22
        let visStart = CodeLayoutMetrics.visualColumn(forUtf16Column: 9, in: index.files[0].lines[4])
        #expect(visStart == 11)

        // Locate file top-left via initialCamera / symbol position and verify call hit
        let (initCenter, _) = atlasScene.initialCamera(graphSymbol: nil, viewport: viewport)
        let fileCenter = atlasScene.position(of: "src/engine.ts", graphSymbol: nil)!
        #expect(abs(initCenter.x - fileCenter.x) < 40)

        // Probe along line 5 inside the file card to confirm call target resolves to computeNext
        let topOfCode = fileCenter.y + (CGFloat(index.files[0].lines.count) * CodeLayoutMetrics.lineHeight) * 0.5
            - CodeLayoutMetrics.fileHeaderHeight * 0.5
        let line5Y = topOfCode - 4.5 * CodeLayoutMetrics.lineHeight
        var hitComputeNext = false
        for dx in stride(from: -120.0, through: 160.0, by: 4.0) {
            if atlasScene.target(at: CGPoint(x: fileCenter.x + dx, y: line5Y), graphSymbol: nil) == "src/engine.ts::computeNext" {
                hitComputeNext = true
                break
            }
        }
        #expect(hitComputeNext, "Expected tabbed call-site on line 5 to hit src/engine.ts::computeNext")
    }

    @Test("Syntax tokenizer classifies keywords, strings, comments, types, and numbers")
    func syntaxTokenizerClassification() {
        var spans: [CodeStripSpan] = []
        CodeTokenizer.tokenizeStrips(line: "\tconst x: Foo = 42; // note", maxCols: 96, into: &spans)
        let kinds = Set(spans.map(\.kind))
        #expect(kinds.contains(.keyword))
        #expect(kinds.contains(.type))
        #expect(kinds.contains(.number))
        #expect(kinds.contains(.comment))
        #expect(spans.first?.startCol == UInt16(CodeLayoutMetrics.tabWidth))
    }

    @Test("Workflows workload performance and visual render proof")
    @MainActor
    func workflowsWorkloadPerformance() throws {
        let path = "/tmp/atlas-proof/workflows.json"
        guard FileManager.default.fileExists(atPath: path) else { return }

        let data = try Data(contentsOf: URL(fileURLWithPath: path))
        let index = try JSONDecoder().decode(AtlasIndex.self, from: data)

        let t0 = CFAbsoluteTimeGetCurrent()
        let atlasScene = AtlasScene(index: index)
        let initMs = (CFAbsoluteTimeGetCurrent() - t0) * 1000.0

        let viewport = CGSize(width: 1180, height: 780)
        let (initCenter, initScale) = atlasScene.initialCamera(graphSymbol: nil, viewport: viewport)

        // Overview update timing (should be sub-millisecond!)
        let tOv0 = CFAbsoluteTimeGetCurrent()
        atlasScene.update(center: initCenter, scale: initScale, viewport: viewport, graphSymbol: nil)
        let overviewMs = (CFAbsoluteTimeGetCurrent() - tOv0) * 1000.0

        // Pan 10 frames at overview zoom
        let tOvPan0 = CFAbsoluteTimeGetCurrent()
        for step in 0..<10 {
            let p = CGPoint(x: initCenter.x + CGFloat(step) * 200, y: initCenter.y)
            atlasScene.update(center: p, scale: initScale, viewport: viewport, graphSymbol: nil)
        }
        let overviewPanAvgMs = ((CFAbsoluteTimeGetCurrent() - tOvPan0) * 1000.0) / 10.0

        // Source zoom timing (cold + warm pan)
        let sampleFile = index.files.first(where: { $0.lines.count > 80 && !$0.symbols.isEmpty }) ?? index.files[0]
        let samplePos = atlasScene.position(of: sampleFile.path, graphSymbol: nil)!

        let tSrcCold0 = CFAbsoluteTimeGetCurrent()
        atlasScene.update(center: samplePos, scale: 1.0, viewport: viewport, graphSymbol: nil)
        let sourceColdMs = (CFAbsoluteTimeGetCurrent() - tSrcCold0) * 1000.0

        let tSrcWarm0 = CFAbsoluteTimeGetCurrent()
        for step in 0..<20 {
            let p = CGPoint(x: samplePos.x + CGFloat(step) * 15, y: samplePos.y - CGFloat(step) * 10)
            atlasScene.update(center: p, scale: 1.0, viewport: viewport, graphSymbol: nil)
        }
        let sourceWarmAvgMs = ((CFAbsoluteTimeGetCurrent() - tSrcWarm0) * 1000.0) / 20.0

        let atlasRoot = atlasScene.scene.rootNode.childNode(withName: "atlasRoot", recursively: false)!
        let stripsRoot = atlasRoot.childNode(withName: "atlasStrips", recursively: false)!

        print(String(
            format: "PERF workflows.json: init=%.1fms stripBatches=%d overview=%.2fms overviewPanAvg=%.2fms sourceCold=%.2fms sourceWarmAvg=%.2fms cacheNodes=%d cacheMB=%.1f",
            initMs,
            stripsRoot.childNodes.count,
            overviewMs,
            overviewPanAvgMs,
            sourceColdMs,
            sourceWarmAvgMs,
            atlasScene.cachedNodeCount,
            Double(atlasScene.cachedTextureBytes) / (1024.0 * 1024.0)
        ))

        // Performance & memory sanity assertions (debug build generous bounds; release is much faster)
        #expect(overviewPanAvgMs < 20.0)
        #expect(sourceWarmAvgMs < 20.0)
        #expect(atlasScene.cachedTextureBytes < 128 * 1024 * 1024)
    }
}
