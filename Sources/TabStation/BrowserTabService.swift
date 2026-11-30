import AppKit
import ApplicationServices
import CoreGraphics

/// Discovers open tabs in running macOS web browsers via bulk Apple Events (no per-tab loops or
/// O(N²) string concatenation), maps each tab to its real macOS parent `CGWindowID` + active state,
/// and provides fast tab-level activation.
final class BrowserTabService {

    static let shared = BrowserTabService()

    struct FetchResult {
        let tabs: [WindowInfo]
        let deniedBrowsers: [String]
    }

    struct ActiveTabDescriptor {
        let title: String
        let url: String
    }

    private struct SupportedBrowser {
        let name: String
        let bundleID: String
        let kind: BrowserKind

        enum BrowserKind {
            case chromium
            case safari
            case arc
        }
    }

    private struct WindowCandidate {
        let windowID: CGWindowID
        let bounds: CGRect
        let title: String
    }

    private let browsers: [SupportedBrowser] = [
        SupportedBrowser(name: "Google Chrome", bundleID: "com.google.Chrome", kind: .chromium),
        SupportedBrowser(name: "Safari", bundleID: "com.apple.Safari", kind: .safari),
        SupportedBrowser(name: "Microsoft Edge", bundleID: "com.microsoft.edgemac", kind: .chromium),
        SupportedBrowser(name: "Brave Browser", bundleID: "com.brave.Browser", kind: .chromium),
        SupportedBrowser(name: "Arc", bundleID: "company.thebrowser.Arc", kind: .arc)
    ]

    private let scriptQueue = DispatchQueue(label: "com.tabstation.BrowserTabService.script", qos: .userInteractive)
    private let activeTabScriptQueue = DispatchQueue(label: "com.tabstation.BrowserTabService.activeTab", qos: .utility)
    private var compiledTabScripts: [String: NSAppleScript] = [:]
    private var compiledActiveTabScripts: [String: NSAppleScript] = [:]

    var supportedBundleIDs: [String] {
        browsers.map(\.bundleID)
    }

    func isSupportedBrowser(bundleID: String?) -> Bool {
        guard let bundleID else { return false }
        return browsers.contains { $0.bundleID == bundleID }
    }

    /// Fetches all open tabs across all running supported browsers silently (no permission prompt).
    func fetchTabs() -> [WindowInfo] {
        fetchTabsResult(promptIfNeeded: false).tabs
    }

    /// Fetches open tabs across running supported browsers, optionally prompting for Automation
    /// permission when invoked explicitly by the user (must be called off the main thread).
    func fetchTabsResult(promptIfNeeded: Bool) -> FetchResult {
        var result: [WindowInfo] = []
        var deniedBrowsers: [String] = []
        let runningApps = NSWorkspace.shared.runningApplications
        let windowsByPID = Self.openBrowserWindowsByPID()

        for browser in browsers {
            // Strictly match a live, regular GUI app by exact bundle ID — never match
            // background/helper processes by name alone, and never send Apple Events
            // if the browser currently has zero open windows.
            guard let app = runningApps.first(where: {
                $0.bundleIdentifier == browser.bundleID
                    && $0.activationPolicy == .regular
                    && !$0.isTerminated
                    && $0.isFinishedLaunching
            }) else {
                continue
            }

            let pid = app.processIdentifier
            guard let pidWindows = windowsByPID[pid], !pidWindows.isEmpty else {
                continue
            }

            let targetBundleID = app.bundleIdentifier ?? browser.bundleID
            let permStatus = Permissions.automationPermission(
                forBundleID: targetBundleID,
                askUserIfNeeded: promptIfNeeded
            )
            if permStatus == OSStatus(errAEEventNotPermitted) {
                deniedBrowsers.append(browser.name)
                continue
            }
            if !promptIfNeeded && permStatus == OSStatus(errAEEventWouldRequireUserConsent) {
                continue
            }

            let (tabs, deniedByScript) = queryTabs(for: browser, pid: pid, pidWindows: pidWindows)
            if deniedByScript {
                deniedBrowsers.append(browser.name)
            } else {
                result.append(contentsOf: tabs)
            }
        }

        return FetchResult(tabs: result, deniedBrowsers: deniedBrowsers)
    }

