import AppKit

/// Root view that keeps QuickLook subviews synchronized with animated window frame transitions.
private final class QuickLookRootView: NSView {
    var onLayout: ((NSSize) -> Void)?

    override func layout() {
        super.layout()
        onLayout?(bounds.size)
    }
}

/// Apple-minimalist floating window preview triggered naturally when resting on a switcher icon
/// while holding the modifier key (or pinned via Space). Dynamically sizes from real window aspect
/// ratio, paints cached/progressive frames instantaneously via CALayer.contents, and glides smoothly
/// between icons without flashing blank.
final class QuickLookPanel: NSPanel {

    private let rootView = QuickLookRootView(frame: .zero)
    private let surfaceView = GlassSurfaceView(cornerRadius: 16)

    private let headerIconView = NSImageView()
    private let headerTitleLabel: NSTextField = {
        let label = NSTextField(labelWithString: "")
        label.font = .systemFont(ofSize: 12, weight: .semibold)
        label.textColor = .labelColor
        label.lineBreakMode = .byTruncatingMiddle
        label.maximumNumberOfLines = 1
        label.cell?.usesSingleLineMode = true
        return label
    }()

    /// GPU-backed preview surface updated directly via `layer.contents = cgImage` (zero NSImage overhead).
    private let previewSurface = NSView()
    private let fallbackContainer = NSView()
    private let fallbackIconView = NSImageView()
    private let fallbackTitleLabel: NSTextField = {
        let label = NSTextField(labelWithString: "")
        label.font = .systemFont(ofSize: 13, weight: .semibold)
        label.textColor = .labelColor
        label.lineBreakMode = .byTruncatingTail
        label.maximumNumberOfLines = 1
        label.cell?.usesSingleLineMode = true
        return label
    }()
    private let fallbackSubtitleLabel: NSTextField = {
        let label = NSTextField(labelWithString: "")
        label.font = .systemFont(ofSize: 11.5, weight: .regular)
        label.textColor = .secondaryLabelColor
        label.lineBreakMode = .byTruncatingTail
        label.maximumNumberOfLines = 1
        label.cell?.usesSingleLineMode = true
        return label
    }()

    private(set) var currentWindow: WindowInfo?
    private var captureGeneration: Int = 0
    private var isFallbackMode: Bool = false
    private var currentCaptureTask: Task<Void, Never>?

    init() {
        super.init(
            contentRect: NSRect(x: 0, y: 0, width: 480, height: 320),
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )

        isFloatingPanel = true
        level = .popUpMenu
        collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary, .ignoresCycle]
        isOpaque = false
        backgroundColor = .clear
        hasShadow = true
        hidesOnDeactivate = false
        isReleasedWhenClosed = false
        animationBehavior = .none

