import CoreGraphics
import Testing
@testable import Atlas

@Suite("SymbolGraph Source Block & Variable Layout Tests")
struct SymbolGraphSourceBlockTests {
    @Test("Focus declaration captures complete multiline body with untrimmed indentation and bounds huge declarations")
    func focusMultilineDeclarationAndCap() {
        let smallLines = [
            "// leading doc",
            "export function computeTotal(items: number[]) {",
            "  let sum = 0;",
            "\tfor (const item of items) {",
            "\t\tsum += item;",
            "\t}",
            "  return sum;",
            "}",
        ]

        var hugeLines = ["export class HugeService {"]
        for i in 1...40 {
            hugeLines.append("  field\(i): number = \(i);")
        }
        hugeLines.append("}")

        let index = AtlasIndex(
            files: [
                AtlasFile(
                    path: "src/math.ts",
                    lines: smallLines,
                    symbols: [
                        AtlasSymbol(
                            id: "src/math.ts#computeTotal",
                            name: "computeTotal",
                            kind: "function",
                            startLine: 1,
                            endLine: smallLines.count,
                            nameLine: 2,
                            nameColumn: 16,
                            nameEndColumn: 28
                        )
                    ]
                ),
                AtlasFile(
                    path: "src/huge.ts",
                    lines: hugeLines,
                    symbols: [
                        AtlasSymbol(
                            id: "src/huge.ts#HugeService",
                            name: "HugeService",
                            kind: "class",
                            startLine: 1,
                            endLine: hugeLines.count,
                            nameLine: 1
                        )
                    ]
                ),
            ],
            calls: [],
            refs: []
        )

        let graph = SymbolGraphIndex(index: index)

        let smallNeighborhood = graph.neighborhood(for: "src/math.ts#computeTotal")!
        let smallFocus = smallNeighborhood.nodes[0]
        let smallBlock = smallFocus.sourceBlock
        #expect(smallBlock != nil)
        #expect(smallBlock?.file == "src/math.ts")
        #expect(smallBlock?.firstLine == 1)
        #expect(smallBlock?.lastLine == smallLines.count)
        #expect(smallBlock?.highlightLine == 2)
        #expect(smallBlock?.lines == smallLines)
        // Verify leading spaces and tabs are preserved verbatim
        #expect(smallBlock?.lines[2] == "  let sum = 0;")
        #expect(smallBlock?.lines[4] == "\t\tsum += item;")

        // Long declarations open as a context window and show whole once expanded.
        let foldedHuge = graph.neighborhood(for: "src/huge.ts#HugeService")!.nodes[0]
        #expect(foldedHuge.sourceBlock?.lines.count == SymbolGraphIndex.collapsedFocusLines)
        #expect(foldedHuge.fold == .collapsed(hidden: 42 - SymbolGraphIndex.collapsedFocusLines))
        let hugeNeighborhood = graph.neighborhood(for: "src/huge.ts#HugeService", expanded: ["src/huge.ts#HugeService"])!
        #expect(hugeNeighborhood.nodes[0].fold == .expanded)
        let hugeFocus = hugeNeighborhood.nodes[0]
        let hugeBlock = hugeFocus.sourceBlock
        #expect(hugeBlock != nil)
        #expect(hugeBlock?.firstLine == 1)
        #expect(hugeBlock?.lines.count == 42) // the whole declaration, not a window
        #expect(hugeBlock?.highlightLine == 1)
        #expect(hugeFocus.frame.height > smallFocus.frame.height)
    }

