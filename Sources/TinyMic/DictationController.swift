import AppKit
import CohereMetal
import Observation
import os

/// Runs dictation: start press → record → stop (second press, or release in hold mode) → transcribe → paste.
///
/// Load on the first press, reuse across nearby dictations, and unload after two minutes without a new recording.
/// Only an active recording runs GPU warm-up passes.
@MainActor @Observable
final class DictationController {
    enum Phase {
        case idle, recording(Recording), transcribing(Recording)

        /// Identity stays valid through stop, but never across a cancel or a failed load.
        func holds(_ recording: Recording?) -> Bool {
            switch self {
            case .idle: false
            case .recording(let held), .transcribing(let held): held === recording
            }
        }
        var isRecording: Bool {
            if case .recording = self { true } else { false }
        }
    }

    private(set) var phase = Phase.idle {
        didSet {
            if oldValue.isRecording != phase.isRecording {
                RecordingCue.play(recording: phase.isRecording)
            }
        }
    }
    private(set) var lastText = ""
    /// For example "4.2 s of speech → pasted in 38 ms".
    private(set) var lastTiming = ""
    private(set) var error: String?
    private(set) var hotkeyActive = false
    private(set) var granted: Set<Permission> = []

    /// macOS can report permission before this process can create a key listener.
    var needsHotkeyRestart: Bool { !hotkeyActive && granted.contains(.inputMonitoring) }

    let settings: AppSettings

