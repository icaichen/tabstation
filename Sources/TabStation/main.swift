import AppKit
import Darwin

// Keep signal sources alive for the full process lifetime so native ⌘Tab is always
// restored cleanly on termination without calling non-async-signal-safe APIs inside a signal handler.
private var terminationSignalSources: [DispatchSourceSignal] = []

private func installSafeTerminationHandlers() {
    atexit {
        NativeCommandTabManager.restore()
    }

    NSSetUncaughtExceptionHandler { _ in
        NativeCommandTabManager.restore()
    }

    let handledSignals: [Int32] = [SIGTERM, SIGINT, SIGHUP]
    for sig in handledSignals {
        signal(sig, SIG_IGN)
        let source = DispatchSource.makeSignalSource(signal: sig, queue: .main)
        source.setEventHandler {
            NativeCommandTabManager.restore()
            NSApp.terminate(nil)
        }
        source.resume()
        terminationSignalSources.append(source)
    }
}

installSafeTerminationHandlers()

// TabStation is an LSUIElement (menu-bar-only) agent app: no Dock tile, no
// main window. Everything happens on the non-activating switcher panel.
let application = NSApplication.shared
let delegate = AppDelegate()
application.delegate = delegate
application.setActivationPolicy(.accessory)
application.run()