    /// Returns Layer-0 WindowServer windows grouped by owning PID (in front-to-back Z order).
    private static func openBrowserWindowsByPID() -> [pid_t: [WindowCandidate]] {
        guard let raw = CGWindowListCopyWindowInfo([.excludeDesktopElements], kCGNullWindowID) as? [[String: Any]] else {
            return [:]
        }
        var grouped: [pid_t: [WindowCandidate]] = [:]
        for entry in raw {
            guard let layer = (entry[kCGWindowLayer as String] as? NSNumber)?.intValue, layer == 0,
                  let windowID = (entry[kCGWindowNumber as String] as? NSNumber)?.uint32Value,
                  let ownerPID = (entry[kCGWindowOwnerPID as String] as? NSNumber)?.int32Value,
                  let boundsDict = entry[kCGWindowBounds as String] as? NSDictionary,
                  let bounds = CGRect(dictionaryRepresentation: boundsDict),
                  bounds.width >= 100, bounds.height >= 100 else {
                continue
            }
            let alpha = (entry[kCGWindowAlpha as String] as? NSNumber)?.doubleValue ?? 1.0
            guard alpha > 0.1 else { continue }
            let title = (entry[kCGWindowName as String] as? String) ?? ""
            grouped[ownerPID, default: []].append(WindowCandidate(windowID: windowID, bounds: bounds, title: title))
        }
        return grouped
    }

    /// Compiles a bulk Apple Event script that fetches all windows' tab titles, URLs, active indices,
    /// and bounds in 4 Apple Events total and returns raw AppleEvent lists (parsed in native Swift).
    private func compiledTabScript(for browser: SupportedBrowser) -> NSAppleScript? {
        if let existing = compiledTabScripts[browser.bundleID] {
            return existing
        }

        let scriptSource: String
        switch browser.kind {
        case .chromium:
            scriptSource = """
            tell application id "\(browser.bundleID)"
                try
                    if (count of windows) is 0 then return {}
                on error
                    return {}
                end try
                try
                    set allTitles to title of every tab of every window
                    set allURLs to URL of every tab of every window
                    set activeIdxs to {}
                    try
                        set activeIdxs to active tab index of every window
                    end try
                    set winBounds to {}
                    try
                        set winBounds to bounds of every window
                    end try
                    return {allTitles, allURLs, activeIdxs, winBounds, {}}
                on error
                    set allTitles to {}
                    set allURLs to {}
                    set activeIdxs to {}
                    set winBounds to {}
                    set winCount to count of windows
                    repeat with wIdx from 1 to winCount
                        set w to window wIdx
                        set wT to {}
                        set wU to {}
                        set aIdx to 0
                        set bList to {}
                        try
                            set wT to title of every tab of w
                            set wU to URL of every tab of w
                        end try
                        try
                            set aIdx to (active tab index of w) as integer
                        end try
                        try
                            set bList to bounds of w
                        end try
                        set end of allTitles to wT
                        set end of allURLs to wU
                        set end of activeIdxs to aIdx
                        set end of winBounds to bList
                    end repeat
                    return {allTitles, allURLs, activeIdxs, winBounds, {}}
                end try
            end tell
            """

        case .safari:
            scriptSource = """
            tell application id "\(browser.bundleID)"
                try
                    if (count of windows) is 0 then return {}
                on error
                    return {}
                end try
                try
                    set allTitles to name of every tab of every window
                    set allURLs to URL of every tab of every window
                    set activeIdxs to {}
                    try
                        set activeIdxs to index of current tab of every window
                    end try
                    set winBounds to {}
                    try
                        set winBounds to bounds of every window
                    end try
                    return {allTitles, allURLs, activeIdxs, winBounds, {}}
                on error
                    set allTitles to {}
                    set allURLs to {}
                    set activeIdxs to {}
                    set winBounds to {}
                    set winCount to count of windows
                    repeat with wIdx from 1 to winCount
                        set w to window wIdx
                        set wT to {}
                        set wU to {}
                        set aIdx to 0
                        set bList to {}
                        try
                            set wT to name of every tab of w
                            set wU to URL of every tab of w
                        end try
                        try
                            set aIdx to (index of current tab of w) as integer
                        end try
                        try
                            set bList to bounds of w
                        end try
                        set end of allTitles to wT
                        set end of allURLs to wU
                        set end of activeIdxs to aIdx
                        set end of winBounds to bList
                    end repeat
                    return {allTitles, allURLs, activeIdxs, winBounds, {}}
                end try
            end tell
            """

        case .arc:
            scriptSource = """
            tell application id "\(browser.bundleID)"
                try
                    set winCount to count of windows
                on error
                    return {}
                end try
                if winCount is 0 then return {}
                set allTitles to {}
                set allURLs to {}
                set activeURLs to {}
                set winBounds to {}
                repeat with wIdx from 1 to winCount
                    set w to window wIdx
                    set wT to {}
                    set wU to {}
                    set aURL to ""
                    set bList to {}
                    try
                        set wT to title of every tab of w
                        set wU to URL of every tab of w
                    end try
                    try
                        set aURL to (URL of active tab of w) as string
                    end try
                    try
                        set bList to bounds of w
                    end try
                    set end of allTitles to wT
                    set end of allURLs to wU
                    set end of activeURLs to aURL
                    set end of winBounds to bList
                end repeat
                return {allTitles, allURLs, {}, winBounds, activeURLs}
            end tell
            """
        }

        guard let script = NSAppleScript(source: scriptSource) else { return nil }
        var compileErr: NSDictionary?
        script.compileAndReturnError(&compileErr)
        compiledTabScripts[browser.bundleID] = script
        return script
    }