    @Test("Reference sites keep small enclosing blocks complete and bound huge blocks around the reference line")
    func referenceEnclosingBlocksSmallAndHuge() {
        let smallCallerLines = [
            "export function smallCaller(x: number) {",
            "  const prepared = x + 1;",
            "  return target(prepared);",
            "}",
        ]

        var hugeCallerLines = ["export function hugeCaller() {"]
        for i in 1...50 {
            if i == 25 {
                hugeCallerLines.append("  const mid = target(25);")
            } else if i == 49 {
                hugeCallerLines.append("  const tail = target(49);")
            } else {
                hugeCallerLines.append("  const v\(i) = \(i);")
            }
        }
        hugeCallerLines.append("}")

        let index = AtlasIndex(
            files: [
                AtlasFile(
                    path: "src/target.ts",
                    lines: ["export function target(n: number) {", "  return n * 2;", "}"],
                    symbols: [AtlasSymbol(id: "src/target.ts#target", name: "target", kind: "function", startLine: 1, endLine: 3, nameLine: 1)]
                ),
                AtlasFile(
                    path: "src/small.ts",
                    lines: smallCallerLines,
                    symbols: [AtlasSymbol(id: "src/small.ts#smallCaller", name: "smallCaller", kind: "function", startLine: 1, endLine: smallCallerLines.count, nameLine: 1)]
                ),
                AtlasFile(
                    path: "src/huge.ts",
                    lines: hugeCallerLines,
                    symbols: [AtlasSymbol(id: "src/huge.ts#hugeCaller", name: "hugeCaller", kind: "function", startLine: 1, endLine: hugeCallerLines.count, nameLine: 1)]
                ),
            ],
            calls: [],
            refs: [
                AtlasReference(from: "src/small.ts#smallCaller", to: "src/target.ts#target", file: "src/small.ts", line: 3, column: 9, endColumn: 15),
                AtlasReference(from: "src/huge.ts#hugeCaller", to: "src/target.ts#target", file: "src/huge.ts", line: 26, column: 14, endColumn: 20),
                AtlasReference(from: "src/huge.ts#hugeCaller", to: "src/target.ts#target", file: "src/huge.ts", line: 50, column: 15, endColumn: 21),
            ]
        )

        let graph = SymbolGraphIndex(index: index)
        let neighborhood = graph.neighborhood(for: "src/target.ts#target")!
        let sites = Array(neighborhood.nodes.dropFirst())
        // Both uses inside hugeCaller share its block.
        #expect(sites.count == 2)

        let smallSite = sites.first { $0.filePath == "src/small.ts" }!
        let smallBlock = smallSite.sourceBlock!
        #expect(smallBlock.firstLine == 1)
        #expect(smallBlock.lastLine == 4)
        #expect(smallBlock.highlightLine == 3)
        #expect(smallBlock.lines == smallCallerLines)

        let foldedSite = sites.first { $0.filePath == "src/huge.ts" }!
        #expect(foldedSite.sourceBlock?.lines.count == SymbolGraphIndex.collapsedSiteLines)
        #expect(foldedSite.sourceBlock?.extraHighlightLines == [])
        let hugeMidSite = graph.neighborhood(for: "src/target.ts#target", expanded: [foldedSite.id])!
            .nodes.first { $0.id == foldedSite.id }!
        let hugeMidBlock = hugeMidSite.sourceBlock!
        #expect(hugeMidBlock.lines == hugeCallerLines)
        #expect(hugeMidBlock.extraHighlightLines == [50])
        #expect(hugeMidBlock.firstLine >= 1 && hugeMidBlock.lastLine <= hugeCallerLines.count)
        #expect(hugeMidBlock.highlightLine == 26)
        #expect(hugeMidBlock.firstLine <= 26 && 26 <= hugeMidBlock.lastLine)
        #expect(hugeMidBlock.lines[26 - hugeMidBlock.firstLine] == "  const mid = target(25);")

        #expect(hugeMidBlock.lines[50 - hugeMidBlock.firstLine] == "  const tail = target(49);")

        // Larger bounded block produces a taller frame than the 4-line small block
        #expect(hugeMidSite.frame.height > smallSite.frame.height)
    }

