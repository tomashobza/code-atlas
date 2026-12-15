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
    let line: Int?
    let excerpt: String?
    let badgeText: String?
    let subtitle: String?

    init(
        id: String,
        name: String,
        kind: String,
        filePath: String,
        fileTag: String,
        fileColor: NSColor,
        kindColor: NSColor,
        role: Role,
        frame: CGRect,
        line: Int? = nil,
        excerpt: String? = nil,
        badgeText: String? = nil,
        subtitle: String? = nil
    ) {
        self.id = id
        self.name = name
        self.kind = kind
        self.filePath = filePath
        self.fileTag = fileTag
        self.fileColor = fileColor
        self.kindColor = kindColor
        self.role = role
        self.frame = frame
        self.line = line
        self.excerpt = excerpt
        self.badgeText = badgeText
        self.subtitle = subtitle
    }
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
    let totalReferenceCount: Int?

    init(
        focusID: String,
        focusName: String,
        nodes: [SymbolGraphNode],
        edges: [SymbolGraphEdge],
        bounds: CGRect,
        posBySymbol: [String: CGPoint],
        totalReferenceCount: Int? = nil
    ) {
        self.focusID = focusID
        self.focusName = focusName
        self.nodes = nodes
        self.edges = edges
        self.bounds = bounds
        self.posBySymbol = posBySymbol
        self.totalReferenceCount = totalReferenceCount
    }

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
    static let maxReferenceSites = 12
    private static let siteIDPrefix = "ref-site:"

    private struct SymbolMeta {
        let id: String
        let name: String
        let kind: String
        let filePath: String
        let declarationLine: Int?
    }

    private let symbols: [String: SymbolMeta]
    private let fileLines: [String: [String]]
    private let incoming: [String: [String: Int]]
    private let outgoing: [String: [String: Int]]
    private let refs: [AtlasReference]?
    private let refIndicesByTarget: [String: [Int]]

    init(index: AtlasIndex) {
        var metaByID: [String: SymbolMeta] = [:]
        metaByID.reserveCapacity(index.files.reduce(0) { $0 + $1.symbols.count })
        var linesByFile: [String: [String]] = [:]
        linesByFile.reserveCapacity(index.files.count)

        for file in index.files {
            linesByFile[file.path] = file.lines
            for sym in file.symbols where metaByID[sym.id] == nil {
                metaByID[sym.id] = SymbolMeta(
                    id: sym.id,
                    name: sym.name,
                    kind: sym.kind,
                    filePath: file.path,
                    declarationLine: sym.nameLine ?? sym.startLine
                )
            }
        }

        var inMap: [String: [String: Int]] = [:]
        var outMap: [String: [String: Int]] = [:]

        for call in index.calls {
            if metaByID[call.from] == nil {
                metaByID[call.from] = SymbolMeta(
                    id: call.from,
                    name: Self.fallbackSymbolName(call.from),
                    kind: "function",
                    filePath: call.file,
                    declarationLine: nil
                )
            }
            if metaByID[call.to] == nil {
                metaByID[call.to] = SymbolMeta(
                    id: call.to,
                    name: Self.fallbackSymbolName(call.to),
                    kind: "function",
                    filePath: "",
                    declarationLine: nil
                )
            }
            guard call.from != call.to else { continue }
            outMap[call.from, default: [:]][call.to, default: 0] += 1
            inMap[call.to, default: [:]][call.from, default: 0] += 1
        }

        var groupedRefs: [String: [Int]] = [:]
        if let allRefs = index.refs {
            for (idx, ref) in allRefs.enumerated() {
                if metaByID[ref.to] == nil {
                    metaByID[ref.to] = SymbolMeta(
                        id: ref.to,
                        name: Self.fallbackSymbolName(ref.to),
                        kind: "symbol",
                        filePath: "",
                        declarationLine: nil
                    )
                }
                groupedRefs[ref.to, default: []].append(idx)
            }
        }

        self.symbols = metaByID
        self.fileLines = linesByFile
        self.incoming = inMap
        self.outgoing = outMap
        self.refs = index.refs
        self.refIndicesByTarget = groupedRefs
    }

    func contains(_ symbolID: String) -> Bool {
        symbols[symbolID] != nil
    }

    func referenceLocation(for id: String) -> (file: String, line: Int)? {
        guard let refs,
              id.hasPrefix(Self.siteIDPrefix),
              let idx = Int(id.dropFirst(Self.siteIDPrefix.count)),
              refs.indices.contains(idx) else {
            return nil
        }
        let ref = refs[idx]
        return (file: ref.file, line: ref.line)
    }

    func neighborhood(for focusID: String) -> SymbolNeighborhood? {
        guard let focusMeta = symbols[focusID] else { return nil }
        if refs != nil {
            return referenceNeighborhood(for: focusMeta)
        }
        return callNeighborhood(for: focusMeta)
    }

    private func referenceNeighborhood(for focusMeta: SymbolMeta) -> SymbolNeighborhood {
        let allRefs = refs ?? []
        let rawIndices = refIndicesByTarget[focusMeta.id] ?? []

        // Deduplicate identical (file, line, column, endColumn) sites while preserving deterministic first index.
        struct SiteKey: Hashable {
            let file: String
            let line: Int
            let column: Int
            let endColumn: Int
        }
        var seenSites = Set<SiteKey>()
        seenSites.reserveCapacity(rawIndices.count)
        var uniqueIndices: [Int] = []
        uniqueIndices.reserveCapacity(rawIndices.count)
        for idx in rawIndices {
            let ref = allRefs[idx]
            let key = SiteKey(file: ref.file, line: ref.line, column: ref.column, endColumn: ref.endColumn)
            if seenSites.insert(key).inserted {
                uniqueIndices.append(idx)
            }
        }

        let totalRefs = uniqueIndices.count
        let rankedIndices = rankReferenceSites(uniqueIndices, allRefs: allRefs, focusFile: focusMeta.filePath)
        let shownIndices = Array(rankedIndices.prefix(Self.maxReferenceSites))

        let focusW: CGFloat = 360
        let focusH: CGFloat = 104
        let siteW: CGFloat = 340
        let siteH: CGFloat = 84
        let colGap: CGFloat = 160
        let rowGap: CGFloat = 18

        var nodes: [SymbolGraphNode] = []
        nodes.reserveCapacity(1 + shownIndices.count)
        var posBySymbol: [String: CGPoint] = [:]
        var bounds = CGRect.null

        let focusFileColor = focusMeta.filePath.isEmpty
            ? SymbolGraphPalette.mutedText
            : SymbolGraphPalette.fileTagColor(focusMeta.filePath)
        let focusFileTag = Self.fileTagWithLine(focusMeta.filePath, line: focusMeta.declarationLine)
        let focusExcerpt = focusMeta.declarationLine.flatMap { sourceExcerpt(file: focusMeta.filePath, line: $0, focusColumn: nil) }
        let totalLabel: String
        if totalRefs > shownIndices.count {
            totalLabel = "\(shownIndices.count) of \(totalRefs) refs"
        } else {
            totalLabel = totalRefs == 1 ? "1 ref" : "\(totalRefs) refs"
        }

        let focusFrame = CGRect(x: -focusW * 0.5, y: -focusH * 0.5, width: focusW, height: focusH)
        let focusNode = SymbolGraphNode(
            id: focusMeta.id,
            name: focusMeta.name,
            kind: focusMeta.kind,
            filePath: focusMeta.filePath,
            fileTag: focusFileTag,
            fileColor: focusFileColor,
            kindColor: SymbolGraphPalette.kindColor(focusMeta.kind),
            role: .focus,
            frame: focusFrame,
            line: focusMeta.declarationLine,
            excerpt: focusExcerpt,
            badgeText: "focus",
            subtitle: totalLabel
        )
        nodes.append(focusNode)
        posBySymbol[focusNode.id] = CGPoint(x: focusFrame.midX, y: focusFrame.midY)
        bounds = bounds.union(focusFrame)

        var edges: [SymbolGraphEdge] = []
        edges.reserveCapacity(shownIndices.count)

        if !shownIndices.isEmpty {
            let colH = CGFloat(shownIndices.count) * siteH + CGFloat(max(0, shownIndices.count - 1)) * rowGap
            let startTopY = colH * 0.5
            let x = focusFrame.minX - colGap - siteW

            for (row, refIdx) in shownIndices.enumerated() {
                let ref = allRefs[refIdx]
                let siteID = Self.siteID(for: refIdx)
                let topY = startTopY - CGFloat(row) * (siteH + rowGap)
                let rect = CGRect(x: x, y: topY - siteH, width: siteW, height: siteH)

                let isTopLevel = ref.from == nil
                let ownerMeta = ref.from.flatMap { symbols[$0] }
                let displayName: String
                let displayKind: String
                let kindColor: NSColor
                if let ownerMeta {
                    displayName = ownerMeta.name
                    displayKind = ownerMeta.kind
                    kindColor = SymbolGraphPalette.kindColor(ownerMeta.kind)
                } else if let fromID = ref.from {
                    displayName = Self.fallbackSymbolName(fromID)
                    displayKind = "function"
                    kindColor = SymbolGraphPalette.kindColor("function")
                } else {
                    displayName = "top-level"
                    displayKind = "top-level"
                    kindColor = SymbolGraphPalette.topLevelBadge
                }

                let fileColor = ref.file.isEmpty
                    ? SymbolGraphPalette.mutedText
                    : SymbolGraphPalette.fileTagColor(ref.file)
                let excerpt = sourceExcerpt(file: ref.file, line: ref.line, focusColumn: ref.column)
                let nodeIdx = nodes.count
                let node = SymbolGraphNode(
                    id: siteID,
                    name: displayName,
                    kind: displayKind,
                    filePath: ref.file,
                    fileTag: Self.fileTagWithLine(ref.file, line: ref.line),
                    fileColor: fileColor,
                    kindColor: kindColor,
                    role: .incoming,
                    frame: rect,
                    line: ref.line,
                    excerpt: excerpt,
                    badgeText: isTopLevel ? "top-level" : "ref"
                )
                nodes.append(node)
                posBySymbol[siteID] = CGPoint(x: rect.midX, y: rect.midY)
                bounds = bounds.union(rect)
                edges.append(Self.makeEdge(from: nodeIdx, to: 0, weight: 1, nodes: nodes))
            }
        }

        let paddedBounds = bounds.isNull ? .zero : bounds.insetBy(dx: -48, dy: -48)
        return SymbolNeighborhood(
            focusID: focusMeta.id,
            focusName: focusMeta.name,
            nodes: nodes,
            edges: edges,
            bounds: paddedBounds,
            posBySymbol: posBySymbol,
            totalReferenceCount: totalRefs
        )
    }

    private func rankReferenceSites(_ indices: [Int], allRefs: [AtlasReference], focusFile: String) -> [Int] {
        struct Candidate {
            let refIdx: Int
            let isImport: Bool
            let tier: Int
            let file: String
            let line: Int
            let column: Int
            let endColumn: Int
            var fileOccurrence: Int
        }

        var candidates: [Candidate] = indices.map { idx in
            let ref = allRefs[idx]
            let trimmed = rawTrimmedLine(file: ref.file, line: ref.line) ?? ""
            let isImport = ref.from == nil && (trimmed.hasPrefix("import ") || trimmed.hasPrefix("import{") || trimmed.hasPrefix("import*"))
            let tier: Int
            if ref.from != nil {
                tier = ref.file == focusFile ? 1 : 0
            } else {
                tier = isImport ? 3 : 2
            }
            return Candidate(
                refIdx: idx,
                isImport: isImport,
                tier: tier,
                file: ref.file,
                line: ref.line,
                column: ref.column,
                endColumn: ref.endColumn,
                fileOccurrence: 0
            )
        }

        // First sort within each file so the highest-signal site per file gets fileOccurrence = 0.
        candidates.sort { a, b in
            if a.file != b.file { return a.file < b.file }
            if a.isImport != b.isImport { return !a.isImport && b.isImport }
            if a.tier != b.tier { return a.tier < b.tier }
            if a.line != b.line { return a.line < b.line }
            if a.column != b.column { return a.column < b.column }
            if a.endColumn != b.endColumn { return a.endColumn < b.endColumn }
            return a.refIdx < b.refIdx
        }

        var nonImportCountByFile: [String: Int] = [:]
        var importCountByFile: [String: Int] = [:]
        for i in candidates.indices {
            let file = candidates[i].file
            if candidates[i].isImport {
                let occ = importCountByFile[file, default: 0]
                candidates[i].fileOccurrence = occ
                importCountByFile[file] = occ + 1
            } else {
                let occ = nonImportCountByFile[file, default: 0]
                candidates[i].fileOccurrence = occ
                nonImportCountByFile[file] = occ + 1
            }
        }

        // Rank: non-imports first, then diversify across files (occurrence 0, 1, ...), then tier and location.
        candidates.sort { a, b in
            if a.isImport != b.isImport { return !a.isImport && b.isImport }
            if a.fileOccurrence != b.fileOccurrence { return a.fileOccurrence < b.fileOccurrence }
            if a.tier != b.tier { return a.tier < b.tier }
            if a.file != b.file { return a.file < b.file }
            if a.line != b.line { return a.line < b.line }
            if a.column != b.column { return a.column < b.column }
            if a.endColumn != b.endColumn { return a.endColumn < b.endColumn }
            return a.refIdx < b.refIdx
        }

        return candidates.map(\.refIdx)
    }

    private func rawTrimmedLine(file: String, line: Int) -> String? {
        guard line >= 1, let lines = fileLines[file], line <= lines.count else { return nil }
        return lines[line - 1].trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private func sourceExcerpt(file: String, line: Int, focusColumn: Int?) -> String? {
        guard line >= 1, let lines = fileLines[file], line <= lines.count else { return nil }
        let raw = lines[line - 1]
        let trimmedLeading = raw.drop { $0 == " " || $0 == "\t" }
        let leadingUTF16 = raw.utf16.distance(from: raw.startIndex, to: trimmedLeading.startIndex)
        let trimmed = String(trimmedLeading).trimmingCharacters(in: .newlines)
        guard !trimmed.isEmpty else { return nil }

        let maxChars = 64
        guard trimmed.count > maxChars, let focusColumn else {
            return trimmed
        }
        let relUTF16 = max(0, focusColumn - leadingUTF16)
        guard relUTF16 > 44 else { return trimmed }

        let startUTF16 = max(0, relUTF16 - 16)
        let utf16 = trimmed.utf16
        let startIdx = utf16.index(utf16.startIndex, offsetBy: min(startUTF16, utf16.count))
        let alignedStart = startIdx.samePosition(in: trimmed) ?? trimmed.index(before: startIdx)
        return "…" + String(trimmed[alignedStart...])
    }

    private static func siteID(for refIndex: Int) -> String {
        "\(siteIDPrefix)\(refIndex)"
    }

    private static func fallbackSymbolName(_ id: String) -> String {
        if let hash = id.lastIndex(of: "#") {
            let afterHash = id[id.index(after: hash)...]
            if !afterHash.isEmpty { return String(afterHash) }
        }
        if let range = id.range(of: "::", options: .backwards) {
            let after = id[range.upperBound...]
            if !after.isEmpty { return String(after) }
        }
        return id.split(separator: ".").last.map(String.init) ?? id
    }

    private static func fileTagWithLine(_ path: String, line: Int?) -> String {
        let base = shortFileTag(path)
        guard let line, line >= 1, !path.isEmpty else { return base }
        return "\(base):\(line)"
    }

    private func callNeighborhood(for focusMeta: SymbolMeta) -> SymbolNeighborhood {
        let focusID = focusMeta.id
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
        let hasExcerpt = node.excerpt != nil
        let isRichCard = hasExcerpt || node.subtitle != nil
        let cardRect = rect.insetBy(dx: isFocus ? 2.5 : 1, dy: isFocus ? 2.5 : 1)
        let path = NSBezierPath(roundedRect: cardRect, xRadius: 9, yRadius: 9)

        if isFocus {
            // Outer warm-gold halo + tinted focus header band so the focus symbol anchors the neighborhood.
            let glowPath = NSBezierPath(roundedRect: rect.insetBy(dx: 1, dy: 1), xRadius: 10.5, yRadius: 10.5)
            SymbolGraphPalette.focusHighlight.withAlphaComponent(0.28).setStroke()
            glowPath.lineWidth = 3.2
            glowPath.stroke()

            SymbolGraphPalette.focusCardFill.setFill()
            path.fill()

            NSGraphicsContext.saveGraphicsState()
            path.addClip()
            SymbolGraphPalette.focusHighlight.withAlphaComponent(0.14).setFill()
            NSRect(x: cardRect.minX, y: cardRect.minY, width: cardRect.width, height: isRichCard ? 34 : 28).fill()
            NSGraphicsContext.restoreGraphicsState()

            SymbolGraphPalette.focusHighlight.setStroke()
            path.lineWidth = 2.2
            path.stroke()

            SymbolGraphPalette.focusHighlight.setFill()
            NSBezierPath(roundedRect: CGRect(x: 3.5, y: 8, width: 5.0, height: rect.height - 16), xRadius: 2.5, yRadius: 2.5).fill()
        } else {
            SymbolGraphPalette.cardFill.setFill()
            path.fill()
            SymbolGraphPalette.cardBorder.setStroke()
            path.lineWidth = 1.4
            path.stroke()

            node.kindColor.setFill()
            NSBezierPath(roundedRect: CGRect(x: 1.5, y: 8, width: 4.5, height: rect.height - 16), xRadius: 2, yRadius: 2).fill()
        }

        // Role badge on top-right
        let roleText: String
        let roleColor: NSColor
        if let customBadge = node.badgeText {
            roleText = customBadge
            if isFocus {
                roleColor = SymbolGraphPalette.focusHighlight
            } else if customBadge == "top-level" {
                roleColor = SymbolGraphPalette.topLevelBadge
            } else {
                roleColor = SymbolGraphPalette.incomingBadge
            }
        } else {
            switch node.role {
            case .focus:
                roleText = "focus"
                roleColor = SymbolGraphPalette.focusHighlight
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
        }

        let roleAttrs: [NSAttributedString.Key: Any] = [
            .font: NSFont.monospacedSystemFont(ofSize: 9.5, weight: isFocus ? .bold : .semibold),
            .foregroundColor: isFocus ? SymbolGraphPalette.focusBadgeText : roleColor,
        ]
        let displayRoleText = isFocus ? roleText.uppercased() : roleText
        let roleSize = (displayRoleText as NSString).size(withAttributes: roleAttrs)
        let roleW = roleSize.width + 10
        let roleRect = CGRect(x: rect.width - roleW - 10, y: 9, width: roleW, height: 16)
        (isFocus ? SymbolGraphPalette.focusHighlight : roleColor.withAlphaComponent(0.16)).setFill()
        NSBezierPath(roundedRect: roleRect, xRadius: 4, yRadius: 4).fill()
        (displayRoleText as NSString).draw(at: NSPoint(x: roleRect.minX + 5, y: roleRect.minY + 1.5), withAttributes: roleAttrs)

        var headerRightLimit = roleRect.minX - 6

        // Optional total-references summary pill (on focus node in reference mode)
        if let subtitle = node.subtitle, !subtitle.isEmpty {
            let subAttrs: [NSAttributedString.Key: Any] = [
                .font: NSFont.monospacedSystemFont(ofSize: 9.5, weight: .semibold),
                .foregroundColor: SymbolGraphPalette.focusHighlight,
            ]
            let subSize = (subtitle as NSString).size(withAttributes: subAttrs)
            let subW = subSize.width + 10
            let subRect = CGRect(x: headerRightLimit - subW, y: 9, width: subW, height: 16)
            SymbolGraphPalette.focusHighlight.withAlphaComponent(0.16).setFill()
            let subPath = NSBezierPath(roundedRect: subRect, xRadius: 4, yRadius: 4)
            subPath.fill()
            SymbolGraphPalette.focusHighlight.withAlphaComponent(0.45).setStroke()
            subPath.lineWidth = 0.9
            subPath.stroke()
            (subtitle as NSString).draw(at: NSPoint(x: subRect.minX + 5, y: subRect.minY + 1.5), withAttributes: subAttrs)
            headerRightLimit = subRect.minX - 6
        }

        // Symbol name
        let nameAttrs: [NSAttributedString.Key: Any] = [
            .font: NSFont.systemFont(ofSize: isFocus && isRichCard ? 14.0 : 13.0, weight: isFocus ? .bold : .semibold),
            .foregroundColor: SymbolGraphPalette.primaryText,
        ]
        (node.name as NSString).draw(
            with: CGRect(x: 15, y: 8.5, width: max(20, headerRightLimit - 18), height: 19),
            options: [.usesLineFragmentOrigin, .truncatesLastVisibleLine],
            attributes: nameAttrs
        )

        // Labeled file tag pill
        let tagY: CGFloat = isRichCard ? (isFocus ? 38 : 30) : 34
        let tagH: CGFloat = isRichCard ? 18 : 20
        let tagAttrs: [NSAttributedString.Key: Any] = [
            .font: NSFont.monospacedSystemFont(ofSize: isRichCard ? 10.0 : 10.5, weight: .medium),
            .foregroundColor: node.fileColor,
        ]
        let tagStr = node.fileTag as NSString
        let tagSize = tagStr.size(withAttributes: tagAttrs)
        let maxTagW = rect.width - 30
        let pillW = min(maxTagW, tagSize.width + 18)
        let pillRect = CGRect(x: 15, y: tagY, width: pillW, height: tagH)

        let pillPath = NSBezierPath(roundedRect: pillRect, xRadius: 5, yRadius: 5)
        node.fileColor.withAlphaComponent(0.15).setFill()
        pillPath.fill()
        node.fileColor.withAlphaComponent(0.45).setStroke()
        pillPath.lineWidth = 1
        pillPath.stroke()

        node.fileColor.setFill()
        NSBezierPath(ovalIn: CGRect(x: pillRect.minX + 6, y: pillRect.midY - 2.5, width: 5, height: 5)).fill()

        tagStr.draw(
            with: CGRect(x: pillRect.minX + 14, y: pillRect.minY + (isRichCard ? 2 : 3), width: pillRect.width - 18, height: 15),
            options: [.usesLineFragmentOrigin, .truncatesLastVisibleLine],
            attributes: tagAttrs
        )

        // Actual source excerpt well (declaration line on focus card, reference line on site cards)
        if let excerpt = node.excerpt, !excerpt.isEmpty {
            let wellY: CGFloat = isFocus ? 64 : 53
            let wellH: CGFloat = max(20, rect.height - wellY - 9)
            let wellRect = CGRect(x: 15, y: wellY, width: rect.width - 26, height: wellH)
            let wellPath = NSBezierPath(roundedRect: wellRect, xRadius: 5, yRadius: 5)
            SymbolGraphPalette.codeWellFill.setFill()
            wellPath.fill()
            (isFocus ? SymbolGraphPalette.focusHighlight.withAlphaComponent(0.32) : SymbolGraphPalette.codeWellBorder).setStroke()
            wellPath.lineWidth = 0.9
            wellPath.stroke()

            let excerptAttrs: [NSAttributedString.Key: Any] = [
                .font: NSFont.monospacedSystemFont(ofSize: 10.0, weight: .regular),
                .foregroundColor: SymbolGraphPalette.codeExcerptText,
            ]
            (excerpt as NSString).draw(
                with: CGRect(x: wellRect.minX + 7, y: wellRect.minY + max(2, (wellRect.height - 14) * 0.5), width: wellRect.width - 14, height: 15),
                options: [.usesLineFragmentOrigin, .truncatesLastVisibleLine],
                attributes: excerptAttrs
            )
        }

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
    static let focusCardFill = NSColor(srgbRed: 0.130, green: 0.145, blue: 0.185, alpha: 1.0)
    static let focusHighlight = NSColor(srgbRed: 0.99, green: 0.78, blue: 0.30, alpha: 1.0)
    static let focusBadgeText = NSColor(srgbRed: 0.08, green: 0.10, blue: 0.13, alpha: 1.0)
    static let cardBorder = NSColor(srgbRed: 0.19, green: 0.24, blue: 0.31, alpha: 1.0)
    static let primaryText = NSColor(srgbRed: 0.92, green: 0.95, blue: 0.98, alpha: 1.0)
    static let mutedText = NSColor(srgbRed: 0.53, green: 0.58, blue: 0.66, alpha: 1.0)
    static let incomingBadge = NSColor(srgbRed: 0.42, green: 0.78, blue: 0.98, alpha: 1.0)
    static let outgoingBadge = NSColor(srgbRed: 0.48, green: 0.84, blue: 0.58, alpha: 1.0)
    static let mutualBadge = NSColor(srgbRed: 0.96, green: 0.72, blue: 0.42, alpha: 1.0)
    static let topLevelBadge = NSColor(srgbRed: 0.76, green: 0.62, blue: 0.98, alpha: 1.0)
    static let codeWellFill = NSColor(srgbRed: 0.055, green: 0.072, blue: 0.100, alpha: 1.0)
    static let codeWellBorder = NSColor(srgbRed: 0.16, green: 0.21, blue: 0.28, alpha: 1.0)
    static let codeExcerptText = NSColor(srgbRed: 0.80, green: 0.86, blue: 0.94, alpha: 1.0)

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
