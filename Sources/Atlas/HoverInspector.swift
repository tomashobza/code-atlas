import AppKit
import CoreGraphics
import QuartzCore

struct AtlasHoverInfo: Equatable {
    let target: AtlasHitTarget?
    let name: String
    let kind: String
    let location: String
    let hint: String
    let accentColor: NSColor
    let highlightWorldRect: CGRect?
    let isClickable: Bool

    static func == (lhs: AtlasHoverInfo, rhs: AtlasHoverInfo) -> Bool {
        lhs.target == rhs.target
            && lhs.name == rhs.name
            && lhs.kind == rhs.kind
            && lhs.location == rhs.location
            && lhs.hint == rhs.hint
            && lhs.highlightWorldRect == rhs.highlightWorldRect
            && lhs.isClickable == rhs.isClickable
    }
}

final class HoverInspectorView: NSView {
    private let highlightLayer = CAShapeLayer()
    private let cardView = NSView(frame: .zero)
    private let accentBar = NSView(frame: .zero)
    private let kindBadge = NSTextField(labelWithString: "")
    private let nameLabel = NSTextField(labelWithString: "")
    private let locationLabel = NSTextField(labelWithString: "")
    private let hintLabel = NSTextField(labelWithString: "")

    private(set) var currentInfo: AtlasHoverInfo?
    private var showingPointerCursor = false

    var isTooltipVisible: Bool { !cardView.isHidden }
    var tooltipFrame: CGRect { cardView.frame }

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        setupLayersAndCard()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    // note: never intercept mouse/trackpad events destined for canvas or HUD
    override func hitTest(_ point: NSPoint) -> NSView? { nil }

    private func setupLayersAndCard() {
        wantsLayer = true
        layer?.masksToBounds = false

        highlightLayer.fillColor = nil
        highlightLayer.strokeColor = nil
        highlightLayer.lineWidth = 1.5
        highlightLayer.isHidden = true
        layer?.addSublayer(highlightLayer)

        cardView.wantsLayer = true
        cardView.layer?.backgroundColor = NSColor(srgbRed: 0.052, green: 0.072, blue: 0.110, alpha: 0.96).cgColor
        cardView.layer?.cornerRadius = 8
        cardView.layer?.masksToBounds = true
        cardView.layer?.borderWidth = 0.9
        cardView.layer?.borderColor = NSColor(srgbRed: 0.36, green: 0.48, blue: 0.66, alpha: 0.58).cgColor
        cardView.isHidden = true

        accentBar.wantsLayer = true
        accentBar.translatesAutoresizingMaskIntoConstraints = false

        kindBadge.font = .monospacedSystemFont(ofSize: 9.5, weight: .bold)
        kindBadge.alignment = .center
        kindBadge.wantsLayer = true
        kindBadge.layer?.cornerRadius = 3.5
        kindBadge.layer?.masksToBounds = true
        kindBadge.setContentHuggingPriority(.required, for: .horizontal)
        kindBadge.setContentCompressionResistancePriority(.required, for: .horizontal)

        nameLabel.font = .monospacedSystemFont(ofSize: 12.0, weight: .semibold)
        nameLabel.textColor = NSColor(srgbRed: 0.94, green: 0.97, blue: 1.00, alpha: 1.0)
        nameLabel.lineBreakMode = .byTruncatingTail
        nameLabel.maximumNumberOfLines = 1

        locationLabel.font = .monospacedSystemFont(ofSize: 10.5, weight: .regular)
        locationLabel.textColor = NSColor(srgbRed: 0.68, green: 0.77, blue: 0.88, alpha: 1.0)
        locationLabel.lineBreakMode = .byTruncatingMiddle
        locationLabel.maximumNumberOfLines = 1

        hintLabel.font = .systemFont(ofSize: 10.0, weight: .medium)
        hintLabel.textColor = NSColor(srgbRed: 0.52, green: 0.63, blue: 0.76, alpha: 1.0)
        hintLabel.lineBreakMode = .byTruncatingTail
        hintLabel.maximumNumberOfLines = 1

        let topRow = NSStackView(views: [kindBadge, nameLabel])
        topRow.orientation = .horizontal
        topRow.alignment = .centerY
        topRow.spacing = 6

        let contentStack = NSStackView(views: [topRow, locationLabel, hintLabel])
        contentStack.orientation = .vertical
        contentStack.alignment = .leading
        contentStack.spacing = 2.5
        contentStack.translatesAutoresizingMaskIntoConstraints = false

        cardView.addSubview(accentBar)
        cardView.addSubview(contentStack)
        addSubview(cardView)

        NSLayoutConstraint.activate([
            accentBar.leadingAnchor.constraint(equalTo: cardView.leadingAnchor),
            accentBar.topAnchor.constraint(equalTo: cardView.topAnchor),
            accentBar.bottomAnchor.constraint(equalTo: cardView.bottomAnchor),
            accentBar.widthAnchor.constraint(equalToConstant: 3.5),

            contentStack.leadingAnchor.constraint(equalTo: accentBar.trailingAnchor, constant: 8),
            contentStack.trailingAnchor.constraint(equalTo: cardView.trailingAnchor, constant: -10),
            contentStack.topAnchor.constraint(equalTo: cardView.topAnchor, constant: 6),
            contentStack.bottomAnchor.constraint(equalTo: cardView.bottomAnchor, constant: -6),
        ])
    }

