import AppKit
import CoreGraphics
import Foundation
import SceneKit

struct ContextualSourceSheetLayout: Equatable {
    let frameSize: CGSize
    let headerHeight: CGFloat
    let headerRect: CGRect
    let codeOriginX: CGFloat
    let topOfCodeY: CGFloat
    let maxDrawCols: Int
    let visibleLineCount: Int
    let highlightLineIndex: Int?
    let highlightRect: CGRect?
    let highlightPipRect: CGRect?

    init(frameSize: CGSize, firstLine: Int, lineCount: Int, highlightLine: Int) {
        let w = max(1, frameSize.width)
        let h = max(1, frameSize.height)
        self.frameSize = CGSize(width: w, height: h)

        let hdrH = min(CodeLayoutMetrics.fileHeaderHeight, h)
        self.headerHeight = hdrH
        self.headerRect = CGRect(x: 0, y: h - hdrH, width: w, height: hdrH)

        let bodyH = max(0, h - hdrH)
        let lineH = CodeLayoutMetrics.lineHeight
        let linesH = CGFloat(max(0, lineCount)) * lineH
        let topPad: CGFloat
        if bodyH >= linesH + CodeLayoutMetrics.filePadding * 2 {
            topPad = CodeLayoutMetrics.filePadding
        } else {
            topPad = max(2, min(CodeLayoutMetrics.filePadding, (bodyH - linesH) * 0.5))
        }

        self.codeOriginX = CodeLayoutMetrics.codeLeftInset
        self.topOfCodeY = h - hdrH - topPad

        let usableW = max(CodeLayoutMetrics.charWidth, w - CodeLayoutMetrics.codeLeftInset - CodeLayoutMetrics.filePadding)
        self.maxDrawCols = min(
            CodeLayoutMetrics.maxSheetCols,
            max(1, Int(floor(usableW / CodeLayoutMetrics.charWidth)))
        )

        let maxFitting = max(0, Int(floor((self.topOfCodeY - 1.0) / lineH)))
        let visibleCount = min(max(0, lineCount), maxFitting)
        self.visibleLineCount = visibleCount

        let relIdx = highlightLine - firstLine
        if relIdx >= 0 && relIdx < visibleCount {
            let yTop = self.topOfCodeY - CGFloat(relIdx) * lineH
            let yBot = yTop - lineH
            self.highlightLineIndex = relIdx
            self.highlightRect = CGRect(x: 1.0, y: yBot, width: max(0, w - 2.0), height: lineH)
            self.highlightPipRect = CGRect(x: 0.0, y: yBot, width: 4.5, height: lineH)
        } else {
            self.highlightLineIndex = nil
            self.highlightRect = nil
            self.highlightPipRect = nil
        }
    }
}

enum ContextualSourceSheetRenderer {
    // note: sheets must draw above every atlas layer and map label while both are on screen mid-transition
    private static let sheetOrderBase = 40
    static let backdropNodeName = "sheetBackdrop"
    static let stripsNodeName = "sheetStrips"
    static let glyphsNodeName = "sheetGlyphs"
    static let headerNodeName = "sheetHeader"

    private static let maxQuadsPerBatch = 16_000

    private struct PackedPos3 {
        var x: Float
        var y: Float
        var z: Float
    }

    private struct PackedColor4 {
        var r: Float
        var g: Float
        var b: Float
        var a: Float
    }

    private struct ColorVertex {
        var pos: PackedPos3
        var color: PackedColor4
    }

    static func lodAlphas(for scale: CGFloat) -> (stripAlpha: CGFloat, glyphAlpha: CGFloat) {
        let fadeStart = CodeLayoutMetrics.glyphFadeStart
        let fadeEnd = CodeLayoutMetrics.glyphFadeEnd
        let rawT = max(0, min(1, (scale - fadeStart) / (fadeEnd - fadeStart)))
        let smoothT = rawT * rawT * (3 - 2 * rawT)
        return (stripAlpha: 1.0 - smoothT, glyphAlpha: smoothT)
    }

    static func headerLabel(file: String, highlightLine: Int) -> String {
        let short = shortFileTag(file)
        if highlightLine >= 1 && !file.isEmpty {
            return "\(short):\(RealLines.of(file, highlightLine))"
        }
        return short
    }

