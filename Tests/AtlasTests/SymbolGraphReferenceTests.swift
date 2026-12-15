import AppKit
import CoreGraphics
import Testing
@testable import Atlas

@Suite("SymbolGraph Reference Neighborhood Tests")
struct SymbolGraphReferenceTests {
    @Test("Legacy index (refs == nil) preserves calls graph and returns nil for referenceLocation")
    func legacyIndexPreservesCallsGraph() {
        let index = AtlasIndex(
            files: [
                AtlasFile(
                    path: "src/app.ts",
                    lines: [
                        "export function caller() { return mid(); }",
                        "export function mid() { return callee(); }",
                        "export function callee() { return 1; }",
                    ],
                    symbols: [
                        AtlasSymbol(id: "src/app.ts#caller", name: "caller", kind: "function", startLine: 1, endLine: 1),
                        AtlasSymbol(id: "src/app.ts#mid", name: "mid", kind: "function", startLine: 2, endLine: 2),
                        AtlasSymbol(id: "src/app.ts#callee", name: "callee", kind: "function", startLine: 3, endLine: 3),
                    ]
                )
            ],
            calls: [
                AtlasCall(from: "src/app.ts#caller", to: "src/app.ts#mid", file: "src/app.ts", line: 1, column: 34, endColumn: 37),
                AtlasCall(from: "src/app.ts#mid", to: "src/app.ts#callee", file: "src/app.ts", line: 2, column: 31, endColumn: 37),
            ],
            refs: nil
        )

        let graph = SymbolGraphIndex(index: index)
        let neighborhood = graph.neighborhood(for: "src/app.ts#mid")!
        #expect(neighborhood.totalReferenceCount == nil)
        #expect(Set(neighborhood.nodes.map(\.id)) == ["src/app.ts#caller", "src/app.ts#mid", "src/app.ts#callee"])
        #expect(neighborhood.edges.count == 2)
        #expect(graph.referenceLocation(for: "src/app.ts#caller") == nil)
        #expect(graph.referenceLocation(for: "ref-site:0") == nil)
    }

    @Test("Reference index builds per-site nodes including top-level, exact excerpts, and deterministic synthetic IDs")
    func referenceNeighborhoodPerSiteIncludingTopLevel() {
        let index = AtlasIndex(
            files: [
                AtlasFile(
                    path: "src/a.ts",
                    lines: [
                        "// doc comment",
                        "export function helper(x: number) {",
                        "  return x > 0 ? helper(x - 1) : 0;",
                        "}",
                    ],
                    symbols: [
                        AtlasSymbol(
                            id: "src/a.ts#helper",
                            name: "helper",
                            kind: "function",
                            startLine: 1,
                            endLine: 4,
                            nameLine: 2,
                            nameColumn: 16,
                            nameEndColumn: 22
                        )
                    ]
                ),
                AtlasFile(
                    path: "src/b.ts",
                    lines: [
                        "import { helper } from './a';",
                        "export const boot = helper(1);",
                        "export function run() {",
                        "  return helper(2) + helper(3);",
                        "}",
                    ],
                    symbols: [
                        AtlasSymbol(id: "src/b.ts#run", name: "run", kind: "function", startLine: 3, endLine: 5, nameLine: 3)
                    ]
                ),
            ],
            calls: [
                AtlasCall(from: "src/b.ts#run", to: "src/a.ts#helper", file: "src/b.ts", line: 4, column: 9, endColumn: 15),
            ],
            refs: [
                AtlasReference(from: nil, to: "src/a.ts#helper", file: "src/b.ts", line: 1, column: 9, endColumn: 15),
                AtlasReference(from: nil, to: "src/a.ts#helper", file: "src/b.ts", line: 2, column: 20, endColumn: 26),
                AtlasReference(from: "src/b.ts#run", to: "src/a.ts#helper", file: "src/b.ts", line: 4, column: 9, endColumn: 15),
                AtlasReference(from: "src/b.ts#run", to: "src/a.ts#helper", file: "src/b.ts", line: 4, column: 21, endColumn: 27),
                AtlasReference(from: "src/a.ts#helper", to: "src/a.ts#helper", file: "src/a.ts", line: 3, column: 17, endColumn: 23),
            ]
        )

        let graph1 = SymbolGraphIndex(index: index)
        let graph2 = SymbolGraphIndex(index: index)
        let n1 = graph1.neighborhood(for: "src/a.ts#helper")!
        let n2 = graph2.neighborhood(for: "src/a.ts#helper")!

        // Deterministic node IDs across separate SymbolGraphIndex instances
        #expect(n1.nodes.map(\.id) == n2.nodes.map(\.id))
        #expect(n1.totalReferenceCount == 5)
        // 1 focus + 4 blocks: the two uses on line 4 of run() share its block
        #expect(n1.nodes.count == 5)
        #expect(n1.edges.count == 4)

        let focus = n1.nodes[0]
        #expect(focus.role == .focus)
        #expect(focus.id == "src/a.ts#helper")
        #expect(focus.line == 2) // uses nameLine over startLine
        #expect(focus.excerpt == "export function helper(x: number) {")
        #expect(focus.subtitle == "5 refs")
        #expect(graph1.referenceLocation(for: focus.id) == nil)

        let sites = Array(n1.nodes.dropFirst())
        #expect(Set(sites.map(\.id)).count == 4)
        #expect(sites.allSatisfy { $0.role == .incoming })

        // Every synthetic site ID resolves to exact (file, line) and hits in neighborhood
        var resolvedLocations: [(String, Int)] = []
        for site in sites {
            let loc = graph1.referenceLocation(for: site.id)
            #expect(loc != nil)
            if let loc {
                resolvedLocations.append((loc.file, loc.line))
            }
            #expect(n1.nodeID(at: CGPoint(x: site.frame.midX, y: site.frame.midY)) == site.id)
            #expect(site.excerpt != nil && !(site.excerpt?.isEmpty ?? true))
        }

        // Includes top-level sites (lines 1 and 2 in src/b.ts) and both same-line sites on line 4
        #expect(resolvedLocations.contains { $0 == ("src/b.ts", 1) })
        #expect(resolvedLocations.contains { $0 == ("src/b.ts", 2) })
        #expect(resolvedLocations.filter { $0 == ("src/b.ts", 4) }.count == 1)
        #expect(resolvedLocations.contains { $0 == ("src/a.ts", 3) })

        let topLevelSites = sites.filter { $0.badgeText == "top-level" }
        #expect(topLevelSites.count == 2)
        #expect(topLevelSites.contains { $0.excerpt == "export const boot = helper(1);" })
        #expect(topLevelSites.contains { $0.excerpt == "import { helper } from './a';" })

        // Invalid / out-of-range synthetic IDs return nil cleanly
        #expect(graph1.referenceLocation(for: "") == nil)
        #expect(graph1.referenceLocation(for: "ref-site:") == nil)
        #expect(graph1.referenceLocation(for: "ref-site:abc") == nil)
        #expect(graph1.referenceLocation(for: "ref-site:-1") == nil)
        #expect(graph1.referenceLocation(for: "ref-site:999") == nil)
    }