    func update(
        info: AtlasHoverInfo?,
        cursorPoint: CGPoint,
        worldToScreen: (CGPoint) -> CGPoint,
        avoidRect: CGRect
    ) {
        guard let info else {
            clear()
            return
        }

        let contentChanged = currentInfo != info
        currentInfo = info

        if contentChanged {
            let accent = info.accentColor.usingColorSpace(.sRGB) ?? info.accentColor
            accentBar.layer?.backgroundColor = accent.cgColor

            kindBadge.stringValue = " \(info.kind.uppercased()) "
            kindBadge.textColor = Self.liftColor(accent, towardWhite: 0.45)
            kindBadge.layer?.backgroundColor = accent.withAlphaComponent(0.20).cgColor

            nameLabel.stringValue = info.name
            locationLabel.stringValue = info.location
            locationLabel.isHidden = info.location.isEmpty
            hintLabel.stringValue = info.hint
            hintLabel.isHidden = info.hint.isEmpty

            cardView.layer?.borderColor = accent.withAlphaComponent(0.45).cgColor
        }

        updateHighlight(worldRect: info.highlightWorldRect, accentColor: info.accentColor, worldToScreen: worldToScreen)
        positionCard(near: cursorPoint, avoidRect: avoidRect)
        cardView.isHidden = false
        updateCursor(clickable: info.isClickable)
    }

    func clear() {
        currentInfo = nil
        cardView.isHidden = true
        highlightLayer.isHidden = true
        highlightLayer.path = nil
        updateCursor(clickable: false)
    }

    private func updateHighlight(
        worldRect: CGRect?,
        accentColor: NSColor,
        worldToScreen: (CGPoint) -> CGPoint
    ) {
        guard let worldRect, !worldRect.isNull, !worldRect.isEmpty else {
            highlightLayer.isHidden = true
            highlightLayer.path = nil
            return
        }

        let p0 = worldToScreen(CGPoint(x: worldRect.minX, y: worldRect.minY))
        let p1 = worldToScreen(CGPoint(x: worldRect.maxX, y: worldRect.maxY))
        let viewRect = CGRect(
            x: min(p0.x, p1.x),
            y: min(p0.y, p1.y),
            width: abs(p1.x - p0.x),
            height: abs(p1.y - p0.y)
        ).insetBy(dx: -1.5, dy: -1.5)

        guard viewRect.width >= 2, viewRect.height >= 2, viewRect.intersects(bounds) else {
            highlightLayer.isHidden = true
            highlightLayer.path = nil
            return
        }

        let clipped = viewRect.intersection(bounds.insetBy(dx: -4, dy: -4))
        let radius = min(6.0, min(clipped.width, clipped.height) * 0.25)

        CATransaction.begin()
        CATransaction.setDisableActions(true)
        highlightLayer.path = CGPath(roundedRect: clipped, cornerWidth: radius, cornerHeight: radius, transform: nil)
        highlightLayer.strokeColor = accentColor.withAlphaComponent(0.88).cgColor
        highlightLayer.fillColor = accentColor.withAlphaComponent(0.08).cgColor
        highlightLayer.isHidden = false
        CATransaction.commit()
    }

