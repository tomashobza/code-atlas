import AppKit
import CoreGraphics
import Foundation
import SceneKit

final class AtlasScene {
    let scene: SCNScene

    // MARK: - Scene Graph

    private let cameraNode: SCNNode
    private let camera: SCNCamera
    private let atlasRoot: SCNNode
    private let graphRoot: SCNNode
    private let atlasBackdropNode: SCNNode
    private let atlasStripsRoot: SCNNode
    private let atlasCallsRoot: SCNNode
    private let stripMaterial: SCNMaterial
    private let callMaterial: SCNMaterial
    private let glyphMaterial: SCNMaterial
    private let graphStripMaterial: SCNMaterial
    private let graphGlyphMaterial: SCNMaterial
    private let graphEdgesNode: SCNNode
    private let graphFallbackNode: SCNNode

    // MARK: - Layout Data (Pure Data, Built Once)

    private let files: [FileLayout]
    private let directories: [DirectoryLayout]
    private let atlasBounds: CGRect
    private let fileGrid: SpatialGrid
    private let dirGrid: SpatialGrid
    private let fileIndexByPath: [String: Int]
    private let symbolIndexByID: [String: (fileIdx: Int, symIdx: Int)]
    private let atlasSymbolPos: [String: CGPoint]
    private let usesSemanticSpans: Bool

    static let readingPrefix = "atlas:reading:"

    private let symbolGraph: SymbolGraphIndex
    private let reviewSteps: [AtlasReviewStep]
    private var cachedNeighborhood: SymbolNeighborhood? {
        // note: whenever the graph layout is invalidated or rebuilt, edges must rebuild too
        didSet { lastRenderedGraphSymbol = nil }
    }
    private var reviewOutlineNode: SCNNode?
    /// What the review map shows; set by the viewer whenever the review state changes.
    var reviewMapState: (steps: [AtlasReviewStep], current: Int?, visited: Set<String>) = ([], nil, []) {
        didSet { if cachedNeighborhood?.focusID == SymbolGraphIndex.reviewMapID { cachedNeighborhood = nil } }
    }
    private static let maxGlyphBuildsPerPass = 6
    /// True when the last update left visible text unbuilt; the host should update again soon.
    private(set) var hasPendingGlyphWork = false
    /// Focus blocks shown whole instead of as a context window, by node id.
    var expandedGraphNodes: Set<String> = [] {
        didSet { if expandedGraphNodes != oldValue { cachedNeighborhood = nil } }
    }

    // MARK: - Runtime State & Bounded LRU Cache

    private var hasUpdated = false
    private var lastScale: CGFloat = 1.0
    private var activeGraphSymbol: String?
    private var lastRenderedGraphSymbol: String?
    private var lastEdgeWidth: CGFloat = 0

    private var activeAtlasKeys = Set<CacheKey>()
    private var activeGraphKeys = Set<CacheKey>()
    private var nodeCache: [CacheKey: SCNNode] = [:]
    private var cacheBytes: [CacheKey: Int] = [:]
    private var totalCacheBytes: Int = 0
    private var cacheOrder: [CacheKey: UInt64] = [:]
    private var cacheClock: UInt64 = 0
    private var mapLabels: MapLabelsOverlay?

    var cachedNodeCount: Int { nodeCache.count }
    var cachedTextureBytes: Int { totalCacheBytes + GlyphAtlas.shared.textureBytes }

    // MARK: - Typography & Layout Metrics

    private static let charWidth: CGFloat = CodeLayoutMetrics.charWidth
    private static let lineHeight: CGFloat = CodeLayoutMetrics.lineHeight
    private static let fileHeaderHeight: CGFloat = CodeLayoutMetrics.fileHeaderHeight
    private static let filePadding: CGFloat = CodeLayoutMetrics.filePadding
    private static let codeLeftInset: CGFloat = CodeLayoutMetrics.codeLeftInset
    private static let glyphChunkLines: Int = CodeLayoutMetrics.glyphChunkLines
    private static let dirHeaderHeight: CGFloat = 46.0

    // Semantic zoom thresholds (screen points per world unit)
    private static let symbolScaleThreshold: CGFloat = 0.14
    private static let sourceScaleThreshold: CGFloat = CodeLayoutMetrics.glyphFadeStart

    // Culling / memory caps for large repos
    private static let maxVisibleGlyphChunks = 120
    private static let maxVisibleGraphNodes = 280
    private static let maxVisibleGraphEdges = 1800
    private static let maxCachedNodes = 360
    private static let maxCacheBytes = 128 * 1024 * 1024

    // MARK: - Init

    init(index: AtlasIndex) {
        self.scene = SCNScene()
        self.scene.background.contents = Theme.bg

        let cam = SCNCamera()
        cam.usesOrthographicProjection = true
        cam.projectionDirection = .vertical
        cam.zNear = 1
        cam.zFar = 500
        cam.orthographicScale = 500
        self.camera = cam

        let camNode = SCNNode()
        camNode.name = "camera"
        camNode.camera = cam
        camNode.position = SCNVector3(0, 0, 100)
        self.cameraNode = camNode
        self.scene.rootNode.addChildNode(camNode)

        self.atlasRoot = SCNNode()
        self.atlasRoot.name = "atlasRoot"
        self.scene.rootNode.addChildNode(self.atlasRoot)

        self.atlasBackdropNode = SCNNode()
        self.atlasBackdropNode.name = "atlasBackdrop"
        self.atlasRoot.addChildNode(self.atlasBackdropNode)

        self.atlasStripsRoot = SCNNode()
        self.atlasStripsRoot.name = "atlasStrips"
        self.atlasRoot.addChildNode(self.atlasStripsRoot)

        self.atlasCallsRoot = SCNNode()
        self.atlasCallsRoot.name = "atlasCalls"
        self.atlasCallsRoot.isHidden = true
        self.atlasRoot.addChildNode(self.atlasCallsRoot)

        self.graphRoot = SCNNode()
        self.graphRoot.name = "graphRoot"
        self.graphRoot.isHidden = true
        self.scene.rootNode.addChildNode(self.graphRoot)

        self.graphFallbackNode = SCNNode()
        self.graphFallbackNode.position = SCNVector3(0, 0, 0.0)
        self.graphFallbackNode.renderingOrder = -5
        self.graphRoot.addChildNode(self.graphFallbackNode)

        self.graphEdgesNode = SCNNode()
        self.graphEdgesNode.position = SCNVector3(0, 0, 0.01)
        self.graphEdgesNode.renderingOrder = 0
        self.graphRoot.addChildNode(self.graphEdgesNode)

        // Build pure-data layouts
        let atlas = Self.buildAtlasLayout(index: index)
        self.files = atlas.files
        self.directories = atlas.directories
        self.atlasBounds = atlas.bounds
        self.fileGrid = atlas.fileGrid
        self.dirGrid = atlas.dirGrid
        self.fileIndexByPath = atlas.fileIndexByPath
        self.symbolIndexByID = atlas.symbolIndexByID
        self.atlasSymbolPos = atlas.symbolPositions
        self.usesSemanticSpans = index.refs != nil

        // Build persistent GPU geometry for all code strips, backdrops, symbol bars, and call highlights once
        let dirQuads = atlas.directories.map { ($0.frame, Theme.rgbaFloat(Theme.dirHeaderFill)) }
        var diffMarks: [String: [UInt8]] = [:]
        for file in index.files {
            if let diff = file.diff { diffMarks[file.path] = Array(diff.utf8) }
        }
        let fileInputs = atlas.files.map { f -> PersistentCodeFileInput in
            var symBars = f.symbols.map { sym -> (CGRect, SIMD4<Float>) in
                let bar = CGRect(x: f.frame.minX + 3, y: sym.frame.minY, width: 3.5, height: sym.frame.height)
                return (bar, Theme.rgbaFloat(sym.color.withAlphaComponent(0.72)))
            }
            symBars.append(contentsOf: Self.diffBands(marks: diffMarks[f.path] ?? [], frame: f.frame))
            var callRects: [CGRect] = []
            for calls in f.callsByLine.values {
                for c in calls { callRects.append(c.worldRect) }
            }
            return PersistentCodeFileInput(
                frame: f.frame,
                lines: f.lines,
                accentColor: Theme.rgbaFloat(f.accentColor),
                symbolBars: symBars,
                callRects: callRects
            )
        }
        let persistent = CodeAtlasGeometry.buildPersistentLayers(
            directoryQuads: dirQuads,
            dirBorder: Theme.rgbaFloat(Theme.dirBorder),
            dirHeaderHeight: Self.dirHeaderHeight,
            files: fileInputs,
            cardFill: Theme.rgbaFloat(Theme.cardFill),
            cardHeaderFill: Theme.rgbaFloat(Theme.cardHeaderFill),
            cardBorder: Theme.rgbaFloat(Theme.cardBorder),
            callUnderlineColor: Theme.rgbaFloat(Theme.callUnderline)
        )
        for node in persistent.backdropNodes { self.atlasBackdropNode.addChildNode(node) }
        for node in persistent.stripNodes { self.atlasStripsRoot.addChildNode(node) }
        for node in persistent.callHighlightNodes { self.atlasCallsRoot.addChildNode(node) }
        self.stripMaterial = persistent.stripMaterial
        self.callMaterial = persistent.callMaterial
        self.glyphMaterial = GlyphAtlas.shared.makeMaterial()
        self.graphStripMaterial = ContextualSourceSheetRenderer.makeSolidMaterial()
        self.graphGlyphMaterial = GlyphAtlas.shared.makeMaterial()

        self.symbolGraph = SymbolGraphIndex(index: index)
        self.reviewSteps = index.review ?? []
    }

    // MARK: - Public Contract

    func symbolNeighborhood(for symbolID: String) -> SymbolNeighborhood? {
        neighborhood(for: symbolID)
    }

    func initialCamera(graphSymbol: String? = nil, viewport: CGSize) -> (CGPoint, CGFloat) {
        let bounds: CGRect
        if let graphSymbol {
            bounds = neighborhood(for: graphSymbol)?.bounds ?? .zero
        } else {
            bounds = atlasBounds
        }
        return fittedCamera(bounds: bounds, viewport: viewport)
    }

