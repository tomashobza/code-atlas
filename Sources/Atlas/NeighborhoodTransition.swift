import AppKit
import CoreGraphics
import Foundation
import QuartzCore
import SceneKit

enum NeighborhoodTransitionDirection: Equatable {
    case atlasToGraph
    case graphToAtlas
}

struct NeighborhoodTransitionItem {
    let node: SymbolGraphNode
    let startRect: CGRect
    let endRect: CGRect
    let isFromViewport: Bool
    let sourceCropImage: CGImage?
    let graphBlockImage: CGImage?
}

struct NeighborhoodTransitionPlan {
    let direction: NeighborhoodTransitionDirection
    let viewport: CGSize
    let reduceMotion: Bool
    let duration: CFTimeInterval
    let backgroundColor: NSColor
    let backdropImage: CGImage?
    let items: [NeighborhoodTransitionItem]
    let edges: [(fromIndex: Int, toIndex: Int, weight: Int)]
}

enum NeighborhoodTransitionPlanner {
    static let maxAnimatedNodes = 36
    static let forwardDuration: CFTimeInterval = 0.38
    static let reverseDuration: CFTimeInterval = 0.30
    static let reducedMotionDuration: CFTimeInterval = 0.16

    static func worldToScreen(_ point: CGPoint, center: CGPoint, scale: CGFloat, viewport: CGSize) -> CGPoint {
        CGPoint(
            x: viewport.width * 0.5 + (point.x - center.x) * scale,
            y: viewport.height * 0.5 + (point.y - center.y) * scale
        )
    }

    static func worldRectToScreen(_ rect: CGRect, center: CGPoint, scale: CGFloat, viewport: CGSize) -> CGRect {
        let origin = worldToScreen(rect.origin, center: center, scale: scale, viewport: viewport)
        return CGRect(
            x: origin.x,
            y: origin.y,
            width: rect.width * scale,
            height: rect.height * scale
        )
    }

    /// Computes a viewport-edge ingress/egress center point for a symbol whose atlas source is outside the viewport.
    static func edgeIngressPoint(
        toward target: CGPoint?,
        role: SymbolGraphNode.Role,
        destRect: CGRect,
        viewport: CGSize,
        cardSize: CGSize
    ) -> CGPoint {
        let padX = max(18, cardSize.width * 0.35)
        let padY = max(14, cardSize.height * 0.35)
        let minX = -padX
        let maxX = viewport.width + padX
        let minY = -padY
        let maxY = viewport.height + padY

        if let target, target.x.isFinite, target.y.isFinite {
            let cx = viewport.width * 0.5
            let cy = viewport.height * 0.5
            let dx = target.x - cx
            let dy = target.y - cy
            if hypot(dx, dy) > 1e-3 {
                var tBest = CGFloat.greatestFiniteMagnitude
                if dx > 1e-4 {
                    tBest = min(tBest, (maxX - cx) / dx)
                } else if dx < -1e-4 {
                    tBest = min(tBest, (minX - cx) / dx)
                }
                if dy > 1e-4 {
                    tBest = min(tBest, (maxY - cy) / dy)
                } else if dy < -1e-4 {
                    tBest = min(tBest, (minY - cy) / dy)
                }
                if tBest.isFinite && tBest > 0 {
                    let ix = min(max(cx + dx * tBest, minX), maxX)
                    let iy = min(max(cy + dy * tBest, minY), maxY)
                    return CGPoint(x: ix, y: iy)
                }
            }
        }

        let clampedY = min(max(destRect.midY, 24), max(24, viewport.height - 24))
        switch role {
        case .incoming, .bidirectional:
            return CGPoint(x: minX, y: clampedY)
        case .outgoing:
            return CGPoint(x: maxX, y: clampedY)
        case .focus:
            return CGPoint(x: viewport.width * 0.5, y: viewport.height * 0.5)
        }
    }

    static func cropSnapshot(_ snapshot: CGImage, viewRect: CGRect, viewport: CGSize) -> CGImage? {
        cropSnapshotWithRect(snapshot, viewRect: viewRect, viewport: viewport)?.image
    }

