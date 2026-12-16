import AppKit
import CoreGraphics
import Foundation
import SceneKit

final class MapLabelsOverlay {
    struct SymbolInput {
        let index: Int
        let id: String
        let name: String
        let kind: String
        let startLine: Int
        let endLine: Int
        let frame: CGRect
        let color: NSColor

        init(
            index: Int,
            id: String = "",
            name: String,
            kind: String,
            startLine: Int,
            endLine: Int,
            frame: CGRect,
            color: NSColor
        ) {
            self.index = index
            self.id = id
            self.name = name
            self.kind = kind
            self.startLine = startLine
            self.endLine = endLine
            self.frame = frame
            self.color = color
        }
    }

    struct FileInput {
        let index: Int
        let path: String
        let fileName: String
        let directory: String
        let lineCount: Int
        let callCount: Int
        let frame: CGRect
        let accentColor: NSColor
        let symbols: [SymbolInput]
    }

    struct DirInput {
        let index: Int
        let name: String
        let fileCount: Int
        let symbolCount: Int
        let totalLines: Int
        let frame: CGRect
    }

    private struct DirEntry {
        let index: Int
        let displayName: String
        let countSuffix: String
        let frame: CGRect
        let priority: Double
        let isTopLandmark: Bool
    }

    private struct SymbolEntry {
        let index: Int
        let id: String
        let displayName: String
        let breadcrumbName: String
        let kindTag: String
        let frame: CGRect
        let startLine: Int
        let lineSpan: Int
        let kindColor: NSColor
        let textColor: NSColor
        let priority: Double
        let isTypeKind: Bool
        let isSubstantial: Bool
    }

    private struct FileEntry {
        let index: Int
        let path: String
        let layer: FileLayer
        let displayName: String
        let breadcrumbPath: String
        let frame: CGRect
        let accentColor: NSColor
        let textColor: NSColor
        let priority: Double
        let symbols: [SymbolEntry]
    }

    private enum LabelKey: Hashable {
        case dir(Int)
        case file(Int)
        case symbol(Int, Int)
        case sticky(Int, Int?)
        case flowGroup(Int, String, Int)
        case flowNode(Int, String, String?)
    }

    private enum Tier {
        case dir
        case file
        case symbol
        case sticky
    }

    private enum LabelHit {
        case target(AtlasHitTarget)
        case directory(index: Int)
    }

    private struct PlacedLabelHit {
        let worldRect: CGRect
        let renderingOrder: Int
        let hit: LabelHit
    }

    private struct CachedLabel {
        let node: SCNNode
        let sizePts: CGSize
        let bytes: Int
    }

    // MARK: - Typography & Visual Styling

    private static let dirLandmarkFont = NSFont.systemFont(ofSize: 13.0, weight: .bold)
    private static let dirFont = NSFont.systemFont(ofSize: 11.5, weight: .semibold)
    private static let dirCountFont = NSFont.monospacedDigitSystemFont(ofSize: 10.0, weight: .medium)
    private static let fileFont = NSFont.monospacedSystemFont(ofSize: 11.5, weight: .semibold)
    private static let symbolTypeFont = NSFont.monospacedSystemFont(ofSize: 11.0, weight: .semibold)
    private static let symbolFont = NSFont.monospacedSystemFont(ofSize: 10.5, weight: .medium)
    private static let kindChipFont = NSFont.monospacedSystemFont(ofSize: 9.0, weight: .bold)
    private static let stickyPathFont = NSFont.monospacedSystemFont(ofSize: 12.0, weight: .medium)
    private static let stickySymbolFont = NSFont.monospacedSystemFont(ofSize: 12.0, weight: .semibold)

    private static let fileCharWidth: CGFloat = {
        ceil(("M" as NSString).size(withAttributes: [.font: fileFont]).width * 10) / 10
    }()
    private static let symbolCharWidth: CGFloat = {
        ceil(("M" as NSString).size(withAttributes: [.font: symbolFont]).width * 10) / 10
    }()
    private static let symbolTypeCharWidth: CGFloat = {
        ceil(("M" as NSString).size(withAttributes: [.font: symbolTypeFont]).width * 10) / 10
    }()

    private static let dirIconWidth: CGFloat = 13
    private static let dirPadLeft: CGFloat = 9
    private static let dirPadRight: CGFloat = 9
    private static let dirPadY: CGFloat = 4.5

    private static let filePadLeft: CGFloat = 11
    private static let filePadRight: CGFloat = 8
    private static let filePadY: CGFloat = 3.5
    private static let fileBadgePadX: CGFloat = 4.5
    private static let fileBadgeGap: CGFloat = 5.5
    private static let fileBadgeHeight: CGFloat = 13.5

    private static let symChipSize: CGFloat = 14
    private static let symPadLeft: CGFloat = 5
    private static let symChipGap: CGFloat = 5
    private static let symPadRight: CGFloat = 7
    private static let symPadY: CGFloat = 3.0

    private static let stickyPadLeft: CGFloat = 12
    private static let stickyPadRight: CGFloat = 11
    private static let stickyPadY: CGFloat = 5.5

    // Distinct palettes per tier: cool slate-blue folders vs elevated file headers vs dark glass symbol tags
    private static let dirLandmarkFill = NSColor(srgbRed: 0.062, green: 0.100, blue: 0.165, alpha: 0.92)
    private static let dirLandmarkBorder = NSColor(srgbRed: 0.38, green: 0.56, blue: 0.82, alpha: 0.58)
    private static let dirSecondaryFill = NSColor(srgbRed: 0.052, green: 0.082, blue: 0.135, alpha: 0.84)
    private static let dirSecondaryBorder = NSColor(srgbRed: 0.30, green: 0.44, blue: 0.64, alpha: 0.36)
    private static let dirIconColor = NSColor(srgbRed: 0.52, green: 0.72, blue: 0.98, alpha: 0.92)
    private static let dirCountColor = NSColor(srgbRed: 0.56, green: 0.69, blue: 0.84, alpha: 0.90)

    private static let fileHeaderFill = NSColor(srgbRed: 0.098, green: 0.135, blue: 0.196, alpha: 0.95)
    private static let fileHeaderTopHighlight = NSColor(srgbRed: 0.34, green: 0.44, blue: 0.60, alpha: 0.45)

    private static let symbolBadgeFill = NSColor(srgbRed: 0.045, green: 0.064, blue: 0.098, alpha: 0.88)
    private static let stickyFill = NSColor(srgbRed: 0.048, green: 0.068, blue: 0.104, alpha: 0.96)
    private static let stickyBorder = NSColor(srgbRed: 0.38, green: 0.52, blue: 0.72, alpha: 0.60)
    private static let shadowColor = NSColor(srgbRed: 0.01, green: 0.015, blue: 0.025, alpha: 0.85)

    private static let dirLandmarkColor = NSColor(srgbRed: 0.94, green: 0.97, blue: 1.00, alpha: 1.0)
    private static let dirSecondaryColor = NSColor(srgbRed: 0.76, green: 0.85, blue: 0.96, alpha: 1.0)
    private static let fileBaseColor = NSColor(srgbRed: 0.95, green: 0.97, blue: 1.00, alpha: 1.0)
    private static let stickyPathColor = NSColor(srgbRed: 0.78, green: 0.85, blue: 0.94, alpha: 1.0)
    private static let stickySepColor = NSColor(srgbRed: 0.48, green: 0.58, blue: 0.72, alpha: 1.0)

    private static let maxVisibleDirs = 28
    private static let maxVisibleFiles = 44
    private static let maxVisibleSymbols = 64
    private static let maxTotalVisibleLabels = 104
    private static let maxSymbolsPerFile = 14

    private static let maxCachedLabels = 450
    private static let maxCacheBytes = 16 * 1024 * 1024

    // MARK: - State

    private let rootNode: SCNNode
    private let flowRootNode: SCNNode?
    private let dirs: [DirEntry]
    private let files: [FileEntry]

    private var dirSizeCache: [Int: CGSize] = [:]
    private var stickySizeCache: [LabelKey: CGSize] = [:]
    private var labelCache: [LabelKey: CachedLabel] = [:]
    private var cacheOrder: [LabelKey: UInt64] = [:]
    private var cacheClock: UInt64 = 0
    private var totalCacheBytes: Int = 0
    private var activeKeys = Set<LabelKey>()
    private var activeFlowKeys = Set<LabelKey>()
    private var placedHits: [PlacedLabelHit] = []

