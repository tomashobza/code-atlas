import AppKit
import CoreGraphics
import Foundation
import SceneKit

enum AtlasHitTarget: Equatable {
    case callSite(targetID: String)
    case symbol(id: String)
    case file(path: String)
    case graphNode(id: String)

    var id: String {
        switch self {
        case .callSite(let id), .symbol(let id), .file(let id), .graphNode(let id):
            return id
        }
    }
}

struct SymbolGraphNode {
    enum Role: Hashable {
        case incoming
        case focus
        case outgoing
        case bidirectional
    }

    let id: String
    let name: String
    let kind: String
    let filePath: String
    let fileTag: String
    let fileColor: NSColor
    let kindColor: NSColor
    let role: Role
    let frame: CGRect
}

struct SymbolGraphEdge {
    let fromIndex: Int
    let toIndex: Int
    let weight: Int
    let bounds: CGRect
}

struct SymbolNeighborhood {
    let focusID: String
    let focusName: String
    let nodes: [SymbolGraphNode]
    let edges: [SymbolGraphEdge]
    let bounds: CGRect
    let posBySymbol: [String: CGPoint]

    func nodeID(at world: CGPoint) -> String? {
        guard world.x.isFinite, world.y.isFinite else { return nil }
        for node in nodes where node.frame.contains(world) {
            return node.id
        }
        return nil
    }

    func position(of id: String) -> CGPoint? {
        posBySymbol[id]
    }
}

struct SymbolGraphIndex {
    private struct SymbolMeta {
        let id: String
        let name: String
        let kind: String
        let filePath: String
    }

    private let symbols: [String: SymbolMeta]
    private let incoming: [String: [String: Int]]
    private let outgoing: [String: [String: Int]]

    init(index: AtlasIndex) {
        var metaByID: [String: SymbolMeta] = [:]
        metaByID.reserveCapacity(index.files.reduce(0) { $0 + $1.symbols.count })

        for file in index.files {
            for sym in file.symbols where metaByID[sym.id] == nil {
                metaByID[sym.id] = SymbolMeta(id: sym.id, name: sym.name, kind: sym.kind, filePath: file.path)
            }
        }

        var inMap: [String: [String: Int]] = [:]
        var outMap: [String: [String: Int]] = [:]

        for call in index.calls {
            if metaByID[call.from] == nil {
                let name = call.from.split(separator: ".").last.map(String.init) ?? call.from
                metaByID[call.from] = SymbolMeta(id: call.from, name: name, kind: "function", filePath: call.file)
            }
            if metaByID[call.to] == nil {
                let name = call.to.split(separator: ".").last.map(String.init) ?? call.to
                metaByID[call.to] = SymbolMeta(id: call.to, name: name, kind: "function", filePath: "")
            }
            guard call.from != call.to else { continue }
            outMap[call.from, default: [:]][call.to, default: 0] += 1
            inMap[call.to, default: [:]][call.from, default: 0] += 1
        }

        self.symbols = metaByID
        self.incoming = inMap
        self.outgoing = outMap
    }

    func contains(_ symbolID: String) -> Bool {
        symbols[symbolID] != nil
    }

