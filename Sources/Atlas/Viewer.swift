import AppKit
import SceneKit

final class Viewer: NSView {
    private struct CameraState: Equatable {
        var center: CGPoint
        var scale: CGFloat
        var graphSymbol: String?
    }

    private struct CameraAnimation {
        let fromCenter: CGPoint
        let fromScale: CGFloat
        let toCenter: CGPoint
        let toScale: CGFloat
        let startTime: CFTimeInterval
        let duration: CFTimeInterval
    }

    private struct PendingSceneRebuild {
        let generation: UInt64
        let hiddenLayers: Set<FileLayer>
        let filteredIndex: AtlasIndex
        let scene: AtlasScene
    }

    private static let readingScale: CGFloat = 1.0
    private static let defaultMinScale: CGFloat = 0.005
    private static let maxScale: CGFloat = 8.0
    private static let minGestureUpdateInterval: CFTimeInterval = 1.0 / 120.0
    private static let busyIndicatorDelay: CFTimeInterval = 0.1
    fileprivate static let clickThreshold: CGFloat = 4.0

    private let fullIndex: AtlasIndex
    private var filteredIndex: AtlasIndex
    private let layerCounts: [FileLayer: Int]
    private var atlasScene: AtlasScene
    private let canvasView: AtlasSCNView
    private let transitionOverlay: NeighborhoodTransitionOverlay
    private let hoverInspector: HoverInspectorView
    private let emptyStateView: EmptyFilterStateView
    private let controlsPanel: ControlsPanelView

    private var hiddenLayers: Set<FileLayer> = []
    private var appliedHiddenLayers: Set<FileLayer> = []

    private let rebuildQueue = DispatchQueue(label: "com.codeatlas.filter-rebuild", qos: .userInitiated)
    private let rebuildLock = NSLock()
    private var latestRebuildGeneration: UInt64 = 0
    private var completedRebuild: PendingSceneRebuild?
    private var busyFeedbackTimer: Timer?
    private var _filterRebuildCount = 0

    private var center: CGPoint = .zero
    private var scale: CGFloat = 1.0
    private var minScale: CGFloat = Viewer.defaultMinScale
    private var graphSymbol: String?
    private var initializedCamera = false
    private var lastViewport: CGSize = .zero

    private var backStack: [CameraState] = []
    private var forwardStack: [CameraState] = []

    private var animation: CameraAnimation?
    private var animationTimer: Timer?
    private var ignoreMomentum = false

    // Gesture coalescing state
    private var needsSceneUpdate = false
    private var coalesceTimer: Timer?
    private var lastSceneUpdateTime: CFTimeInterval = 0
    private var _sceneUpdateCount = 0

    init(index: AtlasIndex) {
        self.fullIndex = index
        self.filteredIndex = index
        var counts: [FileLayer: Int] = [:]
        for file in index.files {
            counts[FileLayer.classify(file.path), default: 0] += 1
        }
        self.layerCounts = counts
        self.atlasScene = AtlasScene(index: index)
        self.canvasView = AtlasSCNView(
            frame: .zero,
            options: [SCNView.Option.preferredRenderingAPI.rawValue: SCNRenderingAPI.metal.rawValue]
        )
        self.transitionOverlay = NeighborhoodTransitionOverlay(frame: .zero)
        self.hoverInspector = HoverInspectorView(frame: .zero)
        self.emptyStateView = EmptyFilterStateView(frame: .zero)
        self.controlsPanel = ControlsPanelView(frame: .zero)

        super.init(frame: .zero)

        setupCanvas()
        setupControls()
        updateEmptyState()
        updateHUD()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    deinit {
        animationTimer?.invalidate()
        coalesceTimer?.invalidate()
        busyFeedbackTimer?.invalidate()
        transitionOverlay.cancel()
    }

    override var acceptsFirstResponder: Bool { true }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        window?.makeFirstResponder(self)
    }

    override func layout() {
        super.layout()
        let size = bounds.size
        guard size.width > 0, size.height > 0 else { return }

        if !initializedCamera {
            initializedCamera = true
            lastViewport = size
            let (initialCenter, initialScale) = atlasScene.initialCamera(graphSymbol: graphSymbol, viewport: size)
            minScale = min(Self.defaultMinScale, initialScale * 0.5)
            center = initialCenter
            scale = clampScale(initialScale)
            applySceneUpdate()
        } else if size != lastViewport {
            lastViewport = size
            transitionOverlay.cancel()
            applySceneUpdate()
        }
    }