    static func cropSnapshotWithRect(
        _ snapshot: CGImage,
        viewRect: CGRect,
        viewport: CGSize
    ) -> (image: CGImage, viewRect: CGRect)? {
        guard viewport.width > 0, viewport.height > 0 else { return nil }
        let viewBounds = CGRect(origin: .zero, size: viewport)
        let clipped = viewRect.intersection(viewBounds)
        guard !clipped.isNull, clipped.width >= 4, clipped.height >= 4 else { return nil }

        let imgW = CGFloat(snapshot.width)
        let imgH = CGFloat(snapshot.height)
        let scaleX = imgW / viewport.width
        let scaleY = imgH / viewport.height

        // note: AppKit view coordinates have bottom-left origin; CGImage.cropping uses top-left origin
        let px0 = (clipped.minX * scaleX).rounded()
        let px1 = (clipped.maxX * scaleX).rounded()
        let py0 = ((viewport.height - clipped.maxY) * scaleY).rounded()
        let py1 = ((viewport.height - clipped.minY) * scaleY).rounded()
        let pixelRect = CGRect(x: px0, y: py0, width: max(0, px1 - px0), height: max(0, py1 - py0))
            .intersection(CGRect(x: 0, y: 0, width: imgW, height: imgH))
        guard !pixelRect.isNull, pixelRect.width >= 2, pixelRect.height >= 2,
              let cropped = snapshot.cropping(to: pixelRect) else {
            return nil
        }
        return (cropped, clipped)
    }

