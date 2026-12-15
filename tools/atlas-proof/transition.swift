import AppKit
import SceneKit

// Real-time proof of the focus transition: the run loop drives the viewer's own timer; nothing is stepped by hand.
// usage: transition <index.json> <symbol-id> <out-dir>
@main
struct TransitionProof {
    @MainActor
    static func main() throws {
        let args = CommandLine.arguments
        guard args.count == 4 else { fatalError("usage: transition <index.json> <symbol-id> <out-dir>") }
        let index = try JSONDecoder().decode(AtlasIndex.self, from: Data(contentsOf: URL(fileURLWithPath: args[1])))
        let symbol = args[2]
        let out = args[3]
        try FileManager.default.createDirectory(atPath: out, withIntermediateDirectories: true)

        let app = NSApplication.shared
        app.setActivationPolicy(.prohibited)
        let size = CGSize(width: 1280, height: 800)
        let window = NSWindow(
            contentRect: NSRect(origin: .zero, size: size), styleMask: [.titled], backing: .buffered, defer: false)
        let viewer = Viewer(index: index)
        viewer.reduceMotionOverride = false
        viewer.frame = NSRect(origin: .zero, size: size)
        window.contentView = viewer
        viewer.layoutSubtreeIfNeeded()

        // Start where a reviewer would be: reading the declaration in the atlas.
        viewer.openSymbolGraph(for: symbol)
        viewer.cancelTransition()
        viewer.handleClick(at: viewer.worldToScreen(.zero))
        viewer.cancelTransition()
        precondition(viewer.focusedGraphSymbol == nil, "expected atlas view before the transition")
        spin(0.3)

        func sheetPositions() -> [CGPoint] {
            let root = viewer.scnView.scene!.rootNode.childNode(withName: "graphRoot", recursively: false)!
            return root.childNodes
                .filter { $0.childNode(withName: "sheetBackdrop", recursively: false) != nil }
                .map { n in
                    let p = viewer.scnView.projectPoint(n.worldPosition)
                    return CGPoint(x: CGFloat(p.x), y: CGFloat(p.y))
                }
        }
        func snap(_ name: String) {
            let image = viewer.scnView.snapshot()
            var rect = NSRect(origin: .zero, size: image.size)
            guard let cg = image.cgImage(forProposedRect: &rect, context: nil, hints: nil) else { return }
            let rep = NSBitmapImageRep(cgImage: cg)
            try? rep.representation(using: .png, properties: [:])?
                .write(to: URL(fileURLWithPath: "\(out)/\(name).png"))
        }

        // Timing and screenshots are separate passes: a snapshot costs tens of ms and would look like a hitch.
        for takeShots in [false, true] {
            for (label, trigger) in [("open", { viewer.openSymbolGraph(for: symbol) }), ("close", { viewer.jumpBack() })] {
                var samples: [(t: Double, p: CGFloat, pos: [CGPoint])] = []
                var shots = Set<Int>()
                trigger()
                let begin = CACurrentMediaTime()
                var lastFrame = -1
                while viewer.isTransitionActive && CACurrentMediaTime() - begin < 3 {
                    RunLoop.main.run(mode: .default, before: Date(timeIntervalSinceNow: 0.001))
                    guard viewer.transitionFrameCount != lastFrame, let p = viewer.transitionProgress else { continue }
                    lastFrame = viewer.transitionFrameCount
                    samples.append((CACurrentMediaTime() - begin, p, sheetPositions()))
                    let bucket = Int((p * 4).rounded())
                    if takeShots, abs(p * 4 - CGFloat(bucket)) < 0.12, shots.insert(bucket).inserted {
                        snap("\(label)-\(bucket * 25)")
                    }
                }
                spin(0.1)
                if takeShots {
                    snap("\(label)-end")
                    continue
                }

                let gaps = zip(samples.dropFirst(), samples).map { ($0.t - $1.t) * 1000 }.sorted()
                func pct(_ q: Double) -> Double { gaps.isEmpty ? 0 : gaps[min(gaps.count - 1, Int(Double(gaps.count) * q))] }
                let moved = samples.first.map { first in
                    zip(first.pos, samples.last!.pos).map { hypot($0.x - $1.x, $0.y - $1.y) }
                } ?? []
                var distinct = 0
                for (a, b) in zip(samples, samples.dropFirst()) where !a.pos.isEmpty && a.pos.count == b.pos.count {
                    if zip(a.pos, b.pos).contains(where: { hypot($0.x - $1.x, $0.y - $1.y) > 0.25 }) { distinct += 1 }
                }
                print(String(
                    format: "%@: frames=%d duration=%.0fms interval p50=%.1f p95=%.1f max=%.1f ms | frames with motion=%d",
                    label, samples.count, (samples.last?.t ?? 0) * 1000, pct(0.5), pct(0.95), gaps.last ?? 0, distinct))
                print("  blocks: \(moved.count), travel px: \(moved.map { Int($0) })")
            }
        }
    }

    @MainActor
    static func spin(_ seconds: Double) {
        let end = Date(timeIntervalSinceNow: seconds)
        while Date() < end { RunLoop.main.run(mode: .default, before: Date(timeIntervalSinceNow: 0.005)) }
    }
}
