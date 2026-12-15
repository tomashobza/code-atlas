import AppKit
import CoreGraphics
import Foundation
import SceneKit

// MARK: - Code Layout Metrics

enum CodeLayoutMetrics {
    static let codeFont = NSFont.monospacedSystemFont(ofSize: 12, weight: .regular)
    static let charWidth: CGFloat = {
        let size = ("M" as NSString).size(withAttributes: [.font: codeFont])
        return max(size.width, 7.0)
    }()

    static let lineHeight: CGFloat = 15.5
    static let fileHeaderHeight: CGFloat = 28.0
    static let filePadding: CGFloat = 10.0
    static let codeLeftInset: CGFloat = 14.0
    static let tabWidth: Int = 2
    static let maxVisualCols: Int = 96
    static let maxSheetCols: Int = 160
    static let sheetChunkLines: Int = 96
    static let glyphChunkLines: Int = 128

    // note: text stays as glyphs down to ~4pt on screen; below that the strips read better and cost less.
    static let glyphFadeStart: CGFloat = 0.20
    static let glyphFadeEnd: CGFloat = 0.36

    // Maps a 0-based UTF-16 column offset to a visual column with tab expansion.
    static func visualColumn(forUtf16Column targetCol: Int, in line: String) -> Int {
        guard targetCol > 0 else { return 0 }
        var visual = 0
        var utf16Idx = 0
        for cu in line.utf16 {
            if utf16Idx >= targetCol { break }
            if cu == 9 { // '\t'
                visual += tabWidth
            } else {
                visual += 1
            }
            utf16Idx += 1
        }
        return visual
    }

    static func visualLength(of line: String, cap: Int = maxVisualCols) -> Int {
        var visual = 0
        let result = line.utf8.withContiguousStorageIfAvailable { buf -> Int in
            var v = 0
            for b in buf {
                if (b & 0xC0) == 0x80 { continue } // UTF-8 continuation byte
                v += (b == 9) ? tabWidth : 1
                if v >= cap { return cap }
            }
            return v
        }
        if let result { return result }
        for b in line.utf8 {
            if (b & 0xC0) == 0x80 { continue }
            visual += (b == 9) ? tabWidth : 1
            if visual >= cap { return cap }
        }
        return visual
    }
}

// MARK: - Syntax Palette & Fast UTF-8 Tokenizer

enum SyntaxTokenKind: UInt8 {
    case code = 0
    case keyword = 1
    case string = 2
    case comment = 3
    case type = 4
    case number = 5

    // note: SceneKit Metal .color vertex attributes are interpreted in linear RGB space
    var rgba: SIMD4<Float> {
        switch self {
        case .code:    return srgbToLinear(0.80, 0.85, 0.91, 1.0)
        case .keyword: return srgbToLinear(1.00, 0.45, 0.44, 1.0)
        case .string:  return srgbToLinear(0.52, 0.86, 0.64, 1.0)
        case .comment: return srgbToLinear(0.45, 0.51, 0.60, 1.0)
        case .type:    return srgbToLinear(0.99, 0.75, 0.40, 1.0)
        case .number:  return srgbToLinear(0.45, 0.76, 1.00, 1.0)
        }
    }
}

@inline(__always)
func srgbToLinear(_ r: Float, _ g: Float, _ b: Float, _ a: Float) -> SIMD4<Float> {
    @inline(__always)
    func toLin(_ c: Float) -> Float {
        c <= 0.04045 ? c / 12.92 : pow((c + 0.055) / 1.055, 2.4)
    }
    return SIMD4<Float>(toLin(r), toLin(g), toLin(b), a)
}

@inline(__always)
func srgbToLinear(_ c: SIMD4<Float>) -> SIMD4<Float> {
    srgbToLinear(c.x, c.y, c.z, c.w)
}

struct CodeStripSpan {
    var startCol: UInt16
    var endCol: UInt16
    var kind: SyntaxTokenKind
}

enum CodeTokenizer {
    private static let maxStripsPerLine = 8

    // Emits coalesced syntax-colored horizontal spans for persistent zoomed-out code strips.
    static func tokenizeStrips(line: String, maxCols: Int, into spans: inout [CodeStripSpan]) {
        spans.removeAll(keepingCapacity: true)
        guard !line.isEmpty else { return }

        let handled = line.utf8.withContiguousStorageIfAvailable { buf -> Bool in
            tokenizeBuffer(buf, maxCols: maxCols) { col, _, kind in
                appendStripChar(col: col, kind: kind, into: &spans)
            }
            return true
        }
        if handled == nil {
            let bytes = Array(line.utf8)
            bytes.withUnsafeBufferPointer { buf in
                tokenizeBuffer(buf, maxCols: maxCols) { col, _, kind in
                    appendStripChar(col: col, kind: kind, into: &spans)
                }
            }
        }
    }