    static func makePlan(
        direction: NeighborhoodTransitionDirection,
        neighborhood: SymbolNeighborhood,
        atlasCenter: CGPoint,
        atlasScale: CGFloat,
        graphCenter: CGPoint,
        graphScale: CGFloat,
        viewport: CGSize,
        backgroundColor: NSColor,
        backdropImage: CGImage?,
        destinationSnapshot: CGImage? = nil,
        reduceMotion: Bool,
        atlasPosition: (String) -> CGPoint?
    ) -> NeighborhoodTransitionPlan {
        if reduceMotion {
            return NeighborhoodTransitionPlan(
                direction: direction,
                viewport: viewport,
                reduceMotion: true,
                duration: reducedMotionDuration,
                backgroundColor: backgroundColor,
                backdropImage: backdropImage,
                items: [],
                edges: []
            )
        }

        // note: crop actual rendered GPU source blocks from the live scene snapshot;
        // if unavailable, fall back to a clean crossfade to the live scene underneath
        guard let graphSnapshot = (direction == .atlasToGraph) ? destinationSnapshot : backdropImage else {
            return NeighborhoodTransitionPlan(
                direction: direction,
                viewport: viewport,
                reduceMotion: false,
                duration: direction == .atlasToGraph ? forwardDuration : reverseDuration,
                backgroundColor: backgroundColor,
                backdropImage: backdropImage,
                items: [],
                edges: []
            )
        }

        let viewportRect = CGRect(origin: .zero, size: viewport)
        let expandedViewport = viewportRect.insetBy(dx: -24, dy: -24)

        struct Candidate {
            let nodeIndex: Int
            let node: SymbolGraphNode
            let graphRect: CGRect
            let atlasScreen: CGPoint?
            let inViewport: Bool
            let distToCenter: CGFloat
        }

        let viewCenter = CGPoint(x: viewport.width * 0.5, y: viewport.height * 0.5)
        var candidates: [Candidate] = []
        candidates.reserveCapacity(neighborhood.nodes.count)

        for (idx, node) in neighborhood.nodes.enumerated() {
            let gRect = worldRectToScreen(node.frame, center: graphCenter, scale: graphScale, viewport: viewport)
            let atlasWorld = atlasPosition(node.id)
                ?? (node.filePath.isEmpty ? nil : atlasPosition(node.filePath))
            let aScreen = atlasWorld.map { worldToScreen($0, center: atlasCenter, scale: atlasScale, viewport: viewport) }
            let inView = aScreen.map { expandedViewport.contains($0) } ?? false
            let d = hypot(gRect.midX - viewCenter.x, gRect.midY - viewCenter.y)
            candidates.append(Candidate(
                nodeIndex: idx,
                node: node,
                graphRect: gRect,
                atlasScreen: aScreen,
                inViewport: inView,
                distToCenter: d
            ))
        }

        // Prioritize focus first, then in-viewport neighbors, then closest graph nodes up to cap
        let selected = candidates.sorted { a, b in
            if (a.node.role == .focus) != (b.node.role == .focus) {
                return a.node.role == .focus
            }
            if a.inViewport != b.inViewport {
                return a.inViewport
            }
            return a.distToCenter < b.distToCenter
        }.prefix(maxAnimatedNodes)

        var items: [NeighborhoodTransitionItem] = []
        items.reserveCapacity(selected.count)
        var itemIndexByNodeIndex: [Int: Int] = [:]

        for cand in selected {
            guard let croppedGraph = cropSnapshotWithRect(graphSnapshot, viewRect: cand.graphRect, viewport: viewport) else {
                continue
            }
            let gRect = croppedGraph.viewRect
            let blockImage = croppedGraph.image
            let atlasRect: CGRect
            let cropImage: CGImage?

            if cand.inViewport, let pt = cand.atlasScreen {
                let targetW = max(76, gRect.width)
                let targetH = max(32, gRect.height)
                let srcW = min(max(180 * atlasScale, 76), targetW)
                let srcH = min(max(52 * atlasScale, 28), targetH)
                atlasRect = CGRect(
                    x: pt.x - srcW * 0.5,
                    y: pt.y - srcH * 0.5,
                    width: srcW,
                    height: srcH
                )
                if direction == .atlasToGraph, let snap = backdropImage {
                    cropImage = cropSnapshot(snap, viewRect: atlasRect, viewport: viewport)
                } else {
                    cropImage = nil
                }
            } else {
                let edgeSize = CGSize(width: gRect.width * 0.82, height: gRect.height * 0.82)
                let ingress = edgeIngressPoint(
                    toward: cand.atlasScreen,
                    role: cand.node.role,
                    destRect: gRect,
                    viewport: viewport,
                    cardSize: edgeSize
                )
                atlasRect = CGRect(
                    x: ingress.x - edgeSize.width * 0.5,
                    y: ingress.y - edgeSize.height * 0.5,
                    width: edgeSize.width,
                    height: edgeSize.height
                )
                cropImage = nil
            }

            let startRect = direction == .atlasToGraph ? atlasRect : gRect
            let endRect = direction == .atlasToGraph ? gRect : atlasRect

            itemIndexByNodeIndex[cand.nodeIndex] = items.count
            items.append(NeighborhoodTransitionItem(
                node: cand.node,
                startRect: startRect,
                endRect: endRect,
                isFromViewport: cand.inViewport,
                sourceCropImage: cropImage,
                graphBlockImage: blockImage
            ))
        }

        var edges: [(fromIndex: Int, toIndex: Int, weight: Int)] = []
        edges.reserveCapacity(neighborhood.edges.count)
        for edge in neighborhood.edges {
            if let u = itemIndexByNodeIndex[edge.fromIndex],
               let v = itemIndexByNodeIndex[edge.toIndex] {
                edges.append((fromIndex: u, toIndex: v, weight: edge.weight))
            }
        }

        return NeighborhoodTransitionPlan(
            direction: direction,
            viewport: viewport,
            reduceMotion: false,
            duration: direction == .atlasToGraph ? forwardDuration : reverseDuration,
            backgroundColor: backgroundColor,
            backdropImage: backdropImage,
            items: items,
            edges: edges
        )
    }
}

final class NeighborhoodTransitionOverlay: NSView {
    private struct BlockLayerGroup {
        let item: NeighborhoodTransitionItem
        let container: CALayer
        let sourceLayer: CALayer?
        let blockLayer: CALayer
    }

    private let coverLayer = CALayer()
    private let backdropLayer = CALayer()
    private let arrowsLayer = CAShapeLayer()
    private let arrowHeadLayer = CAShapeLayer()
    private let focusHaloLayer = CAShapeLayer()
    private let blocksRootLayer = CALayer()

