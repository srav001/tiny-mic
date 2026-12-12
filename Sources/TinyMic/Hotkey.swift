import CoreGraphics

/// The key that starts and stops dictation. Modifier keys only, so holding them never types a character.
enum HotkeyKey: String, CaseIterable, Sendable {
    case rightOption, rightCommand, rightControl, fn

    var title: String {
        switch self {
        case .rightOption: "Right Option"
        case .rightCommand: "Right Command"
        case .rightControl: "Right Control"
        case .fn: "Fn / Globe"
        }
    }

    /// Virtual key code delivered with the key's `flagsChanged` event.
    var keyCode: Int64 {
        switch self {
        case .rightOption: 61
        case .rightCommand: 54
        case .rightControl: 62
        case .fn: 63
        }
    }

    /// Flag bit that is set while this exact key is down (device-dependent bits tell left from right).
    var downFlag: UInt64 {
        switch self {
        case .rightOption: 0x0000_0040   // NX_DEVICERALTKEYMASK
        case .rightCommand: 0x0000_0010  // NX_DEVICERCMDKEYMASK
        case .rightControl: 0x0000_2000  // NX_DEVICERCTLKEYMASK
        case .fn: CGEventFlags.maskSecondaryFn.rawValue
        }
    }
}

/// How the hotkey drives dictation.
enum HotkeyMode: String, CaseIterable, Sendable {
    /// Tap once to start, tap again to stop.
    case toggle
    /// Record while the key is held, stop on release.
    case hold

    var title: String {
        switch self {
        case .toggle: "Press to start, press to stop"
        case .hold: "Hold to talk"
        }
    }
}

/// What the hotkey monitor reports. Delivered on the monitor's own thread.
enum HotkeyEvent: Sendable {
    /// The hotkey went down with no other key held: start recording.
    case start
    /// Toggle mode: the hotkey went down again. Hold mode: it came up after a clean hold. Stop recording and transcribe.
    case stop
    /// The start press became a shortcut (such as Option+E), Escape was pressed while recording in toggle mode,
    /// or the key or mode changed mid-recording: discard the recording.
    case cancel
}
