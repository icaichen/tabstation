import AppKit

// MARK: - Action Pill Button

/// A tactile macOS-style micro-action button with smooth rounded hover highlight.
final class ActionPillButton: NSButton {

    private static var symbolCache: [String: NSImage] = [:]

    private static func cachedSymbol(_ name: String, pointSize: CGFloat, description: String) -> NSImage? {
        let key = "\(name)-\(pointSize)"
        if let existing = symbolCache[key] {
            return existing
        }
        let config = NSImage.SymbolConfiguration(pointSize: pointSize, weight: .semibold)
        let img = NSImage(systemSymbolName: name, accessibilityDescription: description)?.withSymbolConfiguration(config)
        if let img {
            symbolCache[key] = img
        }
        return img
    }

    var isDestructive = false
    private var isHovered = false {
        didSet {
            if oldValue != isHovered {
                updateVisuals()
            }
        }
    }
    private var tracking: NSTrackingArea?

    init(symbol: String, tip: String, isDestructive: Bool = false) {
        super.init(frame: .zero)
        self.isDestructive = isDestructive
        self.toolTip = tip
        isBordered = false
        bezelStyle = .regularSquare
        imagePosition = .imageOnly
        imageScaling = .scaleProportionallyUpOrDown
        wantsLayer = true
        layer?.cornerRadius = 5
        layer?.cornerCurve = .continuous
        layer?.masksToBounds = true

        image = Self.cachedSymbol(symbol, pointSize: isDestructive ? 9.5 : 10.5, description: tip)
        updateVisuals()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        updateVisuals()
    }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let tracking { removeTrackingArea(tracking) }
        let area = NSTrackingArea(
            rect: bounds,
            options: [.mouseEnteredAndExited, .activeAlways, .inVisibleRect],
            owner: self
        )
        addTrackingArea(area)
        tracking = area
    }

    override func mouseEntered(with event: NSEvent) {
        isHovered = true
    }

    override func mouseExited(with event: NSEvent) {
        isHovered = false
    }

    func resetHover() {
        isHovered = false
    }

    private func updateVisuals() {
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        let labelColor = Theme.hoverPillText
        if isHovered {
            if isDestructive {
                layer?.backgroundColor = NSColor.systemRed.withAlphaComponent(0.20).resolvedCGColor(for: effectiveAppearance)
                contentTintColor = .systemRed
            } else {
                layer?.backgroundColor = labelColor.withAlphaComponent(0.12).resolvedCGColor(for: effectiveAppearance)
                contentTintColor = labelColor
            }
        } else {
            layer?.backgroundColor = NSColor.clear.cgColor
            contentTintColor = isDestructive
                ? labelColor.withAlphaComponent(0.60)
                : labelColor.withAlphaComponent(0.82)
        }
        CATransaction.commit()
    }
}

// MARK: - Action Pill Divider

/// Subtle 0.5pt vertical divider line separating logical button groups.
final class PillDivider: NSView {
    init() {
        super.init(frame: .zero)
        wantsLayer = true
        layer?.cornerRadius = 0.25
        updateColor()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        updateColor()
    }

    private func updateColor() {
        layer?.backgroundColor = Theme.hoverPillDivider.resolvedCGColor(for: effectiveAppearance)
    }
}

/// Renders and caches deterministic colored rounded-squircle monogram badges for browser tab
/// domains so unvisited background tabs are visually distinct at a glance.
final class DomainBadgeCache {
    static let shared = DomainBadgeCache()

    private var cache: [String: NSImage] = [:]
    private let palette: [NSColor] = [
        NSColor(srgbRed: 0.22, green: 0.52, blue: 0.96, alpha: 1),
        NSColor(srgbRed: 0.55, green: 0.36, blue: 0.92, alpha: 1),
        NSColor(srgbRed: 0.89, green: 0.34, blue: 0.45, alpha: 1),
        NSColor(srgbRed: 0.93, green: 0.50, blue: 0.20, alpha: 1),
        NSColor(srgbRed: 0.17, green: 0.68, blue: 0.48, alpha: 1),
        NSColor(srgbRed: 0.13, green: 0.65, blue: 0.78, alpha: 1),
        NSColor(srgbRed: 0.80, green: 0.36, blue: 0.76, alpha: 1),
        NSColor(srgbRed: 0.33, green: 0.46, blue: 0.74, alpha: 1),
    ]