    func folderCamera(path: String, viewport: CGSize) -> (CGPoint, CGFloat)? {
        var bounds = CGRect.null
        for directory in directories where directory.name == path || directory.name.hasPrefix(path + "/") {
            bounds = bounds.union(directory.frame)
        }
        guard !bounds.isNull else { return nil }
        return fittedCamera(bounds: bounds, viewport: viewport)
    }

    private func fittedCamera(bounds: CGRect, viewport: CGSize) -> (CGPoint, CGFloat) {
        guard !bounds.isEmpty, viewport.width > 0, viewport.height > 0 else {
            return (.zero, 1.0)
        }
        let center = CGPoint(x: bounds.midX, y: bounds.midY)
        let margin: CGFloat = 0.88
        let sx = (viewport.width * margin) / max(bounds.width, 1)
        let sy = (viewport.height * margin) / max(bounds.height, 1)
        let scale = max(1e-4, min(min(sx, sy), 1.4))
        return (center, scale)
    }

    /// Atlas-to-focus blend: 0 shows the atlas as seen from `atlasCenter`/`atlasScale`, 1 the settled neighborhood.
    struct FocusTransition {
        let atlasCenter: CGPoint
        let atlasScale: CGFloat
        var progress: CGFloat
        var dissolveOnly = false
    }
    var focusTransition: FocusTransition?

    private static func smoothstep(_ a: CGFloat, _ b: CGFloat, _ x: CGFloat) -> CGFloat {
        let t = max(0, min(1, (x - a) / (b - a)))
        return t * t * (3 - 2 * t)
    }

    // note: ease-out with ~3% overshoot so blocks settle instead of stopping dead
    private static func settleEase(_ t: CGFloat) -> CGFloat {
        let c: CGFloat = 0.9
        let u = t - 1
        return 1 + (c + 1) * u * u * u + c * u * u
    }

    func update(center: CGPoint, scale: CGFloat, viewport: CGSize, graphSymbol: String? = nil) {
        let safeScale = max(scale, 1e-4)
        let safeW = max(viewport.width, 1)
        let safeH = max(viewport.height, 1)

        hasUpdated = true
        lastScale = safeScale
        activeGraphSymbol = graphSymbol
        let isGraph = graphSymbol != nil

        // note: disable implicit SceneKit animations so camera tracking is 1:1
        SCNTransaction.begin()
        SCNTransaction.disableActions = true
        defer { SCNTransaction.commit() }

        cameraNode.position = SCNVector3(Double(center.x), Double(center.y), 100.0)
        camera.orthographicScale = Double(safeH / (2.0 * safeScale))

        let transition = isGraph ? focusTransition : nil
        atlasRoot.isHidden = isGraph && transition == nil
        graphRoot.isHidden = !isGraph
        if let tr = transition {
            // The camera sits in neighborhood space, so the atlas is re-posed to look as it did before the click.
            let k = tr.atlasScale / safeScale
            atlasRoot.scale = SCNVector3(Double(k), Double(k), 1)
            atlasRoot.position = SCNVector3(
                Double(center.x - tr.atlasCenter.x * k), Double(center.y - tr.atlasCenter.y * k), 0)
            atlasRoot.opacity = 1 - Self.smoothstep(0, 0.6, tr.progress)
        } else {
            atlasRoot.scale = SCNVector3(1, 1, 1)
            atlasRoot.position = SCNVector3(0, 0, 0)
            atlasRoot.opacity = 1
        }

        let worldW = safeW / safeScale
        let worldH = safeH / safeScale
        let padX = worldW * 0.18
        let padY = worldH * 0.18
        let visibleRect = CGRect(
            x: center.x - worldW * 0.5 - padX,
            y: center.y - worldH * 0.5 - padY,
            width: worldW + padX * 2,
            height: worldH + padY * 2
        )

        let viewRect = CGRect(x: center.x - worldW * 0.5, y: center.y - worldH * 0.5, width: worldW, height: worldH)
        if let graphSymbol {
            updateContextualGraph(
                symbolID: graphSymbol, visibleRect: visibleRect, viewRect: viewRect,
                center: center, scale: safeScale, transition: transition)
        } else {
            updateAtlas(visibleRect: visibleRect, center: center, scale: safeScale)
        }

        var labelRect = visibleRect
        var labelCenter = center
        var labelScale = safeScale
        if let tr = transition {
            let aw = safeW / tr.atlasScale
            let ah = safeH / tr.atlasScale
            labelRect = CGRect(
                x: tr.atlasCenter.x - aw * 0.68, y: tr.atlasCenter.y - ah * 0.68, width: aw * 1.36, height: ah * 1.36)
            labelCenter = tr.atlasCenter
            labelScale = tr.atlasScale
            updateAtlas(visibleRect: labelRect, center: labelCenter, scale: labelScale)
        }

        evictCacheIfNeeded()
        let flowOpacity: CGFloat = transition.map { Self.smoothstep(0.6, 1, $0.progress) } ?? 1
        updateMapLabels(
            visibleRect: labelRect,
            center: labelCenter,
            scale: labelScale,
            viewport: CGSize(width: safeW, height: safeH),
            graph: isGraph && transition == nil,
            graphSymbol: graphSymbol,
            flowCenter: center,
            flowScale: safeScale,
            flowOpacity: flowOpacity
        )
    }

    func hitTarget(at world: CGPoint, graphSymbol: String? = nil) -> AtlasHitTarget? {
        guard world.x.isFinite, world.y.isFinite else { return nil }
        if let graphSymbol {
            guard let id = neighborhood(for: graphSymbol)?.nodeID(at: world) else { return nil }
            return .graphNode(id: id)
        }
        return resolveAtlasHit(at: world)?.target
    }

    private func resolveAtlasHit(at world: CGPoint) -> ResolvedAtlasHit? {
        // 0. Top-most sticky breadcrumb label
        if let stickyHit = mapLabels?.hitTarget(at: world, stickyOnly: true) {
            return .hit(stickyHit.target)
        }

        let candidates = fileGrid.query(point: world)
        let containingFileIdx = candidates.first(where: { files[$0].frame.contains(world) })

        // 1. Source token hit testing (UTF-16 column spans on 1-based lines)
        if let fileIdx = containingFileIdx, !hasUpdated || lastScale >= Self.sourceScaleThreshold {
            if usesSemanticSpans {
                if let tokenHit = semanticTokenHit(at: world, in: files[fileIdx]) {
                    return tokenHit
                }
            } else if let call = callSpan(at: world, in: files[fileIdx]) {
                return .hit(.callSite(targetID: call.to))
            }
        }

        // 2. Clickable map labels (file headers and symbol badges), including outside underlying file
        if let labelHit = mapLabels?.hitTarget(at: world) {
            return .hit(labelHit.target)
        }

        guard let fileIdx = containingFileIdx else { return nil }
        let file = files[fileIdx]

        // 3. Innermost symbol body hit testing (legacy always at symbol scale; semantic only below source scale)
        let allowSymbolBodyHit = !usesSemanticSpans || (hasUpdated && lastScale < Self.sourceScaleThreshold)
        if allowSymbolBodyHit && (!hasUpdated || lastScale >= Self.symbolScaleThreshold) {
            var best: SymbolLayout?
            var bestSpan = Int.max
            for sym in file.symbols where sym.frame.contains(world) {
                let span = sym.endLine - sym.startLine
                if span < bestSpan {
                    bestSpan = span
                    best = sym
                }
            }
            if let best {
                return .hit(.symbol(id: best.id))
            }
        }

        // 4. File card hit
        return .hit(.file(path: file.path))
    }

