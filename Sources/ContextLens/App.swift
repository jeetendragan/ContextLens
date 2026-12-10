import AppKit
import Carbon.HIToolbox
import ApplicationServices
import SwiftUI

@main
@MainActor
struct ContextLensMain {
    static func main() {
        CardRender.runIfAsked()
        let app = NSApplication.shared
        let delegate = AppDelegate()
        app.delegate = delegate
        app.setActivationPolicy(.accessory)
        app.run()
    }
}

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate, NSWindowDelegate {
    private var statusItem: NSStatusItem?
    private var hotKey: HotKey?
    private let lens = LensController()
    private lazy var highlighter = TermHighlighter(lens: lens)
    /// Tap vs hold: a press starts a timer; releasing before it fires is a tap (a lookup),
    /// holding past it underlines the terms worth looking up in the front window.
    private var keyDown = false
    private var pressHandled = false
    private var holdTimer: Timer?
    static let holdDelay: TimeInterval = 0.35
    private var settingsWindow: NSWindow?
    private var hintItem: NSMenuItem?

    func applicationDidFinishLaunching(_ notification: Notification) {
        NSApp.setActivationPolicy(.accessory)
        setupMainMenu()
        setupStatusItem()

        registerHotKey()
        let version = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "dev"
        handleSIGTERM()
        Metrics.shared.markLaunch(version: version, model: AppSettings.shared.model,
                                  hotkey: HotKeyStatus.shared.registered)
        DebugHarness.install(lens: lens, highlighter: highlighter)
        NotificationCenter.default.addObserver(forName: .shortcutChanged, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.registerHotKey() }
        }
        // While the recorder in Settings listens for a new shortcut, the current one must not fire.
        NotificationCenter.default.addObserver(forName: .shortcutRecording, object: nil, queue: .main) { [weak self] note in
            let recording = note.object as? Bool ?? false
            MainActor.assumeIsolated {
                if recording { self?.hotKey = nil } else { self?.registerHotKey() }
            }
        }

        // Ask for Accessibility permission (needed to read text under the cursor).
        let opts = [kAXTrustedCheckOptionPrompt.takeUnretainedValue() as String: true] as CFDictionary
        _ = AXIsProcessTrustedWithOptions(opts)

        // Opened by hand (Spotlight, Finder, Dock) → show the window. Started at login → stay in the menu bar.
        let event = NSAppleEventManager.shared().currentAppleEvent
        let atLogin = event?.paramDescriptor(forKeyword: keyAEPropData)?.enumCodeValue == keyAELaunchedAsLogInItem
        if !atLogin || !AppSettings.shared.isReady {
            showSettings()
        }
    }

    func applicationWillTerminate(_ notification: Notification) {
        Metrics.shared.markCleanExit()
        SearXNG.stop()
    }

    /// `kill`/`pkill` (build.sh, Activity Monitor's Quit) sends SIGTERM, which skips applicationWillTerminate.
    /// That's a deliberate quit, not a crash, so note it as a clean exit before going.
    private var termSource: DispatchSourceSignal?
    private func handleSIGTERM() {
        signal(SIGTERM, SIG_IGN)
        let src = DispatchSource.makeSignalSource(signal: SIGTERM, queue: .main)
        src.setEventHandler {
            Metrics.shared.markCleanExit()
            SearXNG.stop()
            exit(0)
        }
        src.resume()
        termSource = src
    }

    /// Opening the app again while it runs (Spotlight, Finder, Dock) shows the window.
    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        showSettings()
        return false
    }

    private func registerHotKey() {
        let sc = AppSettings.shared.shortcut
        hotKey = nil   // unregister the old one first
        let hk = HotKey(keyCode: sc.keyCode, modifiers: sc.modifiers,
                        onPress: { [weak self] in Task { @MainActor in self?.shortcutPressed() } },
                        onRelease: { [weak self] in Task { @MainActor in self?.shortcutReleased() } })
        hotKey = hk
        HotKeyStatus.shared.registered = hk.isRegistered
        hintItem?.title = "Point at text and press \(sc.label)"
        lensLog.notice("hotkey \(sc.label, privacy: .public) registered=\(hk.isRegistered)")
    }

    private func shortcutPressed() {
        guard !keyDown else { return }   // ignore key repeat
        keyDown = true
        pressHandled = false
        if highlighter.isActive {
            // Pressing again while terms are underlined turns them off.
            highlighter.stop()
            pressHandled = true
            return
        }
        guard AppSettings.shared.holdToHighlight else { return }
        holdTimer?.invalidate()
        holdTimer = Timer.scheduledTimer(withTimeInterval: Self.holdDelay, repeats: false) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self, self.keyDown, !self.pressHandled else { return }
                self.pressHandled = true
                self.highlighter.start(openSettings: { [weak self] in self?.showSettings() })
            }
        }
    }

    private func shortcutReleased() {
        keyDown = false
        holdTimer?.invalidate()
        holdTimer = nil
        guard !pressHandled else { return }
        pressHandled = true
        lens.trigger(openSettings: { [weak self] in self?.showSettings() })
    }

    /// Menu-bar-only apps have no main menu, so ⌘V/⌘C/⌘X/⌘A never reach text fields.
    /// A main menu with standard Edit items fixes that (it stays invisible for an accessory app).
    private func setupMainMenu() {
        let main = NSMenu()
        let appItem = NSMenuItem()
        let appMenu = NSMenu()
        appMenu.addItem(withTitle: "Quit Context Lens", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q")
        appItem.submenu = appMenu
        main.addItem(appItem)

        let editItem = NSMenuItem()
        let edit = NSMenu(title: "Edit")
        edit.addItem(withTitle: "Undo", action: Selector(("undo:")), keyEquivalent: "z")
        let redo = edit.addItem(withTitle: "Redo", action: Selector(("redo:")), keyEquivalent: "z")
        redo.keyEquivalentModifierMask = [.command, .shift]
        edit.addItem(.separator())
        edit.addItem(withTitle: "Cut", action: #selector(NSText.cut(_:)), keyEquivalent: "x")
        edit.addItem(withTitle: "Copy", action: #selector(NSText.copy(_:)), keyEquivalent: "c")
        edit.addItem(withTitle: "Paste", action: #selector(NSText.paste(_:)), keyEquivalent: "v")
        edit.addItem(withTitle: "Select All", action: #selector(NSText.selectAll(_:)), keyEquivalent: "a")
        editItem.submenu = edit
        main.addItem(editItem)

        NSApp.mainMenu = main
    }

    private func setupStatusItem() {
        let item = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        item.button?.image = NSImage(systemSymbolName: "sparkle.magnifyingglass", accessibilityDescription: "Context Lens")

        let menu = NSMenu()
        let title = NSMenuItem(title: "Context Lens", action: nil, keyEquivalent: "")
        title.isEnabled = false
        menu.addItem(title)
        let hint = NSMenuItem(title: "Point at text and press \(AppSettings.shared.shortcut.label)", action: nil, keyEquivalent: "")
        hint.isEnabled = false
        menu.addItem(hint)
        hintItem = hint
        menu.addItem(.separator())

        let settings = NSMenuItem(title: "Open Context Lens…", action: #selector(showSettings), keyEquivalent: ",")
        settings.target = self
        menu.addItem(settings)
        let health = NSMenuItem(title: "App Health…", action: #selector(showHealth), keyEquivalent: "")
        health.target = self
        menu.addItem(health)

        menu.addItem(.separator())
        let quit = NSMenuItem(title: "Quit Context Lens", action: #selector(quit), keyEquivalent: "q")
        quit.target = self
        menu.addItem(quit)

        item.menu = menu
        statusItem = item
    }

    @objc func showSettings() {
        if settingsWindow == nil {
            let initial: SettingsSection = !AppSettings.shared.isReady ? .ai : .general
            let window = NSWindow(contentViewController: NSHostingController(rootView: SettingsView(initial: initial)))
            window.title = "Context Lens"
            window.styleMask = [.titled, .closable, .miniaturizable, .fullSizeContentView]
            window.isReleasedWhenClosed = false
            window.setContentSize(NSSize(width: 780, height: 560))
            window.delegate = self
            window.center()
            settingsWindow = window
        }
        // Behave like a normal app (Dock icon, ⌘Tab) while the window is open.
        NSApp.setActivationPolicy(.regular)
        NSApp.activate(ignoringOtherApps: true)
        settingsWindow?.makeKeyAndOrderFront(nil)
    }

    @objc func showHealth() {
        showSettings()
        NotificationCenter.default.post(name: .showSettingsSection, object: SettingsSection.health)
    }

    func windowWillClose(_ notification: Notification) {
        guard (notification.object as? NSWindow) === settingsWindow else { return }
        NSApp.setActivationPolicy(.accessory)   // back to menu-bar only
    }

    @objc func quit() {
        NSApp.terminate(nil)
    }
}
