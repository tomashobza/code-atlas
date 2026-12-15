import AppKit
import CoreGraphics
import SceneKit
import Testing
@testable import Atlas

@Suite("Semantic Declaration & Reference Hit Tests")
struct SemanticHitTestTests {
    private func makeCurrentIndex() -> AtlasIndex {
        AtlasIndex(
            files: [
                AtlasFile(
                    path: "src/types.ts",
                    lines: [
                        "export interface Config {",
                        "  retries: number;",
                        "}",
                    ],
                    symbols: [
                        AtlasSymbol(
                            id: "src/types.ts#Config",
                            name: "Config",
                            kind: "interface",
                            startLine: 1,
                            endLine: 3,
                            nameLine: 1,
                            nameColumn: 17,
                            nameEndColumn: 23
                        ),
                    ]
                ),
                AtlasFile(
                    path: "src/util.ts",
                    lines: [
                        "export function helper(cfg: Config) {",
                        "  return cfg.retries;",
                        "}",
                    ],
                    symbols: [
                        AtlasSymbol(
                            id: "src/util.ts#helper",
                            name: "helper",
                            kind: "function",
                            startLine: 1,
                            endLine: 3,
                            nameLine: 1,
                            nameColumn: 16,
                            nameEndColumn: 22
                        ),
                        AtlasSymbol(
                            id: "src/util.ts#helper.cfg",
                            name: "cfg",
                            kind: "param",
                            startLine: 1,
                            endLine: 1,
                            nameLine: 1,
                            nameColumn: 23,
                            nameEndColumn: 26
                        ),
                    ]
                ),
                AtlasFile(
                    path: "src/app.ts",
                    lines: [
                        "export function compute(input: Config) {",
                        "\tconst temp = 1;",
                        "\treturn helper(input);",
                        "}",
                    ],
                    symbols: [
                        AtlasSymbol(
                            id: "src/app.ts#compute",
                            name: "compute",
                            kind: "function",
                            startLine: 1,
                            endLine: 4,
                            nameLine: 1,
                            nameColumn: 16,
                            nameEndColumn: 23
                        ),
                        AtlasSymbol(
                            id: "src/app.ts#compute.input",
                            name: "input",
                            kind: "param",
                            startLine: 1,
                            endLine: 1,
                            nameLine: 1,
                            nameColumn: 24,
                            nameEndColumn: 29
                        ),
                    ]
                ),
            ],
            calls: [
                AtlasCall(
                    from: "src/app.ts#compute",
                    to: "src/util.ts#helper",
                    file: "src/app.ts",
                    line: 3,
                    column: 8,
                    endColumn: 14
                ),
            ],
            refs: [
                AtlasReference(
                    from: "src/util.ts#helper",
                    to: "src/types.ts#Config",
                    file: "src/util.ts",
                    line: 1,
                    column: 28,
                    endColumn: 34
                ),
                AtlasReference(
                    from: "src/util.ts#helper",
                    to: "src/util.ts#helper.cfg",
                    file: "src/util.ts",
                    line: 2,
                    column: 9,
                    endColumn: 12
                ),
                AtlasReference(
                    from: "src/app.ts#compute",
                    to: "src/types.ts#Config",
                    file: "src/app.ts",
                    line: 1,
                    column: 31,
                    endColumn: 37
                ),
                AtlasReference(
                    from: "src/app.ts#compute",
                    to: "src/util.ts#helper",
                    file: "src/app.ts",
                    line: 3,
                    column: 8,
                    endColumn: 14
                ),
                AtlasReference(
                    from: "src/app.ts#compute",
                    to: "src/app.ts#compute.input",
                    file: "src/app.ts",
                    line: 3,
                    column: 15,
                    endColumn: 20
                ),
            ]
        )
    }

