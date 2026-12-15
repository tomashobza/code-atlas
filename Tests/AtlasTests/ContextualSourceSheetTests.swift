import AppKit
import CoreGraphics
import Foundation
import SceneKit
import Testing
@testable import Atlas

@Suite("Contextual Source Sheet Rendering Tests")
struct ContextualSourceSheetTests {
    private func makeRefSampleIndex() -> AtlasIndex {
        AtlasIndex(
            files: [
                AtlasFile(
                    path: "apps/admin/src/workflows.ts",
                    lines: [
                        "import type { Bindings } from './types';",
                        "",
                        "export function concurrencyKeysAccountStub(ctx: { env: Bindings }, accountId: number) {",
                        "  const stubId = ctx.env.ACCOUNTS.idFromName(accountId.toString());",
                        "  return ctx.env.ACCOUNTS.get(stubId);",
                        "}",
                        "",
                        "export async function listKeys(ctx: any) {",
                        "  const accountId = 42;",
                        "  const accountStub = concurrencyKeysAccountStub(ctx, accountId);",
                        "  return accountStub.list();",
                        "}",
                    ],
                    symbols: [
                        AtlasSymbol(
                            id: "apps/admin/src/workflows.ts#concurrencyKeysAccountStub",
                            name: "concurrencyKeysAccountStub",
                            kind: "function",
                            startLine: 3,
                            endLine: 6,
                            nameLine: 3,
                            nameColumn: 16,
                            nameEndColumn: 42
                        ),
                        AtlasSymbol(
                            id: "apps/admin/src/workflows.ts#listKeys",
                            name: "listKeys",
                            kind: "function",
                            startLine: 8,
                            endLine: 12,
                            nameLine: 8,
                            nameColumn: 22,
                            nameEndColumn: 30
                        ),
                    ]
                ),
            ],
            calls: [],
            refs: [
                AtlasReference(
                    from: "apps/admin/src/workflows.ts#listKeys",
                    to: "apps/admin/src/workflows.ts#concurrencyKeysAccountStub",
                    file: "apps/admin/src/workflows.ts",
                    line: 10,
                    column: 22,
                    endColumn: 48
                ),
            ]
        )
    }

    @Test("Layout aligns code with CodeLayoutMetrics, highlights exact 1-based line, and avoids horizontal/vertical clipping")
    func layoutAlignmentAndBounds() {
        let block = AtlasSourceBlock(
            file: "apps/admin/src/workflows.ts",
            firstLine: 1045,
            lines: [
                "async (ctx) => {",
                "  const accountId = ctx.req.valid('param').id;",
                "  const query = ctx.req.valid('query');",
                "  const accountStub = concurrencyKeysAccountStub(ctx, accountId);",
                "  return ctx.json(accountStub);",
                "}",
            ],
            highlightLine: 1048
        )
        let frameSize = CGSize(width: 520, height: 180)
        let layout = ContextualSourceSheetLayout(
            frameSize: frameSize,
            firstLine: block.firstLine,
            lineCount: block.lines.count,
            highlightLine: block.highlightLine
        )

        #expect(layout.headerHeight == CodeLayoutMetrics.fileHeaderHeight)
        #expect(layout.codeOriginX == CodeLayoutMetrics.codeLeftInset)
        #expect(layout.visibleLineCount == block.lines.count)
        #expect(layout.highlightLineIndex == 3) // 1048 - 1045

        // Rightmost drawable glyph stays inside frame with filePadding margin
        let maxGlyphRightX = layout.codeOriginX + CGFloat(layout.maxDrawCols) * CodeLayoutMetrics.charWidth
        #expect(maxGlyphRightX <= frameSize.width - CodeLayoutMetrics.filePadding + 0.001)

        // Highlight line band sits at the exact 0-based row 3 inside the code body
        let hlRect = try! #require(layout.highlightRect)
        let expectedTop = layout.topOfCodeY - 3.0 * CodeLayoutMetrics.lineHeight
        #expect(abs(hlRect.maxY - expectedTop) < 0.001)
        #expect(abs(hlRect.height - CodeLayoutMetrics.lineHeight) < 0.001)
        #expect(hlRect.minY >= 1.0)

        // Out-of-range highlightLine produces nil highlight rect
        let outOfRange = ContextualSourceSheetLayout(
            frameSize: frameSize,
            firstLine: 10,
            lineCount: 4,
            highlightLine: 99
        )
        #expect(outOfRange.highlightLineIndex == nil)
        #expect(outOfRange.highlightRect == nil)

        // Tight vertical frame clamps visibleLineCount so glyphs never spill past bottom border
        let tight = ContextualSourceSheetLayout(
            frameSize: CGSize(width: 300, height: 70),
            firstLine: 1,
            lineCount: 20,
            highlightLine: 1
        )
        #expect(tight.visibleLineCount < 20)
        let bottomY = tight.topOfCodeY - CGFloat(tight.visibleLineCount) * CodeLayoutMetrics.lineHeight
        #expect(bottomY >= 1.0)
    }

