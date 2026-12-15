import AppKit
import CoreGraphics
import Foundation
import SceneKit

final class MapLabelsOverlay {
    struct SymbolInput {
        let index: Int
        let name: String
        let kind: String
        let startLine: Int
        let endLine: Int
        let frame: CGRect
        let color: NSColor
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
        let frame: CGRect
        let priority: Double
        let isTopLandmark: Bool
    }

    private struct SymbolEntry {
        let index: Int
        let displayName: String
        let breadcrumbName: String
        let frame: CGRect
        let lineSpan: Int
        let kindColor: NSColor
        let textColor: NSColor
        let priority: Double
        let isTypeKind: Bool
    }

    private struct FileEntry {
        let index: Int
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
    }

    private enum Tier {
        case dir
        case file
        case symbol
        case sticky
    }

    private struct CachedLabel {
        let node: SCNNode
        let sizePts: CGSize
        let bytes: Int
    }

    // MARK: - Typography & Limits

    private static let dirLandmarkFont = NSFont.systemFont(ofSize: 13.5, weight: .bold)
    private static let dirFont = NSFont.systemFont(ofSize: 11.5, weight: .semibold)
    private static let fileFont = NSFont.monospacedSystemFont(ofSize: 11.5, weight: .semibold)
    private static let symbolTypeFont = NSFont.monospacedSystemFont(ofSize: 11.5, weight: .semibold)
    private static let symbolFont = NSFont.monospacedSystemFont(ofSize: 11.0, weight: .medium)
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

    private static let dirPadX: CGFloat = 8
    private static let dirPadY: CGFloat = 4
    private static let badgePadLeft: CGFloat = 9
    private static let badgePadRight: CGFloat = 7
    private static let badgePadY: CGFloat = 3
    private static let stickyPadLeft: CGFloat = 12
    private static let stickyPadRight: CGFloat = 11
    private static let stickyPadY: CGFloat = 5.5

    private static let dirLandmarkFill = NSColor(srgbRed: 0.032, green: 0.044, blue: 0.068, alpha: 0.86)
    private static let dirLandmarkBorder = NSColor(srgbRed: 0.44, green: 0.56, blue: 0.74, alpha: 0.36)
    private static let dirSecondaryFill = NSColor(srgbRed: 0.032, green: 0.044, blue: 0.068, alpha: 0.72)
    private static let dirSecondaryBorder = NSColor(srgbRed: 0.34, green: 0.44, blue: 0.58, alpha: 0.22)

    private static let badgeFill = NSColor(srgbRed: 0.038, green: 0.052, blue: 0.078, alpha: 0.93)
    private static let stickyFill = NSColor(srgbRed: 0.038, green: 0.052, blue: 0.080, alpha: 0.95)
    private static let stickyBorder = NSColor(srgbRed: 0.36, green: 0.48, blue: 0.66, alpha: 0.55)
    private static let shadowColor = NSColor(srgbRed: 0.01, green: 0.015, blue: 0.025, alpha: 0.85)

    private static let dirLandmarkColor = NSColor(srgbRed: 0.93, green: 0.96, blue: 1.00, alpha: 1.0)
    private static let dirSecondaryColor = NSColor(srgbRed: 0.73, green: 0.82, blue: 0.92, alpha: 1.0)
    private static let fileBaseColor = NSColor(srgbRed: 0.94, green: 0.97, blue: 1.00, alpha: 1.0)
    private static let stickyPathColor = NSColor(srgbRed: 0.77, green: 0.84, blue: 0.93, alpha: 1.0)
    private static let stickySepColor = NSColor(srgbRed: 0.46, green: 0.55, blue: 0.68, alpha: 1.0)

    private static let maxVisibleDirs = 30
    private static let maxVisibleFiles = 48
    private static let maxVisibleSymbols = 84
    private static let maxTotalVisibleLabels = 110
    private static let maxSymbolsPerFile = 28

    private static let maxCachedLabels = 450
    private static let maxCacheBytes = 16 * 1024 * 1024

    // MARK: - State

    private let rootNode: SCNNode
    private let dirs: [DirEntry]
    private let files: [FileEntry]