    func image(forDomain domain: String) -> NSImage? {
        let key = domain.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !key.isEmpty else { return nil }
        if let cached = cache[key] { return cached }

        let letter = String(key.first(where: { $0.isLetter || $0.isNumber }) ?? "W").uppercased()
        var hash: UInt64 = 5381
        for byte in key.utf8 {
            hash = ((hash << 5) &+ hash) &+ UInt64(byte)
        }
        let color = palette[Int(hash % UInt64(palette.count))]

        let size = NSSize(width: 48, height: 48)
        let img = NSImage(size: size, flipped: false) { rect in
            let path = NSBezierPath(roundedRect: rect.insetBy(dx: 1, dy: 1), xRadius: 11, yRadius: 11)
            color.setFill()
            path.fill()

            let attrs: [NSAttributedString.Key: Any] = [
                .font: NSFont.systemFont(ofSize: 22, weight: .bold),
                .foregroundColor: NSColor.white
            ]
            let str = NSAttributedString(string: letter, attributes: attrs)
            let strSize = str.size()
            let pt = NSPoint(
                x: ((rect.width - strSize.width) / 2).rounded(),
                y: ((rect.height - strSize.height) / 2).rounded()
            )
            str.draw(at: pt)
            return true
        }
        if cache.count > 120 {
            cache.removeAll(keepingCapacity: true)
        }
        cache[key] = img
        return img
    }
}

// MARK: - Action Pill Bar

/// Lightweight GPU-friendly translucent capsule holding window tiling and close actions.
final class ActionPillBar: NSView {

    private let surface = NSView()
    let leftSplitButton = ActionPillButton(symbol: "rectangle.lefthalf.filled", tip: L10n.t("Snap Left (←)", "左半屏 (←)"))
    let rightSplitButton = ActionPillButton(symbol: "rectangle.righthalf.filled", tip: L10n.t("Snap Right (→)", "右半屏 (→)"))
    private let divider1 = PillDivider()
    let snapPopoverButton = ActionPillButton(symbol: "square.grid.2x2", tip: L10n.t("Screen Grid (All Layouts)", "全部贴靠布局"))
    private let divider2 = PillDivider()
    let closeButton = ActionPillButton(symbol: "xmark", tip: L10n.t("Close Window / Tab (W)", "关闭窗口 / 标签页 (W)"), isDestructive: true)

    override init(frame: NSRect) {
        super.init(frame: frame)
        wantsLayer = true
        layer?.masksToBounds = false

        surface.wantsLayer = true
        surface.layer?.cornerCurve = .continuous
        surface.layer?.borderWidth = 0.5
        surface.layer?.masksToBounds = true
        addSubview(surface)

        addSubview(leftSplitButton)
        addSubview(rightSplitButton)
        addSubview(divider1)
        addSubview(snapPopoverButton)
        addSubview(divider2)
        addSubview(closeButton)
        updateSurfaceColors()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        updateSurfaceColors()
    }

    func resetButtonHoverStates() {
        leftSplitButton.resetHover()
        rightSplitButton.resetHover()
        snapPopoverButton.resetHover()
        closeButton.resetHover()
    }

    private func updateSurfaceColors() {
        surface.layer?.backgroundColor = Theme.hoverPillBackground.resolvedCGColor(for: effectiveAppearance)
        surface.layer?.borderColor = Theme.hoverPillBorder.resolvedCGColor(for: effectiveAppearance)
    }

    override func layout() {
        super.layout()
        surface.frame = bounds
        surface.layer?.cornerRadius = (bounds.height / 2).rounded(.down)

        let h = bounds.height
        let btnH: CGFloat = h - 6
        let btnY: CGFloat = 3
        let divH: CGFloat = max(8, h * 0.44)
        let divY: CGFloat = (h - divH) / 2

        let pad: CGFloat = 3
        let divW: CGFloat = 0.5
        let gap: CGFloat = 1.5

        let fixedWidth = pad * 2 + divW * 2 + gap * 3
        let avail = bounds.width - fixedWidth
        let btnW = max(12, (avail / 4).rounded())

        var curX = pad
        leftSplitButton.frame = NSRect(x: curX, y: btnY, width: btnW, height: btnH)
        curX += btnW + gap

        rightSplitButton.frame = NSRect(x: curX, y: btnY, width: btnW, height: btnH)
        curX += btnW + gap

        divider1.frame = NSRect(x: curX, y: divY, width: divW, height: divH)
        curX += divW + gap

        snapPopoverButton.frame = NSRect(x: curX, y: btnY, width: btnW, height: btnH)
        curX += btnW + gap

        divider2.frame = NSRect(x: curX, y: divY, width: divW, height: divH)
        curX += divW + gap

        let lastW = bounds.width - pad - curX
        closeButton.frame = NSRect(x: curX, y: btnY, width: max(btnW, lastW), height: btnH)
    }
}