    // Emits each visible character's (visualCol, asciiByte, tokenKind) for glyph batching.
    static func tokenizeGlyphs(line: String, maxCols: Int, emit: (Int, UInt8, SyntaxTokenKind) -> Void) {
        guard !line.isEmpty else { return }
        let handled = line.utf8.withContiguousStorageIfAvailable { buf -> Bool in
            tokenizeBuffer(buf, maxCols: maxCols, emit: emit)
            return true
        }
        if handled == nil {
            let bytes = Array(line.utf8)
            bytes.withUnsafeBufferPointer { buf in
                tokenizeBuffer(buf, maxCols: maxCols, emit: emit)
            }
        }
    }

    @inline(__always)
    private static func appendStripChar(col: Int, kind: SyntaxTokenKind, into spans: inout [CodeStripSpan]) {
        let uCol = UInt16(clamping: col)
        let uEnd = UInt16(clamping: col + 1)
        if let lastIdx = spans.indices.last {
            let last = spans[lastIdx]
            // Merge contiguous or single-space-separated chars of the same syntax color
            if last.kind == kind && uCol <= last.endCol &+ 1 {
                spans[lastIdx].endCol = uEnd
                return
            }
            // Cap strip count on minified lines by extending the final span
            if spans.count >= maxStripsPerLine {
                spans[lastIdx].endCol = uEnd
                return
            }
        }
        spans.append(CodeStripSpan(startCol: uCol, endCol: uEnd, kind: kind))
    }

    private static func tokenizeBuffer(
        _ buf: UnsafeBufferPointer<UInt8>,
        maxCols: Int,
        emit: (Int, UInt8, SyntaxTokenKind) -> Void
    ) {
        let count = buf.count
        var i = 0
        var col = 0

        while i < count && col < maxCols {
            let b = buf[i]

            // Whitespace
            if b == 32 { // ' '
                i += 1
                col += 1
                continue
            }
            if b == 9 { // '\t'
                i += 1
                col += CodeLayoutMetrics.tabWidth
                continue
            }
            if b == 13 || b == 10 { // '\r' / '\n'
                break
            }

            // Line comment: // or #
            if (b == 47 && i + 1 < count && buf[i + 1] == 47) || b == 35 {
                while i < count && col < maxCols {
                    let ch = buf[i]
                    if ch == 13 || ch == 10 { break }
                    if ch == 32 {
                        i += 1; col += 1
                    } else if ch == 9 {
                        i += 1; col += CodeLayoutMetrics.tabWidth
                    } else if ch < 128 {
                        if ch > 32 { emit(col, ch, .comment) }
                        i += 1; col += 1
                    } else {
                        emit(col, 127, .comment)
                        i = advanceUTF8(buf, from: i, count: count)
                        col += 1
                    }
                }
                break
            }

            // Block comment on single line: /* ... */
            if b == 47 && i + 1 < count && buf[i + 1] == 42 {
                emit(col, 47, .comment); col += 1; i += 1
                if col < maxCols { emit(col, 42, .comment); col += 1; i += 1 }
                while i < count && col < maxCols {
                    let ch = buf[i]
                    if ch == 42 && i + 1 < count && buf[i + 1] == 47 {
                        emit(col, 42, .comment); col += 1; i += 1
                        if col < maxCols { emit(col, 47, .comment); col += 1; i += 1 }
                        break
                    }
                    if ch == 32 {
                        i += 1; col += 1
                    } else if ch == 9 {
                        i += 1; col += CodeLayoutMetrics.tabWidth
                    } else if ch < 128 {
                        if ch > 32 { emit(col, ch, .comment) }
                        i += 1; col += 1
                    } else {
                        emit(col, 127, .comment)
                        i = advanceUTF8(buf, from: i, count: count)
                        col += 1
                    }
                }
                continue
            }

            // String literal: "...", '...', `...`
            if b == 34 || b == 39 || b == 96 {
                let quote = b
                emit(col, b, .string)
                i += 1; col += 1
                while i < count && col < maxCols {
                    let ch = buf[i]
                    if ch == 92 { // backslash escape
                        emit(col, ch, .string)
                        i += 1; col += 1
                        if i < count && col < maxCols {
                            let esc = buf[i]
                            if esc >= 33 && esc < 127 {
                                emit(col, esc, .string)
                            } else if esc >= 128 {
                                emit(col, 127, .string)
                            }
                            i = (esc < 128) ? i + 1 : advanceUTF8(buf, from: i, count: count)
                            col += 1
                        }
                        continue
                    }
                    if ch == 32 {
                        i += 1; col += 1
                    } else if ch == 9 {
                        i += 1; col += CodeLayoutMetrics.tabWidth
                    } else if ch < 128 {
                        if ch > 32 { emit(col, ch, .string) }
                        i += 1; col += 1
                        if ch == quote { break }
                    } else {
                        emit(col, 127, .string)
                        i = advanceUTF8(buf, from: i, count: count)
                        col += 1
                    }
                }
                continue
            }

            // Identifier / Keyword / Type
            if isIdentStart(b) {
                let start = i
                i += 1
                while i < count && isIdentPart(buf[i]) { i += 1 }
                let kind: SyntaxTokenKind
                if isKeyword(buf, start: start, end: i) {
                    kind = .keyword
                } else if b >= 65 && b <= 90 {
                    kind = .type
                } else {
                    kind = .code
                }
                var k = start
                while k < i && col < maxCols {
                    emit(col, buf[k], kind)
                    k += 1; col += 1
                }
                continue
            }

            // Number
            if b >= 48 && b <= 57 {
                while i < count && col < maxCols {
                    let ch = buf[i]
                    if (ch >= 48 && ch <= 57) || ch == 46 || ch == 95 || ch == 120 || ch == 88
                        || (ch >= 97 && ch <= 102) || (ch >= 65 && ch <= 70) {
                        emit(col, ch, .number)
                        i += 1; col += 1
                    } else {
                        break
                    }
                }
                continue
            }

            // Other ASCII punctuation or non-ASCII UTF-8
            if b < 128 {
                if b > 32 { emit(col, b, .code) }
                i += 1; col += 1
            } else {
                emit(col, 127, .code)
                i = advanceUTF8(buf, from: i, count: count)
                col += 1
            }
        }
    }

