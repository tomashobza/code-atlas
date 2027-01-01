import AppKit

final class ControlsPanelView: NSVisualEffectView {
    static let orderedLayers: [FileLayer] = [.source, .tests, .fixtures, .stories]

    var onJumpBack: (() -> Void)?
    var onJumpForward: (() -> Void)?
    var onExitGraph: (() -> Void)?
    var onZoomOut: (() -> Void)?
    var onZoomReset: (() -> Void)?
    var onFind: (() -> Void)?
    var onZoomIn: (() -> Void)?
    var onToggleLayer: ((FileLayer, Bool) -> Void)?
    var onShowAllLayers: (() -> Void)?
    var onExpandedChanged: ((Bool) -> Void)?
    /// Review stepping: -1 previous, +1 next.
    var onReviewStep: ((Int) -> Void)?

    private let reviewRow = NSStackView(views: [])
    private let reviewLabel = NSTextField(labelWithString: "")
    private let reviewReasonLabel = NSTextField(labelWithString: "")
    private let reviewPrevButton = ControlsPanelView.makeIconButton(
        symbol: "chevron.up", tooltip: "Previous change (P)", identifier: "review-prev-button")
    private let reviewNextButton = ControlsPanelView.makeIconButton(
        symbol: "chevron.down", tooltip: "Next change (N)", identifier: "review-next-button")
    private var lastReviewText: String? = "__uninitialized__"

    var reviewText: String? { reviewRow.isHidden ? nil : reviewLabel.stringValue }
    var reviewReasonText: String? { reviewReasonLabel.isHidden ? nil : reviewReasonLabel.stringValue }

    /// Shows where the reviewer is in the change, or hides the row when there is nothing to review.
    func updateReview(text: String?, reason: String?, canPrevious: Bool, canNext: Bool) {
        reviewPrevButton.isEnabled = canPrevious
        reviewNextButton.isEnabled = canNext
        if reviewReasonLabel.stringValue != (reason ?? "") || reviewReasonLabel.isHidden != (reason == nil) {
            reviewReasonLabel.stringValue = reason ?? ""
            reviewReasonLabel.isHidden = reason == nil
        }
        guard text != lastReviewText else { return }
        lastReviewText = text
        reviewRow.isHidden = text == nil
        reviewLabel.stringValue = text ?? ""
        reviewLabel.setAccessibilityValue(text)
    }

    @objc private func reviewPrevClicked() { onReviewStep?(-1) }
    @objc private func reviewNextClicked() { onReviewStep?(1) }

    private func setupReviewRow() {
        reviewLabel.font = .monospacedDigitSystemFont(ofSize: 11, weight: .medium)
        reviewLabel.textColor = .labelColor
        reviewLabel.lineBreakMode = .byTruncatingMiddle
        reviewLabel.setAccessibilityLabel("Review progress")
        reviewLabel.setAccessibilityIdentifier("review-progress-label")
        reviewLabel.widthAnchor.constraint(lessThanOrEqualToConstant: 520).isActive = true
        reviewPrevButton.target = self
        reviewPrevButton.action = #selector(reviewPrevClicked)
        reviewNextButton.target = self
        reviewNextButton.action = #selector(reviewNextClicked)
        reviewRow.setViews([reviewPrevButton, reviewNextButton, reviewLabel], in: .leading)
        reviewRow.orientation = .horizontal
        reviewRow.alignment = .centerY
        reviewRow.spacing = 4
        reviewRow.isHidden = true
        reviewReasonLabel.font = .systemFont(ofSize: 10.5)
        reviewReasonLabel.textColor = .secondaryLabelColor
        reviewReasonLabel.lineBreakMode = .byTruncatingTail
        reviewReasonLabel.setAccessibilityLabel("Why this change is read now")
        reviewReasonLabel.setAccessibilityIdentifier("review-reason-label")
        reviewReasonLabel.widthAnchor.constraint(lessThanOrEqualToConstant: 560).isActive = true
        reviewReasonLabel.isHidden = true
    }

    private(set) var isExpanded = false
    private(set) var isBusy = false

