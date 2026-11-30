import AppKit

/// Thread-safe in-memory cache for frequently read UserDefaults preferences so hot paths
/// (CGEventTap, 120Hz mouse hover, WindowItemView layout, WindowEnumerator) avoid repeated
/// CFPreferences lookups.
private final class PrefsCache: @unchecked Sendable {
    static let shared = PrefsCache()
    private let lock = NSLock()
    private var values: [String: Any] = [:]

    func get<T>(_ key: String, load: () -> T) -> T {
        lock.lock()
        if let cached = values[key] as? T {
            lock.unlock()
            return cached
        }
        lock.unlock()
        let loaded = load()
        lock.lock()
        values[key] = loaded
        lock.unlock()
        return loaded
    }

    func set<T>(_ key: String, value: T) {
        lock.lock()
        values[key] = value
        lock.unlock()
    }

    func invalidate(_ key: String) {
        lock.lock()
        values.removeValue(forKey: key)
        lock.unlock()
    }

    func invalidate(_ keys: [String]) {
        lock.lock()
        for k in keys {
            values.removeValue(forKey: k)
        }
        lock.unlock()
    }
}

enum DisplayStyle: String, CaseIterable {
    case full = "full"
    case thumbnailsOnly = "thumbnailsOnly"
    case iconsOnly = "iconsOnly"

    var title: String {
        switch self {
        case .full: return L10n.t("Thumbnails & Titles", "缩略图与标题")
        case .thumbnailsOnly: return L10n.t("Thumbnails Only", "仅缩略图")
        case .iconsOnly: return L10n.t("App Icons Only", "仅应用图标")
        }
    }

    var showsTitles: Bool {
        switch self {
        case .full: return true
        case .thumbnailsOnly, .iconsOnly: return false
        }
    }

    var showsThumbnails: Bool {
        switch self {
        case .full, .thumbnailsOnly: return true
        case .iconsOnly: return false
        }
    }

    private static let storeKey = "TabStation.displayStyle"

    static var current: DisplayStyle {
        get {
            PrefsCache.shared.get(storeKey) {
                guard let raw = UserDefaults.standard.string(forKey: storeKey),
                      let style = DisplayStyle(rawValue: raw) else {
                    return .thumbnailsOnly
                }
                return style
            }
        }
        set {
            UserDefaults.standard.set(newValue.rawValue, forKey: storeKey)
            PrefsCache.shared.set(storeKey, value: newValue)
            NotificationCenter.default.post(name: .tabStationAppearanceChanged, object: nil)
        }
    }
}

enum ThumbnailSize: String, CaseIterable {
    case small = "small"
    case medium = "medium"
    case large = "large"

    var title: String {
        switch self {
        case .small: return L10n.t("Small", "小")
        case .medium: return L10n.t("Medium", "中")
        case .large: return L10n.t("Large", "大")
        }
    }

    var baseHeight: CGFloat {
        switch self {
        case .small: return 110
        case .medium: return 155
        case .large: return 215
        }
    }

    var maxWidth: CGFloat {
        switch self {
        case .small: return 230
        case .medium: return 310
        case .large: return 430
        }
    }

    var minWidth: CGFloat {
        switch self {
        case .small: return 72
        case .medium: return 94
        case .large: return 132
        }
    }

    var iconDimension: CGFloat {
        switch self {
        case .small: return 56
        case .medium: return 72
        case .large: return 92
        }
    }

    private static let storeKey = "TabStation.thumbnailSize"

    static var current: ThumbnailSize {
        get {
            PrefsCache.shared.get(storeKey) {
                guard let raw = UserDefaults.standard.string(forKey: storeKey),
                      let size = ThumbnailSize(rawValue: raw) else {
                    return .medium
                }
                return size
            }
        }
        set {
            UserDefaults.standard.set(newValue.rawValue, forKey: storeKey)
            PrefsCache.shared.set(storeKey, value: newValue)
            NotificationCenter.default.post(name: .tabStationAppearanceChanged, object: nil)
        }
    }
}

enum AppearanceTheme: String, CaseIterable {
    case system
    case light
    case dark

    var title: String {
        switch self {
        case .system: return L10n.t("System", "跟随系统")
        case .light: return L10n.t("Light", "浅色")
        case .dark: return L10n.t("Dark", "深色")
        }
    }