    // Diagnostics for verification
    private(set) var lastActiveDirCount = 0
    private(set) var lastActiveFileCount = 0
    private(set) var lastActiveSymbolCount = 0
    private(set) var lastActiveStickyCount = 0
    private(set) var rasterizationCount = 0
    var cachedLabelCount: Int { labelCache.count }
    var cachedLabelBytes: Int { totalCacheBytes }

    func fileHeaderBadge(forPath path: String) -> String? {
        files.first(where: { $0.path == path })?.layer.badgeText
    }

    func fileHeaderSize(forPath path: String) -> CGSize? {
        files.first(where: { $0.path == path }).map {
            Self.estimateFileHeaderSize(text: $0.displayName, badgeText: $0.layer.badgeText)
        }
    }

    // MARK: - Init

    init(parentNode: SCNNode, flowParentNode: SCNNode? = nil, dirs: [DirInput], files: [FileInput]) {
        let container = SCNNode()
        container.name = "mapLabelsRoot"
        parentNode.addChildNode(container)
        self.rootNode = container

        self.flowRootNode = flowParentNode.map { parent in
            let node = SCNNode()
            node.name = "flowLabelsRoot"
            node.isHidden = true
            parent.addChildNode(node)
            return node
        }

        // Compute deterministic landmark priorities once (never camera-dependent so panning stays stable)
        var rawDirScores: [(DirInput, Double)] = []
        rawDirScores.reserveCapacity(dirs.count)
        for d in dirs {
            let areaScore = log2(max(1.0, Double(d.frame.width * d.frame.height) / 100_000.0) + 1.0)
            let contentScore = Double(d.fileCount) * 2.4 + Double(d.symbolCount) * 0.65 + sqrt(Double(max(1, d.totalLines))) * 0.50
            let weight = Self.directoryStructuralWeight(d.name)
            rawDirScores.append((d, contentScore * (1.0 + areaScore * 0.16) * weight))
        }

        let sortedScores = rawDirScores.map(\.1).sorted(by: >)
        let topCutoff = sortedScores.count > 16 ? sortedScores[min(15, sortedScores.count - 1)] : 0

        self.dirs = rawDirScores.map { d, score in
            DirEntry(
                index: d.index,
                displayName: Self.formatDirectoryName(d.name),
                countSuffix: "\(d.fileCount)",
                frame: d.frame,
                priority: score,
                isTopLandmark: score >= topCutoff && d.fileCount >= 3 && !Self.isSecondaryDirectory(d.name)
            )
        }

        self.files = files.map { f in
            let layer = FileLayer.classify(f.path)
            let fileWeight: Double = layer == .source ? 1.0 : 0.78
            let filePriority = (Double(f.symbols.count) * 14.0 + Double(f.callCount) * 6.0 + sqrt(Double(max(1, f.lineCount))) * 4.0) * fileWeight

            // Rank symbols and deduplicate same-line declarations so only the most meaningful symbol per line competes
            let rankedSymbols: [SymbolEntry] = f.symbols
                .compactMap { s -> SymbolEntry? in
                    let trimmed = s.name.trimmingCharacters(in: .whitespacesAndNewlines)
                    guard !trimmed.isEmpty, trimmed != "<anonymous>", trimmed != "default" else { return nil }
                    let isType = Self.isTypeKind(s.kind)
                    let span = max(1, s.endLine - s.startLine + 1)
                    let lowerKind = s.kind.lowercased()
                    let isFunc = lowerKind == "function" || lowerKind == "func" || lowerKind == "method"
                    // note: locals are click targets, not map landmarks or enclosing scopes.
                    guard isType || isFunc else { return nil }
                    let isSubstantial = isType || span >= 4
                    let kindBoost: Double
                    if isType {
                        kindBoost = 56.0
                    } else if lowerKind == "function" || lowerKind == "func" {
                        kindBoost = 28.0
                    } else if lowerKind == "method" {
                        kindBoost = 22.0
                    } else {
                        kindBoost = 8.0
                    }
                    let noisyPenalty: Double = (trimmed == "constructor" || trimmed.hasPrefix("_")) ? 0.65 : 1.0
                    let symPriority = (kindBoost + sqrt(Double(span)) * 6.5) * noisyPenalty
                    let resolvedID = s.id.isEmpty ? "\(f.path)#\(trimmed)" : s.id
                    return SymbolEntry(
                        index: s.index,
                        id: resolvedID,
                        displayName: Self.truncateTail(trimmed, maxChars: 24),
                        breadcrumbName: Self.truncateTail(trimmed, maxChars: 34),
                        kindTag: Self.kindMonogram(s.kind),
                        frame: s.frame,
                        startLine: s.startLine,
                        lineSpan: span,
                        kindColor: s.color,
                        textColor: Self.liftColorForDarkMap(s.color, towardWhite: isType ? 0.52 : 0.70),
                        priority: symPriority,
                        isTypeKind: isType,
                        isSubstantial: isSubstantial
                    )
                }
                .sorted { a, b in
                    if a.priority != b.priority { return a.priority > b.priority }
                    return a.index < b.index
                }

            var seenStartLines = Set<Int>()
            var dedupedSymbols: [SymbolEntry] = []
            dedupedSymbols.reserveCapacity(rankedSymbols.count)
            for sym in rankedSymbols where seenStartLines.insert(sym.startLine).inserted {
                dedupedSymbols.append(sym)
            }

            return FileEntry(
                index: f.index,
                path: f.path,
                layer: layer,
                displayName: Self.truncateTail(f.fileName, maxChars: 26),
                breadcrumbPath: Self.formatBreadcrumbPath(f.path, maxChars: 48),
                frame: f.frame,
                accentColor: f.accentColor,
                textColor: Self.blend(Self.fileBaseColor, with: f.accentColor, fraction: layer == .source ? 0.14 : 0.24),
                priority: filePriority,
                symbols: dedupedSymbols
            )
        }
    }

    // MARK: - Clickable Map Label Hit Testing

    func hitTarget(at world: CGPoint, stickyOnly: Bool = false) -> (target: AtlasHitTarget, labelRect: CGRect)? {
        guard !rootNode.isHidden, world.x.isFinite, world.y.isFinite else { return nil }
        var best: PlacedLabelHit?
        for entry in placedHits {
            if stickyOnly && entry.renderingOrder < 30 { continue }
            guard case .target = entry.hit else { continue }
            guard entry.worldRect.contains(world) else { continue }
            if let current = best {
                if entry.renderingOrder > current.renderingOrder {
                    best = entry
                }
            } else {
                best = entry
            }
        }
        guard let best, case .target(let target) = best.hit else { return nil }
        return (target, best.worldRect)
    }

    func directoryHit(at world: CGPoint) -> (dirIndex: Int, labelRect: CGRect)? {
        guard !rootNode.isHidden, world.x.isFinite, world.y.isFinite else { return nil }
        for entry in placedHits {
            guard case .directory(let idx) = entry.hit else { continue }
            if entry.worldRect.contains(world) {
                return (idx, entry.worldRect)
            }
        }
        return nil
    }

    // MARK: - Per-Frame Update

