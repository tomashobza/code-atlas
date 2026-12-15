import AppKit
import Testing
@testable import Atlas

@Suite("Guided Review Stepping")
struct ReviewSteppingTests {
    private func makeIndex(review: Bool = true) -> AtlasIndex {
        func file(_ path: String, lines count: Int) -> AtlasFile {
            AtlasFile(
                path: path, lines: (1...count).map { "  const v\($0) = \($0);" }, symbols: [],
                diff: String(repeating: "+", count: count), realLines: Array(1...count))
        }
        let steps = [
            AtlasReviewStep(id: "src/rev-small.ts:3", file: "src/rev-small.ts", startLine: 3, endLine: 8, title: "small", added: 6, removed: 0, callers: 2),
            AtlasReviewStep(id: "src/rev-tall.ts:1", file: "src/rev-tall.ts", startLine: 1, endLine: 400, title: "tall", added: 400, removed: 0, callers: 0, calls: ["src/rev-small.ts:3"]),
            AtlasReviewStep(id: "src/rev.test.ts:1", file: "src/rev.test.ts", startLine: 1, endLine: 4, title: "test", added: 4, removed: 0, callers: 0),
        ]
        return AtlasIndex(
            files: [file("src/rev-small.ts", lines: 20), file("src/rev-tall.ts", lines: 400), file("src/rev.test.ts", lines: 4)],
            calls: [], refs: [], review: review ? steps : nil)
    }

    @MainActor
    private func makeViewer(_ index: AtlasIndex) -> Viewer {
        let viewer = Viewer(index: index)
        viewer.frame = NSRect(x: 0, y: 0, width: 1000, height: 700)
        viewer.layoutSubtreeIfNeeded()
        return viewer
    }

    @MainActor
    private func settle(_ viewer: Viewer) {
        let end = Date(timeIntervalSinceNow: 0.6)
        while Date() < end { RunLoop.main.run(mode: .default, before: Date(timeIntervalSinceNow: 0.01)) }
    }

    @Test("N and P walk the steps in order, clamp at both ends, and frame each block")
    @MainActor
    func stepping() {
        let index = makeIndex()
        let viewer = makeViewer(index)
        let scene = AtlasScene(index: index)
        let start = (viewer.currentCenter, viewer.currentScale)

        viewer.stepReview(by: -1)
        #expect(viewer.currentReviewStep == nil)
        #expect(viewer.reviewChipText == "3 changes  ·  N to start, M for the map")

        viewer.stepReview(by: 1)
        settle(viewer)
        #expect(viewer.currentReviewStep?.title == "small")
        #expect(viewer.reviewChipText == "1 / 3  ·  small  +6 −0  ·  2 uses outside the change")
        #expect(viewer.currentScale == 1)
        let small = scene.blockRect(file: "src/rev-small.ts", startLine: 3, endLine: 8)!
        let onScreen = viewer.worldToScreen(CGPoint(x: small.midX, y: small.midY))
        #expect(viewer.bounds.contains(onScreen))

        viewer.stepReview(by: 1)
        settle(viewer)
        #expect(viewer.currentReviewStep?.title == "tall")
        #expect(viewer.currentScale < 1 && viewer.currentScale >= Viewer.minReviewScale)
        let tall = scene.blockRect(file: "src/rev-tall.ts", startLine: 1, endLine: 400)!
        let top = viewer.worldToScreen(CGPoint(x: tall.midX, y: tall.maxY))
        // AppKit y runs up: the block starts just under the panel
        #expect(top.y < viewer.bounds.height && top.y > viewer.bounds.height - 140)

        viewer.stepReview(by: 1)
        viewer.stepReview(by: 1)
        #expect(viewer.currentReviewStep?.title == "test")

        // Ctrl-O unwinds the steps back to where the review started
        viewer.jumpBack()
        viewer.jumpBack()
        viewer.jumpBack()
        settle(viewer)
        #expect(abs(viewer.currentCenter.x - start.0.x) < 1 && abs(viewer.currentScale - start.1) < 0.001)
    }

    @Test("The review map shows every step with its call arrows, and clicking a block goes to that step")
    @MainActor
    func reviewMap() {
        let index = makeIndex()
        let viewer = makeViewer(index)
        viewer.toggleReviewMap()
        viewer.cancelTransition()
        #expect(viewer.isReviewMapOpen)

        let scene = AtlasScene(index: index)
        scene.reviewMapState = (index.review!, nil, [])
        let map = scene.symbolNeighborhood(for: SymbolGraphIndex.reviewMapID)!
        #expect(map.nodes.map(\.name) == ["small", "tall", "test"])
        #expect(map.edges.count == 1)
        // small is called by tall, so it sits to its left; the unconnected test sits below both
        #expect(map.nodes[0].frame.maxX < map.nodes[1].frame.minX)
        #expect(map.nodes[2].frame.maxY < min(map.nodes[0].frame.minY, map.nodes[1].frame.minY))
        #expect(map.nodes[0].sourceBlock?.diffMarks.allSatisfy { $0 == 43 } == true)

        let tall = map.nodes[1].frame
        viewer.handleClick(at: viewer.worldToScreen(CGPoint(x: tall.midX, y: tall.minY + 10)))
        viewer.cancelTransition()
        #expect(!viewer.isReviewMapOpen)
        #expect(viewer.currentReviewStep?.title == "tall")
        #expect(viewer.reviewReasonText == "read after what it calls: small (1)")

        // the map now marks where you are and what you have seen
        scene.reviewMapState = (index.review!, 1, ["src/rev-tall.ts:1"])
        let after = scene.symbolNeighborhood(for: SymbolGraphIndex.reviewMapID)!
        #expect(after.nodes[1].role == .focus && after.nodes[1].badgeText?.hasSuffix("seen") == true)
    }

    @Test("Without review data nothing steps, and hidden layers drop their steps")
    @MainActor
    func absentAndFiltered() {
        let plain = makeViewer(makeIndex(review: false))
        let before = plain.currentCenter
        plain.stepReview(by: 1)
        #expect(plain.currentReviewStep == nil && plain.currentCenter == before)
        #expect(plain.reviewChipText == nil)

        let filtered = makeIndex().filtered(hiding: [.tests])
        #expect(filtered.review?.map(\.title) == ["small", "tall"])
    }
}
