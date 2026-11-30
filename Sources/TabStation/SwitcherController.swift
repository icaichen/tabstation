import AppKit

/// Drives the whole interaction: builds the window list, shows and hides the
/// panel, moves the selection, and commits to the chosen window.
final class SwitcherController {

    private let view = SwitcherView()
    private let panel = SwitcherPanel()
    private let quickLook = QuickLookPanel()

    private var allWindows: [WindowInfo] = []
    private var visibleWindows: [WindowInfo] = []
    private var transientBrowserTabs: [WindowInfo] = []
    private var selectedIndex = 0
    private var appFilterEnabled = false
    private var browserFilterEnabled = false
    private var frontAppPID: pid_t = 0

    /// Bumped on every presentation so in-flight thumbnail loads from a previous
    /// presentation can be discarded.
    private var generation = 0
    private var isAnimatingOut = false
    private var lastActiveAppPID: pid_t = 0

    private(set) var isVisible = false
    private(set) var isQuickLocating = false
    private var locateQuery = ""
    private var locateMatches: [Int] = []
    private var locateMatchCursor = 0

    private var dwellPrewarmWorkItem: DispatchWorkItem?
    private var dwellShowWorkItem: DispatchWorkItem?
    private var transientNoticeWorkItem: DispatchWorkItem?
    private var thumbnailLoadTask: Task<Void, Never>?
    private var quickLookPinnedBySpace = false
    private let dwellPrewarmDelay: TimeInterval = 0.08
    private let dwellShowDelay: TimeInterval = 0.28

    /// Bounded concurrency for ScreenCaptureKit thumbnail capture pool.
    private let maxConcurrentCaptures = 6

    init() {
        panel.contentView = view

        view.onActivate = { [weak self] index in
            self?.setSelection(index, animated: false)
            self?.commit()
        }
        view.onHover = { [weak self] index in
            self?.setSelection(index, animated: false)
        }
        view.onCloseWindow = { [weak self] index in
            self?.closeWindow(at: index)
        }
        view.onSnapLeft = { [weak self] index in
            guard let self, index >= 0, index < self.visibleWindows.count else { return }
            let target = self.visibleWindows[index]
            let activeScreen = self.screenUnderCursor()
            _ = WindowGridManager.snap(window: target, to: .leftHalf, targetScreen: activeScreen)
            self.hide(instant: true)
            WindowActivator.activate(target)
        }
        view.onSnapRight = { [weak self] index in
            guard let self, index >= 0, index < self.visibleWindows.count else { return }
            let target = self.visibleWindows[index]
            let activeScreen = self.screenUnderCursor()
            _ = WindowGridManager.snap(window: target, to: .rightHalf, targetScreen: activeScreen)
            self.hide(instant: true)
            WindowActivator.activate(target)
        }
        view.onSnapPopover = { [weak self] index, anchorView in
            guard let self, index >= 0, index < self.visibleWindows.count else { return }
            self.setSelection(index)
            let target = self.visibleWindows[index]
            let activeScreen = self.screenUnderCursor()
            WindowSnapPanel.shared.onSnapped = { [weak self] msg in
                self?.showTransientNotice(msg)
            }
            WindowSnapPanel.shared.show(for: target, relativeTo: anchorView, targetScreen: activeScreen)
        }
        view.onPinWindow = { [weak self] index in
            guard let self, index >= 0, index < self.visibleWindows.count else { return }
            self.setSelection(index)
            self.togglePinCurrent()
        }

        NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.didActivateApplicationNotification,
            object: nil,
            queue: .main
        ) { [weak self] note in
            guard let app = note.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication else { return }
            let myPID = ProcessInfo.processInfo.processIdentifier
            if app.processIdentifier != myPID && (app.activationPolicy == .regular || app.activationPolicy == .accessory) {
                self?.lastActiveAppPID = app.processIdentifier
            }
        }