    var scnView: SCNView { canvasView }
    var currentCenter: CGPoint { center }
    var currentScale: CGFloat { scale }
    var focusedGraphSymbol: String? { graphSymbol }
    var isShowingSymbolGraph: Bool { graphSymbol != nil }
    var sceneUpdateCount: Int { _sceneUpdateCount }
    var currentHoverInfo: AtlasHoverInfo? { hoverInspector.currentInfo }
    var reduceMotionOverride: Bool?
    var isTransitionActive: Bool { transitionOverlay.isActive }
    var activeTransitionDirection: NeighborhoodTransitionDirection? { transitionOverlay.currentDirection }
    var activeTransitionItemCount: Int { transitionOverlay.itemCount }
    var transitionOverlayView: NeighborhoodTransitionOverlay { transitionOverlay }
    var controlsPanelView: ControlsPanelView { controlsPanel }
    var emptyFilterStateView: EmptyFilterStateView { emptyStateView }
    var currentHiddenLayers: Set<FileLayer> { hiddenLayers }
    var visibleFileCount: Int { filteredIndex.files.count }
    var fileCountsByLayer: [FileLayer: Int] { layerCounts }
    var isControlsPanelExpanded: Bool { controlsPanel.isExpanded }
    var isShowingEmptyFilterState: Bool { !emptyStateView.isHidden }
    var isBusyRebuildingFilter: Bool { controlsPanel.isBusy }
    var filterRebuildCount: Int { _filterRebuildCount }
    var canJumpBack: Bool { !backStack.isEmpty }
    var canJumpForward: Bool { !forwardStack.isEmpty }

    func setControlsPanelExpanded(_ expanded: Bool) {
        controlsPanel.setExpanded(expanded)
    }

    func setLayer(_ layer: FileLayer, visible: Bool) {
        var next = hiddenLayers
        if visible {
            next.remove(layer)
        } else {
            next.insert(layer)
        }
        setHiddenLayers(next)
    }

    func showAllLayers() {
        setHiddenLayers([])
    }

    func setHiddenLayers(_ newHidden: Set<FileLayer>) {
        hiddenLayers = newHidden
        controlsPanel.updateLayers(counts: layerCounts, hidden: hiddenLayers)

        rebuildLock.lock()
        latestRebuildGeneration &+= 1
        let gen = latestRebuildGeneration
        completedRebuild = nil
        rebuildLock.unlock()

        if newHidden == appliedHiddenLayers {
            cancelBusyFeedback()
            return
        }

        scheduleBusyFeedback(for: gen)

        let sourceIndex = fullIndex
        rebuildQueue.async { [weak self] in
            guard let self else { return }
            if !self.isCurrentRebuildGeneration(gen) { return }
            let filtered = sourceIndex.filtered(hiding: newHidden)
            if !self.isCurrentRebuildGeneration(gen) { return }
            let newScene = AtlasScene(index: filtered)

            self.rebuildLock.lock()
            let stillCurrent = (gen == self.latestRebuildGeneration)
            if stillCurrent {
                self.completedRebuild = PendingSceneRebuild(
                    generation: gen,
                    hiddenLayers: newHidden,
                    filteredIndex: filtered,
                    scene: newScene
                )
            }
            self.rebuildLock.unlock()

            if stillCurrent {
                DispatchQueue.main.async { [weak self] in
                    self?.applyCompletedRebuildIfNeeded()
                }
            }
        }
    }

    func flushPendingFilterRebuild() {
        rebuildQueue.sync {}
        applyCompletedRebuildIfNeeded()
    }

    func cancelTransition() {
        transitionOverlay.cancel()
    }

    func setTransitionProgressForTesting(_ progress: CGFloat) {
        transitionOverlay.setProgressForTesting(progress)
    }

    // MARK: - Setup

    private func setupCanvas() {
        canvasView.translatesAutoresizingMaskIntoConstraints = false
        canvasView.scene = atlasScene.scene
        canvasView.pointOfView = atlasScene.scene.rootNode.childNode(withName: "camera", recursively: false)
        canvasView.allowsCameraControl = false
        canvasView.antialiasingMode = .multisampling4X
        canvasView.rendersContinuously = false
        canvasView.owner = self

        addSubview(canvasView)
        transitionOverlay.translatesAutoresizingMaskIntoConstraints = false
        addSubview(transitionOverlay)
        hoverInspector.translatesAutoresizingMaskIntoConstraints = false
        addSubview(hoverInspector)
        NSLayoutConstraint.activate([
            canvasView.leadingAnchor.constraint(equalTo: leadingAnchor),
            canvasView.trailingAnchor.constraint(equalTo: trailingAnchor),
            canvasView.topAnchor.constraint(equalTo: topAnchor),
            canvasView.bottomAnchor.constraint(equalTo: bottomAnchor),

            transitionOverlay.leadingAnchor.constraint(equalTo: leadingAnchor),
            transitionOverlay.trailingAnchor.constraint(equalTo: trailingAnchor),
            transitionOverlay.topAnchor.constraint(equalTo: topAnchor),
            transitionOverlay.bottomAnchor.constraint(equalTo: bottomAnchor),

            hoverInspector.leadingAnchor.constraint(equalTo: leadingAnchor),
            hoverInspector.trailingAnchor.constraint(equalTo: trailingAnchor),
            hoverInspector.topAnchor.constraint(equalTo: topAnchor),
            hoverInspector.bottomAnchor.constraint(equalTo: bottomAnchor),
        ])
    }

