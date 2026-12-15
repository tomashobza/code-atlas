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
}