// MARK: - Window Item View

/// One window in the switcher: crisp macOS squircle icon tile or AltTab-style
/// unified card with top icon+title header and GPU-backed rounded preview.
/// Designed for pooling/reuse across opens with lazy creation of hover/badge subviews.
final class WindowItemView: NSView {

    private static let globeBadgeImage = NSImage(systemSymbolName: "globe", accessibilityDescription: "Browser tab")
    private static let minimizedBadgeImage = NSImage(systemSymbolName: "minus.circle.fill", accessibilityDescription: "Minimized window")

    private(set) var info: WindowInfo
    private(set) var style: DisplayStyle
    var captionText: String {
        didSet {
            titleLabel.stringValue = captionText
            toolTip = captionText
        }
    }

    private let imageContainer = NSView()
    /// GPU-backed layer surface for direct `CGImage` thumbnails (zero NSImage allocation / layout churn).
    private let thumbnailHost = NSView()
    /// Used for `.iconsOnly` and fallback app icons.
    private let imageView = NSImageView()
    private let iconView = NSImageView()
    private let titleLabel = NSTextField(labelWithString: "")

    // Lazily allocated only when needed (avoids ~200+ wasted subviews on open).
    private var tabTitleOverlayLabel: NSTextField?
    private var tabDomainOverlayLabel: NSTextField?
    private var pillBar: ActionPillBar?
    private var statusBadge: NSImageView?

    private var appIcon: NSImage?
    private var isShowingFallbackIcon = false
    private(set) var isSelected = false
    private var isFilteredOut = false
    private var lastTitleFontSize: CGFloat = 0
    private var lastTitleSelected: Bool?

    var onActivate: (() -> Void)?
    var onHover: ((WindowItemView) -> Void)?
    var canActivateHover: (() -> Bool)?
    var onClose: (() -> Void)?
    var onSnapLeft: (() -> Void)?
    var onSnapRight: (() -> Void)?
    var onSnapPopover: ((NSView) -> Void)?
    var onPin: (() -> Void)?

    private var tracking: NSTrackingArea?

    // MARK: - Init

    init(
        info: WindowInfo,
        caption: String,
        appIcon: NSImage?,
        style: DisplayStyle = .current,
        initialThumbnail: CGImage? = nil,
        scale: CGFloat = 2.0
    ) {
        self.info = info
        self.captionText = caption
        self.appIcon = appIcon
        self.style = style
        super.init(frame: .zero)

        wantsLayer = true
        layer?.masksToBounds = false
        layer?.cornerCurve = .continuous

        imageContainer.wantsLayer = true
        imageContainer.layer?.masksToBounds = true
        imageContainer.layer?.cornerCurve = .continuous
        addSubview(imageContainer)

        thumbnailHost.wantsLayer = true
        thumbnailHost.layer?.contentsGravity = .resizeAspect
        thumbnailHost.layer?.magnificationFilter = .trilinear
        thumbnailHost.layer?.minificationFilter = .trilinear
        thumbnailHost.isHidden = true
        imageContainer.addSubview(thumbnailHost)

        imageView.imageScaling = .scaleProportionallyUpOrDown
        imageView.imageAlignment = .alignCenter
        imageContainer.addSubview(imageView)

        iconView.imageScaling = .scaleProportionallyUpOrDown

        titleLabel.font = .systemFont(ofSize: 11.5, weight: .medium)
        titleLabel.textColor = Theme.captionText
        titleLabel.lineBreakMode = .byTruncatingTail
        titleLabel.maximumNumberOfLines = 1
        titleLabel.cell?.usesSingleLineMode = true
        titleLabel.alignment = .left
        titleLabel.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)

