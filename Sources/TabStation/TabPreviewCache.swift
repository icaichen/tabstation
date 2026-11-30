import AppKit
import ApplicationServices
import CoreGraphics
import CryptoKit
import ImageIO
import UniformTypeIdentifiers

/// Thread-safe, disk-backed LRU cache of browser tab screenshots.
/// Enables real, pixel-accurate window previews for browser tabs in both the switcher grid
/// and QuickLook panel — instant frame-0 hits from RAM, with automatic disk persistence across restarts.
final class TabPreviewCache: @unchecked Sendable {
    static let shared = TabPreviewCache()

    private struct MemoryEntry {
        let image: CGImage
        var lastAccess: TimeInterval
        let capturedAt: TimeInterval
    }

    private let lock = NSLock()
    private var memoryCache: [String: MemoryEntry] = [:]
    /// In-memory index of existing JPEG filenames on disk so uncached background tabs
    /// short-circuit in ~50ns without touching the filesystem or serial diskQueue.
    private var knownDiskFiles: Set<String> = []
    private var diskIndexLoaded = false
    private let maxMemoryEntries = 80
    private let maxDiskFiles = 140
    private let diskQueue = DispatchQueue(label: "com.tabstation.TabPreviewCache.disk", qos: .utility)
    private let cacheDir: URL

    private init() {
        let base = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask).first
            ?? URL(fileURLWithPath: NSTemporaryDirectory(), isDirectory: true)
        cacheDir = base
            .appendingPathComponent("com.tabstation.TabStation", isDirectory: true)
            .appendingPathComponent("tab-previews", isDirectory: true)
        try? FileManager.default.createDirectory(at: cacheDir, withIntermediateDirectories: true)