    static func shortFileTag(_ path: String) -> String {
        guard !path.isEmpty else { return "external" }
        let parts = path.split(separator: "/")
        if parts.count >= 2 {
            return "\(parts[parts.count - 2])/\(parts[parts.count - 1])"
        }
        return path
    }

    static func makeSheetNode(
        frame: CGRect,
        role: SymbolGraphNode.Role,
        source: AtlasSourceBlock,
        badgeText: String?,
        subtitle: String?,
        flowTitle: String? = nil,
        stripMaterial: SCNMaterial,
        glyphMaterial: SCNMaterial
    ) -> (node: SCNNode, bufferBytes: Int) {
        let layout = ContextualSourceSheetLayout(
            frameSize: frame.size,
            firstLine: source.firstLine,
            lineCount: source.lines.count,
            highlightLine: source.highlightLine
        )
        let root = SCNNode()
        var totalBytes = 0

        // 1. Sheet backdrop, exact highlight line wash + gutter pip, role accent bar, and crisp borders
        let extraOffsets = source.extraHighlightLines.map { $0 - source.highlightLine }
        if let backdrop = buildBackdropNode(
            layout: layout, role: role, extraLineOffsets: extraOffsets, diffMarks: source.diffMarks)
        {
            backdrop.node.name = backdropNodeName
            backdrop.node.renderingOrder += sheetOrderBase
            root.addChildNode(backdrop.node)
            totalBytes += backdrop.bytes
        }

        // 2. Persistent syntax-colored code strips for far zoom (crossfades with glyphs)
        if let strips = buildStripNode(layout: layout, lines: source.lines, material: stripMaterial) {
            strips.node.name = stripsNodeName
            strips.node.renderingOrder += sheetOrderBase
            root.addChildNode(strips.node)
            totalBytes += strips.bytes
        }

        // 3. Batched GPU glyph meshes using the exact same GlyphAtlas & CodeTokenizer as normal atlas
        if layout.visibleLineCount > 0 {
            let chunkSize = CodeLayoutMetrics.sheetChunkLines
            var startLine = 1
            while startLine <= layout.visibleLineCount {
                let endLine = min(layout.visibleLineCount, startLine + chunkSize - 1)
                if let built = CodeAtlasGeometry.buildGlyphChunkNode(
                    lines: source.lines,
                    startLine: startLine,
                    endLine: endLine,
                    codeOriginX: layout.codeOriginX,
                    topOfCodeY: layout.topOfCodeY,
                    maxDrawCols: layout.maxDrawCols,
                    material: glyphMaterial
                ) {
                    built.node.name = glyphsNodeName
                    built.node.renderingOrder += sheetOrderBase
                    root.addChildNode(built.node)
                    totalBytes += built.bufferBytes
                }
                startLine = endLine + 1
            }
        }

        // 4. Understated file:line header aligned with code glyphs
        let rightTag = (role == .focus) ? (subtitle ?? badgeText) : badgeText
        if let header = buildHeaderNode(
            layout: layout,
            role: role,
            label: (flowTitle.map { $0 + "  ·  " } ?? "") + headerLabel(file: source.file, highlightLine: source.highlightLine),
            rightTag: rightTag
        ) {
            header.node.name = headerNodeName
            header.node.renderingOrder += sheetOrderBase
            root.addChildNode(header.node)
            totalBytes += header.bytes
        }

        return (root, totalBytes)
    }

    static func makeSolidMaterial() -> SCNMaterial {
        let mat = SCNMaterial()
        mat.lightingModel = .constant
        mat.isDoubleSided = false
        mat.writesToDepthBuffer = false
        mat.blendMode = .alpha
        return mat
    }

    // MARK: - Backdrop & Highlight Layer