    var nsAppearance: NSAppearance? {
        switch self {
        case .system: return nil
        case .light: return NSAppearance(named: .aqua)
        case .dark: return NSAppearance(named: .darkAqua)
        }
    }
}

enum BackgroundStyle: String, CaseIterable {
    case frosted
    case clear
    case tinted

    var title: String {
        switch self {
        case .frosted: return L10n.t("Liquid Glass", "液态玻璃")
        case .clear: return L10n.t("Clear Glass", "通透玻璃")
        case .tinted: return L10n.t("Solid", "纯色背景")
        }
    }
}

enum AccentColorChoice: String, CaseIterable {
    case system
    case graphite
    case blue
    case purple
    case pink
    case orange
    case green
    case custom

    var title: String {
        switch self {
        case .system: return L10n.t("System", "跟随系统")
        case .graphite: return L10n.t("Graphite", "石墨灰")
        case .blue: return L10n.t("Blue", "蓝色")
        case .purple: return L10n.t("Purple", "紫色")
        case .pink: return L10n.t("Pink", "粉色")
        case .orange: return L10n.t("Orange", "橙色")
        case .green: return L10n.t("Green", "绿色")
        case .custom: return L10n.t("Custom", "自定义")
        }
    }

    static var presets: [AccentColorChoice] {
        [.system, .graphite, .blue, .purple, .pink, .orange, .green]
    }
}

enum AppearancePreferences {
    private enum Keys {
        static let showFooterHints = "TabStation.showFooterHints"
        static let autoAdjustSize = "TabStation.autoAdjustSize"
        static let autoPreviewOnHold = "TabStation.autoPreviewOnHold"
        static let theme = "TabStation.appearanceTheme"
        static let backgroundStyle = "TabStation.backgroundStyle"
        static let panelOpacity = "TabStation.panelOpacity"
        static let accentChoice = "TabStation.accentColorChoice"
        static let customAccentRGB = "TabStation.customAccentColorRGB"
    }

    static var autoPreviewOnHold: Bool {
        get {
            PrefsCache.shared.get(Keys.autoPreviewOnHold) {
                UserDefaults.standard.object(forKey: Keys.autoPreviewOnHold) as? Bool ?? true
            }
        }
        set {
            UserDefaults.standard.set(newValue, forKey: Keys.autoPreviewOnHold)
            PrefsCache.shared.set(Keys.autoPreviewOnHold, value: newValue)
            postChange()
        }
    }

    static var showFooterHints: Bool {
        get {
            PrefsCache.shared.get(Keys.showFooterHints) {
                UserDefaults.standard.object(forKey: Keys.showFooterHints) as? Bool ?? true
            }
        }
        set {
            UserDefaults.standard.set(newValue, forKey: Keys.showFooterHints)
            PrefsCache.shared.set(Keys.showFooterHints, value: newValue)
            postChange()
        }
    }

    static var autoAdjustSize: Bool {
        get {
            PrefsCache.shared.get(Keys.autoAdjustSize) {
                UserDefaults.standard.object(forKey: Keys.autoAdjustSize) as? Bool ?? true
            }
        }
        set {
            UserDefaults.standard.set(newValue, forKey: Keys.autoAdjustSize)
            PrefsCache.shared.set(Keys.autoAdjustSize, value: newValue)
            postChange()
        }
    }

    static var theme: AppearanceTheme {
        get {
            PrefsCache.shared.get(Keys.theme) {
                guard let raw = UserDefaults.standard.string(forKey: Keys.theme),
                      let value = AppearanceTheme(rawValue: raw) else {
                    return .system
                }
                return value
            }
        }
        set {
            UserDefaults.standard.set(newValue.rawValue, forKey: Keys.theme)
            PrefsCache.shared.set(Keys.theme, value: newValue)
            postChange()
        }
    }

    static var backgroundStyle: BackgroundStyle {
        get {
            PrefsCache.shared.get(Keys.backgroundStyle) {
                guard let raw = UserDefaults.standard.string(forKey: Keys.backgroundStyle),
                      let value = BackgroundStyle(rawValue: raw) else {
                    return .frosted
                }
                return value
            }
        }
        set {
            UserDefaults.standard.set(newValue.rawValue, forKey: Keys.backgroundStyle)
            PrefsCache.shared.set(Keys.backgroundStyle, value: newValue)
            postChange()
        }
    }