    @Test("Reference neighborhood ranks non-imports ahead of imports, diversifies files, and caps at 12 with total display")
    func rankingCappingAndTotalDisplay() {
        var files: [AtlasFile] = [
            AtlasFile(
                path: "src/core.ts",
                lines: ["export function target() { return 1; }"],
                symbols: [AtlasSymbol(id: "src/core.ts#target", name: "target", kind: "function", startLine: 1, endLine: 1)]
            )
        ]
        var refs: [AtlasReference] = []

        // 5 import-only files (should rank below real usages)
        for i in 0..<5 {
            let path = "src/imp\(i).ts"
            files.append(AtlasFile(path: path, lines: ["import { target } from './core';"], symbols: []))
            refs.append(AtlasReference(from: nil, to: "src/core.ts#target", file: path, line: 1, column: 9, endColumn: 15))
        }

        // 1 noisy file with 15 calls
        var noisyLines = ["export function noisy() {"]
        for i in 1...15 {
            noisyLines.append("  target(\(i));")
            refs.append(AtlasReference(from: "src/noisy.ts#noisy", to: "src/core.ts#target", file: "src/noisy.ts", line: i + 1, column: 2, endColumn: 8))
        }
        noisyLines.append("}")
        files.append(AtlasFile(
            path: "src/noisy.ts",
            lines: noisyLines,
            symbols: [AtlasSymbol(id: "src/noisy.ts#noisy", name: "noisy", kind: "function", startLine: 1, endLine: noisyLines.count)]
        ))

        // 3 distinct caller files with 1 call each (all 3 must appear in top 12 due to file diversification)
        for i in 0..<3 {
            let path = "src/user\(i).ts"
            files.append(AtlasFile(
                path: path,
                lines: ["export function use\(i)() { return target(); }"],
                symbols: [AtlasSymbol(id: "\(path)#use\(i)", name: "use\(i)", kind: "function", startLine: 1, endLine: 1)]
            ))
            refs.append(AtlasReference(from: "\(path)#use\(i)", to: "src/core.ts#target", file: path, line: 1, column: 33, endColumn: 39))
        }

        let index = AtlasIndex(files: files, calls: [], refs: refs)
        let graph = SymbolGraphIndex(index: index)
        let neighborhood = graph.neighborhood(for: "src/core.ts#target")!

        #expect(neighborhood.totalReferenceCount == 23)
        // The 15 calls inside noisy() share one block, so every reference fits: 1 noisy + 3 users + 5 imports.
        #expect(neighborhood.nodes.count == 1 + 9)
        #expect(neighborhood.edges.count == 9)
        #expect(neighborhood.nodes[0].subtitle == "23 refs")
        let foldedNoisy = neighborhood.nodes.first { $0.filePath == "src/noisy.ts" }!
        #expect(foldedNoisy.fold == .collapsed(hidden: 6))
        let noisy = graph.neighborhood(for: "src/core.ts#target", expanded: [foldedNoisy.id])!
            .nodes.first { $0.id == foldedNoisy.id }!
        #expect(noisy.sourceBlock?.lines.count == 17)
        #expect(noisy.sourceBlock?.extraHighlightLines.count == 14)
        // Real usages still rank ahead of pure imports.
        #expect(neighborhood.nodes.dropFirst().prefix(4).allSatisfy { !$0.filePath.hasPrefix("src/imp") })

        let shownFiles = Set(neighborhood.nodes.dropFirst().map(\.filePath))
        // All 3 distinct usage files + noisy.ts are represented; none of the 5 pure imports displaced real usages
        #expect(shownFiles.contains("src/user0.ts"))
        #expect(shownFiles.contains("src/user1.ts"))
        #expect(shownFiles.contains("src/user2.ts"))
        #expect(shownFiles.contains("src/noisy.ts"))
    }