    private func queryTabs(
        for browser: SupportedBrowser,
        pid: pid_t,
        pidWindows: [WindowCandidate]
    ) -> (tabs: [WindowInfo], permissionDenied: Bool) {
        var error: NSDictionary?
        let descriptor: NSAppleEventDescriptor? = scriptQueue.sync {
            guard let script = compiledTabScript(for: browser) else { return nil }
            return script.executeAndReturnError(&error)
        }
        if let error, let code = error[NSAppleScript.errorNumber] as? Int, code == Int(errAEEventNotPermitted) {
            return ([], true)
        }
        guard let root = descriptor, root.numberOfItems >= 4,
              let allTitlesDesc = root.atIndex(1),
              let allURLsDesc = root.atIndex(2) else {
            return ([], false)
        }
        let activeIdxsDesc = root.atIndex(3)
        let winBoundsDesc = root.atIndex(4)
        let activeURLsDesc = root.numberOfItems >= 5 ? root.atIndex(5) : nil

        let winCount = min(allTitlesDesc.numberOfItems, allURLsDesc.numberOfItems)
        guard winCount > 0 else { return ([], false) }

        struct RawRow {
            let winIndex: Int
            let tabIndex: Int
            let title: String
            let url: String
            let isActive: Bool
            let bounds: CGRect?
        }

        var rows: [RawRow] = []
        var activeTitleByWinIndex: [Int: String] = [:]
        var boundsByWinIndex: [Int: CGRect] = [:]

        for wIdx in 1...winCount {
            guard let winTitles = allTitlesDesc.atIndex(wIdx),
                  let winURLs = allURLsDesc.atIndex(wIdx) else { continue }

            let tabCount = min(winTitles.numberOfItems, winURLs.numberOfItems)
            guard tabCount > 0 else { continue }

            let activeIdx: Int = {
                guard let activeIdxsDesc, wIdx <= activeIdxsDesc.numberOfItems,
                      let item = activeIdxsDesc.atIndex(wIdx),
                      item.descriptorType != typeType else { return 0 }
                return Int(item.int32Value)
            }()

            var activeURLTarget: String = {
                guard let activeURLsDesc, wIdx <= activeURLsDesc.numberOfItems else { return "" }
                return Self.safeString(activeURLsDesc.atIndex(wIdx))
            }()

            let parsedBounds: CGRect? = {
                guard let winBoundsDesc, wIdx <= winBoundsDesc.numberOfItems else { return nil }
                return Self.parseBoundsDescriptor(winBoundsDesc.atIndex(wIdx))
            }()
            if let parsedBounds {
                boundsByWinIndex[wIdx] = parsedBounds
            }

            rows.reserveCapacity(rows.count + tabCount)
            for tIdx in 1...tabCount {
                let title = Self.safeString(winTitles.atIndex(tIdx))
                let url = Self.safeString(winURLs.atIndex(tIdx))
                guard !title.isEmpty || !url.isEmpty else { continue }

                var isActive = false
                if activeIdx > 0 {
                    isActive = (tIdx == activeIdx)
                } else if !activeURLTarget.isEmpty && url == activeURLTarget {
                    isActive = true
                    activeURLTarget = ""
                }

                if isActive && !title.isEmpty {
                    activeTitleByWinIndex[wIdx] = title
                }

                rows.append(RawRow(
                    winIndex: wIdx,
                    tabIndex: tIdx,
                    title: title,
                    url: url,
                    isActive: isActive,
                    bounds: parsedBounds
                ))
            }
        }

        // Resolve each AppleScript window index -> real macOS CGWindowID + bounds.
        var matchedWindowByIndex: [Int: WindowCandidate] = [:]
        var usedWindowIDs = Set<CGWindowID>()
        let uniqueWinIndices = Set(rows.map(\.winIndex)).sorted()

        for wIdx in uniqueWinIndices {
            let desiredBounds = boundsByWinIndex[wIdx]
            let activeTitle = activeTitleByWinIndex[wIdx]

            if let desiredBounds,
               let bestBoundsMatch = pidWindows
                .filter({ !usedWindowIDs.contains($0.windowID) })
                .min(by: { Self.boundsDistance($0.bounds, desiredBounds) < Self.boundsDistance($1.bounds, desiredBounds) }),
               Self.boundsDistance(bestBoundsMatch.bounds, desiredBounds) < 40 {
                matchedWindowByIndex[wIdx] = bestBoundsMatch
                usedWindowIDs.insert(bestBoundsMatch.windowID)
                continue
            }

            if let activeTitle, !activeTitle.isEmpty,
               let titleMatch = pidWindows.first(where: {
                   !usedWindowIDs.contains($0.windowID) &&
                   !$0.title.isEmpty &&
                   $0.title.localizedCaseInsensitiveContains(activeTitle)
               }) {
                matchedWindowByIndex[wIdx] = titleMatch
                usedWindowIDs.insert(titleMatch.windowID)
                continue
            }

            if let nextUnused = pidWindows.first(where: { !usedWindowIDs.contains($0.windowID) }) {
                matchedWindowByIndex[wIdx] = nextUnused
                usedWindowIDs.insert(nextUnused.windowID)
            }
        }

        var items: [WindowInfo] = []
        items.reserveCapacity(rows.count)

        for row in rows {
            let parentCandidate = matchedWindowByIndex[row.winIndex]
            let parentWindowID = parentCandidate?.windowID ?? 0
            let resolvedBounds = parentCandidate?.bounds ?? row.bounds ?? CGRect(x: 0, y: 0, width: 1280, height: 800)

            let virtualID = CGWindowID(
                0x7F000000
                | ((UInt32(pid) & 0x7F) << 16)
                | ((UInt32(row.winIndex) & 0xFF) << 8)
                | (UInt32(row.tabIndex) & 0xFF)
            )

            let tabInfo = BrowserTabInfo(
                url: row.url,
                winIndex: row.winIndex,
                tabIndex: row.tabIndex,
                browserName: browser.name,
                browserBundleID: browser.bundleID,
                parentWindowID: parentWindowID,
                isActiveTab: row.isActive
            )

            let info = WindowInfo(
                id: virtualID,
                pid: pid,
                ownerName: browser.name,
                bundleID: browser.bundleID,
                title: row.title.isEmpty ? row.url : row.title,
                bounds: resolvedBounds,
                isMinimized: false,
                browserTab: tabInfo
            )
            items.append(info)
        }

        return (items, false)
    }