    func update(
        visibleDirIndices: [Int],
        visibleFileIndices: [Int],
        visibleRect: CGRect,
        center: CGPoint,
        scale: CGFloat,
        viewport: CGSize,
        graph: Bool
    ) {
        if graph {
            rootNode.isHidden = true
            placedHits.removeAll(keepingCapacity: true)
            return
        }
        rootNode.isHidden = false

        let safeScale = max(scale, 1e-4)
        let invScale = Double(1.0 / safeScale)
        let halfW = viewport.width * 0.5
        let halfH = viewport.height * 0.5
        let screenBounds = CGRect(origin: .zero, size: viewport)

        var placedRects: [CGRect] = []
        placedRects.reserveCapacity(Self.maxTotalVisibleLabels)
        var nextActive = Set<LabelKey>()
        nextActive.reserveCapacity(Self.maxTotalVisibleLabels)
        placedHits.removeAll(keepingCapacity: true)

        var placedDirs = 0
        var placedFiles = 0
        var placedSymbols = 0
        var placedSticky = 0

        func worldToScreen(_ pt: CGPoint) -> CGPoint {
            CGPoint(
                x: halfW + (pt.x - center.x) * safeScale,
                y: halfH + (pt.y - center.y) * safeScale
            )
        }

        func screenToWorld(_ pt: CGPoint) -> CGPoint {
            CGPoint(
                x: center.x + (pt.x - halfW) / safeScale,
                y: center.y + (pt.y - halfH) / safeScale
            )
        }

        func canPlace(_ screenRect: CGRect, padX: CGFloat, padY: CGFloat, requireVerticalFit: Bool = false) -> Bool {
            guard screenRect.intersects(screenBounds) else { return false }
            if requireVerticalFit {
                guard screenRect.minY >= 4 && screenRect.maxY <= viewport.height - 4 else { return false }
            }
            let padded = screenRect.insetBy(dx: -padX, dy: -padY)
            for existing in placedRects {
                if existing.intersects(padded) { return false }
            }
            return true
        }

        func commitLabel(
            key: LabelKey,
            tier: Tier,
            centerWorld: CGPoint,
            screenRect: CGRect,
            padX: CGFloat,
            padY: CGFloat,
            alpha: CGFloat,
            z: Double,
            renderingOrder: Int,
            hit: LabelHit?,
            create: () -> CachedLabel
        ) {
            placedRects.append(screenRect.insetBy(dx: -padX * 0.5, dy: -padY * 0.5))
            nextActive.insert(key)

            let cached = cachedLabel(for: key, create: create)
            let node = cached.node
            node.position = SCNVector3(Double(centerWorld.x), Double(centerWorld.y), z)
            node.scale = SCNVector3(invScale, invScale, 1.0)
            node.opacity = alpha
            node.renderingOrder = renderingOrder
            if node.parent == nil {
                rootNode.addChildNode(node)
            }

            if let hit, alpha > 0.12 {
                let worldW = cached.sizePts.width / safeScale
                let worldH = cached.sizePts.height / safeScale
                let worldRect = CGRect(
                    x: centerWorld.x - worldW * 0.5,
                    y: centerWorld.y - worldH * 0.5,
                    width: worldW,
                    height: worldH
                )
                placedHits.append(PlacedLabelHit(worldRect: worldRect, renderingOrder: renderingOrder, hit: hit))
            }

            switch tier {
            case .dir: placedDirs += 1
            case .file: placedFiles += 1
            case .symbol: placedSymbols += 1
            case .sticky: placedSticky += 1
            }
        }

        let focus: (fileIdx: Int, symbol: SymbolEntry?)?
        if safeScale >= 0.14 && !visibleFileIndices.isEmpty {
            focus = resolveFocus(visibleFileIndices: visibleFileIndices, center: center, visibleRect: visibleRect)
        } else {
            focus = nil
        }

        let dirFadeOut = 1.0 - Self.smoothstep(safeScale, edge0: 0.44, edge1: 0.68)
        let fileFadeOut = 1.0 - Self.smoothstep(safeScale, edge0: 0.72, edge1: 0.92)
        let symFadeOut = 1.0 - Self.smoothstep(safeScale, edge0: 0.50, edge1: 0.70)

        func placeStickyBreadcrumb() {
            guard safeScale >= 0.16, let focus else { return }
            let file = files[focus.fileIdx]
            let fileScreenW = file.frame.width * safeScale
            guard fileScreenW >= 60 else { return }

            let alphaIn = Self.smoothstep(safeScale, edge0: 0.16, edge1: 0.22)
            guard alphaIn > 0.04 else { return }

            let key = LabelKey.sticky(focus.fileIdx, focus.symbol?.index)
            let sizePts = measureStickySize(
                key: key,
                path: file.breadcrumbPath,
                badgeText: file.layer.badgeText,
                symbol: focus.symbol?.breadcrumbName
            )

            let fileLeftX = worldToScreen(CGPoint(x: file.frame.minX, y: center.y)).x
            let fileRightX = worldToScreen(CGPoint(x: file.frame.maxX, y: center.y)).x
            let fileTopY = worldToScreen(CGPoint(x: file.frame.midX, y: file.frame.maxY)).y
            let fileBottomY = worldToScreen(CGPoint(x: file.frame.midX, y: file.frame.minY)).y

            let minLeftX: CGFloat = viewport.width > sizePts.width + 240 ? 220 : 14
            let maxLeftX = max(minLeftX, viewport.width - sizePts.width - 14)
            let desiredLeftX: CGFloat
            if fileScreenW >= sizePts.width + 16 {
                desiredLeftX = fileLeftX + 8
            } else {
                desiredLeftX = (fileLeftX + fileRightX - sizePts.width) * 0.5
            }
            let leftX = min(max(desiredLeftX, minLeftX), maxLeftX)

            let pinnedTopY = viewport.height - 12
            let maxTopY = fileTopY + sizePts.height + 6
            let minTopY = min(pinnedTopY, fileBottomY + sizePts.height)
            let topY = max(minTopY, min(pinnedTopY, maxTopY))

            let screenRect = CGRect(
                x: leftX,
                y: topY - sizePts.height,
                width: sizePts.width,
                height: sizePts.height
            )
            guard screenRect.intersects(screenBounds) else { return }

            let centerWorld = screenToWorld(CGPoint(x: screenRect.midX, y: screenRect.midY))
            let hitTarget: AtlasHitTarget = focus.symbol.map { .symbol(id: $0.id) } ?? .file(path: file.path)
            commitLabel(
                key: key,
                tier: .sticky,
                centerWorld: centerWorld,
                screenRect: screenRect,
                padX: 10,
                padY: 8,
                alpha: alphaIn,
                z: 0.08,
                renderingOrder: 30,
                hit: .target(hitTarget)
            ) {
                Self.makeStickyBreadcrumbLabel(
                    path: file.breadcrumbPath,
                    badgeText: file.layer.badgeText,
                    accentColor: file.accentColor,
                    symbol: focus.symbol?.breadcrumbName,
                    symbolColor: focus.symbol?.textColor,
                    sizePts: sizePts
                )
            }
        }

        func placeDirectories() {
            guard dirFadeOut > 0.02, !visibleDirIndices.isEmpty else { return }
            if dirs.count == 1 && dirs[0].displayName == "root" { return }

            let sortedDirs = visibleDirIndices.sorted { a, b in
                let da = dirs[a], db = dirs[b]
                if da.isTopLandmark != db.isTopLandmark { return da.isTopLandmark }
                if da.priority != db.priority { return da.priority > db.priority }
                return da.index < db.index
            }

            let isFitScale = safeScale < 0.055
            let padX: CGFloat = isFitScale ? 20 : (safeScale < 0.14 ? 14 : 10)
            let padY: CGFloat = isFitScale ? 14 : (safeScale < 0.14 ? 9 : 6)

            for dIdx in sortedDirs {
                if placedDirs >= Self.maxVisibleDirs || nextActive.count >= Self.maxTotalVisibleLabels { break }
                let dir = dirs[dIdx]
                let dirScreenW = dir.frame.width * safeScale
                let dirScreenH = dir.frame.height * safeScale
                let extent = max(dirScreenW, dirScreenH)

                if isFitScale && !dir.isTopLandmark && extent < 28 { continue }

                let alphaIn: CGFloat = dir.isTopLandmark ? 1.0 : (0.72 + 0.28 * Self.smoothstep(extent, edge0: 16, edge1: 46))
                let alpha = alphaIn * dirFadeOut
                guard alpha > 0.04 else { continue }

                let sizePts = measureDirSize(dir)
                // At mid-scale ride cleanly on top of the folder region's top edge so first-row files stay clear
                let headerCenterY = dir.frame.maxY + (sizePts.height * 0.5 - 3.0) / safeScale
                let overviewCenterY = dir.frame.maxY - min(dir.frame.height * 0.24, (sizePts.height * 0.5 + 4.0) / safeScale)
                let topBlend = max(
                    Self.smoothstep(dirScreenH, edge0: 60, edge1: 150),
                    Self.smoothstep(safeScale, edge0: 0.055, edge1: 0.095)
                )
                let anchorY = overviewCenterY + (headerCenterY - overviewCenterY) * topBlend

                let leftAlignBlend = Self.smoothstep(dirScreenW, edge0: sizePts.width + 24, edge1: sizePts.width + 90)
                let leftAnchorX = dir.frame.minX + (sizePts.width * 0.5) / safeScale
                let anchorX = dir.frame.midX + (leftAnchorX - dir.frame.midX) * leftAlignBlend
                let anchorWorld = CGPoint(x: anchorX, y: anchorY)

                let screenCenter = worldToScreen(anchorWorld)
                let screenRect = CGRect(
                    x: screenCenter.x - sizePts.width * 0.5,
                    y: screenCenter.y - sizePts.height * 0.5,
                    width: sizePts.width,
                    height: sizePts.height
                )
                guard canPlace(screenRect, padX: padX, padY: padY) else { continue }

                commitLabel(
                    key: .dir(dIdx),
                    tier: .dir,
                    centerWorld: anchorWorld,
                    screenRect: screenRect,
                    padX: padX,
                    padY: padY,
                    alpha: alpha,
                    z: 0.06,
                    renderingOrder: 22,
                    hit: .directory(index: dIdx)
                ) {
                    Self.makeDirectoryLabel(
                        text: dir.displayName,
                        countSuffix: dir.countSuffix,
                        isLandmark: dir.isTopLandmark,
                        sizePts: sizePts
                    )
                }
            }
        }

        let sortedFiles: [Int]
        if (fileFadeOut > 0.02 || symFadeOut > 0.02) && !visibleFileIndices.isEmpty {
            sortedFiles = visibleFileIndices.sorted { a, b in
                let fa = files[a], fb = files[b]
                if fa.priority != fb.priority { return fa.priority > fb.priority }
                return fa.index < fb.index
            }
        } else {
            sortedFiles = []
        }

        func placeFiles() {
            guard fileFadeOut > 0.02, !sortedFiles.isEmpty else { return }
            let padX: CGFloat = 9
            let padY: CGFloat = 5

            for fIdx in sortedFiles {
                if placedFiles >= Self.maxVisibleFiles || nextActive.count >= Self.maxTotalVisibleLabels { break }
                let file = files[fIdx]
                let fileScreenW = file.frame.width * safeScale
                let fileScreenH = file.frame.height * safeScale
                guard fileScreenW >= 26, fileScreenH >= 16 else { continue }

                let alphaIn = 0.58 + 0.42 * Self.smoothstep(fileScreenW, edge0: 26, edge1: 48)
                let alpha = alphaIn * fileFadeOut
                guard alpha > 0.04 else { continue }

                let sizePts = Self.estimateFileHeaderSize(text: file.displayName, badgeText: file.layer.badgeText)
                // Anchor top-flush with the file sheet's top edge so it stays clear of the folder header above
                let centerWorld = CGPoint(
                    x: file.frame.minX + (sizePts.width * 0.5) / safeScale,
                    y: file.frame.maxY - (sizePts.height * 0.5) / safeScale
                )
                let screenCenter = worldToScreen(centerWorld)
                let screenRect = CGRect(
                    x: screenCenter.x - sizePts.width * 0.5,
                    y: screenCenter.y - sizePts.height * 0.5,
                    width: sizePts.width,
                    height: sizePts.height
                )
                guard canPlace(screenRect, padX: padX, padY: padY) else { continue }

                commitLabel(
                    key: .file(fIdx),
                    tier: .file,
                    centerWorld: centerWorld,
                    screenRect: screenRect,
                    padX: padX,
                    padY: padY,
                    alpha: alpha,
                    z: 0.05,
                    renderingOrder: 21,
                    hit: .target(.file(path: file.path))
                ) {
                    Self.makeFileHeaderLabel(
                        text: file.displayName,
                        badgeText: file.layer.badgeText,
                        textColor: file.textColor,
                        accentColor: file.accentColor,
                        sizePts: sizePts
                    )
                }
            }
        }

        func placeSingleSymbol(_ sym: SymbolEntry, fileIndex fIdx: Int, baseAlpha: CGFloat, padX: CGFloat, padY: CGFloat) {
            let charW = sym.isTypeKind ? Self.symbolTypeCharWidth : Self.symbolCharWidth
            let fontSize: CGFloat = sym.isTypeKind ? 11.0 : 10.5
            let sizePts = Self.estimateSymbolBadgeSize(text: sym.displayName, charWidth: charW, fontSize: fontSize)

            let centerWorld = CGPoint(
                x: sym.frame.minX + (sizePts.width * 0.5 + 5) / safeScale,
                y: sym.frame.maxY - (sizePts.height * 0.5 + 1) / safeScale
            )
            let screenCenter = worldToScreen(centerWorld)
            let screenRect = CGRect(
                x: screenCenter.x - sizePts.width * 0.5,
                y: screenCenter.y - sizePts.height * 0.5,
                width: sizePts.width,
                height: sizePts.height
            )
            guard canPlace(screenRect, padX: padX, padY: padY, requireVerticalFit: true) else { return }

            commitLabel(
                key: .symbol(fIdx, sym.index),
                tier: .symbol,
                centerWorld: centerWorld,
                screenRect: screenRect,
                padX: padX,
                padY: padY,
                alpha: baseAlpha,
                z: 0.04,
                renderingOrder: 20,
                hit: .target(.symbol(id: sym.id))
            ) {
                let font = sym.isTypeKind ? Self.symbolTypeFont : Self.symbolFont
                return Self.makeSymbolBadgeLabel(
                    text: sym.displayName,
                    kindTag: sym.kindTag,
                    font: font,
                    textColor: sym.textColor,
                    kindColor: sym.kindColor,
                    sizePts: sizePts
                )
            }
        }

        func placeSymbols() {
            guard symFadeOut > 0.02, safeScale >= 0.085, !sortedFiles.isEmpty else { return }
            let scaleAlphaIn = 0.45 + 0.55 * Self.smoothstep(safeScale, edge0: 0.085, edge1: 0.14)
            let padX: CGFloat = 8
            let padY: CGFloat = 5

            // Place the focused symbol's declaration badge first so it never loses collision to a neighbor
            if let focus, let focusSym = focus.symbol {
                let file = files[focus.fileIdx]
                let fileScreenW = file.frame.width * safeScale
                if fileScreenW >= 48 && focusSym.frame.maxY >= visibleRect.minY && focusSym.frame.minY <= visibleRect.maxY {
                    let widthAlphaIn = 0.55 + 0.45 * Self.smoothstep(fileScreenW, edge0: 48, edge1: 74)
                    let baseAlpha = scaleAlphaIn * widthAlphaIn * symFadeOut
                    if baseAlpha > 0.04 {
                        placeSingleSymbol(focusSym, fileIndex: focus.fileIdx, baseAlpha: baseAlpha, padX: padX, padY: padY)
                    }
                }
            }

            for fIdx in sortedFiles {
                if placedSymbols >= Self.maxVisibleSymbols || nextActive.count >= Self.maxTotalVisibleLabels { break }
                let file = files[fIdx]
                guard !file.symbols.isEmpty else { continue }
                let fileScreenW = file.frame.width * safeScale
                guard fileScreenW >= 48 else { continue }

                let widthAlphaIn = 0.55 + 0.45 * Self.smoothstep(fileScreenW, edge0: 48, edge1: 74)
                let baseAlpha = scaleAlphaIn * widthAlphaIn * symFadeOut
                guard baseAlpha > 0.04 else { continue }

                let focusSymIdx = (focus?.fileIdx == fIdx) ? focus?.symbol?.index : nil
                var triedInFile = 0
                for sym in file.symbols {
                    if placedSymbols >= Self.maxVisibleSymbols || nextActive.count >= Self.maxTotalVisibleLabels { break }
                    if triedInFile >= Self.maxSymbolsPerFile { break }
                    if sym.index == focusSymIdx { continue }
                    guard sym.frame.maxY >= visibleRect.minY && sym.frame.minY <= visibleRect.maxY else { continue }
                    // At mid-overview zoom, only show meaningful/substantial symbols (types & non-trivial functions)
                    if !sym.isSubstantial && safeScale < 0.28 { continue }
                    triedInFile += 1

                    let symScreenH = sym.frame.height * safeScale
                    if !sym.isTypeKind && symScreenH < 7.0 && safeScale < 0.26 { continue }

                    placeSingleSymbol(sym, fileIndex: fIdx, baseAlpha: baseAlpha, padX: padX, padY: padY)
                }
            }
        }

        // Sticky context breadcrumb goes first so all other tiers yield to it cleanly
        placeStickyBreadcrumb()

        if safeScale < 0.24 {
            placeDirectories()
            placeFiles()
            placeSymbols()
        } else {
            placeFiles()
            placeSymbols()
            placeDirectories()
        }

        // Detach labels no longer visible
        for oldKey in activeKeys where !nextActive.contains(oldKey) {
            labelCache[oldKey]?.node.removeFromParentNode()
        }
        activeKeys = nextActive
        lastActiveDirCount = placedDirs
        lastActiveFileCount = placedFiles
        lastActiveSymbolCount = placedSymbols
        lastActiveStickyCount = placedSticky

        evictCacheIfNeeded()
    }

