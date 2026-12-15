import AppKit
import SceneKit

// Renders one frame of the real viewer to a PNG.
// usage: shot <index.json> <out.png> [--focus <symbol-id>] [--expand <n>] [--at <symbol-or-file-id>] [--scale <s>] [--step <n>] [--map]
@main
struct Shot {
    @MainActor
    static func main() throws {
        var args = Array(CommandLine.arguments.dropFirst())
        func option(_ name: String) -> String? {
            guard let i = args.firstIndex(of: name), i + 1 < args.count else { return nil }
            let value = args[i + 1]
            args.removeSubrange(i...(i + 1))
            return value
        }
        let focus = option("--focus")
        let expand = Int(option("--expand") ?? "0") ?? 0
        let at = option("--at")
        let stepCount = Int(option("--step") ?? "0") ?? 0
        let showMap = args.firstIndex(of: "--map").map { args.remove(at: $0) } != nil
        let scale = option("--scale").flatMap { Double($0) }
        guard args.count == 2 else { fatalError("usage: shot <index.json> <out.png> [options]") }

        let index = try JSONDecoder().decode(AtlasIndex.self, from: Data(contentsOf: URL(fileURLWithPath: args[0])))
        NSApplication.shared.setActivationPolicy(.prohibited)
        let size = CGSize(width: 1400, height: 900)
        let window = NSWindow(
            contentRect: NSRect(origin: .zero, size: size), styleMask: [.titled], backing: .buffered, defer: false)
        let viewer = Viewer(index: index)
        viewer.frame = NSRect(origin: .zero, size: size)
        window.contentView = viewer
        viewer.layoutSubtreeIfNeeded()

        if let at {
            let scene = AtlasScene(index: index)
            guard let point = scene.position(of: at) else { fatalError("not found: \(at)") }
            viewer.setCamera(center: point, scale: CGFloat(scale ?? 1))
        } else if let scale, focus == nil {
            viewer.setCamera(center: viewer.currentCenter, scale: CGFloat(scale))
        }
        for _ in 0..<stepCount {
            viewer.stepReview(by: 1)
            let settle = Date(timeIntervalSinceNow: 0.5)
            while Date() < settle { RunLoop.main.run(mode: .default, before: Date(timeIntervalSinceNow: 0.01)) }
        }
        if let step = viewer.currentReviewStep { print("step: \(step.title) +\(step.added) -\(step.removed) callers=\(step.callers)") }
        if showMap {
            viewer.toggleReviewMap()
            viewer.cancelTransition()
            if let scale { viewer.setCamera(center: viewer.currentCenter, scale: CGFloat(scale)) }
        }
        if let focus {
            viewer.openSymbolGraph(for: focus)
            viewer.cancelTransition()
            let scene = AtlasScene(index: index)
            let nodes = scene.symbolNeighborhood(for: focus)?.nodes ?? []
            let foldable = nodes.filter { $0.fold != .none }.prefix(expand).map(\.id)
            if !foldable.isEmpty { viewer.toggleFold(Array(foldable), anchor: nil) }
            print("blocks=\(nodes.count) foldable=\(nodes.filter { $0.fold != .none }.count) expanded=\(foldable.count)")
            if let scale { viewer.setCamera(center: viewer.currentCenter, scale: CGFloat(scale)) }
        }

        let end = Date(timeIntervalSinceNow: 0.3)
        while Date() < end { RunLoop.main.run(mode: .default, before: Date(timeIntervalSinceNow: 0.01)) }
        let image = viewer.scnView.snapshot()
        var rect = NSRect(origin: .zero, size: image.size)
        guard let cg = image.cgImage(forProposedRect: &rect, context: nil, hints: nil),
            let png = NSBitmapImageRep(cgImage: cg).representation(using: .png, properties: [:])
        else { fatalError("snapshot failed") }
        try png.write(to: URL(fileURLWithPath: args[1]))
    }
}