    @inline(__always)
    private static func advanceUTF8(_ buf: UnsafeBufferPointer<UInt8>, from index: Int, count: Int) -> Int {
        var next = index + 1
        while next < count && (buf[next] & 0xC0) == 0x80 { next += 1 }
        return next
    }

    @inline(__always)
    private static func isIdentStart(_ b: UInt8) -> Bool {
        (b >= 65 && b <= 90) || (b >= 97 && b <= 122) || b == 95 || b == 36
    }

    @inline(__always)
    private static func isIdentPart(_ b: UInt8) -> Bool {
        isIdentStart(b) || (b >= 48 && b <= 57)
    }

    @inline(__always)
    private static func matchBytes(_ buf: UnsafeBufferPointer<UInt8>, _ start: Int, _ s: StaticString) -> Bool {
        let len = s.utf8CodeUnitCount
        let ptr = s.utf8Start
        for offset in 0..<len {
            if buf[start + offset] != ptr[offset] { return false }
        }
        return true
    }

    // Allocation-free keyword check for TS/JS/Swift/Rust/Python/Go/Zig
    private static func isKeyword(_ buf: UnsafeBufferPointer<UInt8>, start: Int, end: Int) -> Bool {
        let len = end - start
        switch len {
        case 2:
            return matchBytes(buf, start, "if") || matchBytes(buf, start, "in")
                || matchBytes(buf, start, "fn") || matchBytes(buf, start, "as")
                || matchBytes(buf, start, "of") || matchBytes(buf, start, "do")
        case 3:
            return matchBytes(buf, start, "let") || matchBytes(buf, start, "var")
                || matchBytes(buf, start, "for") || matchBytes(buf, start, "new")
                || matchBytes(buf, start, "try") || matchBytes(buf, start, "pub")
                || matchBytes(buf, start, "def") || matchBytes(buf, start, "nil")
        case 4:
            return matchBytes(buf, start, "func") || matchBytes(buf, start, "else")
                || matchBytes(buf, start, "case") || matchBytes(buf, start, "type")
                || matchBytes(buf, start, "enum") || matchBytes(buf, start, "from")
                || matchBytes(buf, start, "true") || matchBytes(buf, start, "null")
                || matchBytes(buf, start, "void") || matchBytes(buf, start, "this")
                || matchBytes(buf, start, "self") || matchBytes(buf, start, "Self")
                || matchBytes(buf, start, "init")
        case 5:
            return matchBytes(buf, start, "const") || matchBytes(buf, start, "async")
                || matchBytes(buf, start, "await") || matchBytes(buf, start, "class")
                || matchBytes(buf, start, "false") || matchBytes(buf, start, "while")
                || matchBytes(buf, start, "break") || matchBytes(buf, start, "catch")
                || matchBytes(buf, start, "throw") || matchBytes(buf, start, "guard")
                || matchBytes(buf, start, "final") || matchBytes(buf, start, "yield")
                || matchBytes(buf, start, "defer")
        case 6:
            return matchBytes(buf, start, "return") || matchBytes(buf, start, "export")
                || matchBytes(buf, start, "import") || matchBytes(buf, start, "switch")
                || matchBytes(buf, start, "struct") || matchBytes(buf, start, "static")
                || matchBytes(buf, start, "public") || matchBytes(buf, start, "typeof")
                || matchBytes(buf, start, "throws")
        case 7:
            return matchBytes(buf, start, "default") || matchBytes(buf, start, "private")
                || matchBytes(buf, start, "extends") || matchBytes(buf, start, "finally")
        case 8:
            return matchBytes(buf, start, "function") || matchBytes(buf, start, "continue")
                || matchBytes(buf, start, "readonly") || matchBytes(buf, start, "internal")
                || matchBytes(buf, start, "protocol") || matchBytes(buf, start, "mutating")
        case 9:
            return matchBytes(buf, start, "interface") || matchBytes(buf, start, "extension")
                || matchBytes(buf, start, "protected") || matchBytes(buf, start, "undefined")
        case 10:
            return matchBytes(buf, start, "implements")
        default:
            return false
        }
    }
}