    private var plan: NeighborhoodTransitionPlan?
    private var blockGroups: [BlockLayerGroup] = []
    private var timer: Timer?
    private var startTime: CFTimeInterval = 0
    private var currentProgress: CGFloat = 0
    private var onComplete: (() -> Void)?

    var isActive: Bool { plan != nil }
    var currentDirection: NeighborhoodTransitionDirection? { plan?.direction }
    var itemCount: Int { blockGroups.count }
    var progress: CGFloat { currentProgress }

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
        layer?.masksToBounds = true
        isHidden = true

        if let root = layer {
            coverLayer.zPosition = 0
            backdropLayer.zPosition = 1
            backdropLayer.contentsGravity = .resize

            arrowsLayer.zPosition = 2
            arrowsLayer.fillColor = nil
            arrowsLayer.strokeColor = NSColor(srgbRed: 0.45, green: 0.74, blue: 0.98, alpha: 0.85).cgColor
            arrowsLayer.lineWidth = 1.8
            arrowsLayer.lineCap = .round

            arrowHeadLayer.zPosition = 2.5
            arrowHeadLayer.fillColor = NSColor(srgbRed: 0.52, green: 0.80, blue: 1.0, alpha: 0.90).cgColor
            arrowHeadLayer.strokeColor = nil

            blocksRootLayer.zPosition = 3

            focusHaloLayer.zPosition = 4
            focusHaloLayer.fillColor = nil
            focusHaloLayer.lineWidth = 2.0

            root.addSublayer(coverLayer)
            root.addSublayer(backdropLayer)
            root.addSublayer(arrowsLayer)
            root.addSublayer(arrowHeadLayer)
            root.addSublayer(blocksRootLayer)
            root.addSublayer(focusHaloLayer)
        }
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    deinit {
        timer?.invalidate()
    }

    // note: never intercept mouse/trackpad events destined for canvas or HUD
    override func hitTest(_ point: NSPoint) -> NSView? { nil }

    override func layout() {
        super.layout()
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        coverLayer.frame = bounds
        backdropLayer.frame = bounds
        arrowsLayer.frame = bounds
        arrowHeadLayer.frame = bounds
        blocksRootLayer.frame = bounds
        focusHaloLayer.frame = bounds
        CATransaction.commit()
    }

    func start(plan: NeighborhoodTransitionPlan, onComplete: (() -> Void)? = nil) {
        cancel()
        self.plan = plan
        self.onComplete = onComplete
        self.startTime = CACurrentMediaTime()
        self.currentProgress = 0

        CATransaction.begin()
        CATransaction.setDisableActions(true)

        coverLayer.frame = bounds
        coverLayer.backgroundColor = plan.backgroundColor.cgColor
        coverLayer.opacity = (plan.reduceMotion || plan.items.isEmpty) ? 0 : 1

        backdropLayer.frame = bounds
        backdropLayer.contents = plan.backdropImage
        backdropLayer.opacity = plan.backdropImage != nil ? 1 : 0

        arrowsLayer.frame = bounds
        arrowsLayer.path = nil
        arrowsLayer.opacity = 0

        arrowHeadLayer.frame = bounds
        arrowHeadLayer.path = nil
        arrowHeadLayer.opacity = 0

        focusHaloLayer.frame = bounds
        focusHaloLayer.path = nil
        focusHaloLayer.opacity = 0

        blocksRootLayer.frame = bounds
        blocksRootLayer.sublayers?.forEach { $0.removeFromSuperlayer() }
        blockGroups.removeAll(keepingCapacity: true)

        if !plan.reduceMotion && !plan.items.isEmpty {
            blockGroups.reserveCapacity(plan.items.count)
            for item in plan.items {
                let container = CALayer()
                container.frame = item.startRect
                container.cornerRadius = 0
                container.masksToBounds = true
                container.backgroundColor = NSColor.clear.cgColor
                // Keep focus block above neighbor blocks
                container.zPosition = item.node.role == .focus ? 10 : 1

                var srcLayer: CALayer?
                if let crop = item.sourceCropImage {
                    let s = CALayer()
                    s.frame = container.bounds
                    s.contents = crop
                    s.contentsGravity = .resizeAspectFill
                    s.masksToBounds = true
                    container.addSublayer(s)
                    srcLayer = s
                }

                let bLayer = CALayer()
                bLayer.frame = container.bounds
                bLayer.contents = item.graphBlockImage
                bLayer.contentsGravity = .resize
                container.addSublayer(bLayer)

                blocksRootLayer.addSublayer(container)
                blockGroups.append(BlockLayerGroup(
                    item: item,
                    container: container,
                    sourceLayer: srcLayer,
                    blockLayer: bLayer
                ))
            }

            if let focus = plan.items.first(where: { $0.node.role == .focus }) {
                focusHaloLayer.strokeColor = focus.node.kindColor.withAlphaComponent(0.82).cgColor
            }
        }

        CATransaction.commit()
        isHidden = false
        apply(progress: 0)

        let timer = Timer(timeInterval: 1.0 / 120.0, repeats: true) { [weak self] _ in
            self?.tick()
        }
        RunLoop.main.add(timer, forMode: .common)
        self.timer = timer
    }