    let backButton: NSButton
    let forwardButton: NSButton
    private let graphContextSeparator: NSView
    let graphContextButton: NSButton
    let zoomOutButton: NSButton
    let zoomResetButton: NSButton
    let zoomInButton: NSButton
    private let findButton = ControlsPanelView.makeIconButton(
        symbol: "magnifyingglass", tooltip: "Find Files and Folders (⌘F)", identifier: "hud-find-button")
    let disclosureButton: NSButton
    let showAllButton: NSButton

    private let drawerContainer: NSStackView
    private let busySpinner: NSProgressIndicator
    private let busyLabel: NSTextField
    private var layerCheckboxes: [FileLayer: NSButton] = [:]
    private var layerCountLabels: [FileLayer: NSTextField] = [:]
    private var layerByTag: [Int: FileLayer] = [:]

    // Cached header state to avoid redundant AppKit invalidations during gestures
    private var lastZoomPercent: Int = -1
    private var lastBackEnabled: Bool?
    private var lastForwardEnabled: Bool?
    private var lastGraphTitle: String? = "__uninitialized__"
    private var hasActiveFilters = false

    override init(frame frameRect: NSRect) {
        self.backButton = Self.makeIconButton(symbol: "chevron.left", tooltip: "Jump Back (⌃O)", identifier: "hud-back-button")
        self.forwardButton = Self.makeIconButton(symbol: "chevron.right", tooltip: "Jump Forward (⌃I)", identifier: "hud-forward-button")
        self.graphContextSeparator = Self.makeVerticalSeparator()
        self.graphContextButton = NSButton(title: "", target: nil, action: nil)
        self.zoomOutButton = Self.makeIconButton(symbol: "minus", tooltip: "Zoom Out (-)", identifier: "hud-zoom-out-button")
        self.zoomResetButton = NSButton(title: "100%", target: nil, action: nil)
        self.zoomInButton = Self.makeIconButton(symbol: "plus", tooltip: "Zoom In (+)", identifier: "hud-zoom-in-button")
        self.disclosureButton = Self.makeIconButton(symbol: "slider.horizontal.3", tooltip: "Toggle Controls & Help (?)", identifier: "controls-disclosure-button")
        self.showAllButton = NSButton(title: "Show all", target: nil, action: nil)
        self.drawerContainer = NSStackView(views: [])
        self.busySpinner = NSProgressIndicator(frame: .zero)
        self.busyLabel = NSTextField(labelWithString: "Updating…")

        super.init(frame: frameRect)
        setupView()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    // note: swallows trackpad/mouse events over the HUD/panel so they never bubble to canvas/window
    override func scrollWheel(with event: NSEvent) {}
    override func magnify(with event: NSEvent) {}
    override func smartMagnify(with event: NSEvent) {}
    override func swipe(with event: NSEvent) {}
    override func mouseDown(with event: NSEvent) {}

    func toggleButton(for layer: FileLayer) -> NSButton? {
        layerCheckboxes[layer]
    }

    func countText(for layer: FileLayer) -> String? {
        layerCountLabels[layer]?.stringValue
    }

    var isDrawerVisible: Bool {
        !drawerContainer.isHidden
    }

    func setExpanded(_ expanded: Bool) {
        guard isExpanded != expanded else { return }
        isExpanded = expanded
        drawerContainer.isHidden = !expanded
        updateDisclosureAppearance()
        onExpandedChanged?(expanded)
    }

    func toggleExpanded() {
        setExpanded(!isExpanded)
    }

    func setBusy(_ busy: Bool) {
        guard isBusy != busy else { return }
        isBusy = busy
        busySpinner.isHidden = !busy
        busyLabel.isHidden = !busy
        if busy {
            busySpinner.startAnimation(nil)
        } else {
            busySpinner.stopAnimation(nil)
        }
    }

    func updateNavigation(canBack: Bool, canForward: Bool, graphTitle: String?, zoomPercent: Int) {
        if lastBackEnabled != canBack {
            lastBackEnabled = canBack
            backButton.isEnabled = canBack
        }

        if lastForwardEnabled != canForward {
            lastForwardEnabled = canForward
            forwardButton.isEnabled = canForward
        }

        if lastGraphTitle != graphTitle {
            lastGraphTitle = graphTitle
            if let title = graphTitle {
                graphContextButton.title = "← \(title)"
                graphContextButton.isHidden = false
                graphContextSeparator.isHidden = false
            } else {
                graphContextButton.isHidden = true
                graphContextSeparator.isHidden = true
            }
        }

        if lastZoomPercent != zoomPercent {
            lastZoomPercent = zoomPercent
            zoomResetButton.title = "\(zoomPercent)%"
            zoomResetButton.setAccessibilityValue("\(zoomPercent) percent")
        }
    }

    func updateLayers(counts: [FileLayer: Int], hidden: Set<FileLayer>) {
        hasActiveFilters = !hidden.isEmpty
        showAllButton.isHidden = hidden.isEmpty
        updateDisclosureAppearance()

        for layer in Self.orderedLayers {
            let count = counts[layer] ?? 0
            let isVisible = !hidden.contains(layer)
            if let checkbox = layerCheckboxes[layer] {
                checkbox.state = isVisible ? .on : .off
                let noun = count == 1 ? "file" : "files"
                checkbox.setAccessibilityLabel("\(layer.title), \(count) \(noun)")
            }
            layerCountLabels[layer]?.stringValue = "\(count)"
        }
    }

    // MARK: - Setup

    private func setupView() {
        material = .hudWindow
        blendingMode = .withinWindow
        state = .active
        wantsLayer = true
        layer?.cornerRadius = 10
        layer?.masksToBounds = true
        layer?.borderWidth = 0.5
        layer?.borderColor = NSColor.separatorColor.cgColor

        setAccessibilityRole(.group)
        setAccessibilityLabel("Navigation and Atlas Controls")
        setAccessibilityIdentifier("atlas-controls-panel")

        backButton.target = self
        backButton.action = #selector(backClicked)

        forwardButton.target = self
        forwardButton.action = #selector(forwardClicked)

        graphContextButton.bezelStyle = .recessed
        graphContextButton.isBordered = false
        graphContextButton.font = .systemFont(ofSize: 11, weight: .medium)
        graphContextButton.target = self
        graphContextButton.action = #selector(exitGraphClicked)
        graphContextButton.toolTip = "Return to Code Atlas (Esc)"
        graphContextButton.setAccessibilityIdentifier("hud-exit-graph-button")
        graphContextButton.refusesFirstResponder = true
        graphContextButton.isHidden = true
        graphContextSeparator.isHidden = true

        zoomOutButton.target = self
        zoomOutButton.action = #selector(zoomOutClicked)

        zoomResetButton.bezelStyle = .recessed
        zoomResetButton.isBordered = false
        zoomResetButton.font = .monospacedDigitSystemFont(ofSize: 11, weight: .medium)
        zoomResetButton.target = self
        zoomResetButton.action = #selector(zoomResetClicked)
        zoomResetButton.toolTip = "Fit View (0)"
        zoomResetButton.setAccessibilityLabel("Reset Zoom and Fit View")
        zoomResetButton.setAccessibilityIdentifier("hud-zoom-reset-button")
        zoomResetButton.refusesFirstResponder = true
        zoomResetButton.widthAnchor.constraint(greaterThanOrEqualToConstant: 44).isActive = true

        zoomInButton.target = self
        zoomInButton.action = #selector(zoomInClicked)

        findButton.target = self
        findButton.action = #selector(findClicked)
        disclosureButton.target = self
        disclosureButton.action = #selector(disclosureClicked)
        disclosureButton.setAccessibilityRole(.disclosureTriangle)

        let headerStack = NSStackView(views: [
            backButton,
            forwardButton,
            graphContextSeparator,
            graphContextButton,
            Self.makeVerticalSeparator(),
            zoomOutButton,
            zoomResetButton,
            zoomInButton,
            Self.makeVerticalSeparator(),
            findButton,
            disclosureButton,
        ])
        headerStack.orientation = .horizontal
        headerStack.alignment = .centerY
        headerStack.spacing = 4

        setupDrawer()

        setupReviewRow()
        let rootStack = NSStackView(views: [headerStack, reviewRow, reviewReasonLabel, drawerContainer])
        rootStack.orientation = .vertical
        rootStack.alignment = .leading
        rootStack.spacing = 8
        rootStack.translatesAutoresizingMaskIntoConstraints = false

        addSubview(rootStack)
        NSLayoutConstraint.activate([
            rootStack.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 8),
            rootStack.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -8),
            rootStack.topAnchor.constraint(equalTo: topAnchor, constant: 6),
            rootStack.bottomAnchor.constraint(equalTo: bottomAnchor, constant: -6),
            drawerContainer.widthAnchor.constraint(greaterThanOrEqualToConstant: 236),
            drawerContainer.widthAnchor.constraint(equalTo: rootStack.widthAnchor),
        ])