// MARK: - Reusable Monospaced Glyph Texture Atlas

struct GlyphUV {
    let u0: Float
    let v0: Float
    let u1: Float
    let v1: Float
}

final class GlyphAtlas {
    static let shared = GlyphAtlas()

    let cgImage: CGImage
    let textureBytes: Int
    // Indexed by ASCII byte 0..<128 (index 127 is fallback glyph)
    let uvs: [GlyphUV]

    private init() {
        let texW = 1024
        let texH = 512
        let cols = 16
        let rows = 6
        let cellW = texW / cols // 64
        let cellH = texH / rows // 85

        let fontSize: CGFloat = 44.0
        let font = NSFont.monospacedSystemFont(ofSize: fontSize, weight: .regular)
        let attrs: [NSAttributedString.Key: Any] = [
            .font: font,
            .foregroundColor: NSColor.white,
        ]
        let sampleSize = ("M" as NSString).size(withAttributes: attrs)
        // Match the world aspect ratio (charWidth / lineHeight) inside each cell
        let glyphW = sampleSize.width
        let glyphH = glyphW * (CodeLayoutMetrics.lineHeight / CodeLayoutMetrics.charWidth)

        let bytesPerRow = texW * 4
        var pixels = [UInt8](repeating: 0, count: bytesPerRow * texH)

        let colorSpace = CGColorSpaceCreateDeviceRGB()
        var uvTable = [GlyphUV](repeating: GlyphUV(u0: 0, v0: 0, u1: 0, v1: 0), count: 128)

        pixels.withUnsafeMutableBytes { rawBuf in
            guard let ctx = CGContext(
                data: rawBuf.baseAddress,
                width: texW,
                height: texH,
                bitsPerComponent: 8,
                bytesPerRow: bytesPerRow,
                space: colorSpace,
                bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
            ) else {
                return
            }

            ctx.setAllowsAntialiasing(true)
            ctx.setShouldAntialias(true)
            ctx.setAllowsFontSmoothing(false)
            ctx.setShouldSmoothFonts(false)

            // Flip to top-left origin so y=0 is top of CGImage (matching SceneKit v=0)
            ctx.translateBy(x: 0, y: CGFloat(texH))
            ctx.scaleBy(x: 1, y: -1)

            let nsCtx = NSGraphicsContext(cgContext: ctx, flipped: true)
            NSGraphicsContext.saveGraphicsState()
            NSGraphicsContext.current = nsCtx

            let drawOffsetY = (glyphH - sampleSize.height) * 0.5

            // Render printable ASCII 32...126 + fallback glyph at slot 95
            for slot in 0..<96 {
                let col = slot % cols
                let row = slot / cols
                let cx = CGFloat(col * cellW)
                let cy = CGFloat(row * cellH)

                let boxX = cx + floor((CGFloat(cellW) - glyphW) * 0.5)
                let boxY = cy + floor((CGFloat(cellH) - glyphH) * 0.5)

                let asciiCode: Int
                let str: String
                if slot < 95 {
                    asciiCode = 32 + slot
                    str = String(UnicodeScalar(asciiCode)!)
                } else {
                    asciiCode = 127
                    str = "·"
                }

                if asciiCode != 32 {
                    (str as NSString).draw(at: NSPoint(x: boxX, y: boxY + drawOffsetY), withAttributes: attrs)
                }

                let uv = GlyphUV(
                    u0: Float(boxX / CGFloat(texW)),
                    v0: Float(boxY / CGFloat(texH)),
                    u1: Float((boxX + glyphW) / CGFloat(texW)),
                    v1: Float((boxY + glyphH) / CGFloat(texH))
                )
                uvTable[asciiCode] = uv
            }

            NSGraphicsContext.restoreGraphicsState()
        }

        // note: force RGB=255 and keep alpha so mipmapping & bilinear filtering never darken glyph edges
        let pixelCount = texW * texH
        pixels.withUnsafeMutableBufferPointer { buf in
            for p in 0..<pixelCount {
                let idx = p * 4
                let a = buf[idx + 3]
                if a > 0 {
                    buf[idx] = 255
                    buf[idx + 1] = 255
                    buf[idx + 2] = 255
                } else {
                    buf[idx] = 255
                    buf[idx + 1] = 255
                    buf[idx + 2] = 255
                    buf[idx + 3] = 0
                }
            }
        }

        let provider = CGDataProvider(data: Data(pixels) as CFData)!
        let image = CGImage(
            width: texW,
            height: texH,
            bitsPerComponent: 8,
            bitsPerPixel: 32,
            bytesPerRow: bytesPerRow,
            space: colorSpace,
            bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.last.rawValue),
            provider: provider,
            decode: nil,
            shouldInterpolate: true,
            intent: .defaultIntent
        )!