    func neighborhood(for focusID: String) -> SymbolNeighborhood? {
        guard let focusMeta = symbols[focusID] else { return nil }

        let inWeights = incoming[focusID] ?? [:]
        let outWeights = outgoing[focusID] ?? [:]

        let inIDs = inWeights.keys.sorted { sortMeta($0, $1) }
        let inSet = Set(inIDs)
        let outOnlyIDs = outWeights.keys.filter { !inSet.contains($0) }.sorted { sortMeta($0, $1) }

        let nodeW: CGFloat = 224
        let nodeH: CGFloat = 64
        let colGap: CGFloat = 150
        let subColGap: CGFloat = 36
        let rowGap: CGFloat = 22
        let maxRowsPerSubCol = 12

        var nodes: [SymbolGraphNode] = []
        nodes.reserveCapacity(1 + inIDs.count + outOnlyIDs.count)
        var indexByID: [String: Int] = [:]
        var posBySymbol: [String: CGPoint] = [:]
        var bounds = CGRect.null

        func appendNode(_ meta: SymbolMeta, role: SymbolGraphNode.Role, frame: CGRect) {
            let idx = nodes.count
            let fileTag = Self.shortFileTag(meta.filePath)
            let fileColor = meta.filePath.isEmpty
                ? SymbolGraphPalette.mutedText
                : SymbolGraphPalette.fileTagColor(meta.filePath)
            let node = SymbolGraphNode(
                id: meta.id,
                name: meta.name,
                kind: meta.kind,
                filePath: meta.filePath,
                fileTag: fileTag,
                fileColor: fileColor,
                kindColor: SymbolGraphPalette.kindColor(meta.kind),
                role: role,
                frame: frame
            )
            nodes.append(node)
            indexByID[meta.id] = idx
            posBySymbol[meta.id] = CGPoint(x: frame.midX, y: frame.midY)
            bounds = bounds.union(frame)
        }

        // Center: focused symbol
        let focusFrame = CGRect(x: -nodeW * 0.5, y: -nodeH * 0.5, width: nodeW, height: nodeH)
        appendNode(focusMeta, role: .focus, frame: focusFrame)

        // Left: incoming callers (and bidirectional neighbors)
        if !inIDs.isEmpty {
            let subCols = max(1, (inIDs.count + maxRowsPerSubCol - 1) / maxRowsPerSubCol)
            let rowsPerCol = (inIDs.count + subCols - 1) / subCols
            let colH = CGFloat(rowsPerCol) * nodeH + CGFloat(max(0, rowsPerCol - 1)) * rowGap
            let startTopY = colH * 0.5

            for (i, id) in inIDs.enumerated() {
                guard let meta = symbols[id] else { continue }
                let sc = i / rowsPerCol
                let r = i % rowsPerCol
                let x = focusFrame.minX - colGap - nodeW - CGFloat(sc) * (nodeW + subColGap)
                let topY = startTopY - CGFloat(r) * (nodeH + rowGap)
                let rect = CGRect(x: x, y: topY - nodeH, width: nodeW, height: nodeH)
                let role: SymbolGraphNode.Role = outWeights[id] != nil ? .bidirectional : .incoming
                appendNode(meta, role: role, frame: rect)
            }
        }

        // Right: outgoing callees
        if !outOnlyIDs.isEmpty {
            let subCols = max(1, (outOnlyIDs.count + maxRowsPerSubCol - 1) / maxRowsPerSubCol)
            let rowsPerCol = (outOnlyIDs.count + subCols - 1) / subCols
            let colH = CGFloat(rowsPerCol) * nodeH + CGFloat(max(0, rowsPerCol - 1)) * rowGap
            let startTopY = colH * 0.5

            for (i, id) in outOnlyIDs.enumerated() {
                guard let meta = symbols[id] else { continue }
                let sc = i / rowsPerCol
                let r = i % rowsPerCol
                let x = focusFrame.maxX + colGap + CGFloat(sc) * (nodeW + subColGap)
                let topY = startTopY - CGFloat(r) * (nodeH + rowGap)
                let rect = CGRect(x: x, y: topY - nodeH, width: nodeW, height: nodeH)
                appendNode(meta, role: .outgoing, frame: rect)
            }
        }

        var edges: [SymbolGraphEdge] = []
        edges.reserveCapacity(inWeights.count + outWeights.count)
        let focusIdx = 0

        for id in inIDs {
            guard let u = indexByID[id], let w = inWeights[id] else { continue }
            edges.append(Self.makeEdge(from: u, to: focusIdx, weight: w, nodes: nodes))
        }
        for id in outWeights.keys.sorted(by: { sortMeta($0, $1) }) {
            guard let v = indexByID[id], let w = outWeights[id] else { continue }
            edges.append(Self.makeEdge(from: focusIdx, to: v, weight: w, nodes: nodes))
        }

        let paddedBounds = bounds.isNull ? .zero : bounds.insetBy(dx: -48, dy: -48)
        return SymbolNeighborhood(
            focusID: focusID,
            focusName: focusMeta.name,
            nodes: nodes,
            edges: edges,
            bounds: paddedBounds,
            posBySymbol: posBySymbol
        )
    }

    private func sortMeta(_ lhs: String, _ rhs: String) -> Bool {
        let a = symbols[lhs]
        let b = symbols[rhs]
        let aPath = a?.filePath ?? ""
        let bPath = b?.filePath ?? ""
        if aPath != bPath { return aPath < bPath }
        let aName = a?.name ?? lhs
        let bName = b?.name ?? rhs
        if aName != bName { return aName < bName }
        return lhs < rhs
    }