    func hoverInfo(at world: CGPoint, graphSymbol: String? = nil) -> AtlasHoverInfo? {
        guard world.x.isFinite, world.y.isFinite else { return nil }

        if let graphSymbol {
            guard let neighborhood = neighborhood(for: graphSymbol),
                  let id = neighborhood.nodeID(at: world),
                  let node = neighborhood.nodes.first(where: { $0.id == id }) else {
                return nil
            }
            let roleText: String
            switch node.role {
            case .focus: roleText = "focus"
            case .incoming: roleText = "caller"
            case .outgoing: roleText = "callee"
            case .bidirectional: roleText = "mutual"
            }
            if graphSymbol.hasPrefix(Self.readingPrefix) {
                let locText = node.line.map { "\(node.filePath):\($0)" } ?? (node.filePath.isEmpty ? "external" : node.filePath)
                return AtlasHoverInfo(
                    target: .graphNode(id: id),
                    name: node.name,
                    kind: node.kind.isEmpty ? roleText : node.kind,
                    location: locText,
                    hint: "Click to zoom to block",
                    accentColor: node.kindColor,
                    highlightWorldRect: node.frame,
                    isClickable: true
                )
            }
            let hasSource = position(of: id, graphSymbol: nil) != nil
            let locText: String
            if let loc = symbolIndexByID[id] {
                let sym = files[loc.fileIdx].symbols[loc.symIdx]
                locText = "\(files[loc.fileIdx].path):\(RealLines.of(files[loc.fileIdx].path, sym.startLine))"
            } else if let refLoc = symbolGraph.referenceLocation(for: id) {
                locText = "\(refLoc.file):\(RealLines.of(refLoc.file, refLoc.line))"
            } else {
                locText = node.filePath.isEmpty ? "external" : node.filePath
            }
            return AtlasHoverInfo(
                target: .graphNode(id: id),
                name: node.name,
                kind: "\(roleText) · \(node.kind)",
                location: locText,
                hint: hasSource ? "Click to open in source" : "External symbol",
                accentColor: node.kindColor,
                highlightWorldRect: node.frame,
                isClickable: hasSource
            )
        }

        // Reuse resolveAtlasHit(at:) as the single resolver so hover and click always agree
        if let resolved = resolveAtlasHit(at: world) {
            switch resolved {
            case .semanticDeclaration(let symID, let rect):
                guard let loc = symbolIndexByID[symID] else { return nil }
                let file = files[loc.fileIdx]
                let sym = file.symbols[loc.symIdx]
                let (l0, l1) = (RealLines.of(file.path, sym.startLine), RealLines.of(file.path, sym.endLine))
                let lineRange = l0 == l1 ? "\(l0)" : "\(l0)–\(l1)"
                return AtlasHoverInfo(
                    target: .symbol(id: symID),
                    name: sym.name,
                    kind: sym.kind,
                    location: "\(file.path):\(lineRange)",
                    hint: "Click to inspect references",
                    accentColor: sym.color,
                    highlightWorldRect: rect,
                    isClickable: true
                )

            case .semanticReference(let targetID, let rect, let isCall):
                let rolePrefix = isCall ? "call" : "ref"
                if let loc = symbolIndexByID[targetID] {
                    let targetFile = files[loc.fileIdx]
                    let targetSym = targetFile.symbols[loc.symIdx]
                    return AtlasHoverInfo(
                        target: .symbol(id: targetID),
                        name: targetSym.name,
                        kind: "\(rolePrefix) · \(targetSym.kind)",
                        location: "\(targetFile.path):\(RealLines.of(targetFile.path, targetSym.startLine))",
                        hint: "Click to inspect references",
                        accentColor: isCall ? Theme.callUnderline : targetSym.color,
                        highlightWorldRect: rect,
                        isClickable: true
                    )
                }
                let fallbackName = targetID.split(separator: "#").last.map(String.init)
                    ?? targetID.split(separator: ".").last.map(String.init)
                    ?? targetID
                let canFocus = symbolGraph.contains(targetID)
                return AtlasHoverInfo(
                    target: .symbol(id: targetID),
                    name: fallbackName,
                    kind: rolePrefix,
                    location: targetID,
                    hint: canFocus ? "Click to inspect references" : "External reference",
                    accentColor: Theme.callUnderline,
                    highlightWorldRect: rect,
                    isClickable: canFocus
                )

            case .hit(let hit):
                switch hit {
                case .callSite(let targetID):
                    var callRect: CGRect?
                    if let fIdx = fileGrid.query(point: world).first(where: { files[$0].frame.contains(world) }),
                       let call = callSpan(at: world, in: files[fIdx]) {
                        callRect = call.worldRect
                    }
                    if let loc = symbolIndexByID[targetID] {
                        let targetFile = files[loc.fileIdx]
                        let targetSym = targetFile.symbols[loc.symIdx]
                        return AtlasHoverInfo(
                            target: hit,
                            name: targetSym.name,
                            kind: "call · \(targetSym.kind)",
                            location: "\(targetFile.path):\(RealLines.of(targetFile.path, targetSym.startLine))",
                            hint: "Click to jump to definition",
                            accentColor: Theme.callUnderline,
                            highlightWorldRect: callRect,
                            isClickable: true
                        )
                    }
                    let fallbackName = targetID.split(separator: "#").last.map(String.init)
                        ?? targetID.split(separator: ".").last.map(String.init)
                        ?? targetID
                    return AtlasHoverInfo(
                        target: hit,
                        name: fallbackName,
                        kind: "call",
                        location: targetID,
                        hint: position(of: targetID, graphSymbol: nil) != nil ? "Click to jump to definition" : "External call target",
                        accentColor: Theme.callUnderline,
                        highlightWorldRect: callRect,
                        isClickable: position(of: targetID, graphSymbol: nil) != nil
                    )

                case .symbol(let id):
                    if let loc = symbolIndexByID[id] {
                        let file = files[loc.fileIdx]
                        let sym = file.symbols[loc.symIdx]
                        let (l0, l1) = (RealLines.of(file.path, sym.startLine), RealLines.of(file.path, sym.endLine))
                let lineRange = l0 == l1 ? "\(l0)" : "\(l0)–\(l1)"
                        return AtlasHoverInfo(
                            target: hit,
                            name: sym.name,
                            kind: sym.kind,
                            location: "\(file.path):\(lineRange)",
                            hint: usesSemanticSpans ? "Click to inspect references" : "Click to open call graph",
                            accentColor: sym.color,
                            highlightWorldRect: sym.frame,
                            isClickable: true
                        )
                    }
                    return nil

                case .file(let path):
                    guard let fIdx = fileIndexByPath[path] else { return nil }
                    let file = files[fIdx]
                    let symSummary = file.symbols.count == 1 ? "1 symbol" : "\(file.symbols.count) symbols"
                    let kindLabel = file.layer.badgeText.map { "\($0) · file" } ?? "file"
                    return AtlasHoverInfo(
                        target: hit,
                        name: file.fileName,
                        kind: kindLabel,
                        location: "\(file.path) · \(file.lines.count) lines · \(symSummary)",
                        hint: "Click to zoom to file",
                        accentColor: file.accentColor,
                        highlightWorldRect: file.frame,
                        isClickable: true
                    )

                case .graphNode:
                    return nil
                }
            }
        }

        // Folder label or folder region hover when not over a file/symbol/call target
        let dirIdx: Int?
        if let labelDir = mapLabels?.directoryHit(at: world) {
            dirIdx = labelDir.dirIndex
        } else {
            dirIdx = dirGrid.query(point: world).first(where: { directories[$0].frame.contains(world) })
        }
        guard let dIdx = dirIdx, directories.indices.contains(dIdx) else { return nil }
        let dir = directories[dIdx]
        if directories.count == 1 && dir.name == "." { return nil }
        let fileWord = dir.fileCount == 1 ? "file" : "files"
        let symWord = dir.symbolCount == 1 ? "symbol" : "symbols"
        return AtlasHoverInfo(
            target: nil,
            name: dir.name == "." ? "root" : dir.name,
            kind: "folder",
            location: "\(dir.fileCount) \(fileWord) · \(dir.symbolCount) \(symWord) · \(dir.totalLines) lines",
            hint: "Folder region · zoom in to inspect files",
            accentColor: Theme.dirAccent,
            highlightWorldRect: dir.frame,
            isClickable: false
        )
    }

    private func semanticTokenHit(at world: CGPoint, in file: FileLayout) -> ResolvedAtlasHit? {
        let topOfCode = file.frame.maxY - Self.fileHeaderHeight - Self.filePadding
        let dy = topOfCode - world.y
        guard dy >= 0 else { return nil }
        let line = Int(floor(dy / Self.lineHeight)) + 1
        let decls = file.declsByLine[line]
        let refs = file.refsByLine[line]
        let calls = file.callsByLine[line]

        if let decl = decls?.first(where: { $0.worldRect.contains(world) }) {
            return .semanticDeclaration(symID: decl.symID, rect: decl.worldRect)
        }
        if let ref = refs?.first(where: { $0.worldRect.contains(world) }) {
            return .semanticReference(targetID: ref.to, rect: ref.worldRect, isCall: ref.isCall)
        }
        if let call = calls?.first(where: { $0.worldRect.contains(world) }) {
            return .semanticReference(targetID: call.to, rect: call.worldRect, isCall: true)
        }

        if let decl = decls?.first(where: { $0.worldRect.insetBy(dx: -2, dy: -1).contains(world) }) {
            return .semanticDeclaration(symID: decl.symID, rect: decl.worldRect)
        }
        if let ref = refs?.first(where: { $0.worldRect.insetBy(dx: -2, dy: -1).contains(world) }) {
            return .semanticReference(targetID: ref.to, rect: ref.worldRect, isCall: ref.isCall)
        }
        if let call = calls?.first(where: { $0.worldRect.insetBy(dx: -2, dy: -1).contains(world) }) {
            return .semanticReference(targetID: call.to, rect: call.worldRect, isCall: true)
        }

        return nil
    }

    private func callSpan(at world: CGPoint, in file: FileLayout) -> CallSpan? {
        let topOfCode = file.frame.maxY - Self.fileHeaderHeight - Self.filePadding
        let dy = topOfCode - world.y
        guard dy >= 0 else { return nil }
        let line = Int(floor(dy / Self.lineHeight)) + 1
        guard let calls = file.callsByLine[line] else { return nil }
        if let exact = calls.first(where: { $0.worldRect.contains(world) }) {
            return exact
        }
        return calls.first(where: { $0.worldRect.insetBy(dx: -2, dy: -1).contains(world) })
    }

    func target(at world: CGPoint, graphSymbol: String? = nil) -> String? {
        hitTarget(at: world, graphSymbol: graphSymbol)?.id
    }

    func position(of id: String, graphSymbol: String? = nil) -> CGPoint? {
        if let graphSymbol {
            return neighborhood(for: graphSymbol)?.position(of: id)
        } else {
            if let pt = atlasSymbolPos[id] { return pt }
            if let refLoc = symbolGraph.referenceLocation(for: id),
               let pt = sourcePosition(filePath: refLoc.file, line: refLoc.line) {
                return pt
            }
            if let idx = fileIndexByPath[id] {
                let f = files[idx].frame
                let jumpOffset = min(f.height * 0.5, 16 * Self.lineHeight)
                return CGPoint(x: f.midX, y: f.maxY - jumpOffset)
            }
            return nil
        }
    }

    func arrivalRect(for id: String, graphSymbol: String?) -> CGRect? {
        if let graphSymbol {
            guard let node = neighborhood(for: graphSymbol)?.nodes.first(where: { $0.id == id })
            else { return nil }
            guard let block = node.sourceBlock else { return node.frame }
            let layout = ContextualSourceSheetLayout(
                frameSize: node.frame.size, firstLine: block.firstLine,
                lineCount: block.lines.count, highlightLine: block.highlightLine)
            return layout.highlightRect?.offsetBy(dx: node.frame.minX, dy: node.frame.minY)
        }
        if let (fileIdx, symIdx) = symbolIndexByID[id] {
            let file = files[fileIdx]
            let line = file.symbols[symIdx].startLine
            return blockRect(file: file.path, startLine: line, endLine: line)
        }
        if let ref = symbolGraph.referenceLocation(for: id) {
            return blockRect(file: ref.file, startLine: ref.line, endLine: ref.line)
        }
        return nil
    }