    private static func buildBackdropNode(
        layout: ContextualSourceSheetLayout,
        role: SymbolGraphNode.Role,
        extraLineOffsets: [Int] = [],
        diffMarks: [UInt8] = []
    ) -> (node: SCNNode, bytes: Int)? {
        let w = layout.frameSize.width
        let h = layout.frameSize.height
        let fullRect = CGRect(x: 0, y: 0, width: w, height: h)
        let isFocus = role == .focus
        let roleAccent = roleAccentRGBA(role)

        let fill = isFocus
            ? SIMD4<Float>(0.115, 0.135, 0.178, 1.0)
            : SIMD4<Float>(0.092, 0.118, 0.160, 1.0)
        let headerFill = isFocus
            ? SIMD4<Float>(0.155, 0.172, 0.215, 1.0)
            : SIMD4<Float>(0.128, 0.165, 0.224, 1.0)
        let border = isFocus
            ? SIMD4<Float>(roleAccent.x, roleAccent.y, roleAccent.z, 0.80)
            : SIMD4<Float>(0.22, 0.28, 0.37, 1.0)
        let divider = isFocus
            ? SIMD4<Float>(roleAccent.x, roleAccent.y, roleAccent.z, 0.35)
            : SIMD4<Float>(0.22, 0.28, 0.37, 0.90)

        var verts: [ColorVertex] = []
        var indices: [UInt16] = []
        verts.reserveCapacity(14 * 4)
        indices.reserveCapacity(14 * 6)

        func emit(_ rect: CGRect, _ srgb: SIMD4<Float>) {
            guard rect.width > 0, rect.height > 0 else { return }
            appendColorQuad(rect: rect, linearColor: srgbToLinear(srgb), verts: &verts, indices: &indices)
        }

        // Card fill
        emit(fullRect, fill)

        // Inline diff backgrounds, under the reference highlight
        for (i, mark) in diffMarks.enumerated() where i < layout.visibleLineCount {
            let y = layout.topOfCodeY - CGFloat(i + 1) * CodeLayoutMetrics.lineHeight
            let band = CGRect(x: 1, y: y, width: max(0, w - 2), height: CodeLayoutMetrics.lineHeight)
            if mark == 43 || mark == 45 {
                let color = mark == 43 ? AtlasScene.diffAdded : AtlasScene.diffRemoved
                emit(band, SIMD4<Float>(color.x, color.y, color.z, AtlasScene.diffBandAlpha))
                emit(CGRect(x: w - 4, y: y, width: 3, height: CodeLayoutMetrics.lineHeight), color)
            } else if mark == 126 {
                emit(band, AtlasScene.diffFold)
            } else if mark == 99 {
                let color = AtlasScene.diffContext
                emit(band, SIMD4<Float>(color.x, color.y, color.z, AtlasScene.diffContextAlpha))
                emit(CGRect(x: w - 4, y: y, width: 3, height: CodeLayoutMetrics.lineHeight), color)
            }
        }

        // Exact highlighted line band + crisp left gutter pip
        if let hlRect = layout.highlightRect {
            let washAlpha: Float = isFocus ? 0.19 : 0.16
            emit(hlRect, SIMD4<Float>(roleAccent.x, roleAccent.y, roleAccent.z, washAlpha))
        }
        if let pipRect = layout.highlightPipRect {
            emit(pipRect, SIMD4<Float>(roleAccent.x, roleAccent.y, roleAccent.z, 0.96))
        }
        if let first = layout.highlightRect {
            for offset in extraLineOffsets {
                let dy = CGFloat(offset) * CodeLayoutMetrics.lineHeight
                let band = first.offsetBy(dx: 0, dy: -dy)
                guard band.minY >= 0, band.maxY <= layout.headerRect.minY else { continue }
                emit(band, SIMD4<Float>(roleAccent.x, roleAccent.y, roleAccent.z, Float(0.16)))
                emit(
                    CGRect(x: 0, y: band.minY, width: 4.5, height: band.height),
                    SIMD4<Float>(roleAccent.x, roleAccent.y, roleAccent.z, Float(0.96)))
            }
        }

        // Header band
        emit(layout.headerRect, headerFill)

        // Left role accent bar: full-strength on header, subtler along body
        let headerAccentW: CGFloat = 4.0
        emit(
            CGRect(x: 0, y: layout.headerRect.minY, width: headerAccentW, height: layout.headerRect.height),
            SIMD4<Float>(roleAccent.x, roleAccent.y, roleAccent.z, 0.95)
        )
        let bodyAccentW: CGFloat = isFocus ? 3.0 : 2.0
        let bodyAccentAlpha: Float = isFocus ? 0.72 : 0.42
        emit(
            CGRect(x: 0, y: 0, width: bodyAccentW, height: max(0, layout.headerRect.minY)),
            SIMD4<Float>(roleAccent.x, roleAccent.y, roleAccent.z, bodyAccentAlpha)
        )

        // Perimeter border + header divider
        let borderT: CGFloat = isFocus ? 1.5 : 1.0
        emit(CGRect(x: 0, y: h - borderT, width: w, height: borderT), border)
        emit(CGRect(x: 0, y: 0, width: w, height: borderT), border)
        emit(CGRect(x: 0, y: borderT, width: borderT, height: max(0, h - borderT * 2)), border)
        emit(CGRect(x: w - borderT, y: borderT, width: borderT, height: max(0, h - borderT * 2)), border)
        emit(CGRect(x: borderT, y: layout.headerRect.minY, width: max(0, w - borderT * 2), height: 1.0), divider)

        guard !indices.isEmpty else { return nil }
        let mat = makeSolidMaterial()
        let (geom, bytes) = makeColorGeometry(vertices: verts, indices: indices, material: mat)
        let node = SCNNode(geometry: geom)
        node.position = SCNVector3(0, 0, 0.0)
        node.renderingOrder = 1
        return (node, bytes)
    }

