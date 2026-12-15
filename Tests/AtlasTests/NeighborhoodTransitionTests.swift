import AppKit
import CoreGraphics
import SceneKit
import Testing
@testable import Atlas

@Suite("Neighborhood Transition Tests")
struct NeighborhoodTransitionTests {
    private func makeIndex() -> AtlasIndex {
        AtlasIndex(
            files: [
                AtlasFile(
                    path: "src/alpha.ts",
                    lines: [
                        "export function caller() {",
                        "  return mid();",
                        "}",
                        "export function mid() {",
                        "  return callee();",
                        "}",
                        "export function callee() {",
                        "  return externalFn();",
                        "}",
                    ],
                    symbols: [
                        AtlasSymbol(id: "src/alpha.ts::caller", name: "caller", kind: "function", startLine: 1, endLine: 3),
                        AtlasSymbol(id: "src/alpha.ts::mid", name: "mid", kind: "function", startLine: 4, endLine: 6),
                        AtlasSymbol(id: "src/alpha.ts::callee", name: "callee", kind: "function", startLine: 7, endLine: 9),
                    ]
                ),
            ],
            calls: [
                AtlasCall(from: "src/alpha.ts::caller", to: "src/alpha.ts::mid", file: "src/alpha.ts", line: 2, column: 9, endColumn: 12),
                AtlasCall(from: "src/alpha.ts::mid", to: "src/alpha.ts::callee", file: "src/alpha.ts", line: 5, column: 9, endColumn: 15),
                AtlasCall(from: "src/alpha.ts::mid", to: "ext::remoteCallee", file: "src/alpha.ts", line: 5, column: 16, endColumn: 20),
            ]
        )
    }

    @Test("Edge ingress places offscreen and external nodes on the expected viewport edges")
    func edgeIngressGeometry() {
        let viewport = CGSize(width: 1000, height: 600)
        let cardSize = CGSize(width: 180, height: 52)
        let dest = CGRect(x: 700, y: 270, width: 224, height: 64)

        // Far right offscreen atlas target enters from right edge
        let rightPt = NeighborhoodTransitionPlanner.edgeIngressPoint(
            toward: CGPoint(x: 4000, y: 300),
            role: .outgoing,
            destRect: dest,
            viewport: viewport,
            cardSize: cardSize
        )
        #expect(rightPt.x > viewport.width)

        // Far left offscreen atlas target enters from left edge
        let leftPt = NeighborhoodTransitionPlanner.edgeIngressPoint(
            toward: CGPoint(x: -3000, y: 300),
            role: .incoming,
            destRect: dest,
            viewport: viewport,
            cardSize: cardSize
        )
        #expect(leftPt.x < 0)

        // Far top offscreen atlas target enters from top edge
        let topPt = NeighborhoodTransitionPlanner.edgeIngressPoint(
            toward: CGPoint(x: 500, y: 5000),
            role: .incoming,
            destRect: dest,
            viewport: viewport,
            cardSize: cardSize
        )
        #expect(topPt.y > viewport.height)

        // External incoming symbol (nil atlas target) falls back to left edge
        let extIn = NeighborhoodTransitionPlanner.edgeIngressPoint(
            toward: nil,
            role: .incoming,
            destRect: dest,
            viewport: viewport,
            cardSize: cardSize
        )
        #expect(extIn.x < 0)

        // External outgoing symbol (nil atlas target) falls back to right edge
        let extOut = NeighborhoodTransitionPlanner.edgeIngressPoint(
            toward: nil,
            role: .outgoing,
            destRect: dest,
            viewport: viewport,
            cardSize: cardSize
        )
        #expect(extOut.x > viewport.width)
    }

    @Test("Forward, reverse, reduced motion, and interruption leave no stuck overlays")
    @MainActor
    func forwardReverseReducedMotionAndInterruption() {
        let index = makeIndex()
        let viewer = Viewer(index: index)
        viewer.reduceMotionOverride = false
        viewer.frame = NSRect(x: 0, y: 0, width: 1180, height: 780)
        viewer.layoutSubtreeIfNeeded()

        #expect(!viewer.isTransitionActive)
        #expect(viewer.transitionOverlayView.isHidden)

        // Open symbol graph -> starts animated atlas->graph transition
        viewer.openSymbolGraph(for: "src/alpha.ts::mid")
        #expect(viewer.focusedGraphSymbol == "src/alpha.ts::mid")
        #expect(viewer.isTransitionActive)
        #expect(viewer.activeTransitionDirection == .atlasToGraph)
        #expect(viewer.activeTransitionItemCount == 4) // focus + caller + callee + external callee
        #expect(!viewer.transitionOverlayView.isHidden)

        // Deterministic stepping
        viewer.setTransitionProgressForTesting(0.0)
        viewer.setTransitionProgressForTesting(0.5)
        viewer.setTransitionProgressForTesting(1.0)

        // Back triggers reverse transition and restores atlas state immediately
        viewer.jumpBack()
        #expect(viewer.focusedGraphSymbol == nil)
        #expect(viewer.isTransitionActive)
        #expect(viewer.activeTransitionDirection == .graphToAtlas)

        // Interruption via drag cancels overlay cleanly with no stuck layers
        viewer.handleDragDelta(CGPoint(x: 12, y: -6))
        #expect(!viewer.isTransitionActive)
        #expect(viewer.transitionOverlayView.isHidden)
        #expect(viewer.activeTransitionItemCount == 0)

        // Forward re-enters graph
        viewer.jumpForward()
        #expect(viewer.focusedGraphSymbol == "src/alpha.ts::mid")
        #expect(viewer.isTransitionActive)
        #expect(viewer.activeTransitionDirection == .atlasToGraph)

        // Resize interruption cancels overlay cleanly
        viewer.frame = NSRect(x: 0, y: 0, width: 1000, height: 700)
        viewer.layoutSubtreeIfNeeded()
        #expect(!viewer.isTransitionActive)
        #expect(viewer.transitionOverlayView.isHidden)

        // Reduced motion uses backdrop fade only (0 moving block items)
        viewer.reduceMotionOverride = true
        viewer.jumpBack()
        #expect(viewer.focusedGraphSymbol == nil)
        #expect(viewer.isTransitionActive)
        #expect(viewer.activeTransitionItemCount == 0)

        viewer.cancelTransition()
        #expect(!viewer.isTransitionActive)
        #expect(viewer.transitionOverlayView.isHidden)
    }