    func setProgressForTesting(_ progress: CGFloat) {
        timer?.invalidate()
        timer = nil
        apply(progress: progress)
    }

    func cancel() {
        timer?.invalidate()
        timer = nil
        plan = nil
        onComplete = nil
        currentProgress = 0

        CATransaction.begin()
        CATransaction.setDisableActions(true)
        coverLayer.opacity = 0
        backdropLayer.contents = nil
        backdropLayer.opacity = 0
        arrowsLayer.path = nil
        arrowsLayer.opacity = 0
        arrowHeadLayer.path = nil
        arrowHeadLayer.opacity = 0
        focusHaloLayer.path = nil
        focusHaloLayer.opacity = 0
        blocksRootLayer.sublayers?.forEach { $0.removeFromSuperlayer() }
        blockGroups.removeAll()
        CATransaction.commit()

        isHidden = true
    }

    private func tick() {
        guard let plan else {
            cancel()
            return
        }
        let elapsed = CACurrentMediaTime() - startTime
        let rawT = min(max(CGFloat(elapsed / max(plan.duration, 0.01)), 0), 1)
        apply(progress: rawT)
        if rawT >= 1 {
            let done = onComplete
            cancel()
            done?()
        }
    }

    func apply(progress rawT: CGFloat) {
        guard let plan else { return }
        let p = min(max(rawT, 0), 1)
        currentProgress = p
        let e = easeInOutCubic(p)

        CATransaction.begin()
        CATransaction.setDisableActions(true)
        defer { CATransaction.commit() }

        if plan.reduceMotion || blockGroups.isEmpty {
            coverLayer.opacity = 0
            backdropLayer.opacity = plan.backdropImage != nil ? Float(1 - e) : 0
            return
        }

        switch plan.direction {
        case .atlasToGraph:
            applyAtlasToGraph(p: p, e: e, plan: plan)
        case .graphToAtlas:
            applyGraphToAtlas(p: p, e: e, plan: plan)
        }
    }

