import AppKit
import CoreGraphics
import Foundation
import ImageIO
import Metal
import SceneKit
import UniformTypeIdentifiers

// MARK: - CLI

struct Config {
    var indexPath = "/tmp/atlas-proof/workflows.json"
    var outDir = "/tmp/atlas-proof/before-shots"
    var anchorSymbol = "apps/engine/src/index.ts#Engine.alarm"
    var sourceLabel = "unknown"
    var viewportWidth: Int = 1280
    var viewportHeight: Int = 800
    var backingScale: Int = 2
    var warmupFrames: Int = 5
    var panCloseFrames: Int = 60
    var panMidFrames: Int = 45
    var zoomSweepFrames: Int = 60
    var midScale: Double = 0.28
    var closeScale: Double = 1.0

    static func parse(_ args: [String]) -> Config {
        var cfg = Config()
        var i = 1
        func next(_ flag: String) -> String {
            i += 1
            guard i < args.count else { fail("Missing value for \(flag)") }
            return args[i]
        }
        while i < args.count {
            switch args[i] {
            case "--index": cfg.indexPath = next("--index")
            case "--out": cfg.outDir = next("--out")
            case "--anchor": cfg.anchorSymbol = next("--anchor")
            case "--label": cfg.sourceLabel = next("--label")
            case "--width": cfg.viewportWidth = Int(next("--width")) ?? cfg.viewportWidth
            case "--height": cfg.viewportHeight = Int(next("--height")) ?? cfg.viewportHeight
            case "--scale": cfg.backingScale = max(1, Int(next("--scale")) ?? cfg.backingScale)
            case "--warmup": cfg.warmupFrames = max(0, Int(next("--warmup")) ?? cfg.warmupFrames)
            case "--pan-close-frames": cfg.panCloseFrames = max(1, Int(next("--pan-close-frames")) ?? cfg.panCloseFrames)
            case "--pan-mid-frames": cfg.panMidFrames = max(1, Int(next("--pan-mid-frames")) ?? cfg.panMidFrames)
            case "--zoom-frames": cfg.zoomSweepFrames = max(2, Int(next("--zoom-frames")) ?? cfg.zoomSweepFrames)
            case "--mid-scale": cfg.midScale = Double(next("--mid-scale")) ?? cfg.midScale
            case "--close-scale": cfg.closeScale = Double(next("--close-scale")) ?? cfg.closeScale
            case "-h", "--help":
                print("""
                Usage: atlas-proof [options]
                  --index <path>            Index JSON (default: /tmp/atlas-proof/workflows.json)
                  --out <dir>               Output directory for PNGs + metrics.json
                  --anchor <symbol-id>      Symbol anchor (default: apps/engine/src/index.ts#Engine.alarm)
                  --label <name>            Source label recorded in metrics.json
                  --width <pt>              Logical viewport width (default: 1280)
                  --height <pt>             Logical viewport height (default: 800)
                  --scale <int>             Backing scale factor (default: 2)
                  --warmup <n>              Warmup frames before each timed sequence (default: 5)
                """)
                exit(0)
            default:
                fail("Unknown argument: \(args[i])")
            }
            i += 1
        }
        return cfg
    }
}

func fail(_ message: String) -> Never {
    FileHandle.standardError.write(Data("atlas-proof error: \(message)\n".utf8))
    exit(1)
}

func nowMs() -> Double {
    Double(DispatchTime.now().uptimeNanoseconds) / 1_000_000.0
}

// MARK: - Metrics Types

struct FrameTiming: Codable {
    let updateMs: Double
    let renderWallMs: Double
    let gpuMs: Double
    let totalFrameMs: Double
    let cachedNodes: Int
    let cachedBytes: Int
}

struct DistStats: Codable {
    let count: Int
    let min: Double
    let p50: Double
    let p95: Double
    let max: Double
    let mean: Double

