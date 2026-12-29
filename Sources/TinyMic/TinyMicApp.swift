import AppKit
import Observation

/// LSUIElement keeps TinyMic out of the Dock, even with the optional menu bar item hidden.
@main
@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate, NSWindowDelegate {
    private let controller = DictationController(settings: AppSettings())
    private var window: NSWindow?
    private var statusItem: NSStatusItem?
    private weak var form: SettingsForm?
    private var lastGranted = Set(Permission.allCases)

    static func main() {
        if CommandLine.argc == 2, CommandLine.arguments[1] == "--prepare-metal" {
            DictationController.prepareMetal()
            return
        }
        if CommandLine.argc > 2, CommandLine.arguments[1] == "--media" {
            if let words = MediaPause.run(Array(CommandLine.arguments.dropFirst(2))) { print(words, terminator: "") }
            return
        }
        let app = NSApplication.shared  // the app object must exist before the controller opens audio and windows
        let delegate = AppDelegate()
        app.delegate = delegate
        withExtendedLifetime(delegate) { app.run() }
    }

    func applicationWillFinishLaunching(_ notification: Notification) {
        updateMenuBar()
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        controller.start()
        showWindowWhenNeeded()
    }

    /// Observe each signal independently, including listener failure after permission is granted.
    private func showWindowWhenNeeded() {
        let (granted, error, restart) = withObservationTracking {
            (controller.granted, controller.error, controller.needsHotkeyRestart)
        } onChange: {
            Task { @MainActor in self.showWindowWhenNeeded() }
        }
        let lostPermission = !lastGranted.isSubset(of: granted)
        lastGranted = granted
        if lostPermission || error != nil || restart {
            showWindow()
            form?.scroll(.zero)
        }
    }

    /// Opening TinyMic again from Finder or Spotlight works even with the menu bar item off.
    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows: Bool) -> Bool {
        showWindow()
        return false
    }

    /// Dictation keeps working with the window closed.
    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { false }

    func windowWillClose(_ notification: Notification) {
        window = nil
    }

    func windowDidChangeScreen(_ notification: Notification) { form?.fitWindow() }
    func applicationDidChangeScreenParameters(_ notification: Notification) { form?.fitWindow() }

    @objc private func showWindow() {
        if window == nil {
            // The menu provides shortcuts for this window. Don't build it for background launches.
            if NSApp.mainMenu == nil { NSApp.mainMenu = Self.mainMenu() }
            let form = SettingsForm(controller: controller) { [weak self] in self?.updateMenuBar() }
            let window = NSWindow(contentRect: form.bounds, styleMask: [.titled, .closable], backing: .buffered, defer: true)
            let scroll = NSScrollView(frame: form.bounds)
            scroll.documentView = form
            window.contentView = scroll
            self.form = form
            form.fitWindow()
            window.title = "TinyMic"
            window.isReleasedWhenClosed = false
            window.autorecalculatesKeyViewLoop = true
            window.delegate = self
            window.center()
            self.window = window
        }
        NSApp.activate()
        window?.makeKeyAndOrderFront(nil)
        window?.orderFrontRegardless()  // in front even when activation was refused
    }

    private func updateMenuBar() {
        let on = controller.settings.showInMenuBar
        if on, statusItem == nil {
            let item = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
            item.autosaveName = "TinyMic"
            item.button?.image = NSImage(systemSymbolName: "mic.fill", accessibilityDescription: "TinyMic")
            let menu = NSMenu()
            menu.addItem(withTitle: "Open TinyMic", action: #selector(showWindow), keyEquivalent: "").target = self
            menu.addItem(.separator())
            menu.addItem(withTitle: "Quit TinyMic", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q")
            item.menu = menu
            statusItem = item
        } else if !on, let item = statusItem {
            NSStatusBar.system.removeStatusItem(item)
            statusItem = nil
        }
    }

    private static func mainMenu() -> NSMenu {
        func submenu(_ title: String, _ items: [(String, Selector, String)]) -> NSMenuItem {
            let menu = NSMenu(title: title)
            for (name, action, key) in items { menu.addItem(withTitle: name, action: action, keyEquivalent: key) }
            let item = NSMenuItem()
            item.submenu = menu
            return item
        }
        let main = NSMenu()
        main.addItem(submenu("TinyMic", [
            ("Hide TinyMic", #selector(NSApplication.hide(_:)), "h"),
            ("Quit TinyMic", #selector(NSApplication.terminate(_:)), "q"),
        ]))
        main.addItem(submenu("Edit", [
            ("Copy", #selector(NSText.copy(_:)), "c"),
            ("Select All", #selector(NSText.selectAll(_:)), "a"),
        ]))
        main.addItem(submenu("Window", [
            ("Close", #selector(NSWindow.performClose(_:)), "w"),
        ]))
        return main
    }
}
