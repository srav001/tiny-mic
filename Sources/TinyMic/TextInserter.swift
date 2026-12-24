import AppKit
import Carbon.HIToolbox

/// Capture the app when recording ends. Compare application instances, not just
/// PIDs, which can be reused. No accessibility queries into the user's editor.
@MainActor struct PasteTarget {
    private let application: NSRunningApplication?
    private let pid: pid_t?

    init() {
        application = NSWorkspace.shared.frontmostApplication
        pid = application?.processIdentifier
    }

    var frontmostPID: pid_t? {
        guard let application, let pid, pid > 0, !application.isTerminated,
              let front = NSWorkspace.shared.frontmostApplication,
              front == application, front.processIdentifier == pid else { return nil }
        return pid
    }
}

/// Pastes text into the focused app through the clipboard. The text stays on the clipboard, so Cmd+V pastes it again.
@MainActor enum TextInserter {
    enum Result { case posted, focusChanged, clipboardChanged, unavailable }

    /// Private state, so keys the user is physically holding do not leak into the Cmd+V. Made on the first paste and
    /// reused (a new one costs 74 µs median, up to 6 ms): every paste leaves it as it found it, with all keys up.
    private static let source = CGEventSource(stateID: .privateState)

    /// Don't paste an old value on a failed write, or a later copy from another app.
    static func copy(_ text: String) -> Int? {
        let board = NSPasteboard.general
        // Declare the type up front: the returned count identifies our ownership.
        // Sampling it after setString could accidentally accept a racing writer.
        let change = board.declareTypes([.string], owner: nil)
        guard board.setString(text, forType: .string) else { return nil }
        return change
    }

    /// Pastes the clipboard into the focused app: posts Command down, V down, V up, Command up. The explicit Command up
    /// matters: posting only V with the Command flag leaves the system's modifier state reporting Command as held
    /// afterwards (measured: 0x100000 vs 0x0).
    /// Needs the Accessibility permission (event posting); the caller checks it.
    static func paste(_ copy: Int, into target: PasteTarget) -> Result {
        let events = pasteEvents()
        let pid = target.frontmostPID
        guard NSPasteboard.general.changeCount == copy else { return .clipboardChanged }
        guard let pid else { return .focusChanged }
        guard let events else { return .unavailable }
        // A switch after our check must not redirect any part of the chord to another app.
        for event in events { event.postToPid(pid) }
        return .posted
    }

    private static func pasteEvents() -> [CGEvent]? {
        let v = keyCode(producing: 0x76 /* "v" */) ?? 9
        let command = CGKeyCode(kVK_Command)
        // Construct the whole chord first: never send a key down if its up event failed.
        guard let source,
              let press = CGEvent(keyboardEventSource: source, virtualKey: command, keyDown: true),
              let down = CGEvent(keyboardEventSource: source, virtualKey: v, keyDown: true),
              let up = CGEvent(keyboardEventSource: source, virtualKey: v, keyDown: false),
              let release = CGEvent(keyboardEventSource: source, virtualKey: command, keyDown: false)
        else { return nil }
        press.flags = .maskCommand
        down.flags = .maskCommand
        up.flags = .maskCommand
        release.flags = []
        return [press, down, up, release]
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
                    OptionBits(kUCKeyTranslateNoDeadKeysMask), &deadKeys, chars.count, &length, &chars
                )
                if status == noErr, length == 1, chars[0] == character { return CGKeyCode(code) }
            }
            return nil
        }
    }
}