    private func positionCard(near cursor: CGPoint, avoidRect: CGRect) {
        let maxW: CGFloat = min(380, max(180, bounds.width - 24))
        let badgeW = ceil((kindBadge.stringValue as NSString).size(withAttributes: [.font: kindBadge.font!]).width) + 4
        let nameW = ceil((nameLabel.stringValue as NSString).size(withAttributes: [.font: nameLabel.font!]).width)
        let locW = locationLabel.isHidden ? 0 : ceil((locationLabel.stringValue as NSString).size(withAttributes: [.font: locationLabel.font!]).width)
        let hintW = hintLabel.isHidden ? 0 : ceil((hintLabel.stringValue as NSString).size(withAttributes: [.font: hintLabel.font!]).width)

        let desiredW = min(maxW, max(badgeW + 6 + nameW, max(locW, hintW)) + 26)
        let lineCount = 1 + (locationLabel.isHidden ? 0 : 1) + (hintLabel.isHidden ? 0 : 1)
        let desiredH: CGFloat = lineCount == 3 ? 54 : (lineCount == 2 ? 39 : 26)

        let offset: CGFloat = 15
        let margin: CGFloat = 10

        // Prefer bottom-right of cursor (AppKit y grows upward: bottom-right means x + offset, y - offset - h)
        var x = cursor.x + offset
        var y = cursor.y - offset - desiredH

        if x + desiredW > bounds.maxX - margin {
            x = cursor.x - offset - desiredW
        }
        if y < bounds.minY + margin {
            y = cursor.y + offset
        }

        x = min(max(x, bounds.minX + margin), max(bounds.minX + margin, bounds.maxX - desiredW - margin))
        y = min(max(y, bounds.minY + margin), max(bounds.minY + margin, bounds.maxY - desiredH - margin))

        var frame = CGRect(x: round(x), y: round(y), width: ceil(desiredW), height: desiredH)
        if !avoidRect.isEmpty && frame.intersects(avoidRect.insetBy(dx: -6, dy: -6)) {
            let belowHUDY = avoidRect.minY - desiredH - 8
            if belowHUDY >= bounds.minY + margin {
                frame.origin.y = round(belowHUDY)
            } else {
                frame.origin.x = round(min(bounds.maxX - desiredW - margin, avoidRect.maxX + 8))
            }
        }
        cardView.frame = frame
    }

    private func updateCursor(clickable: Bool) {
        guard clickable != showingPointerCursor else { return }
        showingPointerCursor = clickable
        if clickable {
            NSCursor.pointingHand.set()
        } else {
            NSCursor.arrow.set()
        }
    }

    private static func liftColor(_ color: NSColor, towardWhite fraction: CGFloat) -> NSColor {
        let c = color.usingColorSpace(.sRGB) ?? color
        let t = min(max(fraction, 0), 1)
        return NSColor(
            srgbRed: c.redComponent + (1 - c.redComponent) * t,
            green: c.greenComponent + (1 - c.greenComponent) * t,
            blue: c.blueComponent + (1 - c.blueComponent) * t,
            alpha: 1.0
        )
    }
}