    private func setupControls() {
        emptyStateView.translatesAutoresizingMaskIntoConstraints = false
        emptyStateView.onShowAllLayers = { [weak self] in
            self?.showAllLayers()
            self?.window?.makeFirstResponder(self)
        }
        addSubview(emptyStateView)

        controlsPanel.translatesAutoresizingMaskIntoConstraints = false
        controlsPanel.onJumpBack = { [weak self] in self?.jumpBackAction() }
        controlsPanel.onJumpForward = { [weak self] in self?.jumpForwardAction() }
        controlsPanel.onExitGraph = { [weak self] in self?.exitGraphAction() }
        controlsPanel.onZoomOut = { [weak self] in self?.zoomOutAction() }
        controlsPanel.onZoomReset = { [weak self] in self?.resetViewAction() }
        controlsPanel.onZoomIn = { [weak self] in self?.zoomInAction() }
        controlsPanel.onToggleLayer = { [weak self] layer, visible in
            self?.setLayer(layer, visible: visible)
            self?.window?.makeFirstResponder(self)
        }
        controlsPanel.onShowAllLayers = { [weak self] in
            self?.showAllLayers()
            self?.window?.makeFirstResponder(self)
        }
        controlsPanel.onExpandedChanged = { [weak self] _ in
            self?.hoverInspector.clear()
            self?.window?.makeFirstResponder(self)
        }
        controlsPanel.updateLayers(counts: layerCounts, hidden: hiddenLayers)
        addSubview(controlsPanel)

        NSLayoutConstraint.activate([
            emptyStateView.centerXAnchor.constraint(equalTo: centerXAnchor),
            emptyStateView.centerYAnchor.constraint(equalTo: centerYAnchor),

            controlsPanel.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 12),
            controlsPanel.topAnchor.constraint(equalTo: topAnchor, constant: 12),
        ])
    }

    // MARK: - Filter Rebuild Lifecycle

    private func isCurrentRebuildGeneration(_ gen: UInt64) -> Bool {
        rebuildLock.lock()
        let matches = (gen == latestRebuildGeneration)
        rebuildLock.unlock()
        return matches
    }

    private func scheduleBusyFeedback(for generation: UInt64) {
        busyFeedbackTimer?.invalidate()
        let timer = Timer(timeInterval: Self.busyIndicatorDelay, repeats: false) { [weak self] _ in
            guard let self, self.isCurrentRebuildGeneration(generation), self.hiddenLayers != self.appliedHiddenLayers else {
                return
            }
            self.controlsPanel.setBusy(true)
        }
        RunLoop.main.add(timer, forMode: .common)
        busyFeedbackTimer = timer
    }

    private func cancelBusyFeedback() {
        busyFeedbackTimer?.invalidate()
        busyFeedbackTimer = nil
        controlsPanel.setBusy(false)
    }

    private func applyCompletedRebuildIfNeeded() {
        rebuildLock.lock()
        let pending = completedRebuild
        let currentGen = latestRebuildGeneration
        if pending?.generation == currentGen {
            completedRebuild = nil
        }
        rebuildLock.unlock()

        guard let pending, pending.generation == currentGen else { return }

        cancelBusyFeedback()
        coalesceTimer?.invalidate()
        coalesceTimer = nil
        needsSceneUpdate = false
        stopAnimation()
        ignoreMomentum = true
        hoverInspector.clear()
        transitionOverlay.cancel()
        backStack.removeAll()
        forwardStack.removeAll()

        filteredIndex = pending.filteredIndex
        appliedHiddenLayers = pending.hiddenLayers
        atlasScene = pending.scene
        _filterRebuildCount += 1

        if let sym = graphSymbol,
           filteredIndex.files.isEmpty || atlasScene.symbolNeighborhood(for: sym) == nil {
            graphSymbol = nil
        }

        canvasView.scene = atlasScene.scene
        canvasView.pointOfView = atlasScene.scene.rootNode.childNode(withName: "camera", recursively: false)
        updateEmptyState()

        if bounds.size.width > 0, bounds.size.height > 0 {
            initializedCamera = true
            lastViewport = bounds.size
            let (initialCenter, initialScale) = atlasScene.initialCamera(graphSymbol: graphSymbol, viewport: bounds.size)
            minScale = min(Self.defaultMinScale, initialScale * 0.5)
            center = initialCenter
            scale = clampScale(initialScale)
            applySceneUpdate()
        } else {
            initializedCamera = false
            updateHUD()
        }
    }

    private func updateEmptyState() {
        let isEmpty = filteredIndex.files.isEmpty
        emptyStateView.update(hiddenFileCount: fullIndex.files.count)
        emptyStateView.isHidden = !isEmpty
    }

    // MARK: - Scene & HUD Sync (Coalesced for Gestures)

    private func scheduleCoalescedSceneUpdate() {
        needsSceneUpdate = true
        guard coalesceTimer == nil else { return }

        // note: coalesce rapid trackpad/drag bursts to at most one scene update per frame
        let elapsed = CACurrentMediaTime() - lastSceneUpdateTime
        let delay = max(0.004, Self.minGestureUpdateInterval - elapsed)
        let timer = Timer(timeInterval: delay, repeats: false) { [weak self] _ in
            self?.flushPendingSceneUpdate()
        }
        RunLoop.main.add(timer, forMode: .common)
        coalesceTimer = timer
    }

    func flushPendingSceneUpdate() {
        coalesceTimer?.invalidate()
        coalesceTimer = nil
        guard needsSceneUpdate else { return }
        applySceneUpdate()
    }

    private func applySceneUpdate() {
        coalesceTimer?.invalidate()
        coalesceTimer = nil
        needsSceneUpdate = false

        let viewport = bounds.size
        guard viewport.width > 0, viewport.height > 0 else { return }

        lastSceneUpdateTime = CACurrentMediaTime()
        _sceneUpdateCount += 1
        atlasScene.update(center: center, scale: scale, viewport: viewport, graphSymbol: graphSymbol)
        updateHUD()
    }

    private func updateHUD() {
        let graphTitle = graphSymbol.map { atlasScene.symbolNeighborhood(for: $0)?.focusName ?? $0 }
        let zoomPct = Int((scale * 100).rounded())
        controlsPanel.updateNavigation(
            canBack: !backStack.isEmpty,
            canForward: !forwardStack.isEmpty,
            graphTitle: graphTitle,
            zoomPercent: zoomPct
        )
    }

    private func clampScale(_ value: CGFloat) -> CGFloat {
        min(max(value, minScale), Self.maxScale)
    }

    func screenToWorld(_ point: CGPoint) -> CGPoint {
        CGPoint(
            x: center.x + (point.x - bounds.midX) / scale,
            y: center.y + (point.y - bounds.midY) / scale
        )
    }

    func worldToScreen(_ point: CGPoint) -> CGPoint {
        CGPoint(
            x: bounds.midX + (point.x - center.x) * scale,
            y: bounds.midY + (point.y - center.y) * scale
        )
    }

    private func zoom(to newScale: CGFloat, around viewPoint: CGPoint, coalesced: Bool) {
        let clamped = clampScale(newScale)
        let worldPoint = screenToWorld(viewPoint)
        scale = clamped
        center = CGPoint(
            x: worldPoint.x - (viewPoint.x - bounds.midX) / clamped,
            y: worldPoint.y - (viewPoint.y - bounds.midY) / clamped
        )
        if coalesced {
            scheduleCoalescedSceneUpdate()
        } else {
            applySceneUpdate()
        }
    }

    // MARK: - Smooth Camera Animation

    private func animateCamera(to targetCenter: CGPoint, scale targetScale: CGFloat, duration: CFTimeInterval = 0.35) {
        hoverInspector.clear()
        transitionOverlay.cancel()
        stopAnimation()
        ignoreMomentum = true

        let clampedScale = clampScale(targetScale)
        let dx = hypot(targetCenter.x - center.x, targetCenter.y - center.y)
        let ds = abs(log(clampedScale / max(scale, 1e-6)))
        if dx < 0.01, ds < 0.001 {
            center = targetCenter
            scale = clampedScale
            applySceneUpdate()
            return
        }

        animation = CameraAnimation(
            fromCenter: center,
            fromScale: scale,
            toCenter: targetCenter,
            toScale: clampedScale,
            startTime: CACurrentMediaTime(),
            duration: duration
        )

        let timer = Timer(timeInterval: 1.0 / 120.0, repeats: true) { [weak self] _ in
            self?.stepAnimation()
        }
        RunLoop.main.add(timer, forMode: .common)
        animationTimer = timer
    }

    private func stepAnimation() {
        guard let anim = animation else {
            stopAnimation()
            return
        }

        let elapsed = CACurrentMediaTime() - anim.startTime
        let rawT = min(max(elapsed / anim.duration, 0), 1)
        let t = rawT < 0.5
            ? 4 * rawT * rawT * rawT
            : 1 - pow(-2 * rawT + 2, 3) / 2

        let logFrom = log(max(anim.fromScale, 1e-6))
        let logTo = log(max(anim.toScale, 1e-6))
        scale = exp(logFrom + (logTo - logFrom) * CGFloat(t))
        center = CGPoint(
            x: anim.fromCenter.x + (anim.toCenter.x - anim.fromCenter.x) * CGFloat(t),
            y: anim.fromCenter.y + (anim.toCenter.y - anim.fromCenter.y) * CGFloat(t)
        )
        applySceneUpdate()

        if rawT >= 1 {
            center = anim.toCenter
            scale = anim.toScale
            stopAnimation()
            applySceneUpdate()
        }
    }

    private func stopAnimation() {
        animationTimer?.invalidate()
        animationTimer = nil
        animation = nil
    }

    // MARK: - Jumps & Contextual Symbol Graph

    private func currentCameraState() -> CameraState {
        CameraState(center: center, scale: scale, graphSymbol: graphSymbol)
    }

    private func pushJumpOrigin() {
        let state = currentCameraState()
        if backStack.last != state {
            backStack.append(state)
            if backStack.count > 100 {
                backStack.removeFirst(backStack.count - 100)
            }
        }
        forwardStack.removeAll()
    }

    private var shouldReduceMotion: Bool {
        reduceMotionOverride ?? NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
    }

    private func captureCanvasSnapshot() -> CGImage? {
        guard bounds.size.width > 0, bounds.size.height > 0 else { return nil }
        let image = canvasView.snapshot()
        var rect = NSRect(origin: .zero, size: image.size)
        return image.cgImage(forProposedRect: &rect, context: nil, hints: nil)
    }

    private func beginNeighborhoodTransition(
        direction: NeighborhoodTransitionDirection,
        symbolID: String,
        atlasCenter: CGPoint,
        atlasScale: CGFloat,
        graphCenter: CGPoint,
        graphScale: CGFloat,
        snapshot: CGImage?
    ) {
        guard bounds.size.width > 0, bounds.size.height > 0,
              let neighborhood = atlasScene.symbolNeighborhood(for: symbolID) else {
            return
        }
        let bgColor = (atlasScene.scene.background.contents as? NSColor)
            ?? NSColor(srgbRed: 0.055, green: 0.067, blue: 0.090, alpha: 1.0)
        let reduceMotion = shouldReduceMotion
        let destinationSnapshot = (!reduceMotion && direction == .atlasToGraph) ? captureCanvasSnapshot() : nil
        let plan = NeighborhoodTransitionPlanner.makePlan(
            direction: direction,
            neighborhood: neighborhood,
            atlasCenter: atlasCenter,
            atlasScale: atlasScale,
            graphCenter: graphCenter,
            graphScale: graphScale,
            viewport: bounds.size,
            backgroundColor: bgColor,
            backdropImage: snapshot,
            destinationSnapshot: destinationSnapshot,
            reduceMotion: reduceMotion,
            atlasPosition: { [atlasScene] id in
                atlasScene.position(of: id, graphSymbol: nil)
            }
        )
        transitionOverlay.start(plan: plan)
    }

    func openSymbolGraph(for symbolID: String) {
        flushPendingSceneUpdate()
        guard atlasScene.symbolNeighborhood(for: symbolID) != nil else { return }
        hoverInspector.clear()
        transitionOverlay.cancel()

        let prevGraph = graphSymbol
        let prevCenter = center
        let prevScale = scale
        let shouldAnimate = prevGraph == nil && bounds.size.width > 0 && bounds.size.height > 0
        let snapshot = shouldAnimate ? captureCanvasSnapshot() : nil

        pushJumpOrigin()
        stopAnimation()
        ignoreMomentum = true
        graphSymbol = symbolID

        if bounds.size.width > 0, bounds.size.height > 0 {
            let (initialCenter, initialScale) = atlasScene.initialCamera(graphSymbol: symbolID, viewport: bounds.size)
            minScale = min(minScale, initialScale * 0.5)
            center = initialCenter
            scale = clampScale(initialScale)
            applySceneUpdate()
            if shouldAnimate {
                beginNeighborhoodTransition(
                    direction: .atlasToGraph,
                    symbolID: symbolID,
                    atlasCenter: prevCenter,
                    atlasScale: prevScale,
                    graphCenter: center,
                    graphScale: scale,
                    snapshot: snapshot
                )
            }
        } else {
            updateHUD()
        }
    }

    private func exitSymbolGraph() {
        guard let sym = graphSymbol else { return }
        if let prev = backStack.last, prev.graphSymbol == nil {
            jumpBack()
            return
        }
        hoverInspector.clear()
        transitionOverlay.cancel()
        let prevCenter = center
        let prevScale = scale
        let shouldAnimate = bounds.size.width > 0 && bounds.size.height > 0
        let snapshot = shouldAnimate ? captureCanvasSnapshot() : nil

        pushJumpOrigin()
        stopAnimation()
        ignoreMomentum = true
        graphSymbol = nil
        if let sourcePos = atlasScene.position(of: sym, graphSymbol: nil) {
            center = sourcePos
            scale = clampScale(Self.readingScale)
        } else if bounds.size.width > 0, bounds.size.height > 0 {
            let (initialCenter, initialScale) = atlasScene.initialCamera(graphSymbol: nil, viewport: bounds.size)
            center = initialCenter
            scale = clampScale(initialScale)
        }
        applySceneUpdate()
        if shouldAnimate {
            beginNeighborhoodTransition(
                direction: .graphToAtlas,
                symbolID: sym,
                atlasCenter: center,
                atlasScale: scale,
                graphCenter: prevCenter,
                graphScale: prevScale,
                snapshot: snapshot
            )
        }
    }

    private func jumpToTarget(at viewPoint: CGPoint) {
        flushPendingSceneUpdate()
        transitionOverlay.cancel()
        let world = screenToWorld(viewPoint)
        guard let hit = atlasScene.hitTarget(at: world, graphSymbol: graphSymbol) else { return }

        switch hit {
        case .callSite(let targetID):
            guard let dest = atlasScene.position(of: targetID, graphSymbol: nil) else { return }
            pushJumpOrigin()
            animateCamera(to: dest, scale: max(scale, Self.readingScale))

        case .symbol(let id):
            openSymbolGraph(for: id)

        case .file(let path):
            guard let dest = atlasScene.position(of: path, graphSymbol: nil) else { return }
            pushJumpOrigin()
            animateCamera(to: dest, scale: max(scale, Self.readingScale))

        case .graphNode(let id):
            if let sourcePos = atlasScene.position(of: id, graphSymbol: nil) {
                let prevGraph = graphSymbol
                let prevCenter = center
                let prevScale = scale
                let shouldAnimate = prevGraph != nil && bounds.size.width > 0 && bounds.size.height > 0
                let snapshot = shouldAnimate ? captureCanvasSnapshot() : nil

                hoverInspector.clear()
                pushJumpOrigin()
                stopAnimation()
                ignoreMomentum = true
                graphSymbol = nil
                center = sourcePos
                scale = clampScale(Self.readingScale)
                applySceneUpdate()

                if shouldAnimate, let prevSym = prevGraph {
                    beginNeighborhoodTransition(
                        direction: .graphToAtlas,
                        symbolID: prevSym,
                        atlasCenter: center,
                        atlasScale: scale,
                        graphCenter: prevCenter,
                        graphScale: prevScale,
                        snapshot: snapshot
                    )
                }
                return
            }
            guard let activeSym = graphSymbol,
                  let graphPos = atlasScene.position(of: id, graphSymbol: activeSym) else { return }
            pushJumpOrigin()
            animateCamera(to: graphPos, scale: max(scale, Self.readingScale))
        }
    }

    func jumpBack() {
        flushPendingSceneUpdate()
        guard let dest = backStack.popLast() else { return }
        forwardStack.append(currentCameraState())
        restoreExactCameraState(dest)
    }

    func jumpForward() {
        flushPendingSceneUpdate()
        guard let dest = forwardStack.popLast() else { return }
        backStack.append(currentCameraState())
        restoreExactCameraState(dest)
    }

    private func restoreExactCameraState(_ state: CameraState) {
        if state.graphSymbol != graphSymbol {
            hoverInspector.clear()
            transitionOverlay.cancel()

            let prevGraph = graphSymbol
            let prevCenter = center
            let prevScale = scale
            let canAnimate = bounds.size.width > 0 && bounds.size.height > 0
                && ((prevGraph == nil && state.graphSymbol != nil) || (prevGraph != nil && state.graphSymbol == nil))
            let snapshot = canAnimate ? captureCanvasSnapshot() : nil

            stopAnimation()
            ignoreMomentum = true
            graphSymbol = state.graphSymbol
            center = state.center
            scale = clampScale(state.scale)
            applySceneUpdate()

            if canAnimate {
                if prevGraph == nil, let nextSym = state.graphSymbol {
                    beginNeighborhoodTransition(
                        direction: .atlasToGraph,
                        symbolID: nextSym,
                        atlasCenter: prevCenter,
                        atlasScale: prevScale,
                        graphCenter: center,
                        graphScale: scale,
                        snapshot: snapshot
                    )
                } else if let prevSym = prevGraph, state.graphSymbol == nil {
                    beginNeighborhoodTransition(
                        direction: .graphToAtlas,
                        symbolID: prevSym,
                        atlasCenter: center,
                        atlasScale: scale,
                        graphCenter: prevCenter,
                        graphScale: prevScale,
                        snapshot: snapshot
                    )
                }
            }
            return
        }
        animateCamera(to: state.center, scale: state.scale)
    }

    private func resetView() {
        flushPendingSceneUpdate()
        let (initialCenter, initialScale) = atlasScene.initialCamera(graphSymbol: graphSymbol, viewport: bounds.size)
        minScale = min(minScale, initialScale * 0.5)
        animateCamera(to: initialCenter, scale: initialScale, duration: 0.3)
    }

    // MARK: - HUD Actions

    @objc private func jumpBackAction() {
        jumpBack()
        window?.makeFirstResponder(self)
    }

    @objc private func jumpForwardAction() {
        jumpForward()
        window?.makeFirstResponder(self)
    }

    @objc private func exitGraphAction() {
        exitSymbolGraph()
        window?.makeFirstResponder(self)
    }

    @objc private func zoomOutAction() {
        let baseScale = animation?.toScale ?? scale
        animateCamera(to: animation?.toCenter ?? center, scale: baseScale / 1.4, duration: 0.2)
        window?.makeFirstResponder(self)
    }

    @objc private func zoomInAction() {
        let baseScale = animation?.toScale ?? scale
        animateCamera(to: animation?.toCenter ?? center, scale: baseScale * 1.4, duration: 0.2)
        window?.makeFirstResponder(self)
    }

    @objc private func resetViewAction() {
        resetView()
        window?.makeFirstResponder(self)
    }

    // MARK: - Keyboard

    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        if handleShortcut(event) { return true }
        return super.performKeyEquivalent(with: event)
    }

    override func keyDown(with event: NSEvent) {
        if handleShortcut(event) { return }
        super.keyDown(with: event)
    }

    private func handleShortcut(_ event: NSEvent) -> Bool {
        let flags = event.modifierFlags.intersection(.deviceIndependentFlagsMask)
        let key = event.charactersIgnoringModifiers?.lowercased() ?? ""

        // note: Ctrl-I is ASCII Tab; handling in performKeyEquivalent prevents AppKit key-view-loop interception
        if flags == .control {
            if key == "o" || event.keyCode == 31 {
                jumpBack()
                return true
            }
            if key == "i" || event.keyCode == 34 {
                jumpForward()
                return true
            }
        }

        if flags == .command {
            switch key {
            case "[":
                jumpBack()
                return true
            case "]":
                jumpForward()
                return true
            case "0":
                resetView()
                return true
            case "1":
                animateCamera(to: center, scale: Self.readingScale, duration: 0.25)
                return true
            case "=", "+":
                zoomInAction()
                return true
            case "-":
                zoomOutAction()
                return true
            default:
                return false
            }
        }

        if flags.isEmpty || flags == .shift {
            if event.keyCode == 53, graphSymbol != nil {
                exitSymbolGraph()
                return true
            }
            switch key {
            case "0":
                resetView()
                return true
            case "1":
                animateCamera(to: center, scale: Self.readingScale, duration: 0.25)
                return true
            case "=", "+":
                zoomInAction()
                return true
            case "-":
                zoomOutAction()
                return true
            case "?":
                controlsPanel.toggleExpanded()
                return true
            default:
                return false
            }
        }

        return false
    }

    // MARK: - Canvas Input (called by AtlasSCNView only)

    fileprivate func handleScrollWheel(_ event: NSEvent) {
        hoverInspector.clear()
        if event.momentumPhase.isEmpty {
            ignoreMomentum = false
            transitionOverlay.cancel()
            stopAnimation()
        } else if ignoreMomentum {
            return
        }

        let flags = event.modifierFlags.intersection(.deviceIndependentFlagsMask)
        if flags.contains(.command) || flags.contains(.option) {
            let factor = exp(event.scrollingDeltaY * (event.hasPreciseScrollingDeltas ? 0.01 : 0.1))
            let loc = convert(event.locationInWindow, from: nil)
            zoom(to: scale * factor, around: loc, coalesced: true)
            return
        }

        let mult: CGFloat = event.hasPreciseScrollingDeltas ? 1.0 : 14.0
        let dx = event.scrollingDeltaX * mult
        let dy = event.scrollingDeltaY * mult
        center.x -= dx / scale
        center.y += dy / scale
        scheduleCoalescedSceneUpdate()
    }

    fileprivate func handleMagnify(_ event: NSEvent) {
        hoverInspector.clear()
        transitionOverlay.cancel()
        ignoreMomentum = true
        stopAnimation()
        let factor = max(0.1, 1.0 + event.magnification)
        let loc = convert(event.locationInWindow, from: nil)
        zoom(to: scale * factor, around: loc, coalesced: true)
    }

    fileprivate func handleSmartMagnify(_ event: NSEvent) {
        flushPendingSceneUpdate()
        transitionOverlay.cancel()
        let loc = convert(event.locationInWindow, from: nil)
        let world = screenToWorld(loc)
        let nearReading = abs(scale - Self.readingScale) / Self.readingScale < 0.2
        if nearReading {
            resetView()
        } else {
            animateCamera(to: world, scale: Self.readingScale, duration: 0.3)
        }
    }

    fileprivate func handleSwipe(_ event: NSEvent) {
        if event.deltaX > 0 {
            jumpBack()
        } else if event.deltaX < 0 {
            jumpForward()
        }
    }

    func handleDragDelta(_ delta: CGPoint) {
        hoverInspector.clear()
        transitionOverlay.cancel()
        ignoreMomentum = true
        stopAnimation()
        center.x -= delta.x / scale
        center.y -= delta.y / scale
        scheduleCoalescedSceneUpdate()
    }

    func handleHover(at viewPoint: CGPoint) {
        guard animation == nil,
              !transitionOverlay.isActive,
              emptyStateView.isHidden,
              !controlsPanel.frame.contains(viewPoint) else {
            hoverInspector.clear()
            return
        }
        flushPendingSceneUpdate()
        let world = screenToWorld(viewPoint)
        let info = atlasScene.hoverInfo(at: world, graphSymbol: graphSymbol)
        hoverInspector.update(
            info: info,
            cursorPoint: viewPoint,
            worldToScreen: { [weak self] in self?.worldToScreen($0) ?? .zero },
            avoidRect: controlsPanel.frame
        )
    }

    func clearHover() {
        hoverInspector.clear()
    }

    func handleClick(at viewPoint: CGPoint) {
        window?.makeFirstResponder(self)
        guard emptyStateView.isHidden else { return }
        jumpToTarget(at: viewPoint)
    }
}