    // MARK: - Flow Graph Low-Zoom Pills

    func hideFlow() {
        guard let flowRootNode else { return }
        flowRootNode.isHidden = true
        for key in activeFlowKeys {
            labelCache[key]?.node.removeFromParentNode()
        }
        activeFlowKeys.removeAll(keepingCapacity: true)
    }

    func updateFlow(
        nodes: [SymbolGraphNode],
        mode: String,
        center: CGPoint,
        scale: CGFloat,
        viewport: CGSize,
        opacity: CGFloat = 1.0
    ) {
        let safeScale = max(scale, 1e-4)
        // note: fade out before Viewer.readingScale (~0.73) so pills never sit on top of readable sheet headers
        let baseAlpha = (1.0 - Self.smoothstep(safeScale, edge0: 0.45, edge1: 0.65)) * opacity
        guard let flowRootNode, !nodes.isEmpty, viewport.width > 0, viewport.height > 0, baseAlpha > 0.02 else {
            hideFlow()
            return
        }

        flowRootNode.isHidden = false
        let invScale = Double(1.0 / safeScale)
        let screenBounds = CGRect(origin: .zero, size: viewport)
        var placedRects: [CGRect] = []
        var nextActive = Set<LabelKey>()

        func screenRect(center world: CGPoint, size: CGSize) -> CGRect {
            CGRect(
                x: viewport.width * 0.5 + (world.x - center.x) * safeScale - size.width * 0.5,
                y: viewport.height * 0.5 + (world.y - center.y) * safeScale - size.height * 0.5,
                width: size.width,
                height: size.height
            )
        }

        func canPlace(_ sr: CGRect) -> Bool {
            sr.intersects(screenBounds) && !placedRects.contains { $0.intersects(sr.insetBy(dx: -4, dy: -2)) }
        }

        func coversAnySheet(center world: CGPoint, size: CGSize) -> Bool {
            let wr = CGRect(
                x: world.x - (size.width * 0.5 + 2) / safeScale,
                y: world.y - (size.height * 0.5 + 2) / safeScale,
                width: (size.width + 4) / safeScale,
                height: (size.height + 4) / safeScale
            )
            return nodes.contains { $0.frame.intersects(wr) }
        }

        func commit(
            key: LabelKey,
            worldCenter: CGPoint,
            sr: CGRect,
            alpha: CGFloat,
            z: Double,
            order: Int,
            create: () -> CachedLabel
        ) {
            placedRects.append(sr)
            nextActive.insert(key)
            let node = cachedLabel(for: key, create: create).node
            node.position = SCNVector3(Double(worldCenter.x), Double(worldCenter.y), z)
            node.scale = SCNVector3(invScale, invScale, 1.0)
            node.opacity = alpha
            node.renderingOrder = order
            if node.parent == nil { flowRootNode.addChildNode(node) }
        }

        // 1. Worker group pills: one per lane column in "lanes", or per contiguous worker run otherwise
        var groups: [(worker: String, count: Int, frame: CGRect)] = []
        var indexByWorker: [String: Int] = [:]
        for node in nodes {
            let worker = node.kind.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !worker.isEmpty else { continue }
            let matchIdx = mode == "lanes"
                ? indexByWorker[worker]
                : (groups.last?.worker == worker ? groups.count - 1 : nil)
            if let gIdx = matchIdx {
                groups[gIdx].count += 1
                groups[gIdx].frame = groups[gIdx].frame.union(node.frame)
            } else {
                indexByWorker[worker] = groups.count
                groups.append((worker, 1, node.frame))
            }
        }

        for (gIdx, group) in groups.enumerated() {
            let displayWorker = Self.truncateTail(group.worker, maxChars: 28)
            let countSuffix = group.count > 1 ? "\(group.count)" : ""
            let sizePts = Self.measureFlowGroupSize(text: displayWorker, countSuffix: countSuffix)
            let anchorX = group.frame.width * safeScale >= sizePts.width
                ? group.frame.minX + (sizePts.width * 0.5) / safeScale
                : group.frame.midX
            let gapY = (sizePts.height * 0.5 + 6.0) / safeScale
            let gapX = (sizePts.width * 0.5 + 8.0) / safeScale
            let topAlignedY = group.frame.maxY - (sizePts.height * 0.5) / safeScale
            let candidates = [
                CGPoint(x: anchorX, y: group.frame.maxY + gapY),
                CGPoint(x: anchorX, y: group.frame.minY - gapY),
                CGPoint(x: group.frame.maxX + gapX, y: topAlignedY),
                CGPoint(x: group.frame.minX - gapX, y: topAlignedY),
            ]
            guard let chosen = candidates.first(where: {
                !coversAnySheet(center: $0, size: sizePts) && canPlace(screenRect(center: $0, size: sizePts))
            }) else { continue }
            commit(
                key: .flowGroup(gIdx, displayWorker, group.count),
                worldCenter: chosen,
                sr: screenRect(center: chosen, size: sizePts),
                alpha: baseAlpha,
                z: 0.09,
                order: 62
            ) {
                Self.makeDirectoryLabel(
                    text: displayWorker, countSuffix: countSuffix, isLandmark: true, sizePts: sizePts, showIcon: false
                )
            }
        }

        // 2. Numbered method pills, prioritizing the incoming via badge
        for (idx, node) in nodes.enumerated() {
            let sheetScreenW = node.frame.width * safeScale
            guard sheetScreenW >= 28, node.frame.height * safeScale >= 10 else { continue }
            let alpha = (0.55 + 0.45 * Self.smoothstep(sheetScreenW, edge0: 28, edge1: 56)) * baseAlpha
            guard alpha > 0.04 else { continue }

            let trimmed = node.name.trimmingCharacters(in: .whitespacesAndNewlines)
            let shortName = trimmed.split(separator: ".").last.map(String.init) ?? node.fileTag
            let fullText = "\(idx + 1). \(Self.truncateTail(shortName, maxChars: 22))"
            let compactText = "\(idx + 1). \(Self.truncateTail(shortName, maxChars: 12))"
            let incomingBadge = node.badgeText?.trimmingCharacters(in: .whitespacesAndNewlines)
            let badge = (incomingBadge?.isEmpty == false) ? incomingBadge : nil

            let attempts: [(text: String, badge: String?)] = badge.map {
                compactText == fullText ? [(fullText, $0), (fullText, nil)] : [(fullText, $0), (compactText, $0), (fullText, nil)]
            } ?? [(fullText, nil)]

            for attempt in attempts {
                let sizePts = Self.estimateFileHeaderSize(text: attempt.text, badgeText: attempt.badge)
                let x = sheetScreenW >= sizePts.width
                    ? node.frame.minX + (sizePts.width * 0.5) / safeScale
                    : node.frame.midX
                let worldCenter = CGPoint(x: x, y: node.frame.maxY - (sizePts.height * 0.5) / safeScale)
                let sr = screenRect(center: worldCenter, size: sizePts)
                guard canPlace(sr) else { continue }

                let accent = Self.flowBadgeAccent(attempt.badge ?? badge, fallback: node.kindColor)
                commit(
                    key: .flowNode(idx, attempt.text, attempt.badge),
                    worldCenter: worldCenter,
                    sr: sr,
                    alpha: alpha,
                    z: 0.08,
                    order: 60
                ) {
                    Self.makeFileHeaderLabel(
                        text: attempt.text,
                        badgeText: attempt.badge,
                        textColor: Self.fileBaseColor,
                        accentColor: accent,
                        sizePts: sizePts
                    )
                }
                break
            }
        }

        for oldKey in activeFlowKeys where !nextActive.contains(oldKey) {
            labelCache[oldKey]?.node.removeFromParentNode()
        }
        activeFlowKeys = nextActive
        evictCacheIfNeeded()
    }