    private func applyAtlasToGraph(p: CGFloat, e: CGFloat, plan: NeighborhoodTransitionPlan) {
        // 1. Source viewport snapshot fades out over the first 55%, while solid cover holds until blocks settle
        let backdropFade = 1.0 - smoothstep(0.04, 0.56, p)
        backdropLayer.opacity = plan.backdropImage != nil ? Float(backdropFade) : 0

        let coverFade = 1.0 - smoothstep(0.89, 0.99, p)
        coverLayer.opacity = Float(coverFade)

        let overlayDissolve = 1.0 - smoothstep(0.91, 1.0, p)

        // 2. Interpolate each source block from projected atlas / edge ingress to its live GPU sheet position
        // note: finish block motion by p=0.90 so every block sits pixel-exact over its live GPU sheet before cover fades
        var currentRects: [CGRect] = []
        currentRects.reserveCapacity(blockGroups.count)
        var focusRect: CGRect?

        for group in blockGroups {
            let item = group.item
            let stagger: CGFloat = item.node.role == .focus ? 0.0 : (item.isFromViewport ? 0.03 : 0.05)
            let localP = min(max((p - stagger) / max(0.90 - stagger, 0.01), 0), 1)
            let localE = easeInOutCubic(localP)

            let rect = lerpRect(item.startRect, item.endRect, t: localE)
            currentRects.append(rect)
            if item.node.role == .focus {
                focusRect = rect
            }

            group.container.frame = rect
            let localBounds = CGRect(origin: .zero, size: rect.size)
            group.sourceLayer?.frame = localBounds
            group.blockLayer.frame = localBounds

            let blockAlpha: CGFloat
            if item.isFromViewport {
                blockAlpha = overlayDissolve
            } else {
                blockAlpha = smoothstep(0.0, 0.35, localP) * overlayDissolve
            }
            group.container.opacity = Float(blockAlpha)

            if let srcLayer = group.sourceLayer {
                let crossfade = smoothstep(0.14, 0.58, localP)
                srcLayer.opacity = Float(1.0 - crossfade)
                group.blockLayer.opacity = Float(crossfade)
            } else {
                group.blockLayer.opacity = 1.0
            }
        }

        // 3. Focus highlight halo pulses smoothly during flight
        if let fRect = focusRect {
            let haloInset: CGFloat = -3.0 - 3.5 * sin(p * .pi)
            let haloRect = fRect.insetBy(dx: haloInset, dy: haloInset)
            focusHaloLayer.path = CGPath(roundedRect: haloRect, cornerWidth: 4, cornerHeight: 4, transform: nil)
            focusHaloLayer.opacity = Float(sin(p * .pi) * 0.65 * overlayDissolve)
        } else {
            focusHaloLayer.opacity = 0
        }

        // 4. Curved arrows between settling blocks draw in smoothly once blocks separate into their lanes
        let arrowAlpha = smoothstep(0.42, 0.80, p) * overlayDissolve
        if arrowAlpha > 0.01, !plan.edges.isEmpty {
            let (shaftPath, headPath) = buildArrowPaths(edges: plan.edges, rects: currentRects, items: plan.items)
            arrowsLayer.path = shaftPath
            arrowsLayer.strokeEnd = smoothstep(0.40, 0.84, p)
            arrowsLayer.opacity = Float(arrowAlpha)

            arrowHeadLayer.path = headPath
            arrowHeadLayer.opacity = Float(smoothstep(0.64, 0.86, p) * overlayDissolve)
        } else {
            arrowsLayer.opacity = 0
            arrowHeadLayer.opacity = 0
        }
    }

    private func applyGraphToAtlas(p: CGFloat, e: CGFloat, plan: NeighborhoodTransitionPlan) {
        // 1. Graph snapshot fades out quickly while live Code Atlas underneath is revealed
        let backdropFade = 1.0 - smoothstep(0.0, 0.40, p)
        backdropLayer.opacity = plan.backdropImage != nil ? Float(backdropFade) : 0

        let coverFade = (1.0 - smoothstep(0.15, 0.72, p)) * 0.60
        coverLayer.opacity = Float(coverFade)

        // 2. Source blocks glide back from graph positions to atlas locations (or exit via viewport edges)
        var currentRects: [CGRect] = []
        currentRects.reserveCapacity(blockGroups.count)
        var focusRect: CGRect?

        for group in blockGroups {
            let item = group.item
            let rect = lerpRect(item.startRect, item.endRect, t: e)
            currentRects.append(rect)
            if item.node.role == .focus {
                focusRect = rect
            }

            group.container.frame = rect
            let localBounds = CGRect(origin: .zero, size: rect.size)
            group.sourceLayer?.frame = localBounds
            group.blockLayer.frame = localBounds
            group.blockLayer.opacity = 1.0

            let blockAlpha: CGFloat
            if item.isFromViewport {
                blockAlpha = 1.0 - smoothstep(0.62, 0.98, p)
            } else {
                blockAlpha = 1.0 - smoothstep(0.28, 0.78, p)
            }
            group.container.opacity = Float(blockAlpha)
        }

        if let fRect = focusRect {
            let haloRect = fRect.insetBy(dx: -3, dy: -3)
            focusHaloLayer.path = CGPath(roundedRect: haloRect, cornerWidth: 4, cornerHeight: 4, transform: nil)
            focusHaloLayer.opacity = Float(sin(p * .pi) * 0.50)
        } else {
            focusHaloLayer.opacity = 0
        }

        let arrowAlpha = 1.0 - smoothstep(0.0, 0.34, p)
        if arrowAlpha > 0.01, !plan.edges.isEmpty {
            let (shaftPath, headPath) = buildArrowPaths(edges: plan.edges, rects: currentRects, items: plan.items)
            arrowsLayer.path = shaftPath
            arrowsLayer.strokeEnd = 1.0
            arrowsLayer.opacity = Float(arrowAlpha)
            arrowHeadLayer.path = headPath
            arrowHeadLayer.opacity = Float(arrowAlpha)
        } else {
            arrowsLayer.opacity = 0
            arrowHeadLayer.opacity = 0
        }
    }