    static func from(_ values: [Double]) -> DistStats {
        guard !values.isEmpty else {
            return DistStats(count: 0, min: 0, p50: 0, p95: 0, max: 0, mean: 0)
        }
        let sorted = values.sorted()
        func pct(_ p: Double) -> Double {
            if sorted.count == 1 { return sorted[0] }
            let idx = p * Double(sorted.count - 1)
            let lo = Int(floor(idx))
            let hi = Int(Swift.min(sorted.count - 1, lo + 1))
            let frac = idx - Double(lo)
            return sorted[lo] * (1.0 - frac) + sorted[hi] * frac
        }
        let sum = sorted.reduce(0, +)
        return DistStats(
            count: sorted.count,
            min: sorted.first!,
            p50: pct(0.50),
            p95: pct(0.95),
            max: sorted.last!,
            mean: sum / Double(sorted.count)
        )
    }
}

struct ShotReport: Codable {
    let name: String
    let imageFile: String
    let centerX: Double
    let centerY: Double
    let scale: Double
    let cold: FrameTiming
    let warm: FrameTiming
}

struct MotionReport: Codable {
    let name: String
    let description: String
    let warmupFrames: Int
    let measuredFrames: Int
    let updateMs: DistStats
    let renderWallMs: DistStats
    let gpuMs: DistStats
    let totalFrameMs: DistStats
    let peakCachedNodes: Int
    let peakCachedBytes: Int
    let endImageFile: String?
}

struct ProofReport: Codable {
    let label: String
    let timestampISO8601: String
    let gpuName: String
    let indexPath: String
    let fileCount: Int
    let callCount: Int
    let anchorSymbol: String
    let anchorWorldX: Double
    let anchorWorldY: Double
    let viewportPoints: [Int]
    let backingScale: Int
    let pixelSize: [Int]
    let msaaSampleCount: Int
    let definitions: [String: String]
    let decodeMs: Double
    let coldSceneInitMs: Double
    let shots: [ShotReport]
    let motions: [MotionReport]
}

// MARK: - Offscreen Metal Renderer

final class OffscreenMetalRenderer {
    let device: MTLDevice
    let commandQueue: MTLCommandQueue
    let pixelWidth: Int
    let pixelHeight: Int
    let sampleCount: Int
    let colorTex: MTLTexture
    let msaaTex: MTLTexture?
    let depthTex: MTLTexture
    private var simTime: CFTimeInterval = 0

    init(pixelWidth: Int, pixelHeight: Int) {
        guard let device = MTLCreateSystemDefaultDevice() else {
            fail("No Metal device available")
        }
        guard let queue = device.makeCommandQueue() else {
            fail("Failed to create MTLCommandQueue")
        }
        self.device = device
        self.commandQueue = queue
        self.pixelWidth = pixelWidth
        self.pixelHeight = pixelHeight
        self.sampleCount = device.supportsTextureSampleCount(4) ? 4 : 1

        let colorDesc = MTLTextureDescriptor.texture2DDescriptor(
            pixelFormat: .bgra8Unorm_srgb,
            width: pixelWidth,
            height: pixelHeight,
            mipmapped: false
        )
        colorDesc.usage = [.renderTarget, .shaderRead]
        colorDesc.storageMode = .shared
        guard let colorTex = device.makeTexture(descriptor: colorDesc) else {
            fail("Failed to allocate offscreen color texture")
        }
        self.colorTex = colorTex

        if sampleCount > 1 {
            let msaaDesc = MTLTextureDescriptor.texture2DDescriptor(
                pixelFormat: .bgra8Unorm_srgb,
                width: pixelWidth,
                height: pixelHeight,
                mipmapped: false
            )
            msaaDesc.textureType = .type2DMultisample
            msaaDesc.sampleCount = sampleCount
            msaaDesc.usage = .renderTarget
            msaaDesc.storageMode = .private
            guard let msaaTex = device.makeTexture(descriptor: msaaDesc) else {
                fail("Failed to allocate MSAA color texture")
            }
            self.msaaTex = msaaTex
        } else {
            self.msaaTex = nil
        }

        let depthDesc = MTLTextureDescriptor.texture2DDescriptor(
            pixelFormat: .depth32Float,
            width: pixelWidth,
            height: pixelHeight,
            mipmapped: false
        )
        if sampleCount > 1 {
            depthDesc.textureType = .type2DMultisample
            depthDesc.sampleCount = sampleCount
        }
        depthDesc.usage = .renderTarget
        depthDesc.storageMode = .private
        guard let depthTex = device.makeTexture(descriptor: depthDesc) else {
            fail("Failed to allocate depth texture")
        }
        self.depthTex = depthTex
    }