        reconfigure(
            info: info,
            caption: caption,
            appIcon: appIcon,
            style: style,
            initialThumbnail: initialThumbnail,
            scale: scale
        )
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }

    /// Reuses this cell for a new item without tearing down its NSView/CALayer hierarchy.
    func reconfigure(
        info: WindowInfo,
        caption: String,
        appIcon: NSImage?,
        style: DisplayStyle,
        initialThumbnail: CGImage? = nil,
        scale: CGFloat = 2.0
    ) {
        self.info = info
        self.style = style
        self.appIcon = appIcon
        self.captionText = caption
        self.isSelected = false
        self.isFilteredOut = false
        self.isShowingFallbackIcon = false

        toolTip = caption
        layer?.cornerRadius = style == .iconsOnly ? Theme.iconTileCornerRadius : Theme.cardCornerRadius
        imageContainer.layer?.cornerRadius = style == .iconsOnly ? Theme.iconTileCornerRadius : Theme.cellCornerRadius

        if let pillBar {
            pillBar.alphaValue = 0.0
            pillBar.isHidden = true
            pillBar.resetButtonHoverStates()
        }

        if style == .iconsOnly {
            thumbnailHost.isHidden = true
            thumbnailHost.layer?.contents = nil
            imageView.isHidden = false
            imageView.image = appIcon
            titleLabel.isHidden = true
            iconView.isHidden = true
        } else {
            configureHeaderOrBadge(caption: caption)
            if let initialThumbnail {
                CATransaction.begin()
                CATransaction.setDisableActions(true)
                thumbnailHost.layer?.contents = initialThumbnail
                thumbnailHost.layer?.contentsScale = scale
                CATransaction.commit()
                thumbnailHost.isHidden = false
                imageView.isHidden = true
                imageView.image = nil
            } else {
                CATransaction.begin()
                CATransaction.setDisableActions(true)
                thumbnailHost.layer?.contents = nil
                CATransaction.commit()
                thumbnailHost.isHidden = true
                imageView.isHidden = true
                imageView.image = nil
            }
        }

        configureBadgesAndOverlays()
        applyPalette()
        needsLayout = true
    }

    /// Clears heavy image references when returning a cell to the reuse pool.
    func prepareForPool() {
        onActivate = nil
        onHover = nil
        canActivateHover = nil
        onClose = nil
        onSnapLeft = nil
        onSnapRight = nil
        onSnapPopover = nil
        onPin = nil
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        thumbnailHost.layer?.contents = nil
        CATransaction.commit()
        imageView.image = nil
        pillBar?.alphaValue = 0
        pillBar?.isHidden = true
        pillBar?.resetButtonHoverStates()
    }

    private func configureHeaderOrBadge(caption: String) {
        iconView.image = appIcon
        if style == .full {
            if iconView.superview !== self {
                iconView.removeFromSuperview()
                addSubview(iconView)
            }
            if titleLabel.superview !== self {
                addSubview(titleLabel)
            }
            iconView.isHidden = false
            titleLabel.isHidden = false
            titleLabel.stringValue = caption
        } else {
            if iconView.superview !== imageContainer {
                iconView.removeFromSuperview()
                imageContainer.addSubview(iconView)
            }
            iconView.isHidden = false
            titleLabel.isHidden = true
        }
    }

    private func configureBadgesAndOverlays() {
        if let tab = info.browserTab {
            let badge = ensureStatusBadge()
            badge.image = Self.globeBadgeImage
            badge.contentTintColor = NSColor.systemTeal.withAlphaComponent(0.92)
            badge.isHidden = false

            if isShowingFallbackIcon && style != .iconsOnly {
                let titleOverlay = ensureTabTitleOverlay()
                titleOverlay.stringValue = info.title
                titleOverlay.isHidden = (style == .full)

                let domainOverlay = ensureTabDomainOverlay()
                domainOverlay.stringValue = tab.domain
                domainOverlay.isHidden = tab.domain.isEmpty
            } else {
                tabTitleOverlayLabel?.isHidden = true
                tabDomainOverlayLabel?.isHidden = true
            }
        } else if info.isMinimized {
            let badge = ensureStatusBadge()
            badge.image = Self.minimizedBadgeImage
            badge.contentTintColor = NSColor.systemYellow.withAlphaComponent(0.92)
            badge.isHidden = false
            tabTitleOverlayLabel?.isHidden = true
            tabDomainOverlayLabel?.isHidden = true
        } else {
            statusBadge?.isHidden = true
            tabTitleOverlayLabel?.isHidden = true
            tabDomainOverlayLabel?.isHidden = true
        }
    }

    private func ensureStatusBadge() -> NSImageView {
        if let statusBadge { return statusBadge }
        let badge = NSImageView()
        badge.imageScaling = .scaleProportionallyUpOrDown
        imageContainer.addSubview(badge)
        statusBadge = badge
        return badge
    }

    private func ensureTabTitleOverlay() -> NSTextField {
        if let existing = tabTitleOverlayLabel { return existing }
        let label = NSTextField(wrappingLabelWithString: "")
        label.font = .systemFont(ofSize: 11.5, weight: .semibold)
        label.textColor = .labelColor
        label.alignment = .center
        label.maximumNumberOfLines = 2
        label.lineBreakMode = .byTruncatingTail
        imageContainer.addSubview(label)
        tabTitleOverlayLabel = label
        return label
    }

    private func ensureTabDomainOverlay() -> NSTextField {
        if let existing = tabDomainOverlayLabel { return existing }
        let label = NSTextField(labelWithString: "")
        label.font = .systemFont(ofSize: 10, weight: .regular)
        label.textColor = .secondaryLabelColor
        label.alignment = .center
        label.maximumNumberOfLines = 1
        label.lineBreakMode = .byTruncatingMiddle
        label.cell?.usesSingleLineMode = true
        imageContainer.addSubview(label)
        tabDomainOverlayLabel = label
        return label
    }

    private func ensurePillBar() -> ActionPillBar {
        if let pillBar { return pillBar }
        let bar = ActionPillBar()
        bar.alphaValue = 0.0
        bar.isHidden = true
        bar.leftSplitButton.target = self
        bar.leftSplitButton.action = #selector(snapLeftClicked)
        bar.rightSplitButton.target = self
        bar.rightSplitButton.action = #selector(snapRightClicked)
        bar.snapPopoverButton.target = self
        bar.snapPopoverButton.action = #selector(snapPopoverClicked)
        bar.closeButton.target = self
        bar.closeButton.action = #selector(closeClicked)
        addSubview(bar)
        pillBar = bar
        layoutPillBar()
        return bar
    }

    private var lastAppliedAppearanceName: NSAppearance.Name?

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        let name = effectiveAppearance.name
        if lastAppliedAppearanceName != name {
            applyPalette()
        }
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        applyPalette()
    }

    // MARK: - Content

    /// Fast GPU-backed thumbnail assignment: avoids NSImage wrapping, applyPalette(), and layout thrash.
    func setThumbnail(_ cgImage: CGImage, scale: CGFloat) {
        guard style != .iconsOnly else {
            imageView.image = appIcon
            return
        }
        let wasFallback = isShowingFallbackIcon
        isShowingFallbackIcon = false

        CATransaction.begin()
        CATransaction.setDisableActions(true)
        thumbnailHost.layer?.contents = cgImage
        thumbnailHost.layer?.contentsScale = scale
        CATransaction.commit()

        thumbnailHost.isHidden = false
        imageView.isHidden = true
        if wasFallback {
            imageView.image = nil
            tabTitleOverlayLabel?.isHidden = true
            tabDomainOverlayLabel?.isHidden = true
            applyPalette()
            needsLayout = true
        }
    }

    func setThumbnail(_ image: NSImage?) {
        guard style != .iconsOnly else {
            imageView.image = appIcon
            return
        }
        if let cg = image?.cgImage(forProposedRect: nil, context: nil, hints: nil) {
            setThumbnail(cg, scale: window?.backingScaleFactor ?? 2.0)
            return
        }
        showFallbackIcon()
    }

    func showFallbackIcon() {
        guard style != .iconsOnly else {
            imageView.image = appIcon
            return
        }
        let changed = !isShowingFallbackIcon || imageView.isHidden
        isShowingFallbackIcon = true
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        thumbnailHost.layer?.contents = nil
        CATransaction.commit()
        thumbnailHost.isHidden = true
        imageView.isHidden = false
        if let tab = info.browserTab, !tab.domain.isEmpty,
           let badge = DomainBadgeCache.shared.image(forDomain: tab.domain) {
            imageView.image = badge
        } else {
            imageView.image = appIcon
        }
        if let tab = info.browserTab, style != .iconsOnly {
            let titleOverlay = ensureTabTitleOverlay()
            titleOverlay.stringValue = info.title
            titleOverlay.isHidden = (style == .full)

            let domainOverlay = ensureTabDomainOverlay()
            domainOverlay.stringValue = tab.domain
            domainOverlay.isHidden = tab.domain.isEmpty
        }
        if changed {
            applyPalette()
            needsLayout = true
        }
    }

    // MARK: - Selection state

    func setSelected(_ selected: Bool, filteredOut: Bool) {
        if isSelected == selected && isFilteredOut == filteredOut {
            return
        }
        isSelected = selected
        isFilteredOut = filteredOut
        applyPalette()
    }

    func applyPalette() {
        let appearance = effectiveAppearance
        lastAppliedAppearanceName = appearance.name
        let thumb = imageContainer.layer

        CATransaction.begin()
        CATransaction.setDisableActions(true)

        if style == .iconsOnly {
            if isSelected {
                thumb?.backgroundColor = Theme.selectionFill.resolvedCGColor(for: appearance)
                let borderCol = Theme.selectionBorder.resolvedCGColor(for: appearance)
                thumb?.borderWidth = Theme.isNeutralHighlight ? 0 : 1.5
                thumb?.borderColor = Theme.isNeutralHighlight ? nil : borderCol
            } else {
                thumb?.backgroundColor = NSColor.clear.cgColor
                thumb?.borderWidth = 0
                thumb?.borderColor = nil
            }
            alphaValue = isFilteredOut ? Theme.filteredOutItemAlpha : 1.0
            CATransaction.commit()
            return
        }

        // Card container highlight plate for thumbnail modes (AltTab / Spotlight style)
        if isSelected {
            layer?.backgroundColor = Theme.selectionFill.resolvedCGColor(for: appearance)
            let ringCol = Theme.selectionBorder.resolvedCGColor(for: appearance)
            layer?.borderWidth = Theme.isNeutralHighlight ? 0 : 1.25
            layer?.borderColor = Theme.isNeutralHighlight ? nil : ringCol
        } else {
            layer?.backgroundColor = NSColor.clear.cgColor
            layer?.borderWidth = 0
            layer?.borderColor = nil
        }

        let cardColor = isShowingFallbackIcon ? Theme.fallbackTileBackground : Theme.cardBackground
        thumb?.backgroundColor = cardColor.resolvedCGColor(for: appearance)
        thumb?.borderColor = Theme.cellBorder.resolvedCGColor(for: appearance)
        thumb?.borderWidth = 0.5

        alphaValue = isFilteredOut
            ? Theme.filteredOutItemAlpha
            : (isSelected ? Theme.selectedItemAlpha : Theme.idleItemAlpha)
        CATransaction.commit()

        if style == .full {
            let fontSize = (max(10.0, min(11.5, bounds.height * 0.082)) * 2).rounded() / 2
            if lastTitleFontSize != fontSize || lastTitleSelected != isSelected {
                lastTitleFontSize = fontSize
                lastTitleSelected = isSelected
                titleLabel.font = .systemFont(ofSize: fontSize, weight: isSelected ? .semibold : .medium)
            }
            titleLabel.textColor = isSelected ? Theme.selectedCaptionText : Theme.captionText
        }
    }

    // MARK: - Layout

    static func captionHeight(for style: DisplayStyle) -> CGFloat {
        switch style {
        case .full:
            return 22
        case .thumbnailsOnly, .iconsOnly:
            return 0
        }
    }

    private func layoutPillBar() {
        guard let pillBar else { return }
        if style == .iconsOnly {
            let pillW = min(74, max(54, bounds.width - 8))
            let pillH: CGFloat = 20
            pillBar.frame = NSRect(
                x: ((bounds.width - pillW) / 2).rounded(),
                y: 4,
                width: pillW,
                height: pillH
            )
        } else {
            let innerW = max(0, bounds.width - 12)
            let pillW = min(90, max(62, innerW - 8))
            let pillH: CGFloat = bounds.width < 110 ? 20 : 23
            let pillX = imageContainer.frame.maxX - pillW - 5
            let pillY = imageContainer.frame.maxY - pillH - 5
            pillBar.frame = NSRect(x: pillX, y: pillY, width: pillW, height: pillH)
        }
    }

    override func layout() {
        super.layout()

        if style == .iconsOnly {
            imageContainer.frame = bounds
            let iconSize = max(24, (min(bounds.width, bounds.height) * 0.78).rounded())
            imageView.frame = NSRect(
                x: ((bounds.width - iconSize) / 2).rounded(),
                y: ((bounds.height - iconSize) / 2).rounded(),
                width: iconSize,
                height: iconSize
            )
            titleLabel.isHidden = true
            iconView.isHidden = true
            layoutPillBar()

            if let statusBadge, !statusBadge.isHidden {
                statusBadge.frame = NSRect(
                    x: 6,
                    y: max(0, bounds.height - 16),
                    width: 11,
                    height: 11
                )
            }
            return
        }

        let inset: CGFloat = 6
        let cHeight = Self.captionHeight(for: style)
        let innerW = max(0, bounds.width - inset * 2)

        if style == .full {
            let headerY = bounds.height - cHeight - 2
            let iconDim: CGFloat = 15
            iconView.isHidden = false
            iconView.frame = NSRect(
                x: inset + 2,
                y: headerY + ((cHeight - iconDim) / 2).rounded(),
                width: iconDim,
                height: iconDim
            )
            let labelX = iconView.frame.maxX + 6
            let labelH: CGFloat = 15
            titleLabel.frame = NSRect(
                x: labelX,
                y: headerY + ((cHeight - labelH) / 2).rounded(),
                width: max(0, bounds.width - inset - labelX),
                height: labelH
            )
            let fontSize = (max(10.0, min(11.5, bounds.height * 0.082)) * 2).rounded() / 2
            if lastTitleFontSize != fontSize {
                lastTitleFontSize = fontSize
                titleLabel.font = .systemFont(ofSize: fontSize, weight: isSelected ? .semibold : .medium)
            }
        } else {
            iconView.isHidden = false
        }

        let thumbH = max(0, bounds.height - cHeight - inset * 2)
        imageContainer.frame = NSRect(
            x: inset,
            y: inset,
            width: innerW,
            height: thumbH
        )
        thumbnailHost.frame = imageContainer.bounds

        if isShowingFallbackIcon {
            if let tab = info.browserTab, style != .iconsOnly {
                let boxW = imageContainer.bounds.width
                let boxH = imageContainer.bounds.height
                let padX: CGFloat = 12
                let textW = max(20, boxW - padX * 2)
                let iconDim = max(24, min(36, (min(boxW, boxH) * 0.28).rounded()))
                let hasDomain = !tab.domain.isEmpty
                let showTitle = (style == .thumbnailsOnly)

                if showTitle {
                    let topY = boxH - 18 - iconDim
                    imageView.frame = NSRect(
                        x: ((boxW - iconDim) / 2).rounded(),
                        y: max(48, topY),
                        width: iconDim,
                        height: iconDim
                    )
                    let domainH: CGFloat = hasDomain ? 14 : 0
                    let domainY: CGFloat = 10
                    tabDomainOverlayLabel?.isHidden = !hasDomain
                    tabDomainOverlayLabel?.frame = NSRect(x: padX, y: domainY, width: textW, height: domainH)

                    let titleBottom = hasDomain ? (domainY + domainH + 3) : 12
                    let titleMaxH = max(16, imageView.frame.minY - titleBottom - 4)
                    tabTitleOverlayLabel?.isHidden = false
                    tabTitleOverlayLabel?.frame = NSRect(x: padX, y: titleBottom, width: textW, height: min(32, titleMaxH))
                } else {
                    imageView.frame = NSRect(
                        x: ((boxW - iconDim) / 2).rounded(),
                        y: ((boxH - iconDim) / 2 + (hasDomain ? 8 : 0)).rounded(),
                        width: iconDim,
                        height: iconDim
                    )
                    tabTitleOverlayLabel?.isHidden = true
                    tabDomainOverlayLabel?.isHidden = !hasDomain
                    tabDomainOverlayLabel?.frame = NSRect(
                        x: padX,
                        y: max(8, imageView.frame.minY - 18),
                        width: textW,
                        height: 14
                    )
                }
            } else {
                let iconDim = max(24, min(60, (min(imageContainer.bounds.width, imageContainer.bounds.height) * 0.48).rounded()))
                imageView.frame = NSRect(
                    x: ((imageContainer.bounds.width - iconDim) / 2).rounded(),
                    y: ((imageContainer.bounds.height - iconDim) / 2).rounded(),
                    width: iconDim,
                    height: iconDim
                )
            }
        } else {
            imageView.frame = imageContainer.bounds
            tabTitleOverlayLabel?.isHidden = true
            tabDomainOverlayLabel?.isHidden = true
        }

        if style == .thumbnailsOnly {
            iconView.isHidden = (isShowingFallbackIcon && info.browserTab != nil)
            let badgeDim = max(16, min(24, (min(innerW, thumbH) * 0.20).rounded()))
            iconView.frame = NSRect(x: 7, y: 7, width: badgeDim, height: badgeDim)
        }

        layoutPillBar()

        if let statusBadge, !statusBadge.isHidden {
            statusBadge.frame = NSRect(
                x: 6,
                y: max(6, imageContainer.bounds.height - 19),
                width: 13,
                height: 13
            )
        }
    }

    // MARK: - Interaction

    @objc private func snapLeftClicked() { onSnapLeft?() }
    @objc private func snapRightClicked() { onSnapRight?() }
    @objc private func snapPopoverClicked() {
        if let btn = pillBar?.snapPopoverButton {
            onSnapPopover?(btn)
        }
    }
    @objc private func pinClicked() { onPin?() }
    @objc private func closeClicked() { onClose?() }

    override func hitTest(_ point: NSPoint) -> NSView? {
        guard frame.contains(point) else { return nil }
        let localPoint = convert(point, from: superview)

        if let pillBar, !pillBar.isHidden && pillBar.alphaValue > 0.05 {
            let pInPill = pillBar.convert(localPoint, from: self)
            if pillBar.bounds.contains(pInPill) {
                if pillBar.leftSplitButton.frame.contains(pInPill) { return pillBar.leftSplitButton }
                if pillBar.rightSplitButton.frame.contains(pInPill) { return pillBar.rightSplitButton }
                if pillBar.snapPopoverButton.frame.contains(pInPill) { return pillBar.snapPopoverButton }
                if pillBar.closeButton.frame.contains(pInPill) { return pillBar.closeButton }
                return pillBar
            }
        }
        return self
    }

    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    override func mouseDown(with event: NSEvent) { onActivate?() }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let tracking { removeTrackingArea(tracking) }
        let area = NSTrackingArea(
            rect: bounds,
            options: [.mouseEnteredAndExited, .mouseMoved, .activeAlways, .inVisibleRect],
            owner: self
        )
        addTrackingArea(area)
        tracking = area
    }

    override func mouseEntered(with event: NSEvent) {
        guard canActivateHover?() ?? true else { return }
        if FeaturePreferences.hoverActionPillsEnabled {
            let bar = ensurePillBar()
            bar.isHidden = false
            NSAnimationContext.runAnimationGroup { ctx in
                ctx.duration = 0.08
                ctx.timingFunction = CAMediaTimingFunction(name: .easeOut)
                bar.animator().alphaValue = 1.0
            }
        } else if let pillBar {
            pillBar.isHidden = true
            pillBar.alphaValue = 0.0
        }
        guard !isSelected else { return }
        onHover?(self)
    }

    override func mouseMoved(with event: NSEvent) {
        // Fast short-circuit on high-refresh-rate pointer movement once cell is already hovered.
        let needsPill = FeaturePreferences.hoverActionPillsEnabled && (pillBar?.isHidden ?? true)
        guard !isSelected || needsPill else { return }
        guard canActivateHover?() ?? true else { return }
        if needsPill {
            let bar = ensurePillBar()
            bar.isHidden = false
            bar.alphaValue = 1.0
        }
        guard !isSelected else { return }
        onHover?(self)
    }

    override func mouseExited(with event: NSEvent) {
        guard let pillBar, !pillBar.isHidden else { return }
        NSAnimationContext.runAnimationGroup({ ctx in
            ctx.duration = 0.08
            ctx.timingFunction = CAMediaTimingFunction(name: .easeIn)
            pillBar.animator().alphaValue = 0.0
        }, completionHandler: { [weak pillBar] in
            guard let pillBar, pillBar.alphaValue <= 0.05 else { return }
            pillBar.isHidden = true
        })
    }
}