    // MARK: - Focus Resolution

    private func resolveFocus(
        visibleFileIndices: [Int],
        center: CGPoint,
        visibleRect: CGRect
    ) -> (fileIdx: Int, symbol: SymbolEntry?)? {
        var focusedFileIdx: Int?

        for fIdx in visibleFileIndices {
            if files[fIdx].frame.contains(center) {
                focusedFileIdx = fIdx
                break
            }
        }

        if focusedFileIdx == nil {
            let focusBand = CGRect(
                x: center.x - visibleRect.width * 0.25,
                y: center.y - visibleRect.height * 0.25,
                width: visibleRect.width * 0.5,
                height: visibleRect.height * 0.5
            )
            var bestDistSq = CGFloat.greatestFiniteMagnitude
            for fIdx in visibleFileIndices {
                let r = files[fIdx].frame
                guard r.intersects(focusBand) else { continue }
                let cx = min(max(center.x, r.minX), r.maxX)
                let cy = min(max(center.y, r.minY), r.maxY)
                let dx = center.x - cx
                let dy = center.y - cy
                let d2 = dx * dx + dy * dy
                if d2 < bestDistSq {
                    bestDistSq = d2
                    focusedFileIdx = fIdx
                }
            }
        }

        guard let fIdx = focusedFileIdx else { return nil }
        let file = files[fIdx]

        var bestSym: SymbolEntry?
        for sym in file.symbols where sym.frame.minY <= center.y && sym.frame.maxY >= center.y {
            if let current = bestSym {
                if sym.lineSpan < current.lineSpan || (sym.lineSpan == current.lineSpan && sym.index < current.index) {
                    bestSym = sym
                }
            } else {
                bestSym = sym
            }
        }

        return (fIdx, bestSym)
    }

