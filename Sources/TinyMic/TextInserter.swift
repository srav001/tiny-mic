import AppKit
import Carbon.HIToolbox

/// Pastes text into the focused app through the clipboard. The text stays on the clipboard, so Cmd+V pastes it again.
@MainActor enum TextInserter {
    /// Private state, so keys the user is physically holding do not leak into the Cmd+V. Made on the first paste and
    /// reused (a new one costs 74 µs median, up to 6 ms): every paste leaves it as it found it, with all keys up.
    private static let source = CGEventSource(stateID: .privateState)

    /// Puts `text` on the clipboard as the user's clipboard content.
    static func copy(_ text: String) {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(text, forType: .string)
    }

    /// Pastes the clipboard into the focused app: posts Command down, V down, V up, Command up. The explicit Command up
    /// matters: posting only V with the Command flag leaves the system's modifier state reporting Command as held
    /// afterwards (measured: 0x100000 vs 0x0).
    /// Needs the Accessibility permission (event posting); the caller checks it.
    static func paste() {
        let v = keyCode(producing: 0x76 /* "v" */) ?? 9
        let command = CGKeyCode(kVK_Command)
        for (key, down, flags) in [(command, true, CGEventFlags.maskCommand), (v, true, .maskCommand), (v, false, .maskCommand), (command, false, [])] {
            guard let event = CGEvent(keyboardEventSource: source, virtualKey: key, keyDown: down) else { continue }
            event.flags = flags
            event.post(tap: .cghidEventTap)
        }
    }

    /// Key code that types `character` in the current layout (9 for "v" on QWERTY). Looked up on every paste: 1-2 µs.
    private static func keyCode(producing character: UniChar) -> CGKeyCode? {
        guard let source = TISCopyCurrentKeyboardLayoutInputSource()?.takeRetainedValue(),
              let raw = TISGetInputSourceProperty(source, kTISPropertyUnicodeKeyLayoutData) else { return nil }
        // The layout data is owned by `source`, which stays alive for this whole function.
        let layoutData = Unmanaged<CFData>.fromOpaque(raw).takeUnretainedValue()
        return CFDataGetBytePtr(layoutData).withMemoryRebound(to: UCKeyboardLayout.self, capacity: 1) { layout in
            var deadKeys: UInt32 = 0
            var length = 0
            var chars = [UniChar](repeating: 0, count: 4)
            let keyboardType = UInt32(LMGetKbdType())
            for code in 0..<128 {
                let status = UCKeyTranslate(
                    layout, UInt16(code), UInt16(kUCKeyActionDown), 0, keyboardType,
                    OptionBits(kUCKeyTranslateNoDeadKeysBit), &deadKeys, chars.count, &length, &chars
                )
                if status == noErr, length == 1, chars[0] == character { return CGKeyCode(code) }
            }
            return nil
        }
    }
}
