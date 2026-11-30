import AppKit
import CoreGraphics
import ScreenCaptureKit

/// Captures crisp, aspect-accurate window images via ScreenCaptureKit, backed by a
/// lock-protected synchronous LRU cache so frame-0 rendering never flashes blank cards.
actor ThumbnailService {
    static let shared = ThumbnailService()

    enum ResolutionTier: Hashable, Sendable {
        case thumbnail
        case preview
    }

    struct CacheKey: Hashable, Sendable {
        let windowID: CGWindowID
        let tier: ResolutionTier
    }

    struct CachedLookup: @unchecked Sendable {
        let image: CGImage
        let isPreferredTier: Bool
        let isFresh: Bool
    }

    /// Synchronous, thread-safe LRU store for captured CGImages so the main thread
    /// can paint warm/stale screenshots immediately without an actor hop.
    private final class ImageStore: @unchecked Sendable {
        private struct Entry {
            let image: CGImage
            let aspectRatio: CGFloat
            let capturedAt: TimeInterval
            var lastAccess: TimeInterval
        }

        private let lock = NSLock()
        private var entries: [CacheKey: Entry] = [:]
        private let maxThumbnails = 64
        private let maxPreviews = 24
        private let thumbnailTTL: TimeInterval = 8.0
        private let previewTTL: TimeInterval = 5.0
        private let maxStaleAge: TimeInterval = 180.0

        func ttl(for tier: ResolutionTier) -> TimeInterval {
            tier == .preview ? previewTTL : thumbnailTTL
        }

        func freshImage(windowID: CGWindowID, tier: ResolutionTier) -> CGImage? {
            guard windowID > 0 else { return nil }
            let now = ProcessInfo.processInfo.systemUptime
            let key = CacheKey(windowID: windowID, tier: tier)
            lock.lock()
            defer { lock.unlock() }
            guard var entry = entries[key] else { return nil }
            if now - entry.capturedAt < ttl(for: tier) {
                entry.lastAccess = now
                entries[key] = entry
                return entry.image
            }
            return nil
        }

        /// Returns the best available cached image synchronously for instant frame-0 display:
        /// 1. Preferred tier (fresh or stale within maxStaleAge)
        /// 2. Opposite tier as a progressive placeholder (e.g. `.thumbnail` while `.preview` loads,
        ///    or `.preview` which is sharper than `.thumbnail`).
        func bestAvailable(windowID: CGWindowID, preferredTier: ResolutionTier) -> CachedLookup? {
            guard windowID > 0 else { return nil }
            let now = ProcessInfo.processInfo.systemUptime
            let preferredKey = CacheKey(windowID: windowID, tier: preferredTier)
            let alternateTier: ResolutionTier = preferredTier == .preview ? .thumbnail : .preview
            let alternateKey = CacheKey(windowID: windowID, tier: alternateTier)

            lock.lock()
            defer { lock.unlock() }

            if var entry = entries[preferredKey], now - entry.capturedAt < maxStaleAge {
                entry.lastAccess = now
                entries[preferredKey] = entry
                let fresh = (now - entry.capturedAt) < ttl(for: preferredTier)
                return CachedLookup(image: entry.image, isPreferredTier: true, isFresh: fresh)
            }

            if var alt = entries[alternateKey], now - alt.capturedAt < maxStaleAge {
                alt.lastAccess = now
                entries[alternateKey] = alt
                // A fresh `.preview` is strictly higher-res than `.thumbnail` and counts as fresh for thumbnails.
                let usableAsFresh = (preferredTier == .thumbnail && (now - alt.capturedAt) < ttl(for: .thumbnail))
                return CachedLookup(
                    image: alt.image,
                    isPreferredTier: preferredTier == .thumbnail,
                    isFresh: usableAsFresh
                )
            }

            return nil
        }

        func store(image: CGImage, aspectRatio: CGFloat, windowID: CGWindowID, tier: ResolutionTier) {
            let now = ProcessInfo.processInfo.systemUptime
            let key = CacheKey(windowID: windowID, tier: tier)
            lock.lock()
            entries[key] = Entry(image: image, aspectRatio: aspectRatio, capturedAt: now, lastAccess: now)
            evictIfNeededLocked(tier: tier)
            lock.unlock()
        }

        func prune(keeping validWindowIDs: Set<CGWindowID>) {
            let now = ProcessInfo.processInfo.systemUptime
            lock.lock()
            entries = entries.filter { key, entry in
                if validWindowIDs.contains(key.windowID) {
                    return true
                }
                // Keep recently captured entries briefly (e.g. transiently hidden windows),
                // but evict closed windows promptly so IOSurface memory stays bounded.
                return (now - entry.lastAccess) < 30.0
            }
            lock.unlock()
        }

        private func evictIfNeededLocked(tier: ResolutionTier) {
            let limit = tier == .preview ? maxPreviews : maxThumbnails
            let tierKeys = entries.filter { $0.key.tier == tier }
            guard tierKeys.count > limit else { return }
            let overflow = tierKeys.count - limit
            let oldest = tierKeys.sorted { $0.value.lastAccess < $1.value.lastAccess }.prefix(overflow)
            for (key, _) in oldest {
                entries.removeValue(forKey: key)
            }
        }
    }

    private let imageStore = ImageStore()
    private var content: SCShareableContent?
    private var fetchedAt: Date?
    private var windowsByID: [CGWindowID: SCWindow] = [:]
    private var inFlightRefresh: Task<Bool, Never>?
    private var inFlightCaptures: [CacheKey: Task<CGImage?, Never>] = [:]
    private let ttl: TimeInterval = 3.0

    nonisolated var permissionGranted: Bool {
        CGPreflightScreenCaptureAccess()
    }

    var lastCaptureSucceeded: Bool { content != nil }

    /// Zero-hop synchronous lookup for instant frame-0 rendering on the main thread.
    nonisolated func bestCachedImage(windowID: CGWindowID, preferredTier: ResolutionTier = .thumbnail) -> CachedLookup? {
        imageStore.bestAvailable(windowID: windowID, preferredTier: preferredTier)
    }

    /// Fast cache-only lookup for fresh thumbnails (synchronous, nonisolated).
    nonisolated func cachedThumbnail(windowID: CGWindowID, tier: ResolutionTier = .thumbnail) -> CGImage? {
        imageStore.freshImage(windowID: windowID, tier: tier)
    }

    @discardableResult
    func refresh(force: Bool = false) async -> Bool {
        if !force, let fetchedAt, Date().timeIntervalSince(fetchedAt) < ttl, content != nil {
            return true
        }
        if let existing = inFlightRefresh {
            return await existing.value
        }
        let task = Task<Bool, Never> {
            do {
                let freshContent = try await SCShareableContent.excludingDesktopWindows(
                    false,
                    onScreenWindowsOnly: false
                )
                var map: [CGWindowID: SCWindow] = [:]
                map.reserveCapacity(freshContent.windows.count)
                for window in freshContent.windows where window.windowLayer == 0 {
                    map[window.windowID] = window
                }
                self.setRefreshedContent(freshContent, map: map)
                return true
            } catch {
                self.clearRefreshedContent()
                return false
            }
        }
        inFlightRefresh = task
        let result = await task.value
        inFlightRefresh = nil
        return result
    }

    private func setRefreshedContent(_ freshContent: SCShareableContent, map: [CGWindowID: SCWindow]) {
        self.content = freshContent
        self.windowsByID = map
        self.fetchedAt = Date()
        imageStore.prune(keeping: Set(map.keys))
    }

    private func clearRefreshedContent() {
        self.content = nil
        self.windowsByID = [:]
        self.fetchedAt = nil
    }

    /// Resolves the live ScreenCaptureKit window handle for a `WindowInfo`.
    /// When a virtual item (such as a browser tab ID) is passed, falls back to a
    /// real layer-0 window owned by the same process.
    func shareableWindow(for window: WindowInfo) async -> SCWindow? {
        guard await refresh() else { return nil }
        if window.id > 0, (window.id & 0xFF00_0000) != 0x7F00_0000, let exact = windowsByID[window.id] {
            return exact
        }
        let pidWindows = windowsByID.values.filter { $0.owningApplication?.processID == window.pid }
        if let titleMatched = pidWindows.first(where: { !$0.title.isNilOrEmpty && window.title.localizedCaseInsensitiveContains($0.title ?? "") }) {
            return titleMatched
        }
        return pidWindows.max { lhs, rhs in
            (lhs.frame.width * lhs.frame.height) < (rhs.frame.width * rhs.frame.height)
        }
    }

    /// Silently pre-captures a window's thumbnail/preview if not already fresh or in flight.
    func prewarmWindow(
        windowID: CGWindowID,
        pixelSize: CGSize,
        tier: ResolutionTier = .thumbnail
    ) async {
        guard permissionGranted, windowID > 0 else { return }
        if imageStore.freshImage(windowID: windowID, tier: tier) != nil { return }
        _ = await thumbnail(windowID: windowID, pixelSize: pixelSize, tier: tier)
    }

    /// Captures one window fitting within `pixelSize`, strictly preserving the
    /// window's real ScreenCaptureKit aspect ratio to prevent black letterbox bars.
    /// Coalesces concurrent requests for the same `(windowID, tier)`.
    func thumbnail(
        windowID: CGWindowID,
        pixelSize: CGSize,
        tier: ResolutionTier = .thumbnail
    ) async -> CGImage? {
        guard windowID > 0 else { return nil }
        let key = CacheKey(windowID: windowID, tier: tier)
        if let fresh = imageStore.freshImage(windowID: windowID, tier: tier) {
            return fresh
        }

        // Deduplicate concurrent captures for the exact same window & tier (e.g. prewarm + show).
        if let existing = inFlightCaptures[key] {
            return await existing.value
        }

        if Task.isCancelled {
            return imageStore.bestAvailable(windowID: windowID, preferredTier: tier)?.image
        }

        guard await refresh() else {
            return imageStore.bestAvailable(windowID: windowID, preferredTier: tier)?.image
        }
        if windowsByID[windowID] == nil,
           let fetchedAt, Date().timeIntervalSince(fetchedAt) > 0.35 {
            _ = await refresh(force: true)
        }
        guard let window = windowsByID[windowID] else {
            return imageStore.bestAvailable(windowID: windowID, preferredTier: tier)?.image
        }

        if Task.isCancelled {
            return imageStore.bestAvailable(windowID: windowID, preferredTier: tier)?.image
        }

        let fitted = aspectFittedPixelSize(windowFrame: window.frame, maxSize: pixelSize)
        let filter = SCContentFilter(desktopIndependentWindow: window)
        let config = SCStreamConfiguration()
        config.width = fitted.width
        config.height = fitted.height
        config.showsCursor = false
        config.scalesToFit = true

        let ratio = window.frame.height > 0 ? (window.frame.width / window.frame.height) : 1.6
        let store = self.imageStore

        let captureTask = Task<CGImage?, Never> {
            let image = await Self.captureImageWithTimeout(
                filter: filter,
                configuration: config,
                timeoutNanoseconds: 1_000_000_000
            )
            if let image {
                store.store(image: image, aspectRatio: ratio, windowID: windowID, tier: tier)
                return image
            }
            return store.bestAvailable(windowID: windowID, preferredTier: tier)?.image
        }

        inFlightCaptures[key] = captureTask
        let result = await captureTask.value
        inFlightCaptures.removeValue(forKey: key)
        return result
    }

    private nonisolated static func captureImageWithTimeout(
        filter: SCContentFilter,
        configuration: SCStreamConfiguration,
        timeoutNanoseconds: UInt64
    ) async -> CGImage? {
        if Task.isCancelled { return nil }

        final class OnceGate: @unchecked Sendable {
            private let lock = NSLock()
            private var finished = false
            func tryEnter() -> Bool {
                lock.lock()
                defer { lock.unlock() }
                guard !finished else { return false }
                finished = true
                return true
            }
        }

        return await withCheckedContinuation { continuation in
            let gate = OnceGate()
            SCScreenshotManager.captureImage(contentFilter: filter, configuration: configuration) { image, _ in
                if gate.tryEnter() {
                    continuation.resume(returning: image)
                }
            }

            DispatchQueue.global(qos: .userInitiated).asyncAfter(
                deadline: .now() + .nanoseconds(Int(timeoutNanoseconds))
            ) {
                if gate.tryEnter() {
                    continuation.resume(returning: nil)
                }
            }
        }
    }

    /// Computes exact integer pixel bounds matching `windowFrame`'s native aspect ratio.
    private func aspectFittedPixelSize(windowFrame: CGRect, maxSize: CGSize) -> (width: Int, height: Int) {
        let srcW = max(1, windowFrame.width)
        let srcH = max(1, windowFrame.height)
        let targetW = max(64, maxSize.width)
        let targetH = max(64, maxSize.height)
        let scale = min(targetW / srcW, targetH / srcH, 2.0)
        return (
            width: max(64, Int((srcW * scale).rounded())),
            height: max(64, Int((srcH * scale).rounded()))
        )
    }
}

extension CGSize {
    var isUsable: Bool { width >= 1 && height >= 1 }
}

private extension Optional where Wrapped == String {
    var isNilOrEmpty: Bool {
        self?.isEmpty ?? true
    }
}