    // MARK: - Cache Management

    private func cachedLabel(for key: LabelKey, create: () -> CachedLabel) -> CachedLabel {
        cacheClock &+= 1
        cacheOrder[key] = cacheClock
        if let existing = labelCache[key] {
            return existing
        }
        rasterizationCount += 1
        let created = create()
        labelCache[key] = created
        totalCacheBytes += created.bytes
        return created
    }

    private func evictCacheIfNeeded() {
        guard labelCache.count > Self.maxCachedLabels || totalCacheBytes > Self.maxCacheBytes else { return }
        let evictable = labelCache.keys
            .filter { !activeKeys.contains($0) && !activeFlowKeys.contains($0) }
            .sorted { (cacheOrder[$0] ?? 0) < (cacheOrder[$1] ?? 0) }
        for key in evictable {
            guard labelCache.count > Self.maxCachedLabels || totalCacheBytes > Self.maxCacheBytes else { break }
            if let removed = labelCache.removeValue(forKey: key) {
                removed.node.removeFromParentNode()
                totalCacheBytes = max(0, totalCacheBytes - removed.bytes)
            }
            cacheOrder.removeValue(forKey: key)
        }
    }

    private func measureDirSize(_ dir: DirEntry) -> CGSize {
        if let cached = dirSizeCache[dir.index] { return cached }
        let font = dir.isTopLandmark ? Self.dirLandmarkFont : Self.dirFont
        let textSize = (dir.displayName as NSString).size(withAttributes: [.font: font])
        let countText = " · \(dir.countSuffix)"
        let countSize = (countText as NSString).size(withAttributes: [.font: Self.dirCountFont])
        let size = CGSize(
            width: Self.dirPadLeft + Self.dirIconWidth + 5 + ceil(textSize.width) + ceil(countSize.width) + Self.dirPadRight,
            height: ceil(max(textSize.height, 12)) + Self.dirPadY * 2
        )
        dirSizeCache[dir.index] = size
        return size
    }

    private func measureStickySize(key: LabelKey, path: String, badgeText: String?, symbol: String?) -> CGSize {
        if let cached = stickySizeCache[key] { return cached }
        let pathSize = (path as NSString).size(withAttributes: [.font: Self.stickyPathFont])
        var totalW = pathSize.width
        if let badgeText {
            totalW += Self.measureLayerBadgeWidth(badgeText) + Self.fileBadgeGap
        }
        var maxH = pathSize.height
        if let symbol {
            let sepSize = (" › " as NSString).size(withAttributes: [.font: Self.stickyPathFont])
            let symSize = (symbol as NSString).size(withAttributes: [.font: Self.stickySymbolFont])
            totalW += sepSize.width + symSize.width
            maxH = max(maxH, symSize.height)
        }
        let size = CGSize(
            width: ceil(totalW) + Self.stickyPadLeft + Self.stickyPadRight,
            height: ceil(maxH) + Self.stickyPadY * 2
        )
        stickySizeCache[key] = size
        return size
    }

    private static func measureLayerBadgeWidth(_ badge: String) -> CGFloat {
        ceil((badge as NSString).size(withAttributes: [.font: kindChipFont]).width) + fileBadgePadX * 2
    }

    private static func estimateFileHeaderSize(text: String, badgeText: String? = nil) -> CGSize {
        let badgeExtra = badgeText.map { measureLayerBadgeWidth($0) + fileBadgeGap } ?? 0
        let w = ceil(CGFloat(max(1, text.count)) * fileCharWidth) + badgeExtra + filePadLeft + filePadRight
        let h = ceil(11.5 * 1.32) + filePadY * 2
        return CGSize(width: w, height: h)
    }

    private static func estimateSymbolBadgeSize(text: String, charWidth: CGFloat, fontSize: CGFloat) -> CGSize {
        let w = symPadLeft + symChipSize + symChipGap + ceil(CGFloat(max(1, text.count)) * charWidth) + symPadRight
        let h = max(symChipSize + symPadY * 2, ceil(fontSize * 1.28) + symPadY * 2)
        return CGSize(width: w, height: h)
    }

    // MARK: - Label Rasterization

    private static func makePlaneLabel(image: CGImage?, sizePts: CGSize) -> CachedLabel {
        let plane = SCNPlane(width: sizePts.width, height: sizePts.height)
        let mat = SCNMaterial()
        mat.lightingModel = .constant
        mat.diffuse.contents = image
        mat.diffuse.magnificationFilter = .linear
        mat.diffuse.minificationFilter = .linear
        mat.isDoubleSided = false
        mat.writesToDepthBuffer = false
        mat.readsFromDepthBuffer = false
        plane.firstMaterial = mat

        let node = SCNNode(geometry: plane)
        let bytes = image.map { $0.bytesPerRow * $0.height } ?? 0
        return CachedLabel(node: node, sizePts: sizePts, bytes: bytes)
    }

    private static func measureFlowGroupSize(text: String, countSuffix: String) -> CGSize {
        let textSize = (text as NSString).size(withAttributes: [.font: dirLandmarkFont])
        let countW: CGFloat = countSuffix.isEmpty
            ? 0
            : ceil((" · \(countSuffix)" as NSString).size(withAttributes: [.font: dirCountFont]).width)
        return CGSize(
            width: dirPadLeft + ceil(textSize.width) + countW + dirPadRight,
            height: ceil(max(textSize.height, 12)) + dirPadY * 2
        )
    }

    private static func flowBadgeAccent(_ badge: String?, fallback: NSColor) -> NSColor {
        switch badge?.lowercased() {
        case "entry": return NSColor(srgbRed: 0.99, green: 0.78, blue: 0.30, alpha: 1.0)
        case "rpc": return NSColor(srgbRed: 0.30, green: 0.72, blue: 0.99, alpha: 1.0)
        case "scheduled": return NSColor(srgbRed: 0.72, green: 0.52, blue: 0.98, alpha: 1.0)
        case "local": return NSColor(srgbRed: 0.34, green: 0.80, blue: 0.54, alpha: 1.0)
        default: return fallback
        }
    }