    private func tokenCenter(
        in scene: AtlasScene,
        filePath: String,
        lineText: String,
        line: Int,
        utf16Start: Int,
        utf16End: Int
    ) -> CGPoint {
        let line1Pos = scene.sourcePosition(filePath: filePath, line: 1)!
        let headerProbe = CGPoint(x: line1Pos.x, y: line1Pos.y + CodeLayoutMetrics.lineHeight)
        let fileFrame = scene.hoverInfo(at: headerProbe)!.highlightWorldRect!
        let visStart = CodeLayoutMetrics.visualColumn(forUtf16Column: utf16Start, in: lineText)
        let visEnd = CodeLayoutMetrics.visualColumn(forUtf16Column: utf16End, in: lineText)
        let x = fileFrame.minX + CodeLayoutMetrics.codeLeftInset + (CGFloat(visStart + visEnd) * 0.5) * CodeLayoutMetrics.charWidth
        let topOfCode = fileFrame.maxY - CodeLayoutMetrics.fileHeaderHeight - CodeLayoutMetrics.filePadding
        let y = topOfCode - (CGFloat(line) - 0.5) * CodeLayoutMetrics.lineHeight
        return CGPoint(x: x, y: y)
    }

    @Test("Current index hits exact declaration and reference spans and falls through to file on body code")
    @MainActor
    func exactDeclarationAndReferenceHitTestsAndHover() {
        let index = makeCurrentIndex()
        let scene = AtlasScene(index: index)
        let appPos = scene.position(of: "src/app.ts")!
        scene.update(center: appPos, scale: 1.0, viewport: CGSize(width: 1180, height: 780))

        let line1 = "export function compute(input: Config) {"
        let line2 = "\tconst temp = 1;"
        let line3 = "\treturn helper(input);"

        // 1. Exact declaration name `compute` on line 1 col 16..23
        let computePt = tokenCenter(in: scene, filePath: "src/app.ts", lineText: line1, line: 1, utf16Start: 16, utf16End: 23)
        #expect(scene.hitTarget(at: computePt) == .symbol(id: "src/app.ts#compute"))
        let computeHover = scene.hoverInfo(at: computePt)
        #expect(computeHover?.target == .symbol(id: "src/app.ts#compute"))
        #expect(computeHover?.name == "compute")
        #expect(computeHover?.kind == "function")
        #expect(computeHover?.location == "src/app.ts:1–4")
        #expect(computeHover?.isClickable == true)
        if let rect = computeHover?.highlightWorldRect {
            #expect(abs(rect.height - CodeLayoutMetrics.lineHeight) < 0.5)
        } else {
            Issue.record("Expected tight highlightWorldRect for declaration name")
        }

        // 2. Exact param declaration `input` on line 1 col 24..29
        let paramPt = tokenCenter(in: scene, filePath: "src/app.ts", lineText: line1, line: 1, utf16Start: 24, utf16End: 29)
        #expect(scene.hitTarget(at: paramPt) == .symbol(id: "src/app.ts#compute.input"))
        #expect(scene.hoverInfo(at: paramPt)?.kind == "param")

        // 3. Exact type reference `Config` on line 1 col 31..37 -> returns .symbol
        let typeRefPt = tokenCenter(in: scene, filePath: "src/app.ts", lineText: line1, line: 1, utf16Start: 31, utf16End: 37)
        #expect(scene.hitTarget(at: typeRefPt) == .symbol(id: "src/types.ts#Config"))
        let typeRefHover = scene.hoverInfo(at: typeRefPt)
        #expect(typeRefHover?.target == .symbol(id: "src/types.ts#Config"))
        #expect(typeRefHover?.name == "Config")
        #expect(typeRefHover?.kind == "ref · interface")
        #expect(typeRefHover?.location == "src/types.ts:1")
        #expect(typeRefHover?.isClickable == true)

        // 4. Exact call reference `helper` on tab-indented line 3 col 8..14 -> returns .symbol (not .callSite)
        let callRefPt = tokenCenter(in: scene, filePath: "src/app.ts", lineText: line3, line: 3, utf16Start: 8, utf16End: 14)
        #expect(scene.hitTarget(at: callRefPt) == .symbol(id: "src/util.ts#helper"))
        let callRefHover = scene.hoverInfo(at: callRefPt)
        #expect(callRefHover?.target == .symbol(id: "src/util.ts#helper"))
        #expect(callRefHover?.name == "helper")
        #expect(callRefHover?.kind == "call · function")
        #expect(callRefHover?.location == "src/util.ts:1")
        #expect(callRefHover?.isClickable == true)

        // 5. Exact variable reference `input` on line 3 col 15..20 -> returns .symbol
        let varRefPt = tokenCenter(in: scene, filePath: "src/app.ts", lineText: line3, line: 3, utf16Start: 15, utf16End: 20)
        #expect(scene.hitTarget(at: varRefPt) == .symbol(id: "src/app.ts#compute.input"))
        #expect(scene.hoverInfo(at: varRefPt)?.kind == "ref · param")

        // 6. Non-token code inside function body (`export` keyword on line 1, `const temp = 1;` on line 2) falls through to .file
        let keywordPt = tokenCenter(in: scene, filePath: "src/app.ts", lineText: line1, line: 1, utf16Start: 0, utf16End: 6)
        #expect(scene.hitTarget(at: keywordPt) == .file(path: "src/app.ts"))
        let bodyPt = tokenCenter(in: scene, filePath: "src/app.ts", lineText: line2, line: 2, utf16Start: 1, utf16End: 12)
        #expect(scene.hitTarget(at: bodyPt) == .file(path: "src/app.ts"))
    }

