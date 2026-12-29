import Foundation
import Observation

/// User preferences, persisted in UserDefaults.
@MainActor @Observable
final class AppSettings {
    var hotkey: HotkeyKey { didSet { UserDefaults.standard.set(hotkey.rawValue, forKey: "hotkey") } }
    var hotkeyMode: HotkeyMode { didSet { UserDefaults.standard.set(hotkeyMode.rawValue, forKey: "hotkeyMode") } }
    /// Keep fillers and false starts instead of clean text.
    var verbatim: Bool { didSet { UserDefaults.standard.set(verbatim, forKey: "verbatim") } }
    var showInMenuBar: Bool { didSet { UserDefaults.standard.set(showInMenuBar, forKey: "menuBarMode") } }

    init() {
        let defaults = UserDefaults.standard
        hotkey = defaults.string(forKey: "hotkey").flatMap(HotkeyKey.init(rawValue:)) ?? .rightOption
        hotkeyMode = defaults.string(forKey: "hotkeyMode").flatMap(HotkeyMode.init(rawValue:)) ?? .toggle
        verbatim = defaults.bool(forKey: "verbatim")
        showInMenuBar = defaults.bool(forKey: "menuBarMode")
    }
}