    /// World rect of a run of lines in a file sheet, full sheet width.
    func blockRect(file: String, startLine: Int, endLine: Int) -> CGRect? {
        guard let idx = fileIndexByPath[file] else { return nil }
        let frame = files[idx].frame
        let top = frame.maxY - Self.fileHeaderHeight - Self.filePadding - CGFloat(max(1, startLine) - 1) * Self.lineHeight
        let height = CGFloat(max(1, endLine - startLine + 1)) * Self.lineHeight
        return CGRect(x: frame.minX, y: top - height, width: frame.width, height: height)
    }

    /// Outlines the block being reviewed. Rebuilt only when the step changes.
    func setReviewHighlight(_ rect: CGRect?) {
        guard let rect else {
            reviewOutlineNode?.removeFromParentNode()
            reviewOutlineNode = nil
            return
        }
        let accent = NSColor(srgbRed: 0.98, green: 0.78, blue: 0.30, alpha: 1)
        let line: CGFloat = 2
        let quads: [(CGRect, NSColor)] = [
            (rect, accent.withAlphaComponent(0.02)),
            (CGRect(x: rect.minX, y: rect.minY, width: 4, height: rect.height), accent),
            (CGRect(x: rect.minX, y: rect.maxY - line, width: rect.width, height: line), accent.withAlphaComponent(0.7)),
            (CGRect(x: rect.minX, y: rect.minY, width: rect.width, height: line), accent.withAlphaComponent(0.7)),
            (CGRect(x: rect.maxX - line, y: rect.minY, width: line, height: rect.height), accent.withAlphaComponent(0.7)),
        ]
        let node = reviewOutlineNode ?? SCNNode()
        node.geometry = SymbolGraphRenderer.makeBatchedQuadsGeometry(quads)
        node.position = SCNVector3(0, 0, 0.004)
        // note: above the sheet backdrop, below strips and glyphs
        node.renderingOrder = -4
        if node.parent == nil { atlasRoot.addChildNode(node) }
        reviewOutlineNode = node
    }

    func sourcePosition(filePath: String, line: Int) -> CGPoint? {
        guard let idx = fileIndexByPath[filePath] else { return nil }
        let file = files[idx]
        let lineCount = max(1, file.lines.count)
        let clampedLine = max(1, min(line, lineCount))
        let topOfCode = file.frame.maxY - Self.fileHeaderHeight - Self.filePadding
        let lineCenterY = topOfCode - (CGFloat(clampedLine) - 0.5) * Self.lineHeight
        return CGPoint(x: file.frame.midX, y: lineCenterY)
    }

    static let diffAdded = SIMD4<Float>(0.20, 0.72, 0.36, 1)
    static let diffRemoved = SIMD4<Float>(0.94, 0.30, 0.30, 1)
    static let diffFold = SIMD4<Float>(0.03, 0.04, 0.06, 0.55)
    /// Unchanged code shown because it uses something the change touched.
    static let diffContext = SIMD4<Float>(0.42, 0.60, 0.98, 1)
    // note: quieter than the change itself so green and red stay the loudest thing on the sheet
    static let diffContextAlpha: Float = 0.02
    // note: blending is linear, so a small alpha already reads as a clear tint on the dark sheet
    static let diffBandAlpha: Float = 0.05

    /// Inline-diff backgrounds for a file sheet: one band per run of added or removed lines, plus a gutter bar.
    private static func diffBands(marks: [UInt8], frame: CGRect) -> [(CGRect, SIMD4<Float>)] {
        var bands: [(CGRect, SIMD4<Float>)] = []
        let top = frame.maxY - fileHeaderHeight - filePadding
        var i = 0
        while i < marks.count {
            let mark = marks[i]
            var j = i + 1
            while j < marks.count, marks[j] == mark { j += 1 }
            let y = top - CGFloat(j) * lineHeight
            let h = CGFloat(j - i) * lineHeight
            let band = CGRect(x: frame.minX + 1, y: y, width: frame.width - 2, height: h)
            if mark == 43 || mark == 45 {
                let color = mark == 43 ? diffAdded : diffRemoved
                bands.append((band, SIMD4<Float>(color.x, color.y, color.z, diffBandAlpha)))
                bands.append((CGRect(x: frame.minX, y: y, width: 3, height: h), color))
            } else if mark == 126 {
                bands.append((band, diffFold))
            } else if mark == 99 {
                bands.append((band, SIMD4<Float>(diffContext.x, diffContext.y, diffContext.z, diffContextAlpha)))
                bands.append((CGRect(x: frame.minX, y: y, width: 3, height: h), diffContext))
            }
            i = j
        }
        return bands
    }

    private static func joinTags(_ a: String?, _ b: String?) -> String? {
        let parts = [a, b].compactMap { $0 }
        return parts.isEmpty ? nil : parts.joined(separator: "  ·  ")
    }

    /// The foldable focus block whose header tag is under `world`, if any.
    func foldToggleTarget(at world: CGPoint, graphSymbol: String) -> String? {
        guard let graph = neighborhood(for: graphSymbol) else { return nil }
        return graph.nodes.first { node in
            guard node.fold != .none, node.sourceBlock != nil else { return false }
            let header = CGRect(
                x: node.frame.maxX - 190, y: node.frame.maxY - CodeLayoutMetrics.fileHeaderHeight,
                width: 190, height: CodeLayoutMetrics.fileHeaderHeight)
            return header.contains(world)
        }?.id
    }

    private func neighborhood(for symbolID: String) -> SymbolNeighborhood? {
        if let cached = cachedNeighborhood, cached.focusID == symbolID {
            return cached
        }
        let built: SymbolNeighborhood?
        if symbolID.hasPrefix("atlas:flow:") {
            built = symbolGraph.flow(
                mode: String(symbolID.dropFirst("atlas:flow:".count)), expanded: expandedGraphNodes)
        } else if symbolID.hasPrefix(Self.readingPrefix) {
            let stepID = String(symbolID.dropFirst(Self.readingPrefix.count))
            built = reviewSteps.first(where: { $0.id == stepID }).flatMap {
                symbolGraph.reading($0, expanded: expandedGraphNodes)
            }
        } else if symbolID == SymbolGraphIndex.reviewMapID {
            built = symbolGraph.reviewMap(
                steps: reviewMapState.steps, current: reviewMapState.current, visited: reviewMapState.visited)
        } else {
            built = symbolGraph.neighborhood(for: symbolID, expanded: expandedGraphNodes)
        }
        guard let built else { return nil }
        cachedNeighborhood = built
        return built
    }

    // MARK: - Atlas Scene Update & Continuous GPU LOD

    private func updateAtlas(visibleRect: CGRect, center: CGPoint, scale: CGFloat) {
        let fadeStart = CodeLayoutMetrics.glyphFadeStart
        let fadeEnd = CodeLayoutMetrics.glyphFadeEnd
        let rawT = max(0, min(1, (scale - fadeStart) / (fadeEnd - fadeStart)))
        let smoothT = rawT * rawT * (3 - 2 * rawT)

        let stripAlpha = 1.0 - smoothT
        let glyphAlpha = smoothT

        stripMaterial.transparency = stripAlpha
        atlasStripsRoot.isHidden = stripAlpha <= 0.005

        callMaterial.transparency = glyphAlpha
        atlasCallsRoot.isHidden = glyphAlpha <= 0.005

        glyphMaterial.transparency = glyphAlpha

        var nextActive = Set<CacheKey>()
        var builtThisPass = 0
        hasPendingGlyphWork = false

        if glyphAlpha > 0.005 {
            let visibleFileIndices = fileGrid.query(rect: visibleRect)
            let sortedFiles: [Int]
            if visibleFileIndices.count > 48 {
                sortedFiles = visibleFileIndices.sorted {
                    distSq(files[$0].frame, center) < distSq(files[$1].frame, center)
                }
            } else {
                sortedFiles = visibleFileIndices
            }

            var chunkCount = 0
            for fIdx in sortedFiles {
                if chunkCount >= Self.maxVisibleGlyphChunks { break }
                let file = files[fIdx]
                let topOfCode = file.frame.maxY - Self.fileHeaderHeight - Self.filePadding
                let totalLines = max(1, file.lines.count)
                let totalChunks = (totalLines + Self.glyphChunkLines - 1) / Self.glyphChunkLines

                let firstVisibleLine = max(1, Int(floor((topOfCode - visibleRect.maxY) / Self.lineHeight)) + 1)
                let lastVisibleLine = min(totalLines, Int(ceil((topOfCode - visibleRect.minY) / Self.lineHeight)) + 1)
                if firstVisibleLine > lastVisibleLine { continue }

                let firstChunk = max(0, (firstVisibleLine - 1) / Self.glyphChunkLines)
                let lastChunk = min(totalChunks - 1, (lastVisibleLine - 1) / Self.glyphChunkLines)
                let maxDrawCols = max(1, Int((file.frame.width - Self.codeLeftInset - Self.filePadding) / Self.charWidth))

                for cIdx in firstChunk...lastChunk {
                    if chunkCount >= Self.maxVisibleGlyphChunks { break }
                    let startLine = cIdx * Self.glyphChunkLines + 1
                    let endLine = min(totalLines, startLine + Self.glyphChunkLines - 1)
                    let chunkH = CGFloat(endLine - startLine + 1) * Self.lineHeight
                    let chunkY = topOfCode - CGFloat(startLine - 1) * Self.lineHeight - chunkH
                    let chunkFrame = CGRect(x: file.frame.minX, y: chunkY, width: file.frame.width, height: chunkH)
                    guard chunkFrame.intersects(visibleRect) else { continue }

                    let key = CacheKey.atlasGlyphChunk(fIdx, cIdx)
                    if nodeCache[key] == nil {
                        // perf: a chunk costs ~0.7 ms to build; spread a screenful over frames instead of hitching
                        if builtThisPass >= Self.maxGlyphBuildsPerPass {
                            hasPendingGlyphWork = true
                            continue
                        }
                        builtThisPass += 1
                    }
                    let node = cachedGlyphNode(for: key) {
                        CodeAtlasGeometry.buildGlyphChunkNode(
                            lines: file.lines,
                            startLine: startLine,
                            endLine: endLine,
                            codeOriginX: file.frame.minX + Self.codeLeftInset,
                            topOfCodeY: topOfCode,
                            maxDrawCols: maxDrawCols,
                            material: self.glyphMaterial
                        )
                    }
                    if let node {
                        chunkCount += 1
                        nextActive.insert(key)
                        if node.parent == nil { atlasRoot.addChildNode(node) }
                    }
                }
            }
        }

        for oldKey in activeAtlasKeys where !nextActive.contains(oldKey) {
            nodeCache[oldKey]?.removeFromParentNode()
        }
        activeAtlasKeys = nextActive
    }