        self.cgImage = image
        self.textureBytes = bytesPerRow * texH
        self.uvs = uvTable
    }

    func makeMaterial() -> SCNMaterial {
        let mat = SCNMaterial()
        mat.lightingModel = .constant
        mat.diffuse.contents = cgImage
        mat.diffuse.magnificationFilter = .linear
        mat.diffuse.minificationFilter = .linear
        mat.diffuse.mipFilter = .linear
        mat.diffuse.maxAnisotropy = 4
        mat.isDoubleSided = false
        mat.writesToDepthBuffer = false
        mat.blendMode = .alpha
        mat.transparencyMode = .aOne
        return mat
    }
}

// MARK: - Packed GPU Vertex Layouts & Geometry Builders

private struct PackedPos3 {
    var x: Float
    var y: Float
    var z: Float
}

private struct PackedUV2 {
    var u: Float
    var v: Float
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

private struct GlyphVertex {
    var pos: PackedPos3
    var uv: PackedUV2
    var color: PackedColor4
}

struct PersistentCodeFileInput {
    let frame: CGRect
    let lines: [String]
    let accentColor: SIMD4<Float>
    let symbolBars: [(CGRect, SIMD4<Float>)]
    let callRects: [CGRect]
}

struct PersistentAtlasLayers {
    let backdropNodes: [SCNNode]
    let stripNodes: [SCNNode]
    let stripMaterial: SCNMaterial
    let callHighlightNodes: [SCNNode]
    let callMaterial: SCNMaterial
    let totalStripQuads: Int
}

enum CodeAtlasGeometry {
    // 16,383 quads * 4 = 65,532 vertices -> fits in UInt16 indices
    private static let maxQuadsPerBatch = 16_000