    @ObservationIgnored private let recorder = AudioRecorder()
    @ObservationIgnored private lazy var overlay = OverlayPanel(level: recorder.level)
    @ObservationIgnored private let transcriber: CohereTranscriber
    @ObservationIgnored private let media = MediaPause()
    @ObservationIgnored private lazy var monitor = HotkeyMonitor { [weak self] event in
        Task { @MainActor in self?.handle(event) }
    }
    /// Every engine operation runs on this chain, in the order the hotkey events arrived, so a quick
    /// stop or cancel can never overtake the load and keep-warm that its start began.
    @ObservationIgnored private var engineQueue: Task<Void, Never>?
    /// One deadline, either the recording limit or the idle model expiry. Rescheduling a native
    /// timer removes the old wake-up; cancelled Task sleeps held memory until their original due times.
    @ObservationIgnored private var deadline: ContinuousClock.Instant? {
        didSet { updateDeadline() }
    }
    @ObservationIgnored private lazy var alarm: DispatchSourceTimer = {
        let source = DispatchSource.makeTimerSource(queue: .main)
        source.setEventHandler { [weak self] in self?.updateDeadline() }
        // Dispatch uptime pauses during sleep. Recheck the continuous deadline on wake.
        NSWorkspace.shared.notificationCenter.addObserver(forName: NSWorkspace.didWakeNotification, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.updateDeadline() }
        }
        source.activate()
        return source
    }()

    private static let modelFolder = FileManager.default.homeDirectoryForCurrentUser
        .appending(path: ".cache/cohere-metal/nano-q8q4", directoryHint: .isDirectory)
    private static let log = Logger(subsystem: "dev.tinymic.TinyMic", category: "dictation")

    init(settings: AppSettings) {
        self.settings = settings
        // Cannot throw: with preload off the initializer only records the folder (the weights load on the first press).
        transcriber = try! CohereTranscriber(folder: Self.modelFolder, preload: false)
        NotificationCenter.default.addObserver(forName: NSApplication.didBecomeActiveNotification, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.refreshPermissions() }
        }
    }

    private static var hasWeights: Bool {
        ["weights.bin", "index.json"].allSatisfy {
            FileManager.default.fileExists(atPath: modelFolder.appending(path: $0).path)
        }
    }
    private static let missingModel = "Model not found in \(modelFolder.path). Export it with cohere-metal's tools/export.py."

    /// Installer only. Build the Metal pipelines in a short-lived process, before the first
    /// dictation. No audio, inference or model retained by the app that launches afterwards.
    static func prepareMetal() {
        guard hasWeights else { return }
        do { _ = try CohereTranscriber(folder: modelFolder, preload: true) }
        catch { print("Skipping Metal cache preparation: \(error.localizedDescription)") }
    }

    func start() {
        if !Self.hasWeights { error = Self.missingModel }
        refreshPermissions()
    }

    /// Re-reads the permissions (called when the app becomes active, e.g. back from System Settings)
    /// and starts listening for the hotkey once Input Monitoring is allowed.
    func refreshPermissions() {
        granted = Set(Permission.allCases.filter(\.isGranted))
        if granted.contains(.microphone) { recorder.prepareForNextStart() }
        if !hotkeyActive, granted.contains(.inputMonitoring) {
            hotkeyActive = monitor.start(key: settings.hotkey, mode: settings.hotkeyMode)
        }
    }

    /// Changing the key or mode cancels a recording in progress.
    func setHotkey(_ key: HotkeyKey, mode: HotkeyMode) {
        settings.hotkey = key
        settings.hotkeyMode = mode
        monitor.configure(key: key, mode: mode)
    }

    /// Asks for `permission` (system prompt or System Settings), then re-reads all of them.
    func request(_ permission: Permission) {
        Task {
            await permission.request()
            refreshPermissions()
        }
    }

    // MARK: Dictation

    private func handle(_ event: HotkeyEvent) {
        Self.log.debug("hotkey \(String(describing: event), privacy: .public) in \(String(describing: self.phase), privacy: .public)")
        switch (event, phase) {
        case (.start, .idle): beginRecording()
        case (.stop, .recording): finishRecording()
        case (.cancel, .recording): cancelRecording()
        default: break
        }
        // A start that began no recording (mic unavailable, previous dictation still transcribing) must not leave
        // toggle mode waiting for a stop: the next press starts again.
        if event == .start, !phase.isRecording { monitor.recordingEnded() }
    }

    private func beginRecording() {
        // A new attempt starts clean, so a failure that repeats is raised (and shown) again.
        error = nil
        guard Self.hasWeights else { error = Self.missingModel; return }
        // The cached answer keeps a live permission check (about 2 ms) out of the time before the mic opens. Only a "no"
        // is re-checked, since the user may have allowed it in System Settings without coming back to TinyMic.
        if !granted.contains(.microphone) { refreshPermissions() }
        // Never let the audio unit ask: it would block the main thread until the prompt is answered.
        guard granted.contains(.microphone) else {
            error = "Allow Microphone so TinyMic can hear you."
            request(.microphone)
            return
        }
        // Before the mic opens, so the pause lands while the audio unit starts.
        media.pause()
        let recording: Recording
        do {
            recording = try Recording(mode: settings.verbatim ? .verbatim : .clean) {
                [weak self] in self?.sectionReady($0)
            }
            try recorder.start(recording)
        } catch {
            media.resume()
            self.error = "Couldn't start the microphone: \(error)"
            return
        }
        phase = .recording(recording)
        overlay.show()
        deadline = .now + AudioRecorder.maxDuration
        enqueue { [transcriber, weak recording] in
            // Loading does not use the samples. Don't retain them across a slow load if cancelled.
            guard self.phase.holds(recording) else { return }
            do {
                try await transcriber.load() // a no-op if the previous dictation's model is still loaded
                // The recording may have ended while the model was loading.
                guard self.phase.isRecording, self.phase.holds(recording) else { return }
                // 900 ms keeps stop-to-text at ~33 ms vs ~57 ms without repeated passes. At 975 ms
                // the GPU sometimes clocked down, making the next pass more expensive than at 750 ms.
                await transcriber.startKeepingWarm(interval: .milliseconds(900))
            } catch {
                guard self.phase.holds(recording) else { return }
                if self.phase.isRecording {
                    self.monitor.recordingEnded()
                    self.recorder.stop()
                }
                self.enterIdle(keepModel: false)
                self.error = "Couldn't load the model: \(error.localizedDescription)"
                self.recorder.prepareForNextStart()
            }
        }
    }

    private func sectionReady(_ recording: Recording) {
        enqueue { [transcriber, weak recording] in
            guard let recording, self.phase.isRecording, self.phase.holds(recording) else { return }
            await recording.advance(on: transcriber)
        }
    }

    private func finishRecording() {
        guard case .recording(let recording) = phase else { return }
        let stopped = ContinuousClock.now
        deadline = nil
        recorder.stop()
        phase = .transcribing(recording)  // the recorder's level is 0 from here, so the waves settle flat
        let target = PasteTarget()
        enqueue { [transcriber] in
            // A pending load may have failed after the stop press. Don't attempt a second load.
            guard self.phase.holds(recording) else { return }
            Self.log.debug("recorded \(recording.count) samples")
            do {
                if let text = try await recording.finish(on: transcriber) {
                    self.paste(text, seconds: Double(recording.count) / 16_000, stopped: stopped, target: target)
                }
            } catch {
                self.error = "Transcription failed: \(error.localizedDescription)"
            }
            self.enterIdle()
            self.recorder.prepareForNextStart()
        }
    }

    /// Puts the text on the clipboard (so Cmd+V pastes it again later) and pastes it into the focused app.
    private func paste(_ text: String, seconds: Double, stopped: ContinuousClock.Instant, target: PasteTarget) {
        lastText = text
        lastTiming = ""
        // Trailing space so the next dictation doesn't run into this one.
        guard let copy = TextInserter.copy(text + " ") else {
            error = "Couldn't copy your text. You can copy it from Last dictation."
            return
        }
        // Cached like the microphone check; only a "no" is re-checked before the paste.
        if !granted.contains(.accessibility) { refreshPermissions() }
        if granted.contains(.accessibility) {
            switch TextInserter.paste(copy, into: target) {
            case .focusChanged:
                lastTiming = "Focus changed. Press Cmd+V to paste."
                return
            case .clipboardChanged:
                lastTiming = "Clipboard changed. Copy the text from Last dictation."
                return
            case .unavailable:
                error = "Couldn't paste automatically. Press Cmd+V to paste."
                return
            case .posted: break
            }
            let ms = Int((ContinuousClock.now - stopped) / .milliseconds(1))
            // One live check once the keys are posted (about 2 ms, off the critical path): Accessibility revoked while
            // TinyMic runs makes the paste do nothing, and the cached answer would not know.
            if Permission.accessibility.isGranted {
                lastTiming = String(format: "%.1f s of speech → pasted in %d ms", seconds, ms)
                Self.log.info("\(self.lastTiming, privacy: .public)")
                return
            }
            refreshPermissions()
        }
        error = "Allow Accessibility so TinyMic can paste. Your text is on the clipboard: press Cmd+V."
    }

    private func cancelRecording() {
        recorder.stop()
        enterIdle()
        enqueue { [transcriber] in
            await transcriber.stopKeepingWarm()
            self.recorder.prepareForNextStart()
        }
    }

    private func enterIdle(keepModel: Bool = true) {
        media.resume()
        overlay.hide()
        phase = .idle
        deadline = keepModel ? .now + .seconds(120) : nil
    }

    /// A queued event always consults the current deadline, never the one that fired.
    private func updateDeadline() {
        guard let deadline else {
            alarm.schedule(deadline: .distantFuture)
            return
        }
        let remaining = deadline - .now
        if remaining > .zero {
            alarm.schedule(deadline: .now() + remaining / .seconds(1),
                           leeway: phase.isRecording ? .nanoseconds(0) : .seconds(1))
        } else if phase.isRecording {
            monitor.recordingEnded()
            finishRecording()
        } else {
            self.deadline = nil
            enqueue { [transcriber] in await transcriber.unload() }
        }
    }

    private func enqueue(_ work: @escaping @MainActor () async -> Void) {
        let previous = engineQueue
        // Send work to the engine before AppKit lays out the new status, without bypassing earlier operations.
        engineQueue = Task.immediate {
            await previous?.value
            await work()
        }
    }
}