    // MARK: - Contextual Graph Scene Update

    /// Where a focus sheet sits at progress 0: over its real block in the (re-posed) atlas, or just past the
    /// viewport edge in that block's direction when the block is off screen.
    private func transitionStart(
        for block: AtlasSourceBlock, frame: CGRect, viewRect: CGRect, center: CGPoint, k: CGFloat,
        atlasCenter: CGPoint
    ) -> CGPoint? {
        guard let fileIdx = fileIndexByPath[block.file] else { return nil }
        let file = files[fileIdx]
        let layout = ContextualSourceSheetLayout(
            frameSize: frame.size, firstLine: block.firstLine, lineCount: block.lines.count,
            highlightLine: block.highlightLine)
        let atlasX = file.frame.minX + Self.codeLeftInset
        let atlasY = file.frame.maxY - Self.fileHeaderHeight - Self.filePadding
            - CGFloat(block.firstLine - 1) * Self.lineHeight
        var x = center.x + (atlasX - atlasCenter.x) * k - layout.codeOriginX * k
        var y = center.y + (atlasY - atlasCenter.y) * k - layout.topOfCodeY * k
        x = max(viewRect.minX - frame.width * k, min(viewRect.maxX, x))
        y = max(viewRect.minY - frame.height * k, min(viewRect.maxY, y))
        return CGPoint(x: x, y: y)
    }

    private func updateContextualGraph(
        symbolID: String, visibleRect: CGRect, viewRect: CGRect, center: CGPoint, scale: CGFloat,
        transition: FocusTransition?
    ) {
        guard let graph = neighborhood(for: symbolID) else {
            for oldKey in activeGraphKeys {
                nodeCache[oldKey]?.removeFromParentNode()
            }
            activeGraphKeys.removeAll()
            graphFallbackNode.geometry = nil
            graphEdgesNode.geometry = nil
            lastRenderedGraphSymbol = nil
            return
        }

        let progress = transition?.progress ?? 1
        let moves = transition != nil && transition?.dissolveOnly == false
        let startK = moves ? (transition!.atlasScale / scale) : 1
        let eased = moves ? Self.settleEase(progress) : 1
        let sheetScale = startK + (1 - startK) * eased
        let sheetOpacity: CGFloat = transition == nil
            ? 1 : (moves ? Self.smoothstep(0, 0.15, progress) : progress)
        let chromeOpacity: CGFloat = transition == nil ? 1 : Self.smoothstep(0.6, 1, progress)
        graphEdgesNode.opacity = chromeOpacity
        graphFallbackNode.opacity = chromeOpacity

        // note: LOD follows the size a sheet has on screen, which during the flight is not the camera scale
        // Focus is for reading, so settled sheets switch to glyphs earlier than the atlas does.
        let (stripAlpha, glyphAlpha) = ContextualSourceSheetRenderer.lodAlphas(
            for: scale * sheetScale * (1 + 0.35 * eased))
        graphStripMaterial.transparency = stripAlpha
        graphGlyphMaterial.transparency = glyphAlpha

        var nextActive = Set<CacheKey>()
        var fallbackQuads: [(CGRect, NSColor)] = []
        let drawTextured = 220 * scale >= 38
        var renderedCount = 0

        let isFlow = symbolID.hasPrefix("atlas:flow:")
        let isReading = symbolID.hasPrefix(Self.readingPrefix)
        let useFlowTitle = isFlow || isReading

        for nodeData in graph.nodes where transition != nil || nodeData.frame.intersects(visibleRect) {
            if let sourceBlock = nodeData.sourceBlock, !sourceBlock.lines.isEmpty {
                // note: source blocks always render as real code sheets (strips + glyphs + header), never one-line cards
                if renderedCount < Self.maxVisibleGraphNodes {
                    renderedCount += 1
                    let key = CacheKey.graphSourceSheet(
                        // note: the header text is baked into the sheet, so it is part of the identity
                        "\(nodeData.id)|\(nodeData.badgeText ?? "")|\(nodeData.foldLabel ?? "")\(isReading ? "|r|\(nodeData.subtitle ?? "")" : "")",
                        nodeData.role,
                        Int(nodeData.frame.width.rounded()),
                        Int(nodeData.frame.height.rounded()),
                        sourceBlock.firstLine,
                        sourceBlock.highlightLine
                    )
                    if let scnNode = cachedGlyphNode(for: key, create: {
                        ContextualSourceSheetRenderer.makeSheetNode(
                            frame: nodeData.frame,
                            role: nodeData.role,
                            source: sourceBlock,
                            badgeText: (!useFlowTitle && nodeData.role == .focus)
                                ? nodeData.badgeText : Self.joinTags(nodeData.badgeText, nodeData.foldLabel),
                            subtitle: (!useFlowTitle && nodeData.role == .focus)
                                ? Self.joinTags(nodeData.subtitle, nodeData.foldLabel) : nodeData.subtitle,
                            flowTitle: useFlowTitle ? nodeData.subtitle : nil,
                            remapRealLines: !isReading,
                            headerLine: isReading ? nodeData.line : nil,
                            stripMaterial: self.graphStripMaterial,
                            glyphMaterial: self.graphGlyphMaterial
                        )
                    }) {
                        nextActive.insert(key)
                        var origin = nodeData.frame.origin
                        if moves, let tr = transition,
                            let start = transitionStart(
                                for: sourceBlock, frame: nodeData.frame, viewRect: viewRect, center: center,
                                k: startK, atlasCenter: tr.atlasCenter)
                        {
                            origin = CGPoint(
                                x: start.x + (origin.x - start.x) * eased, y: start.y + (origin.y - start.y) * eased)
                        }
                        scnNode.position = SCNVector3(Double(origin.x), Double(origin.y), 0.0)
                        scnNode.scale = SCNVector3(Double(sheetScale), Double(sheetScale), 1)
                        scnNode.opacity = sheetOpacity
                        if scnNode.parent == nil { graphRoot.addChildNode(scnNode) }
                    }
                }
            } else if drawTextured && renderedCount < Self.maxVisibleGraphNodes {
                renderedCount += 1
                let key = CacheKey.graphNode(nodeData.id, nodeData.role)
                nextActive.insert(key)
                let scnNode = cachedNode(for: key) {
                    SymbolGraphRenderer.makePlaneNode(
                        frame: nodeData.frame,
                        z: 0.03,
                        renderingOrder: 5,
                        image: SymbolGraphRenderer.renderNodeImage(node: nodeData)
                    )
                }
                scnNode.position = SCNVector3(Double(nodeData.frame.midX), Double(nodeData.frame.midY), 0.03)
                if scnNode.parent == nil { graphRoot.addChildNode(scnNode) }
            } else {
                fallbackQuads.append((nodeData.frame, Theme.cardFill))
                let strip = CGRect(x: nodeData.frame.minX, y: nodeData.frame.minY, width: 6, height: nodeData.frame.height)
                fallbackQuads.append((strip, nodeData.kindColor))
            }
        }

        for oldKey in activeGraphKeys where !nextActive.contains(oldKey) {
            nodeCache[oldKey]?.removeFromParentNode()
        }
        activeGraphKeys = nextActive

        graphFallbackNode.geometry = fallbackQuads.isEmpty ? nil : SymbolGraphRenderer.makeBatchedQuadsGeometry(fallbackQuads)

        let worldStroke = max(1.2, min(4.5, 1.8 / scale))
        let quantizedWidth = (worldStroke * 4).rounded() / 4
        if symbolID != lastRenderedGraphSymbol || abs(quantizedWidth - lastEdgeWidth) > 0.01 {
            lastRenderedGraphSymbol = symbolID
            lastEdgeWidth = quantizedWidth
            if graph.edges.isEmpty {
                graphEdgesNode.geometry = nil
            } else {
                graphEdgesNode.geometry = SymbolGraphRenderer.makeBatchedEdgesGeometry(
                    edges: graph.edges,
                    nodes: graph.nodes,
                    width: quantizedWidth
                )
            }
        }
    }

    // MARK: - LRU Cache

    private func cachedGlyphNode(for key: CacheKey, create: () -> (node: SCNNode, bufferBytes: Int)?) -> SCNNode? {
        cacheClock &+= 1
        cacheOrder[key] = cacheClock
        if let existing = nodeCache[key] {
            return existing
        }
        guard let built = create() else { return nil }
        nodeCache[key] = built.node
        cacheBytes[key] = built.bufferBytes
        totalCacheBytes += built.bufferBytes
        return built.node
    }

    private func cachedNode(for key: CacheKey, create: () -> SCNNode) -> SCNNode {
        cacheClock &+= 1
        cacheOrder[key] = cacheClock
        if let existing = nodeCache[key] {
            return existing
        }
        let created = create()
        let bytes = Self.estimatedTextureBytes(for: created)
        nodeCache[key] = created
        cacheBytes[key] = bytes
        totalCacheBytes += bytes
        return created
    }