    private static func makeEdge(from u: Int, to v: Int, weight: Int, nodes: [SymbolGraphNode]) -> SymbolGraphEdge {
        let a = nodes[u].frame
        let b = nodes[v].frame
        let p0 = CGPoint(x: a.maxX, y: a.midY)
        let p3 = CGPoint(x: b.minX, y: b.midY)
        let pad: CGFloat = p3.x <= p0.x ? 90 : 30
        let eBounds = CGRect(
            x: min(p0.x, p3.x) - pad,
            y: min(p0.y, p3.y) - pad,
            width: abs(p3.x - p0.x) + pad * 2,
            height: abs(p3.y - p0.y) + pad * 2
        )
        return SymbolGraphEdge(fromIndex: u, toIndex: v, weight: weight, bounds: eBounds)
    }

    private static func shortFileTag(_ path: String) -> String {
        guard !path.isEmpty else { return "external" }
        let parts = path.split(separator: "/")
        if parts.count >= 2 {
            return "\(parts[parts.count - 2])/\(parts[parts.count - 1])"
        }
        return path
    }
}

// MARK: - Contextual Graph Rendering Helpers

enum SymbolGraphRenderer {
    static func makePlaneNode(frame: CGRect, z: CGFloat, renderingOrder: Int, image: CGImage?) -> SCNNode {
        let plane = SCNPlane(width: frame.width, height: frame.height)
        let mat = SCNMaterial()
        mat.lightingModel = .constant
        mat.diffuse.contents = image ?? SymbolGraphPalette.cardFill
        mat.diffuse.magnificationFilter = .linear
        mat.diffuse.minificationFilter = .linear
        mat.diffuse.mipFilter = .linear
        mat.isDoubleSided = false
        mat.writesToDepthBuffer = false
        plane.firstMaterial = mat

        let node = SCNNode(geometry: plane)
        node.position = SCNVector3(Double(frame.midX), Double(frame.midY), Double(z))
        node.renderingOrder = renderingOrder
        return node
    }