        updateDisclosureAppearance()
    }

    private func setupDrawer() {
        drawerContainer.orientation = .vertical
        drawerContainer.alignment = .leading
        drawerContainer.spacing = 8
        drawerContainer.isHidden = true
        drawerContainer.setAccessibilityIdentifier("controls-drawer")

        let topSep = Self.makeHorizontalSeparator()
        drawerContainer.addArrangedSubview(topSep)
        topSep.widthAnchor.constraint(equalTo: drawerContainer.widthAnchor).isActive = true

        // Layers section header
        let layersTitle = Self.makeSectionHeader("LAYERS")

        busySpinner.style = .spinning
        busySpinner.controlSize = .mini
        busySpinner.isDisplayedWhenStopped = false
        busySpinner.isHidden = true

        busyLabel.font = .systemFont(ofSize: 10, weight: .medium)
        busyLabel.textColor = .secondaryLabelColor
        busyLabel.isHidden = true

        showAllButton.bezelStyle = .recessed
        showAllButton.isBordered = false
        showAllButton.font = .systemFont(ofSize: 10.5, weight: .medium)
        showAllButton.contentTintColor = .controlAccentColor
        showAllButton.target = self
        showAllButton.action = #selector(showAllClicked)
        showAllButton.toolTip = "Show all file layers"
        showAllButton.setAccessibilityIdentifier("layers-show-all-button")
        showAllButton.refusesFirstResponder = true
        showAllButton.isHidden = true

        let spacer = NSView(frame: .zero)
        spacer.setContentHuggingPriority(.defaultLow, for: .horizontal)

        let layersHeaderRow = NSStackView(views: [layersTitle, busySpinner, busyLabel, spacer, showAllButton])
        layersHeaderRow.orientation = .horizontal
        layersHeaderRow.alignment = .centerY
        layersHeaderRow.spacing = 4
        drawerContainer.addArrangedSubview(layersHeaderRow)
        layersHeaderRow.widthAnchor.constraint(equalTo: drawerContainer.widthAnchor).isActive = true

        // Layer checkboxes
        let layersStack = NSStackView(views: [])
        layersStack.orientation = .vertical
        layersStack.alignment = .leading
        layersStack.spacing = 4

        for (idx, layer) in Self.orderedLayers.enumerated() {
            let checkbox = NSButton(checkboxWithTitle: layer.title, target: self, action: #selector(layerCheckboxClicked(_:)))
            checkbox.state = .on
            checkbox.font = .systemFont(ofSize: 11.5, weight: .regular)
            checkbox.tag = idx
            checkbox.refusesFirstResponder = true
            checkbox.setAccessibilityIdentifier("layer-checkbox-\(layer)")
            layerCheckboxes[layer] = checkbox
            layerByTag[idx] = layer

            let countLabel = NSTextField(labelWithString: "0")
            countLabel.font = .monospacedDigitSystemFont(ofSize: 11, weight: .regular)
            countLabel.textColor = .secondaryLabelColor
            countLabel.alignment = .right
            countLabel.setContentHuggingPriority(.required, for: .horizontal)
            layerCountLabels[layer] = countLabel

            let rowSpacer = NSView(frame: .zero)
            rowSpacer.setContentHuggingPriority(.defaultLow, for: .horizontal)

            let row = NSStackView(views: [checkbox, rowSpacer, countLabel])
            row.orientation = .horizontal
            row.alignment = .centerY
            row.spacing = 6
            layersStack.addArrangedSubview(row)
            row.widthAnchor.constraint(equalTo: layersStack.widthAnchor).isActive = true
        }

        drawerContainer.addArrangedSubview(layersStack)
        layersStack.widthAnchor.constraint(equalTo: drawerContainer.widthAnchor).isActive = true

        // Controls / Help section
        let midSep = Self.makeHorizontalSeparator()
        drawerContainer.addArrangedSubview(midSep)
        midSep.widthAnchor.constraint(equalTo: drawerContainer.widthAnchor).isActive = true

        let helpTitle = Self.makeSectionHeader("CONTROLS")
        drawerContainer.addArrangedSubview(helpTitle)

        var shortcuts: [(String, String)] = [
            ("Pan", "Drag / 2-finger scroll"),
            ("Pan vertically", "⇧Scroll"),
            ("Zoom", "Pinch / ⌘Scroll / + −"),
            ("Fit / 100%", "0 / 1"),
            ("Focus symbol", "Click symbol / Esc"),
            ("Expand block", "E / ⇧E all / click ▸"),
            ("Review changes", "N next / P prev / M map / R read"),
            ("Read related change", "G over block / double-click"),
            ("History", "⌃O / ⌃I  or  ⌘[ / ⌘]"),
            ("Toggle panel", "?"),
        ]
        if Viewer.isFlowEnabled {
            shortcuts.insert(("Flow", "F toggle / 1 2 3 layout"), at: 6)
        }

        let helpStack = NSStackView(views: [])
        helpStack.orientation = .vertical
        helpStack.alignment = .leading
        helpStack.spacing = 3

        for (action, binding) in shortcuts {
            let actionLabel = NSTextField(labelWithString: action)
            actionLabel.font = .systemFont(ofSize: 10.5, weight: .medium)
            actionLabel.textColor = .labelColor
            actionLabel.setContentHuggingPriority(.required, for: .horizontal)

            let bindingLabel = NSTextField(labelWithString: binding)
            bindingLabel.font = .monospacedSystemFont(ofSize: 10, weight: .regular)
            bindingLabel.textColor = .secondaryLabelColor
            bindingLabel.alignment = .right
            bindingLabel.setContentHuggingPriority(.required, for: .horizontal)

            let rowSpacer = NSView(frame: .zero)
            rowSpacer.setContentHuggingPriority(.defaultLow, for: .horizontal)

            let row = NSStackView(views: [actionLabel, rowSpacer, bindingLabel])
            row.orientation = .horizontal
            row.alignment = .firstBaseline
            row.spacing = 8
            helpStack.addArrangedSubview(row)
            row.widthAnchor.constraint(equalTo: helpStack.widthAnchor).isActive = true
        }

        drawerContainer.addArrangedSubview(helpStack)
        helpStack.widthAnchor.constraint(equalTo: drawerContainer.widthAnchor).isActive = true
    }

    private func updateDisclosureAppearance() {
        let symbolName = isExpanded ? "chevron.up" : "slider.horizontal.3"
        let desc = isExpanded ? "Collapse Controls and Help" : "Expand Controls and Help"
        disclosureButton.image = NSImage(systemSymbolName: symbolName, accessibilityDescription: desc)
        disclosureButton.setAccessibilityLabel(desc)
        disclosureButton.setAccessibilityValue(isExpanded ? 1 : 0)
        disclosureButton.contentTintColor = hasActiveFilters ? .controlAccentColor : nil
    }

    // MARK: - Actions

    @objc private func backClicked() { onJumpBack?() }
    @objc private func forwardClicked() { onJumpForward?() }
    @objc private func exitGraphClicked() { onExitGraph?() }
    @objc private func zoomOutClicked() { onZoomOut?() }
    @objc private func zoomResetClicked() { onZoomReset?() }
    @objc private func findClicked() { onFind?() }
    @objc private func zoomInClicked() { onZoomIn?() }
    @objc private func disclosureClicked() { toggleExpanded() }
    @objc private func showAllClicked() { onShowAllLayers?() }

    @objc private func layerCheckboxClicked(_ sender: NSButton) {
        guard let layer = layerByTag[sender.tag] else { return }
        onToggleLayer?(layer, sender.state == .on)
    }

    // MARK: - Helpers

    private static func makeIconButton(symbol: String, tooltip: String, identifier: String) -> NSButton {
        let button = NSButton(frame: .zero)
        button.bezelStyle = .recessed
        button.isBordered = false
        button.image = NSImage(systemSymbolName: symbol, accessibilityDescription: tooltip)
        button.imagePosition = .imageOnly
        button.symbolConfiguration = NSImage.SymbolConfiguration(pointSize: 12, weight: .medium)
        button.toolTip = tooltip
        button.setAccessibilityLabel(tooltip)
        button.setAccessibilityIdentifier(identifier)
        button.refusesFirstResponder = true
        button.widthAnchor.constraint(equalToConstant: 24).isActive = true
        button.heightAnchor.constraint(equalToConstant: 22).isActive = true
        return button
    }

    private static func makeVerticalSeparator() -> NSView {
        let sep = NSBox(frame: .zero)
        sep.boxType = .separator
        sep.translatesAutoresizingMaskIntoConstraints = false
        sep.widthAnchor.constraint(equalToConstant: 1).isActive = true
        sep.heightAnchor.constraint(equalToConstant: 16).isActive = true
        return sep
    }

    private static func makeHorizontalSeparator() -> NSView {
        let sep = NSBox(frame: .zero)
        sep.boxType = .separator
        sep.translatesAutoresizingMaskIntoConstraints = false
        sep.heightAnchor.constraint(equalToConstant: 1).isActive = true
        return sep
    }

    private static func makeSectionHeader(_ text: String) -> NSTextField {
        let label = NSTextField(labelWithString: text)
        label.font = .systemFont(ofSize: 9.5, weight: .semibold)
        label.textColor = .secondaryLabelColor
        return label
    }
}

