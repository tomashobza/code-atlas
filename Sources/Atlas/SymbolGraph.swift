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

struct AtlasSourceBlock: Equatable {
    let file: String
    let firstLine: Int
    let lines: [String]
    let highlightLine: Int
    /// Further uses of the focused symbol inside the same block.
    var extraHighlightLines: [Int] = []
    /// Diff mode: '+' / '-' / ' ' as ASCII for each line of the block, empty otherwise.
    var diffMarks: [UInt8] = []

    var lastLine: Int {
        firstLine + max(0, lines.count - 1)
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
    var sourceBlock: AtlasSourceBlock? = nil

    /// Whether the block is a context window of a longer one, and how many lines the window hides.
    enum Fold: Equatable {
        case none
        case collapsed(hidden: Int)
        case expanded
    }
    var fold: Fold = .none
    var foldLabel: String? {
        switch fold {
        case .none: return nil
        case .collapsed(let hidden): return "▸ +\(hidden) lines"
        case .expanded: return "▾ collapse"
        }
    }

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
        subtitle: String? = nil,
        sourceBlock: AtlasSourceBlock? = nil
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
        self.sourceBlock = sourceBlock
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
    // note: blocks are shown whole; this only bounds geometry for a use inside a multi-thousand-line scope
    static let maxFocusBlockLines = 400
    static let maxReferenceBlockLines = 400
    private static let unscopedContextLines = 16
    static let collapsedFocusLines = 18
    static let collapsedSiteLines = 11

    /// A context window around the highlighted line unless the block is expanded or already short.
    private static func folded(
        _ block: AtlasSourceBlock?, maxLines: Int, expanded: Bool
    ) -> (AtlasSourceBlock?, SymbolGraphNode.Fold) {
        guard let block, block.lines.count > maxLines + 3 else { return (block, .none) }
        if expanded { return (block, .expanded) }
        let range = boundedRangeAround(
            target: block.highlightLine, within: block.firstLine...block.lastLine, maxLines: maxLines)
        let slice = Array(block.lines[(range.lowerBound - block.firstLine)...(range.upperBound - block.firstLine)])
        var window = AtlasSourceBlock(
            file: block.file, firstLine: range.lowerBound, lines: slice, highlightLine: block.highlightLine)
        window.extraHighlightLines = block.extraHighlightLines.filter { range.contains($0) }
        return (window, .collapsed(hidden: block.lines.count - slice.count))
    }
    private static let topLevelContextRadius = 2
    private static let maxBlockScanLines = 120
    private static let siteIDPrefix = "ref-site:"

    private struct SymbolMeta {
        let id: String
        let name: String
        let kind: String
        let filePath: String
        let startLine: Int?
        let endLine: Int?
        let declarationLine: Int?
    }

    private struct CallPair: Hashable {
        let from: String
        let to: String
    }

    private enum ColumnSide {
        case left
        case right
    }

    private let symbols: [String: SymbolMeta]
    private let fileLines: [String: [String]]
    private let fileMarks: [String: [UInt8]]
    private let fileSymbols: [String: [AtlasSymbol]]
    private let incoming: [String: [String: Int]]
    private let outgoing: [String: [String: Int]]
    private let callLineByPair: [CallPair: (file: String, line: Int)]
    private let refs: [AtlasReference]?
    private let refIndicesByTarget: [String: [Int]]

    init(index: AtlasIndex) {
        var metaByID: [String: SymbolMeta] = [:]
        metaByID.reserveCapacity(index.files.reduce(0) { $0 + $1.symbols.count })
        var linesByFile: [String: [String]] = [:]
        linesByFile.reserveCapacity(index.files.count)
        var symbolsByFile: [String: [AtlasSymbol]] = [:]
        symbolsByFile.reserveCapacity(index.files.count)

        for file in index.files {
            linesByFile[file.path] = file.lines
            symbolsByFile[file.path] = file.symbols
            for sym in file.symbols where metaByID[sym.id] == nil {
                metaByID[sym.id] = SymbolMeta(
                    id: sym.id,
                    name: sym.name,
                    kind: sym.kind,
                    filePath: file.path,
                    startLine: sym.startLine,
                    endLine: sym.endLine,
                    declarationLine: sym.nameLine ?? sym.startLine
                )
            }
        }

        var inMap: [String: [String: Int]] = [:]
        var outMap: [String: [String: Int]] = [:]
        var firstCallLine: [CallPair: (file: String, line: Int)] = [:]

        for call in index.calls {
            if metaByID[call.from] == nil {
                metaByID[call.from] = SymbolMeta(
                    id: call.from,
                    name: Self.fallbackSymbolName(call.from),
                    kind: "function",
                    filePath: call.file,
                    startLine: nil,
                    endLine: nil,
                    declarationLine: nil
                )
            }
            if metaByID[call.to] == nil {
                metaByID[call.to] = SymbolMeta(
                    id: call.to,
                    name: Self.fallbackSymbolName(call.to),
                    kind: "function",
                    filePath: "",
                    startLine: nil,
                    endLine: nil,
                    declarationLine: nil
                )
            }
            guard call.from != call.to else { continue }
            outMap[call.from, default: [:]][call.to, default: 0] += 1
            inMap[call.to, default: [:]][call.from, default: 0] += 1
            let pair = CallPair(from: call.from, to: call.to)
            if firstCallLine[pair] == nil {
                firstCallLine[pair] = (file: call.file, line: call.line)
            }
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
                        startLine: nil,
                        endLine: nil,
                        declarationLine: nil
                    )
                }
                groupedRefs[ref.to, default: []].append(idx)
            }
        }

        self.symbols = metaByID
        self.fileLines = linesByFile
        var marks: [String: [UInt8]] = [:]
        for file in index.files {
            if let diff = file.diff { marks[file.path] = Array(diff.utf8) }
            if let real = file.realLines { RealLines.byFile[file.path] = real }
        }
        self.fileMarks = marks
        self.fileSymbols = symbolsByFile
        self.incoming = inMap
        self.outgoing = outMap
        self.callLineByPair = firstCallLine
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

    func neighborhood(for focusID: String, expanded: Set<String> = []) -> SymbolNeighborhood? {
        guard let focusMeta = symbols[focusID] else { return nil }
        if refs != nil {
            return referenceNeighborhood(for: focusMeta, expanded: expanded)
        }
        return callNeighborhood(for: focusMeta)
    }

    static let reviewMapID = "atlas:review-map"
    private static let reviewMapBlockLines = 12

    /// The whole change as one graph: a block per review step, arrows from a block to the blocks that call it.
    func reviewMap(steps: [AtlasReviewStep], current: Int?, visited: Set<String>) -> SymbolNeighborhood? {
        guard !steps.isEmpty else { return nil }
        let blocks: [AtlasSourceBlock?] = steps.map { step in
            guard let src = fileLines[step.file] else { return nil }
            let marks = fileMarks[step.file] ?? []
            let end = min(step.endLine, src.count)
            // open on the first changed line of the step, with a couple of lines of lead-in
            var first = step.startLine
            for n in step.startLine...max(step.startLine, end) where marks.indices.contains(n - 1) {
                if marks[n - 1] == 43 || marks[n - 1] == 45 {
                    first = n
                    break
                }
            }
            let from = end - step.startLine < Self.reviewMapBlockLines ? step.startLine : max(step.startLine, first - 2)
            return withDiffMarks(Self.makeSourceBlock(
                file: step.file, fileSrc: src, startLine: from,
                endLine: min(end, from + Self.reviewMapBlockLines - 1), highlightLine: first))
        }
        let layout = ReviewMapLayout.layout(steps.enumerated().map { i, step in
            ReviewMapLayout.Input(
                id: step.id, file: step.file, calls: step.calls ?? [],
                size: Self.nodeSize(for: blocks[i], isFocus: false))
        })
        var nodes: [SymbolGraphNode] = []
        var posBySymbol: [String: CGPoint] = [:]
        var indexOf: [String: Int] = [:]
        for (i, step) in steps.enumerated() {
            let seen = visited.contains(step.id) ? "  ·  seen" : ""
            let tag = "\(i + 1)  ·  \(step.title)  +\(step.added) −\(step.removed)\(seen)"
            nodes.append(SymbolGraphNode(
                id: step.id, name: step.title, kind: "function", filePath: step.file,
                fileTag: Self.fileTagWithLine(step.file, line: step.startLine),
                fileColor: SymbolGraphPalette.fileTagColor(step.file),
                kindColor: SymbolGraphPalette.kindColor("function"),
                role: i == current ? .focus : .incoming, frame: layout.frames[i], line: step.startLine,
                badgeText: tag, subtitle: tag, sourceBlock: blocks[i]))
            posBySymbol[step.id] = CGPoint(x: layout.frames[i].midX, y: layout.frames[i].midY)
            if indexOf[step.id] == nil { indexOf[step.id] = i }
        }
        var edges: [SymbolGraphEdge] = []
        for (i, step) in steps.enumerated() {
            for id in step.calls ?? [] {
                // note: only forward edges are drawn; a cycle's back edge would run right to left across the map
                guard let callee = indexOf[id], callee < i else { continue }
                edges.append(Self.makeEdge(from: callee, to: i, weight: 1, nodes: nodes))
            }
        }
        return SymbolNeighborhood(
            focusID: Self.reviewMapID, focusName: "Review map", nodes: nodes, edges: edges,
            bounds: layout.bounds.insetBy(dx: -64, dy: -64), posBySymbol: posBySymbol)
    }

    static let collapsedFlowLines = 14

    private struct FlowHop: Decodable {
        let file: String
        let worker: String
        let name: String
        let via: String
        let start: Int
        let end: Int
        let line: Int
    }

    func flow(mode: String, expanded: Set<String> = []) -> SymbolNeighborhood? {
        guard let path = ProcessInfo.processInfo.environment["ATLAS_FLOW"], !path.isEmpty,
              let data = try? Data(contentsOf: URL(fileURLWithPath: path)),
              let hops = try? JSONDecoder().decode([FlowHop].self, from: data),
              !hops.isEmpty else {
            return nil
        }

        var blocks: [AtlasSourceBlock?] = []
        blocks.reserveCapacity(hops.count)
        var folds: [SymbolGraphNode.Fold] = []
        folds.reserveCapacity(hops.count)

        for (i, hop) in hops.enumerated() {
            guard !hop.file.isEmpty,
                  let src = fileLines[hop.file],
                  !src.isEmpty,
                  hop.start >= 1,
                  hop.end >= hop.start,
                  hop.end <= src.count,
                  hop.line >= hop.start,
                  hop.line <= hop.end else {
                return nil
            }
            let span = Self.boundedRangeAround(
                target: hop.line, within: hop.start...hop.end, maxLines: Self.maxReferenceBlockLines)
            guard let full = Self.makeSourceBlock(
                file: hop.file, fileSrc: src, startLine: span.lowerBound,
                endLine: span.upperBound, highlightLine: hop.line) else {
                return nil
            }
            let (foldedBlock, fold) = Self.folded(
                full, maxLines: Self.collapsedFlowLines, expanded: expanded.contains("flow:\(i)"))
            blocks.append(withDiffMarks(foldedBlock))
            folds.append(fold)
        }

        var sizes = blocks.map { Self.nodeSize(for: $0, isFocus: false) }
        if mode == "lanes" {
            // note: aligned right edges keep outgoing RPCs clear of wider siblings above them.
            for column in Dictionary(grouping: hops.indices, by: { hops[$0].worker }).values {
                let width = column.map { sizes[$0].width }.max() ?? 0
                for i in column { sizes[i].width = width }
            }
        }
        let frames = FlowLayout.frames(sizes, groups: hops.map(\.worker), mode: mode)
        guard frames.count == hops.count else { return nil }

        var nodes: [SymbolGraphNode] = []
        nodes.reserveCapacity(hops.count)
        var posBySymbol: [String: CGPoint] = [:]
        var bounds = CGRect.null

        for (i, hop) in hops.enumerated() {
            let id = "flow:\(i)"
            let frame = frames[i]
            let subtitle = [hop.worker, hop.name].filter { !$0.isEmpty }.joined(separator: " · ")
            var node = SymbolGraphNode(
                id: id,
                name: hop.name,
                kind: hop.worker,
                filePath: hop.file,
                fileTag: Self.fileTagWithLine(hop.file, line: hop.line),
                fileColor: SymbolGraphPalette.fileTagColor(hop.file),
                kindColor: SymbolGraphPalette.fileTagColor(hop.worker),
                role: .incoming,
                frame: frame,
                line: hop.line,
                excerpt: sourceExcerpt(file: hop.file, line: hop.line, focusColumn: nil),
                badgeText: hop.via.isEmpty ? nil : hop.via,
                subtitle: subtitle.isEmpty ? nil : subtitle,
                sourceBlock: blocks[i]
            )
            node.fold = folds[i]
            nodes.append(node)
            posBySymbol[id] = CGPoint(x: frame.midX, y: frame.midY)
            bounds = bounds.union(frame)
        }

        var edges: [SymbolGraphEdge] = []
        if nodes.count > 1 {
            edges.reserveCapacity(nodes.count - 1)
            for i in 0..<(nodes.count - 1) {
                edges.append(Self.makeEdge(from: i, to: i + 1, weight: 1, nodes: nodes))
            }
        }

        let paddedBounds = bounds.isNull ? .zero : bounds.insetBy(dx: -64, dy: -64)
        return SymbolNeighborhood(
            focusID: "atlas:flow:\(mode)",
            focusName: "Flow (\(mode))",
            nodes: nodes,
            edges: edges,
            bounds: paddedBounds,
            posBySymbol: posBySymbol
        )
    }

    private func withDiffMarks(_ block: AtlasSourceBlock?) -> AtlasSourceBlock? {
        guard var block, let marks = fileMarks[block.file] else { return block }
        let lo = block.firstLine - 1
        guard lo >= 0, lo + block.lines.count <= marks.count else { return block }
        block.diffMarks = Array(marks[lo..<(lo + block.lines.count)])
        return block
    }

    private func referenceNeighborhood(for focusMeta: SymbolMeta, expanded: Set<String>) -> SymbolNeighborhood {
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
        // Uses inside one function share its block: show the block once and highlight every use in it.
        var shownIndices: [Int] = []
        var shownBlocks: [AtlasSourceBlock?] = []
        var blockSlot: [String: Int] = [:]
        var coveredRefs = 0
        for refIdx in rankedIndices.prefix(400) {
            let ref = allRefs[refIdx]
            let block = referenceSourceBlock(file: ref.file, line: ref.line, enclosingSymbolID: ref.from)
            if let block {
                let key = "\(block.file):\(block.firstLine):\(block.lines.count)"
                if let slot = blockSlot[key] {
                    if ref.line != shownBlocks[slot]?.highlightLine,
                        shownBlocks[slot]?.extraHighlightLines.contains(ref.line) == false
                    {
                        shownBlocks[slot]?.extraHighlightLines.append(ref.line)
                    }
                    coveredRefs += 1
                    continue
                }
                guard shownIndices.count < Self.maxReferenceSites else { continue }
                blockSlot[key] = shownIndices.count
            } else if shownIndices.count >= Self.maxReferenceSites {
                continue
            }
            shownIndices.append(refIdx)
            shownBlocks.append(block)
            coveredRefs += 1
        }

        let colGap: CGFloat = 180
        let subColGap: CGFloat = 48
        let rowGap: CGFloat = 28

        var nodes: [SymbolGraphNode] = []
        nodes.reserveCapacity(1 + shownIndices.count)
        var posBySymbol: [String: CGPoint] = [:]
        var bounds = CGRect.null

        let focusFileColor = focusMeta.filePath.isEmpty
            ? SymbolGraphPalette.mutedText
            : SymbolGraphPalette.fileTagColor(focusMeta.filePath)
        let focusFileTag = Self.fileTagWithLine(focusMeta.filePath, line: focusMeta.declarationLine)
        let focusExcerpt = focusMeta.declarationLine.flatMap { sourceExcerpt(file: focusMeta.filePath, line: $0, focusColumn: nil) }
        let (foldedFocus, focusFold) = Self.folded(
            declarationSourceBlock(for: focusMeta, maxLines: Self.maxFocusBlockLines),
            maxLines: Self.collapsedFocusLines, expanded: expanded.contains(focusMeta.id))
        var siteFolds: [SymbolGraphNode.Fold] = []
        for i in shownBlocks.indices {
            let (block, fold) = Self.folded(
                shownBlocks[i], maxLines: Self.collapsedSiteLines,
                expanded: expanded.contains(Self.siteID(for: shownIndices[i])))
            shownBlocks[i] = block
            siteFolds.append(fold)
        }
        let focusBlock = withDiffMarks(foldedFocus)
        shownBlocks = shownBlocks.map(withDiffMarks)
        let focusSize = Self.nodeSize(for: focusBlock, isFocus: true)
        let totalLabel: String
        if totalRefs > coveredRefs {
            totalLabel = "\(coveredRefs) of \(totalRefs) refs"
        } else {
            totalLabel = totalRefs == 1 ? "1 ref" : "\(totalRefs) refs"
        }

        let focusFrame = CGRect(
            x: -focusSize.width * 0.5,
            y: -focusSize.height * 0.5,
            width: focusSize.width,
            height: focusSize.height
        )
        var focusNode = SymbolGraphNode(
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
            subtitle: totalLabel,
            sourceBlock: focusBlock
        )
        focusNode.fold = focusFold
        nodes.append(focusNode)
        posBySymbol[focusNode.id] = CGPoint(x: focusFrame.midX, y: focusFrame.midY)
        bounds = bounds.union(focusFrame)

        var edges: [SymbolGraphEdge] = []
        edges.reserveCapacity(shownIndices.count)

        if !shownIndices.isEmpty {
            let siteBlocks = shownBlocks
            let siteSizes = siteBlocks.map { Self.nodeSize(for: $0, isFocus: false) }
            let siteFrames = Self.layoutSideColumns(
                sizes: siteSizes,
                side: .left,
                focusFrame: focusFrame,
                colGap: colGap,
                subColGap: subColGap,
                rowGap: rowGap
            )

            for (row, refIdx) in shownIndices.enumerated() {
                let ref = allRefs[refIdx]
                let siteID = Self.siteID(for: refIdx)
                let rect = siteFrames[row]
                let block = siteBlocks[row]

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
                var node = SymbolGraphNode(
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
                    badgeText: ref.inferred == true ? "name match" : (isTopLevel ? "top-level" : "ref"),
                    sourceBlock: block
                )
                node.fold = siteFolds[row]
                nodes.append(node)
                posBySymbol[siteID] = CGPoint(x: rect.midX, y: rect.midY)
                bounds = bounds.union(rect)
                edges.append(Self.makeEdge(from: nodeIdx, to: 0, weight: 1, nodes: nodes))
            }
        }

        let paddedBounds = bounds.isNull ? .zero : bounds.insetBy(dx: -64, dy: -64)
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
            if ref.inferred == true {
                tier = 4
            } else if ref.from != nil {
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
        return "\(base):\(RealLines.of(path, line))"
    }

    private func callNeighborhood(for focusMeta: SymbolMeta) -> SymbolNeighborhood {
        let focusID = focusMeta.id
        let inWeights = incoming[focusID] ?? [:]
        let outWeights = outgoing[focusID] ?? [:]

        let inIDs = inWeights.keys.sorted { sortMeta($0, $1) }
        let inSet = Set(inIDs)
        let outOnlyIDs = outWeights.keys.filter { !inSet.contains($0) }.sorted { sortMeta($0, $1) }

        let colGap: CGFloat = 180
        let subColGap: CGFloat = 48
        let rowGap: CGFloat = 28

        var nodes: [SymbolGraphNode] = []
        nodes.reserveCapacity(1 + inIDs.count + outOnlyIDs.count)
        var indexByID: [String: Int] = [:]
        var posBySymbol: [String: CGPoint] = [:]
        var bounds = CGRect.null

        func appendNode(
            _ meta: SymbolMeta,
            role: SymbolGraphNode.Role,
            frame: CGRect,
            block: AtlasSourceBlock?
        ) {
            let idx = nodes.count
            let highlightLine = block?.highlightLine ?? meta.declarationLine
            let fileTag = Self.fileTagWithLine(meta.filePath, line: highlightLine)
            let fileColor = meta.filePath.isEmpty
                ? SymbolGraphPalette.mutedText
                : SymbolGraphPalette.fileTagColor(meta.filePath)
            let excerpt = highlightLine.flatMap { sourceExcerpt(file: meta.filePath, line: $0, focusColumn: nil) }
            let node = SymbolGraphNode(
                id: meta.id,
                name: meta.name,
                kind: meta.kind,
                filePath: meta.filePath,
                fileTag: fileTag,
                fileColor: fileColor,
                kindColor: SymbolGraphPalette.kindColor(meta.kind),
                role: role,
                frame: frame,
                line: highlightLine,
                excerpt: excerpt,
                sourceBlock: block
            )
            nodes.append(node)
            indexByID[meta.id] = idx
            posBySymbol[meta.id] = CGPoint(x: frame.midX, y: frame.midY)
            bounds = bounds.union(frame)
        }

        // Center: focused symbol
        let focusBlock = declarationSourceBlock(for: focusMeta, maxLines: Self.maxFocusBlockLines)
        let focusSize = Self.nodeSize(for: focusBlock, isFocus: true)
        let focusFrame = CGRect(
            x: -focusSize.width * 0.5,
            y: -focusSize.height * 0.5,
            width: focusSize.width,
            height: focusSize.height
        )
        appendNode(focusMeta, role: .focus, frame: focusFrame, block: focusBlock)

        // Left: incoming callers (and bidirectional neighbors)
        let inMetas = inIDs.compactMap { symbols[$0] }
        if !inMetas.isEmpty {
            let inBlocks: [AtlasSourceBlock?] = inMetas.map { meta in
                if let callLoc = callLineByPair[CallPair(from: meta.id, to: focusID)],
                   let block = referenceSourceBlock(file: callLoc.file, line: callLoc.line, enclosingSymbolID: meta.id) {
                    return block
                }
                return declarationSourceBlock(for: meta, maxLines: Self.maxReferenceBlockLines)
            }
            let inSizes = inBlocks.map { Self.nodeSize(for: $0, isFocus: false) }
            let inFrames = Self.layoutSideColumns(
                sizes: inSizes,
                side: .left,
                focusFrame: focusFrame,
                colGap: colGap,
                subColGap: subColGap,
                rowGap: rowGap
            )
            for (i, meta) in inMetas.enumerated() {
                let role: SymbolGraphNode.Role = outWeights[meta.id] != nil ? .bidirectional : .incoming
                appendNode(meta, role: role, frame: inFrames[i], block: inBlocks[i])
            }
        }

        // Right: outgoing callees
        let outMetas = outOnlyIDs.compactMap { symbols[$0] }
        if !outMetas.isEmpty {
            let outBlocks: [AtlasSourceBlock?] = outMetas.map {
                declarationSourceBlock(for: $0, maxLines: Self.maxReferenceBlockLines)
            }
            let outSizes = outBlocks.map { Self.nodeSize(for: $0, isFocus: false) }
            let outFrames = Self.layoutSideColumns(
                sizes: outSizes,
                side: .right,
                focusFrame: focusFrame,
                colGap: colGap,
                subColGap: subColGap,
                rowGap: rowGap
            )
            for (i, meta) in outMetas.enumerated() {
                appendNode(meta, role: .outgoing, frame: outFrames[i], block: outBlocks[i])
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

        let paddedBounds = bounds.isNull ? .zero : bounds.insetBy(dx: -64, dy: -64)
        return SymbolNeighborhood(
            focusID: focusID,
            focusName: focusMeta.name,
            nodes: nodes,
            edges: edges,
            bounds: paddedBounds,
            posBySymbol: posBySymbol
        )
    }

    // MARK: - Source Block Extraction & Variable Layout

    private func declarationSourceBlock(for meta: SymbolMeta, maxLines: Int) -> AtlasSourceBlock? {
        guard !meta.filePath.isEmpty, let fileSrc = fileLines[meta.filePath], !fileSrc.isEmpty else {
            return nil
        }

        if let start = meta.startLine, let end = meta.endLine {
            let clampedStart = max(1, min(start, fileSrc.count))
            let clampedEnd = max(clampedStart, min(end, fileSrc.count))
            let highlight = max(clampedStart, min(meta.declarationLine ?? clampedStart, clampedEnd))
            let range = Self.boundedDeclarationRange(
                start: clampedStart,
                end: clampedEnd,
                highlight: highlight,
                maxLines: maxLines
            )
            return Self.makeSourceBlock(
                file: meta.filePath,
                fileSrc: fileSrc,
                startLine: range.lowerBound,
                endLine: range.upperBound,
                highlightLine: highlight
            )
        }

        if let declLine = meta.declarationLine, declLine >= 1, declLine <= fileSrc.count {
            return topLevelSourceBlock(file: meta.filePath, line: declLine, maxLines: maxLines)
        }

        return nil
    }

    private func referenceSourceBlock(file: String, line: Int, enclosingSymbolID: String?) -> AtlasSourceBlock? {
        guard !file.isEmpty, let fileSrc = fileLines[file], line >= 1, line <= fileSrc.count else {
            return nil
        }

        if let ownerID = enclosingSymbolID,
           let owner = symbols[ownerID],
           owner.filePath == file,
           let start = owner.startLine,
           let end = owner.endLine {
            let clampedStart = max(1, min(start, fileSrc.count))
            let clampedEnd = max(clampedStart, min(end, fileSrc.count))
            if line >= clampedStart && line <= clampedEnd {
                let range = Self.boundedRangeAround(
                    target: line,
                    within: clampedStart...clampedEnd,
                    maxLines: Self.maxReferenceBlockLines
                )
                return Self.makeSourceBlock(
                    file: file,
                    fileSrc: fileSrc,
                    startLine: range.lowerBound,
                    endLine: range.upperBound,
                    highlightLine: line
                )
            }
        }

        return topLevelSourceBlock(file: file, line: line, maxLines: Self.maxReferenceBlockLines)
    }

    private func topLevelSourceBlock(file: String, line: Int, maxLines: Int) -> AtlasSourceBlock? {
        guard let fileSrc = fileLines[file], line >= 1, line <= fileSrc.count else {
            return nil
        }

        // 1. Prefer nearest enclosing brace block (e.g. test(...) { ... } or multi-line object/import)
        if let braceRange = Self.enclosingBraceRange(in: fileSrc, around: line) {
            let range = Self.boundedRangeAround(target: line, within: braceRange, maxLines: maxLines)
            return Self.makeSourceBlock(
                file: file,
                fileSrc: fileSrc,
                startLine: range.lowerBound,
                endLine: range.upperBound,
                highlightLine: line
            )
        }

        // 2. Fallback to innermost enclosing symbol in the file if one contains this line
        if let enclosingSym = innermostSymbol(in: file, containing: line) {
            let clampedStart = max(1, min(enclosingSym.startLine, fileSrc.count))
            let clampedEnd = max(clampedStart, min(enclosingSym.endLine, fileSrc.count))
            let range = Self.boundedRangeAround(target: line, within: clampedStart...clampedEnd, maxLines: maxLines)
            return Self.makeSourceBlock(
                file: file,
                fileSrc: fileSrc,
                startLine: range.lowerBound,
                endLine: range.upperBound,
                highlightLine: line
            )
        }

        // 3. Top-level non-block statement: gather a few contiguous contextual lines without crossing
        // blank lines, other symbols, or unrelated block boundaries (e.g. adjacent tests).
        let targetIsImport = Self.isImportLine(fileSrc[line - 1])
        let symbolsInFile = fileSymbols[file] ?? []

        func isBlockedContextLine(_ candidateLine: Int) -> Bool {
            let raw = fileSrc[candidateLine - 1]
            if raw.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                return true
            }
            if targetIsImport {
                return !Self.isImportLine(raw)
            }
            if Self.isImportLine(raw) {
                return true
            }
            if symbolsInFile.contains(where: { candidateLine >= $0.startLine && candidateLine <= $0.endLine }) {
                return true
            }
            let stats = Self.lineBraceStats(raw)
            // Stop before lines that open or close another brace block (e.g. `test("...", () => {` or `});`).
            if stats.net != 0 || stats.minDepth < 0 {
                return true
            }
            return false
        }

        var startLine = line
        let minStart = max(1, line - Self.topLevelContextRadius)
        while startLine > minStart {
            let prev = startLine - 1
            if isBlockedContextLine(prev) { break }
            startLine = prev
        }

        var endLine = line
        let maxEnd = min(fileSrc.count, line + Self.topLevelContextRadius)
        while endLine < maxEnd {
            let next = endLine + 1
            if isBlockedContextLine(next) { break }
            endLine = next
        }

        return Self.makeSourceBlock(
            file: file,
            fileSrc: fileSrc,
            startLine: startLine,
            endLine: endLine,
            highlightLine: line
        )
    }

    private func innermostSymbol(in file: String, containing line: Int) -> AtlasSymbol? {
        guard let syms = fileSymbols[file] else { return nil }
        var best: AtlasSymbol?
        var bestSpan = Int.max
        for sym in syms where line >= sym.startLine && line <= sym.endLine {
            let span = sym.endLine - sym.startLine
            if span < bestSpan {
                bestSpan = span
                best = sym
            }
        }
        return best
    }

    private static func makeSourceBlock(
        file: String,
        fileSrc: [String],
        startLine: Int,
        endLine: Int,
        highlightLine: Int
    ) -> AtlasSourceBlock? {
        guard !file.isEmpty, !fileSrc.isEmpty else { return nil }
        let s = max(1, min(startLine, fileSrc.count))
        let e = max(s, min(endLine, fileSrc.count))
        let h = max(s, min(highlightLine, e))
        let slice = Array(fileSrc[(s - 1)...(e - 1)])
        guard !slice.isEmpty else { return nil }
        return AtlasSourceBlock(file: file, firstLine: s, lines: slice, highlightLine: h)
    }

    private static func boundedDeclarationRange(
        start: Int,
        end: Int,
        highlight: Int,
        maxLines: Int
    ) -> ClosedRange<Int> {
        guard end - start + 1 > maxLines else { return start...end }
        if highlight <= start + maxLines - 1 {
            return start...(start + maxLines - 1)
        }
        return boundedRangeAround(target: highlight, within: start...end, maxLines: maxLines)
    }

    private static func boundedRangeAround(
        target: Int,
        within bounds: ClosedRange<Int>,
        maxLines: Int
    ) -> ClosedRange<Int> {
        let total = bounds.upperBound - bounds.lowerBound + 1
        guard total > maxLines else { return bounds }
        let before = (maxLines - 1) / 2
        var winStart = max(bounds.lowerBound, target - before)
        let winEnd = min(bounds.upperBound, winStart + maxLines - 1)
        winStart = max(bounds.lowerBound, winEnd - maxLines + 1)
        return winStart...winEnd
    }

    private struct BraceStats {
        let net: Int
        let minDepth: Int
        var trailingOpens: Int { net - minDepth }
    }

    private static func lineBraceStats(_ line: String) -> BraceStats {
        let bytes = Array(line.utf8)
        let count = bytes.count
        var i = 0
        var depth = 0
        var minDepth = 0

        while i < count {
            let b = bytes[i]
            // Line comment //
            if b == 47 && i + 1 < count && bytes[i + 1] == 47 {
                break
            }
            // Inline block comment /* ... */
            if b == 47 && i + 1 < count && bytes[i + 1] == 42 {
                i += 2
                while i + 1 < count && !(bytes[i] == 42 && bytes[i + 1] == 47) {
                    i += 1
                }
                i = min(count, i + 2)
                continue
            }
            // Quoted string literal
            if b == 34 || b == 39 || b == 96 {
                let quote = b
                i += 1
                while i < count {
                    if bytes[i] == 92 { // backslash escape
                        i += 2
                        continue
                    }
                    if bytes[i] == quote {
                        i += 1
                        break
                    }
                    i += 1
                }
                continue
            }
            if b == 123 { // '{'
                depth += 1
            } else if b == 125 { // '}'
                depth -= 1
                if depth < minDepth { minDepth = depth }
            }
            i += 1
        }
        return BraceStats(net: depth, minDepth: minDepth)
    }

    private static func enclosingBraceRange(in lines: [String], around targetLine: Int) -> ClosedRange<Int>? {
        let targetStats = lineBraceStats(lines[targetLine - 1])
        var scopeStart: Int?
        var initialDepth = 0

        if targetStats.trailingOpens > 0 {
            scopeStart = targetLine
            initialDepth = targetStats.trailingOpens
        } else {
            var balance = 0
            let minLine = max(1, targetLine - maxBlockScanLines)
            var i = targetLine - 1
            while i >= minLine {
                let s = lineBraceStats(lines[i - 1])
                if s.trailingOpens > balance {
                    scopeStart = i
                    initialDepth = s.trailingOpens
                    break
                }
                balance -= s.net
                i -= 1
            }
        }

        guard let start = scopeStart else { return nil }

        var depth = initialDepth
        let maxLine = min(lines.count, start + maxBlockScanLines)
        var scopeEnd: Int?
        if start < maxLine {
            for j in (start + 1)...maxLine {
                let s = lineBraceStats(lines[j - 1])
                if depth + s.minDepth <= 0 {
                    scopeEnd = j
                    break
                }
                depth += s.net
            }
        }

        let end = scopeEnd ?? min(lines.count, max(targetLine, start + unscopedContextLines - 1))
        guard start <= targetLine && targetLine <= end else { return nil }
        return start...end
    }

    private static func isImportLine(_ line: String) -> Bool {
        let trimmed = line.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.hasPrefix("import ") || trimmed.hasPrefix("import{") || trimmed.hasPrefix("import*")
    }

    private static func nodeSize(for block: AtlasSourceBlock?, isFocus: Bool) -> CGSize {
        guard let block, !block.lines.isEmpty else {
            return isFocus ? CGSize(width: 320, height: 84) : CGSize(width: 240, height: 64)
        }

        let minWidth: CGFloat = isFocus ? 360 : 320
        let maxWidth: CGFloat = 1240
        let headerHeight = CodeLayoutMetrics.fileHeaderHeight
        let codeVerticalPadding: CGFloat = CodeLayoutMetrics.filePadding * 2 + 4

        let maxLineCols = block.lines.reduce(0) { longest, line in
            max(longest, CodeLayoutMetrics.visualLength(of: line, cap: CodeLayoutMetrics.maxSheetCols))
        }
        let lineNumDigits = max(2, String(block.lastLine).count)
        let gutterWidth = CGFloat(lineNumDigits + 1) * CodeLayoutMetrics.charWidth + 12
        let contentWidth = CodeLayoutMetrics.codeLeftInset
            + gutterWidth
            + CGFloat(maxLineCols) * CodeLayoutMetrics.charWidth
            + CodeLayoutMetrics.filePadding * 2

        let width = min(maxWidth, max(minWidth, contentWidth.rounded(.up)))
        let codeHeight = CGFloat(block.lines.count) * CodeLayoutMetrics.lineHeight
        let height = (headerHeight + codeHeight + codeVerticalPadding).rounded(.up)
        return CGSize(width: width, height: height)
    }

    private static func layoutSideColumns(
        sizes: [CGSize],
        side: ColumnSide,
        focusFrame: CGRect,
        colGap: CGFloat,
        subColGap: CGFloat,
        rowGap: CGFloat,
        maxSingleColCount: Int = 12,
        // note: one column this tall still fits a laptop window at a scale where glyphs are readable
        maxSingleColHeight: CGFloat = 1300,
        maxPerColumn: Int = 12
    ) -> [CGRect] {
        guard !sizes.isEmpty else { return [] }

        func stackHeight(_ range: Range<Int>) -> CGFloat {
            guard !range.isEmpty else { return 0 }
            var total: CGFloat = 0
            for i in range { total += sizes[i].height }
            total += CGFloat(range.count - 1) * rowGap
            return total
        }

        let totalH = stackHeight(0..<sizes.count)
        let colCount: Int
        if sizes.count <= 1 || (sizes.count <= maxSingleColCount && totalH <= maxSingleColHeight) {
            colCount = 1
        } else if sizes.count <= maxPerColumn {
            colCount = 2
        } else {
            colCount = max(2, (sizes.count + maxPerColumn - 1) / maxPerColumn)
        }

        var slices: [Range<Int>] = []
        slices.reserveCapacity(colCount)
        if colCount == 1 {
            slices.append(0..<sizes.count)
        } else if colCount == 2 {
            // Balance the two columns by height while preserving top-to-bottom rank order.
            var bestSplit = (sizes.count + 1) / 2
            var bestMaxH = CGFloat.greatestFiniteMagnitude
            for split in 1..<sizes.count {
                let h = max(stackHeight(0..<split), stackHeight(split..<sizes.count))
                if h < bestMaxH - 0.5 {
                    bestMaxH = h
                    bestSplit = split
                }
            }
            slices.append(0..<bestSplit)
            slices.append(bestSplit..<sizes.count)
        } else {
            let rowsPerCol = (sizes.count + colCount - 1) / colCount
            var start = 0
            while start < sizes.count {
                let end = min(sizes.count, start + rowsPerCol)
                slices.append(start..<end)
                start = end
            }
        }

        var frames = [CGRect](repeating: .zero, count: sizes.count)
        var cursorX: CGFloat = (side == .left)
            ? (focusFrame.minX - colGap)
            : (focusFrame.maxX + colGap)

        for slice in slices {
            let colMaxW = sizes[slice].map(\.width).max() ?? 0
            let colH = stackHeight(slice)
            var topY = colH * 0.5
            for i in slice {
                let sz = sizes[i]
                let x = (side == .left) ? (cursorX - sz.width) : cursorX
                frames[i] = CGRect(x: x, y: topY - sz.height, width: sz.width, height: sz.height)
                topY -= sz.height + rowGap
            }
            cursorX = (side == .left)
                ? (cursorX - colMaxW - subColGap)
                : (cursorX + colMaxW + subColGap)
        }

        return frames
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
            let fromNode = nodes[edge.fromIndex]
            let toNode = nodes[edge.toIndex]
            let a = fromNode.frame
            let b = toNode.frame
            let isFlow = fromNode.id.hasPrefix("flow:") && toNode.id.hasPrefix("flow:")

            let halfW = width * (edge.weight > 1 ? 0.75 : 0.5)
            let c0: SIMD4<Float>
            let c1: SIMD4<Float>
            var pts: [CGPoint] = []

            if isFlow {
                (c0, c1) = flowEdgeColors(via: toNode.badgeText)
                let yA = flowHighlightY(for: fromNode)
                // note: a call leaves the caller's call-site line and enters the callee at its header
                let yB = flowHeaderY(for: toNode)

                if b.minX > a.maxX + 4 {
                    let p0 = CGPoint(x: a.maxX, y: yA)
                    let p3 = CGPoint(x: b.minX, y: yB)
                    let dx = max(48, (p3.x - p0.x) * 0.45)
                    let p1 = CGPoint(x: p0.x + dx, y: p0.y)
                    let p2 = CGPoint(x: p3.x - dx, y: p3.y)
                    pts.reserveCapacity(segments + 1)
                    for s in 0...segments {
                        pts.append(cubicBezier(p0, p1, p2, p3, CGFloat(s) / CGFloat(segments)))
                    }
                } else if b.maxX < a.minX - 4 {
                    let p0 = CGPoint(x: a.minX, y: yA)
                    let p3 = CGPoint(x: b.maxX, y: yB)
                    let dx = max(48, (p0.x - p3.x) * 0.45)
                    let p1 = CGPoint(x: p0.x - dx, y: p0.y)
                    let p2 = CGPoint(x: p3.x + dx, y: p3.y)
                    pts.reserveCapacity(segments + 1)
                    for s in 0...segments {
                        pts.append(cubicBezier(p0, p1, p2, p3, CGFloat(s) / CGFloat(segments)))
                    }
                } else {
                    pts = flowSameColumnElbow(from: a, yA: yA, to: b, yB: yB)
                }
            } else {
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

                c0 = isBackward ? backStartColor : startColor
                c1 = isBackward ? backEndColor : endColor

                pts.reserveCapacity(segments + 1)
                for s in 0...segments {
                    pts.append(cubicBezier(p0, p1, p2, p3, CGFloat(s) / CGFloat(segments)))
                }
            }

            guard pts.count >= 2 else { continue }
            let lastIdx = pts.count - 1
            let arrowLen = max(7.0, width * 3.4)
            let arrowHalfW = max(3.6, width * 1.7)

            let tip = pts[lastIdx]
            let prev = pts[lastIdx - 1]
            let dirX = tip.x - prev.x
            let dirY = tip.y - prev.y
            let dirLen = max(1e-4, hypot(dirX, dirY))
            let ux = dirX / dirLen
            let uy = dirY / dirLen
            let arrowBase = CGPoint(x: tip.x - ux * arrowLen, y: tip.y - uy * arrowLen)
            pts[lastIdx] = arrowBase

            var cumLen: [CGFloat] = [0]
            cumLen.reserveCapacity(pts.count)
            for s in 1..<pts.count {
                cumLen.append(cumLen[s - 1] + hypot(pts[s].x - pts[s - 1].x, pts[s].y - pts[s - 1].y))
            }
            let totalLen = max(1e-4, cumLen[lastIdx])

            let baseVert = UInt32(vertices.count)
            for s in 0...lastIdx {
                let t = Float(cumLen[s] / totalLen)
                let col = c0 * (1 - t) + c1 * t

                let pt = pts[s]
                let prevPt = pts[max(0, s - 1)]
                let nextPt = pts[min(lastIdx, s + 1)]
                let tx = nextPt.x - prevPt.x
                let ty = nextPt.y - prevPt.y
                let tLen = max(1e-4, hypot(tx, ty))
                let nx = -ty / tLen * halfW
                let ny = tx / tLen * halfW

                vertices.append(SCNVector3(Double(pt.x + nx), Double(pt.y + ny), 0))
                vertices.append(SCNVector3(Double(pt.x - nx), Double(pt.y - ny), 0))
                colors.append(col)
                colors.append(col)

                if s < lastIdx {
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

    private static func flowHighlightY(for node: SymbolGraphNode) -> CGFloat {
        if let block = node.sourceBlock {
            let layout = ContextualSourceSheetLayout(
                frameSize: node.frame.size,
                firstLine: block.firstLine,
                lineCount: block.lines.count,
                highlightLine: block.highlightLine
            )
            if let rect = layout.highlightRect {
                return node.frame.minY + rect.midY
            }
        }
        return node.frame.midY
    }

    private static func flowHeaderY(for node: SymbolGraphNode) -> CGFloat {
        let hdrH = min(CodeLayoutMetrics.fileHeaderHeight, node.frame.height)
        return node.frame.maxY - hdrH * 0.5
    }

    private static func flowEdgeColors(via: String?) -> (SIMD4<Float>, SIMD4<Float>) {
        switch via?.lowercased() {
        case "rpc":
            return (SIMD4<Float>(0.10, 0.78, 0.98, 0.62), SIMD4<Float>(0.30, 0.96, 1.00, 0.98))
        case "scheduled":
            return (SIMD4<Float>(0.58, 0.36, 0.96, 0.62), SIMD4<Float>(0.78, 0.58, 1.00, 0.98))
        default:
            return (SIMD4<Float>(0.48, 0.62, 0.78, 0.50), SIMD4<Float>(0.68, 0.82, 0.94, 0.90))
        }
    }

    private static func flowSameColumnElbow(from a: CGRect, yA: CGFloat, to b: CGRect, yB: CGFloat) -> [CGPoint] {
        // note: gutter clears both cards' right edges and stays well inside FlowLayout.xGap (140)
        let gutter: CGFloat = 32
        let gutterX = max(a.maxX, b.maxX) + gutter
        let start = CGPoint(x: a.maxX, y: yA)
        let end = CGPoint(x: b.maxX, y: yB)
        let dy = yB - yA
        let r = min(12, abs(dy) * 0.4)

        guard r > 0.5 else {
            return [start, CGPoint(x: gutterX, y: yA), end]
        }

        let sgn: CGFloat = dy >= 0 ? 1 : -1
        let cornerSteps = 4
        var pts: [CGPoint] = [start, CGPoint(x: gutterX - r, y: yA)]
        pts.reserveCapacity(cornerSteps * 2 + 4)

        let c1Start = CGPoint(x: gutterX - r, y: yA)
        let c1Ctrl = CGPoint(x: gutterX, y: yA)
        let c1End = CGPoint(x: gutterX, y: yA + sgn * r)
        for k in 1...cornerSteps {
            pts.append(quadBezier(c1Start, c1Ctrl, c1End, CGFloat(k) / CGFloat(cornerSteps)))
        }

        let c2Start = CGPoint(x: gutterX, y: yB - sgn * r)
        if abs(c2Start.y - c1End.y) > 0.5 {
            pts.append(c2Start)
        }

        let c2Ctrl = CGPoint(x: gutterX, y: yB)
        let c2End = CGPoint(x: gutterX - r, y: yB)
        for k in 1...cornerSteps {
            pts.append(quadBezier(c2Start, c2Ctrl, c2End, CGFloat(k) / CGFloat(cornerSteps)))
        }

        pts.append(end)
        return pts
    }

    private static func quadBezier(_ p0: CGPoint, _ p1: CGPoint, _ p2: CGPoint, _ t: CGFloat) -> CGPoint {
        let u = 1 - t
        let x = u * u * p0.x + 2 * u * t * p1.x + t * t * p2.x
        let y = u * u * p0.y + 2 * u * t * p1.y + t * t * p2.y
        return CGPoint(x: x, y: y)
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
