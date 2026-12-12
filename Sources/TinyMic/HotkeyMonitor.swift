import CoreGraphics
import Foundation
import Synchronization
import os

/// Device-dependent modifier bits: left/right Ctrl, Shift, Cmd, Alt and Fn. Caps Lock is not included.
private let allDeviceModifierBits: UInt64 = 0x1 | 0x2 | 0x4 | 0x8 | 0x10 | 0x20 | 0x40 | 0x2000 | CGEventFlags.maskSecondaryFn.rawValue

private let hotkeyLog = Logger(subsystem: "dev.tinymic.TinyMic", category: "hotkey")

#if TAP_COUNT
/// Test builds only (tmp/hotkey-test): how many times the taps woke the monitor's thread.
let tapCallbacks = Atomic<Int>(0)
#endif

/// Pure hotkey logic for both modes. Turns key and modifier events into `HotkeyEvent`s using integer compares only.
struct HotkeyStateMachine {
    /// Where the key and the recording are, as one value so contradictory combinations cannot exist.
    enum Phase: Equatable {
        /// Key up, not recording.
        case idle
        /// Key down and recording: the start press (toggle mode) or the hold (hold mode).
        case recording
        /// Key down but ignored until released: it became a shortcut, or it is the press that stopped a toggle recording.
        case ignored
        /// Toggle mode: key up and still recording, until the next press.
        case latched
    }

    var key: HotkeyKey
    var mode: HotkeyMode
    private(set) var phase = Phase.idle

    init(key: HotkeyKey, mode: HotkeyMode) {
        self.key = key
        self.mode = mode
    }

    /// Recording, so key presses matter (a chord cancels the start press, Escape cancels a toggle recording).
    /// In every other phase `handle` ignores `keyDown`, so the monitor does not listen for keys at all.
    var isRecording: Bool { phase == .recording || phase == .latched }

    mutating func handle(type: CGEventType, keyCode: Int64, flags: UInt64) -> HotkeyEvent? {
        let others = flags & allDeviceModifierBits & ~key.downFlag
        switch type {
        case .flagsChanged where keyCode == key.keyCode:
            switch (flags & key.downFlag != 0, phase) {
            case (true, .idle):
                // Another modifier already held makes it a shortcut. Otherwise start at key-down so no speech is lost.
                phase = others != 0 ? .ignored : .recording
                return phase == .recording ? .start : nil
            case (true, .latched):            // toggle: the second press stops at key-down, the lowest latency
                phase = .ignored
                return .stop
            case (false, .recording):
                phase = mode == .toggle ? .latched : .idle  // toggle: the start tap is done, keep recording
                return mode == .toggle ? nil : .stop
            case (false, .ignored):
                phase = .idle
                return nil
            default:                          // a repeated down while held, or an up while not held
                return nil
            }
        case .flagsChanged where phase == .recording && others != 0,  // another modifier during the start press or hold
             .keyDown where phase == .recording:                      // a real key during it, e.g. Option+E: not dictation
            phase = .ignored
            return .cancel
        case .keyDown where phase == .latched && keyCode == 53:       // Escape cancels a toggle recording
            phase = .idle
            return .cancel
        default:                              // typing while latched is ignored
            return nil
        }
    }

    /// Switches key and mode and resets the state. Returns `.cancel` when a recording was in progress,
    /// so the caller discards it instead of leaving it open.
    mutating func reset(key: HotkeyKey, mode: HotkeyMode) -> HotkeyEvent? {
        let wasRecording = isRecording
        self = HotkeyStateMachine(key: key, mode: mode)
        return wasRecording ? .cancel : nil
    }

    /// The controller ended a recording on its own (length cap or failure): the next press must start, not stop.
    mutating func recordingEnded() {
        switch phase {
        case .latched: phase = .idle
        case .recording: phase = .ignored
        case .idle, .ignored: break
        }
    }
}

/// Listens system-wide for the dictation hotkey. Listen-only, so it never delays the user's typing.
///
/// Two taps share one thread: the modifier tap (`flagsChanged`) is always on; the key tap (`keyDown`) is on only while
/// recording, so typing never wakes TinyMic otherwise.
///
/// `@unchecked Sendable` because it holds CoreFoundation tap objects the compiler cannot check.
/// Every mutable field lives in `state`, which is only touched through its `Mutex`.
/// The tap thread runs for the life of the app and retains the monitor, so the callback's unretained pointer stays valid.
final class HotkeyMonitor: @unchecked Sendable {
    /// The taps. `@unchecked Sendable` because CoreFoundation allows enabling a tap from any thread; these values are
    /// only ever used that way.
    private struct Session: @unchecked Sendable {
        let flagsTap: CFMachPort
        let keyTap: CFMachPort
    }

    private struct State {
        var machine = HotkeyStateMachine(key: .rightOption, mode: .toggle)
        var session: Session?