    @Test("Clicking a call reference in current index opens Viewer symbol focus instead of jumping directly")
    @MainActor
    func currentIndexCallReferenceClickOpensViewerFocus() {
        let index = makeCurrentIndex()
        let refScene = AtlasScene(index: index)
        let appPos = refScene.position(of: "src/app.ts")!
        refScene.update(center: appPos, scale: 1.0, viewport: CGSize(width: 1180, height: 780))

        let callRefPt = tokenCenter(
            in: refScene,
            filePath: "src/app.ts",
            lineText: "\treturn helper(input);",
            line: 3,
            utf16Start: 8,
            utf16End: 14
        )

        let viewer = Viewer(index: index)
        viewer.frame = NSRect(x: 0, y: 0, width: 1180, height: 780)
        viewer.layoutSubtreeIfNeeded()

        let projected = viewer.scnView.projectPoint(SCNVector3(Double(callRefPt.x), Double(callRefPt.y), 0.0))
        viewer.handleClick(at: CGPoint(x: CGFloat(projected.x), y: CGFloat(projected.y)))

        #expect(viewer.focusedGraphSymbol == "src/util.ts#helper")
        #expect(viewer.isShowingSymbolGraph == true)
    }

    @Test("Legacy index without refs retains callSite and full symbol body hit behavior")
    @MainActor
    func legacyIndexRetainsOldBehavior() {
        let legacyIndex = AtlasIndex(
            files: [
                AtlasFile(
                    path: "src/legacy.ts",
                    lines: [
                        "export function outer() {",
                        "  const x = 1;",
                        "  return inner();",
                        "}",
                        "export function inner() {",
                        "  return 2;",
                        "}",
                    ],
                    symbols: [
                        AtlasSymbol(id: "src/legacy.ts#outer", name: "outer", kind: "function", startLine: 1, endLine: 4),
                        AtlasSymbol(id: "src/legacy.ts#inner", name: "inner", kind: "function", startLine: 5, endLine: 7),
                    ]
                ),
            ],
            calls: [
                AtlasCall(from: "src/legacy.ts#outer", to: "src/legacy.ts#inner", file: "src/legacy.ts", line: 3, column: 9, endColumn: 14),
            ]
        )

        let scene = AtlasScene(index: legacyIndex)
        let outerPos = scene.position(of: "src/legacy.ts#outer")!
        scene.update(center: outerPos, scale: 1.0, viewport: CGSize(width: 1180, height: 780))

        // Body line (line 2) still hits enclosing symbol in legacy mode
        let bodyPt = tokenCenter(in: scene, filePath: "src/legacy.ts", lineText: "  const x = 1;", line: 2, utf16Start: 2, utf16End: 10)
        #expect(scene.hitTarget(at: bodyPt) == .symbol(id: "src/legacy.ts#outer"))
        #expect(scene.hoverInfo(at: bodyPt)?.hint == "Click to open call graph")

        // Call site still returns .callSite in legacy mode
        let callPt = tokenCenter(in: scene, filePath: "src/legacy.ts", lineText: "  return inner();", line: 3, utf16Start: 9, utf16End: 14)
        #expect(scene.hitTarget(at: callPt) == .callSite(targetID: "src/legacy.ts#inner"))
        #expect(scene.hoverInfo(at: callPt)?.hint == "Click to jump to definition")
    }