    private func evictCacheIfNeeded() {
        guard nodeCache.count > Self.maxCachedNodes || totalCacheBytes > Self.maxCacheBytes else { return }
        let protected = (activeGraphSymbol != nil) ? activeGraphKeys : activeAtlasKeys
        let evictable = nodeCache.keys
            .filter { !protected.contains($0) }
            .sorted { (cacheOrder[$0] ?? 0) < (cacheOrder[$1] ?? 0) }
        for key in evictable {
            guard nodeCache.count > Self.maxCachedNodes || totalCacheBytes > Self.maxCacheBytes else { break }
            nodeCache[key]?.removeFromParentNode()
            nodeCache.removeValue(forKey: key)
            if let bytes = cacheBytes.removeValue(forKey: key) {
                totalCacheBytes = max(0, totalCacheBytes - bytes)
            }
            cacheOrder.removeValue(forKey: key)
            activeAtlasKeys.remove(key)
            activeGraphKeys.remove(key)
        }
    }

    private static func estimatedTextureBytes(for node: SCNNode) -> Int {
        guard let contents = node.geometry?.firstMaterial?.diffuse.contents else { return 0 }
        // note: SceneKit stores CGImage as Any; CFGetTypeID check is safe across bridged types
        let cf = contents as AnyObject
        guard CFGetTypeID(cf) == CGImage.typeID else { return 0 }
        let img = unsafeDowncast(cf, to: CGImage.self)
        return img.bytesPerRow * img.height
    }

    private func distSq(_ rect: CGRect, _ pt: CGPoint) -> CGFloat {
        let dx = rect.midX - pt.x
        let dy = rect.midY - pt.y
        return dx * dx + dy * dy
    }
}

// MARK: - Supporting Types

private extension AtlasScene {
    enum CacheKey: Hashable {
        case atlasGlyphChunk(Int, Int)
        case graphNode(String, SymbolGraphNode.Role)
        case graphSourceSheet(String, SymbolGraphNode.Role, Int, Int, Int, Int)
    }

    struct CallSpan {
        let to: String
        let line: Int
        let column: Int
        let endColumn: Int
        let worldRect: CGRect
    }

    struct DeclarationSpan {
        let symID: String
        let worldRect: CGRect
    }

    struct RefSpan {
        let to: String
        let isCall: Bool
        let worldRect: CGRect
    }

    enum ResolvedAtlasHit {
        case hit(AtlasHitTarget)
        case semanticDeclaration(symID: String, rect: CGRect)
        case semanticReference(targetID: String, rect: CGRect, isCall: Bool)

        var target: AtlasHitTarget {
            switch self {
            case .hit(let target): return target
            case .semanticDeclaration(let symID, _): return .symbol(id: symID)
            case .semanticReference(let targetID, _, _): return .symbol(id: targetID)
            }
        }
    }

    struct SymbolLayout {
        let id: String
        let name: String
        let kind: String
        let startLine: Int
        let endLine: Int
        let frame: CGRect
        let color: NSColor
    }

    struct FileLayout {
        let path: String
        let fileName: String
        let directory: String
        let layer: FileLayer
        let lines: [String]
        let symbols: [SymbolLayout]
        let callsByLine: [Int: [CallSpan]]
        let declsByLine: [Int: [DeclarationSpan]]
        let refsByLine: [Int: [RefSpan]]
        let frame: CGRect
        let accentColor: NSColor
    }

    struct DirectoryLayout {
        let name: String
        let fileCount: Int
        let symbolCount: Int
        let totalLines: Int
        let frame: CGRect
        let headerFrame: CGRect
    }

    struct SpatialGrid {
        private let cellSize: CGFloat
        private var cells: [CellCoord: [Int]] = [:]
        private var minCellX = Int.max
        private var maxCellX = Int.min
        private var minCellY = Int.max
        private var maxCellY = Int.min

        struct CellCoord: Hashable {
            let x: Int
            let y: Int
        }

        init(cellSize: CGFloat) {
            self.cellSize = max(cellSize, 1)
        }

        mutating func insert(index: Int, rect: CGRect) {
            guard !rect.isNull, !rect.isEmpty,
                  rect.minX.isFinite, rect.maxX.isFinite, rect.minY.isFinite, rect.maxY.isFinite else { return }
            let r = rect.standardized
            let minX = Int(floor(r.minX / cellSize))
            let maxX = Int(floor(r.maxX / cellSize))
            let minY = Int(floor(r.minY / cellSize))
            let maxY = Int(floor(r.maxY / cellSize))
            minCellX = min(minCellX, minX)
            maxCellX = max(maxCellX, maxX)
            minCellY = min(minCellY, minY)
            maxCellY = max(maxCellY, maxY)
            for cx in minX...maxX {
                for cy in minY...maxY {
                    cells[CellCoord(x: cx, y: cy), default: []].append(index)
                }
            }
        }

        func query(point: CGPoint) -> [Int] {
            guard !cells.isEmpty, point.x.isFinite, point.y.isFinite else { return [] }
            let fx = floor(Double(point.x / cellSize))
            let fy = floor(Double(point.y / cellSize))
            guard fx >= Double(minCellX), fx <= Double(maxCellX),
                  fy >= Double(minCellY), fy <= Double(maxCellY) else { return [] }
            return cells[CellCoord(x: Int(fx), y: Int(fy))] ?? []
        }

        func query(rect: CGRect) -> [Int] {
            guard !cells.isEmpty, !rect.isNull, !rect.isEmpty,
                  !rect.origin.x.isNaN, !rect.origin.y.isNaN,
                  !rect.size.width.isNaN, !rect.size.height.isNaN else { return [] }
            let r = rect.standardized
            // note: clamp in Double against populated grid bounds so huge/infinite viewports never overflow Int
            let fMinX = max(Double(minCellX), floor(Double(r.minX / cellSize)))
            let fMaxX = min(Double(maxCellX), floor(Double(r.maxX / cellSize)))
            let fMinY = max(Double(minCellY), floor(Double(r.minY / cellSize)))
            let fMaxY = min(Double(maxCellY), floor(Double(r.maxY / cellSize)))
            guard fMinX <= fMaxX, fMinY <= fMaxY else { return [] }

            let minX = Int(fMinX)
            let maxX = Int(fMaxX)
            let minY = Int(fMinY)
            let maxY = Int(fMaxY)

            let spanX = Double(maxX - minX) + 1.0
            let spanY = Double(maxY - minY) + 1.0
            if spanX * spanY > Double(cells.count) {
                var seen = Set<Int>()
                var result: [Int] = []
                for (coord, bucket) in cells {
                    if coord.x >= minX && coord.x <= maxX && coord.y >= minY && coord.y <= maxY {
                        for idx in bucket where seen.insert(idx).inserted {
                            result.append(idx)
                        }
                    }
                }
                return result
            }

            var seen = Set<Int>()
            var result: [Int] = []
            for cx in minX...maxX {
                for cy in minY...maxY {
                    guard let bucket = cells[CellCoord(x: cx, y: cy)] else { continue }
                    for idx in bucket where seen.insert(idx).inserted {
                        result.append(idx)
                    }
                }
            }
            return result
        }
    }
}

// MARK: - Atlas Layout Builder

private extension AtlasScene {
    struct AtlasBuildResult {
        let files: [FileLayout]
        let directories: [DirectoryLayout]
        let bounds: CGRect
        let fileGrid: SpatialGrid
        let dirGrid: SpatialGrid
        let fileIndexByPath: [String: Int]
        let symbolIndexByID: [String: (fileIdx: Int, symIdx: Int)]
        let symbolPositions: [String: CGPoint]
    }