    @Test("Top-level references use nearest sensible scope without leaking adjacent unrelated tests")
    func topLevelScopeIsolationFromAdjacentTests() {
        let testFileLines = [
            "import { target } from './target';",
            "",
            "test('unrelated A', () => {",
            "  const a = 1;",
            "  expect(a).toBe(1);",
            "});",
            "",
            "test('relevant B', () => {",
            "  const input = 42;",
            "  const out = target(input);",
            "  expect(out).toBe(84);",
            "});",
            "",
            "test('unrelated C', () => {",
            "  const c = 3;",
            "});",
            "const setupVal = 7;",
            "const topUse = target(setupVal);",
            "const afterVal = topUse + 1;",
            "test('unrelated D', () => {",
            "  const d = 4;",
            "});",
        ]

        let index = AtlasIndex(
            files: [
                AtlasFile(
                    path: "src/target.ts",
                    lines: ["export function target(n: number) { return n * 2; }"],
                    symbols: [AtlasSymbol(id: "src/target.ts#target", name: "target", kind: "function", startLine: 1, endLine: 1)]
                ),
                AtlasFile(
                    path: "src/target.test.ts",
                    lines: testFileLines,
                    symbols: []
                ),
            ],
            calls: [],
            refs: [
                AtlasReference(from: nil, to: "src/target.ts#target", file: "src/target.test.ts", line: 1, column: 9, endColumn: 15),
                AtlasReference(from: nil, to: "src/target.ts#target", file: "src/target.test.ts", line: 10, column: 14, endColumn: 20),
                AtlasReference(from: nil, to: "src/target.ts#target", file: "src/target.test.ts", line: 18, column: 15, endColumn: 21),
            ]
        )

        let graph = SymbolGraphIndex(index: index)
        let neighborhood = graph.neighborhood(for: "src/target.ts#target")!
        let sites = Array(neighborhood.nodes.dropFirst())

        // 1. Test callback scope captures only 'relevant B' (lines 8...12), never 'unrelated A' or 'unrelated C'
        let testSite = sites.first { $0.line == 10 }!
        let testBlock = testSite.sourceBlock!
        #expect(testBlock.firstLine == 8)
        #expect(testBlock.lastLine == 12)
        #expect(testBlock.highlightLine == 10)
        let testJoined = testBlock.lines.joined(separator: "\n")
        #expect(testJoined.contains("relevant B"))
        #expect(!testJoined.contains("unrelated A"))
        #expect(!testJoined.contains("unrelated C"))

        // 2. Top-level statement captures contiguous contextual lines (17...19) without crossing into adjacent tests
        let stmtSite = sites.first { $0.line == 18 }!
        let stmtBlock = stmtSite.sourceBlock!
        #expect(stmtBlock.firstLine == 17)
        #expect(stmtBlock.lastLine == 19)
        #expect(stmtBlock.highlightLine == 18)
        let stmtJoined = stmtBlock.lines.joined(separator: "\n")
        #expect(stmtJoined.contains("const topUse = target(setupVal);"))
        #expect(!stmtJoined.contains("unrelated C"))
        #expect(!stmtJoined.contains("unrelated D"))

        // 3. Import line stays focused on line 1
        let importSite = sites.first { $0.line == 1 }!
        let importBlock = importSite.sourceBlock!
        #expect(importBlock.firstLine == 1)
        #expect(importBlock.lastLine == 1)
        #expect(importBlock.highlightLine == 1)
    }

    @Test("12-site cap with variable content sizes produces non-overlapping frames with whitespace and width constraints")
    func twelveSitesNonOverlappingVariableLayout() {
        var files: [AtlasFile] = [
            AtlasFile(
                path: "src/core.ts",
                lines: [
                    "export function target(a: number, b: number) {",
                    "  const scaled = a * 10;",
                    "  return scaled + b;",
                    "}",
                ],
                symbols: [AtlasSymbol(id: "src/core.ts#target", name: "target", kind: "function", startLine: 1, endLine: 4, nameLine: 1)]
            )
        ]
        var refs: [AtlasReference] = []

        // Create 18 distinct files with varied heights (1 to 30 lines) and widths (short to 130+ chars)
        for i in 0..<18 {
            let path = String(format: "src/site_%02d.ts", i)
            let bodyLinesCount = (i % 3 == 0) ? 1 : ((i % 3 == 1) ? 8 : 28)
            var lines: [String] = []
            if bodyLinesCount == 1 {
                lines.append("export function use\(i)() { return target(\(i), 1); }")
            } else {
                lines.append("export function use\(i)(input: number) {")
                let longSuffix = (i % 2 == 0) ? String(repeating: "x", count: 110) : "short"
                for k in 1..<bodyLinesCount {
                    if k == bodyLinesCount / 2 {
                        lines.append("  const res = target(input, \(k)); // \(longSuffix)")
                    } else {
                        lines.append("  const step\(k) = input + \(k);")
                    }
                }
                lines.append("}")
            }
            let refLine = (bodyLinesCount == 1) ? 1 : (bodyLinesCount / 2 + 1)
            files.append(AtlasFile(
                path: path,
                lines: lines,
                symbols: [AtlasSymbol(id: "\(path)#use\(i)", name: "use\(i)", kind: "function", startLine: 1, endLine: lines.count, nameLine: 1)]
            ))
            refs.append(AtlasReference(from: "\(path)#use\(i)", to: "src/core.ts#target", file: path, line: refLine, column: 14, endColumn: 20))
        }

        let graph = SymbolGraphIndex(index: AtlasIndex(files: files, calls: [], refs: refs))
        let neighborhood = graph.neighborhood(for: "src/core.ts#target")!

        // Cap enforced at 12 reference sites + 1 focus
        #expect(neighborhood.totalReferenceCount == 18)
        #expect(neighborhood.nodes.count == 1 + SymbolGraphIndex.maxReferenceSites)
        #expect(neighborhood.edges.count == SymbolGraphIndex.maxReferenceSites)
        #expect(neighborhood.nodes[0].subtitle == "12 of 18 refs")

        let focus = neighborhood.nodes[0]
        #expect(focus.frame.width >= 360 && focus.frame.width <= 1240)

        // Every node has valid sourceBlock within line bounds and width constraints
        for node in neighborhood.nodes {
            let block = node.sourceBlock!
            #expect(!block.lines.isEmpty)
            #expect(block.firstLine >= 1)
            #expect(block.highlightLine >= block.firstLine && block.highlightLine <= block.lastLine)
            #expect(neighborhood.bounds.contains(node.frame))
            #expect(neighborhood.nodeID(at: CGPoint(x: node.frame.midX, y: node.frame.midY)) == node.id)

            if node.role != .focus {
                #expect(block.lines.count <= SymbolGraphIndex.maxReferenceBlockLines)
                #expect(node.frame.width >= 320 && node.frame.width <= 1240)
                #expect(node.frame.maxX < focus.frame.minX)
            }
        }

        // Pairwise non-overlap across all 13 nodes (with positive clearance)
        for i in 0..<neighborhood.nodes.count {
            for j in (i + 1)..<neighborhood.nodes.count {
                let a = neighborhood.nodes[i].frame
                let b = neighborhood.nodes[j].frame
                #expect(!a.intersects(b), "Nodes \(neighborhood.nodes[i].id) and \(neighborhood.nodes[j].id) overlap: \(a) vs \(b)")
            }
        }

        // Variable sizing: heights and widths actually vary across sites with different content
        let siteHeights = Set(neighborhood.nodes.dropFirst().map { Int($0.frame.height.rounded()) })
        let siteWidths = Set(neighborhood.nodes.dropFirst().map { Int($0.frame.width.rounded()) })
        #expect(siteHeights.count >= 2)
        #expect(siteWidths.count >= 2)
    }