    func makeSCNRenderer(for atlasScene: AtlasScene) -> SCNRenderer {
        let renderer = SCNRenderer(device: device, options: nil)
        renderer.scene = atlasScene.scene
        renderer.pointOfView = atlasScene.scene.rootNode.childNode(withName: "camera", recursively: false)
        renderer.autoenablesDefaultLighting = false
        return renderer
    }

    func renderFrame(
        atlasScene: AtlasScene,
        scnRenderer: SCNRenderer,
        center: CGPoint,
        scale: CGFloat,
        viewport: CGSize
    ) -> FrameTiming {
        let t0 = nowMs()
        atlasScene.update(center: center, scale: scale, viewport: viewport)
        let t1 = nowMs()

        guard let commandBuffer = commandQueue.makeCommandBuffer() else {
            fail("Failed to create MTLCommandBuffer")
        }

        let rpd = MTLRenderPassDescriptor()
        if let msaaTex = msaaTex {
            rpd.colorAttachments[0].texture = msaaTex
            rpd.colorAttachments[0].resolveTexture = colorTex
            rpd.colorAttachments[0].storeAction = .multisampleResolve
        } else {
            rpd.colorAttachments[0].texture = colorTex
            rpd.colorAttachments[0].storeAction = .store
        }
        rpd.colorAttachments[0].loadAction = .clear
        rpd.colorAttachments[0].clearColor = Self.linearClearColor(from: atlasScene.scene.background.contents)

        rpd.depthAttachment.texture = depthTex
        rpd.depthAttachment.loadAction = .clear
        rpd.depthAttachment.clearDepth = 1.0
        rpd.depthAttachment.storeAction = .dontCare

        simTime += 1.0 / 60.0
        let pixelViewport = CGRect(x: 0, y: 0, width: pixelWidth, height: pixelHeight)
        scnRenderer.render(atTime: simTime, viewport: pixelViewport, commandBuffer: commandBuffer, passDescriptor: rpd)
        commandBuffer.commit()
        commandBuffer.waitUntilCompleted()

        if let error = commandBuffer.error {
            fail("Metal command buffer error: \(error.localizedDescription)")
        }

        let t2 = nowMs()
        let gpuMs: Double
        if commandBuffer.gpuEndTime > commandBuffer.gpuStartTime {
            gpuMs = (commandBuffer.gpuEndTime - commandBuffer.gpuStartTime) * 1000.0
        } else {
            gpuMs = 0.0
        }

        return FrameTiming(
            updateMs: t1 - t0,
            renderWallMs: t2 - t1,
            gpuMs: gpuMs,
            totalFrameMs: t2 - t0,
            cachedNodes: atlasScene.cachedNodeCount,
            cachedBytes: atlasScene.cachedTextureBytes
        )
    }

    // note: Metal clearColor on an sRGB attachment expects linear RGB values
    private static func linearClearColor(from contents: Any?) -> MTLClearColor {
        guard let color = contents as? NSColor,
              let srgb = color.usingColorSpace(.sRGB) else {
            return MTLClearColor(red: 0, green: 0, blue: 0, alpha: 1)
        }
        func toLinear(_ c: CGFloat) -> Double {
            let v = Double(c)
            return v <= 0.04045 ? (v / 12.92) : pow((v + 0.055) / 1.055, 2.4)
        }
        return MTLClearColor(
            red: toLinear(srgb.redComponent),
            green: toLinear(srgb.greenComponent),
            blue: toLinear(srgb.blueComponent),
            alpha: Double(srgb.alphaComponent)
        )
    }