    private static func makeDirectoryLabel(
        text: String,
        countSuffix: String,
        isLandmark: Bool,
        sizePts: CGSize,
        showIcon: Bool = true
    ) -> CachedLabel {
        let font = isLandmark ? dirLandmarkFont : dirFont
        let textColor = isLandmark ? dirLandmarkColor : dirSecondaryColor
        let fillColor = isLandmark ? dirLandmarkFill : dirSecondaryFill
        let borderColor = isLandmark ? dirLandmarkBorder : dirSecondaryBorder
        let radius: CGFloat = isLandmark ? 6.0 : 5.0

        let image = renderBitmap(sizePts: sizePts) { ctx in
            let pillRect = CGRect(origin: .zero, size: sizePts).insetBy(dx: 0.75, dy: 0.75)
            let path = CGPath(roundedRect: pillRect, cornerWidth: radius, cornerHeight: radius, transform: nil)

            ctx.saveGState()
            ctx.setFillColor(fillColor.cgColor)
            ctx.addPath(path)
            ctx.fillPath()

            ctx.setStrokeColor(borderColor.cgColor)
            ctx.setLineWidth(isLandmark ? 1.15 : 0.9)
            ctx.addPath(path)
            ctx.strokePath()
            ctx.restoreGState()

            if showIcon {
                // Crisp vector folder icon
                let iconX = dirPadLeft
                let iconY = (sizePts.height - 9.5) * 0.5
                let folderPath = CGMutablePath()
                folderPath.move(to: CGPoint(x: iconX, y: iconY + 1.5))
                folderPath.addLine(to: CGPoint(x: iconX + 4.5, y: iconY + 1.5))
                folderPath.addLine(to: CGPoint(x: iconX + 6.0, y: iconY + 3.0))
                folderPath.addLine(to: CGPoint(x: iconX + 11.5, y: iconY + 3.0))
                folderPath.addLine(to: CGPoint(x: iconX + 11.5, y: iconY + 9.5))
                folderPath.addLine(to: CGPoint(x: iconX, y: iconY + 9.5))
                folderPath.closeSubpath()
                ctx.setFillColor(dirIconColor.withAlphaComponent(isLandmark ? 0.95 : 0.72).cgColor)
                ctx.addPath(folderPath)
                ctx.fillPath()
            }

            let nsText = text as NSString
            let attrs: [NSAttributedString.Key: Any] = [.font: font, .foregroundColor: textColor]
            let measured = nsText.size(withAttributes: attrs)
            let textX = showIcon ? (dirPadLeft + dirIconWidth + 5) : dirPadLeft
            let textY = max(0, (sizePts.height - measured.height) * 0.5)
            nsText.draw(at: NSPoint(x: textX, y: textY), withAttributes: attrs)

            if !countSuffix.isEmpty {
                let nsCount = " · \(countSuffix)" as NSString
                let countAttrs: [NSAttributedString.Key: Any] = [.font: dirCountFont, .foregroundColor: dirCountColor]
                let countMeasured = nsCount.size(withAttributes: countAttrs)
                let countY = max(0, (sizePts.height - countMeasured.height) * 0.5 + 0.5)
                nsCount.draw(at: NSPoint(x: textX + measured.width, y: countY), withAttributes: countAttrs)
            }
        }
        return makePlaneLabel(image: image, sizePts: sizePts)
    }

    private static func drawLayerBadge(
        _ badge: String,
        x: CGFloat,
        containerHeight: CGFloat,
        accentColor: NSColor,
        in ctx: CGContext
    ) -> CGFloat {
        let badgeW = measureLayerBadgeWidth(badge)
        let badgeY = (containerHeight - fileBadgeHeight) * 0.5
        let badgeRect = CGRect(x: x, y: badgeY, width: badgeW, height: fileBadgeHeight)
        let badgePath = CGPath(roundedRect: badgeRect, cornerWidth: 3.0, cornerHeight: 3.0, transform: nil)
        ctx.setFillColor(accentColor.withAlphaComponent(0.26).cgColor)
        ctx.addPath(badgePath)
        ctx.fillPath()

        ctx.setStrokeColor(accentColor.withAlphaComponent(0.55).cgColor)
        ctx.setLineWidth(0.75)
        ctx.addPath(badgePath)
        ctx.strokePath()

        let badgeAttrs: [NSAttributedString.Key: Any] = [
            .font: kindChipFont,
            .foregroundColor: liftColorForDarkMap(accentColor, towardWhite: 0.45),
        ]
        let nsBadge = badge as NSString
        let badgeMeasured = nsBadge.size(withAttributes: badgeAttrs)
        nsBadge.draw(
            at: NSPoint(
                x: badgeRect.midX - badgeMeasured.width * 0.5,
                y: badgeRect.midY - badgeMeasured.height * 0.5
            ),
            withAttributes: badgeAttrs
        )
        return badgeW
    }

    private static func makeFileHeaderLabel(
        text: String,
        badgeText: String?,
        textColor: NSColor,
        accentColor: NSColor,
        sizePts: CGSize
    ) -> CachedLabel {
        let image = renderBitmap(sizePts: sizePts) { ctx in
            let rect = CGRect(origin: .zero, size: sizePts).insetBy(dx: 0.75, dy: 0.75)
            let path = CGPath(roundedRect: rect, cornerWidth: 3.5, cornerHeight: 3.5, transform: nil)
            let bgFill = badgeText == nil ? fileHeaderFill : blend(fileHeaderFill, with: accentColor, fraction: 0.14)

            ctx.saveGState()
            ctx.setFillColor(bgFill.cgColor)
            ctx.addPath(path)
            ctx.fillPath()

            ctx.saveGState()
            ctx.addPath(path)
            ctx.clip()
            // Left extension/layer accent bar
            ctx.setFillColor(accentColor.cgColor)
            ctx.fill(CGRect(x: rect.minX, y: rect.minY, width: 4.0, height: rect.height))
            // Subtle top sheet-edge highlight
            ctx.setFillColor(fileHeaderTopHighlight.cgColor)
            ctx.fill(CGRect(x: rect.minX + 4.0, y: rect.minY, width: max(0, rect.width - 4.0), height: 1.0))
            ctx.restoreGState()

            ctx.setStrokeColor(accentColor.withAlphaComponent(badgeText == nil ? 0.42 : 0.62).cgColor)
            ctx.setLineWidth(0.9)
            ctx.addPath(path)
            ctx.strokePath()
            ctx.restoreGState()

            var textX = filePadLeft
            if let badgeText {
                let badgeW = drawLayerBadge(badgeText, x: textX, containerHeight: sizePts.height, accentColor: accentColor, in: ctx)
                textX += badgeW + fileBadgeGap
            }

            let nsText = text as NSString
            let attrs: [NSAttributedString.Key: Any] = [.font: fileFont, .foregroundColor: textColor]
            let measured = nsText.size(withAttributes: attrs)
            let drawY = max(0, (sizePts.height - measured.height) * 0.5)
            nsText.draw(at: NSPoint(x: textX, y: drawY), withAttributes: attrs)
        }
        return makePlaneLabel(image: image, sizePts: sizePts)
    }

    private static func makeSymbolBadgeLabel(
        text: String,
        kindTag: String,
        font: NSFont,
        textColor: NSColor,
        kindColor: NSColor,
        sizePts: CGSize
    ) -> CachedLabel {
        let image = renderBitmap(sizePts: sizePts) { ctx in
            let rect = CGRect(origin: .zero, size: sizePts).insetBy(dx: 0.75, dy: 0.75)
            let path = CGPath(roundedRect: rect, cornerWidth: 4.0, cornerHeight: 4.0, transform: nil)

            ctx.saveGState()
            ctx.setFillColor(symbolBadgeFill.cgColor)
            ctx.addPath(path)
            ctx.fillPath()

            ctx.setStrokeColor(kindColor.withAlphaComponent(0.38).cgColor)
            ctx.setLineWidth(0.85)
            ctx.addPath(path)
            ctx.strokePath()
            ctx.restoreGState()

            // Tinted kind-monogram chip
            let chipY = (sizePts.height - symChipSize) * 0.5
            let chipRect = CGRect(x: symPadLeft, y: chipY, width: symChipSize, height: symChipSize)
            let chipPath = CGPath(roundedRect: chipRect, cornerWidth: 3.0, cornerHeight: 3.0, transform: nil)
            ctx.setFillColor(kindColor.withAlphaComponent(0.24).cgColor)
            ctx.addPath(chipPath)
            ctx.fillPath()

            let chipAttrs: [NSAttributedString.Key: Any] = [
                .font: kindChipFont,
                .foregroundColor: liftColorForDarkMap(kindColor, towardWhite: 0.35),
            ]
            let nsChip = kindTag as NSString
            let chipMeasured = nsChip.size(withAttributes: chipAttrs)
            nsChip.draw(
                at: NSPoint(
                    x: chipRect.midX - chipMeasured.width * 0.5,
                    y: chipRect.midY - chipMeasured.height * 0.5
                ),
                withAttributes: chipAttrs
            )

            let nsText = text as NSString
            let attrs: [NSAttributedString.Key: Any] = [.font: font, .foregroundColor: textColor]
            let measured = nsText.size(withAttributes: attrs)
            let textX = symPadLeft + symChipSize + symChipGap
            let drawY = max(0, (sizePts.height - measured.height) * 0.5)
            nsText.draw(at: NSPoint(x: textX, y: drawY), withAttributes: attrs)
        }
        return makePlaneLabel(image: image, sizePts: sizePts)
    }