    static func buildPersistentLayers(
        directoryQuads: [(CGRect, SIMD4<Float>)],
        dirBorder: SIMD4<Float>,
        dirHeaderHeight: CGFloat,
        files: [PersistentCodeFileInput],
        cardFill: SIMD4<Float>,
        cardHeaderFill: SIMD4<Float>,
        cardBorder: SIMD4<Float>,
        callUnderlineColor: SIMD4<Float>
    ) -> PersistentAtlasLayers {
        // 1. Backdrop layer: outlined directory regions + elevated file sheets + headers + accent/symbol bars
        let backdropMat = makeSolidMaterial()
        var backdropNodes: [SCNNode] = []
        var bgVerts: [ColorVertex] = []
        var bgIndices: [UInt16] = []
        bgVerts.reserveCapacity(min(maxQuadsPerBatch, directoryQuads.count * 5 + files.count * 8) * 4)
        bgIndices.reserveCapacity(min(maxQuadsPerBatch, directoryQuads.count * 5 + files.count * 8) * 6)

        func flushBackdrop() {
            guard !bgIndices.isEmpty else { return }
            let geom = makeColorGeometry(vertices: bgVerts, indices: bgIndices, material: backdropMat)
            let node = SCNNode(geometry: geom)
            node.position = SCNVector3(0, 0, -0.02)
            node.renderingOrder = -10
            backdropNodes.append(node)
            bgVerts.removeAll(keepingCapacity: true)
            bgIndices.removeAll(keepingCapacity: true)
        }

        func emitBackdropQuad(_ rect: CGRect, _ color: SIMD4<Float>) {
            guard rect.width > 0, rect.height > 0 else { return }
            if bgVerts.count / 4 >= maxQuadsPerBatch { flushBackdrop() }
            appendColorQuad(rect: rect, color: srgbToLinear(color), verts: &bgVerts, indices: &bgIndices)
        }

        func emitPerimeter(_ r: CGRect, thickness t: CGFloat, color: SIMD4<Float>) {
            emitBackdropQuad(CGRect(x: r.minX, y: r.maxY - t, width: r.width, height: t), color)
            emitBackdropQuad(CGRect(x: r.minX, y: r.minY, width: r.width, height: t), color)
            emitBackdropQuad(CGRect(x: r.minX, y: r.minY + t, width: t, height: max(0, r.height - t * 2)), color)
            emitBackdropQuad(CGRect(x: r.maxX - t, y: r.minY + t, width: t, height: max(0, r.height - t * 2)), color)
        }

        // note: directories draw only a header band + thin perimeter frame to avoid full-region overdraw behind files
        for (rect, headerFill) in directoryQuads {
            let hdrH = min(dirHeaderHeight, rect.height)
            emitBackdropQuad(CGRect(x: rect.minX, y: rect.maxY - hdrH, width: rect.width, height: hdrH), headerFill)
            emitPerimeter(rect, thickness: 3.0, color: dirBorder)
        }
        for file in files {
            let f = file.frame
            emitBackdropQuad(f, cardFill)
            let headerH = min(CodeLayoutMetrics.fileHeaderHeight, f.height)
            let headerRect = CGRect(x: f.minX, y: f.maxY - headerH, width: f.width, height: headerH)
            emitBackdropQuad(headerRect, cardHeaderFill)
            // Left extension-colored accent bar on the file sheet header
            let accentRect = CGRect(x: f.minX, y: f.maxY - headerH, width: 4.0, height: headerH)
            emitBackdropQuad(accentRect, file.accentColor)
            // Crisp perimeter border around file sheet + subtle header divider
            emitPerimeter(f, thickness: 1.0, color: cardBorder)
            emitBackdropQuad(CGRect(x: f.minX + 1.0, y: f.maxY - headerH, width: max(0, f.width - 2.0), height: 1.0), cardBorder)
            for (symRect, symColor) in file.symbolBars {
                emitBackdropQuad(symRect, symColor)
            }
        }
        flushBackdrop()

        // 2. Call-site underlines layer (fades in with glyphs)
        let callMat = makeSolidMaterial()
        var callNodes: [SCNNode] = []
        var callVerts: [ColorVertex] = []
        var callIndices: [UInt16] = []

        func flushCalls() {
            guard !callIndices.isEmpty else { return }
            let geom = makeColorGeometry(vertices: callVerts, indices: callIndices, material: callMat)
            let node = SCNNode(geometry: geom)
            node.position = SCNVector3(0, 0, 0.006)
            node.renderingOrder = 1
            callNodes.append(node)
            callVerts.removeAll(keepingCapacity: true)
            callIndices.removeAll(keepingCapacity: true)
        }

        let linearCallColor = srgbToLinear(callUnderlineColor)
        for file in files {
            for r in file.callRects {
                if callVerts.count / 4 >= maxQuadsPerBatch { flushCalls() }
                let underline = CGRect(x: r.minX, y: r.minY + 1.0, width: r.width, height: 1.5)
                appendColorQuad(rect: underline, color: linearCallColor, verts: &callVerts, indices: &callIndices)
            }
        }
        flushCalls()

        // 3. Persistent syntax-colored code strips for ALL files (frustum-culled batches)
        let stripMat = makeSolidMaterial()
        var stripNodes: [SCNNode] = []
        var stripVerts: [ColorVertex] = []
        var stripIndices: [UInt16] = []
        stripVerts.reserveCapacity(maxQuadsPerBatch * 4)
        stripIndices.reserveCapacity(maxQuadsPerBatch * 6)
        var totalStripQuads = 0

        func flushStrips() {
            guard !stripIndices.isEmpty else { return }
            let geom = makeColorGeometry(vertices: stripVerts, indices: stripIndices, material: stripMat)
            let node = SCNNode(geometry: geom)
            node.position = SCNVector3(0, 0, 0.01)
            node.renderingOrder = 2
            stripNodes.append(node)
            stripVerts.removeAll(keepingCapacity: true)
            stripIndices.removeAll(keepingCapacity: true)
        }

        let charW = Float(CodeLayoutMetrics.charWidth)
        let lineH = Float(CodeLayoutMetrics.lineHeight)
        let stripH = lineH * 0.48
        let stripInsetY = (lineH - stripH) * 0.5
        let maxCols = CodeLayoutMetrics.maxVisualCols
        var spans: [CodeStripSpan] = []
        spans.reserveCapacity(16)

        for file in files {
            let codeX = Float(file.frame.minX + CodeLayoutMetrics.codeLeftInset)
            let topOfCode = Float(file.frame.maxY - CodeLayoutMetrics.fileHeaderHeight - CodeLayoutMetrics.filePadding)
            let maxDrawCols = min(maxCols, max(1, Int((file.frame.width - CodeLayoutMetrics.codeLeftInset - CodeLayoutMetrics.filePadding) / CodeLayoutMetrics.charWidth)))

            for (lineIdx, line) in file.lines.enumerated() {
                guard !line.isEmpty else { continue }
                CodeTokenizer.tokenizeStrips(line: line, maxCols: maxDrawCols, into: &spans)
                guard !spans.isEmpty else { continue }

                if stripVerts.count / 4 + spans.count > maxQuadsPerBatch {
                    flushStrips()
                }

                let yTop = topOfCode - Float(lineIdx) * lineH - stripInsetY
                let yBot = yTop - stripH

                for span in spans {
                    let x0 = codeX + Float(span.startCol) * charW
                    let x1 = codeX + Float(span.endCol) * charW
                    let c = span.kind.rgba
                    let base = UInt16(stripVerts.count)
                    let pc = PackedColor4(r: c.x, g: c.y, b: c.z, a: c.w)
                    stripVerts.append(ColorVertex(pos: PackedPos3(x: x0, y: yBot, z: 0), color: pc))
                    stripVerts.append(ColorVertex(pos: PackedPos3(x: x1, y: yBot, z: 0), color: pc))
                    stripVerts.append(ColorVertex(pos: PackedPos3(x: x1, y: yTop, z: 0), color: pc))
                    stripVerts.append(ColorVertex(pos: PackedPos3(x: x0, y: yTop, z: 0), color: pc))
                    stripIndices.append(base)
                    stripIndices.append(base &+ 1)
                    stripIndices.append(base &+ 2)
                    stripIndices.append(base)
                    stripIndices.append(base &+ 2)
                    stripIndices.append(base &+ 3)
                    totalStripQuads += 1
                }
            }
        }
        flushStrips()

        return PersistentAtlasLayers(
            backdropNodes: backdropNodes,
            stripNodes: stripNodes,
            stripMaterial: stripMat,
            callHighlightNodes: callNodes,
            callMaterial: callMat,
            totalStripQuads: totalStripQuads
        )
    }