    func saveColorTexturePNG(to url: URL) {
        let bytesPerRow = pixelWidth * 4
        var pixels = [UInt8](repeating: 0, count: bytesPerRow * pixelHeight)
        let region = MTLRegionMake2D(0, 0, pixelWidth, pixelHeight)
        colorTex.getBytes(&pixels, bytesPerRow: bytesPerRow, from: region, mipmapLevel: 0)

        let colorSpace = CGColorSpace(name: CGColorSpace.sRGB) ?? CGColorSpaceCreateDeviceRGB()
        let bitmapInfo = CGBitmapInfo.byteOrder32Little.rawValue | CGImageAlphaInfo.premultipliedFirst.rawValue
        guard let provider = CGDataProvider(data: Data(pixels) as CFData),
              let cgImage = CGImage(
                  width: pixelWidth,
                  height: pixelHeight,
                  bitsPerComponent: 8,
                  bitsPerPixel: 32,
                  bytesPerRow: bytesPerRow,
                  space: colorSpace,
                  bitmapInfo: CGBitmapInfo(rawValue: bitmapInfo),
                  provider: provider,
                  decode: nil,
                  shouldInterpolate: false,
                  intent: .defaultIntent
              ) else {
            fail("Failed to create CGImage from Metal texture")
        }

        guard let dest = CGImageDestinationCreateWithURL(url as CFURL, UTType.png.identifier as CFString, 1, nil) else {
            fail("Failed to create PNG destination at \(url.path)")
        }
        CGImageDestinationAddImage(dest, cgImage, nil)
        guard CGImageDestinationFinalize(dest) else {
            fail("Failed to write PNG to \(url.path)")
        }
    }
}

// MARK: - Formatting

func fmt(_ v: Double) -> String {
    String(format: "%.2f", v)
}

func formatMotionSummary(_ m: MotionReport) -> String {
    let mb = Double(m.peakCachedBytes) / (1024.0 * 1024.0)
    return """
    [\(m.name)] \(m.measuredFrames) frames (warmup \(m.warmupFrames)):
      total_ms   p50=\(fmt(m.totalFrameMs.p50))  p95=\(fmt(m.totalFrameMs.p95))  max=\(fmt(m.totalFrameMs.max))  mean=\(fmt(m.totalFrameMs.mean))
      update_ms  p50=\(fmt(m.updateMs.p50))  p95=\(fmt(m.updateMs.p95))  max=\(fmt(m.updateMs.max))
      render_ms  p50=\(fmt(m.renderWallMs.p50))  p95=\(fmt(m.renderWallMs.p95))  max=\(fmt(m.renderWallMs.max))
      gpu_ms     p50=\(fmt(m.gpuMs.p50))  p95=\(fmt(m.gpuMs.p95))  max=\(fmt(m.gpuMs.max))
      peak_cache nodes=\(m.peakCachedNodes)  bytes=\(String(format: "%.1f", mb)) MB
    """
}

// MARK: - Main

