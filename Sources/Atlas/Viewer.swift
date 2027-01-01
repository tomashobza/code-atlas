import AppKit
import QuartzCore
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
    private static let flowPrefix = "atlas:flow:"
    private static let readingPrefix = AtlasScene.readingPrefix
    fileprivate static let clickThreshold: CGFloat = 4.0

    static var isFlowEnabled: Bool {
        guard let raw = ProcessInfo.processInfo.environment["ATLAS_FLOW"] else { return false }
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        return !trimmed.isEmpty && trimmed != "0" && trimmed.lowercased() != "false"
    }

    private let fullIndex: AtlasIndex
    private var filteredIndex: AtlasIndex
    private let layerCounts: [FileLayer: Int]
    private var atlasScene: AtlasScene
    private let canvasView: AtlasSCNView
    static let minReviewScale: CGFloat = 0.45

    private struct FocusAnim {
        let symbol: String
        let graphCenter: CGPoint
        let graphScale: CGFloat
        let atlasCenter: CGPoint
        let atlasScale: CGFloat
        let from: CGFloat
        let to: CGFloat
        var startTime: CFTimeInterval?
        let duration: CFTimeInterval
        let dissolveOnly: Bool
        var progress: CGFloat
    }
    private var focusAnim: FocusAnim?
    private let arrivalLayer = CAShapeLayer()
    private var arrivalTarget: (id: String, graph: String?)?
    private var arrivalPending = false
    private var lastPointer: CGPoint?
    private var lastClickedReadingNode: (symbol: String, nodeID: String, point: CGPoint)?
    private var reviewIndex: Int?
    private var visitedSteps: Set<String> = []
    private var focusTimer: Timer?
    private var _transitionFrameCount = 0
    private let hoverInspector: HoverInspectorView
    private let emptyStateView: EmptyFilterStateView
    private var quickFinder: QuickFinder?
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
    private var verticalScroll = false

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
        focusTimer?.invalidate()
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
            cancelTransition()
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
    var isTransitionActive: Bool { focusAnim != nil }
    var transitionProgress: CGFloat? { focusAnim?.progress }
    var transitionFrameCount: Int { _transitionFrameCount }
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

    func setCamera(center newCenter: CGPoint, scale newScale: CGFloat) {
        cancelTransition()
        stopAnimation()
        center = newCenter
        scale = clampScale(newScale)
        applySceneUpdate()
    }

    func cancelTransition() {
        guard focusAnim != nil else { return }
        focusTimer?.invalidate()
        focusTimer = nil
        focusAnim = nil
        applySceneUpdate()
    }

    func setTransitionProgressForTesting(_ progress: CGFloat) {
        guard focusAnim != nil else { return }
        focusTimer?.invalidate()
        focusTimer = nil
        focusAnim?.progress = progress
        applySceneUpdate()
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
        hoverInspector.translatesAutoresizingMaskIntoConstraints = false
        addSubview(hoverInspector)
        let arrivalColor = NSColor(srgbRed: 1, green: 0.82, blue: 0.4, alpha: 1)
        arrivalLayer.fillColor = arrivalColor.withAlphaComponent(0.24).cgColor
        arrivalLayer.strokeColor = arrivalColor.cgColor
        arrivalLayer.lineWidth = 1.5
        arrivalLayer.opacity = 0
        hoverInspector.layer?.insertSublayer(arrivalLayer, at: 0)
        NSLayoutConstraint.activate([
            canvasView.leadingAnchor.constraint(equalTo: leadingAnchor),
            canvasView.trailingAnchor.constraint(equalTo: trailingAnchor),
            canvasView.topAnchor.constraint(equalTo: topAnchor),
            canvasView.bottomAnchor.constraint(equalTo: bottomAnchor),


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
        controlsPanel.onFind = { [weak self] in self?.showQuickFinder() }
        controlsPanel.onZoomIn = { [weak self] in self?.zoomInAction() }
        controlsPanel.onToggleLayer = { [weak self] layer, visible in
            self?.setLayer(layer, visible: visible)
            self?.window?.makeFirstResponder(self)
        }
        controlsPanel.onShowAllLayers = { [weak self] in
            self?.showAllLayers()
            self?.window?.makeFirstResponder(self)
        }
        controlsPanel.onReviewStep = { [weak self] delta in self?.stepReview(by: delta) }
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
        cancelTransition()
        backStack.removeAll()
        forwardStack.removeAll()

        filteredIndex = pending.filteredIndex
        reviewIndex = nil
        visitedSteps = []
        appliedHiddenLayers = pending.hiddenLayers
        clearArrival()
        atlasScene = pending.scene
        _filterRebuildCount += 1

        if let sym = graphSymbol,
           filteredIndex.files.isEmpty || atlasScene.symbolNeighborhood(for: sym) == nil {
            graphSymbol = nil
        }
        if let sym = graphSymbol, sym.hasPrefix(Self.readingPrefix) {
            let stepID = String(sym.dropFirst(Self.readingPrefix.count))
            reviewIndex = reviewSteps.firstIndex(where: { $0.id == stepID })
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
        if let anim = focusAnim {
            atlasScene.focusTransition = AtlasScene.FocusTransition(
                atlasCenter: anim.atlasCenter, atlasScale: anim.atlasScale,
                progress: anim.progress, dissolveOnly: anim.dissolveOnly)
            atlasScene.update(
                center: anim.graphCenter, scale: anim.graphScale, viewport: viewport, graphSymbol: anim.symbol)
        } else {
            atlasScene.focusTransition = nil
            atlasScene.update(center: center, scale: scale, viewport: viewport, graphSymbol: graphSymbol)
        }
        updateArrival()
        if atlasScene.hasPendingGlyphWork { scheduleCoalescedSceneUpdate() }
        updateHUD()
    }

    private func markArrival(_ id: String, graph: String? = nil) {
        clearArrival()
        arrivalTarget = (id, graph)
        arrivalPending = true
    }

    private func clearArrival() {
        arrivalTarget = nil
        arrivalPending = false
        arrivalLayer.removeAllAnimations()
        arrivalLayer.path = nil
    }

    private func updateArrival() {
        guard let target = arrivalTarget else { return }
        guard target.graph == graphSymbol else {
            clearArrival()
            return
        }
        guard focusAnim == nil else { return }
        if arrivalPending && animation != nil { return }
        if !arrivalPending && arrivalLayer.animation(forKey: "arrival") == nil {
            clearArrival()
            return
        }
        guard let rect = atlasScene.arrivalRect(for: target.id, graphSymbol: target.graph) else {
            clearArrival()
            return
        }
        let origin = worldToScreen(rect.origin)
        let height = max(5, rect.height * scale)
        let screenRect = CGRect(
            x: origin.x, y: origin.y + (rect.height * scale - height) / 2,
            width: rect.width * scale, height: height)
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        arrivalLayer.path = CGPath(roundedRect: screenRect, cornerWidth: 2, cornerHeight: 2, transform: nil)
        if arrivalPending {
            arrivalPending = false
            let fade = CAKeyframeAnimation(keyPath: "opacity")
            fade.values = [1, 1, 0]
            fade.keyTimes = [0, 0.375, 1]
            fade.duration = 1.2
            arrivalLayer.add(fade, forKey: "arrival")
        }
        CATransaction.commit()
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
        let steps = reviewSteps
        var reviewText: String?
        if let i = reviewIndex, steps.indices.contains(i) {
            let step = steps[i]
            reviewText = "\(i + 1) / \(steps.count)  ·  \(step.title)  +\(step.added) −\(step.removed)"
            if step.callers > 0 {
                reviewText! += "  ·  \(step.callers) \(step.callers == 1 ? "use" : "uses") outside the change"
            }
            if isReadingOpen, let count = step.omittedEvidence {
                reviewText! += "  ·  \(count) more context blocks not shown"
            }
            if !isReadingOpen && hasReading(step) {
                reviewText! += "  ·  R to read"
            }
        } else if !steps.isEmpty {
            reviewText = hasAnyReading
                ? "\(steps.count) changes  ·  N to start, M for the map, R to read"
                : "\(steps.count) changes  ·  N to start, M for the map"
        }
        let canPrev: Bool
        let canNext: Bool
        if isReadingOpen {
            let indices = readingStepIndices
            canPrev = indices.contains(where: { $0 < (reviewIndex ?? 0) })
            canNext = indices.contains(where: { $0 > (reviewIndex ?? -1) })
        } else {
            canPrev = (reviewIndex ?? 0) > 0
            canNext = !steps.isEmpty && (reviewIndex ?? -1) < steps.count - 1
        }
        controlsPanel.updateReview(
            text: reviewText,
            reason: reviewIndex.map { ReviewReason.text(for: $0, in: steps) },
            canPrevious: canPrev,
            canNext: canNext)
    }

    // MARK: - Guided Review

    private var reviewSteps: [AtlasReviewStep] { filteredIndex.review ?? [] }
    var reviewChipText: String? { controlsPanel.reviewText }
    var reviewReasonText: String? { controlsPanel.reviewReasonText }
    var currentReviewStep: AtlasReviewStep? { reviewIndex.flatMap { reviewSteps.indices.contains($0) ? reviewSteps[$0] : nil } }

    /// Moves to the next (+1) or previous (-1) changed block in reading order and frames it.
    func stepReview(by delta: Int) {
        if isReadingOpen {
            stepReading(by: delta)
            return
        }
        if let current = reviewIndex {
            goToReviewStep(current + delta)
        } else if delta > 0 {
            goToReviewStep(0)
        }
    }

    func goToReviewStep(_ target: Int) {
        let steps = reviewSteps
        guard steps.indices.contains(target) else { return }
        let step = steps[target]
        guard let rect = atlasScene.blockRect(file: step.file, startLine: step.startLine, endLine: step.endLine),
            bounds.width > 0, bounds.height > 0
        else { return }

        flushPendingSceneUpdate()
        cancelTransition()
        hoverInspector.clear()
        pushJumpOrigin()
        reviewIndex = target
        visitedSteps.insert(step.id)
        syncReviewMap()
        atlasScene.setReviewHighlight(rect)

        // note: the top of the view is taken by the panel and the breadcrumb
        let topInset: CGFloat = 96
        let usable = bounds.height - topInset - 24
        let fit = usable / rect.height
        let targetScale = clampScale(min(Self.readingScale, max(Self.minReviewScale, fit)))
        let viewW = bounds.width / targetScale
        let centerX = rect.width <= viewW ? rect.midX : rect.minX + viewW / 2 - 24 / targetScale
        // a block that fits sits in the middle of the free area; a taller one starts at its top
        let centerY = fit >= targetScale
            ? rect.midY + (topInset - 24) / (2 * targetScale)
            : rect.maxY + topInset / targetScale - bounds.height / (2 * targetScale)
        let dest = CGPoint(x: centerX, y: centerY)

        if let leaving = graphSymbol {
            // from the map or a focus view the blocks fly back to their place in the files
            let (graphCenter, graphScale) = (center, scale)
            stopAnimation()
            ignoreMomentum = true
            graphSymbol = nil
            center = dest
            scale = targetScale
            closeSymbolGraph(leaving, graphCenter: graphCenter, graphScale: graphScale)
        } else {
            animateCamera(to: dest, scale: targetScale)
        }
        updateHUD()
    }

    private func syncReviewMap() {
        atlasScene.reviewMapState = (reviewSteps, reviewIndex, visitedSteps)
    }

    var isReviewMapOpen: Bool { graphSymbol == SymbolGraphIndex.reviewMapID }
    var isFlowOpen: Bool { graphSymbol?.hasPrefix(Self.flowPrefix) == true }
    var isReadingOpen: Bool { graphSymbol?.hasPrefix(Self.readingPrefix) == true }

    private func hasReading(_ step: AtlasReviewStep) -> Bool {
        step.reading?.isEmpty == false
    }

    private var readingStepIndices: [Int] {
        reviewSteps.indices.filter { hasReading(reviewSteps[$0]) }
    }

    private var hasAnyReading: Bool {
        reviewSteps.contains(where: hasReading)
    }

    /// Shows or leaves the reading graph for the current review step, or the first step with reading when none is active.
    func toggleReading() {
        if isReadingOpen {
            exitSymbolGraph()
            return
        }
        if let current = reviewIndex, reviewSteps.indices.contains(current) {
            if hasReading(reviewSteps[current]) {
                openReading(stepIndex: current)
            }
            return
        }
        if let first = readingStepIndices.first {
            openReading(stepIndex: first)
        }
    }

    private func readingStepIndex(matching node: SymbolGraphNode) -> Int? {
        guard !node.filePath.isEmpty, !node.name.isEmpty else { return nil }
        return reviewSteps.firstIndex {
            $0.file == node.filePath && $0.title == node.name && hasReading($0)
        }
    }

    @discardableResult
    private func drillReadingNode(_ node: SymbolGraphNode) -> Bool {
        guard isReadingOpen,
              let target = readingStepIndex(matching: node)
        else { return false }
        let targetGraphID = Self.readingPrefix + reviewSteps[target].id
        guard graphSymbol != targetGraphID else { return false }
        openReading(stepIndex: target)
        return graphSymbol == targetGraphID
    }

    @discardableResult
    private func drillReadingUnderPointer() -> Bool {
        guard isReadingOpen, let sym = graphSymbol, let point = lastPointer else { return false }
        flushPendingSceneUpdate()
        cancelTransition()
        let world = screenToWorld(point)
        guard world.x.isFinite, world.y.isFinite,
              let node = atlasScene.symbolNeighborhood(for: sym)?.nodes
                  .first(where: { $0.frame.contains(world) })
        else { return false }
        return drillReadingNode(node)
    }

    @discardableResult
    func openReading(titled title: String) -> Bool {
        guard !title.isEmpty,
              let idx = reviewSteps.firstIndex(where: { $0.title == title && hasReading($0) })
        else { return false }
        openReading(stepIndex: idx)
        return isReadingOpen
    }

    func openReading(stepIndex target: Int) {
        let steps = reviewSteps
        guard steps.indices.contains(target), hasReading(steps[target]) else { return }
        let step = steps[target]
        let graphID = Self.readingPrefix + step.id
        guard graphSymbol != graphID, atlasScene.symbolNeighborhood(for: graphID) != nil else { return }
        reviewIndex = target
        visitedSteps.insert(step.id)
        syncReviewMap()
        if let rect = atlasScene.blockRect(file: step.file, startLine: step.startLine, endLine: step.endLine) {
            atlasScene.setReviewHighlight(rect)
        }
        openSymbolGraph(for: graphID)
    }

    private func stepReading(by delta: Int) {
        let indices = readingStepIndices
        guard !indices.isEmpty else { return }
        let target: Int?
        if let current = reviewIndex {
            if delta > 0 {
                target = indices.first(where: { $0 > current })
            } else if delta < 0 {
                target = indices.last(where: { $0 < current })
            } else {
                target = nil
            }
        } else {
            target = delta > 0 ? indices.first : nil
        }
        if let target {
            openReading(stepIndex: target)
        }
    }

    /// Shows or leaves the map of the whole change.
    func toggleReviewMap() {
        if isReviewMapOpen {
            exitSymbolGraph()
        } else if !reviewSteps.isEmpty {
            syncReviewMap()
            openSymbolGraph(for: SymbolGraphIndex.reviewMapID)
        }
    }

    func toggleFlow() {
        if isFlowOpen {
            exitSymbolGraph()
        } else {
            openSymbolGraph(for: "atlas:flow:lanes")
        }
    }

    private func switchFlow(to symbolID: String) {
        guard graphSymbol != symbolID else { return }
        openSymbolGraph(for: symbolID)
    }

    private func focusFlowNode(_ id: String, in symbolID: String) {
        guard let node = atlasScene.symbolNeighborhood(for: symbolID)?.nodes.first(where: { $0.id == id }) else {
            return
        }
        let frame = node.frame
        let targetScale = clampScale(max(scale, Self.readingScale))
        let viewW = bounds.width > 0 ? bounds.width / targetScale : frame.width
        let centerX = frame.width <= viewW ? frame.midX : frame.minX + viewW / 2 - 24 / targetScale
        let centerY: CGFloat
        if let block = node.sourceBlock {
            let layout = ContextualSourceSheetLayout(
                frameSize: frame.size, firstLine: block.firstLine,
                lineCount: block.lines.count, highlightLine: block.highlightLine)
            centerY = layout.highlightRect.map { frame.minY + $0.midY } ?? frame.midY
        } else {
            centerY = frame.midY
        }
        pushJumpOrigin()
        animateCamera(to: CGPoint(x: centerX, y: centerY), scale: targetScale)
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
        cancelTransition()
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
        clearArrival()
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

    // MARK: - Focus Transition (atlas <-> neighborhood, rendered in the scene)

    /// Logical state (graphSymbol/center/scale) is already final when this starts, so interrupting just drops it.
    private func startFocusTransition(
        symbol: String, graphCenter: CGPoint, graphScale: CGFloat,
        atlasCenter: CGPoint, atlasScale: CGFloat, opening: Bool
    ) {
        focusTimer?.invalidate()
        focusTimer = nil
        guard bounds.size.width > 0, bounds.size.height > 0 else {
            focusAnim = nil
            applySceneUpdate()
            return
        }
        let reduce = shouldReduceMotion
        focusAnim = FocusAnim(
            symbol: symbol, graphCenter: graphCenter, graphScale: graphScale,
            atlasCenter: atlasCenter, atlasScale: atlasScale,
            from: opening ? 0 : 1, to: opening ? 1 : 0,
            startTime: nil, duration: reduce ? 0.16 : 0.45, dissolveOnly: reduce,
            progress: opening ? 0 : 1)
        applySceneUpdate()
        let timer = Timer(timeInterval: 1.0 / 120.0, repeats: true) { [weak self] _ in
            self?.stepFocusTransition()
        }
        RunLoop.main.add(timer, forMode: .common)
        focusTimer = timer
    }

    private func stepFocusTransition() {
        guard var anim = focusAnim else {
            focusTimer?.invalidate()
            focusTimer = nil
            return
        }
        let now = CACurrentMediaTime()
        // note: the clock starts on the first tick so building the sheets does not eat the animation
        let start = anim.startTime ?? now
        anim.startTime = start
        let raw = CGFloat(min(max((now - start) / anim.duration, 0), 1))
        anim.progress = anim.from + (anim.to - anim.from) * raw
        _transitionFrameCount += 1
        if raw >= 1 {
            focusTimer?.invalidate()
            focusTimer = nil
            focusAnim = nil
        } else {
            focusAnim = anim
        }
        applySceneUpdate()
    }

    func openSymbolGraph(for symbolID: String, markDeclaration: Bool = false) {
        flushPendingSceneUpdate()
        guard atlasScene.symbolNeighborhood(for: symbolID) != nil else { return }
        hoverInspector.clear()
        cancelTransition()

        let prevGraph = graphSymbol
        let prevCenter = center
        let prevScale = scale

        pushJumpOrigin()
        stopAnimation()
        ignoreMomentum = true
        graphSymbol = symbolID
        if markDeclaration { markArrival(symbolID, graph: symbolID) }

        guard bounds.size.width > 0, bounds.size.height > 0 else {
            updateHUD()
            return
        }
        let (initialCenter, initialScale) = atlasScene.initialCamera(graphSymbol: symbolID, viewport: bounds.size)
        minScale = min(minScale, initialScale * 0.5)
        center = initialCenter
        scale = clampScale(initialScale)
        if prevGraph == nil {
            startFocusTransition(
                symbol: symbolID, graphCenter: center, graphScale: scale,
                atlasCenter: prevCenter, atlasScale: prevScale, opening: true)
        } else {
            applySceneUpdate()
        }
    }

    /// Leaves the neighborhood for the atlas at the camera already stored in `center`/`scale`.
    private func closeSymbolGraph(_ symbol: String, graphCenter: CGPoint, graphScale: CGFloat) {
        startFocusTransition(
            symbol: symbol, graphCenter: graphCenter, graphScale: graphScale,
            atlasCenter: center, atlasScale: scale, opening: false)
    }

    private func exitSymbolGraph() {
        guard let sym = graphSymbol else { return }
        if let prev = backStack.last, prev.graphSymbol == nil {
            jumpBack()
            return
        }
        hoverInspector.clear()
        cancelTransition()
        let prevCenter = center
        let prevScale = scale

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
        closeSymbolGraph(sym, graphCenter: prevCenter, graphScale: prevScale)
    }

    private func jumpToTarget(at viewPoint: CGPoint) {
        flushPendingSceneUpdate()
        cancelTransition()
        let world = screenToWorld(viewPoint)
        guard let hit = atlasScene.hitTarget(at: world, graphSymbol: graphSymbol) else { return }

        switch hit {
        case .callSite(let targetID):
            guard let dest = atlasScene.position(of: targetID, graphSymbol: nil) else { return }
            pushJumpOrigin()
            markArrival(targetID)
            let line = atlasScene.arrivalRect(for: targetID, graphSymbol: nil)
            let target = line.map { CGPoint(x: $0.midX, y: $0.midY) } ?? dest
            animateCamera(to: target, scale: max(scale, Self.readingScale))

        case .symbol(let id):
            openSymbolGraph(for: id, markDeclaration: true)

        case .file(let path):
            jumpToFile(path)

        case .graphNode(let id) where isReviewMapOpen:
            if let target = reviewSteps.firstIndex(where: { $0.id == id }) { goToReviewStep(target) }

        case .graphNode(let id) where isFlowOpen || isReadingOpen:
            if let activeSym = graphSymbol {
                if isReadingOpen {
                    lastClickedReadingNode = (activeSym, id, viewPoint)
                }
                focusFlowNode(id, in: activeSym)
            }

        case .graphNode(let id):
            if let sourcePos = atlasScene.position(of: id, graphSymbol: nil), let prevSym = graphSymbol {
                let prevCenter = center
                let prevScale = scale
                hoverInspector.clear()
                pushJumpOrigin()
                stopAnimation()
                ignoreMomentum = true
                graphSymbol = nil
                markArrival(id)
                let line = atlasScene.arrivalRect(for: id, graphSymbol: nil)
                center = line.map { CGPoint(x: $0.midX, y: $0.midY) } ?? sourcePos
                scale = clampScale(Self.readingScale)
                closeSymbolGraph(prevSym, graphCenter: prevCenter, graphScale: prevScale)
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
        clearArrival()
        if state.graphSymbol != graphSymbol {
            hoverInspector.clear()
            cancelTransition()

            let prevGraph = graphSymbol
            let prevCenter = center
            let prevScale = scale

            stopAnimation()
            ignoreMomentum = true
            graphSymbol = state.graphSymbol
            if let nextSym = state.graphSymbol, nextSym.hasPrefix(Self.readingPrefix) {
                let stepID = String(nextSym.dropFirst(Self.readingPrefix.count))
                if let idx = reviewSteps.firstIndex(where: { $0.id == stepID }) {
                    reviewIndex = idx
                    syncReviewMap()
                    let step = reviewSteps[idx]
                    if let rect = atlasScene.blockRect(file: step.file, startLine: step.startLine, endLine: step.endLine) {
                        atlasScene.setReviewHighlight(rect)
                    }
                }
            }
            center = state.center
            scale = clampScale(state.scale)

            if prevGraph == nil, let nextSym = state.graphSymbol {
                startFocusTransition(
                    symbol: nextSym, graphCenter: center, graphScale: scale,
                    atlasCenter: prevCenter, atlasScale: prevScale, opening: true)
            } else if let prevSym = prevGraph, state.graphSymbol == nil {
                closeSymbolGraph(prevSym, graphCenter: prevCenter, graphScale: prevScale)
            } else {
                applySceneUpdate()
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

    private func showQuickFinder(scope: QuickFinder.Scope = .files) {
        guard let window, window.attachedSheet == nil else { return }
        hoverInspector.clear()
        let finder = QuickFinder(index: filteredIndex, scope: scope) { [weak self] target in
            self?.chooseFinderTarget(target)
        }
        guard let panel = finder.window else { return }
        quickFinder = finder
        window.beginSheet(panel) { [weak self] _ in
            self?.quickFinder = nil
            if let self { self.window?.makeFirstResponder(self) }
        }
    }

    private func chooseFinderTarget(_ target: QuickFinder.Target) {
        flushPendingSceneUpdate()
        switch target {
        case .symbol(let id):
            openSymbolGraph(for: id)
        case .file(let path):
            jumpToFile(path)
        case .folder(let path):
            guard let (destination, zoom) = atlasScene.folderCamera(path: path, viewport: bounds.size) else { return }
            cancelTransition()
            pushJumpOrigin()
            graphSymbol = nil
            ignoreMomentum = true
            animateCamera(to: destination, scale: zoom)
        }
    }

    private func jumpToFile(_ path: String) {
        guard let destination = atlasScene.position(of: path, graphSymbol: nil) else { return }
        cancelTransition()
        pushJumpOrigin()
        let wasInGraph = graphSymbol != nil
        graphSymbol = nil
        ignoreMomentum = true
        animateCamera(to: destination, scale: wasInGraph ? Self.readingScale : max(scale, Self.readingScale))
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

        if key == "f", flags == .command || flags == .control
            || flags == [.command, .shift] || flags == [.control, .shift] {
            showQuickFinder(scope: flags.contains(.shift) ? .symbols : .files)
            return true
        }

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
            case "n" where !reviewSteps.isEmpty:
                stepReview(by: flags == .shift ? -1 : 1)
                return true
            case "p" where !reviewSteps.isEmpty:
                stepReview(by: -1)
                return true
            case "m" where !reviewSteps.isEmpty:
                toggleReviewMap()
                return true
            case "r" where isReadingOpen || hasAnyReading:
                toggleReading()
                return true
            case "f" where Self.isFlowEnabled && filteredIndex.review == nil:
                toggleFlow()
                return true
            case "1" where isFlowOpen && flags.isEmpty:
                switchFlow(to: "atlas:flow:row")
                return true
            case "2" where isFlowOpen && flags.isEmpty:
                switchFlow(to: "atlas:flow:snake")
                return true
            case "3" where isFlowOpen && flags.isEmpty:
                switchFlow(to: "atlas:flow:lanes")
                return true
            case "e" where graphSymbol != nil:
                if flags == .shift { toggleAllFolds() } else { toggleFoldUnderPointer() }
                return true
            case "g" where isReadingOpen && flags.isEmpty:
                drillReadingUnderPointer()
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
        let flags = event.modifierFlags.intersection(.deviceIndependentFlagsMask)
        if event.momentumPhase.isEmpty {
            ignoreMomentum = false
            verticalScroll = flags.contains(.shift)
            cancelTransition()
            stopAnimation()
        } else if ignoreMomentum {
            return
        }

        if !verticalScroll && (flags.contains(.command) || flags.contains(.option)) {
            let factor = exp(event.scrollingDeltaY * (event.hasPreciseScrollingDeltas ? 0.01 : 0.1))
            let loc = convert(event.locationInWindow, from: nil)
            zoom(to: scale * factor, around: loc, coalesced: true)
            return
        }

        let mult: CGFloat = event.hasPreciseScrollingDeltas ? 1.0 : 14.0
        let dx = event.scrollingDeltaX
        var dy = event.scrollingDeltaY
        if verticalScroll {
            // AppKit can report Shift-scroll as horizontal motion.
            if dy == 0 { dy = dx }
            dy *= 1.5
        } else {
            center.x -= dx * mult / scale
        }
        center.y += dy * mult / scale
        scheduleCoalescedSceneUpdate()
    }

    fileprivate func handleMagnify(_ event: NSEvent) {
        hoverInspector.clear()
        cancelTransition()
        ignoreMomentum = true
        stopAnimation()
        let factor = max(0.1, 1.0 + event.magnification)
        let loc = convert(event.locationInWindow, from: nil)
        zoom(to: scale * factor, around: loc, coalesced: true)
    }

    fileprivate func handleSmartMagnify(_ event: NSEvent) {
        flushPendingSceneUpdate()
        cancelTransition()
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
        cancelTransition()
        ignoreMomentum = true
        stopAnimation()
        center.x -= delta.x / scale
        center.y -= delta.y / scale
        scheduleCoalescedSceneUpdate()
    }

    // MARK: - Folding Focus Blocks

    /// Flips the given blocks between context window and whole block, keeping `anchor`'s top-left corner in place.
    func toggleFold(_ ids: [String], anchor: String?) {
        guard let sym = graphSymbol, !ids.isEmpty else { return }
        flushPendingSceneUpdate()
        cancelTransition()
        stopAnimation()
        hoverInspector.clear()
        func corner() -> CGPoint? {
            guard let anchor,
                let frame = atlasScene.symbolNeighborhood(for: sym)?.nodes.first(where: { $0.id == anchor })?.frame
            else { return nil }
            return CGPoint(x: frame.minX, y: frame.maxY)
        }
        let before = corner()
        atlasScene.expandedGraphNodes.formSymmetricDifference(ids)
        if let before, let after = corner() {
            center.x += after.x - before.x
            center.y += after.y - before.y
        }
        applySceneUpdate()
    }

    private func toggleFoldUnderPointer() {
        guard let sym = graphSymbol, let point = lastPointer else { return }
        let world = screenToWorld(point)
        guard let node = atlasScene.symbolNeighborhood(for: sym)?.nodes
            .first(where: { $0.fold != .none && $0.frame.contains(world) })
        else { return }
        toggleFold([node.id], anchor: node.id)
    }

    private func toggleAllFolds() {
        guard let sym = graphSymbol, let nodes = atlasScene.symbolNeighborhood(for: sym)?.nodes else { return }
        let expanded = nodes.filter { $0.fold == .expanded }.map(\.id)
        let collapsed = nodes.filter { if case .collapsed = $0.fold { return true } else { return false } }.map(\.id)
        // note: any expanded block means "collapse all"; otherwise expand everything
        toggleFold(expanded.isEmpty ? collapsed : expanded, anchor: nodes.first?.id)
    }

    func handleHover(at viewPoint: CGPoint) {
        lastPointer = viewPoint
        guard animation == nil,
              focusAnim == nil,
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
        lastClickedReadingNode = nil
        if let sym = graphSymbol, focusAnim == nil,
            let id = atlasScene.foldToggleTarget(at: screenToWorld(viewPoint), graphSymbol: sym)
        {
            toggleFold([id], anchor: id)
            return
        }
        jumpToTarget(at: viewPoint)
    }

    func handleDoubleClick(at viewPoint: CGPoint) {
        window?.makeFirstResponder(self)
        guard emptyStateView.isHidden else { return }
        let clicked = lastClickedReadingNode
        lastClickedReadingNode = nil
        if let sym = graphSymbol, focusAnim == nil,
           let id = atlasScene.foldToggleTarget(at: screenToWorld(viewPoint), graphSymbol: sym)
        {
            toggleFold([id], anchor: id)
            return
        }
        guard isReadingOpen, let sym = graphSymbol else {
            handleClick(at: viewPoint)
            return
        }
        flushPendingSceneUpdate()
        cancelTransition()
        let nodes = atlasScene.symbolNeighborhood(for: sym)?.nodes ?? []
        let fromClick1 = animation != nil
            && clicked?.symbol == sym
            && hypot(viewPoint.x - clicked!.point.x, viewPoint.y - clicked!.point.y) < Self.clickThreshold * 2
        let node: SymbolGraphNode?
        if fromClick1, let clickedID = clicked?.nodeID {
            node = nodes.first(where: { $0.id == clickedID })
        } else {
            let world = screenToWorld(viewPoint)
            node = (world.x.isFinite && world.y.isFinite)
                ? nodes.first(where: { $0.frame.contains(world) })
                : nil
        }
        guard let node, let target = readingStepIndex(matching: node) else { return }
        let targetGraphID = Self.readingPrefix + reviewSteps[target].id
        guard graphSymbol != targetGraphID else { return }
        if fromClick1, let prev = backStack.last, prev.graphSymbol == sym {
            // note: undo click 1's in-flight focus zoom so Ctrl-O returns to the pre-double-click view
            backStack.removeLast()
            stopAnimation()
            center = prev.center
            scale = prev.scale
        }
        openReading(stepIndex: target)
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
        if event.clickCount == 2 {
            owner?.handleDoubleClick(at: loc)
        } else {
            owner?.handleClick(at: loc)
        }
    }
}