    static func renderNodeImage(node: SymbolGraphNode) -> CGImage? {
        let size = node.frame.size
        let maxDim: CGFloat = 2048
        let effectiveScale = min(2.0, maxDim / max(size.width, 1), maxDim / max(size.height, 1))
        let pixW = max(2, Int((size.width * effectiveScale).rounded(.up)))
        let pixH = max(2, Int((size.height * effectiveScale).rounded(.up)))

        guard let ctx = CGContext(
            data: nil,
            width: pixW,
            height: pixH,
            bitsPerComponent: 8,
            bytesPerRow: 0,
            space: CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ) else {
            return nil
        }

        ctx.setAllowsAntialiasing(true)
        ctx.setShouldAntialias(true)
        ctx.setAllowsFontSmoothing(true)
        ctx.setShouldSmoothFonts(true)

        ctx.scaleBy(x: CGFloat(pixW) / max(size.width, 1), y: CGFloat(pixH) / max(size.height, 1))
        ctx.translateBy(x: 0, y: size.height)
        ctx.scaleBy(x: 1, y: -1)

        let nsCtx = NSGraphicsContext(cgContext: ctx, flipped: true)
        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = nsCtx

        let rect = CGRect(origin: .zero, size: size)
        let isFocus = node.role == .focus
        let cardRect = rect.insetBy(dx: isFocus ? 1.5 : 1, dy: isFocus ? 1.5 : 1)
        let path = NSBezierPath(roundedRect: cardRect, xRadius: 9, yRadius: 9)
        (isFocus ? SymbolGraphPalette.focusCardFill : SymbolGraphPalette.cardFill).setFill()
        path.fill()
        (isFocus ? node.kindColor.withAlphaComponent(0.9) : SymbolGraphPalette.cardBorder).setStroke()
        path.lineWidth = isFocus ? 2.2 : 1.4
        path.stroke()

        // Left kind accent bar
        node.kindColor.setFill()
        NSBezierPath(roundedRect: CGRect(x: 1.5, y: 8, width: 4.5, height: rect.height - 16), xRadius: 2, yRadius: 2).fill()

        // Role badge on top-right
        let roleText: String
        let roleColor: NSColor
        switch node.role {
        case .focus:
            roleText = "focus"
            roleColor = node.kindColor
        case .incoming:
            roleText = "caller"
            roleColor = SymbolGraphPalette.incomingBadge
        case .outgoing:
            roleText = "callee"
            roleColor = SymbolGraphPalette.outgoingBadge
        case .bidirectional:
            roleText = "mutual"
            roleColor = SymbolGraphPalette.mutualBadge
        }
        let roleAttrs: [NSAttributedString.Key: Any] = [
            .font: NSFont.monospacedSystemFont(ofSize: 9.5, weight: .semibold),
            .foregroundColor: roleColor,
        ]
        let roleSize = (roleText as NSString).size(withAttributes: roleAttrs)
        let roleW = roleSize.width + 10
        let roleRect = CGRect(x: rect.width - roleW - 10, y: 9, width: roleW, height: 15)
        roleColor.withAlphaComponent(0.16).setFill()
        NSBezierPath(roundedRect: roleRect, xRadius: 4, yRadius: 4).fill()
        (roleText as NSString).draw(at: NSPoint(x: roleRect.minX + 5, y: roleRect.minY + 1), withAttributes: roleAttrs)

        // Symbol name
        let nameAttrs: [NSAttributedString.Key: Any] = [
            .font: NSFont.systemFont(ofSize: 13.5, weight: .semibold),
            .foregroundColor: SymbolGraphPalette.primaryText,
        ]
        (node.name as NSString).draw(
            with: CGRect(x: 14, y: 9, width: max(20, roleRect.minX - 20), height: 19),
            options: [.usesLineFragmentOrigin, .truncatesLastVisibleLine],
            attributes: nameAttrs
        )

        // Labeled file tag pill
        let tagAttrs: [NSAttributedString.Key: Any] = [
            .font: NSFont.monospacedSystemFont(ofSize: 10.5, weight: .medium),
            .foregroundColor: node.fileColor,
        ]
        let tagStr = node.fileTag as NSString
        let tagSize = tagStr.size(withAttributes: tagAttrs)
        let maxTagW = rect.width - 28
        let pillW = min(maxTagW, tagSize.width + 18)
        let pillRect = CGRect(x: 14, y: 34, width: pillW, height: 20)

        let pillPath = NSBezierPath(roundedRect: pillRect, xRadius: 5, yRadius: 5)
        node.fileColor.withAlphaComponent(0.15).setFill()
        pillPath.fill()
        node.fileColor.withAlphaComponent(0.45).setStroke()
        pillPath.lineWidth = 1
        pillPath.stroke()

        node.fileColor.setFill()
        NSBezierPath(ovalIn: CGRect(x: pillRect.minX + 6, y: pillRect.midY - 2.5, width: 5, height: 5)).fill()

        tagStr.draw(
            with: CGRect(x: pillRect.minX + 14, y: pillRect.minY + 3, width: pillRect.width - 18, height: 15),
            options: [.usesLineFragmentOrigin, .truncatesLastVisibleLine],
            attributes: tagAttrs
        )

        NSGraphicsContext.restoreGraphicsState()
        return ctx.makeImage()
    }

    static func makeBatchedQuadsGeometry(_ quads: [(CGRect, NSColor)]) -> SCNGeometry {
        var vertices: [SCNVector3] = []
        var colors: [SIMD4<Float>] = []
        var indices: [UInt32] = []
        vertices.reserveCapacity(quads.count * 4)
        colors.reserveCapacity(quads.count * 4)
        indices.reserveCapacity(quads.count * 6)

        for (rect, color) in quads {
            let base = UInt32(vertices.count)
            let rgba = SymbolGraphPalette.rgbaFloat(color)
            vertices.append(SCNVector3(Double(rect.minX), Double(rect.minY), 0))
            vertices.append(SCNVector3(Double(rect.maxX), Double(rect.minY), 0))
            vertices.append(SCNVector3(Double(rect.maxX), Double(rect.maxY), 0))
            vertices.append(SCNVector3(Double(rect.minX), Double(rect.maxY), 0))
            colors.append(rgba); colors.append(rgba); colors.append(rgba); colors.append(rgba)
            indices.append(contentsOf: [base, base + 1, base + 2, base, base + 2, base + 3])
        }

        return makeColoredTrianglesGeometry(vertices: vertices, colors: colors, indices: indices)
    }

