import AppKit
import SceneKit
import Testing
@testable import Atlas

@Suite("Atlas Integration & Regression Tests")
struct AtlasRegressionTests {
    private func makeSampleIndex() -> AtlasIndex {
        AtlasIndex(
            files: [
                AtlasFile(
                    path: "src/alpha.ts",
                    lines: [
                        "export function caller() {",
                        "  return mid();",
                        "}",
                        "export function mid() {",
                        "  return callee();",
                        "}",
                        "export function callee() {",
                        "  return grandCallee();",
                        "}",
                        "export function grandCallee() {",
                        "  return 42;",
                        "}",
                        "export function isolated() {",
                        "  return 0;",
                        "}",
                    ],
                    symbols: [
                        AtlasSymbol(id: "src/alpha.ts::caller", name: "caller", kind: "function", startLine: 1, endLine: 3),
                        AtlasSymbol(id: "src/alpha.ts::mid", name: "mid", kind: "function", startLine: 4, endLine: 6),
                        AtlasSymbol(id: "src/alpha.ts::callee", name: "callee", kind: "function", startLine: 7, endLine: 9),
                        AtlasSymbol(id: "src/alpha.ts::grandCallee", name: "grandCallee", kind: "function", startLine: 10, endLine: 12),
                        AtlasSymbol(id: "src/alpha.ts::isolated", name: "isolated", kind: "function", startLine: 13, endLine: 15),
                    ]
                )
            ],
            calls: [
                AtlasCall(from: "src/alpha.ts::caller", to: "src/alpha.ts::mid", file: "src/alpha.ts", line: 2, column: 9, endColumn: 12),
                AtlasCall(from: "src/alpha.ts::mid", to: "src/alpha.ts::callee", file: "src/alpha.ts", line: 5, column: 9, endColumn: 15),
                AtlasCall(from: "src/alpha.ts::callee", to: "src/alpha.ts::grandCallee", file: "src/alpha.ts", line: 8, column: 9, endColumn: 20),
            ]
        )
    }