    // Builds one batched GPU glyph mesh for a chunk of source lines (<= 128 lines, UInt16 indices).
    static func buildGlyphChunkNode(
        lines: [String],
        startLine: Int,
        endLine: Int,
        codeOriginX: CGFloat,
        topOfCodeY: CGFloat,
        maxDrawCols: Int,
        material: SCNMaterial
    ) -> (node: SCNNode, bufferBytes: Int)? {
        let atlasUVs = GlyphAtlas.shared.uvs
        let charW = Float(CodeLayoutMetrics.charWidth)
        let lineH = Float(CodeLayoutMetrics.lineHeight)
        let originX = Float(codeOriginX)
        let topY = Float(topOfCodeY)
        // note: indices are UInt16, so callers keep lines x columns x 4 under 65,536 per chunk
        let cappedCols = maxDrawCols

        let lineCount = max(0, endLine - startLine + 1)
        var verts: [GlyphVertex] = []
        var indices: [UInt16] = []
        verts.reserveCapacity(min(maxQuadsPerBatch, lineCount * 28) * 4)
        indices.reserveCapacity(min(maxQuadsPerBatch, lineCount * 28) * 6)

        for lineNum in startLine...endLine {
            let idx = lineNum - 1
            guard lines.indices.contains(idx) else { continue }
            let line = lines[idx]
            guard !line.isEmpty else { continue }

            let yTop = topY - Float(idx) * lineH
            let yBot = yTop - lineH

            CodeTokenizer.tokenizeGlyphs(line: line, maxCols: cappedCols) { col, asciiByte, kind in
                guard verts.count / 4 < maxQuadsPerBatch else { return }
                let uv = atlasUVs[Int(asciiByte < 128 ? asciiByte : 127)]
                let x0 = originX + Float(col) * charW
                let x1 = x0 + charW
                let c = kind.rgba
                let pc = PackedColor4(r: c.x, g: c.y, b: c.z, a: c.w)
                let base = UInt16(verts.count)

                // note: CGImage top-left is v=0, bottom-left is v=1 in SceneKit/Metal
                verts.append(GlyphVertex(pos: PackedPos3(x: x0, y: yBot, z: 0), uv: PackedUV2(u: uv.u0, v: uv.v1), color: pc))
                verts.append(GlyphVertex(pos: PackedPos3(x: x1, y: yBot, z: 0), uv: PackedUV2(u: uv.u1, v: uv.v1), color: pc))
                verts.append(GlyphVertex(pos: PackedPos3(x: x1, y: yTop, z: 0), uv: PackedUV2(u: uv.u1, v: uv.v0), color: pc))
                verts.append(GlyphVertex(pos: PackedPos3(x: x0, y: yTop, z: 0), uv: PackedUV2(u: uv.u0, v: uv.v0), color: pc))

                indices.append(base)
                indices.append(base &+ 1)
                indices.append(base &+ 2)
                indices.append(base)
                indices.append(base &+ 2)
                indices.append(base &+ 3)
            }
        }

        guard !indices.isEmpty else { return nil }

        let stride = MemoryLayout<GlyphVertex>.stride
        let vData = verts.withUnsafeBufferPointer { Data(buffer: $0) }
        let iData = indices.withUnsafeBufferPointer { Data(buffer: $0) }

        let vSource = SCNGeometrySource(
            data: vData,
            semantic: .vertex,
            vectorCount: verts.count,
            usesFloatComponents: true,
            componentsPerVector: 3,
            bytesPerComponent: MemoryLayout<Float>.size,
            dataOffset: MemoryLayout<GlyphVertex>.offset(of: \.pos)!,
            dataStride: stride
        )
        let uvSource = SCNGeometrySource(
            data: vData,
            semantic: .texcoord,
            vectorCount: verts.count,
            usesFloatComponents: true,
            componentsPerVector: 2,
            bytesPerComponent: MemoryLayout<Float>.size,
            dataOffset: MemoryLayout<GlyphVertex>.offset(of: \.uv)!,
            dataStride: stride
        )
        let cSource = SCNGeometrySource(
            data: vData,
            semantic: .color,
            vectorCount: verts.count,
            usesFloatComponents: true,
            componentsPerVector: 4,
            bytesPerComponent: MemoryLayout<Float>.size,
            dataOffset: MemoryLayout<GlyphVertex>.offset(of: \.color)!,
            dataStride: stride
        )
        let element = SCNGeometryElement(
            data: iData,
            primitiveType: .triangles,
            primitiveCount: indices.count / 3,
            bytesPerIndex: MemoryLayout<UInt16>.size
        )

        let geom = SCNGeometry(sources: [vSource, uvSource, cSource], elements: [element])
        geom.firstMaterial = material

        let node = SCNNode(geometry: geom)
        node.position = SCNVector3(0, 0, 0.02)
        node.renderingOrder = 3
        return (node, vData.count + iData.count)
    }

