import AppKit
import SwiftUI

/// LSUIElement keeps TinyMic out of the Dock from launch. AppKit owns the optional menu bar item
/// and hosts SwiftUI only while the settings window is open.
@main
@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate, NSWindowDelegate {
    private let controller = DictationController(settings: AppSettings())
    private var window: NSWindow?
    private var statusItem: NSStatusItem?

    static func main() {
        let app = NSApplication.shared  // the app object must exist before the controller opens audio and windows
        let delegate = AppDelegate()
        app.delegate = delegate
        withExtendedLifetime(delegate) { app.run() }
    }

    func applicationWillFinishLaunching(_ notification: Notification) {
        NSApp.mainMenu = Self.mainMenu()
        updateMenuBar()
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        controller.start()
        showWindowWhenNeeded()
    }

    /// Opening a window costs ~12 MB that closing it does not give back, so it opens on its own only when something
    /// needs the user: now, and each time later that a permission goes missing or an error is raised.
    private func showWindowWhenNeeded() {
        // Tracks what needsAttention reads; the first change re-runs this (after it lands) and arms it again.
        let needed = withObservationTracking { controller.needsAttention } onChange: {
            Task { @MainActor in self.showWindowWhenNeeded() }
        }
        if needed { showWindow() }
    }

    /// Opening TinyMic again from Finder or Spotlight works even with the menu bar item off.
    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows: Bool) -> Bool {
        showWindow()
        return false
    }

    /// Dictation keeps working with the window closed.
    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { false }

    func windowWillClose(_ notification: Notification) {
        window = nil  // frees the SwiftUI views until the window is opened again
    }

    @objc private func showWindow() {
        if window == nil {
            let hosting = NSHostingController(rootView: MainView(
                controller: controller,
                settings: controller.settings,
                setMenuBarVisible: { [weak self] visible in
                    self?.controller.settings.showInMenuBar = visible
                    self?.updateMenuBar()
                }
            ))
            hosting.sizingOptions = .preferredContentSize
            let window = NSWindow(contentViewController: hosting)
            window.title = "TinyMic"
            window.styleMask = [.titled, .closable]
            window.isReleasedWhenClosed = false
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

@MainActor func statusText(_ controller: DictationController) -> String {
    switch controller.phase {
    case .recording: "Listening…"
    case .transcribing: "Transcribing…"
    case .idle: controller.hotkeyActive
        ? "\(controller.settings.hotkeyMode == .toggle ? "Press" : "Hold") \(controller.settings.hotkey.title) to dictate"
        : "Hotkey needs Input Monitoring"
    }
}

struct MainView: View {
    let controller: DictationController
    @Bindable var settings: AppSettings
    let setMenuBarVisible: @MainActor (Bool) -> Void

    var body: some View {
        Form {
            Section {
                Text(statusText(controller)).font(.headline)
                if let error = controller.error {
                    Text(error).foregroundStyle(.red)
                }
            }

            if controller.granted.count < Permission.allCases.count {
                Section("Permissions") {
                    ForEach(Permission.allCases, id: \.self) { permission in
                        LabeledContent {
                            if controller.granted.contains(permission) {
                                Image(systemName: "checkmark.circle.fill").foregroundStyle(.green)
                            } else {
                                Button("Allow…") { controller.request(permission) }
                            }
                        } label: {
                            Text(permission.title)
                            Text(permission.purpose)
                        }
                    }
                    if controller.granted.contains(.inputMonitoring), !controller.hotkeyActive {
                        Text("Quit and reopen TinyMic to start listening for the hotkey.")
                    }
                }
            }

            Section("Dictation") {
                Picker("Hotkey", selection: Binding(get: { settings.hotkey }, set: { controller.setHotkey($0) })) {
                    ForEach(HotkeyKey.allCases, id: \.self) { Text($0.title).tag($0) }
                }
                Picker("Mode", selection: Binding(get: { settings.hotkeyMode }, set: { controller.setHotkeyMode($0) })) {
                    ForEach(HotkeyMode.allCases, id: \.self) { Text($0.title).tag($0) }
                }
                Picker("Language", selection: $settings.language) {
                    ForEach(AppSettings.languages, id: \.code) { Text($0.name).tag($0.code) }
                }
                Toggle("Keep fillers (um, uh) and false starts", isOn: $settings.verbatim)
            }

            if !controller.lastText.isEmpty {
                Section("Last dictation") {
                    Text(controller.lastText).textSelection(.enabled)
                    Text(controller.lastTiming).foregroundStyle(.secondary)
                }
            }

            Section {
                Toggle("Show in menu bar", isOn: Binding(
                    get: { settings.showInMenuBar },
                    set: setMenuBarVisible
                ))
            } footer: {
                HStack {
                    Text("Reopen TinyMic from Spotlight or Applications.")
                    Spacer()
                    Button("Quit TinyMic") { NSApp.terminate(nil) }
                }
            }
        }
        .formStyle(.grouped)
        .frame(width: 460)
        .fixedSize(horizontal: false, vertical: true)
    }
}