    @Test("External and missing-source nodes use compact secondary path while legacy call graphs attach source blocks")
    func externalFallbackAndLegacySourceBlocks() {
        let index = AtlasIndex(
            files: [
                AtlasFile(
                    path: "src/app.ts",
                    lines: [
                        "export function caller() {",
                        "  const x = 1;",
                        "  return mid(x);",
                        "}",
                        "export function mid(x: number) {",
                        "  return localCallee(x) + externalFn(x);",
                        "}",
                        "export function localCallee(x: number) {",
                        "  return x + 1;",
                        "}",
                    ],
                    symbols: [
                        AtlasSymbol(id: "src/app.ts#caller", name: "caller", kind: "function", startLine: 1, endLine: 4, nameLine: 1),
                        AtlasSymbol(id: "src/app.ts#mid", name: "mid", kind: "function", startLine: 5, endLine: 7, nameLine: 5),
                        AtlasSymbol(id: "src/app.ts#localCallee", name: "localCallee", kind: "function", startLine: 8, endLine: 10, nameLine: 8),
                    ]
                )
            ],
            calls: [
                AtlasCall(from: "src/app.ts#caller", to: "src/app.ts#mid", file: "src/app.ts", line: 3, column: 9, endColumn: 12),
                AtlasCall(from: "src/app.ts#mid", to: "src/app.ts#localCallee", file: "src/app.ts", line: 6, column: 9, endColumn: 20),
                AtlasCall(from: "src/app.ts#mid", to: "external::externalFn", file: "src/app.ts", line: 6, column: 26, endColumn: 36),
            ],
            refs: nil
        )

        let graph = SymbolGraphIndex(index: index)
        let neighborhood = graph.neighborhood(for: "src/app.ts#mid")!

        let focus = neighborhood.nodes.first { $0.id == "src/app.ts#mid" }!
        #expect(focus.sourceBlock?.firstLine == 5)
        #expect(focus.sourceBlock?.lastLine == 7)
        #expect(focus.sourceBlock?.highlightLine == 5)

        let caller = neighborhood.nodes.first { $0.id == "src/app.ts#caller" }!
        #expect(caller.sourceBlock?.firstLine == 1)
        #expect(caller.sourceBlock?.lastLine == 4)
        #expect(caller.sourceBlock?.highlightLine == 3) // highlights exact call line

        let localCallee = neighborhood.nodes.first { $0.id == "src/app.ts#localCallee" }!
        #expect(localCallee.sourceBlock?.firstLine == 8)
        #expect(localCallee.sourceBlock?.lastLine == 10)
        #expect(localCallee.sourceBlock?.highlightLine == 8)

        // Truly external symbol has no sourceBlock and uses compact fallback frame
        let external = neighborhood.nodes.first { $0.id == "external::externalFn" }!
        #expect(external.sourceBlock == nil)
        #expect(external.frame.width < localCallee.frame.width)
        #expect(external.frame.height < localCallee.frame.height)

        // No overlapping frames in legacy layout
        for i in 0..<neighborhood.nodes.count {
            for j in (i + 1)..<neighborhood.nodes.count {
                #expect(!neighborhood.nodes[i].frame.intersects(neighborhood.nodes[j].frame))
            }
        }
    }
}