    private func buildArrowPaths(
        edges: [(fromIndex: Int, toIndex: Int, weight: Int)],
        rects: [CGRect],
        items: [NeighborhoodTransitionItem]
    ) -> (CGPath, CGPath) {
        let shafts = CGMutablePath()
        let heads = CGMutablePath()

        for edge in edges {
            guard rects.indices.contains(edge.fromIndex),
                  rects.indices.contains(edge.toIndex),
                  items.indices.contains(edge.fromIndex),
                  items.indices.contains(edge.toIndex) else { continue }
            let a = rects[edge.fromIndex]
            let b = rects[edge.toIndex]
            let graphA = items[edge.fromIndex].node.frame
            let graphB = items[edge.toIndex].node.frame

            let p0 = CGPoint(x: a.maxX, y: a.midY)
            let p3 = CGPoint(x: b.minX, y: b.midY)
            let isBackward = graphB.minX <= graphA.maxX + 4
            let p1: CGPoint
            let p2: CGPoint
            if isBackward {
                let lift: CGFloat = 46
                p1 = CGPoint(x: p0.x + 44, y: max(p0.y, p3.y) + lift)
                p2 = CGPoint(x: p3.x - 44, y: max(p0.y, p3.y) + lift)
            } else {
                let dx = max(32, abs(p3.x - p0.x) * 0.45)
                p1 = CGPoint(x: p0.x + dx, y: p0.y)
                p2 = CGPoint(x: p3.x - dx, y: p3.y)
            }

            shafts.move(to: p0)
            shafts.addCurve(to: p3, control1: p1, control2: p2)

            // Arrowhead at p3 pointing along tangent (p3 - p2)
            let tx = p3.x - p2.x
            let ty = p3.y - p2.y
            let len = max(1e-4, hypot(tx, ty))
            let ux = tx / len
            let uy = ty / len
            let arrowLen: CGFloat = 7.5
            let arrowHalfW: CGFloat = 3.8
            let base = CGPoint(x: p3.x - ux * arrowLen, y: p3.y - uy * arrowLen)
            let px = -uy * arrowHalfW
            let py = ux * arrowHalfW

            heads.move(to: p3)
            heads.addLine(to: CGPoint(x: base.x + px, y: base.y + py))
            heads.addLine(to: CGPoint(x: base.x - px, y: base.y - py))
            heads.closeSubpath()
        }

        return (shafts, heads)
    }

    private func easeInOutCubic(_ t: CGFloat) -> CGFloat {
        t < 0.5 ? 4 * t * t * t : 1 - pow(-2 * t + 2, 3) / 2
    }

    private func smoothstep(_ edge0: CGFloat, _ edge1: CGFloat, _ x: CGFloat) -> CGFloat {
        guard edge1 > edge0 else { return x >= edge1 ? 1 : 0 }
        let t = min(max((x - edge0) / (edge1 - edge0), 0), 1)
        return t * t * (3 - 2 * t)
    }

    private func lerpRect(_ a: CGRect, _ b: CGRect, t: CGFloat) -> CGRect {
        CGRect(
            x: a.origin.x + (b.origin.x - a.origin.x) * t,
            y: a.origin.y + (b.origin.y - a.origin.y) * t,
            width: a.size.width + (b.size.width - a.size.width) * t,
            height: a.size.height + (b.size.height - a.size.height) * t
        )
    }
}