        diskQueue.async { [weak self] in
            self?.loadDiskIndex()
        }
    }

    private func loadDiskIndex() {
        let names = (try? FileManager.default.contentsOfDirectory(atPath: cacheDir.path)) ?? []
        let set = Set(names.filter { $0.hasSuffix(".jpg") })
        lock.lock()
        knownDiskFiles = set
        diskIndexLoaded = true
        lock.unlock()
    }

    /// Fast O(1) synchronous check: returns true if a disk preview JPEG exists for this tab.
    func hasDiskPreview(for tab: BrowserTabInfo, title: String) -> Bool {
        let candidateKeys = keys(for: tab, title: title)
        guard !candidateKeys.isEmpty else { return false }
        lock.lock()
        let loaded = diskIndexLoaded
        let files = knownDiskFiles
        lock.unlock()
        guard loaded else { return true }
        for key in candidateKeys {
            if files.contains(diskFilename(for: key)) {
                return true
            }
        }
        return false
    }

    // MARK: - Key Normalization

    static func normalizedURLKey(bundleID: String, url: String) -> String? {
        let trimmed = url.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, trimmed != "about:blank", trimmed != "chrome://newtab/" else { return nil }
        return "\(bundleID)|u|\(trimmed)"
    }

    static func normalizedTitleKey(bundleID: String, title: String) -> String? {
        let cleaned = cleanWindowTitle(title)
        guard cleaned.count >= 2 else { return nil }
        return "\(bundleID)|t|\(cleaned.lowercased())"
    }

    /// Strips browser-appended window title suffixes (e.g. " - Google Chrome", " - Audio playing - Google Chrome")
    /// so CGWindowName matches AppleScript tab titles cleanly.
    static func cleanWindowTitle(_ raw: String) -> String {
        var s = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        let suffixes = [
            " - Google Chrome",
            " – Google Chrome",
            " - Brave",
            " – Brave",
            " - Microsoft Edge",
            " – Microsoft Edge",
            " - Microsoft\u{200B} Edge",
            " - Arc",
            " – Arc",
            " - Safari"
        ]
        // Chrome profile windows look like "<Tab Title> - Google Chrome - ProfileName"
        if let range = s.range(of: " - Google Chrome - ", options: .backwards) {
            s = String(s[..<range.lowerBound])
        }
        for suffix in suffixes {
            if s.hasSuffix(suffix) {
                s = String(s.dropLast(suffix.count))
                break
            }
        }
        let extraSuffixes = [
            " - Audio playing",
            " - Audio muted",
            " - High memory usage",
            " - Work",
            " - Personal"
        ]
        for suffix in extraSuffixes {
            if s.hasSuffix(suffix) {
                s = String(s.dropLast(suffix.count))
            }
        }
        return s.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private func keys(for tab: BrowserTabInfo, title: String) -> [String] {
        let bundle = tab.browserBundleID.isEmpty ? bundleIDForName(tab.browserName) : tab.browserBundleID
        var list: [String] = []
        if let urlKey = Self.normalizedURLKey(bundleID: bundle, url: tab.url) {
            list.append(urlKey)
        }
        if let titleKey = Self.normalizedTitleKey(bundleID: bundle, title: title) {
            list.append(titleKey)
        }
        return list
    }

    private func bundleIDForName(_ name: String) -> String {
        switch name {
        case "Google Chrome": return "com.google.Chrome"
        case "Safari": return "com.apple.Safari"
        case "Microsoft Edge": return "com.microsoft.edgemac"
        case "Brave Browser": return "com.brave.Browser"
        case "Arc": return "company.thebrowser.Arc"
        default: return name
        }
    }

    // MARK: - Synchronous RAM Lookup (Frame 0)

    func cachedImage(for tab: BrowserTabInfo, title: String) -> CGImage? {
        let candidateKeys = keys(for: tab, title: title)
        guard !candidateKeys.isEmpty else { return nil }
        let now = ProcessInfo.processInfo.systemUptime

        lock.lock()
        defer { lock.unlock() }
        for key in candidateKeys {
            if var entry = memoryCache[key] {
                entry.lastAccess = now
                memoryCache[key] = entry
                return entry.image
            }
        }
        return nil
    }

    // MARK: - Async Lookup (RAM + Disk Fallback)

    func loadImage(for tab: BrowserTabInfo, title: String) async -> CGImage? {
        if let mem = cachedImage(for: tab, title: title) {
            return mem
        }
        guard hasDiskPreview(for: tab, title: title) else {
            return nil
        }
        let candidateKeys = keys(for: tab, title: title)
        guard !candidateKeys.isEmpty else { return nil }

        return await withCheckedContinuation { continuation in
            diskQueue.async { [weak self] in
                guard let self else {
                    continuation.resume(returning: nil)
                    return
                }
                for key in candidateKeys {
                    if let cg = self.readFromDisk(key: key) {
                        self.storeInMemory(cg, keys: candidateKeys)
                        continuation.resume(returning: cg)
                        return
                    }
                }
                continuation.resume(returning: nil)
            }
        }
    }

    /// Preloads disk-cached screenshots into RAM for a batch of open tabs so opening `S`
    /// renders them synchronously on frame 0. Skips uncached tabs in O(1) via `knownDiskFiles`.
    func warmFromDisk(for tabs: [WindowInfo]) {
        let requests: [(tab: BrowserTabInfo, title: String)] = tabs.compactMap { win in
            guard let tab = win.browserTab else { return nil }
            guard cachedImage(for: tab, title: win.title) == nil else { return nil }
            guard hasDiskPreview(for: tab, title: win.title) else { return nil }
            return (tab, win.title)
        }
        guard !requests.isEmpty else { return }

        diskQueue.async { [weak self] in
            guard let self else { return }
            for req in requests {
                if self.cachedImage(for: req.tab, title: req.title) != nil { continue }
                let candidateKeys = self.keys(for: req.tab, title: req.title)
                for key in candidateKeys {
                    if let cg = self.readFromDisk(key: key) {
                        self.storeInMemory(cg, keys: candidateKeys)
                        break
                    }
                }
            }
        }
    }

    // MARK: - Store

    func store(_ image: CGImage, for tab: BrowserTabInfo, title: String) {
        let bundle = tab.browserBundleID.isEmpty ? bundleIDForName(tab.browserName) : tab.browserBundleID
        store(image, bundleID: bundle, url: tab.url, title: title)
    }

    func store(_ image: CGImage, bundleID: String, url: String?, title: String?) {
        var allKeys: [String] = []
        if let url, let k = Self.normalizedURLKey(bundleID: bundleID, url: url) {
            allKeys.append(k)
        }
        if let title, let k = Self.normalizedTitleKey(bundleID: bundleID, title: title) {
            allKeys.append(k)
        }
        guard !allKeys.isEmpty else { return }

        storeInMemory(image, keys: allKeys)

        // Persist primarily by URL key (or title key if URL is unavailable) to keep disk usage lean.
        let diskKey = allKeys[0]
        diskQueue.async { [weak self] in
            self?.writeToDisk(image: image, key: diskKey)
        }
    }

    private func storeInMemory(_ image: CGImage, keys: [String]) {
        let now = ProcessInfo.processInfo.systemUptime
        let entry = MemoryEntry(image: image, lastAccess: now, capturedAt: now)
        lock.lock()
        for key in keys {
            memoryCache[key] = entry
        }
        if memoryCache.count > maxMemoryEntries {
            let overflow = memoryCache.count - maxMemoryEntries
            let oldest = memoryCache.sorted { $0.value.lastAccess < $1.value.lastAccess }.prefix(overflow)
            for (k, _) in oldest {
                memoryCache.removeValue(forKey: k)
            }
        }
        lock.unlock()
    }

    // MARK: - Disk I/O

    private func diskFilename(for key: String) -> String {
        let digest = SHA256.hash(data: Data(key.utf8))
        let hex = digest.map { String(format: "%02x", $0) }.joined()
        return "\(hex).jpg"
    }

    private func diskURL(for key: String) -> URL {
        cacheDir.appendingPathComponent(diskFilename(for: key))
    }

    private func readFromDisk(key: String) -> CGImage? {
        let fileURL = diskURL(for: key)
        guard FileManager.default.fileExists(atPath: fileURL.path),
              let source = CGImageSourceCreateWithURL(fileURL as CFURL, nil) else {
            return nil
        }
        let options: [CFString: Any] = [
            kCGImageSourceShouldCacheImmediately: true,
            kCGImageSourceShouldCache: true
        ]
        return CGImageSourceCreateImageAtIndex(source, 0, options as CFDictionary)
    }

    private func writeToDisk(image: CGImage, key: String) {
        let filename = diskFilename(for: key)
        let fileURL = cacheDir.appendingPathComponent(filename)
        guard let dest = CGImageDestinationCreateWithURL(
            fileURL as CFURL,
            UTType.jpeg.identifier as CFString,
            1,
            nil
        ) else { return }
        let props: [CFString: Any] = [
            kCGImageDestinationLossyCompressionQuality: 0.76
        ]
        CGImageDestinationAddImage(dest, image, props as CFDictionary)
        if CGImageDestinationFinalize(dest) {
            lock.lock()
            knownDiskFiles.insert(filename)
            lock.unlock()
        }
        pruneDiskIfNeeded()
    }

    private var writesSinceLastPrune = 0

    private func pruneDiskIfNeeded() {
        writesSinceLastPrune += 1
        guard writesSinceLastPrune >= 12 else { return }
        writesSinceLastPrune = 0

        let fm = FileManager.default
        guard let files = try? fm.contentsOfDirectory(
            at: cacheDir,
            includingPropertiesForKeys: [.contentModificationDateKey],
            options: [.skipsHiddenFiles]
        ), files.count > maxDiskFiles else { return }

        let sorted = files.sorted { lhs, rhs in
            let d1 = (try? lhs.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate) ?? .distantPast
            let d2 = (try? rhs.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate) ?? .distantPast
            return d1 < d2
        }
        var removedNames: [String] = []
        for old in sorted.prefix(files.count - maxDiskFiles) {
            if (try? fm.removeItem(at: old)) != nil {
                removedNames.append(old.lastPathComponent)
            }
        }
        if !removedNames.isEmpty {
            lock.lock()
            for name in removedNames {
                knownDiskFiles.remove(name)
            }
            lock.unlock()
        }
    }
}