    static func makeBatchedEdgesGeometry(
        edges: [SymbolGraphEdge],
        nodes: [SymbolGraphNode],
        width: CGFloat
    ) -> SCNGeometry {
        let segments = 12
        var vertices: [SCNVector3] = []
        var colors: [SIMD4<Float>] = []
        var triIndices: [UInt32] = []

        vertices.reserveCapacity(edges.count * ((segments + 1) * 2 + 3))
        colors.reserveCapacity(edges.count * ((segments + 1) * 2 + 3))
        triIndices.reserveCapacity(edges.count * (segments * 6 + 3))

        let startColor = SIMD4<Float>(0.34, 0.56, 0.88, 0.42)
        let endColor = SIMD4<Float>(0.48, 0.78, 1.00, 0.88)
        let backStartColor = SIMD4<Float>(0.85, 0.55, 0.35, 0.38)
        let backEndColor = SIMD4<Float>(0.96, 0.68, 0.42, 0.84)

        for edge in edges {
            let a = nodes[edge.fromIndex].frame
            let b = nodes[edge.toIndex].frame
            let isBackward = b.minX <= a.maxX + 4

            let p0 = CGPoint(x: a.maxX, y: a.midY)
            let p3 = CGPoint(x: b.minX, y: b.midY)
            let p1: CGPoint
            let p2: CGPoint

            if isBackward {
                let lift: CGFloat = 68
                p1 = CGPoint(x: p0.x + 64, y: max(p0.y, p3.y) + lift)
                p2 = CGPoint(x: p3.x - 64, y: max(p0.y, p3.y) + lift)
            } else {
                let dx = max(48, (p3.x - p0.x) * 0.45)
                p1 = CGPoint(x: p0.x + dx, y: p0.y)
                p2 = CGPoint(x: p3.x - dx, y: p3.y)
            }

            let halfW = width * (edge.weight > 1 ? 0.75 : 0.5)
            let c0 = isBackward ? backStartColor : startColor
            let c1 = isBackward ? backEndColor : endColor

            let arrowLen = max(7.0, width * 3.4)
            let arrowHalfW = max(3.6, width * 1.7)

            var pts: [CGPoint] = []
            pts.reserveCapacity(segments + 1)
            for s in 0...segments {
                let t = CGFloat(s) / CGFloat(segments)
                pts.append(cubicBezier(p0, p1, p2, p3, t))
            }

            let tip = pts[segments]
            let prev = pts[segments - 1]
            let dirX = tip.x - prev.x
            let dirY = tip.y - prev.y
            let dirLen = max(1e-4, hypot(dirX, dirY))
            let ux = dirX / dirLen
            let uy = dirY / dirLen
            let arrowBase = CGPoint(x: tip.x - ux * arrowLen, y: tip.y - uy * arrowLen)
            pts[segments] = arrowBase

            let baseVert = UInt32(vertices.count)
            for s in 0...segments {
                let t = Float(s) / Float(segments)
                let col = c0 * (1 - t) + c1 * t

                let pt = pts[s]
                let prevPt = pts[max(0, s - 1)]
                let nextPt = pts[min(segments, s + 1)]
                let tx = nextPt.x - prevPt.x
                let ty = nextPt.y - prevPt.y
                let tLen = max(1e-4, hypot(tx, ty))
                let nx = -ty / tLen * halfW
                let ny = tx / tLen * halfW

                vertices.append(SCNVector3(Double(pt.x + nx), Double(pt.y + ny), 0))
                vertices.append(SCNVector3(Double(pt.x - nx), Double(pt.y - ny), 0))
                colors.append(col)
                colors.append(col)

                if s < segments {
                    let i0 = baseVert + UInt32(s * 2)
                    let i1 = i0 + 1
                    let i2 = i0 + 2
                    let i3 = i0 + 3
                    triIndices.append(contentsOf: [i0, i1, i2, i1, i3, i2])
                }
            }

            let aBase = UInt32(vertices.count)
            let perpX = -uy * arrowHalfW
            let perpY = ux * arrowHalfW
            vertices.append(SCNVector3(Double(tip.x), Double(tip.y), 0))
            vertices.append(SCNVector3(Double(arrowBase.x + perpX), Double(arrowBase.y + perpY), 0))
            vertices.append(SCNVector3(Double(arrowBase.x - perpX), Double(arrowBase.y - perpY), 0))
            colors.append(c1); colors.append(c1); colors.append(c1)
            triIndices.append(contentsOf: [aBase, aBase + 1, aBase + 2])
        }

        return makeColoredTrianglesGeometry(vertices: vertices, colors: colors, indices: triIndices)
    }