@main
enum AtlasProofMain {
    static func main() throws {
        // note: initialize AppKit in headless/prohibited mode so NSFont/NSImage/SceneKit work without touching any screen or stealing focus
        let app = NSApplication.shared
        app.setActivationPolicy(.prohibited)

        let cfg = Config.parse(CommandLine.arguments)
        let outURL = URL(fileURLWithPath: cfg.outDir, isDirectory: true)
        try FileManager.default.createDirectory(at: outURL, withIntermediateDirectories: true)

        let viewport = CGSize(width: cfg.viewportWidth, height: cfg.viewportHeight)
        let metal = OffscreenMetalRenderer(
            pixelWidth: cfg.viewportWidth * cfg.backingScale,
            pixelHeight: cfg.viewportHeight * cfg.backingScale
        )

        let decodeStart = nowMs()
        let indexData: Data
        do {
            indexData = try Data(contentsOf: URL(fileURLWithPath: cfg.indexPath))
        } catch {
            fail("Cannot read index at \(cfg.indexPath): \(error.localizedDescription)")
        }
        let index: AtlasIndex
        do {
            index = try JSONDecoder().decode(AtlasIndex.self, from: indexData)
        } catch {
            fail("Cannot decode index JSON: \(error.localizedDescription)")
        }
        let decodeMs = nowMs() - decodeStart

        let initStart = nowMs()
        let primaryScene = AtlasScene(index: index)
        let coldSceneInitMs = nowMs() - initStart

        let (fitCenter, fitScale) = primaryScene.initialCamera(viewport: viewport)
        guard let anchorPos = primaryScene.position(of: cfg.anchorSymbol) else {
            fail("Anchor symbol '\(cfg.anchorSymbol)' not found in AtlasScene")
        }

        // Helper to measure a static viewpoint: cold on a brand-new AtlasScene + SCNRenderer, then warm after N warmup frames.
        func runShot(name: String, fileName: String, center: CGPoint, scale: CGFloat) -> ShotReport {
            let coldScene = AtlasScene(index: index)
            let coldRenderer = metal.makeSCNRenderer(for: coldScene)
            let cold = metal.renderFrame(
                atlasScene: coldScene,
                scnRenderer: coldRenderer,
                center: center,
                scale: scale,
                viewport: viewport
            )

            for _ in 0..<cfg.warmupFrames {
                _ = metal.renderFrame(
                    atlasScene: coldScene,
                    scnRenderer: coldRenderer,
                    center: center,
                    scale: scale,
                    viewport: viewport
                )
            }
            let warm = metal.renderFrame(
                atlasScene: coldScene,
                scnRenderer: coldRenderer,
                center: center,
                scale: scale,
                viewport: viewport
            )
            metal.saveColorTexturePNG(to: outURL.appendingPathComponent(fileName))
            return ShotReport(
                name: name,
                imageFile: fileName,
                centerX: Double(center.x),
                centerY: Double(center.y),
                scale: Double(scale),
                cold: cold,
                warm: warm
            )
        }

        let shots: [ShotReport] = [
            runShot(name: "fit", fileName: "01-fit.png", center: fitCenter, scale: fitScale),
            runShot(name: "mid", fileName: "02-mid.png", center: anchorPos, scale: CGFloat(cfg.midScale)),
            runShot(name: "close", fileName: "03-close.png", center: anchorPos, scale: CGFloat(cfg.closeScale)),
        ]

        // Helper to run a timed motion sequence on a fresh scene with explicit warmup.
        func runMotion(
            name: String,
            description: String,
            warmupPose: (CGPoint, CGFloat),
            frames: [(CGPoint, CGFloat)],
            endImageFile: String?
        ) -> MotionReport {
            let motionScene = AtlasScene(index: index)
            let motionRenderer = metal.makeSCNRenderer(for: motionScene)

            for _ in 0..<cfg.warmupFrames {
                _ = metal.renderFrame(
                    atlasScene: motionScene,
                    scnRenderer: motionRenderer,
                    center: warmupPose.0,
                    scale: warmupPose.1,
                    viewport: viewport
                )
            }

            var timings: [FrameTiming] = []
            timings.reserveCapacity(frames.count)
            var peakNodes = 0
            var peakBytes = 0

            for (center, scale) in frames {
                let t = metal.renderFrame(
                    atlasScene: motionScene,
                    scnRenderer: motionRenderer,
                    center: center,
                    scale: scale,
                    viewport: viewport
                )
                timings.append(t)
                peakNodes = max(peakNodes, t.cachedNodes)
                peakBytes = max(peakBytes, t.cachedBytes)
            }

            if let endFile = endImageFile {
                metal.saveColorTexturePNG(to: outURL.appendingPathComponent(endFile))
            }

            return MotionReport(
                name: name,
                description: description,
                warmupFrames: cfg.warmupFrames,
                measuredFrames: frames.count,
                updateMs: DistStats.from(timings.map(\.updateMs)),
                renderWallMs: DistStats.from(timings.map(\.renderWallMs)),
                gpuMs: DistStats.from(timings.map(\.gpuMs)),
                totalFrameMs: DistStats.from(timings.map(\.totalFrameMs)),
                peakCachedNodes: peakNodes,
                peakCachedBytes: peakBytes,
                endImageFile: endImageFile
            )
        }

        func interpolatePath(_ waypoints: [CGPoint], count: Int) -> [CGPoint] {
            guard waypoints.count >= 2, count > 1 else {
                return Array(repeating: waypoints.first ?? anchorPos, count: max(1, count))
            }
            let segments = waypoints.count - 1
            return (0..<count).map { i in
                let u = Double(i) / Double(count - 1) * Double(segments)
                let seg = min(segments - 1, Int(floor(u)))
                let frac = CGFloat(u - Double(seg))
                let a = waypoints[seg]
                let b = waypoints[seg + 1]
                return CGPoint(x: a.x + (b.x - a.x) * frac, y: a.y + (b.y - a.y) * frac)
            }
        }

        // 1) Deep pan at close/source scale (1.0): scroll continuously across dense symbols inside apps/engine/src/index.ts.
        let closeWaypointIds = [
            "apps/engine/src/index.ts#Engine.alarmRunner",
            cfg.anchorSymbol,
            "apps/engine/src/index.ts#Engine.adminStepConcurrencyState",
        ]
        let closeWaypoints: [CGPoint] = closeWaypointIds.compactMap { primaryScene.position(of: $0) }
        let panCloseCenters = closeWaypoints.count >= 2
            ? interpolatePath(closeWaypoints, count: cfg.panCloseFrames)
            : (1...cfg.panCloseFrames).map { step in
                CGPoint(x: anchorPos.x, y: anchorPos.y - 8000.0 * CGFloat(step) / CGFloat(cfg.panCloseFrames))
            }
        let panCloseFrames: [(CGPoint, CGFloat)] = panCloseCenters.map { ($0, CGFloat(cfg.closeScale)) }
        let deepPanClose = runMotion(
            name: "deep_pan_close",
            description: "\(cfg.panCloseFrames)-frame continuous pan at scale \(cfg.closeScale) across real Engine symbols (alarmRunner -> Engine.alarm -> adminStepConcurrencyState)",
            warmupPose: (panCloseCenters[0], CGFloat(cfg.closeScale)),
            frames: panCloseFrames,
            endImageFile: "04-pan-close-end.png"
        )

        // 2) Deep pan at mid scale (0.28): sweep across real apps/engine/src files.
        let midWaypointIds = [
            cfg.anchorSymbol,
            "apps/engine/src/regionalCron/schedule.ts#RegionalCronSchedule",
            "apps/engine/src/lib/timePriorityQueue.ts#TimePriorityQueue",
            "apps/engine/src/lib/streams.ts",
        ]
        let midWaypoints: [CGPoint] = midWaypointIds.compactMap { primaryScene.position(of: $0) }
        let panMidCenters = midWaypoints.count >= 2
            ? interpolatePath(midWaypoints, count: cfg.panMidFrames)
            : (1...cfg.panMidFrames).map { step in
                let t = CGFloat(step) / CGFloat(cfg.panMidFrames)
                return CGPoint(x: anchorPos.x + 4500.0 * t, y: anchorPos.y - 3600.0 * t)
            }
        let panMidFrames: [(CGPoint, CGFloat)] = panMidCenters.map { ($0, CGFloat(cfg.midScale)) }
        let deepPanMid = runMotion(
            name: "deep_pan_mid",
            description: "\(cfg.panMidFrames)-frame continuous pan at scale \(cfg.midScale) across real apps/engine/src files",
            warmupPose: (panMidCenters[0], CGFloat(cfg.midScale)),
            frames: panMidFrames,
            endImageFile: nil
        )

        // 3) Deep zoom sweep: exponential zoom from fit -> 1.4x at anchor -> fit, crossing all LOD bands.
        let halfZoom = max(1, cfg.zoomSweepFrames / 2)
        let maxZoomScale: CGFloat = 1.4
        let logMin = log(Double(fitScale))
        let logMax = log(Double(maxZoomScale))
        let zoomSweepFrames: [(CGPoint, CGFloat)] = (0..<cfg.zoomSweepFrames).map { idx in
            let u: Double
            if idx < halfZoom {
                u = Double(idx + 1) / Double(halfZoom)
            } else {
                u = Double(cfg.zoomSweepFrames - 1 - idx) / Double(max(1, cfg.zoomSweepFrames - halfZoom))
            }
            let scale = CGFloat(exp(logMin + (logMax - logMin) * u))
            // Smoothly converge camera center from fitCenter onto anchorPos as zoom deepens.
            let cFrac = CGFloat(min(1.0, pow(u, 0.55)))
            let cx = fitCenter.x + (anchorPos.x - fitCenter.x) * cFrac
            let cy = fitCenter.y + (anchorPos.y - fitCenter.y) * cFrac
            return (CGPoint(x: cx, y: cy), scale)
        }
        let deepZoomSweep = runMotion(
            name: "deep_zoom_sweep",
            description: "60-frame exponential zoom fit -> 1.4x (anchored on \(cfg.anchorSymbol)) -> fit across all LOD thresholds",
            warmupPose: (fitCenter, fitScale),
            frames: zoomSweepFrames,
            endImageFile: nil
        )

        let motions = [deepPanClose, deepPanMid, deepZoomSweep]

        let report = ProofReport(
            label: cfg.sourceLabel,
            timestampISO8601: ISO8601DateFormatter().string(from: Date()),
            gpuName: metal.device.name,
            indexPath: cfg.indexPath,
            fileCount: index.files.count,
            callCount: index.calls.count,
            anchorSymbol: cfg.anchorSymbol,
            anchorWorldX: Double(anchorPos.x),
            anchorWorldY: Double(anchorPos.y),
            viewportPoints: [cfg.viewportWidth, cfg.viewportHeight],
            backingScale: cfg.backingScale,
            pixelSize: [metal.pixelWidth, metal.pixelHeight],
            msaaSampleCount: metal.sampleCount,
            definitions: [
                "cold": "First rendered frame on a freshly initialized AtlasScene (empty texture/node cache) and fresh SCNRenderer.",
                "warmup": "\(cfg.warmupFrames) untimed frames rendered at the starting viewpoint immediately before measuring warm shot or motion sequence.",
                "updateMs": "CPU wall time spent inside AtlasScene.update(center:scale:viewport:graph:).",
                "renderWallMs": "CPU wall time from Metal command buffer creation through SCNRenderer.render + commit + waitUntilCompleted().",
                "gpuMs": "Actual Metal GPU execution time from MTLCommandBuffer (gpuEndTime - gpuStartTime) * 1000.",
                "totalFrameMs": "End-to-end live frame wall time (updateMs + renderWallMs).",
            ],
            decodeMs: decodeMs,
            coldSceneInitMs: coldSceneInitMs,
            shots: shots,
            motions: motions
        )

        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        let jsonData = try encoder.encode(report)
        try jsonData.write(to: outURL.appendingPathComponent("metrics.json"))

        var lines: [String] = []
        lines.append("Atlas Proof Harness (\(cfg.sourceLabel))")
        lines.append("GPU: \(metal.device.name) | Viewport: \(cfg.viewportWidth)x\(cfg.viewportHeight) @\(cfg.backingScale)x (\(metal.pixelWidth)x\(metal.pixelHeight) px, \(metal.sampleCount)x MSAA)")
        lines.append("Index: \(cfg.indexPath) (\(index.files.count) files, \(index.calls.count) calls)")
        lines.append("Anchor: \(cfg.anchorSymbol) @ (\(fmt(Double(anchorPos.x))), \(fmt(Double(anchorPos.y))))")
        lines.append("Decode: \(fmt(decodeMs)) ms | Cold Scene Init: \(fmt(coldSceneInitMs)) ms")
        lines.append("")
        lines.append("Static Shots (cold = fresh scene 1st frame, warm = after \(cfg.warmupFrames) warmup frames):")
        for s in shots {
            lines.append("  \(s.name) (\(s.imageFile), scale=\(String(format: "%.4f", s.scale))):")
            lines.append("    cold: total=\(fmt(s.cold.totalFrameMs)) ms (update=\(fmt(s.cold.updateMs)), render=\(fmt(s.cold.renderWallMs)), gpu=\(fmt(s.cold.gpuMs))) nodes=\(s.cold.cachedNodes)")
            lines.append("    warm: total=\(fmt(s.warm.totalFrameMs)) ms (update=\(fmt(s.warm.updateMs)), render=\(fmt(s.warm.renderWallMs)), gpu=\(fmt(s.warm.gpuMs))) nodes=\(s.warm.cachedNodes)")
        }
        lines.append("")
        lines.append("Timed Motion:")
        for m in motions {
            lines.append(formatMotionSummary(m))
        }

        let summaryText = lines.joined(separator: "\n") + "\n"
        try summaryText.write(to: outURL.appendingPathComponent("summary.txt"), atomically: true, encoding: .utf8)
        print(summaryText, terminator: "")
    }
}