        buildUI()
        applyAppearancePreferences()
    }

    private func buildUI() {
        rootView.wantsLayer = true
        rootView.onLayout = { [weak self] size in
            self?.layoutInternalSubviews(for: size)
        }
        contentView = rootView

        surfaceView.autoresizingMask = [.width, .height]
        rootView.addSubview(surfaceView)
        let host = surfaceView.contentContainer

        headerIconView.imageScaling = .scaleProportionallyUpOrDown
        host.addSubview(headerIconView)
        host.addSubview(headerTitleLabel)

        previewSurface.wantsLayer = true
        previewSurface.layer?.cornerRadius = 10
        previewSurface.layer?.cornerCurve = .continuous
        previewSurface.layer?.masksToBounds = true
        previewSurface.layer?.contentsGravity = .resizeAspect
        previewSurface.layer?.magnificationFilter = .trilinear
        previewSurface.layer?.minificationFilter = .trilinear
        host.addSubview(previewSurface)

        fallbackContainer.isHidden = true
        fallbackIconView.imageScaling = .scaleProportionallyUpOrDown
        fallbackContainer.addSubview(fallbackIconView)
        fallbackContainer.addSubview(fallbackTitleLabel)
        fallbackContainer.addSubview(fallbackSubtitleLabel)
        host.addSubview(fallbackContainer)
    }

    func applyAppearancePreferences() {
        let targetAppearance = AppearancePreferences.theme.nsAppearance
        if appearance !== targetAppearance {
            appearance = targetAppearance
        }
        surfaceView.applyAppearance()
    }

    // MARK: - Pre-warming & Presentation

    /// Starts capturing the preview image silently before the dwell threshold completes
    /// so the screenshot appears instantaneously on frame 1 when the panel fades in.
    func prewarm(for window: WindowInfo, on screen: NSScreen) {
        if let tab = window.browserTab {
            if TabPreviewCache.shared.cachedImage(for: tab, title: window.title) != nil {
                if !(tab.isActiveTab && tab.parentWindowID > 0 && Permissions.screenRecordingGranted) {
                    return
                }
            }
            let maxPx = maxCapturePixelSize(for: window, on: screen)
            Task.detached(priority: .userInitiated) {
                if tab.isActiveTab && tab.parentWindowID > 0 && Permissions.screenRecordingGranted {
                    if let cg = await ThumbnailService.shared.thumbnail(
                        windowID: tab.parentWindowID,
                        pixelSize: maxPx,
                        tier: .preview
                    ) {
                        TabPreviewCache.shared.store(cg, for: tab, title: window.title)
                    }
                } else {
                    _ = await TabPreviewCache.shared.loadImage(for: tab, title: window.title)
                }
            }
            return
        }

        guard Permissions.screenRecordingGranted, window.id > 0 else {
            return
        }
        if let cached = ThumbnailService.shared.bestCachedImage(windowID: window.id, preferredTier: .preview),
           cached.isPreferredTier && cached.isFresh {
            return
        }

        let targetID = window.id
        let maxPx = maxCapturePixelSize(for: window, on: screen)
        Task.detached(priority: .userInitiated) {
            await ThumbnailService.shared.prewarmWindow(windowID: targetID, pixelSize: maxPx, tier: .preview)
        }
    }

    /// Prewarms adjacent windows (e.g. next/previous in the switcher) so stepping through
    /// previews with Tab or hover hits memory cache immediately.
    func prewarmNeighbors(_ windows: [WindowInfo], on screen: NSScreen) {
        for window in windows {
            if let tab = window.browserTab {
                if TabPreviewCache.shared.cachedImage(for: tab, title: window.title) != nil {
                    continue
                }
                let maxPx = maxCapturePixelSize(for: window, on: screen)
                Task.detached(priority: .utility) {
                    if tab.isActiveTab && tab.parentWindowID > 0 && Permissions.screenRecordingGranted {
                        if let cg = await ThumbnailService.shared.thumbnail(
                            windowID: tab.parentWindowID,
                            pixelSize: maxPx,
                            tier: .preview
                        ) {
                            TabPreviewCache.shared.store(cg, for: tab, title: window.title)
                        }
                    } else {
                        _ = await TabPreviewCache.shared.loadImage(for: tab, title: window.title)
                    }
                }
                continue
            }

            guard Permissions.screenRecordingGranted, window.id > 0 else { continue }
            if let cached = ThumbnailService.shared.bestCachedImage(windowID: window.id, preferredTier: .preview),
               cached.isPreferredTier && cached.isFresh {
                continue
            }
            let targetID = window.id
            let maxPx = maxCapturePixelSize(for: window, on: screen)
            Task.detached(priority: .utility) {
                await ThumbnailService.shared.prewarmWindow(windowID: targetID, pixelSize: maxPx, tier: .preview)
            }
        }
    }

    func show(
        for window: WindowInfo,
        on screen: NSScreen,
        anchorRect: NSRect?,
        switcherFrame: NSRect
    ) {
        applyAppearancePreferences()
        currentWindow = window
        let wasVisible = isVisible && alphaValue > 0.05
        updateContent(
            for: window,
            on: screen,
            anchorRect: anchorRect,
            switcherFrame: switcherFrame,
            animateFrame: wasVisible
        )

        if !wasVisible {
            alphaValue = 0
            orderFrontRegardless()
            NSAnimationContext.runAnimationGroup { context in
                context.duration = 0.10
                context.timingFunction = CAMediaTimingFunction(name: .easeOut)
                self.animator().alphaValue = 1
            }
        } else if alphaValue < 1.0 {
            NSAnimationContext.runAnimationGroup { context in
                context.duration = 0.08
                context.timingFunction = CAMediaTimingFunction(name: .easeOut)
                self.animator().alphaValue = 1
            }
        }
    }

    func update(
        for window: WindowInfo,
        on screen: NSScreen,
        anchorRect: NSRect?,
        switcherFrame: NSRect
    ) {
        guard isVisible else { return }
        if currentWindow?.id == window.id && currentWindow?.pid == window.pid {
            return
        }
        currentWindow = window
        updateContent(
            for: window,
            on: screen,
            anchorRect: anchorRect,
            switcherFrame: switcherFrame,
            animateFrame: true
        )
    }

    /// Synchronous zero-delay removal when releasing the modifier key.
    func hideImmediately() {
        captureGeneration += 1
        currentCaptureTask?.cancel()
        currentCaptureTask = nil
        currentWindow = nil
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        orderOut(nil)
        alphaValue = 0
        CATransaction.commit()
        CATransaction.flush()
    }

    func hideAnimated() {
        captureGeneration += 1
        let gen = captureGeneration
        currentCaptureTask?.cancel()
        currentCaptureTask = nil
        NSAnimationContext.runAnimationGroup({ context in
            context.duration = 0.08
            context.timingFunction = CAMediaTimingFunction(name: .easeIn)
            self.animator().alphaValue = 0
        }, completionHandler: { [weak self] in
            guard let self, self.captureGeneration == gen else { return }
            self.orderOut(nil)
            self.currentWindow = nil
        })
    }

    func toggle(
        for window: WindowInfo,
        on screen: NSScreen,
        anchorRect: NSRect?,
        switcherFrame: NSRect
    ) {
        if isVisible {
            hideAnimated()
        } else {
            show(for: window, on: screen, anchorRect: anchorRect, switcherFrame: switcherFrame)
        }
    }

    // MARK: - Content & Sizing

    private func updateContent(
        for window: WindowInfo,
        on screen: NSScreen,
        anchorRect: NSRect?,
        switcherFrame: NSRect,
        animateFrame: Bool
    ) {
        captureGeneration += 1
        let gen = captureGeneration
        currentCaptureTask?.cancel()
        currentCaptureTask = nil

        let appIcon = IconCache.shared.icon(bundleID: window.bundleID, pid: window.pid)
        let displayTitle = resolvedTitle(for: window)

        headerIconView.image = appIcon
        headerTitleLabel.stringValue = displayTitle

        // Browser tabs: show real live screenshot for active tabs, real cached screenshot
        // (RAM or disk) for any previously visited tab, and clean info card only if never seen.
        if let tab = window.browserTab {
            let cachedRAM = TabPreviewCache.shared.cachedImage(for: tab, title: window.title)
            let canCaptureActive = Permissions.screenRecordingGranted && tab.isActiveTab && tab.parentWindowID > 0
            var hadPlaceholder = (cachedRAM != nil)

            if let cachedRAM {
                showImagePreview(
                    cgImage: cachedRAM,
                    for: window,
                    on: screen,
                    anchorRect: anchorRect,
                    switcherFrame: switcherFrame,
                    animateFrame: animateFrame
                )
                guard canCaptureActive else { return }
            } else if canCaptureActive,
                      let liveCached = ThumbnailService.shared.bestCachedImage(
                          windowID: tab.parentWindowID,
                          preferredTier: .preview
                      ) {
                hadPlaceholder = true
                showImagePreview(
                    cgImage: liveCached.image,
                    for: window,
                    on: screen,
                    anchorRect: anchorRect,
                    switcherFrame: switcherFrame,
                    animateFrame: animateFrame
                )
                if liveCached.isPreferredTier && liveCached.isFresh {
                    TabPreviewCache.shared.store(liveCached.image, for: tab, title: window.title)
                    return
                }
            } else if canCaptureActive {
                isFallbackMode = false
                fallbackContainer.isHidden = true
                headerIconView.isHidden = false
                headerTitleLabel.isHidden = false
                previewSurface.isHidden = false
                CATransaction.begin()
                CATransaction.setDisableActions(true)
                previewSurface.layer?.contents = nil
                previewSurface.layer?.backgroundColor = Theme.cardBackground.resolvedCGColor(for: effectiveAppearance)
                CATransaction.commit()
                layoutPreviewFrame(
                    aspect: window.aspectRatio,
                    isFallback: false,
                    on: screen,
                    anchorRect: anchorRect,
                    switcherFrame: switcherFrame,
                    animate: animateFrame
                )
            } else {
                showFallbackCard(
                    for: window,
                    icon: appIcon,
                    title: displayTitle,
                    on: screen,
                    anchorRect: anchorRect,
                    switcherFrame: switcherFrame,
                    animateFrame: animateFrame
                )
                guard TabPreviewCache.shared.hasDiskPreview(for: tab, title: window.title) else {
                    return
                }
            }

            let targetID = window.id
            let maxPx = maxCapturePixelSize(for: window, on: screen)
            let placeholderPresent = hadPlaceholder

            currentCaptureTask = Task { [weak self] in
                let cg: CGImage?
                if canCaptureActive {
                    if let captured = await ThumbnailService.shared.thumbnail(
                        windowID: tab.parentWindowID,
                        pixelSize: maxPx,
                        tier: .preview
                    ) {
                        TabPreviewCache.shared.store(captured, for: tab, title: window.title)
                        cg = captured
                    } else {
                        cg = await TabPreviewCache.shared.loadImage(for: tab, title: window.title)
                    }
                } else {
                    cg = await TabPreviewCache.shared.loadImage(for: tab, title: window.title)
                }
                guard !Task.isCancelled else { return }
                await MainActor.run {
                    guard let self, self.captureGeneration == gen, self.currentWindow?.id == targetID else { return }
                    if let cg {
                        self.showImagePreview(
                            cgImage: cg,
                            for: window,
                            on: screen,
                            anchorRect: anchorRect,
                            switcherFrame: switcherFrame,
                            animateFrame: !placeholderPresent
                        )
                    } else if canCaptureActive && !placeholderPresent {
                        self.showFallbackCard(
                            for: window,
                            icon: appIcon,
                            title: displayTitle,
                            on: screen,
                            anchorRect: anchorRect,
                            switcherFrame: switcherFrame,
                            animateFrame: false
                        )
                    }
                }
            }
            return
        }

        // Non-capturable targets (windowless apps or missing permission)
        // render cleanly as compact native info cards rather than stretched icons.
        let canCaptureWindow = Permissions.screenRecordingGranted && window.id > 0
        if !canCaptureWindow {
            showFallbackCard(
                for: window,
                icon: appIcon,
                title: displayTitle,
                on: screen,
                anchorRect: anchorRect,
                switcherFrame: switcherFrame,
                animateFrame: animateFrame
            )
            return
        }

        // Fast synchronous path: check shared LRU cache for fresh/stale preview or thumbnail placeholder.
        let cached = ThumbnailService.shared.bestCachedImage(windowID: window.id, preferredTier: .preview)
        if let cached {
            showImagePreview(
                cgImage: cached.image,
                for: window,
                on: screen,
                anchorRect: anchorRect,
                switcherFrame: switcherFrame,
                animateFrame: animateFrame
            )
            // Already have a fresh high-res preview — zero async capture needed!
            if cached.isPreferredTier && cached.isFresh {
                return
            }
        } else {
            // Cold miss: size frame cleanly to real aspect while capture completes.
            isFallbackMode = false
            fallbackContainer.isHidden = true
            headerIconView.isHidden = false
            headerTitleLabel.isHidden = false
            previewSurface.isHidden = false
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            previewSurface.layer?.contents = nil
            previewSurface.layer?.backgroundColor = Theme.cardBackground.resolvedCGColor(for: effectiveAppearance)
            CATransaction.commit()

            layoutPreviewFrame(
                aspect: window.aspectRatio,
                isFallback: false,
                on: screen,
                anchorRect: anchorRect,
                switcherFrame: switcherFrame,
                animate: animateFrame
            )
        }

        let targetID = window.id
        let maxPx = maxCapturePixelSize(for: window, on: screen)
        let hadInstantPlaceholder = (cached != nil)

        currentCaptureTask = Task { [weak self] in
            let cg = await ThumbnailService.shared.thumbnail(windowID: targetID, pixelSize: maxPx, tier: .preview)
            guard !Task.isCancelled else { return }
            await MainActor.run {
                guard let self, self.captureGeneration == gen, self.currentWindow?.id == targetID else { return }
                if let cg {
                    self.showImagePreview(
                        cgImage: cg,
                        for: window,
                        on: screen,
                        anchorRect: anchorRect,
                        switcherFrame: switcherFrame,
                        animateFrame: false
                    )
                } else if !hadInstantPlaceholder {
                    self.showFallbackCard(
                        for: window,
                        icon: appIcon,
                        title: displayTitle,
                        on: screen,
                        anchorRect: anchorRect,
                        switcherFrame: switcherFrame,
                        animateFrame: false
                    )
                }
            }
        }
    }

    private func showImagePreview(
        cgImage: CGImage,
        for window: WindowInfo,
        on screen: NSScreen,
        anchorRect: NSRect?,
        switcherFrame: NSRect,
        animateFrame: Bool
    ) {
        isFallbackMode = false
        fallbackContainer.isHidden = true
        headerIconView.isHidden = false
        headerTitleLabel.isHidden = false
        previewSurface.isHidden = false

        let aspect = cgImage.height > 0 ? CGFloat(cgImage.width) / CGFloat(cgImage.height) : window.aspectRatio
        layoutPreviewFrame(
            aspect: aspect,
            isFallback: false,
            on: screen,
            anchorRect: anchorRect,
            switcherFrame: switcherFrame,
            animate: animateFrame
        )

        CATransaction.begin()
        CATransaction.setDisableActions(true)
        previewSurface.layer?.backgroundColor = nil
        previewSurface.layer?.contents = cgImage
        previewSurface.layer?.contentsScale = screen.backingScaleFactor
        CATransaction.commit()
    }

    private func showFallbackCard(
        for window: WindowInfo,
        icon: NSImage?,
        title: String,
        on screen: NSScreen,
        anchorRect: NSRect?,
        switcherFrame: NSRect,
        animateFrame: Bool
    ) {
        isFallbackMode = true
        previewSurface.isHidden = true
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        previewSurface.layer?.contents = nil
        CATransaction.commit()
        headerIconView.isHidden = true
        headerTitleLabel.isHidden = true
        fallbackContainer.isHidden = false

        fallbackIconView.image = icon
        fallbackTitleLabel.stringValue = window.ownerName
        if let tab = window.browserTab {
            if !tab.domain.isEmpty, let badge = DomainBadgeCache.shared.image(forDomain: tab.domain) {
                fallbackIconView.image = badge
            }
            fallbackSubtitleLabel.stringValue = tab.domain.isEmpty ? tab.browserName : "\(tab.browserName) · \(tab.domain)"
            fallbackTitleLabel.stringValue = title
        } else if window.isMinimized {
            fallbackSubtitleLabel.stringValue = title == window.ownerName
                ? L10n.t("Minimized window", "已最小化窗口")
                : title
        } else if window.id == 0 {
            fallbackSubtitleLabel.stringValue = L10n.t("No open window · Release to reopen", "无打开窗口 · 松开按键即可重新打开")
        } else {
            fallbackSubtitleLabel.stringValue = title
        }

        layoutPreviewFrame(
            aspect: 1.6,
            isFallback: true,
            on: screen,
            anchorRect: anchorRect,
            switcherFrame: switcherFrame,
            animate: animateFrame
        )
    }

    private func resolvedTitle(for window: WindowInfo) -> String {
        if let tab = window.browserTab {
            let trimmed = window.title.trimmingCharacters(in: .whitespacesAndNewlines)
            return trimmed.isEmpty ? tab.domain : trimmed
        }
        let trimmed = window.title.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? window.ownerName : trimmed
    }

    private func maxCapturePixelSize(for window: WindowInfo, on screen: NSScreen) -> CGSize {
        let vf = screen.visibleFrame
        let scale = max(1.0, min(2.0, screen.backingScaleFactor))
        let maxW = min(680, vf.width * 0.48) * scale
        let maxH = min(440, vf.height * 0.46) * scale
        return CGSize(width: maxW, height: maxH)
    }

    private func layoutPreviewFrame(
        aspect: CGFloat,
        isFallback: Bool,
        on screen: NSScreen,
        anchorRect: NSRect?,
        switcherFrame: NSRect,
        animate: Bool
    ) {
        let vf = screen.visibleFrame
        let gap: CGFloat = 14
        let edgeMargin: CGFloat = 20

        let spaceAbove = max(0, vf.maxY - switcherFrame.maxY - gap - edgeMargin)
        let spaceBelow = max(0, switcherFrame.minY - vf.minY - gap - edgeMargin)
        let placeAbove = spaceAbove >= 220 || spaceAbove >= spaceBelow
        let availVertical = max(120, placeAbove ? spaceAbove : spaceBelow)

        let panelSize: NSSize
        if isFallback {
            panelSize = NSSize(width: 300, height: 74)
        } else {
            let padX: CGFloat = 10
            let headerH: CGFloat = 28
            let padBottom: CGFloat = 10
            let safeAspect = max(0.45, min(2.6, aspect))

            let maxImgW = min(680, vf.width * 0.48) - padX * 2
            let maxImgH = min(min(440, vf.height * 0.46), availVertical) - headerH - padBottom
            let clampedMaxImgH = max(120, maxImgH)

            var imgW = maxImgW
            var imgH = (imgW / safeAspect).rounded()
            if imgH > clampedMaxImgH {
                imgH = clampedMaxImgH
                imgW = (imgH * safeAspect).rounded()
            }
            if imgW > maxImgW {
                imgW = maxImgW
                imgH = (imgW / safeAspect).rounded()
            }
            imgW = max(220, imgW)
            imgH = max(120, imgH)

            panelSize = NSSize(
                width: (imgW + padX * 2).rounded(),
                height: (imgH + headerH + padBottom).rounded()
            )
        }

        let targetCenterX = anchorRect?.midX ?? switcherFrame.midX
        let rawX = targetCenterX - panelSize.width / 2
        let clampedX = min(
            max(vf.minX + edgeMargin, rawX),
            vf.maxX - panelSize.width - edgeMargin
        )

        let y: CGFloat = placeAbove
            ? min(vf.maxY - panelSize.height - edgeMargin, switcherFrame.maxY + gap)
            : max(vf.minY + edgeMargin, switcherFrame.minY - gap - panelSize.height)

        let targetFrame = NSRect(x: clampedX.rounded(), y: y.rounded(), width: panelSize.width, height: panelSize.height)
        let frameDelta = abs(frame.origin.x - targetFrame.origin.x)
            + abs(frame.origin.y - targetFrame.origin.y)
            + abs(frame.size.width - targetFrame.size.width)
            + abs(frame.size.height - targetFrame.size.height)

        if frameDelta < 1.0 {
            layoutInternalSubviews(for: panelSize)
            return
        }

        if animate && isVisible {
            NSAnimationContext.runAnimationGroup { ctx in
                ctx.duration = 0.11
                ctx.timingFunction = CAMediaTimingFunction(name: .easeOut)
                self.animator().setFrame(targetFrame, display: true)
            }
        } else {
            setFrame(targetFrame, display: true, animate: false)
            layoutInternalSubviews(for: panelSize)
        }
    }

    private func layoutInternalSubviews(for size: NSSize) {
        let bounds = NSRect(origin: .zero, size: size)
        surfaceView.frame = bounds

        if isFallbackMode {
            fallbackContainer.frame = bounds
            let iconDim: CGFloat = 40
            let padX: CGFloat = 16
            fallbackIconView.frame = NSRect(
                x: padX,
                y: ((size.height - iconDim) / 2).rounded(),
                width: iconDim,
                height: iconDim
            )
            let textX = fallbackIconView.frame.maxX + 12
            let textW = max(80, size.width - textX - padX)
            fallbackTitleLabel.frame = NSRect(x: textX, y: size.height / 2 + 1, width: textW, height: 18)
            fallbackSubtitleLabel.frame = NSRect(x: textX, y: size.height / 2 - 17, width: textW, height: 16)
            return
        }

        let padX: CGFloat = 10
        let padBottom: CGFloat = 10
        let headerH: CGFloat = 28

        let iconSize: CGFloat = 15
        headerIconView.frame = NSRect(
            x: padX + 2,
            y: size.height - headerH + ((headerH - iconSize) / 2).rounded(),
            width: iconSize,
            height: iconSize
        )
        let titleX = headerIconView.frame.maxX + 6
        headerTitleLabel.frame = NSRect(
            x: titleX,
            y: size.height - headerH + ((headerH - 16) / 2).rounded(),
            width: max(40, size.width - padX - titleX),
            height: 16
        )

        previewSurface.frame = NSRect(
            x: padX,
            y: padBottom,
            width: max(40, size.width - padX * 2),
            height: max(40, size.height - headerH - padBottom)
        )
    }
}