    private static func safeString(_ desc: NSAppleEventDescriptor?) -> String {
        guard let desc, desc.descriptorType != typeType else { return "" }
        return desc.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
    }

    private static func parseBoundsDescriptor(_ desc: NSAppleEventDescriptor?) -> CGRect? {
        guard let desc, desc.numberOfItems == 4,
              let l = desc.atIndex(1),
              let t = desc.atIndex(2),
              let r = desc.atIndex(3),
              let b = desc.atIndex(4) else { return nil }
        let left = Double(l.int32Value)
        let top = Double(t.int32Value)
        let right = Double(r.int32Value)
        let bottom = Double(b.int32Value)
        let width = right - left
        let height = bottom - top
        guard width >= 100, height >= 100 else { return nil }
        return CGRect(x: left, y: top, width: width, height: height)
    }

    private static func boundsDistance(_ a: CGRect, _ b: CGRect) -> CGFloat {
        abs(a.origin.x - b.origin.x)
            + abs(a.origin.y - b.origin.y)
            + abs(a.size.width - b.size.width)
            + abs(a.size.height - b.size.height)
    }

    /// Lightweight, silent query of the frontmost tab's title + URL for a running browser.
    /// Runs on its own queue so it never contends with `S` tab-list queries, and NEVER prompts.
    func queryFrontActiveTabSilently(bundleID: String) -> ActiveTabDescriptor? {
        guard let browser = browsers.first(where: { $0.bundleID == bundleID }) else { return nil }
        guard Permissions.automationPermission(forBundleID: bundleID, askUserIfNeeded: false) == noErr else {
            return nil
        }

        var error: NSDictionary?
        let descriptor: NSAppleEventDescriptor? = activeTabScriptQueue.sync {
            guard let script = compiledActiveTabScript(for: browser) else { return nil }
            return script.executeAndReturnError(&error)
        }
        guard error == nil, let root = descriptor, root.numberOfItems >= 2 else { return nil }
        let title = Self.safeString(root.atIndex(1))
        let url = Self.safeString(root.atIndex(2))
        guard !title.isEmpty || !url.isEmpty else { return nil }
        return ActiveTabDescriptor(title: title, url: url)
    }

