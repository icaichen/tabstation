import Foundation

/// User-selectable interface language for AltDeck, persisted in UserDefaults with an
/// in-memory cache so hot-path `L10n.t(...)` calls have zero CFPreferences overhead.
enum AppLanguage: String, CaseIterable {
    case system = "system"
    case en = "en"
    case zhHans = "zh-Hans"

    private static let storeKey = "TabStation.appLanguage"
    private static let lock = NSLock()
    private static var cachedCurrent: AppLanguage?
    private static var cachedResolved: AppLanguage?

    static var current: AppLanguage {
        get {
            lock.lock()
            if let cached = cachedCurrent {
                lock.unlock()
                return cached
            }
            lock.unlock()

            let loaded: AppLanguage
            if let raw = UserDefaults.standard.string(forKey: storeKey),
               let lang = AppLanguage(rawValue: raw) {
                loaded = lang
            } else {
                loaded = .system
            }
            lock.lock()
            cachedCurrent = loaded
            lock.unlock()
            return loaded
        }
        set {
            UserDefaults.standard.set(newValue.rawValue, forKey: storeKey)
            lock.lock()
            cachedCurrent = newValue
            cachedResolved = nil
            lock.unlock()
            NotificationCenter.default.post(name: .tabStationAppearanceChanged, object: nil)
        }
    }

    /// Resolves `.system` against the user's macOS preferred language list.
    static var resolved: AppLanguage {
        lock.lock()
        if let cached = cachedResolved {
            lock.unlock()
            return cached
        }
        lock.unlock()

        let lang = current
        let res: AppLanguage
        if lang == .system {
            let preferred = Locale.preferredLanguages.first?.lowercased() ?? "en"
            res = preferred.hasPrefix("zh") ? .zhHans : .en
        } else {
            res = lang
        }
        lock.lock()
        cachedResolved = res
        lock.unlock()
        return res
    }

    var title: String {
        switch self {
        case .system: return L10n.t("System", "跟随系统")
        case .en: return "English"
        case .zhHans: return "简体中文"
        }
    }
}

/// Lightweight bilingual helper supporting live switching without bundle restarts.
enum L10n {
    static var isChinese: Bool {
        AppLanguage.resolved == .zhHans
    }

    static func t(_ en: String, _ zh: String) -> String {
        isChinese ? zh : en
    }
}