// note: canvas handles pointer/trackpad events as a sibling behind HUD so HUD never loses events
private final class AtlasSCNView: SCNView {
    weak var owner: Viewer?
    private var dragStart: CGPoint?
    private var lastDragPoint: CGPoint?
    private var didDrag = false
    private var hoverTrackingArea: NSTrackingArea?

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let existing = hoverTrackingArea {
            removeTrackingArea(existing)
        }
        let area = NSTrackingArea(
            rect: .zero,
            options: [.mouseMoved, .mouseEnteredAndExited, .activeInKeyWindow, .inVisibleRect],
            owner: self,
            userInfo: nil
        )
        addTrackingArea(area)
        hoverTrackingArea = area
    }

    override func mouseMoved(with event: NSEvent) {
        guard dragStart == nil else { return }
        let loc = convert(event.locationInWindow, from: nil)
        owner?.handleHover(at: loc)
    }

    override func mouseExited(with event: NSEvent) {
        owner?.clearHover()
    }

    override func scrollWheel(with event: NSEvent) {
        owner?.handleScrollWheel(event)
    }

    override func magnify(with event: NSEvent) {
        owner?.handleMagnify(event)
    }

    override func smartMagnify(with event: NSEvent) {
        owner?.handleSmartMagnify(event)
    }

    override func swipe(with event: NSEvent) {
        owner?.handleSwipe(event)
    }

    override func mouseDown(with event: NSEvent) {
        let loc = convert(event.locationInWindow, from: nil)
        dragStart = loc
        lastDragPoint = loc
        didDrag = false
    }

    override func mouseDragged(with event: NSEvent) {
        guard let start = dragStart, let last = lastDragPoint else { return }
        let loc = convert(event.locationInWindow, from: nil)
        if !didDrag && hypot(loc.x - start.x, loc.y - start.y) >= Viewer.clickThreshold {
            didDrag = true
        }
        if didDrag {
            owner?.handleDragDelta(CGPoint(x: loc.x - last.x, y: loc.y - last.y))
        }
        lastDragPoint = loc
    }

    override func mouseUp(with event: NSEvent) {
        defer {
            dragStart = nil
            lastDragPoint = nil
            didDrag = false
        }
        guard !didDrag else { return }
        let loc = convert(event.locationInWindow, from: nil)
        owner?.handleClick(at: loc)
    }
}