        /// Every change to `machine` goes through here, under the lock: the key tap is turned on when recording begins
        /// and off when it ends, so the two can never disagree. Costs one compare when nothing changed.
        mutating func update<T>(_ change: (inout HotkeyStateMachine) -> T) -> T {
            let was = machine.isRecording
            defer { if machine.isRecording != was, let session { CGEvent.tapEnable(tap: session.keyTap, enable: !was) } }
            return change(&machine)
        }
    }

    private let state = Mutex(State())
    private let handler: @Sendable (HotkeyEvent) -> Void

    /// `handler` runs on the monitor's thread.
    init(handler: @escaping @Sendable (HotkeyEvent) -> Void) {
        self.handler = handler
    }

    /// Creates the taps on a dedicated thread. Returns false when they can't be created (Input Monitoring not granted);
    /// call again then, never after it returned true.
    func start(key: HotkeyKey, mode: HotkeyMode) -> Bool {
        state.withLock { $0.machine = HotkeyStateMachine(key: key, mode: mode) }
        let ready = DispatchSemaphore(value: 0)
        let thread = Thread { [self] in runTapLoop(signalling: ready) }
        thread.qualityOfService = .userInteractive
        thread.name = "TinyMic.hotkey"
        thread.start()
        ready.wait()
        return state.withLock { $0.session != nil }
    }

    /// Switches the hotkey or its mode. Safe from any thread. A recording in progress is cancelled, so the recorder
    /// never gets stuck. That `.cancel` is delivered on the calling thread.
    func configure(key: HotkeyKey, mode: HotkeyMode) {
        if let event = state.withLock({ $0.update { $0.reset(key: key, mode: mode) } }) { handler(event) }
    }

    /// Tells the state machine that the controller ended a recording on its own, so the next press starts a new one.
    /// Safe from any thread.
    func recordingEnded() {
        state.withLock { $0.update { $0.recordingEnded() } }
    }

    /// Body of the tap thread. Signals `ready` once the taps are created (or have failed), then runs for good.
    private func runTapLoop(signalling ready: DispatchSemaphore) {
        let callback: CGEventTapCallBack = { _, type, event, userInfo in
            Unmanaged<HotkeyMonitor>.fromOpaque(userInfo!).takeUnretainedValue().process(type, event)
            return Unmanaged.passUnretained(event)
        }
        let me = Unmanaged.passUnretained(self).toOpaque()
        func makeTap(_ type: CGEventType) -> CFMachPort? {
            CGEvent.tapCreate(tap: .cgSessionEventTap, place: .headInsertEventTap, options: .listenOnly,
                              eventsOfInterest: CGEventMask(1 << type.rawValue), callback: callback, userInfo: me)
        }
        guard let flagsTap = makeTap(.flagsChanged) else {
            ready.signal()
            return
        }
        guard let keyTap = makeTap(.keyDown) else {
            CFMachPortInvalidate(flagsTap)
            ready.signal()
            return
        }
        CGEvent.tapEnable(tap: keyTap, enable: false)  // created enabled; on only while recording
        for tap in [flagsTap, keyTap] {
            CFRunLoopAddSource(CFRunLoopGetCurrent(), CFMachPortCreateRunLoopSource(nil, tap, 0), .commonModes)
        }
        state.withLock { $0.session = Session(flagsTap: flagsTap, keyTap: keyTap) }
        ready.signal()
        CFRunLoopRun()
    }

    /// Runs on the tap thread for every event. One lock and integer compares; no allocation, no logging.
    private func process(_ type: CGEventType, _ event: CGEvent) {
        #if TAP_COUNT
        tapCallbacks.add(1, ordering: .relaxed)
        #endif
        if type == .tapDisabledByTimeout || type == .tapDisabledByUserInput {
            // Either tap may have been disabled (turning the key tap off also lands here): re-enable what should be
            // on. Never disable here: that would send another tapDisabledByUserInput, an endless loop. Events arrive only
            // once the run loop runs, after the session is stored.
            state.withLock { s in
                let session = s.session!
                CGEvent.tapEnable(tap: session.flagsTap, enable: true)
                if s.machine.isRecording { CGEvent.tapEnable(tap: session.keyTap, enable: true) }
            }
            return
        }
        let keyCode = event.getIntegerValueField(.keyboardEventKeycode)
        let flags = event.flags.rawValue
        let (outcome, isHotkey) = state.withLock { s in
            (s.update { $0.handle(type: type, keyCode: keyCode, flags: flags) }, keyCode == s.machine.key.keyCode)
        }
        // Only the hotkey's own up/down reach this (a few per dictation); debug logs cost nothing unless streamed.
        if isHotkey, type == .flagsChanged {
            hotkeyLog.debug("hotkey flags 0x\(String(flags, radix: 16), privacy: .public) -> \(String(describing: outcome), privacy: .public)")
        }
        if let outcome { handler(outcome) }
    }
}