final class EmptyFilterStateView: NSVisualEffectView {
    var onShowAllLayers: (() -> Void)?

    let showAllButton: NSButton
    private let titleLabel: NSTextField
    private let detailLabel: NSTextField

    override init(frame frameRect: NSRect) {
        self.titleLabel = NSTextField(labelWithString: "All files hidden")
        self.detailLabel = NSTextField(labelWithString: "Enable a layer to show files on the map.")
        self.showAllButton = NSButton(title: "Show All Layers", target: nil, action: nil)
        super.init(frame: frameRect)
        setupView()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    override func scrollWheel(with event: NSEvent) {}
    override func magnify(with event: NSEvent) {}
    override func smartMagnify(with event: NSEvent) {}
    override func swipe(with event: NSEvent) {}
    override func mouseDown(with event: NSEvent) {}

    func update(hiddenFileCount: Int) {
        let noun = hiddenFileCount == 1 ? "file" : "files"
        detailLabel.stringValue = "\(hiddenFileCount) \(noun) hidden by layer filters."
    }

    private func setupView() {
        material = .hudWindow
        blendingMode = .withinWindow
        state = .active
        wantsLayer = true
        layer?.cornerRadius = 12
        layer?.masksToBounds = true
        layer?.borderWidth = 0.5
        layer?.borderColor = NSColor.separatorColor.cgColor
        isHidden = true

        setAccessibilityRole(.group)
        setAccessibilityLabel("All files hidden")
        setAccessibilityIdentifier("empty-filter-state")

        let iconView = NSImageView(frame: .zero)
        iconView.image = NSImage(systemSymbolName: "eye.slash", accessibilityDescription: nil)
        iconView.symbolConfiguration = NSImage.SymbolConfiguration(pointSize: 20, weight: .medium)
        iconView.contentTintColor = .secondaryLabelColor

        titleLabel.font = .systemFont(ofSize: 14, weight: .semibold)
        titleLabel.textColor = .labelColor
        titleLabel.alignment = .center

        detailLabel.font = .systemFont(ofSize: 12, weight: .regular)
        detailLabel.textColor = .secondaryLabelColor
        detailLabel.alignment = .center

        showAllButton.bezelStyle = .rounded
        showAllButton.controlSize = .regular
        showAllButton.target = self
        showAllButton.action = #selector(showAllClicked)
        showAllButton.refusesFirstResponder = true
        showAllButton.setAccessibilityIdentifier("empty-state-show-all-button")

        let stack = NSStackView(views: [iconView, titleLabel, detailLabel, showAllButton])
        stack.orientation = .vertical
        stack.alignment = .centerX
        stack.spacing = 8
        stack.translatesAutoresizingMaskIntoConstraints = false

        addSubview(stack)
        NSLayoutConstraint.activate([
            stack.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 24),
            stack.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -24),
            stack.topAnchor.constraint(equalTo: topAnchor, constant: 20),
            stack.bottomAnchor.constraint(equalTo: bottomAnchor, constant: -20),
        ])
    }

    @objc private func showAllClicked() {
        onShowAllLayers?()
    }
}