    private var dirSizeCache: [Int: CGSize] = [:]
    private var stickySizeCache: [LabelKey: CGSize] = [:]
    private var labelCache: [LabelKey: CachedLabel] = [:]
    private var cacheOrder: [LabelKey: UInt64] = [:]
    private var cacheClock: UInt64 = 0
    private var totalCacheBytes: Int = 0
    private var activeKeys = Set<LabelKey>()

    // Diagnostics for verification
    private(set) var lastActiveDirCount = 0
    private(set) var lastActiveFileCount = 0
    private(set) var lastActiveSymbolCount = 0
    private(set) var lastActiveStickyCount = 0
    private(set) var rasterizationCount = 0
    var cachedLabelCount: Int { labelCache.count }
    var cachedLabelBytes: Int { totalCacheBytes }

    // MARK: - Init

    init(parentNode: SCNNode, dirs: [DirInput], files: [FileInput]) {
        let container = SCNNode()
        container.name = "mapLabelsRoot"
        parentNode.addChildNode(container)
        self.rootNode = container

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
                frame: d.frame,
                priority: score,
                isTopLandmark: score >= topCutoff && d.fileCount >= 3 && !Self.isSecondaryDirectory(d.name)
            )
        }

        self.files = files.map { f in
            let isTest = Self.isTestPath(f.path)
            let fileWeight = isTest ? 0.78 : 1.0
            let filePriority = (Double(f.symbols.count) * 14.0 + Double(f.callCount) * 6.0 + sqrt(Double(max(1, f.lineCount))) * 4.0) * fileWeight

            let symbolEntries: [SymbolEntry] = f.symbols
                .map { s in
                    let isType = Self.isTypeKind(s.kind)
                    let span = max(1, s.endLine - s.startLine + 1)
                    let kindBoost: Double
                    if isType {
                        kindBoost = 48.0
                    } else if s.kind.lowercased() == "function" || s.kind.lowercased() == "func" {
                        kindBoost = 22.0
                    } else {
                        kindBoost = 12.0
                    }
                    let symPriority = kindBoost + sqrt(Double(span)) * 6.0
                    return SymbolEntry(
                        index: s.index,
                        displayName: Self.truncateTail(s.name, maxChars: 24),
                        breadcrumbName: Self.truncateTail(s.name, maxChars: 34),
                        frame: s.frame,
                        lineSpan: span,
                        kindColor: s.color,
                        textColor: Self.liftColorForDarkMap(s.color, towardWhite: isType ? 0.55 : 0.72),
                        priority: symPriority,
                        isTypeKind: isType
                    )
                }
                .sorted { a, b in
                    if a.priority != b.priority { return a.priority > b.priority }
                    return a.index < b.index
                }

            return FileEntry(
                index: f.index,
                displayName: Self.truncateTail(f.fileName, maxChars: 26),
                breadcrumbPath: Self.formatBreadcrumbPath(f.path, maxChars: 48),
                frame: f.frame,
                accentColor: f.accentColor,
                textColor: Self.blend(Self.fileBaseColor, with: f.accentColor, fraction: 0.16),
                priority: filePriority,
                symbols: symbolEntries
            )
        }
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

            switch tier {
            case .dir: placedDirs += 1
            case .file: placedFiles += 1
            case .symbol: placedSymbols += 1
            case .sticky: placedSticky += 1
            }
        }

        // Resolve the focused file + innermost enclosing symbol once for both sticky breadcrumb and focus badge priority
        let focus: (fileIdx: Int, symbol: SymbolEntry?)?
        if safeScale >= 0.14 && !visibleFileIndices.isEmpty {
            focus = resolveFocus(visibleFileIndices: visibleFileIndices, center: center, visibleRect: visibleRect)
        } else {
            focus = nil
        }

        // MARK: Helper Passes

        let dirFadeOut = 1.0 - Self.smoothstep(safeScale, edge0: 0.46, edge1: 0.72)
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
            let sizePts = measureStickySize(key: key, path: file.breadcrumbPath, symbol: focus.symbol?.breadcrumbName)

            let fileLeftX = worldToScreen(CGPoint(x: file.frame.minX, y: center.y)).x
            let fileRightX = worldToScreen(CGPoint(x: file.frame.maxX, y: center.y)).x
            let fileTopY = worldToScreen(CGPoint(x: file.frame.midX, y: file.frame.maxY)).y
            let fileBottomY = worldToScreen(CGPoint(x: file.frame.midX, y: file.frame.minY)).y

            // Horizontal: flush with wide code card, centered over narrow strip; clear top-left HUD on normal windows
            let minLeftX: CGFloat = viewport.width > sizePts.width + 240 ? 220 : 14
            let maxLeftX = max(minLeftX, viewport.width - sizePts.width - 14)
            let desiredLeftX: CGFloat
            if fileScreenW >= sizePts.width + 16 {
                desiredLeftX = fileLeftX + 8
            } else {
                desiredLeftX = (fileLeftX + fileRightX - sizePts.width) * 0.5
            }
            let leftX = min(max(desiredLeftX, minLeftX), maxLeftX)

            // Vertical: sticky at top of viewport while deep inside the file, rides with file top when scrolled up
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
            commitLabel(
                key: key,
                tier: .sticky,
                centerWorld: centerWorld,
                screenRect: screenRect,
                padX: 10,
                padY: 8,
                alpha: alphaIn,
                z: 0.08,
                renderingOrder: 30
            ) {
                Self.makeStickyBreadcrumbLabel(
                    path: file.breadcrumbPath,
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

            let isFitScale = safeScale < 0.05
            let padX: CGFloat = isFitScale ? 18 : (safeScale < 0.12 ? 12 : 9)
            let padY: CGFloat = isFitScale ? 12 : (safeScale < 0.12 ? 8 : 5)

            for dIdx in sortedDirs {
                if placedDirs >= Self.maxVisibleDirs || nextActive.count >= Self.maxTotalVisibleLabels { break }
                let dir = dirs[dIdx]
                let dirScreenW = dir.frame.width * safeScale
                let dirScreenH = dir.frame.height * safeScale
                let extent = max(dirScreenW, dirScreenH)

                if isFitScale && !dir.isTopLandmark && extent < 24 { continue }

                let alphaIn: CGFloat = dir.isTopLandmark ? 1.0 : (0.72 + 0.28 * Self.smoothstep(extent, edge0: 14, edge1: 42))
                let alpha = alphaIn * dirFadeOut
                guard alpha > 0.04 else { continue }

                let sizePts = measureDirSize(dir)
                let topBlend = Self.smoothstep(dirScreenH, edge0: 95, edge1: 210)
                let topAnchorY = dir.frame.maxY - (sizePts.height * 0.5 + 3) / safeScale
                let anchorY = dir.frame.midY + (topAnchorY - dir.frame.midY) * topBlend
                let anchorWorld = CGPoint(x: dir.frame.midX, y: anchorY)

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
                    renderingOrder: 22
                ) {
                    let font = dir.isTopLandmark ? Self.dirLandmarkFont : Self.dirFont
                    let color = dir.isTopLandmark ? Self.dirLandmarkColor : Self.dirSecondaryColor
                    let fill = dir.isTopLandmark ? Self.dirLandmarkFill : Self.dirSecondaryFill
                    let border = dir.isTopLandmark ? Self.dirLandmarkBorder : Self.dirSecondaryBorder
                    return Self.makePillLabel(
                        text: dir.displayName,
                        font: font,
                        textColor: color,
                        fillColor: fill,
                        borderColor: border,
                        accentColor: nil,
                        cornerRadius: dir.isTopLandmark ? 5 : 4,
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
            let padX: CGFloat = 7
            let padY: CGFloat = 3

            for fIdx in sortedFiles {
                if placedFiles >= Self.maxVisibleFiles || nextActive.count >= Self.maxTotalVisibleLabels { break }
                let file = files[fIdx]
                let fileScreenW = file.frame.width * safeScale
                let fileScreenH = file.frame.height * safeScale
                guard fileScreenW >= 24, fileScreenH >= 14 else { continue }

                let alphaIn = 0.55 + 0.45 * Self.smoothstep(fileScreenW, edge0: 24, edge1: 44)
                let alpha = alphaIn * fileFadeOut
                guard alpha > 0.04 else { continue }

                let sizePts = Self.estimateBadgeSize(text: file.displayName, charWidth: Self.fileCharWidth, fontSize: 11.5)
                let centerWorld = CGPoint(
                    x: file.frame.minX + (sizePts.width * 0.5 + 2) / safeScale,
                    y: file.frame.maxY + (sizePts.height * 0.5 + 2) / safeScale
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
                    renderingOrder: 21
                ) {
                    Self.makePillLabel(
                        text: file.displayName,
                        font: Self.fileFont,
                        textColor: file.textColor,
                        fillColor: Self.badgeFill,
                        borderColor: file.accentColor.withAlphaComponent(0.35),
                        accentColor: file.accentColor,
                        cornerRadius: 4,
                        sizePts: sizePts
                    )
                }
            }
        }

        func placeSingleSymbol(_ sym: SymbolEntry, fileIndex fIdx: Int, baseAlpha: CGFloat, padX: CGFloat, padY: CGFloat) {
            let charW = sym.isTypeKind ? Self.symbolTypeCharWidth : Self.symbolCharWidth
            let fontSize: CGFloat = sym.isTypeKind ? 11.5 : 11.0
            let sizePts = Self.estimateBadgeSize(text: sym.displayName, charWidth: charW, fontSize: fontSize)

            let centerWorld = CGPoint(
                x: sym.frame.minX + (sizePts.width * 0.5 + 4) / safeScale,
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
                renderingOrder: 20
            ) {
                let font = sym.isTypeKind ? Self.symbolTypeFont : Self.symbolFont
                return Self.makePillLabel(
                    text: sym.displayName,
                    font: font,
                    textColor: sym.textColor,
                    fillColor: Self.badgeFill,
                    borderColor: sym.kindColor.withAlphaComponent(0.42),
                    accentColor: sym.kindColor,
                    cornerRadius: 4,
                    sizePts: sizePts
                )
            }
        }

        func placeSymbols() {
            guard symFadeOut > 0.02, safeScale >= 0.075, !sortedFiles.isEmpty else { return }
            let scaleAlphaIn = 0.45 + 0.55 * Self.smoothstep(safeScale, edge0: 0.075, edge1: 0.12)
            let padX: CGFloat = 6
            let padY: CGFloat = 3

            // Place the focused symbol's declaration badge first so it never loses collision to a neighbor
            if let focus, let focusSym = focus.symbol {
                let file = files[focus.fileIdx]
                let fileScreenW = file.frame.width * safeScale
                if fileScreenW >= 44 && focusSym.frame.maxY >= visibleRect.minY && focusSym.frame.minY <= visibleRect.maxY {
                    let widthAlphaIn = 0.55 + 0.45 * Self.smoothstep(fileScreenW, edge0: 44, edge1: 68)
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
                guard fileScreenW >= 44 else { continue }

                let widthAlphaIn = 0.55 + 0.45 * Self.smoothstep(fileScreenW, edge0: 44, edge1: 68)
                let baseAlpha = scaleAlphaIn * widthAlphaIn * symFadeOut
                guard baseAlpha > 0.04 else { continue }

                let focusSymIdx = (focus?.fileIdx == fIdx) ? focus?.symbol?.index : nil
                var triedInFile = 0
                for sym in file.symbols {
                    if placedSymbols >= Self.maxVisibleSymbols || nextActive.count >= Self.maxTotalVisibleLabels { break }
                    if triedInFile >= Self.maxSymbolsPerFile { break }
                    if sym.index == focusSymIdx { continue }
                    guard sym.frame.maxY >= visibleRect.minY && sym.frame.minY <= visibleRect.maxY else { continue }
                    triedInFile += 1

                    let symScreenH = sym.frame.height * safeScale
                    if !sym.isTypeKind && symScreenH < 5.5 && safeScale < 0.24 { continue }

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

    // MARK: - Focus Resolution

    private func resolveFocus(
        visibleFileIndices: [Int],
        center: CGPoint,
        visibleRect: CGRect
    ) -> (fileIdx: Int, symbol: SymbolEntry?)? {
        var focusedFileIdx: Int?

        // 1. Direct containment at camera center
        for fIdx in visibleFileIndices {
            if files[fIdx].frame.contains(center) {
                focusedFileIdx = fIdx
                break
            }
        }

        // 2. Fallback: nearest visible file intersecting the central focus region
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

        // Pick innermost symbol containing center.y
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
            .filter { !activeKeys.contains($0) }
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
        let size = CGSize(
            width: ceil(textSize.width) + Self.dirPadX * 2,
            height: ceil(textSize.height) + Self.dirPadY * 2
        )
        dirSizeCache[dir.index] = size
        return size
    }

    private func measureStickySize(key: LabelKey, path: String, symbol: String?) -> CGSize {
        if let cached = stickySizeCache[key] { return cached }
        let pathSize = (path as NSString).size(withAttributes: [.font: Self.stickyPathFont])
        var totalW = pathSize.width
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

    private static func estimateBadgeSize(text: String, charWidth: CGFloat, fontSize: CGFloat) -> CGSize {
        let w = ceil(CGFloat(max(1, text.count)) * charWidth) + badgePadLeft + badgePadRight
        let h = ceil(fontSize * 1.28) + badgePadY * 2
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

    private static func makePillLabel(
        text: String,
        font: NSFont,
        textColor: NSColor,
        fillColor: NSColor,
        borderColor: NSColor,
        accentColor: NSColor?,
        cornerRadius: CGFloat,
        sizePts: CGSize
    ) -> CachedLabel {
        let image = renderBitmap(sizePts: sizePts) { ctx in
            let pillRect = CGRect(origin: .zero, size: sizePts).insetBy(dx: 0.75, dy: 0.75)
            let path = CGPath(roundedRect: pillRect, cornerWidth: cornerRadius, cornerHeight: cornerRadius, transform: nil)

            ctx.saveGState()
            ctx.setFillColor(fillColor.cgColor)
            ctx.addPath(path)
            ctx.fillPath()

            if let accentColor {
                ctx.saveGState()
                ctx.addPath(path)
                ctx.clip()
                ctx.setFillColor(accentColor.cgColor)
                ctx.fill(CGRect(x: pillRect.minX, y: pillRect.minY, width: 3.0, height: pillRect.height))
                ctx.restoreGState()
            }

            ctx.setStrokeColor(borderColor.cgColor)
            ctx.setLineWidth(0.9)
            ctx.addPath(path)
            ctx.strokePath()
            ctx.restoreGState()

            let nsText = text as NSString
            let attrs: [NSAttributedString.Key: Any] = [.font: font, .foregroundColor: textColor]
            let measured = nsText.size(withAttributes: attrs)
            let drawX: CGFloat = accentColor != nil ? badgePadLeft : max(dirPadX * 0.5, (sizePts.width - measured.width) * 0.5)
            let drawY = max(0, (sizePts.height - measured.height) * 0.5)
            nsText.draw(at: NSPoint(x: drawX, y: drawY), withAttributes: attrs)
        }
        return makePlaneLabel(image: image, sizePts: sizePts)
    }

    private static func makeStickyBreadcrumbLabel(
        path: String,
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

            ctx.setStrokeColor(stickyBorder.cgColor)
            ctx.setLineWidth(1.0)
            ctx.addPath(cgPath)
            ctx.strokePath()

            let pathAttrs: [NSAttributedString.Key: Any] = [
                .font: stickyPathFont,
                .foregroundColor: symbol == nil ? fileBaseColor : stickyPathColor,
            ]
            let nsPath = path as NSString
            let pathMeasured = nsPath.size(withAttributes: pathAttrs)
            var cursorX = stickyPadLeft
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
        let lower = name.lowercased()
        return lower.hasSuffix("/tests") || lower.contains("/tests/")
            || lower.hasSuffix("/test") || lower.contains("/test/")
            || lower.contains("/__tests__")
            || lower.hasSuffix("/migrations") || lower.contains("/migrations/")
            || lower.hasSuffix("/examples") || lower.contains("/examples/")
            || lower.contains("/fixtures") || lower.contains("/mocks")
    }

    private static func directoryStructuralWeight(_ name: String) -> Double {
        let lower = name.lowercased()
        if lower.hasSuffix("/tests") || lower.contains("/tests/")
            || lower.hasSuffix("/test") || lower.contains("/test/")
            || lower.contains("/__tests__") {
            return 0.48
        }
        if lower.hasSuffix("/migrations") || lower.contains("/migrations/")
            || lower.hasSuffix("/examples") || lower.contains("/examples/")
            || lower.contains("/fixtures") || lower.contains("/mocks") {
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

    private static func isTestPath(_ path: String) -> Bool {
        let lower = path.lowercased()
        return lower.contains(".test.") || lower.contains(".spec.") || lower.contains("/tests/") || lower.contains("/__tests__/")
    }

    private static func isTypeKind(_ kind: String) -> Bool {
        switch kind.lowercased() {
        case "class", "struct", "enum", "protocol", "interface", "trait":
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