    private static func makeStickyBreadcrumbLabel(
        path: String,
        badgeText: String?,
        accentColor: NSColor,
        symbol: String?,
        symbolColor: NSColor?,
        sizePts: CGSize
    ) -> CachedLabel {
        let image = renderBitmap(sizePts: sizePts) { ctx in
            let pillRect = CGRect(origin: .zero, size: sizePts).insetBy(dx: 0.75, dy: 0.75)
            let cgPath = CGPath(roundedRect: pillRect, cornerWidth: 6.0, cornerHeight: 6.0, transform: nil)

            ctx.saveGState()
            ctx.setShadow(offset: CGSize(width: 0, height: 1), blur: 2.5, color: shadowColor.cgColor)
            ctx.setFillColor(stickyFill.cgColor)
            ctx.addPath(cgPath)
            ctx.fillPath()
            ctx.restoreGState()

            ctx.saveGState()
            ctx.addPath(cgPath)
            ctx.clip()
            ctx.setFillColor(accentColor.cgColor)
            ctx.fill(CGRect(x: pillRect.minX, y: pillRect.minY, width: 3.5, height: pillRect.height))
            ctx.restoreGState()

            ctx.setStrokeColor((badgeText == nil ? stickyBorder : accentColor.withAlphaComponent(0.58)).cgColor)
            ctx.setLineWidth(1.0)
            ctx.addPath(cgPath)
            ctx.strokePath()

            var cursorX = stickyPadLeft
            if let badgeText {
                let badgeW = drawLayerBadge(badgeText, x: cursorX, containerHeight: sizePts.height, accentColor: accentColor, in: ctx)
                cursorX += badgeW + fileBadgeGap
            }

            let pathAttrs: [NSAttributedString.Key: Any] = [
                .font: stickyPathFont,
                .foregroundColor: symbol == nil ? fileBaseColor : stickyPathColor,
            ]
            let nsPath = path as NSString
            let pathMeasured = nsPath.size(withAttributes: pathAttrs)
            let pathY = max(0, (sizePts.height - pathMeasured.height) * 0.5)
            nsPath.draw(at: NSPoint(x: cursorX, y: pathY), withAttributes: pathAttrs)
            cursorX += pathMeasured.width

            if let symbol {
                let sepAttrs: [NSAttributedString.Key: Any] = [
                    .font: stickyPathFont,
                    .foregroundColor: stickySepColor,
                ]
                let nsSep = " › " as NSString
                let sepMeasured = nsSep.size(withAttributes: sepAttrs)
                nsSep.draw(at: NSPoint(x: cursorX, y: pathY), withAttributes: sepAttrs)
                cursorX += sepMeasured.width

                let symAttrs: [NSAttributedString.Key: Any] = [
                    .font: stickySymbolFont,
                    .foregroundColor: symbolColor ?? fileBaseColor,
                ]
                let nsSym = symbol as NSString
                let symMeasured = nsSym.size(withAttributes: symAttrs)
                let symY = max(0, (sizePts.height - symMeasured.height) * 0.5)
                nsSym.draw(at: NSPoint(x: cursorX, y: symY), withAttributes: symAttrs)
            }
        }
        return makePlaneLabel(image: image, sizePts: sizePts)
    }

    private static func renderBitmap(sizePts: CGSize, draw: (CGContext) -> Void) -> CGImage? {
        let backingScale: CGFloat = 2.0
        let pixW = max(2, Int((sizePts.width * backingScale).rounded(.up)))
        let pixH = max(2, Int((sizePts.height * backingScale).rounded(.up)))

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
        ctx.scaleBy(x: CGFloat(pixW) / max(sizePts.width, 1), y: CGFloat(pixH) / max(sizePts.height, 1))
        ctx.translateBy(x: 0, y: sizePts.height)
        ctx.scaleBy(x: 1, y: -1)

        let nsCtx = NSGraphicsContext(cgContext: ctx, flipped: true)
        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = nsCtx
        draw(ctx)
        NSGraphicsContext.restoreGraphicsState()
        return ctx.makeImage()
    }

    // MARK: - Helpers

    private static func kindMonogram(_ kind: String) -> String {
        switch kind.lowercased() {
        case "class": return "C"
        case "struct": return "S"
        case "interface", "protocol", "trait": return "I"
        case "enum": return "E"
        case "type", "typealias": return "T"
        case "function", "func": return "ƒ"
        case "method": return "m"
        default: return "·"
        }
    }

    private static func smoothstep(_ x: CGFloat, edge0: CGFloat, edge1: CGFloat) -> CGFloat {
        guard edge1 > edge0 else { return x >= edge1 ? 1 : 0 }
        let t = min(max((x - edge0) / (edge1 - edge0), 0), 1)
        return t * t * (3 - 2 * t)
    }

    private static func formatDirectoryName(_ name: String) -> String {
        if name == "." || name.isEmpty { return "root" }
        if name.count <= 30 { return name }
        let parts = name.split(separator: "/")
        if parts.count >= 3 {
            let rootAndTail = "\(parts[0])/\(parts[1])/…/\(parts.last!)"
            if rootAndTail.count <= 30 { return rootAndTail }
            let pkgAndTail = "\(parts[1])/…/\(parts.last!)"
            if pkgAndTail.count <= 30 { return pkgAndTail }
        }
        if let last = parts.last, last.count <= 28 {
            return "…/\(last)"
        }
        return "…" + String(name.suffix(28))
    }

    private static func formatBreadcrumbPath(_ path: String, maxChars: Int) -> String {
        guard path.count > maxChars else { return path }
        let parts = path.split(separator: "/")
        if parts.count >= 4 {
            let candidate = "\(parts[0])/\(parts[1])/…/\(parts[parts.count - 2])/\(parts.last!)"
            if candidate.count <= maxChars { return candidate }
            let shorter = "\(parts[0])/…/\(parts[parts.count - 2])/\(parts.last!)"
            if shorter.count <= maxChars { return shorter }
        }
        return "…" + String(path.suffix(maxChars - 1))
    }

    private static func truncateTail(_ text: String, maxChars: Int) -> String {
        guard text.count > maxChars, maxChars > 2 else { return text }
        return String(text.prefix(maxChars - 1)) + "…"
    }

    private static func isSecondaryDirectory(_ name: String) -> Bool {
        if FileLayer.classify("\(name)/_") != .source {
            return true
        }
        let lower = name.lowercased()
        return lower.hasSuffix("/migrations") || lower.contains("/migrations/")
            || lower.hasSuffix("/examples") || lower.contains("/examples/")
    }

    private static func directoryStructuralWeight(_ name: String) -> Double {
        switch FileLayer.classify("\(name)/_") {
        case .tests: return 0.48
        case .fixtures, .stories: return 0.52
        case .source: break
        }
        let lower = name.lowercased()
        if lower.hasSuffix("/migrations") || lower.contains("/migrations/")
            || lower.hasSuffix("/examples") || lower.contains("/examples/") {
            return 0.52
        }
        if lower.hasSuffix("/src") {
            return 1.45
        }
        if lower.contains("/src/") {
            return 1.15
        }
        return 1.0
    }

    private static func isTypeKind(_ kind: String) -> Bool {
        switch kind.lowercased() {
        case "class", "struct", "enum", "protocol", "interface", "trait", "type", "typealias":
            return true
        default:
            return false
        }
    }

    private static func liftColorForDarkMap(_ color: NSColor, towardWhite fraction: CGFloat) -> NSColor {
        blend(color, with: .white, fraction: fraction)
    }

    private static func blend(_ a: NSColor, with b: NSColor, fraction: CGFloat) -> NSColor {
        let ca = a.usingColorSpace(.sRGB) ?? a
        let cb = b.usingColorSpace(.sRGB) ?? b
        let t = min(max(fraction, 0), 1)
        return NSColor(
            srgbRed: ca.redComponent + (cb.redComponent - ca.redComponent) * t,
            green: ca.greenComponent + (cb.greenComponent - ca.greenComponent) * t,
            blue: ca.blueComponent + (cb.blueComponent - ca.blueComponent) * t,
            alpha: 1.0
        )
    }
}
