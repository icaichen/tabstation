# Changelog

All notable changes to **AltDeck** will be documented in this file.

## [v1.0.3] — 2026-11-30

### What's New & Fixed / 更新内容与修复
- **Major Speed & Smoothness Engine Overhaul / 全面性能与流畅度重构**:
  - Added a synchronous lock-protected LRU `CGImage` cache so cached window thumbnails paint on **frame 0** before the switcher appears (zero blank-card flash), with capture deduplication, prioritized selection-first loading, and proactive MRU pre-warming.
  - Upgraded `QuickLookPanel` to direct GPU `CALayer.contents` rendering, continuous smooth gliding between icons (no 360ms reset between steps), progressive thumbnail placeholders, neighbor prewarming, and `SCShareableContent` prewarming in Icons Only mode.
  - Pooled and reused `WindowItemView` cells, lazily allocated hover action pills and overlay badges, cached footer `NSAttributedString` layout, moved remaining AX IPC off the main thread, made `CGEventTap` zero-allocation, and upgraded Live PiP streaming to zero-copy `IOSurface` frames.
- **Live Browser Tab Previews & Instant `S` Switching / 浏览器标签页实时预览与极速 `S` 切页**:
  - Replaced `O(N²)` per-tab AppleScript string building with a 4-event bulk Apple Event query and background warm cache so pressing `S` switches to Chrome/Safari/Edge/Brave/Arc tabs almost instantaneously.
  - Added real page previews for active and previously visited browser tabs (both in the switcher grid and QuickLook) backed by a disk-persisted `TabPreviewCache` and automatic zero-polling `BrowserTabPreviewRecorder`, plus colored domain monogram badges for unvisited background tabs.
  - Pressing `W` (or clicking Close) on a browser tab now closes that exact tab in the browser, and snapping/moving a tab acts on its parent browser window.
- **In-Place `'` Quick Locate / `'` 键原位快速定位**:
  - Press `'` while the switcher is open and type a few letters of an app, window title, or site domain (e.g. `'chr`, `'git`, `'term`) to jump the highlight straight to the matching card without opening a search box or hiding other windows; press `'` again to cycle matches.
- **2D Grid Navigation, Visual Consistency & Reliability Fixes / 二维方向导航与稳定性加固**:
  - True 2D `↑`/`↓` row navigation in multi-row grids when arrow-key tiling is turned off.
  - Added safety guard so native `⌘Tab` is never disabled if Accessibility permission is missing/revoked, switched POSIX signal handling to async-signal-safe `DispatchSource`, fixed onboarding polling timer cleanup on window close, unified `WindowSnapPopover` with Liquid Glass + full bilingual localization, and fixed dynamic Light/Dark card colors in Settings.

## [v1.0.2] — 2026-11-25

### What's New & Fixed / 更新内容与修复
- **True MRU Window Ordering / 真正的最近使用（MRU）窗口排序**: Replaced app-grouped Z-order sorting with true Most Recently Used window + app ordering so index 1 is always the exact previous window you were on, even when the current app has multiple windows.
- **Instant Quick `⌘Tab` Switching / 快速 `⌘Tab` 秒切上一个窗口**: Immediately commits when the hold modifier is already released on fast tap-and-release gestures instead of waiting for polling.
- **Multi-Monitor Window Moving (`D`) & Size Preservation / 多显示器循环切屏与尺寸保持**:
  - `D` now reads live window bounds via Accessibility on every press so pressing `D` repeatedly cycles smoothly across all connected displays.
  - Preserves original window width and height when moving between displays of different resolutions (clamping only when the target display is smaller).
- **Reliable In-Switcher Shortcuts After Sleep/Wake / 休眠唤醒后快捷键自动恢复**: Added `CGEventTap` self-healing (`ensureTapActive()`) on switcher open and system wake so `P`, `D`, `S`, `W`, `M`, `Space`, and arrow keys stay responsive.

## [v1.0.1] — 2026-11-14

### What's New & Fixed / 更新内容与修复
- **In-App Auto Updater / 应用内自动更新**: Periodic background checks against GitHub Releases, bilingual update window with release notes, strict code-signature + Bundle ID + Team ID verification, and atomic replace & relaunch (plus safe recovery & Finder reveal if macOS blocks overwrite).
- **Menu Bar Logo / 菜单栏专属图标**: Replaced the generic system symbol with AltDeck's stacked-cards vector template icon (adapts automatically to Light & Dark menu bars).
- **Mouse Hover Controls / 鼠标悬停防误触与开关**: Added stationary-cursor guard (`> 4pt` movement unlock after opening) and a **"Select Window on Mouse Hover / 鼠标悬停选中窗口"** toggle under **Settings → Features** (enabled by default).
- **Thumbnail & Browser Tab Stability / 缩略图与浏览器标签稳定性优化**:
  - Removed background Arc AppleScript polling during normal window pre-warming so closed browsers are never launched unexpectedly.
  - Added coalesced ScreenCaptureKit capture with bounded concurrency and fallback handling so rows 3+ thumbnails render reliably.
- **Native macOS Window Behavior & Website Link / 标准窗口快捷键与官网直达**:
  - Enabled Minimize (`⌘M` & yellow traffic light) and standard `⌘W` / `⌘,` / `⌘Q` / `⌘C`/`⌘V`/`⌘A` shortcuts in Settings, Software Update, and Onboarding windows.
  - Added direct **Official Website (`https://altdeck-two.vercel.app/`)** links in the menu bar and Settings → General.

## [v1.0.0] — 2026-11-13
- Initial public Universal (`arm64` + `x86_64`) notarized macOS release of **AltDeck**.