    @Test("position(of:) lands on exact source line for reference site IDs")
    @MainActor
    func positionOfReferenceSiteLandsAtSourceLine() {
        let index = makeCurrentIndex()
        let scene = AtlasScene(index: index)

        // Verify sourcePosition computes exact line Y spacing
        let line1Pos = scene.sourcePosition(filePath: "src/app.ts", line: 1)!
        let line3Pos = scene.sourcePosition(filePath: "src/app.ts", line: 3)!
        #expect(abs((line1Pos.y - line3Pos.y) - 2 * CodeLayoutMetrics.lineHeight) < 0.01)

        // Verify reference site nodes returned by SymbolNeighborhood resolve via position(of:) and hoverInfo
        let graphIndex = SymbolGraphIndex(index: index)
        let neighborhood = scene.symbolNeighborhood(for: "src/types.ts#Config")
        #expect(neighborhood != nil)
        if let neighborhood {
            let refSiteNodes = neighborhood.nodes.filter { graphIndex.referenceLocation(for: $0.id) != nil }
            #expect(!refSiteNodes.isEmpty, "Expected at least one reference site node in neighborhood")
            for node in refSiteNodes {
                let loc = graphIndex.referenceLocation(for: node.id)!
                let expected = scene.sourcePosition(filePath: loc.file, line: loc.line)
                let actual = scene.position(of: node.id)
                #expect(actual != nil)
                #expect(expected != nil)
                if let actual, let expected {
                    #expect(abs(actual.x - expected.x) < 0.01)
                    #expect(abs(actual.y - expected.y) < 0.01)
                }

                let graphPos = scene.position(of: node.id, graphSymbol: "src/types.ts#Config")!
                let hover = scene.hoverInfo(at: graphPos, graphSymbol: "src/types.ts#Config")
                #expect(hover?.target == .graphNode(id: node.id))
                #expect(hover?.location == "\(loc.file):\(loc.line)")
                #expect(hover?.isClickable == true)
            }
        }
    }

    @Test("Hit testing with tens of thousands of refs stays O(1) per lookup")
    @MainActor
    func largeRefIndexHitTestPerformance() {
        let lineCount = 200
        let lines = (1...lineCount).map { "const v\($0) = target();" }
        var refs: [AtlasReference] = []
        refs.reserveCapacity(40_000)
        var files: [AtlasFile] = [
            AtlasFile(
                path: "src/target.ts",
                lines: ["export function target() { return 1; }"],
                symbols: [
                    AtlasSymbol(
                        id: "src/target.ts#target",
                        name: "target",
                        kind: "function",
                        startLine: 1,
                        endLine: 1,
                        nameLine: 1,
                        nameColumn: 16,
                        nameEndColumn: 22
                    ),
                ]
            ),
        ]
        for f in 0..<200 {
            let path = "src/f\(f).ts"
            files.append(AtlasFile(path: path, lines: lines, symbols: []))
            for l in 1...lineCount {
                refs.append(AtlasReference(from: nil, to: "src/target.ts#target", file: path, line: l, column: 13, endColumn: 19))
            }
        }

        let scene = AtlasScene(index: AtlasIndex(files: files, calls: [], refs: refs))
        let f0Pos = scene.position(of: "src/f0.ts")!
        scene.update(center: f0Pos, scale: 1.0, viewport: CGSize(width: 1180, height: 780))
        let probe = tokenCenter(in: scene, filePath: "src/f0.ts", lineText: "const v1 = target();", line: 1, utf16Start: 13, utf16End: 19)

        let start = CFAbsoluteTimeGetCurrent()
        for _ in 0..<1000 {
            #expect(scene.hitTarget(at: probe) == .symbol(id: "src/target.ts#target"))
        }
        let elapsed = CFAbsoluteTimeGetCurrent() - start
        #expect(elapsed < 1.0, "1000 hit tests on 40k refs took \(elapsed)s (expected O(1) lookup)")
    }
}