    private func compiledActiveTabScript(for browser: SupportedBrowser) -> NSAppleScript? {
        if let existing = compiledActiveTabScripts[browser.bundleID] {
            return existing
        }
        let scriptSource: String
        switch browser.kind {
        case .safari:
            scriptSource = """
            tell application id "\(browser.bundleID)"
                if (count of windows) > 0 then
                    set t to current tab of front window
                    return {name of t, URL of t}
                end if
                return {}
            end tell
            """
        case .chromium, .arc:
            scriptSource = """
            tell application id "\(browser.bundleID)"
                if (count of windows) > 0 then
                    set t to active tab of front window
                    return {title of t, URL of t}
                end if
                return {}
            end tell
            """
        }
        guard let script = NSAppleScript(source: scriptSource) else { return nil }
        var compileErr: NSDictionary?
        script.compileAndReturnError(&compileErr)
        compiledActiveTabScripts[browser.bundleID] = script
        return script
    }

    /// Activates a specific browser tab via AppleScript.
    @discardableResult
    static func activate(tab: BrowserTabInfo) -> Bool {
        let targetExpr: String
        if !tab.browserBundleID.isEmpty {
            targetExpr = "application id \"\(tab.browserBundleID)\""
        } else if let bundleID = shared.browsers.first(where: { $0.name == tab.browserName })?.bundleID {
            targetExpr = "application id \"\(bundleID)\""
        } else {
            targetExpr = "application \"\(tab.browserName)\""
        }

        let scriptSource: String
        switch tab.browserName {
        case "Safari":
            scriptSource = """
            tell \(targetExpr)
                activate
                set index of window \(tab.winIndex) to 1
                set current tab of window 1 to tab \(tab.tabIndex) of window 1
            end tell
            """
        case "Arc":
            scriptSource = """
            tell \(targetExpr)
                activate
                tell window \(tab.winIndex)
                    tell tab \(tab.tabIndex)
                        select
                    end tell
                end tell
            end tell
            """
        default: // Chromium browsers: Chrome, Edge, Brave
            scriptSource = """
            tell \(targetExpr)
                activate
                set index of window \(tab.winIndex) to 1
                set active tab index of window 1 to \(tab.tabIndex)
            end tell
            """
        }

        var error: NSDictionary?
        guard let script = NSAppleScript(source: scriptSource) else { return false }
        script.executeAndReturnError(&error)
        return error == nil
    }

    /// Closes a specific browser tab via AppleScript (used when pressing W or clicking Close on a tab).
    @discardableResult
    static func close(tab: BrowserTabInfo) -> Bool {
        let targetExpr: String
        if !tab.browserBundleID.isEmpty {
            targetExpr = "application id \"\(tab.browserBundleID)\""
        } else if let bundleID = shared.browsers.first(where: { $0.name == tab.browserName })?.bundleID {
            targetExpr = "application id \"\(bundleID)\""
        } else {
            targetExpr = "application \"\(tab.browserName)\""
        }

        let scriptSource = """
        tell \(targetExpr)
            if (count of windows) >= \(tab.winIndex) then
                tell window \(tab.winIndex)
                    if (count of tabs) >= \(tab.tabIndex) then
                        close tab \(tab.tabIndex)
                    end if
                end tell
            end if
        end tell
        """

        var error: NSDictionary?
        guard let script = NSAppleScript(source: scriptSource) else { return false }
        script.executeAndReturnError(&error)
        return error == nil
    }

    /// Queries the currently active URL of the frontmost tab for a given browser process.
    static func queryActiveURL(for pid: pid_t) -> String? {
        let runningApps = NSWorkspace.shared.runningApplications
        guard let app = runningApps.first(where: { $0.processIdentifier == pid }) else { return nil }
        let bundleID = app.bundleIdentifier ?? ""
        if let active = shared.queryFrontActiveTabSilently(bundleID: bundleID) {
            return active.url.isEmpty ? nil : active.url
        }
        return nil
    }
}