    static var panelOpacity: Double {
        get {
            PrefsCache.shared.get(Keys.panelOpacity) {
                guard UserDefaults.standard.object(forKey: Keys.panelOpacity) != nil else {
                    return 0.85
                }
                return min(max(UserDefaults.standard.double(forKey: Keys.panelOpacity), 0.30), 1.0)
            }
        }
        set {
            let clamped = min(max(newValue, 0.30), 1.0)
            UserDefaults.standard.set(clamped, forKey: Keys.panelOpacity)
            PrefsCache.shared.set(Keys.panelOpacity, value: clamped)
            postChange()
        }
    }

    static var accentColorChoice: AccentColorChoice {
        get {
            PrefsCache.shared.get(Keys.accentChoice) {
                guard let raw = UserDefaults.standard.string(forKey: Keys.accentChoice),
                      let value = AccentColorChoice(rawValue: raw) else {
                    return .graphite
                }
                return value
            }
        }
        set {
            UserDefaults.standard.set(newValue.rawValue, forKey: Keys.accentChoice)
            PrefsCache.shared.set(Keys.accentChoice, value: newValue)
            postChange()
        }
    }

    static var customAccentColor: NSColor {
        get {
            PrefsCache.shared.get(Keys.customAccentRGB) {
                guard let comps = UserDefaults.standard.array(forKey: Keys.customAccentRGB) as? [Double],
                      comps.count >= 3 else {
                    return NSColor.systemBlue
                }
                return NSColor(
                    srgbRed: CGFloat(comps[0]),
                    green: CGFloat(comps[1]),
                    blue: CGFloat(comps[2]),
                    alpha: 1.0
                )
            }
        }
        set {
            let converted = newValue.usingColorSpace(.sRGB) ?? newValue
            let comps = [
                Double(converted.redComponent),
                Double(converted.greenComponent),
                Double(converted.blueComponent)
            ]
            UserDefaults.standard.set(comps, forKey: Keys.customAccentRGB)
            UserDefaults.standard.set(AccentColorChoice.custom.rawValue, forKey: Keys.accentChoice)
            PrefsCache.shared.set(Keys.customAccentRGB, value: converted)
            PrefsCache.shared.set(Keys.accentChoice, value: AccentColorChoice.custom)
            postChange()
        }
    }

    static func resetDefaults() {
        let keys = [
            Keys.showFooterHints,
            Keys.autoAdjustSize,
            Keys.autoPreviewOnHold,
            Keys.theme,
            Keys.backgroundStyle,
            Keys.panelOpacity,
            Keys.accentChoice,
            Keys.customAccentRGB
        ]
        for key in keys {
            UserDefaults.standard.removeObject(forKey: key)
        }
        PrefsCache.shared.invalidate(keys)
        postChange()
    }

    private static func postChange() {
        NotificationCenter.default.post(name: .tabStationAppearanceChanged, object: nil)
    }
}

extension Notification.Name {
    static let tabStationAppearanceChanged = Notification.Name("TabStation.appearanceChanged")
}

/// User-configurable feature toggles exposed in the Preferences "Features" tab.
enum FeaturePreferences {
    private enum Keys {
        static let arrowKeySnapping = "TabStation.arrowKeySnapping"
        static let spaceQuickLook = "TabStation.spaceQuickLook"
        static let hoverActionPills = "TabStation.hoverActionPills"
        static let hoverSelect = "TabStation.hoverSelect"
        static let pinShortcut = "TabStation.pinShortcut"
        static let displayMoveShortcut = "TabStation.displayMoveShortcut"
        static let browserTabsShortcut = "TabStation.browserTabsShortcut"
        static let includeBrowserTabs = "TabStation.includeBrowserTabs"
    }

    static var arrowKeySnappingEnabled: Bool {
        get {
            PrefsCache.shared.get(Keys.arrowKeySnapping) {
                UserDefaults.standard.object(forKey: Keys.arrowKeySnapping) as? Bool ?? true
            }
        }
        set {
            UserDefaults.standard.set(newValue, forKey: Keys.arrowKeySnapping)
            PrefsCache.shared.set(Keys.arrowKeySnapping, value: newValue)
            postChange()
        }
    }

    static var spaceQuickLookEnabled: Bool {
        get {
            PrefsCache.shared.get(Keys.spaceQuickLook) {
                UserDefaults.standard.object(forKey: Keys.spaceQuickLook) as? Bool ?? true
            }
        }
        set {
            UserDefaults.standard.set(newValue, forKey: Keys.spaceQuickLook)
            PrefsCache.shared.set(Keys.spaceQuickLook, value: newValue)
            postChange()
        }
    }