    // MARK: - Persistent Syntax-Colored Code Strips

    private static func buildStripNode(
        layout: ContextualSourceSheetLayout,
        lines: [String],
        material: SCNMaterial
    ) -> (node: SCNNode, bytes: Int)? {
        guard layout.visibleLineCount > 0 else { return nil }

        let charW = Float(CodeLayoutMetrics.charWidth)
        let lineH = Float(CodeLayoutMetrics.lineHeight)
        let stripH = lineH * 0.48
        let stripInsetY = (lineH - stripH) * 0.5
        let codeX = Float(layout.codeOriginX)
        let topY = Float(layout.topOfCodeY)

        var verts: [ColorVertex] = []
        var indices: [UInt16] = []
        verts.reserveCapacity(min(maxQuadsPerBatch, layout.visibleLineCount * 6) * 4)
        indices.reserveCapacity(min(maxQuadsPerBatch, layout.visibleLineCount * 6) * 6)

        var spans: [CodeStripSpan] = []
        spans.reserveCapacity(16)

        for lineIdx in 0..<layout.visibleLineCount {
            let line = lines[lineIdx]
            guard !line.isEmpty else { continue }
            CodeTokenizer.tokenizeStrips(line: line, maxCols: layout.maxDrawCols, into: &spans)
            guard !spans.isEmpty else { continue }

            let yTop = topY - Float(lineIdx) * lineH - stripInsetY
            let yBot = yTop - stripH

            for span in spans {
                guard verts.count / 4 < maxQuadsPerBatch else { break }
                let x0 = codeX + Float(span.startCol) * charW
                let x1 = codeX + Float(span.endCol) * charW
                let c = span.kind.rgba
                let base = UInt16(verts.count)
                let pc = PackedColor4(r: c.x, g: c.y, b: c.z, a: c.w)
                verts.append(ColorVertex(pos: PackedPos3(x: x0, y: yBot, z: 0), color: pc))
                verts.append(ColorVertex(pos: PackedPos3(x: x1, y: yBot, z: 0), color: pc))
                verts.append(ColorVertex(pos: PackedPos3(x: x1, y: yTop, z: 0), color: pc))
                verts.append(ColorVertex(pos: PackedPos3(x: x0, y: yTop, z: 0), color: pc))
                indices.append(base)
                indices.append(base &+ 1)
                indices.append(base &+ 2)
                indices.append(base)
                indices.append(base &+ 2)
                indices.append(base &+ 3)
            }
        }

        guard !indices.isEmpty else { return nil }
        let (geom, bytes) = makeColorGeometry(vertices: verts, indices: indices, material: material)
        let node = SCNNode(geometry: geom)
        node.position = SCNVector3(0, 0, 0.01)
        node.renderingOrder = 2
        return (node, bytes)
    }

    // MARK: - Understated Header Plane