    private static func makeSolidMaterial() -> SCNMaterial {
        let mat = SCNMaterial()
        mat.lightingModel = .constant
        mat.isDoubleSided = false
        mat.writesToDepthBuffer = false
        mat.blendMode = .alpha
        return mat
    }

    private static func appendColorQuad(
        rect: CGRect,
        color: SIMD4<Float>,
        verts: inout [ColorVertex],
        indices: inout [UInt16]
    ) {
        let x0 = Float(rect.minX), x1 = Float(rect.maxX)
        let y0 = Float(rect.minY), y1 = Float(rect.maxY)
        let pc = PackedColor4(r: color.x, g: color.y, b: color.z, a: color.w)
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
    ) -> SCNGeometry {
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
        return geom
    }
}

// MARK: - Skyline 2D Bin Packer (Dense Directory Layout)

struct SkylinePacker {
    private struct Node {
        var x: CGFloat
        var depth: CGFloat // distance downward from y=0
        var width: CGFloat
    }

    private let maxWidth: CGFloat
    private let gapX: CGFloat
    private let gapY: CGFloat
    private var skyline: [Node]

    init(targetWidth: CGFloat, gapX: CGFloat, gapY: CGFloat) {
        self.maxWidth = max(targetWidth, 1)
        self.gapX = gapX
        self.gapY = gapY
        self.skyline = [Node(x: 0, depth: 0, width: max(targetWidth, 1))]
    }

    // Returns top-left origin (x, topY <= 0) for a rectangle of `size`.
    mutating func place(size: CGSize) -> CGPoint {
        let w = size.width + gapX
        let h = size.height + gapY

        // If item is wider than current skyline, extend rightmost node
        if w > maxWidth {
            let bottomDepth = skyline.map(\.depth).max() ?? 0
            let origin = CGPoint(x: 0, y: -bottomDepth)
            skyline = [Node(x: 0, depth: bottomDepth + h, width: max(maxWidth, w))]
            return origin
        }

        var bestIdx = -1
        var bestDepth = CGFloat.greatestFiniteMagnitude
        var bestX = CGFloat.greatestFiniteMagnitude

        for i in 0..<skyline.count {
            guard let depth = fitDepth(at: i, width: w) else { continue }
            let x = skyline[i].x
            if depth < bestDepth - 0.5 || (abs(depth - bestDepth) <= 0.5 && x < bestX) {
                bestDepth = depth
                bestX = x
                bestIdx = i
            }
        }

        if bestIdx == -1 {
            let bottomDepth = skyline.map(\.depth).max() ?? 0
            bestIdx = 0
            bestDepth = bottomDepth
            bestX = 0
            skyline = [Node(x: 0, depth: bottomDepth, width: maxWidth)]
        }

        let newNode = Node(x: bestX, depth: bestDepth + h, width: w)
        skyline.insert(newNode, at: bestIdx)

        // Trim/remove skyline segments covered by newNode
        let newEnd = newNode.x + newNode.width
        let j = bestIdx + 1
        while j < skyline.count {
            let seg = skyline[j]
            let segEnd = seg.x + seg.width
            if segEnd <= newEnd {
                skyline.remove(at: j)
            } else if seg.x < newEnd {
                let shrink = newEnd - seg.x
                skyline[j].x += shrink
                skyline[j].width -= shrink
                break
            } else {
                break
            }
        }

        // Merge adjacent segments with equal depth
        var k = 0
        while k + 1 < skyline.count {
            if abs(skyline[k].depth - skyline[k + 1].depth) < 0.5 {
                skyline[k].width += skyline[k + 1].width
                skyline.remove(at: k + 1)
            } else {
                k += 1
            }
        }

        return CGPoint(x: bestX, y: -bestDepth)
    }

    private func fitDepth(at index: Int, width: CGFloat) -> CGFloat? {
        let startX = skyline[index].x
        let endX = startX + width
        guard endX <= maxWidth + 0.5 else { return nil }
        var maxD = skyline[index].depth
        var i = index
        var covered: CGFloat = 0
        while covered < width - 0.5 {
            guard i < skyline.count else { return nil }
            maxD = max(maxD, skyline[i].depth)
            covered += skyline[i].width
            i += 1
        }
        return maxD
    }
}