// MARK: - Automatic Zero-Polling Browser Tab Preview Recorder

/// Silently captures and caches a crisp Retina preview whenever the user views or switches
/// tabs in Chrome, Safari, Edge, Brave, or Arc. Uses AX title/focus notifications + workspace
/// app-activation events — zero background polling and zero tab flickering.
final class BrowserTabPreviewRecorder {
    static let shared = BrowserTabPreviewRecorder()

    private var started = false
    private var axObserver: AXObserver?
    private var observedPID: pid_t = 0
    private var observedBundleID: String?
    private var debounceWorkItem: DispatchWorkItem?
    private let stateLock = NSLock()
    private var lastCapturedSignature: String = ""
    private var lastCaptureUptime: TimeInterval = 0

    private init() {}

    func start() {
        guard !started else { return }
        started = true

        NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.didActivateApplicationNotification,
            object: nil,
            queue: .main
        ) { [weak self] note in
            guard let self,
                  let app = note.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication else { return }
            self.handleAppActivated(app)
        }

        // Attach immediately if a supported browser is already frontmost on launch.
        if let front = NSWorkspace.shared.frontmostApplication {
            handleAppActivated(front)
        }
    }

    /// Captures a specific tab shortly after TabStation switches to it, guaranteeing its preview is fresh.
    func recordTabAfterActivation(_ tab: BrowserTabInfo, title: String, pid: pid_t) {
        guard Permissions.screenRecordingGranted else { return }
        let bundle = tab.browserBundleID.isEmpty ? (NSRunningApplication(processIdentifier: pid)?.bundleIdentifier ?? "") : tab.browserBundleID
        guard !bundle.isEmpty else { return }

        DispatchQueue.main.asyncAfter(deadline: .now() + 0.45) {
            let scale = max(1.0, min(2.0, NSScreen.main?.backingScaleFactor ?? 2.0))
            let maxPx = CGSize(width: 680 * scale, height: 440 * scale)
            Task.detached(priority: .utility) {
                let winID: CGWindowID
                if tab.parentWindowID > 0 {
                    winID = tab.parentWindowID
                } else if let front = Self.frontmostWindowForPID(pid) {
                    winID = front.windowID
                } else {
                    return
                }
                guard let cg = await ThumbnailService.shared.thumbnail(
                    windowID: winID,
                    pixelSize: maxPx,
                    tier: .preview
                ) else { return }
                TabPreviewCache.shared.store(cg, bundleID: bundle, url: tab.url, title: title)
            }
        }
    }

    private func handleAppActivated(_ app: NSRunningApplication) {
        let prevPID = observedPID
        let prevBundle = observedBundleID

        // If switching away from a browser, immediately capture the tab the user was just viewing.
        if prevPID > 0, let prevBundle, prevPID != app.processIdentifier {
            captureActiveBrowserWindow(pid: prevPID, bundleID: prevBundle, force: true)
        }

        detachObserver()

        guard let bundleID = app.bundleIdentifier,
              BrowserTabService.shared.isSupportedBrowser(bundleID: bundleID) else {
            return
        }

        observedPID = app.processIdentifier
        observedBundleID = bundleID
        attachObserver(pid: app.processIdentifier)
        scheduleDebouncedCapture(delay: 0.35)
    }

    private func attachObserver(pid: pid_t) {
        guard Permissions.accessibilityGranted else { return }

        var observer: AXObserver?
        let callback: AXObserverCallback = { _, _, _, refcon in
            guard let refcon else { return }
            let recorder = Unmanaged<BrowserTabPreviewRecorder>.fromOpaque(refcon).takeUnretainedValue()
            recorder.scheduleDebouncedCapture(delay: 0.40)
        }

        guard AXObserverCreate(pid, callback, &observer) == .success, let observer else { return }

        let axApp = AXUIElementCreateApplication(pid)
        let refcon = Unmanaged.passUnretained(self).toOpaque()
        _ = AXObserverAddNotification(observer, axApp, kAXTitleChangedNotification as CFString, refcon)
        _ = AXObserverAddNotification(observer, axApp, kAXFocusedWindowChangedNotification as CFString, refcon)
        _ = AXObserverAddNotification(observer, axApp, kAXMainWindowChangedNotification as CFString, refcon)

        CFRunLoopAddSource(CFRunLoopGetMain(), AXObserverGetRunLoopSource(observer), .defaultMode)
        self.axObserver = observer
    }

    private func detachObserver() {
        debounceWorkItem?.cancel()
        debounceWorkItem = nil
        if let observer = axObserver {
            CFRunLoopRemoveSource(CFRunLoopGetMain(), AXObserverGetRunLoopSource(observer), .defaultMode)
            axObserver = nil
        }
        observedPID = 0
        observedBundleID = nil
    }

    private func scheduleDebouncedCapture(delay: TimeInterval) {
        debounceWorkItem?.cancel()
        let pid = observedPID
        guard pid > 0, let bundleID = observedBundleID else { return }

        let work = DispatchWorkItem { [weak self] in
            self?.captureActiveBrowserWindow(pid: pid, bundleID: bundleID, force: false)
        }
        debounceWorkItem = work
        DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: work)
    }

    private func shouldSkipCapture(signature: String, force: Bool) -> Bool {
        let now = ProcessInfo.processInfo.systemUptime
        stateLock.lock()
        defer { stateLock.unlock() }
        if !force && lastCapturedSignature == signature && (now - lastCaptureUptime) < 4.0 {
            return true
        }
        lastCapturedSignature = signature
        lastCaptureUptime = now
        return false
    }

    private func captureActiveBrowserWindow(pid: pid_t, bundleID: String, force: Bool) {
        guard Permissions.screenRecordingGranted else { return }
        let scale = max(1.0, min(2.0, NSScreen.main?.backingScaleFactor ?? 2.0))
        let maxPx = CGSize(width: 680 * scale, height: 440 * scale)

        Task.detached(priority: .utility) {
            guard let win = Self.frontmostWindowForPID(pid) else { return }

            // Silently enrich with exact URL + title if Automation permission is already granted.
            let activeMeta = BrowserTabService.shared.queryFrontActiveTabSilently(bundleID: bundleID)
            let title = activeMeta?.title.isEmpty == false ? activeMeta!.title : TabPreviewCache.cleanWindowTitle(win.title)
            let url = activeMeta?.url

            let sig = "\(bundleID)|\(win.windowID)|\(url ?? "")|\(title)"
            if BrowserTabPreviewRecorder.shared.shouldSkipCapture(signature: sig, force: force) {
                return
            }

            guard let cg = await ThumbnailService.shared.thumbnail(
                windowID: win.windowID,
                pixelSize: maxPx,
                tier: .preview
            ) else { return }

            TabPreviewCache.shared.store(cg, bundleID: bundleID, url: url, title: title)
        }
    }

    private static func frontmostWindowForPID(_ pid: pid_t) -> (windowID: CGWindowID, title: String)? {
        guard let raw = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID) as? [[String: Any]] else {
            return nil
        }
        for entry in raw {
            guard let layer = (entry[kCGWindowLayer as String] as? NSNumber)?.intValue, layer == 0,
                  let ownerPID = (entry[kCGWindowOwnerPID as String] as? NSNumber)?.int32Value, ownerPID == pid,
                  let windowID = (entry[kCGWindowNumber as String] as? NSNumber)?.uint32Value,
                  let boundsDict = entry[kCGWindowBounds as String] as? NSDictionary,
                  let bounds = CGRect(dictionaryRepresentation: boundsDict),
                  bounds.width >= 200, bounds.height >= 150 else {
                continue
            }
            let title = (entry[kCGWindowName as String] as? String) ?? ""
            return (windowID, title)
        }
        return nil
    }
}