    private static func buildHeaderNode(
        layout: ContextualSourceSheetLayout,
        role: SymbolGraphNode.Role,
        label: String,
        rightTag: String?
    ) -> (node: SCNNode, bytes: Int)? {
        let headerRect = layout.headerRect
        guard headerRect.width >= 16, headerRect.height >= 12 else { return nil }

        let pixelScale = min(2.0, 1600.0 / max(1.0, headerRect.width))
        let pixW = max(2, Int((headerRect.width * pixelScale).rounded()))
        let pixH = max(2, Int((headerRect.height * pixelScale).rounded()))
        let colorSpace = CGColorSpace(name: CGColorSpace.sRGB) ?? CGColorSpaceCreateDeviceRGB()
        guard let ctx = CGContext(
            data: nil,
            width: pixW,
            height: pixH,
            bitsPerComponent: 8,
            bytesPerRow: 0,
            space: colorSpace,
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ) else {
            return nil
        }

        ctx.setAllowsAntialiasing(true)
        ctx.setShouldAntialias(true)
        ctx.setAllowsFontSmoothing(false)
        ctx.setShouldSmoothFonts(false)
        ctx.scaleBy(x: CGFloat(pixW) / headerRect.width, y: CGFloat(pixH) / headerRect.height)
        ctx.translateBy(x: 0, y: headerRect.height)
        ctx.scaleBy(x: 1, y: -1)

        let nsCtx = NSGraphicsContext(cgContext: ctx, flipped: true)
        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = nsCtx

        let leftX = layout.codeOriginX
        let rightInset = CodeLayoutMetrics.filePadding
        let fontSize = min(11.0, max(8.5, headerRect.height * 0.40))
        let labelFont = NSFont.monospacedSystemFont(ofSize: fontSize, weight: role == .focus ? .semibold : .medium)
        let labelColor = role == .focus
            ? NSColor(srgbRed: 0.90, green: 0.93, blue: 0.98, alpha: 0.95)
            : NSColor(srgbRed: 0.68, green: 0.74, blue: 0.83, alpha: 0.92)

        var reservedRight: CGFloat = 0
        if let rightTag, !rightTag.isEmpty {
            let tagFont = NSFont.systemFont(ofSize: min(9.5, max(8.0, fontSize - 1.5)), weight: .medium)
            let tagColor = role == .focus
                ? roleAccentNSColor(role).withAlphaComponent(0.90)
                : NSColor(srgbRed: 0.54, green: 0.60, blue: 0.70, alpha: 0.85)
            let tagAttrs: [NSAttributedString.Key: Any] = [
                .font: tagFont,
                .foregroundColor: tagColor,
            ]
            let tagSize = (rightTag as NSString).size(withAttributes: tagAttrs)
            let remaining = headerRect.width - leftX - rightInset - tagSize.width - 10
            if remaining >= 96 {
                let tagY = floor((headerRect.height - tagSize.height) * 0.5)
                let tagX = headerRect.width - rightInset - tagSize.width
                (rightTag as NSString).draw(at: NSPoint(x: tagX, y: tagY), withAttributes: tagAttrs)
                reservedRight = tagSize.width + 10
            }
        }

        let para = NSMutableParagraphStyle()
        para.lineBreakMode = .byTruncatingMiddle
        let labelAttrs: [NSAttributedString.Key: Any] = [
            .font: labelFont,
            .foregroundColor: labelColor,
            .paragraphStyle: para,
        ]
        let labelSize = (label as NSString).size(withAttributes: labelAttrs)
        let labelY = floor((headerRect.height - labelSize.height) * 0.5)
        let labelW = max(1, headerRect.width - leftX - rightInset - reservedRight)
        (label as NSString).draw(
            with: CGRect(x: leftX, y: labelY, width: labelW, height: ceil(labelSize.height) + 1),
            options: [.usesLineFragmentOrigin, .truncatesLastVisibleLine],
            attributes: labelAttrs
        )

        NSGraphicsContext.restoreGraphicsState()
        guard let image = ctx.makeImage() else { return nil }

        let plane = SCNPlane(width: headerRect.width, height: headerRect.height)
        let mat = SCNMaterial()
        mat.lightingModel = .constant
        mat.diffuse.contents = image
        mat.diffuse.magnificationFilter = .linear
        mat.diffuse.minificationFilter = .linear
        mat.diffuse.mipFilter = .linear
        mat.isDoubleSided = false
        mat.writesToDepthBuffer = false
        mat.blendMode = .alpha
        plane.firstMaterial = mat

        let node = SCNNode(geometry: plane)
        node.position = SCNVector3(Double(headerRect.midX), Double(headerRect.midY), 0.025)
        node.renderingOrder = 4
        return (node, image.bytesPerRow * image.height)
    }

