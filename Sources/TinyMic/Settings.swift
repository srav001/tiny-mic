import Foundation
import Observation

/// User preferences, persisted in UserDefaults.
@MainActor @Observable
final class AppSettings {
    var hotkey: HotkeyKey { didSet { UserDefaults.standard.set(hotkey.rawValue, forKey: "hotkey") } }
    var hotkeyMode: HotkeyMode { didSet { UserDefaults.standard.set(hotkeyMode.rawValue, forKey: "hotkeyMode") } }
    var language: String { didSet { UserDefaults.standard.set(language, forKey: "language") } }
    /// Keep fillers and false starts instead of clean text.
    var verbatim: Bool { didSet { UserDefaults.standard.set(verbatim, forKey: "verbatim") } }
    var showInMenuBar: Bool { didSet { UserDefaults.standard.set(showInMenuBar, forKey: "menuBarMode") } }

    init() {
        let defaults = UserDefaults.standard
        hotkey = defaults.string(forKey: "hotkey").flatMap(HotkeyKey.init(rawValue:)) ?? .rightOption
        hotkeyMode = defaults.string(forKey: "hotkeyMode").flatMap(HotkeyMode.init(rawValue:)) ?? .toggle
        language = defaults.string(forKey: "language") ?? "en"
        verbatim = defaults.bool(forKey: "verbatim")
        showInMenuBar = defaults.bool(forKey: "menuBarMode")
    }

    /// The model's 14 languages, plus automatic detection.
    static let languages: [(code: String, name: String)] = [
        ("auto", "Detect automatically"), ("en", "English"), ("ar", "Arabic"), ("zh", "Chinese"), ("nl", "Dutch"),
        ("fr", "French"), ("de", "German"), ("el", "Greek"), ("it", "Italian"), ("ja", "Japanese"), ("ko", "Korean"),
        ("pl", "Polish"), ("pt", "Portuguese"), ("es", "Spanish"), ("vi", "Vietnamese"),
    ]
}