    static func buildAtlasLayout(index: AtlasIndex) -> AtlasBuildResult {
        guard !index.files.isEmpty else {
            return AtlasBuildResult(
                files: [],
                directories: [],
                bounds: .zero,
                fileGrid: SpatialGrid(cellSize: 800),
                dirGrid: SpatialGrid(cellSize: 1200),
                fileIndexByPath: [:],
                symbolIndexByID: [:],
                symbolPositions: [:]
            )
        }

        var callsByFile: [String: [AtlasCall]] = [:]
        for call in index.calls {
            callsByFile[call.file, default: []].append(call)
        }
        var refsByFile: [String: [AtlasReference]] = [:]
        if let refs = index.refs {
            refsByFile.reserveCapacity(index.files.count)
            for ref in refs {
                refsByFile[ref.file, default: []].append(ref)
            }
        }

        // Group files by parent directory
        var grouped: [String: [AtlasFile]] = [:]
        for file in index.files {
            let dir = (file.path as NSString).deletingLastPathComponent
            let key = dir.isEmpty ? "." : dir
            grouped[key, default: []].append(file)
        }
        let sortedDirNames = grouped.keys.sorted()

        struct PlacedDir {
            let name: String
            let size: CGSize
            let localFiles: [(AtlasFile, CGRect)] // local coords: x >= 0, y <= 0 (top at 0)
        }

        let fileGapX: CGFloat = 38
        let fileGapY: CGFloat = 42
        let dirPad: CGFloat = 34
        let dirHeaderH: CGFloat = Self.dirHeaderHeight
        let isSingleDir = sortedDirNames.count == 1

        var placedDirs: [PlacedDir] = []
        placedDirs.reserveCapacity(sortedDirNames.count)

        for dirName in sortedDirNames {
            let dirFiles = (grouped[dirName] ?? []).sorted { $0.path < $1.path }
            let colCount: Int
            if isSingleDir {
                colCount = max(1, min(14, Int(ceil(sqrt(Double(dirFiles.count) * 1.8)))))
            } else {
                colCount = max(1, min(6, Int(ceil(sqrt(Double(dirFiles.count))))))
            }

            // Compute compact size for each file card
            let sizes: [CGSize] = dirFiles.map { f in
                let maxCols = f.lines.reduce(0) { max($0, CodeLayoutMetrics.visualLength(of: $1)) }
                let width = max(180, min(710, codeLeftInset + CGFloat(max(24, maxCols)) * charWidth + filePadding))
                let height = fileHeaderHeight + filePadding * 2 + CGFloat(max(1, f.lines.count)) * lineHeight
                return CGSize(width: width.rounded(.up), height: height.rounded(.up))
            }

            // Masonry column packing within directory (shortest column first)
            var colHeights = Array(repeating: CGFloat(0), count: colCount)
            var colWidths = Array(repeating: CGFloat(0), count: colCount)
            var assignments: [(col: Int, topOffset: CGFloat, size: CGSize)] = []
            assignments.reserveCapacity(dirFiles.count)

            for sz in sizes {
                var bestCol = 0
                for c in 1..<colCount where colHeights[c] < colHeights[bestCol] {
                    bestCol = c
                }
                let top = colHeights[bestCol]
                assignments.append((bestCol, top, sz))
                colHeights[bestCol] += sz.height + fileGapY
                colWidths[bestCol] = max(colWidths[bestCol], sz.width)
            }

            var colX = Array(repeating: dirPad, count: colCount)
            for c in 1..<colCount {
                colX[c] = colX[c - 1] + colWidths[c - 1] + fileGapX
            }

            let contentW = colWidths.reduce(0, +) + CGFloat(max(0, colCount - 1)) * fileGapX
            let contentH = max(0, (colHeights.max() ?? 0) - fileGapY)
            let totalW = contentW + dirPad * 2
            let totalH = dirHeaderH + dirPad + contentH + dirPad

            var localFiles: [(AtlasFile, CGRect)] = []
            localFiles.reserveCapacity(dirFiles.count)
            for (i, f) in dirFiles.enumerated() {
                let a = assignments[i]
                let x = colX[a.col]
                let topY = -(dirHeaderH + dirPad + a.topOffset)
                let rect = CGRect(x: x, y: topY - a.size.height, width: a.size.width, height: a.size.height)
                localFiles.append((f, rect))
            }

            placedDirs.append(PlacedDir(name: dirName, size: CGSize(width: totalW, height: totalH), localFiles: localFiles))
        }

        // Pack directories densely using a 2D skyline bin packer (~2.2:1 landscape target)
        let dirGapX: CGFloat = 96
        let dirGapY: CGFloat = 96
        let totalArea = placedDirs.reduce(CGFloat(0)) { $0 + ($1.size.width + dirGapX) * ($1.size.height + dirGapY) }
        let maxDirW = placedDirs.map(\.size.width).max() ?? 0
        let targetWidth = max(1400, max(maxDirW + dirGapX, sqrt(totalArea * 2.2)))
        var packer = SkylinePacker(targetWidth: targetWidth, gapX: dirGapX, gapY: dirGapY)

        var finalFiles: [FileLayout] = []
        var finalDirs: [DirectoryLayout] = []
        var fileIndexByPath: [String: Int] = [:]
        var symbolIndexByID: [String: (fileIdx: Int, symIdx: Int)] = [:]
        var symbolPositions: [String: CGPoint] = [:]
        var fileGrid = SpatialGrid(cellSize: 900)
        var dirGrid = SpatialGrid(cellSize: 1400)
        var bounds = CGRect.null

        for dir in placedDirs {
            let origin = packer.place(size: dir.size)
            let originX = origin.x
            let originTopY = origin.y
            let dirRect = CGRect(x: originX, y: originTopY - dir.size.height, width: dir.size.width, height: dir.size.height)
            let headerRect = CGRect(x: originX, y: originTopY - dirHeaderH, width: min(dir.size.width, 760), height: dirHeaderH)

            let dirSymbolCount = dir.localFiles.reduce(0) { $0 + $1.0.symbols.count }
            let dirTotalLines = dir.localFiles.reduce(0) { $0 + $1.0.lines.count }
            let dirIdx = finalDirs.count
            finalDirs.append(DirectoryLayout(
                name: dir.name,
                fileCount: dir.localFiles.count,
                symbolCount: dirSymbolCount,
                totalLines: dirTotalLines,
                frame: dirRect,
                headerFrame: headerRect
            ))
            dirGrid.insert(index: dirIdx, rect: dirRect)
            bounds = bounds.union(dirRect)

            for (atlasFile, localRect) in dir.localFiles {
                let worldRect = localRect.offsetBy(dx: originX, dy: originTopY)
                let topOfCode = worldRect.maxY - fileHeaderHeight - filePadding
                let lineCount = max(1, atlasFile.lines.count)

                // Symbols positioned at their exact 1-based [startLine, endLine] range
                let symbolLayouts: [SymbolLayout] = atlasFile.symbols.map { sym in
                    let sLine = max(1, min(sym.startLine, lineCount))
                    let eLine = max(sLine, min(sym.endLine, lineCount))
                    let symTop = topOfCode - CGFloat(sLine - 1) * lineHeight
                    let symBottom = topOfCode - CGFloat(eLine) * lineHeight
                    let symRect = CGRect(
                        x: worldRect.minX + 6,
                        y: symBottom,
                        width: worldRect.width - 12,
                        height: max(lineHeight, symTop - symBottom)
                    )
                    // note: anchor jumps near the declaration (with upper context) while keeping short symbols centered
                    let jumpOffset = min(symRect.height * 0.5, 14 * lineHeight)
                    symbolPositions[sym.id] = CGPoint(x: symRect.midX, y: symTop - jumpOffset)
                    return SymbolLayout(
                        id: sym.id,
                        name: sym.name,
                        kind: sym.kind,
                        startLine: sLine,
                        endLine: eLine,
                        frame: symRect,
                        color: Theme.kindColor(sym.kind)
                    )
                }

                // Declaration name spans indexed by 1-based nameLine
                var declsMap: [Int: [DeclarationSpan]] = [:]
                for sym in atlasFile.symbols {
                    guard let nameLine = sym.nameLine,
                          let nameCol = sym.nameColumn,
                          let nameEndCol = sym.nameEndColumn,
                          nameLine >= 1, nameLine <= lineCount else { continue }
                    let span = tokenWorldRect(
                        line: nameLine,
                        column: nameCol,
                        endColumn: nameEndCol,
                        lines: atlasFile.lines,
                        fileFrame: worldRect,
                        topOfCode: topOfCode
                    )
                    declsMap[nameLine, default: []].append(
                        DeclarationSpan(symID: sym.id, worldRect: span.rect)
                    )
                }

                // Call spans with visual-column-aligned world rects (matching tab expansion)
                var callsMap: [Int: [CallSpan]] = [:]
                for call in callsByFile[atlasFile.path] ?? [] {
                    guard call.line >= 1, call.line <= lineCount else { continue }
                    let span = tokenWorldRect(
                        line: call.line,
                        column: call.column,
                        endColumn: call.endColumn,
                        lines: atlasFile.lines,
                        fileFrame: worldRect,
                        topOfCode: topOfCode
                    )
                    callsMap[call.line, default: []].append(
                        CallSpan(to: call.to, line: call.line, column: span.col, endColumn: span.endCol, worldRect: span.rect)
                    )
                }

                // Reference spans indexed by 1-based line (O(1) lookup per hover/click)
                var refsMap: [Int: [RefSpan]] = [:]
                for ref in refsByFile[atlasFile.path] ?? [] {
                    guard ref.line >= 1, ref.line <= lineCount else { continue }
                    let span = tokenWorldRect(
                        line: ref.line,
                        column: ref.column,
                        endColumn: ref.endColumn,
                        lines: atlasFile.lines,
                        fileFrame: worldRect,
                        topOfCode: topOfCode
                    )
                    let isCall = (callsMap[ref.line] ?? []).contains {
                        $0.to == ref.to && $0.column < span.endCol && span.col < $0.endColumn
                    }
                    refsMap[ref.line, default: []].append(
                        RefSpan(to: ref.to, isCall: isCall, worldRect: span.rect)
                    )
                }

                let fileIdx = finalFiles.count
                let fileName = (atlasFile.path as NSString).lastPathComponent
                let layer = FileLayer.classify(atlasFile.path)
                let fileLayout = FileLayout(
                    path: atlasFile.path,
                    fileName: fileName.isEmpty ? atlasFile.path : fileName,
                    directory: dir.name,
                    layer: layer,
                    lines: atlasFile.lines,
                    symbols: symbolLayouts,
                    callsByLine: callsMap,
                    declsByLine: declsMap,
                    refsByLine: refsMap,
                    frame: worldRect,
                    accentColor: Theme.fileAccentColor(atlasFile.path, layer: layer)
                )
                finalFiles.append(fileLayout)
                fileIndexByPath[atlasFile.path] = fileIdx
                for (sIdx, sym) in symbolLayouts.enumerated() where symbolIndexByID[sym.id] == nil {
                    symbolIndexByID[sym.id] = (fileIdx, sIdx)
                }
                fileGrid.insert(index: fileIdx, rect: worldRect)
            }
        }

        // Re-center around origin for clean coordinates
        if bounds.isNull { bounds = .zero }

        return AtlasBuildResult(
            files: finalFiles,
            directories: finalDirs,
            bounds: bounds,
            fileGrid: fileGrid,
            dirGrid: dirGrid,
            fileIndexByPath: fileIndexByPath,
            symbolIndexByID: symbolIndexByID,
            symbolPositions: symbolPositions
        )
    }

    static func tokenWorldRect(
        line: Int,
        column: Int,
        endColumn: Int,
        lines: [String],
        fileFrame: CGRect,
        topOfCode: CGFloat
    ) -> (col: Int, endCol: Int, rect: CGRect) {
        let lineText = lines.indices.contains(line - 1) ? lines[line - 1] : ""
        let utf16Len = lineText.utf16.count
        let col = max(0, min(column, utf16Len))
        let endCol = max(col + 1, min(max(endColumn, col + 1), max(utf16Len, col + 1)))
        let visStart = CodeLayoutMetrics.visualColumn(forUtf16Column: col, in: lineText)
        let visEnd = max(visStart + 1, CodeLayoutMetrics.visualColumn(forUtf16Column: endCol, in: lineText))

        let x0 = fileFrame.minX + codeLeftInset + CGFloat(visStart) * charWidth
        let x1 = min(fileFrame.maxX - filePadding, fileFrame.minX + codeLeftInset + CGFloat(visEnd) * charWidth)
        let yTop = topOfCode - CGFloat(line - 1) * lineHeight
        let yBot = yTop - lineHeight
        return (col, endCol, CGRect(x: x0, y: yBot, width: max(charWidth, x1 - x0), height: lineHeight))
    }
}