    private static func makeColoredTrianglesGeometry(
        vertices: [SCNVector3],
        colors: [SIMD4<Float>],
        indices: [UInt32]
    ) -> SCNGeometry {
        let vSource = SCNGeometrySource(vertices: vertices)
        let colorData = colors.withUnsafeBufferPointer { Data(buffer: $0) }
        let cSource = SCNGeometrySource(
            data: colorData,
            semantic: .color,
            vectorCount: colors.count,
            usesFloatComponents: true,
            componentsPerVector: 4,
            bytesPerComponent: MemoryLayout<Float>.size,
            dataOffset: 0,
            dataStride: MemoryLayout<SIMD4<Float>>.stride
        )
        let element = SCNGeometryElement(indices: indices, primitiveType: .triangles)
        let geom = SCNGeometry(sources: [vSource, cSource], elements: [element])
        let mat = SCNMaterial()
        mat.lightingModel = .constant
        mat.isDoubleSided = true
        mat.writesToDepthBuffer = false
        geom.firstMaterial = mat
        return geom
    }

    private static func cubicBezier(_ p0: CGPoint, _ p1: CGPoint, _ p2: CGPoint, _ p3: CGPoint, _ t: CGFloat) -> CGPoint {
        let u = 1 - t
        let tt = t * t
        let uu = u * u
        let uuu = uu * u
        let ttt = tt * t
        let x = uuu * p0.x + 3 * uu * t * p1.x + 3 * u * tt * p2.x + ttt * p3.x
        let y = uuu * p0.y + 3 * uu * t * p1.y + 3 * u * tt * p2.y + ttt * p3.y
        return CGPoint(x: x, y: y)
    }
}

private enum SymbolGraphPalette {
    static let cardFill = NSColor(srgbRed: 0.090, green: 0.114, blue: 0.153, alpha: 1.0)
    static let focusCardFill = NSColor(srgbRed: 0.115, green: 0.152, blue: 0.212, alpha: 1.0)
    static let cardBorder = NSColor(srgbRed: 0.19, green: 0.24, blue: 0.31, alpha: 1.0)
    static let primaryText = NSColor(srgbRed: 0.92, green: 0.95, blue: 0.98, alpha: 1.0)
    static let mutedText = NSColor(srgbRed: 0.53, green: 0.58, blue: 0.66, alpha: 1.0)
    static let incomingBadge = NSColor(srgbRed: 0.42, green: 0.78, blue: 0.98, alpha: 1.0)
    static let outgoingBadge = NSColor(srgbRed: 0.48, green: 0.84, blue: 0.58, alpha: 1.0)
    static let mutualBadge = NSColor(srgbRed: 0.96, green: 0.72, blue: 0.42, alpha: 1.0)

    static func kindColor(_ kind: String) -> NSColor {
        switch kind.lowercased() {
        case "function", "func":
            return NSColor(srgbRed: 0.35, green: 0.65, blue: 1.00, alpha: 1.0)
        case "method":
            return NSColor(srgbRed: 0.47, green: 0.78, blue: 0.99, alpha: 1.0)
        case "class":
            return NSColor(srgbRed: 0.82, green: 0.66, blue: 1.00, alpha: 1.0)
        case "struct":
            return NSColor(srgbRed: 0.25, green: 0.73, blue: 0.35, alpha: 1.0)
        case "enum", "protocol", "interface", "trait":
            return NSColor(srgbRed: 0.94, green: 0.55, blue: 0.25, alpha: 1.0)
        default:
            return NSColor(srgbRed: 0.58, green: 0.65, blue: 0.74, alpha: 1.0)
        }
    }

    static func fileTagColor(_ path: String) -> NSColor {
        var hash: UInt64 = 14695981039346656037
        for b in path.utf8 {
            hash ^= UInt64(b)
            hash &*= 1099511628211
        }
        let hue = CGFloat(hash % 360) / 360.0
        return NSColor(calibratedHue: hue, saturation: 0.58, brightness: 0.92, alpha: 1.0)
    }

    static func rgbaFloat(_ color: NSColor) -> SIMD4<Float> {
        let c = color.usingColorSpace(.sRGB) ?? color
        return SIMD4<Float>(
            Float(c.redComponent),
            Float(c.greenComponent),
            Float(c.blueComponent),
            Float(c.alphaComponent)
        )
    }
}