    @Test("Planner uses live scene snapshot crops for source blocks and falls back to crossfade when snapshot is absent")
    func snapshotCropSourceBlocksAndCrossfadeFallback() {
        let index = makeIndex()
        let scene = AtlasScene(index: index)
        guard let neighborhood = scene.symbolNeighborhood(for: "src/alpha.ts::mid") else {
            Issue.record("Expected neighborhood for src/alpha.ts::mid")
            return
        }
        let viewport = CGSize(width: 1180, height: 780)
        let (graphCenter, graphScale) = scene.initialCamera(graphSymbol: "src/alpha.ts::mid", viewport: viewport)
        let bg = NSColor(srgbRed: 0.055, green: 0.067, blue: 0.090, alpha: 1.0)

        // Without a destination snapshot, forward transition falls back to a clean crossfade (0 bespoke card items).
        let fallbackPlan = NeighborhoodTransitionPlanner.makePlan(
            direction: .atlasToGraph,
            neighborhood: neighborhood,
            atlasCenter: .zero,
            atlasScale: 1.0,
            graphCenter: graphCenter,
            graphScale: graphScale,
            viewport: viewport,
            backgroundColor: bg,
            backdropImage: nil,
            destinationSnapshot: nil,
            reduceMotion: false,
            atlasPosition: { scene.position(of: $0, graphSymbol: nil) }
        )
        #expect(fallbackPlan.items.isEmpty)
        #expect(fallbackPlan.edges.isEmpty)

        // With a synthetic live scene snapshot, every visible node gets a cropped block image with matching dimensions.
        let scale = 2
        let colorSpace = CGColorSpaceCreateDeviceRGB()
        guard let ctx = CGContext(
            data: nil,
            width: Int(viewport.width) * scale,
            height: Int(viewport.height) * scale,
            bitsPerComponent: 8,
            bytesPerRow: 0,
            space: colorSpace,
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ), let snapshot = ctx.makeImage() else {
            Issue.record("Failed to create synthetic snapshot")
            return
        }

        let forwardPlan = NeighborhoodTransitionPlanner.makePlan(
            direction: .atlasToGraph,
            neighborhood: neighborhood,
            atlasCenter: .zero,
            atlasScale: 1.0,
            graphCenter: graphCenter,
            graphScale: graphScale,
            viewport: viewport,
            backgroundColor: bg,
            backdropImage: snapshot,
            destinationSnapshot: snapshot,
            reduceMotion: false,
            atlasPosition: { scene.position(of: $0, graphSymbol: nil) }
        )
        #expect(forwardPlan.items.count == neighborhood.nodes.count)
        for item in forwardPlan.items {
            #expect(item.graphBlockImage != nil)
            let expectedW = Int((item.endRect.width * CGFloat(scale)).rounded())
            let expectedH = Int((item.endRect.height * CGFloat(scale)).rounded())
            #expect(abs((item.graphBlockImage?.width ?? 0) - expectedW) <= 1)
            #expect(abs((item.graphBlockImage?.height ?? 0) - expectedH) <= 1)
        }

        let reversePlan = NeighborhoodTransitionPlanner.makePlan(
            direction: .graphToAtlas,
            neighborhood: neighborhood,
            atlasCenter: .zero,
            atlasScale: 1.0,
            graphCenter: graphCenter,
            graphScale: graphScale,
            viewport: viewport,
            backgroundColor: bg,
            backdropImage: snapshot,
            destinationSnapshot: nil,
            reduceMotion: false,
            atlasPosition: { scene.position(of: $0, graphSymbol: nil) }
        )
        #expect(reversePlan.items.count == neighborhood.nodes.count)
        for item in reversePlan.items {
            #expect(item.graphBlockImage != nil)
        }
    }
}