// MARK: - SceneKit Geometry Builders

private extension AtlasScene {
    static func makePlaneNode(frame: CGRect, z: CGFloat, renderingOrder: Int, image: CGImage?) -> SCNNode {
        let plane = SCNPlane(width: frame.width, height: frame.height)
        let mat = SCNMaterial()
        mat.lightingModel = .constant
        mat.diffuse.contents = image ?? Theme.cardFill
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

    static func makeBatchedQuadsGeometry(_ quads: [(CGRect, NSColor)]) -> SCNGeometry {
        var vertices: [SCNVector3] = []
        var colors: [SIMD4<Float>] = []
        var indices: [UInt32] = []
        vertices.reserveCapacity(quads.count * 4)
        colors.reserveCapacity(quads.count * 4)
        indices.reserveCapacity(quads.count * 6)

        for (rect, color) in quads {
            let base = UInt32(vertices.count)
            let rgba = Theme.rgbaFloat(color)
            vertices.append(SCNVector3(Double(rect.minX), Double(rect.minY), 0))
            vertices.append(SCNVector3(Double(rect.maxX), Double(rect.minY), 0))
            vertices.append(SCNVector3(Double(rect.maxX), Double(rect.maxY), 0))
            vertices.append(SCNVector3(Double(rect.minX), Double(rect.maxY), 0))
            colors.append(rgba); colors.append(rgba); colors.append(rgba); colors.append(rgba)
            indices.append(contentsOf: [base, base + 1, base + 2, base, base + 2, base + 3])
        }

        return makeColoredTrianglesGeometry(vertices: vertices, colors: colors, indices: indices)
    }

    static func makeColoredTrianglesGeometry(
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
}

// MARK: - Texture Renderers (Flipped Top-Down CGContext -> CGImage)

private extension AtlasScene {
    static func renderImage(size: CGSize, scale: CGFloat, draw: (CGContext, CGRect) -> Void) -> CGImage? {
        // Clamp bitmap dimensions to stay well within Metal texture limits
        let maxDim: CGFloat = 2048
        let effectiveScale = min(scale, maxDim / max(size.width, 1), maxDim / max(size.height, 1))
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

        // Flip to top-left origin so y=0 maps to the top (+Y) of SCNPlane
        ctx.scaleBy(x: CGFloat(pixW) / max(size.width, 1), y: CGFloat(pixH) / max(size.height, 1))
        ctx.translateBy(x: 0, y: size.height)
        ctx.scaleBy(x: 1, y: -1)

        let nsCtx = NSGraphicsContext(cgContext: ctx, flipped: true)
        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = nsCtx
        draw(ctx, CGRect(origin: .zero, size: size))
        NSGraphicsContext.restoreGraphicsState()

        return ctx.makeImage()
    }
}

// MARK: - Palette

private enum Theme {
    static let bg = NSColor(srgbRed: 0.043, green: 0.055, blue: 0.076, alpha: 1.0)
    static let dirHeaderFill = NSColor(srgbRed: 0.082, green: 0.120, blue: 0.180, alpha: 1.0)
    static let dirBorder = NSColor(srgbRed: 0.24, green: 0.36, blue: 0.52, alpha: 0.92)
    static let dirAccent = NSColor(srgbRed: 0.44, green: 0.66, blue: 0.94, alpha: 1.0)
    static let dirLabel = NSColor(srgbRed: 0.56, green: 0.65, blue: 0.78, alpha: 1.0)
    static let cardFill = NSColor(srgbRed: 0.092, green: 0.118, blue: 0.160, alpha: 1.0)
    static let cardHeaderFill = NSColor(srgbRed: 0.128, green: 0.165, blue: 0.224, alpha: 1.0)
    static let cardBorder = NSColor(srgbRed: 0.22, green: 0.28, blue: 0.37, alpha: 1.0)

    static let primaryText = NSColor(srgbRed: 0.92, green: 0.95, blue: 0.98, alpha: 1.0)
    static let mutedText = NSColor(srgbRed: 0.53, green: 0.58, blue: 0.66, alpha: 1.0)
    static let gutterText = NSColor(srgbRed: 0.34, green: 0.39, blue: 0.47, alpha: 1.0)
    static let gutterSeparator = NSColor(srgbRed: 0.15, green: 0.19, blue: 0.25, alpha: 1.0)

    static let codeText = NSColor(srgbRed: 0.80, green: 0.84, blue: 0.89, alpha: 1.0)
    static let codeKeyword = NSColor(srgbRed: 1.00, green: 0.48, blue: 0.45, alpha: 1.0)
    static let codeString = NSColor(srgbRed: 0.65, green: 0.84, blue: 1.00, alpha: 1.0)
    static let codeComment = NSColor(srgbRed: 0.44, green: 0.49, blue: 0.56, alpha: 1.0)
    static let codeType = NSColor(srgbRed: 0.99, green: 0.76, blue: 0.45, alpha: 1.0)
    static let codeNumber = NSColor(srgbRed: 0.47, green: 0.75, blue: 1.00, alpha: 1.0)

    static let callPillFill = NSColor(srgbRed: 0.22, green: 0.74, blue: 0.97, alpha: 0.16)
    static let callUnderline = NSColor(srgbRed: 0.22, green: 0.74, blue: 0.97, alpha: 0.85)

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

    static let testFileAccent = NSColor(srgbRed: 0.68, green: 0.44, blue: 0.98, alpha: 1.0)
    static let fixtureFileAccent = NSColor(srgbRed: 0.88, green: 0.66, blue: 0.30, alpha: 1.0)
    static let storyFileAccent = NSColor(srgbRed: 0.94, green: 0.42, blue: 0.68, alpha: 1.0)

    static func fileAccentColor(_ path: String, layer: FileLayer) -> NSColor {
        switch layer {
        case .source: return fileExtensionColor(path)
        case .tests: return testFileAccent
        case .fixtures: return fixtureFileAccent
        case .stories: return storyFileAccent
        }
    }

    static func fileExtensionColor(_ path: String) -> NSColor {
        switch (path as NSString).pathExtension.lowercased() {
        case "swift": return NSColor(srgbRed: 0.98, green: 0.44, blue: 0.28, alpha: 1.0)
        case "ts", "tsx": return NSColor(srgbRed: 0.24, green: 0.58, blue: 0.96, alpha: 1.0)
        case "js", "jsx": return NSColor(srgbRed: 0.95, green: 0.80, blue: 0.28, alpha: 1.0)
        case "py": return NSColor(srgbRed: 0.30, green: 0.76, blue: 0.46, alpha: 1.0)
        case "rs": return NSColor(srgbRed: 0.88, green: 0.46, blue: 0.28, alpha: 1.0)
        case "go": return NSColor(srgbRed: 0.22, green: 0.78, blue: 0.86, alpha: 1.0)
        case "c", "h", "cpp", "hpp", "m", "mm": return NSColor(srgbRed: 0.56, green: 0.54, blue: 0.96, alpha: 1.0)
        default: return fileTagColor(path)
        }
    }

    static func fileTagColor(_ path: String) -> NSColor {
        // Deterministic pleasant pastel hue per file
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

// MARK: - Screen-Space Map Labels Integration

private extension AtlasScene {
    func updateMapLabels(
        visibleRect: CGRect,
        center: CGPoint,
        scale: CGFloat,
        viewport: CGSize,
        graph: Bool,
        graphSymbol: String?,
        flowCenter: CGPoint,
        flowScale: CGFloat,
        flowOpacity: CGFloat
    ) {
        let overlay: MapLabelsOverlay
        if let existing = mapLabels {
            overlay = existing
        } else {
            let dirInputs = directories.enumerated().map { idx, d in
                MapLabelsOverlay.DirInput(
                    index: idx,
                    name: d.name,
                    fileCount: d.fileCount,
                    symbolCount: d.symbolCount,
                    totalLines: d.totalLines,
                    frame: d.frame
                )
            }
            let fileInputs = files.enumerated().map { fIdx, f in
                let callCount = f.callsByLine.values.reduce(0) { $0 + $1.count }
                let symInputs = f.symbols.enumerated().map { sIdx, s in
                    MapLabelsOverlay.SymbolInput(
                        index: sIdx,
                        id: s.id,
                        name: s.name,
                        kind: s.kind,
                        startLine: s.startLine,
                        endLine: s.endLine,
                        frame: s.frame,
                        color: s.color
                    )
                }
                return MapLabelsOverlay.FileInput(
                    index: fIdx,
                    path: f.path,
                    fileName: f.fileName,
                    directory: f.directory,
                    lineCount: f.lines.count,
                    callCount: callCount,
                    frame: f.frame,
                    accentColor: f.accentColor,
                    symbols: symInputs
                )
            }
            overlay = MapLabelsOverlay(parentNode: atlasRoot, flowParentNode: graphRoot, dirs: dirInputs, files: fileInputs)
            mapLabels = overlay
        }

        let visibleDirs = graph ? [] : dirGrid.query(rect: visibleRect)
        let visibleFiles = graph ? [] : fileGrid.query(rect: visibleRect)
        overlay.update(
            visibleDirIndices: visibleDirs,
            visibleFileIndices: visibleFiles,
            visibleRect: visibleRect,
            center: center,
            scale: scale,
            viewport: viewport,
            graph: graph
        )

        if let graphSymbol,
           let mode = graphSymbol.hasPrefix("atlas:flow:")
               ? String(graphSymbol.dropFirst("atlas:flow:".count))
               : (graphSymbol.hasPrefix(Self.readingPrefix) ? "reading" : nil),
           let flowGraph = neighborhood(for: graphSymbol)
        {
            overlay.updateFlow(
                nodes: flowGraph.nodes,
                mode: mode,
                center: flowCenter,
                scale: flowScale,
                viewport: viewport,
                opacity: flowOpacity
            )
        } else {
            overlay.hideFlow()
        }
    }
}