    // MARK: - Role Accents & Geometry Helpers

    static func roleAccentRGBA(_ role: SymbolGraphNode.Role) -> SIMD4<Float> {
        switch role {
        case .focus:
            return SIMD4<Float>(0.99, 0.78, 0.30, 1.0)
        case .incoming:
            return SIMD4<Float>(0.42, 0.78, 0.98, 1.0)
        case .outgoing:
            return SIMD4<Float>(0.48, 0.84, 0.58, 1.0)
        case .bidirectional:
            return SIMD4<Float>(0.96, 0.72, 0.42, 1.0)
        }
    }

    private static func roleAccentNSColor(_ role: SymbolGraphNode.Role) -> NSColor {
        let c = roleAccentRGBA(role)
        return NSColor(srgbRed: CGFloat(c.x), green: CGFloat(c.y), blue: CGFloat(c.z), alpha: CGFloat(c.w))
    }

    private static func appendColorQuad(
        rect: CGRect,
        linearColor: SIMD4<Float>,
        verts: inout [ColorVertex],
        indices: inout [UInt16]
    ) {
        let x0 = Float(rect.minX), x1 = Float(rect.maxX)
        let y0 = Float(rect.minY), y1 = Float(rect.maxY)
        let pc = PackedColor4(r: linearColor.x, g: linearColor.y, b: linearColor.z, a: linearColor.w)
        let base = UInt16(verts.count)
        verts.append(ColorVertex(pos: PackedPos3(x: x0, y: y0, z: 0), color: pc))
        verts.append(ColorVertex(pos: PackedPos3(x: x1, y: y0, z: 0), color: pc))
        verts.append(ColorVertex(pos: PackedPos3(x: x1, y: y1, z: 0), color: pc))
        verts.append(ColorVertex(pos: PackedPos3(x: x0, y: y1, z: 0), color: pc))
        indices.append(base)
        indices.append(base &+ 1)
        indices.append(base &+ 2)
        indices.append(base)
        indices.append(base &+ 2)
        indices.append(base &+ 3)
    }

    private static func makeColorGeometry(
        vertices: [ColorVertex],
        indices: [UInt16],
        material: SCNMaterial
    ) -> (geometry: SCNGeometry, bytes: Int) {
        let stride = MemoryLayout<ColorVertex>.stride
        let vData = vertices.withUnsafeBufferPointer { Data(buffer: $0) }
        let iData = indices.withUnsafeBufferPointer { Data(buffer: $0) }

        let vSource = SCNGeometrySource(
            data: vData,
            semantic: .vertex,
            vectorCount: vertices.count,
            usesFloatComponents: true,
            componentsPerVector: 3,
            bytesPerComponent: MemoryLayout<Float>.size,
            dataOffset: MemoryLayout<ColorVertex>.offset(of: \.pos)!,
            dataStride: stride
        )
        let cSource = SCNGeometrySource(
            data: vData,
            semantic: .color,
            vectorCount: vertices.count,
            usesFloatComponents: true,
            componentsPerVector: 4,
            bytesPerComponent: MemoryLayout<Float>.size,
            dataOffset: MemoryLayout<ColorVertex>.offset(of: \.color)!,
            dataStride: stride
        )
        let element = SCNGeometryElement(
            data: iData,
            primitiveType: .triangles,
            primitiveCount: indices.count / 3,
            bytesPerIndex: MemoryLayout<UInt16>.size
        )

        let geom = SCNGeometry(sources: [vSource, cSource], elements: [element])
        geom.firstMaterial = material
        return (geom, vData.count + iData.count)
    }
}