    static var hoverActionPillsEnabled: Bool {
        get {
            PrefsCache.shared.get(Keys.hoverActionPills) {
                UserDefaults.standard.object(forKey: Keys.hoverActionPills) as? Bool ?? true
            }
        }
        set {
            UserDefaults.standard.set(newValue, forKey: Keys.hoverActionPills)
            PrefsCache.shared.set(Keys.hoverActionPills, value: newValue)
            postChange()
        }
    }

    /// When true, moving the mouse over a card selects that window or tab; keyboard-only users can disable this.
    static var hoverSelectEnabled: Bool {
        get {
            PrefsCache.shared.get(Keys.hoverSelect) {
                UserDefaults.standard.object(forKey: Keys.hoverSelect) as? Bool ?? true
            }
        }
        set {
            UserDefaults.standard.set(newValue, forKey: Keys.hoverSelect)
            PrefsCache.shared.set(Keys.hoverSelect, value: newValue)
            postChange()
        }
    }

    static var pinShortcutEnabled: Bool {
        get {
            PrefsCache.shared.get(Keys.pinShortcut) {
                UserDefaults.standard.object(forKey: Keys.pinShortcut) as? Bool ?? true
            }
        }
        set {
            UserDefaults.standard.set(newValue, forKey: Keys.pinShortcut)
            PrefsCache.shared.set(Keys.pinShortcut, value: newValue)
            postChange()
        }
    }

    static var displayMoveShortcutEnabled: Bool {
        get {
            PrefsCache.shared.get(Keys.displayMoveShortcut) {
                UserDefaults.standard.object(forKey: Keys.displayMoveShortcut) as? Bool ?? true
            }
        }
        set {
            UserDefaults.standard.set(newValue, forKey: Keys.displayMoveShortcut)
            PrefsCache.shared.set(Keys.displayMoveShortcut, value: newValue)
            postChange()
        }
    }

    static var browserTabsShortcutEnabled: Bool {
        get {
            PrefsCache.shared.get(Keys.browserTabsShortcut) {
                UserDefaults.standard.object(forKey: Keys.browserTabsShortcut) as? Bool ?? true
            }
        }
        set {
            UserDefaults.standard.set(newValue, forKey: Keys.browserTabsShortcut)
            PrefsCache.shared.set(Keys.browserTabsShortcut, value: newValue)
            postChange()
        }
    }

    static var includeBrowserTabsByDefault: Bool {
        get {
            PrefsCache.shared.get(Keys.includeBrowserTabs) {
                UserDefaults.standard.object(forKey: Keys.includeBrowserTabs) as? Bool ?? false
            }
        }
        set {
            UserDefaults.standard.set(newValue, forKey: Keys.includeBrowserTabs)
            PrefsCache.shared.set(Keys.includeBrowserTabs, value: newValue)
            postChange()
        }
    }

    static func resetDefaults() {
        let keys = [
            Keys.arrowKeySnapping,
            Keys.spaceQuickLook,
            Keys.hoverActionPills,
            Keys.hoverSelect,
            Keys.pinShortcut,
            Keys.displayMoveShortcut,
            Keys.browserTabsShortcut,
            Keys.includeBrowserTabs
        ]
        for key in keys {
            UserDefaults.standard.removeObject(forKey: key)
        }
        PrefsCache.shared.invalidate(keys)
        postChange()
    }

    private static func postChange() {
        NotificationCenter.default.post(name: .tabStationAppearanceChanged, object: nil)
    }
}

/// General workspace behavior defaults.
enum GeneralPreferences {
    private enum Keys {
        static let followActiveDisplay = "TabStation.followActiveDisplay"
    }

    static var followActiveDisplay: Bool {
        get {
            PrefsCache.shared.get(Keys.followActiveDisplay) {
                UserDefaults.standard.object(forKey: Keys.followActiveDisplay) as? Bool ?? true
            }
        }
        set {
            UserDefaults.standard.set(newValue, forKey: Keys.followActiveDisplay)
            PrefsCache.shared.set(Keys.followActiveDisplay, value: newValue)
        }
    }

    static func resetDefaults() {
        UserDefaults.standard.removeObject(forKey: Keys.followActiveDisplay)
        PrefsCache.shared.invalidate(Keys.followActiveDisplay)
    }
}
