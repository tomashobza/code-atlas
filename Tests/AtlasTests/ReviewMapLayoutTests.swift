import CoreGraphics
import Testing
@testable import Atlas

@Suite("Review Map Layout & Reasons")
struct ReviewMapLayoutTests {
    private func input(_ id: String, file: String = "f.ts", calls: [String] = [], h: CGFloat = 100) -> ReviewMapLayout.Input {
        ReviewMapLayout.Input(id: id, file: file, calls: calls, size: CGSize(width: 300, height: h))
    }

    private func step(_ id: String, calls: [String] = []) -> AtlasReviewStep {
        AtlasReviewStep(id: id, file: "f.ts", startLine: 1, endLine: 2, title: id, added: 1, removed: 0, callers: 0, calls: calls)
    }

    @Test("A call chain reads left to right, and a cycle still lays out")
    func layersAndCycle() {
        let chain = ReviewMapLayout.layout([input("a"), input("b", calls: ["a"]), input("c", calls: ["b", "a"])])
        #expect(chain.connected == [true, true, true])
        #expect(chain.frames[0].minX < chain.frames[1].minX && chain.frames[1].minX < chain.frames[2].minX)
        #expect(chain.frames[1].minX - chain.frames[0].maxX == ReviewMapLayout.columnGap)

        let cycle = ReviewMapLayout.layout([input("ping", calls: ["pong"]), input("pong", calls: ["ping"])])
        #expect(cycle.connected == [true, true])
        #expect(cycle.frames[0].minX < cycle.frames[1].minX)
    }

    @Test("Unconnected steps sit below the graph, grouped by file, and nothing overlaps")
    func looseStepsAndNoOverlap() {
        var steps = [input("a"), input("b", calls: ["a"])]
        for i in 0..<60 {
            steps.append(input("x\(i)", file: "g\(i / 4).ts", calls: i % 9 == 0 ? ["a"] : [], h: CGFloat(60 + (i % 5) * 40)))
        }
        let result = ReviewMapLayout.layout(steps)
        let graphBottom = result.frames.indices.filter { result.connected[$0] }.map { result.frames[$0].minY }.min()!
        for i in result.frames.indices where !result.connected[i] {
            #expect(result.frames[i].maxY < graphBottom)
        }
        // x3 follows x1 and x2 in the same file column (x0 is connected through its call to a)
        #expect(result.frames[5].minX == result.frames[3].minX && result.frames[5].maxY < result.frames[3].minY)
        for i in result.frames.indices {
            for j in (i + 1)..<result.frames.count where i + 1 < result.frames.count {
                #expect(!result.frames[i].intersects(result.frames[j]), "\(steps[i].id) overlaps \(steps[j].id)")
            }
            #expect(result.bounds.contains(result.frames[i]))
        }
        #expect(ReviewMapLayout.layout([]).bounds == .zero)
    }

    @Test("Each step can say why it is where it is")
    func reasons() {
        let steps = [
            step("leaf"), step("mid", calls: ["leaf"]), step("top", calls: ["mid"]), step("alone"),
            step("ping", calls: ["pong"]), step("pong", calls: ["ping"]),
            step("hub"), step("u1", calls: ["hub"]), step("u2", calls: ["hub"]), step("u3", calls: ["hub"]), step("u4", calls: ["hub"]),
        ]
        #expect(ReviewReason.text(for: 0, in: steps) == "read first: used by mid (2)")
        #expect(ReviewReason.text(for: 1, in: steps) == "calls leaf (1); used by top (3)")
        #expect(ReviewReason.text(for: 2, in: steps) == "read after what it calls: mid (2)")
        #expect(ReviewReason.text(for: 3, in: steps) == "stands alone: no calls to or from other changes")
        #expect(ReviewReason.text(for: 4, in: steps) == "calls pong (6); used by pong (6) · part of a call cycle")
        #expect(ReviewReason.text(for: 6, in: steps) == "read first: used by u1 (8), u2 (9), u3 (10) +1 more")
        #expect(ReviewReason.text(for: 99, in: steps) == "")
    }
}