    @Test("Header label uses understated file:line format and role accents distinguish focus vs neighbors")
    func headerFormattingAndRoleAccents() {
        #expect(ContextualSourceSheetRenderer.headerLabel(file: "apps/admin/src/workflows.ts", highlightLine: 1029) == "src/workflows.ts:1029")
        #expect(ContextualSourceSheetRenderer.headerLabel(file: "workflows.ts", highlightLine: 12) == "workflows.ts:12")
        #expect(ContextualSourceSheetRenderer.headerLabel(file: "", highlightLine: 12) == "external")

        let focus = ContextualSourceSheetRenderer.roleAccentRGBA(.focus)
        let incoming = ContextualSourceSheetRenderer.roleAccentRGBA(.incoming)
        let outgoing = ContextualSourceSheetRenderer.roleAccentRGBA(.outgoing)
        let mutual = ContextualSourceSheetRenderer.roleAccentRGBA(.bidirectional)
        #expect(focus != incoming)
        #expect(incoming != outgoing)
        #expect(outgoing != mutual)
        #expect(focus != outgoing)
    }

    @Test("Contextual graph renders real source sheets at far and near zoom with shared GlyphAtlas and never falls back to summary cards")
    @MainActor
    func contextualGraphSourceSheetsRetainCodeAcrossZoomLevels() throws {
        let index = makeRefSampleIndex()
        let atlasScene = AtlasScene(index: index)
        let symbolID = "apps/admin/src/workflows.ts#concurrencyKeysAccountStub"
        let viewport = CGSize(width: 1180, height: 780)
        let neighborhood = try #require(atlasScene.symbolNeighborhood(for: symbolID))
        #expect(neighborhood.nodes.count == 2)
        #expect(neighborhood.nodes.allSatisfy { ($0.sourceBlock?.lines.isEmpty == false) })

        let graphRoot = try #require(atlasScene.scene.rootNode.childNode(withName: "graphRoot", recursively: false))
        let (fitCenter, _) = atlasScene.initialCamera(graphSymbol: symbolID, viewport: viewport)

        // Far zoom (well below old drawTextured threshold ~0.17): real source sheets with opaque syntax strips, no fallback quads
        atlasScene.update(center: fitCenter, scale: 0.12, viewport: viewport, graphSymbol: symbolID)
        #expect(!graphRoot.isHidden)

        let sheetNodesFar = graphRoot.childNodes.filter {
            $0.childNode(withName: ContextualSourceSheetRenderer.backdropNodeName, recursively: false) != nil
        }
        #expect(sheetNodesFar.count == neighborhood.nodes.count)

        let stripNodesFar = sheetNodesFar.compactMap {
            $0.childNode(withName: ContextualSourceSheetRenderer.stripsNodeName, recursively: false)
        }
        #expect(stripNodesFar.count == neighborhood.nodes.count)
        let farStripAlpha = stripNodesFar[0].geometry?.firstMaterial?.transparency ?? 0
        #expect(farStripAlpha > 0.99)

        let glyphNodesFar = sheetNodesFar.compactMap {
            $0.childNode(withName: ContextualSourceSheetRenderer.glyphsNodeName, recursively: false)
        }
        #expect(glyphNodesFar.count == neighborhood.nodes.count)
        #expect((glyphNodesFar[0].geometry?.firstMaterial?.diffuse.contents as AnyObject?) === GlyphAtlas.shared.cgImage)
        let farGlyphAlpha = glyphNodesFar[0].geometry?.firstMaterial?.transparency ?? 1
        #expect(farGlyphAlpha < 0.01)

        // Every source sheet has an understated header plane
        let headerNodes = sheetNodesFar.compactMap {
            $0.childNode(withName: ContextualSourceSheetRenderer.headerNodeName, recursively: false)
        }
        #expect(headerNodes.count == neighborhood.nodes.count)

        // Mid crossfade zoom: both strips and glyphs partially visible
        // note: focus sheets switch to glyphs 1.35x earlier than the atlas
        let midScale = (CodeLayoutMetrics.glyphFadeStart + CodeLayoutMetrics.glyphFadeEnd) * 0.5 / 1.35
        atlasScene.update(center: fitCenter, scale: midScale, viewport: viewport, graphSymbol: symbolID)
        let midStripAlpha = stripNodesFar[0].geometry?.firstMaterial?.transparency ?? 0
        let midGlyphAlpha = glyphNodesFar[0].geometry?.firstMaterial?.transparency ?? 0
        #expect(midStripAlpha > 0.2 && midStripAlpha < 0.8)
        #expect(midGlyphAlpha > 0.2 && midGlyphAlpha < 0.8)

        // Near zoom: glyphs opaque, strips faded out, cached nodes reused without extra allocations
        let cachedBefore = atlasScene.cachedNodeCount
        atlasScene.update(center: fitCenter, scale: 1.0, viewport: viewport, graphSymbol: symbolID)
        let nearStripAlpha = stripNodesFar[0].geometry?.firstMaterial?.transparency ?? 1
        let nearGlyphAlpha = glyphNodesFar[0].geometry?.firstMaterial?.transparency ?? 0
        #expect(nearStripAlpha < 0.01)
        #expect(nearGlyphAlpha > 0.99)
        #expect(atlasScene.cachedNodeCount == cachedBefore)
    }
}