        NotificationCenter.default.addObserver(
            forName: .tabStationAppearanceChanged,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            guard let self, self.isVisible else { return }
            let screen = self.screenUnderCursor()
            self.panel.applyAppearancePreferences()
            self.configureView(on: screen)
            self.layoutPanel(on: screen)
            self.view.setSelection(self.selectedIndex, animated: false)
        }
    }

    // Callbacks for interceptor hold-modifier tracking
    var onSwitcherOpen: ((ActiveShortcutRole) -> Void)?
    var onSwitcherClose: (() -> Void)?

    // MARK: - Key handling

    func handle(_ key: SwitcherKey) {
        switch key {
        case .next:
            guard isVisible else {
                let scope = ShortcutScopeStore.load(.primary)
                if scope == .activeApp {
                    return presentFilteredByCurrentApp(role: .primary)
                } else {
                    return present(startingAt: 1)
                }
            }
            moveSelection(by: 1)

        case .previous:
            guard isVisible else {
                let scope = ShortcutScopeStore.load(.primary)
                if scope == .activeApp {
                    return presentFilteredByCurrentApp(role: .primary)
                } else {
                    return present(startingAt: -1)
                }
            }
            moveSelection(by: -1)

        case .moveUp:
            guard isVisible else { return }
            if let next = view.indexMovingVertically(from: selectedIndex, direction: -1) {
                setSelection(next)
            } else {
                moveSelection(by: -1)
            }

        case .moveDown:
            guard isVisible else { return }
            if let next = view.indexMovingVertically(from: selectedIndex, direction: 1) {
                setSelection(next)
            } else {
                moveSelection(by: 1)
            }

        case .startQuickLocate:
            guard isVisible else { return }
            beginQuickLocate()

        case .quickLocateChar(let ch):
            guard isVisible, isQuickLocating else { return }
            appendQuickLocateCharacter(ch)

        case .quickLocateBackspace:
            guard isVisible, isQuickLocating else { return }
            backspaceQuickLocate()

        case .quickLocateCycleMatch(let backwards):
            guard isVisible, isQuickLocating else { return }
            cycleQuickLocateMatch(backwards: backwards)

        case .sameAppNext:
            guard isVisible else {
                let scope = ShortcutScopeStore.load(.sameApp)
                if scope == .allApps {
                    return present(startingAt: 1)
                } else {
                    return presentFilteredByCurrentApp(role: .sameApp)
                }
            }
            if appFilterEnabled {
                moveSelection(by: 1)
            } else {
                cycleWithinCurrentApp(backwards: false)
            }

        case .sameAppPrevious:
            guard isVisible else {
                let scope = ShortcutScopeStore.load(.sameApp)
                if scope == .allApps {
                    return present(startingAt: -1)
                } else {
                    return presentFilteredByCurrentApp(role: .sameApp)
                }
            }
            if appFilterEnabled {
                moveSelection(by: -1)
            } else {
                cycleWithinCurrentApp(backwards: true)
            }

        case .closeWindow:
            guard isVisible else { return }
            closeSelectedWindow()

        case .minimizeWindow:
            guard isVisible else { return }
            minimizeSelectedWindow()

        case .quitApp:
            guard isVisible else { return }
            quitSelectedApp()

        case .quickLook:
            guard isVisible else { return }
            toggleQuickLook()

        case .moveToNextDisplay:
            guard isVisible else { return }
            moveCurrentToNextDisplay()

        case .pinOnTop:
            guard isVisible else { return }
            togglePinCurrent()

        case .toggleBrowserTabs:
            guard isVisible else { return }
            toggleBrowserTabsFilter()

        case .snapLeft:
            guard isVisible, selectedIndex >= 0, selectedIndex < visibleWindows.count else { return }
            let activeScreen = screenUnderCursor()
            let msg = WindowGridManager.cycleLeft(window: visibleWindows[selectedIndex], targetScreen: activeScreen)
            showTransientNotice(msg)

        case .snapRight:
            guard isVisible, selectedIndex >= 0, selectedIndex < visibleWindows.count else { return }
            let activeScreen = screenUnderCursor()
            let msg = WindowGridManager.cycleRight(window: visibleWindows[selectedIndex], targetScreen: activeScreen)
            showTransientNotice(msg)

        case .snapUp:
            guard isVisible, selectedIndex >= 0, selectedIndex < visibleWindows.count else { return }
            let activeScreen = screenUnderCursor()
            let msg = WindowGridManager.cycleUp(window: visibleWindows[selectedIndex], targetScreen: activeScreen)
            showTransientNotice(msg)

        case .snapDown:
            guard isVisible, selectedIndex >= 0, selectedIndex < visibleWindows.count else { return }
            let activeScreen = screenUnderCursor()
            let msg = WindowGridManager.cycleDown(window: visibleWindows[selectedIndex], targetScreen: activeScreen)
            showTransientNotice(msg)

        case .snapCenter:
            guard isVisible, selectedIndex >= 0, selectedIndex < visibleWindows.count else { return }
            let activeScreen = screenUnderCursor()
            let msg = WindowGridManager.snap(window: visibleWindows[selectedIndex], to: .center, targetScreen: activeScreen)
            showTransientNotice(msg)

        case .escape:
            if isQuickLocating {
                exitQuickLocate(clearNotice: true)
                return
            }
            if quickLook.isVisible {
                quickLookPinnedBySpace = false
                quickLook.hideAnimated()
                return
            }
            cancel()

        case .commit:
            commit()
        }
    }

    // MARK: - Presentation

    private func present(startingAt offset: Int) {
        guard buildWindowList(), !allWindows.isEmpty else { return }
        appFilterEnabled = false
        browserFilterEnabled = false
        transientBrowserTabs = []
        applyFilter()
        let index = offset < 0 ? max(0, visibleWindows.count - 1) : min(offset, visibleWindows.count - 1)
        show(initialSelection: index, role: .primary)
    }

    /// Jump straight into the current app's windows, showing strictly that app's windows.
    private func presentFilteredByCurrentApp(role: ActiveShortcutRole) {
        guard buildWindowList() else { return }

        let frontBundleID = NSRunningApplication(processIdentifier: frontAppPID)?.bundleIdentifier
        let appWindows = allWindows.filter {
            $0.pid == frontAppPID || (frontBundleID != nil && $0.bundleID == frontBundleID)
        }

        guard !appWindows.isEmpty else {
            NSSound.beep()
            return
        }

        // WindowListCache already sorts by MRU + background AX order, so avoid synchronous
        // main-thread AX IPC here that could stall CGEventTap on slow/hung applications.
        appFilterEnabled = true
        browserFilterEnabled = false
        transientBrowserTabs = []
        visibleWindows = appWindows
        let initial = appWindows.count > 1 ? 1 : 0
        show(initialSelection: initial, role: role)
    }

    @discardableResult
    private func buildWindowList() -> Bool {
        let currentFrontApp = NSWorkspace.shared.frontmostApplication
        let currentFront = currentFrontApp?.processIdentifier ?? 0
        let myPID = ProcessInfo.processInfo.processIdentifier

        if currentFront != myPID && currentFront != 0 &&
            (currentFrontApp?.activationPolicy == .regular || currentFrontApp?.activationPolicy == .accessory) {
            frontAppPID = currentFront
            lastActiveAppPID = currentFront
        } else if lastActiveAppPID != 0 {
            frontAppPID = lastActiveAppPID
        } else {
            frontAppPID = currentFront
        }

        let snapshot = WindowListCache.shared.snapshot(frontPID: frontAppPID)
        allWindows = snapshot.windows

        return !allWindows.isEmpty
    }

    private func applyFilter() {
        if browserFilterEnabled {
            let indexed = allWindows.filter { $0.browserTab != nil }
            let tabs = transientBrowserTabs.isEmpty ? indexed : transientBrowserTabs
            visibleWindows = tabs.isEmpty ? allWindows : tabs
        } else if appFilterEnabled && frontAppPID != 0 {
            let frontBundleID = NSRunningApplication(processIdentifier: frontAppPID)?.bundleIdentifier
            let filtered = allWindows.filter {
                $0.pid == frontAppPID || (frontBundleID != nil && $0.bundleID == frontBundleID)
            }
            visibleWindows = filtered
        } else {
            visibleWindows = allWindows
        }
        if selectedIndex >= visibleWindows.count {
            selectedIndex = max(0, visibleWindows.count - 1)
        }
    }

    private var outsideClickMonitor: Any?

    private func show(initialSelection: Int, role: ActiveShortcutRole) {
        let screen = screenUnderCursor()
        selectedIndex = min(max(0, initialSelection), max(0, visibleWindows.count - 1))

        view.armMouseHoverGuard()
        panel.applyAppearancePreferences()
        configureView(on: screen)

        layoutPanel(on: screen)
        // Instant presentation with 0ms fade-in delay, matching Apple native Command-Tab
        panel.alphaValue = 1.0
        panel.orderFrontRegardless()

        isVisible = true
        isAnimatingOut = false
        onSwitcherOpen?(role)
        startOutsideClickMonitoring()

        view.setSelection(selectedIndex, animated: false)
        scheduleDwellPreview()
    }

    private func startOutsideClickMonitoring() {
        stopOutsideClickMonitoring()
        outsideClickMonitor = NSEvent.addGlobalMonitorForEvents(matching: [.leftMouseDown, .rightMouseDown]) { [weak self] _ in
            guard let self, self.isVisible else { return }
            let mouse = NSEvent.mouseLocation
            if !self.panel.frame.contains(mouse) {
                DispatchQueue.main.async {
                    self.cancel()
                }
            }
        }
    }

    private func stopOutsideClickMonitoring() {
        if let outsideClickMonitor {
            NSEvent.removeMonitor(outsideClickMonitor)
            self.outsideClickMonitor = nil
        }
    }

    /// Rebuilds the grid and kicks off thumbnail loading. Shared by `show`
    /// and filter/action updates.
    private func configureView(on screen: NSScreen, noticeOverride: [String]? = nil) {
        view.hints = makeHints()
        view.configure(
            items: makeItems(),
            availableHeight: screen.visibleFrame.height,
            availableWidth: screen.visibleFrame.width,
            notice: noticeOverride ?? makeNotice(),
            style: DisplayStyle.current,
            size: ThumbnailSize.current,
            backingScale: screen.backingScaleFactor
        )
        loadThumbnails(on: screen)
    }

    /// Legend for the panel footer, derived from the live shortcuts and enabled features.
    private func makeHints() -> [String] {
        let all = ShortcutStore.loadAll()
        let p = all[.primary] ?? .optionTab
        let s = all[.sameApp] ?? Shortcut(modifiers: [.option], keyCode: KeyCode.grave)
        let activeKey = appFilterEnabled ? s.displayString : p.displayString
        var list = [L10n.t("\(activeKey) next", "\(activeKey) 下一个")]
        if FeaturePreferences.spaceQuickLookEnabled {
            list.append(L10n.t("space peek", "空格 预览"))
        }
        list.append(FeaturePreferences.arrowKeySnappingEnabled
            ? L10n.t("←/→ snap", "←/→ 贴靠")
            : L10n.t("←/→ select", "←/→ 选择"))
        if FeaturePreferences.pinShortcutEnabled {
            list.append(L10n.t("P pin", "P 置顶"))
        }
        if FeaturePreferences.displayMoveShortcutEnabled {
            list.append(L10n.t("D display", "D 跨屏"))
        }
        if FeaturePreferences.browserTabsShortcutEnabled {
            list.append(L10n.t("S tabs", "S 标签页"))
        }
        list.append(L10n.t("' locate", "' 定位"))
        list.append(L10n.t("W close", "W 关闭"))
        return list
    }

    /// Sizes and centres the panel over the screen under the cursor. Must run
    /// after `view.configure`, since the panel's width depends on the items.
    private func layoutPanel(on screen: NSScreen) {
        let size = view.preferredSize(for: screen)
        panel.setContentSize(size)
        panel.setFrameOrigin(origin(for: size, on: screen))
    }

    private func makeItems() -> [SwitcherItem] {
        // Number each window within its app so the caption stays meaningful
        // even when window titles are unavailable (no Screen Recording).
        var counters: [pid_t: (index: Int, total: Int)] = [:]
        var totals: [pid_t: Int] = [:]
        for window in visibleWindows {
            totals[window.pid, default: 0] += 1
        }

        return visibleWindows.map { window in
            let current = counters[window.pid]?.index ?? 0
            counters[window.pid] = (index: current + 1, total: totals[window.pid] ?? 1)
            return SwitcherItem(
                window: window,
                caption: window.caption(windowNumber: current + 1, windowCount: totals[window.pid] ?? 1),
                icon: IconCache.shared.icon(bundleID: window.bundleID, pid: window.pid)
            )
        }
    }

    private func makeNotice() -> [String] {
        return []
    }

    // MARK: - Selection

    private func setSelection(_ index: Int, animated: Bool = true) {
        guard index >= 0, index < visibleWindows.count else { return }
        guard index != selectedIndex else { return }
        selectedIndex = index
        view.setSelection(index, animated: animated)
        cancelDwellPreview()
        if quickLook.isVisible {
            // Keep preview open and smoothly glide to the newly selected window whether
            // triggered by Space or initial dwell (no jarring hide + 360ms re-wait).
            let screen = screenUnderCursor()
            quickLook.update(
                for: visibleWindows[selectedIndex],
                on: screen,
                anchorRect: view.selectedCellScreenRect(),
                switcherFrame: panel.frame
            )
            prewarmQuickLookNeighbors(on: screen)
        } else {
            scheduleDwellPreview()
        }
    }

    private func prewarmQuickLookNeighbors(on screen: NSScreen) {
        guard visibleWindows.count > 1 else { return }
        let count = visibleWindows.count
        let nextIdx = (selectedIndex + 1) % count
        let prevIdx = (selectedIndex - 1 + count) % count
        var neighbors: [WindowInfo] = [visibleWindows[nextIdx]]
        if prevIdx != nextIdx {
            neighbors.append(visibleWindows[prevIdx])
        }
        quickLook.prewarmNeighbors(neighbors, on: screen)
    }

    private func scheduleDwellPreview() {
        cancelDwellPreview()
        guard DisplayStyle.current == .iconsOnly,
              AppearancePreferences.autoPreviewOnHold,
              selectedIndex >= 0, selectedIndex < visibleWindows.count else { return }

        let target = visibleWindows[selectedIndex]
        let screen = screenUnderCursor()

        // Silently capture preview frame after a short pause so display is instant at dwellShowDelay
        let prewarmWork = DispatchWorkItem { [weak self] in
            guard let self, self.isVisible, !self.isAnimatingOut,
                  self.selectedIndex >= 0, self.selectedIndex < self.visibleWindows.count,
                  self.visibleWindows[self.selectedIndex].id == target.id else { return }
            self.quickLook.prewarm(for: target, on: screen)
        }
        dwellPrewarmWorkItem = prewarmWork
        DispatchQueue.main.asyncAfter(deadline: .now() + dwellPrewarmDelay, execute: prewarmWork)

        let showWork = DispatchWorkItem { [weak self] in
            guard let self, self.isVisible, !self.isAnimatingOut,
                  DisplayStyle.current == .iconsOnly,
                  AppearancePreferences.autoPreviewOnHold,
                  self.selectedIndex >= 0, self.selectedIndex < self.visibleWindows.count,
                  self.visibleWindows[self.selectedIndex].id == target.id else { return }
            let liveScreen = self.screenUnderCursor()
            self.quickLook.show(
                for: target,
                on: liveScreen,
                anchorRect: self.view.selectedCellScreenRect(),
                switcherFrame: self.panel.frame
            )
            self.prewarmQuickLookNeighbors(on: liveScreen)
        }
        dwellShowWorkItem = showWork
        DispatchQueue.main.asyncAfter(deadline: .now() + dwellShowDelay, execute: showWork)
    }

    private func cancelDwellPreview() {
        dwellPrewarmWorkItem?.cancel()
        dwellPrewarmWorkItem = nil
        dwellShowWorkItem?.cancel()
        dwellShowWorkItem = nil
    }

    private func moveSelection(by delta: Int) {
        guard !visibleWindows.isEmpty else { return }
        let count = visibleWindows.count
        let next = ((selectedIndex + delta) % count + count) % count
        setSelection(next)
    }

    /// ⌥` — move to the next window *of the same app as the current selection*,
    /// wrapping inside that app's block of the list. If only 1 window of that app exists,
    /// falls back to cycling across all windows so Tab never stalls or ignores keystrokes.
    private func cycleWithinCurrentApp(backwards: Bool) {
        guard !visibleWindows.isEmpty else { return }
        let currentApp = visibleWindows[selectedIndex].pid
        let indices = visibleWindows.indices.filter { visibleWindows[$0].pid == currentApp }
        if indices.count > 1, let position = indices.firstIndex(of: selectedIndex) {
            let step = backwards ? -1 : 1
            let next = ((position + step) % indices.count + indices.count) % indices.count
            setSelection(indices[next])
        } else {
            moveSelection(by: backwards ? -1 : 1)
        }
    }

    // MARK: - Window actions

    private func closeSelectedWindow() {
        closeWindow(at: selectedIndex)
    }

    private func closeWindow(at index: Int) {
        guard index >= 0, index < visibleWindows.count else { return }
        let target = visibleWindows[index]

        if let tab = target.browserTab {
            DispatchQueue.global(qos: .userInteractive).async {
                BrowserTabService.close(tab: tab)
            }
            // Decrement subsequent tabIndex values in the same browser window so rapid `W` presses stay accurate.
            func adjustIndices(_ list: inout [WindowInfo]) {
                list.removeAll(where: { $0.id == target.id })
                for i in list.indices {
                    if let other = list[i].browserTab,
                       list[i].pid == target.pid,
                       other.winIndex == tab.winIndex,
                       other.tabIndex > tab.tabIndex {
                        list[i].browserTab = BrowserTabInfo(
                            url: other.url,
                            winIndex: other.winIndex,
                            tabIndex: other.tabIndex - 1,
                            browserName: other.browserName,
                            browserBundleID: other.browserBundleID,
                            parentWindowID: other.parentWindowID,
                            isActiveTab: other.isActiveTab
                        )
                    }
                }
            }
            adjustIndices(&allWindows)
            adjustIndices(&visibleWindows)
            adjustIndices(&transientBrowserTabs)
            WindowListCache.shared.updateCachedBrowserTabs(transientBrowserTabs)
        } else {
            DispatchQueue.global(qos: .userInteractive).async {
                WindowActivator.close(target)
            }
            allWindows.removeAll(where: { $0.id == target.id })
            visibleWindows.remove(at: index)
        }

        if visibleWindows.isEmpty {
            if browserFilterEnabled {
                toggleBrowserTabsFilter()
                return
            }
            cancel()
            return
        }

        selectedIndex = min(selectedIndex, visibleWindows.count - 1)
        let screen = screenUnderCursor()
        configureView(on: screen)
        layoutPanel(on: screen)
        view.setSelection(selectedIndex, animated: false)
    }

    private func minimizeSelectedWindow() {
        guard selectedIndex >= 0, selectedIndex < visibleWindows.count else { return }
        let target = visibleWindows[selectedIndex]
        DispatchQueue.global(qos: .userInteractive).async {
            WindowActivator.minimize(target)
        }

        // If not showing minimized windows in switcher, remove from strip
        if !UserDefaults.standard.bool(forKey: "TabStation.showMinimized") {
            allWindows.removeAll(where: { $0.id == target.id })
            visibleWindows.remove(at: selectedIndex)
            if visibleWindows.isEmpty {
                cancel()
                return
            }
            selectedIndex = min(selectedIndex, visibleWindows.count - 1)
        }
        let screen = screenUnderCursor()
        configureView(on: screen)
        layoutPanel(on: screen)
        view.setSelection(selectedIndex, animated: false)
    }

    private func quitSelectedApp() {
        guard selectedIndex >= 0, selectedIndex < visibleWindows.count else { return }
        let pid = visibleWindows[selectedIndex].pid
        WindowActivator.quitApp(pid: pid)

        allWindows.removeAll(where: { $0.pid == pid })
        visibleWindows.removeAll(where: { $0.pid == pid })

        if visibleWindows.isEmpty {
            cancel()
            return
        }

        selectedIndex = min(selectedIndex, visibleWindows.count - 1)
        let screen = screenUnderCursor()
        configureView(on: screen)
        layoutPanel(on: screen)
        view.setSelection(selectedIndex, animated: false)
    }

    // MARK: - Commit / cancel

    private func commit() {
        guard isVisible, !isAnimatingOut else { return }
        guard selectedIndex >= 0, selectedIndex < visibleWindows.count else { return cancel() }
        let target = visibleWindows[selectedIndex]
        let activeScreen = screenUnderCursor()
        hide(instant: true)

        // 1. Immediately activate and focus the chosen window with 0ms latency
        WindowActivator.activate(target)

        // If activating a browser tab, capture its live preview right after the browser switches to it.
        if let tab = target.browserTab {
            BrowserTabPreviewRecorder.shared.recordTabAfterActivation(tab, title: target.title, pid: target.pid)
        }

        // 2. If multi-monitor summon is enabled, move the window to active monitor asynchronously
        let followActive = GeneralPreferences.followActiveDisplay
        if followActive && NSScreen.screens.count > 1 {
            let winScreen = WindowGridManager.screenContaining(window: target)
            if winScreen != activeScreen {
                DisplayDispatcher.moveAsync(window: target, to: activeScreen)
            }
        }
    }

    /// Immediately strips the HUD window from WindowServer on modifier release (< 1ms)
    /// while leaving state intact for `commit()` right after on the main queue.
    func hidePanelImmediately() {
        cancelDwellPreview()
        exitQuickLocate(clearNotice: false)
        thumbnailLoadTask?.cancel()
        thumbnailLoadTask = nil
        transientNoticeWorkItem?.cancel()
        transientNoticeWorkItem = nil
        quickLookPinnedBySpace = false
        guard isVisible, !isAnimatingOut else { return }
        WindowSnapPanel.shared.closeAnimated()
        quickLook.hideImmediately()
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        panel.orderOut(nil)
        CATransaction.commit()
        CATransaction.flush()
    }

    func cancel() {
        guard isVisible else { return }
        hide(instant: true)
    }

    private func hide(instant: Bool = true) {
        cancelDwellPreview()
        exitQuickLocate(clearNotice: false)
        thumbnailLoadTask?.cancel()
        thumbnailLoadTask = nil
        transientNoticeWorkItem?.cancel()
        transientNoticeWorkItem = nil
        quickLookPinnedBySpace = false
        stopOutsideClickMonitoring()
        WindowSnapPanel.shared.closeAnimated()
        if instant || DisplayStyle.current == .iconsOnly {
            quickLook.hideImmediately()
        } else if quickLook.isVisible {
            quickLook.hideAnimated()
        }

        let topWindowsToPrewarm = Array(visibleWindows.prefix(3))
        let screenScale = max(1.0, min(2.0, screenUnderCursor().backingScaleFactor))

        isAnimatingOut = true
        isVisible = false
        appFilterEnabled = false
        browserFilterEnabled = false
        transientBrowserTabs = []

        if instant || DisplayStyle.current == .iconsOnly {
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            panel.orderOut(nil)
            CATransaction.commit()
            CATransaction.flush()
            isAnimatingOut = false
            generation += 1  // abandon in-flight captures
            onSwitcherClose?()
            WindowListCache.shared.invalidateAndPrewarm()
            schedulePostClosePrewarm(windows: topWindowsToPrewarm, backingScale: screenScale)
            return
        }

        NSAnimationContext.runAnimationGroup({ context in
            context.duration = Motion.hide
            context.timingFunction = CAMediaTimingFunction(name: .easeIn)
            panel.animator().alphaValue = 0
        }, completionHandler: { [weak self] in
            guard let self else { return }
            self.panel.orderOut(nil)
            self.isAnimatingOut = false
            self.generation += 1  // abandon in-flight captures
            self.onSwitcherClose?()
            WindowListCache.shared.invalidateAndPrewarm()
            self.schedulePostClosePrewarm(windows: topWindowsToPrewarm, backingScale: screenScale)
        })
    }

    /// Silently refreshes the top MRU windows shortly after the switcher closes so the next
    /// press of ⌥Tab renders warm frame-0 screenshots immediately.
    private func schedulePostClosePrewarm(windows: [WindowInfo], backingScale: CGFloat) {
        guard Permissions.screenRecordingGranted, !windows.isEmpty else { return }
        let style = DisplayStyle.current
        guard style != .iconsOnly || AppearancePreferences.autoPreviewOnHold else { return }

        let size = ThumbnailSize.current
        let tier: ThumbnailService.ResolutionTier = style == .iconsOnly ? .preview : .thumbnail
        let targets = windows.filter { $0.id > 0 && $0.browserTab == nil }.prefix(2)
        guard !targets.isEmpty else { return }

        Task.detached(priority: .utility) {
            try? await Task.sleep(nanoseconds: 250_000_000)
            for win in targets {
                let pixelSize: CGSize
                if tier == .preview {
                    pixelSize = CGSize(width: 680 * backingScale, height: 440 * backingScale)
                } else {
                    let w = min(size.maxWidth, max(size.minWidth, (size.baseHeight * win.aspectRatio).rounded()))
                    pixelSize = CGSize(width: w * backingScale, height: size.baseHeight * backingScale)
                }
                await ThumbnailService.shared.prewarmWindow(windowID: win.id, pixelSize: pixelSize, tier: tier)
            }
        }
    }

    // MARK: - Quick Locate (`'` + name)

    private func beginQuickLocate() {
        isQuickLocating = true
        locateQuery = ""
        locateMatches = []
        locateMatchCursor = 0
        transientNoticeWorkItem?.cancel()
        transientNoticeWorkItem = nil
        setNotices([L10n.t("' _  (type name to jump · esc exit)", "' _（输入名称直达 · esc 退出）")])
    }

    private func exitQuickLocate(clearNotice: Bool) {
        let wasLocating = isQuickLocating
        isQuickLocating = false
        locateQuery = ""
        locateMatches = []
        locateMatchCursor = 0
        if clearNotice && wasLocating {
            setNotices(makeNotice())
        }
    }

    private func appendQuickLocateCharacter(_ ch: Character) {
        guard locateQuery.count < 32 else { return }
        if ch == " " && locateQuery.isEmpty { return }
        locateQuery.append(ch)
        applyQuickLocateQuery()
    }

    private func backspaceQuickLocate() {
        guard !locateQuery.isEmpty else {
            exitQuickLocate(clearNotice: true)
            return
        }
        locateQuery.removeLast()
        if locateQuery.isEmpty {
            locateMatches = []
            locateMatchCursor = 0
            setNotices([L10n.t("' _  (type name to jump · esc exit)", "' _（输入名称直达 · esc 退出）")])
        } else {
            applyQuickLocateQuery()
        }
    }

    private func cycleQuickLocateMatch(backwards: Bool) {
        guard !locateMatches.isEmpty else {
            if locateQuery.isEmpty {
                exitQuickLocate(clearNotice: true)
            }
            return
        }
        let count = locateMatches.count
        let delta = backwards ? -1 : 1
        locateMatchCursor = ((locateMatchCursor + delta) % count + count) % count
        setSelection(locateMatches[locateMatchCursor])
        updateQuickLocateNotice()
    }

    private func applyQuickLocateQuery() {
        let q = locateQuery.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !q.isEmpty else { return }

        var scored: [(index: Int, score: Int)] = []
        scored.reserveCapacity(visibleWindows.count)

        for (idx, win) in visibleWindows.enumerated() {
            if let score = Self.locateScore(query: q, window: win) {
                scored.append((idx, score))
            }
        }

        scored.sort { lhs, rhs in
            if lhs.score != rhs.score { return lhs.score > rhs.score }
            return lhs.index < rhs.index
        }

        locateMatches = scored.map(\.index)
        locateMatchCursor = 0
        if let first = locateMatches.first {
            setSelection(first)
        }
        updateQuickLocateNotice()
    }

    private func updateQuickLocateNotice() {
        transientNoticeWorkItem?.cancel()
        transientNoticeWorkItem = nil
        if locateMatches.isEmpty {
            setNotices([L10n.t("' \(locateQuery)  (no match)", "' \(locateQuery)（无匹配）")])
        } else if locateMatches.count == 1 {
            setNotices(["' \(locateQuery)"])
        } else {
            setNotices([L10n.t(
                "' \(locateQuery)  ·  \(locateMatchCursor + 1)/\(locateMatches.count)  (' next)",
                "' \(locateQuery)  ·  \(locateMatchCursor + 1)/\(locateMatches.count)（再按 ' 下一个）"
            )])
        }
    }

    /// Scores how well `window` matches a quick-locate query without hiding any cards.
    private static func locateScore(query: String, window: WindowInfo) -> Int? {
        let owner = window.ownerName.lowercased()
        let title = window.title.lowercased()
        let domain = window.browserTab?.domain.lowercased() ?? ""

        // 1. Exact start-of-string prefix on app name or tab domain (e.g. 'f -> Finder, 'g -> github.com)
        if owner.hasPrefix(query) || (!domain.isEmpty && domain.hasPrefix(query)) {
            return 1000
        }
        // 2. Word-boundary prefix on app name (e.g. 'chr -> Google Chrome, 'code -> Visual Studio Code)
        if hasWordPrefix(query, in: owner) {
            return 920
        }
        // 3. Title prefix or word-boundary prefix on title/domain
        if title.hasPrefix(query) || (!domain.isEmpty && hasWordPrefix(query, in: domain)) {
            return 850
        }
        if hasWordPrefix(query, in: title) {
            return 780
        }
        // 4. Substring match on app name / domain / title
        if owner.contains(query) || (!domain.isEmpty && domain.contains(query)) {
            return 620
        }
        if title.contains(query) {
            return 520
        }
        // 5. Fuzzy subsequence match across owner + domain + title (e.g. 'vsc -> Visual Studio Code)
        let combined = domain.isEmpty ? "\(owner) \(title)" : "\(domain) \(title) \(owner)"
        if isSubsequence(query, in: combined) {
            return 260
        }
        return nil
    }

    private static func hasWordPrefix(_ query: String, in text: String) -> Bool {
        var atBoundary = true
        var idx = text.startIndex
        while idx < text.endIndex {
            let ch = text[idx]
            if atBoundary && text[idx...].hasPrefix(query) {
                return true
            }
            atBoundary = !ch.isLetter && !ch.isNumber
            idx = text.index(after: idx)
        }
        return false
    }

    private static func isSubsequence(_ query: String, in text: String) -> Bool {
        var qIdx = query.startIndex
        var tIdx = text.startIndex
        while qIdx < query.endIndex && tIdx < text.endIndex {
            if query[qIdx] == text[tIdx] {
                qIdx = query.index(after: qIdx)
            }
            tIdx = text.index(after: tIdx)
        }
        return qIdx == query.endIndex
    }

    // MARK: - Workstation Actions

    private func toggleQuickLook() {
        guard FeaturePreferences.spaceQuickLookEnabled else { return }
        cancelDwellPreview()
        guard selectedIndex >= 0, selectedIndex < visibleWindows.count else { return }
        let target = visibleWindows[selectedIndex]
        let screen = screenUnderCursor()
        quickLookPinnedBySpace = !quickLook.isVisible
        quickLook.toggle(
            for: target,
            on: screen,
            anchorRect: view.selectedCellScreenRect(),
            switcherFrame: panel.frame
        )
        if quickLook.isVisible {
            prewarmQuickLookNeighbors(on: screen)
        }
    }

    private func moveCurrentToNextDisplay() {
        guard selectedIndex >= 0, selectedIndex < visibleWindows.count else { return }
        let target = visibleWindows[selectedIndex]
        DisplayDispatcher.moveToNextDisplayAsync(window: target) { [weak self] msg in
            guard let self, self.isVisible else { return }
            self.showTransientNotice(msg)
            if self.quickLook.isVisible {
                self.quickLook.update(
                    for: target,
                    on: self.screenUnderCursor(),
                    anchorRect: self.view.selectedCellScreenRect(),
                    switcherFrame: self.panel.frame
                )
            }
        }
    }

    private func togglePinCurrent() {
        guard selectedIndex >= 0, selectedIndex < visibleWindows.count else { return }
        let target = visibleWindows[selectedIndex]
        let res = PinManager.shared.togglePin(for: target, on: screenUnderCursor())
        showTransientNotice(res.message)
    }

    private func toggleBrowserTabsFilter() {
        guard FeaturePreferences.browserTabsShortcutEnabled else { return }
        exitQuickLocate(clearNotice: false)

        if browserFilterEnabled {
            browserFilterEnabled = false
            transientBrowserTabs = []
            applyFilter()
            let screen = screenUnderCursor()
            selectedIndex = min(selectedIndex, max(0, visibleWindows.count - 1))
            let noticeText = L10n.t("Showing all windows", "显示全部窗口")
            configureView(on: screen, noticeOverride: [noticeText])
            layoutPanel(on: screen)
            view.setSelection(selectedIndex, animated: false)
            refreshPreviewAfterFilterChange(on: screen)
            scheduleTransientNoticeClear()
            return
        }

        browserFilterEnabled = true
        let existingTabs = allWindows.filter { $0.browserTab != nil }
        let cached = existingTabs.isEmpty ? WindowListCache.shared.cachedBrowserTabsSnapshot() : existingTabs
        if !cached.isEmpty {
            transientBrowserTabs = cached
            applyFilter()
            let screen = screenUnderCursor()
            selectedIndex = 0
            view.armMouseHoverGuard()
            let noticeText = L10n.t(
                "Browser Tabs (\(cached.count)) — S to exit",
                "浏览器标签页（\(cached.count)）— 再按 S 退出"
            )
            configureView(on: screen, noticeOverride: [noticeText])
            layoutPanel(on: screen)
            view.setSelection(0, animated: false)
            refreshPreviewAfterFilterChange(on: screen)
            scheduleTransientNoticeClear()
        } else {
            showTransientNotice(L10n.t("Loading browser tabs…", "正在加载浏览器标签页…"))
        }

        let currentGen = generation
        DispatchQueue.global(qos: .userInteractive).async { [weak self] in
            let fetchResult = BrowserTabService.shared.fetchTabsResult(promptIfNeeded: true)
            let freshTabs = fetchResult.tabs
            WindowListCache.shared.updateCachedBrowserTabs(freshTabs)
            TabPreviewCache.shared.warmFromDisk(for: freshTabs)
            DispatchQueue.main.async { [weak self] in
                guard let self, self.isVisible, self.browserFilterEnabled, self.generation == currentGen else { return }
                guard !freshTabs.isEmpty else {
                    self.browserFilterEnabled = false
                    self.transientBrowserTabs = []
                    self.applyFilter()
                    let screen = self.screenUnderCursor()
                    self.selectedIndex = min(self.selectedIndex, max(0, self.visibleWindows.count - 1))
                    let errNotice: String
                    if !fetchResult.deniedBrowsers.isEmpty {
                        let names = fetchResult.deniedBrowsers.joined(separator: ", ")
                        errNotice = L10n.t(
                            "Allow Automation for \(names) in Privacy Settings",
                            "请在系统隐私设置中允许控制 \(names)"
                        )
                    } else {
                        errNotice = L10n.t("No open browser tabs found", "未检测到打开的浏览器标签页")
                    }
                    self.configureView(on: screen, noticeOverride: [errNotice])
                    self.layoutPanel(on: screen)
                    self.view.setSelection(self.selectedIndex, animated: false)
                    self.scheduleTransientNoticeClear()
                    return
                }
                self.transientBrowserTabs = freshTabs
                if !self.browserTabsEqual(cached, freshTabs) {
                    self.applyFilter()
                    let screen = self.screenUnderCursor()
                    self.selectedIndex = min(self.selectedIndex, max(0, freshTabs.count - 1))
                    let noticeText = L10n.t(
                        "Browser Tabs (\(freshTabs.count)) — S to exit",
                        "浏览器标签页（\(freshTabs.count)）— 再按 S 退出"
                    )
                    self.configureView(on: screen, noticeOverride: [noticeText])
                    self.layoutPanel(on: screen)
                    self.view.setSelection(self.selectedIndex, animated: false)
                    self.refreshPreviewAfterFilterChange(on: screen)
                    self.scheduleTransientNoticeClear()
                }
            }
        }
    }

    private func refreshPreviewAfterFilterChange(on screen: NSScreen) {
        guard selectedIndex >= 0, selectedIndex < visibleWindows.count else { return }
        if quickLook.isVisible {
            quickLook.update(
                for: visibleWindows[selectedIndex],
                on: screen,
                anchorRect: view.selectedCellScreenRect(),
                switcherFrame: panel.frame
            )
            prewarmQuickLookNeighbors(on: screen)
        } else {
            scheduleDwellPreview()
        }
    }

    private func browserTabsEqual(_ lhs: [WindowInfo], _ rhs: [WindowInfo]) -> Bool {
        guard lhs.count == rhs.count else { return false }
        for (a, b) in zip(lhs, rhs) {
            if a.id != b.id
                || a.title != b.title
                || a.browserTab?.url != b.browserTab?.url
                || a.browserTab?.isActiveTab != b.browserTab?.isActiveTab
                || a.browserTab?.parentWindowID != b.browserTab?.parentWindowID {
                return false
            }
        }
        return true
    }

    private func showTransientNotice(_ text: String) {
        setNotices([text])
        scheduleTransientNoticeClear()
    }

    private func scheduleTransientNoticeClear() {
        transientNoticeWorkItem?.cancel()
        let work = DispatchWorkItem { [weak self] in
            guard let self, self.isVisible else { return }
            self.setNotices(self.makeNotice())
        }
        transientNoticeWorkItem = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 2.5, execute: work)
    }

    private func setNotices(_ list: [String]) {
        let hadNotice = view.notices.contains { !$0.isEmpty }
        let hasNotice = list.contains { !$0.isEmpty }
        view.notices = list
        guard isVisible else { return }
        if hadNotice != hasNotice {
            layoutPanel(on: screenUnderCursor())
            view.layoutSubtreeIfNeeded()
        }
    }

    // MARK: - Screens

    private func screenUnderCursor() -> NSScreen {
        let mouse = NSEvent.mouseLocation
        return NSScreen.screens.first { NSMouseInRect(mouse, $0.frame, false) }
            ?? NSScreen.main
            ?? NSScreen.screens.first
            ?? NSScreen()
    }

    private func origin(for size: CGSize, on screen: NSScreen) -> NSPoint {
        let frame = screen.visibleFrame
        // Slightly above centre, so it doesn't cover the thing you're switching to.
        let x = frame.midX - size.width / 2
        let y = frame.midY - size.height / 2 + size.height * 0.08
        return NSPoint(x: x.rounded(), y: y.rounded())
    }

    // MARK: - Thumbnails

    private func loadThumbnails(on screen: NSScreen) {
        thumbnailLoadTask?.cancel()
        thumbnailLoadTask = nil

        guard DisplayStyle.current != .iconsOnly else {
            return
        }

        let canCaptureScreen = Permissions.screenRecordingGranted

        generation += 1
        let gen = generation
        let metrics = view.thumbnailMetrics
        let scale = max(1.0, min(2.0, screen.backingScaleFactor))
        let service = ThumbnailService.shared

        enum TargetKind {
            case window(CGWindowID)
            case activeBrowserTab(BrowserTabInfo, title: String, captureWindowID: CGWindowID)
            case cachedBrowserTab(BrowserTabInfo, title: String)
        }

        struct LoadTarget {
            let index: Int
            let cellWindowID: CGWindowID
            let size: CGSize
            let hadCached: Bool
            let kind: TargetKind
        }

        var targets: [LoadTarget] = []
        targets.reserveCapacity(visibleWindows.count)

        for (index, window) in visibleWindows.enumerated() {
            let width = min(metrics.maxWidth, max(metrics.minWidth, (metrics.height * window.aspectRatio).rounded()))
            let size = CGSize(width: width * scale, height: metrics.height * scale)

            if let tab = window.browserTab {
                let ramHit = TabPreviewCache.shared.cachedImage(for: tab, title: window.title) != nil
                if canCaptureScreen && tab.isActiveTab && tab.parentWindowID > 0 {
                    // Always keep the currently active browser tab fresh via live ScreenCaptureKit capture.
                    if ramHit,
                       let liveCached = service.bestCachedImage(windowID: tab.parentWindowID, preferredTier: .thumbnail),
                       liveCached.isFresh {
                        continue
                    }
                    targets.append(LoadTarget(
                        index: index,
                        cellWindowID: window.id,
                        size: size,
                        hadCached: ramHit,
                        kind: .activeBrowserTab(tab, title: window.title, captureWindowID: tab.parentWindowID)
                    ))
                } else if !ramHit && TabPreviewCache.shared.hasDiskPreview(for: tab, title: window.title) {
                    // Background tab has a JPEG on disk not yet in RAM: load asynchronously.
                    targets.append(LoadTarget(
                        index: index,
                        cellWindowID: window.id,
                        size: size,
                        hadCached: false,
                        kind: .cachedBrowserTab(tab, title: window.title)
                    ))
                }
                continue
            }

            guard canCaptureScreen, window.id > 0 else { continue }

            // Frame-0 cached images were already painted synchronously by SwitcherView.configure().
            // Skip fresh cache hits completely; refresh only stale or missing ones.
            if let cached = service.bestCachedImage(windowID: window.id, preferredTier: .thumbnail) {
                if cached.isFresh {
                    continue
                }
                targets.append(LoadTarget(
                    index: index,
                    cellWindowID: window.id,
                    size: size,
                    hadCached: true,
                    kind: .window(window.id)
                ))
            } else {
                targets.append(LoadTarget(
                    index: index,
                    cellWindowID: window.id,
                    size: size,
                    hadCached: false,
                    kind: .window(window.id)
                ))
            }
        }
        guard !targets.isEmpty else { return }

        // Prioritize uncached items first, then closest to the active selection so the user's
        // focus target and immediate neighbors sharpen before offscreen/distant rows.
        let focusIdx = selectedIndex
        targets.sort { lhs, rhs in
            if lhs.hadCached != rhs.hadCached {
                return !lhs.hadCached
            }
            let dl = abs(lhs.index - focusIdx)
            let dr = abs(rhs.index - focusIdx)
            if dl != dr { return dl < dr }
            return lhs.index < rhs.index
        }

        let maxConc = maxConcurrentCaptures
        thumbnailLoadTask = Task { [weak self] in
            guard let self else { return }

            func fetchImage(for target: LoadTarget) async -> CGImage? {
                switch target.kind {
                case .window(let wid):
                    return await service.thumbnail(windowID: wid, pixelSize: target.size)
                case .activeBrowserTab(let tab, let title, let captureWID):
                    if let cg = await service.thumbnail(windowID: captureWID, pixelSize: target.size, tier: .preview) {
                        TabPreviewCache.shared.store(cg, for: tab, title: title)
                        return cg
                    }
                    return await TabPreviewCache.shared.loadImage(for: tab, title: title)
                case .cachedBrowserTab(let tab, let title):
                    return await TabPreviewCache.shared.loadImage(for: tab, title: title)
                }
            }

            await withTaskGroup(of: (Int, CGWindowID, CGImage?, Bool).self) { group in
                var nextIdx = 0
                let initialCount = min(maxConc, targets.count)
                while nextIdx < initialCount {
                    let target = targets[nextIdx]
                    nextIdx += 1
                    group.addTask {
                        let image = await fetchImage(for: target)
                        return (target.index, target.cellWindowID, image, target.hadCached)
                    }
                }

                for await (cellIdx, id, cgImage, hadCached) in group {
                    if Task.isCancelled || gen != self.generation {
                        group.cancelAll()
                        return
                    }
                    if cgImage != nil || !hadCached {
                        await MainActor.run {
                            guard gen == self.generation else { return }
                            self.view.applyThumbnail(cgImage, at: cellIdx, windowID: id, scale: scale)
                        }
                    }
                    if nextIdx < targets.count, !Task.isCancelled, gen == self.generation {
                        let target = targets[nextIdx]
                        nextIdx += 1
                        group.addTask {
                            let image = await fetchImage(for: target)
                            return (target.index, target.cellWindowID, image, target.hadCached)
                        }
                    }
                }
            }
        }
    }
}

// MARK: - Small helpers

extension Array {
    /// Fixed-size batches, used to bound how many screenshots we ask
    /// ScreenCaptureKit for at once.
    func chunked(into size: Int) -> [[Element]] {
        guard size > 0 else { return [self] }
        return stride(from: 0, to: count, by: size).map {
            Array(self[$0..<Swift.min($0 + size, count)])
        }
    }
}