    @Test("Empty refs array still renders focus declaration excerpt with 0 refs and distinctive focus highlight")
    func emptyRefsAndDistinctiveFocusHighlight() {
        let index = AtlasIndex(
            files: [
                AtlasFile(
                    path: "src/solo.ts",
                    lines: ["export class SoloService {", "}"],
                    symbols: [AtlasSymbol(id: "src/solo.ts#SoloService", name: "SoloService", kind: "class", startLine: 1, endLine: 2)]
                ),
                AtlasFile(
                    path: "src/other.ts",
                    lines: ["const x = new SoloService();"],
                    symbols: []
                ),
            ],
            calls: [],
            refs: []
        )

        let graph = SymbolGraphIndex(index: index)
        let neighborhood = graph.neighborhood(for: "src/solo.ts#SoloService")!
        #expect(neighborhood.totalReferenceCount == 0)
        #expect(neighborhood.nodes.count == 1)
        #expect(neighborhood.edges.isEmpty)
        #expect(neighborhood.nodes[0].subtitle == "0 refs")
        #expect(neighborhood.nodes[0].excerpt == "export class SoloService {")

        // Verify distinctive focus highlight renders warm-gold accent pixels on focus card
        let focusImg = SymbolGraphRenderer.renderNodeImage(node: neighborhood.nodes[0])
        #expect(focusImg != nil)
        if let img = focusImg {
            #expect(hasWarmFocusHighlightPixels(img), "Focus card should render distinctive warm-gold highlight")
        }

        // Compare against a reference site card image
        let withRefIndex = AtlasIndex(
            files: index.files,
            calls: [],
            refs: [AtlasReference(from: nil, to: "src/solo.ts#SoloService", file: "src/other.ts", line: 1, column: 14, endColumn: 25)]
        )
        let withRefNeighborhood = SymbolGraphIndex(index: withRefIndex).neighborhood(for: "src/solo.ts#SoloService")!
        let siteImg = SymbolGraphRenderer.renderNodeImage(node: withRefNeighborhood.nodes[1])
        #expect(siteImg != nil)
        if let img = siteImg {
            #expect(!hasWarmFocusHighlightPixels(img), "Reference site card should not use focus highlight")
        }
    }

    private func hasWarmFocusHighlightPixels(_ image: CGImage) -> Bool {
        let w = image.width
        let h = image.height
        var bytes = [UInt8](repeating: 0, count: w * h * 4)
        guard let ctx = CGContext(
            data: &bytes,
            width: w,
            height: h,
            bitsPerComponent: 8,
            bytesPerRow: w * 4,
            space: CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ) else {
            return false
        }
        ctx.draw(image, in: CGRect(x: 0, y: 0, width: w, height: h))
        var warmCount = 0
        for i in stride(from: 0, to: bytes.count, by: 4) {
            let r = bytes[i]
            let g = bytes[i + 1]
            let b = bytes[i + 2]
            // Warm gold focus highlight: high R (>220), medium-high G (>170), low B (<110)
            if r > 220 && g > 170 && b < 110 {
                warmCount += 1
                if warmCount >= 40 { return true }
            }
        }
        return false
    }
}