    @Test("Actual SCNView.projectPoint matches Viewer 1:1 screen/world mapping")
    @MainActor
    func actualSCNViewProjectPointMatchesViewerMapping() {
        let index = makeSampleIndex()
        let atlasScene = AtlasScene(index: index)

        let cases: [(CGSize, CGPoint, CGFloat, String?)] = [
            (CGSize(width: 1180, height: 780), CGPoint(x: 120, y: -250), 1.0, nil),
            (CGSize(width: 1180, height: 780), CGPoint(x: -300, y: 400), 0.35, nil),
            (CGSize(width: 600, height: 900), CGPoint(x: 50, y: -80), 1.5, "src/alpha.ts::mid"),
            (CGSize(width: 1600, height: 500), CGPoint(x: 0, y: 0), 0.12, nil),
        ]

        for (viewport, center, scale, graphSymbol) in cases {
            let scnView = SCNView(frame: NSRect(origin: .zero, size: viewport))
            scnView.scene = atlasScene.scene
            atlasScene.update(center: center, scale: scale, viewport: viewport, graphSymbol: graphSymbol)

            let offsets: [CGPoint] = [
                CGPoint(x: 0, y: 0),
                CGPoint(x: 100, y: 0),
                CGPoint(x: 0, y: 100),
                CGPoint(x: -140, y: 85),
                CGPoint(x: 210, y: -130),
            ]

            for d in offsets {
                let wx = center.x + d.x
                let wy = center.y + d.y
                let projected = scnView.projectPoint(SCNVector3(Double(wx), Double(wy), 0.0))

                let expectedX = viewport.width * 0.5 + d.x * scale
                let expectedY = viewport.height * 0.5 + d.y * scale

                #expect(
                    abs(Double(projected.x) - Double(expectedX)) < 0.5,
                    "X mismatch for viewport=\(viewport) scale=\(scale) offset=\(d): got \(projected.x) expected \(expectedX)"
                )
                #expect(
                    abs(Double(projected.y) - Double(expectedY)) < 0.5,
                    "Y mismatch for viewport=\(viewport) scale=\(scale) offset=\(d): got \(projected.y) expected \(expectedY)"
                )
            }
        }

        // Also verify round-trip through an actual laid-out Viewer instance
        let viewer = Viewer(index: index)
        viewer.frame = NSRect(x: 0, y: 0, width: 1180, height: 780)
        viewer.layoutSubtreeIfNeeded()
        let symPos = atlasScene.position(of: "src/alpha.ts::callee")!
        let projected = viewer.scnView.projectPoint(SCNVector3(Double(symPos.x), Double(symPos.y), 0.0))
        let unmapped = viewer.screenToWorld(CGPoint(x: CGFloat(projected.x), y: CGFloat(projected.y)))
        #expect(abs(unmapped.x - symPos.x) < 0.5)
        #expect(abs(unmapped.y - symPos.y) < 0.5)
    }

    @Test("Texture cache stays within byte budget under source panning")
    @MainActor
    func textureCacheRespectsByteBudget() {
        let codeLine = String(repeating: "const value = compute(a, b); ", count: 3)
        let lines = Array(repeating: codeLine, count: 260)
        let files = (0..<24).map { i in
            AtlasFile(
                path: "pkg\(i / 4)/file\(i).ts",
                lines: lines,
                symbols: [
                    AtlasSymbol(id: "pkg\(i / 4)/file\(i).ts::fn", name: "fn\(i)", kind: "function", startLine: 1, endLine: 20)
                ]
            )
        }
        let scene = AtlasScene(index: AtlasIndex(files: files, calls: []))
        let viewport = CGSize(width: 900, height: 600)

        for file in files {
            guard let pos = scene.position(of: file.path) else { continue }
            scene.update(center: pos, scale: 1.0, viewport: viewport)
        }

        // Byte cap is 128 MB plus any currently active frame textures (a 900x600 viewport has only a few chunks)
        let maxExpectedBytes = 192 * 1024 * 1024
        #expect(scene.cachedTextureBytes <= maxExpectedBytes, "Cache grew to \(scene.cachedTextureBytes) bytes")
        #expect(scene.cachedNodeCount <= 360)
    }

    @Test("SpatialGrid handles huge/extreme viewports and non-finite queries without crashing")
    @MainActor
    func spatialGridHandlesHugeViewports() {
        let scene = AtlasScene(index: makeSampleIndex())

        // Extreme zoom-out & huge viewport (would overflow or iterate millions of cells if unclamped)
        scene.update(center: .zero, scale: 1e-4, viewport: CGSize(width: 100_000, height: 100_000))
        scene.update(center: CGPoint(x: 1e9, y: -1e9), scale: 1e-4, viewport: CGSize(width: 100_000, height: 100_000))
        scene.update(center: .zero, scale: 1e-4, viewport: CGSize(width: 100_000, height: 100_000), graphSymbol: "src/alpha.ts::mid")

        // Non-finite and far-away hit test points return nil cleanly
        #expect(scene.target(at: CGPoint(x: CGFloat.nan, y: 0)) == nil)
        #expect(scene.target(at: CGPoint(x: CGFloat.infinity, y: -CGFloat.infinity), graphSymbol: "src/alpha.ts::mid") == nil)
        #expect(scene.target(at: CGPoint(x: 1e12, y: 1e12)) == nil)
    }

    @Test("Tall files and wide directories keep readable label texture resolution")
    @MainActor
    func labelReadabilityForTallFilesAndWideDirectories() {
        let tallLines = (1...1200).map { "function line\($0)() { return \($0); }" }
        let wideLine = String(repeating: "x", count: 100)
        var files: [AtlasFile] = [
            AtlasFile(
                path: "dirA/tall.ts",
                lines: tallLines,
                symbols: [
                    AtlasSymbol(id: "dirA/tall.ts::topFn", name: "topFn", kind: "function", startLine: 1, endLine: 40),
                    AtlasSymbol(id: "dirA/tall.ts::midFn", name: "midFn", kind: "function", startLine: 500, endLine: 560),
                ]
            )
        ]
        // Add several wide files in dirA plus a second directory so directory banners are shown
        for i in 0..<5 {
            files.append(AtlasFile(path: "dirA/wide\(i).ts", lines: [wideLine, wideLine], symbols: []))
        }
        files.append(AtlasFile(path: "dirB/other.ts", lines: ["export const ok = true;"], symbols: []))

        let scene = AtlasScene(index: AtlasIndex(files: files, calls: []))
        let topSymPos = scene.position(of: "dirA/tall.ts::topFn")!

        scene.update(center: topSymPos, scale: 0.30, viewport: CGSize(width: 1180, height: 780))
        let labels = scene.scene.rootNode.childNode(withName: "mapLabelsRoot", recursively: true)!
        var texturedSizes: [(Int, Int)] = []
        for child in labels.childNodes {
            guard let contents = child.geometry?.firstMaterial?.diffuse.contents else { continue }
            let cf = contents as AnyObject
            guard CFGetTypeID(cf) == CGImage.typeID else { continue }
            let img = unsafeDowncast(cf, to: CGImage.self)
            texturedSizes.append((img.width, img.height))
        }
        #expect(!texturedSizes.isEmpty)
        for (w, h) in texturedSizes {
            #expect(w >= 32)
            #expect(h >= 24, "Label texture is too short for Retina text (\(w)x\(h))")
        }
    }

    @Test("Contextual symbol graph shows only incoming and outgoing neighbors, opens source on node click, and Back restores exact neighborhood")
    @MainActor
    func contextualSymbolGraphAndBackNavigation() {
        let index = makeSampleIndex()
        let refScene = AtlasScene(index: index)

        // Verify neighborhood contains ONLY focus + direct incoming + direct outgoing (no 2-hop or isolated nodes)
        let neighborhood = refScene.symbolNeighborhood(for: "src/alpha.ts::mid")!
        let nodeIDs = Set(neighborhood.nodes.map(\.id))
        #expect(nodeIDs == ["src/alpha.ts::caller", "src/alpha.ts::mid", "src/alpha.ts::callee"])
        #expect(!nodeIDs.contains("src/alpha.ts::grandCallee"))
        #expect(!nodeIDs.contains("src/alpha.ts::isolated"))
        #expect(neighborhood.edges.count == 2)
        #expect(refScene.position(of: "src/alpha.ts::isolated", graphSymbol: "src/alpha.ts::mid") == nil)

        // Viewer starts in Code Atlas with no global graph state
        let viewer = Viewer(index: index)
        viewer.frame = NSRect(x: 0, y: 0, width: 1180, height: 780)
        viewer.layoutSubtreeIfNeeded()
        #expect(viewer.focusedGraphSymbol == nil)
        #expect(viewer.isShowingSymbolGraph == false)

        let initialAtlasCenter = viewer.currentCenter
        let initialAtlasScale = viewer.currentScale

        // Click symbol `mid` (at its top declaration line, not on a call site) to open its contextual graph
        let midPos = refScene.position(of: "src/alpha.ts::mid")!
        let midDeclWorld = CGPoint(x: midPos.x, y: midPos.y + 12)
        let projectedMid = viewer.scnView.projectPoint(SCNVector3(Double(midDeclWorld.x), Double(midDeclWorld.y), 0.0))
        viewer.handleClick(at: CGPoint(x: CGFloat(projectedMid.x), y: CGFloat(projectedMid.y)))

        #expect(viewer.focusedGraphSymbol == "src/alpha.ts::mid")
        #expect(viewer.isShowingSymbolGraph == true)
        let savedGraphCenter = viewer.currentCenter
        let savedGraphScale = viewer.currentScale

        // Click outgoing neighbor `callee` in the contextual graph -> opens `callee` in source at reading scale
        let expectedSourcePos = refScene.position(of: "src/alpha.ts::callee")!
        let calleeGraphPos = refScene.position(of: "src/alpha.ts::callee", graphSymbol: "src/alpha.ts::mid")!
        let projectedCallee = viewer.scnView.projectPoint(SCNVector3(Double(calleeGraphPos.x), Double(calleeGraphPos.y), 0.0))
        viewer.handleClick(at: CGPoint(x: CGFloat(projectedCallee.x), y: CGFloat(projectedCallee.y)))

        #expect(viewer.focusedGraphSymbol == nil, "Clicking a graph node should open source in Code Atlas")
        #expect(abs(viewer.currentScale - 1.0) < 0.01, "Should zoom to reading scale (1.0)")
        #expect(abs(viewer.currentCenter.x - expectedSourcePos.x) < 1.0)
        #expect(abs(viewer.currentCenter.y - expectedSourcePos.y) < 1.0)

        // Jump back restores the EXACT contextual neighborhood & camera state
        viewer.jumpBack()
        #expect(viewer.focusedGraphSymbol == "src/alpha.ts::mid")
        #expect(abs(viewer.currentCenter.x - savedGraphCenter.x) < 0.5)
        #expect(abs(viewer.currentCenter.y - savedGraphCenter.y) < 0.5)
        #expect(abs(viewer.currentScale - savedGraphScale) < 1e-4)

        // Jump forward returns to `callee` in Code Atlas
        viewer.jumpForward()
        #expect(viewer.focusedGraphSymbol == nil)
        #expect(abs(viewer.currentCenter.x - expectedSourcePos.x) < 1.0)
        #expect(abs(viewer.currentCenter.y - expectedSourcePos.y) < 1.0)

        // Jump back twice returns to the original Code Atlas view
        viewer.jumpBack()
        #expect(viewer.focusedGraphSymbol == "src/alpha.ts::mid")
        viewer.jumpBack()
        #expect(viewer.focusedGraphSymbol == nil)
        #expect(abs(viewer.currentCenter.x - initialAtlasCenter.x) < 0.5)
        #expect(abs(viewer.currentCenter.y - initialAtlasCenter.y) < 0.5)
        #expect(abs(viewer.currentScale - initialAtlasScale) < 1e-4)
    }

    @Test("Direct call-site click in source jumps to target without opening graph")
    @MainActor
    func callSiteClickJumpsDirectlyToTargetNotGraph() {
        let index = makeSampleIndex()
        let refScene = AtlasScene(index: index)
        let viewer = Viewer(index: index)
        viewer.frame = NSRect(x: 0, y: 0, width: 1180, height: 780)
        viewer.layoutSubtreeIfNeeded()

        // Find the exact call-site world point for `mid()` inside `caller` (line 2, col 9..12)
        let callerPos = refScene.position(of: "src/alpha.ts::caller")!
        refScene.update(center: callerPos, scale: 1.0, viewport: CGSize(width: 1180, height: 780))

        // Scan across line 2 of `caller` to locate the callSite hit target
        var callWorldPoint: CGPoint?
        for dx in stride(from: CGFloat(-220), through: CGFloat(220), by: 4) {
            let pt = CGPoint(x: callerPos.x + dx, y: callerPos.y)
            if refScene.hitTarget(at: pt) == .callSite(targetID: "src/alpha.ts::mid") {
                callWorldPoint = pt
                break
            }
        }
        #expect(callWorldPoint != nil, "Expected call-site hit target inside caller()")
        guard let callPt = callWorldPoint else { return }

        // Ensure viewer is in Source LOD so call-site hit testing is active
        #expect(viewer.currentScale >= 0.52)
        let beforeClickCenter = viewer.currentCenter

        let projectedCall = viewer.scnView.projectPoint(SCNVector3(Double(callPt.x), Double(callPt.y), 0.0))
        viewer.handleClick(at: CGPoint(x: CGFloat(projectedCall.x), y: CGFloat(projectedCall.y)))

        // Must stay in Code Atlas (NOT open contextual symbol graph)
        #expect(viewer.focusedGraphSymbol == nil, "Clicking a source call site must navigate directly, not open graph")

        // Let the direct jump animation settle and verify we landed on `mid`'s source position
        RunLoop.main.run(until: Date().addingTimeInterval(0.45))
        let midPos = refScene.position(of: "src/alpha.ts::mid")!
        #expect(viewer.focusedGraphSymbol == nil)
        #expect(abs(viewer.currentCenter.x - midPos.x) < 1.0)
        #expect(abs(viewer.currentCenter.y - midPos.y) < 1.0)

        // Back restores pre-jump Code Atlas position
        viewer.jumpBack()
        RunLoop.main.run(until: Date().addingTimeInterval(0.45))
        #expect(viewer.focusedGraphSymbol == nil)
        #expect(abs(viewer.currentCenter.x - beforeClickCenter.x) < 1.0)
        #expect(abs(viewer.currentCenter.y - beforeClickCenter.y) < 1.0)
    }

    @Test("Rapid drag gestures coalesce into a single scene update")
    @MainActor
    func dragGesturesCoalesceSceneUpdates() {
        let index = makeSampleIndex()
        let viewer = Viewer(index: index)
        viewer.frame = NSRect(x: 0, y: 0, width: 1180, height: 780)
        viewer.layoutSubtreeIfNeeded()

        let startUpdates = viewer.sceneUpdateCount
        let startCenter = viewer.currentCenter
        let scale = viewer.currentScale

        for _ in 0..<25 {
            viewer.handleDragDelta(CGPoint(x: 2, y: -1))
        }

        // Burst did not synchronously spam 25 scene updates
        #expect(viewer.sceneUpdateCount == startUpdates)
        #expect(abs(viewer.currentCenter.x - (startCenter.x - 50 / scale)) < 0.01)
        #expect(abs(viewer.currentCenter.y - (startCenter.y + 25 / scale)) < 0.01)

        // Flushing applies all accumulated deltas in a single update
        viewer.flushPendingSceneUpdate()
        #expect(viewer.sceneUpdateCount == startUpdates + 1)
    }

    @Test("Tall symbol jump anchor lands near declaration instead of range middle")
    @MainActor
    func tallSymbolJumpAnchorNearDeclaration() {
        var lines = (1...240).map { "  const line\($0) = \($0);" }
        lines[0] = "export function tiny() {"
        lines[2] = "}"
        lines[49] = "export function huge() {"
        lines[189] = "}"

        let index = AtlasIndex(
            files: [
                AtlasFile(
                    path: "apps/engine/src/huge.ts",
                    lines: lines,
                    symbols: [
                        AtlasSymbol(id: "apps/engine/src/huge.ts#tiny", name: "tiny", kind: "function", startLine: 1, endLine: 3),
                        AtlasSymbol(id: "apps/engine/src/huge.ts#huge", name: "huge", kind: "function", startLine: 50, endLine: 190),
                    ]
                )
            ],
            calls: []
        )
        let scene = AtlasScene(index: index)
        let tinyPos = scene.position(of: "apps/engine/src/huge.ts#tiny")!
        let hugePos = scene.position(of: "apps/engine/src/huge.ts#huge")!

        // huge starts 49 lines below tiny (line 50 vs line 1); midpoint of huge (line 120) would be ~118 lines below tiny.
        // Declaration anchor + 14-line context offset puts hugePos ~62.5 lines below tinyPos (well above range middle).
        let deltaLines = (tinyPos.y - hugePos.y) / CodeLayoutMetrics.lineHeight
        #expect(deltaLines > 50 && deltaLines < 75, "Expected declaration-anchored jump (~62.5 lines below tiny), got \(deltaLines)")
    }

    @Test("MapLabelsOverlay shows sticky breadcrumb at mid and reading scales without repeated rasterization")
    @MainActor
    func stickyBreadcrumbAndZeroRepeatedRasterization() {
        let root = SCNNode()
        let fileFrame = CGRect(x: 0, y: -4000, width: 700, height: 4000)
        let symFrame = CGRect(x: 6, y: -2600, width: 688, height: 1400)
        let overlay = MapLabelsOverlay(
            parentNode: root,
            dirs: [
                MapLabelsOverlay.DirInput(index: 0, name: "apps/engine/src", fileCount: 10, symbolCount: 80, totalLines: 4000, frame: fileFrame)
            ],
            files: [
                MapLabelsOverlay.FileInput(
                    index: 0,
                    path: "apps/engine/src/index.ts",
                    fileName: "index.ts",
                    directory: "apps/engine/src",
                    lineCount: 280,
                    callCount: 12,
                    frame: fileFrame,
                    accentColor: .systemBlue,
                    symbols: [
                        MapLabelsOverlay.SymbolInput(
                            index: 0,
                            name: "Engine.alarm",
                            kind: "method",
                            startLine: 90,
                            endLine: 190,
                            frame: symFrame,
                            color: .systemTeal
                        )
                    ]
                )
            ]
        )

        let viewport = CGSize(width: 1280, height: 800)
        let center = CGPoint(x: 350, y: -1400)

        // Reading scale (1.0): sticky breadcrumb is active, symbol badges faded out
        let closeRect = CGRect(x: center.x - 640, y: center.y - 400, width: 1280, height: 800)
        overlay.update(visibleDirIndices: [0], visibleFileIndices: [0], visibleRect: closeRect, center: center, scale: 1.0, viewport: viewport, graph: false)
        #expect(overlay.lastActiveStickyCount == 1)
        #expect(overlay.lastActiveSymbolCount == 0)
        let rastersAfterFirstClose = overlay.rasterizationCount

        // Panning within the same symbol must not re-rasterize the sticky breadcrumb
        for step in 1...10 {
            let panned = CGPoint(x: center.x, y: center.y - CGFloat(step) * 20)
            let rect = CGRect(x: panned.x - 640, y: panned.y - 400, width: 1280, height: 800)
            overlay.update(visibleDirIndices: [0], visibleFileIndices: [0], visibleRect: rect, center: panned, scale: 1.0, viewport: viewport, graph: false)
        }
        #expect(overlay.rasterizationCount == rastersAfterFirstClose)

        // Mid scale (0.28): both sticky breadcrumb and declaration badge are active
        let midRect = CGRect(x: center.x - 2300, y: center.y - 1450, width: 4600, height: 2900)
        overlay.update(visibleDirIndices: [0], visibleFileIndices: [0], visibleRect: midRect, center: center, scale: 0.28, viewport: viewport, graph: false)
        #expect(overlay.lastActiveStickyCount == 1)
        #expect(overlay.lastActiveSymbolCount == 1)
    }

    @Test("Hover info reuses hitTarget for call sites, symbols, files, folders, and graph nodes")
    @MainActor
    func hoverInfoCoversAllTargetsAndViewerUpdates() {
        let index = AtlasIndex(
            files: [
                AtlasFile(
                    path: "apps/core/engine.ts",
                    lines: [
                        "export function caller() {",
                        "  return helper();",
                        "}",
                        "export function helper() {",
                        "  return 1;",
                        "}",
                    ],
                    symbols: [
                        AtlasSymbol(id: "apps/core/engine.ts#caller", name: "caller", kind: "function", startLine: 1, endLine: 3),
                        AtlasSymbol(id: "apps/core/engine.ts#helper", name: "helper", kind: "function", startLine: 4, endLine: 6),
                    ]
                ),
                AtlasFile(
                    path: "packages/util/other.ts",
                    lines: ["export const ok = true;"],
                    symbols: []
                ),
            ],
            calls: [
                AtlasCall(from: "apps/core/engine.ts#caller", to: "apps/core/engine.ts#helper", file: "apps/core/engine.ts", line: 2, column: 9, endColumn: 15)
            ]
        )

        let scene = AtlasScene(index: index)
        let viewport = CGSize(width: 1180, height: 780)
        let callerPos = scene.position(of: "apps/core/engine.ts#caller")!
        scene.update(center: callerPos, scale: 1.0, viewport: viewport)

        // 1. Call site hover
        var callWorld: CGPoint?
        for dx in stride(from: CGFloat(-180), through: CGFloat(180), by: 3) {
            let pt = CGPoint(x: callerPos.x + dx, y: callerPos.y)
            if scene.hitTarget(at: pt) == .callSite(targetID: "apps/core/engine.ts#helper") {
                callWorld = pt
                break
            }
        }
        #expect(callWorld != nil)
        if let callWorld {
            let callHover = scene.hoverInfo(at: callWorld)
            #expect(callHover?.target == .callSite(targetID: "apps/core/engine.ts#helper"))
            #expect(callHover?.name == "helper")
            #expect(callHover?.kind.contains("call") == true)
            #expect(callHover?.location == "apps/core/engine.ts:4")
            #expect(callHover?.hint.contains("jump") == true)
            #expect(callHover?.isClickable == true)
            #expect(callHover?.highlightWorldRect != nil)
        }

        // 2. Symbol hover (declaration line of caller, above call site)
        let symHover = scene.hoverInfo(at: CGPoint(x: callerPos.x, y: callerPos.y + CodeLayoutMetrics.lineHeight))
        #expect(symHover?.target == .symbol(id: "apps/core/engine.ts#caller"))
        #expect(symHover?.name == "caller")
        #expect(symHover?.kind == "function")
        #expect(symHover?.location == "apps/core/engine.ts:1–3")
        #expect(symHover?.isClickable == true)

        // 3. File hover (file without symbols)
        let otherPos = scene.position(of: "packages/util/other.ts")!
        let fileHover = scene.hoverInfo(at: otherPos)
        #expect(fileHover?.target == .file(path: "packages/util/other.ts"))
        #expect(fileHover?.name == "other.ts")
        #expect(fileHover?.kind == "file")
        #expect(fileHover?.location.contains("packages/util/other.ts") == true)
        #expect(fileHover?.isClickable == true)

        // 4. Folder region hover (inside dir header band above the file)
        let dirHover = scene.hoverInfo(at: CGPoint(x: otherPos.x, y: otherPos.y + 85))
        #expect(dirHover?.target == nil)
        #expect(dirHover?.kind == "folder")
        #expect(dirHover?.name == "packages/util")
        #expect(dirHover?.isClickable == false)

        // 5. Contextual graph node hover
        let graphHelperPos = scene.position(of: "apps/core/engine.ts#helper", graphSymbol: "apps/core/engine.ts#caller")!
        let graphHover = scene.hoverInfo(at: graphHelperPos, graphSymbol: "apps/core/engine.ts#caller")
        #expect(graphHover?.target == .graphNode(id: "apps/core/engine.ts#helper"))
        #expect(graphHover?.name == "helper")
        #expect(graphHover?.kind.contains("callee") == true)
        #expect(graphHover?.isClickable == true)

        // 6. Live Viewer hover updates & clears cleanly
        let viewer = Viewer(index: index)
        viewer.frame = NSRect(x: 0, y: 0, width: 1180, height: 780)
        viewer.layoutSubtreeIfNeeded()
        let symScreen = viewer.worldToScreen(CGPoint(x: callerPos.x, y: callerPos.y + CodeLayoutMetrics.lineHeight))
        viewer.handleHover(at: symScreen)
        #expect(viewer.currentHoverInfo?.name == "caller")
        viewer.handleDragDelta(CGPoint(x: 4, y: 0))
        #expect(viewer.currentHoverInfo == nil)
    }

    @Test("Clickable map file label works under cursor even outside the underlying file card")
    @MainActor
    func clickableMapLabelWorksOutsideUnderlyingFile() {
        // Narrow file with a long filename so its mid-zoom header label overhangs past file.frame.maxX
        let index = AtlasIndex(
            files: [
                AtlasFile(
                    path: "apps/demo/veryLongDescriptiveFileName.ts",
                    lines: ["const a = 1;", "const b = 2;", "const c = 3;", "const d = 4;"],
                    symbols: []
                )
            ],
            calls: []
        )

        let scene = AtlasScene(index: index)
        let viewport = CGSize(width: 1180, height: 780)
        let filePos = scene.position(of: "apps/demo/veryLongDescriptiveFileName.ts")!

        // Mid-scale (0.20): file is ~38pt wide on screen while its header label is ~190pt wide -> overhangs right edge
        scene.update(center: filePos, scale: 0.20, viewport: viewport)

        // Find the right edge of the file card, then probe further right inside the overhanging header label
        let hoverInside = scene.hoverInfo(at: filePos)
        guard let fileFrame = hoverInside?.highlightWorldRect else {
            Issue.record("Expected file frame from hoverInfo")
            return
        }

        let overhangPoint = CGPoint(x: fileFrame.maxX + 120, y: fileFrame.maxY - 15)
        #expect(!fileFrame.contains(overhangPoint), "Probe point must be outside the underlying file card")
        #expect(scene.hitTarget(at: overhangPoint) == .file(path: "apps/demo/veryLongDescriptiveFileName.ts"))

        let overhangHover = scene.hoverInfo(at: overhangPoint)
        #expect(overhangHover?.target == .file(path: "apps/demo/veryLongDescriptiveFileName.ts"))
        #expect(overhangHover?.isClickable == true)
    }
}
