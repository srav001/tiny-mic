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
    enum Phase { case idle, recording, transcribing }

    private(set) var phase = Phase.idle
    private(set) var lastText = ""
    /// For example "4.2 s of speech → pasted in 38 ms".
    private(set) var lastTiming = ""
    private(set) var error: String?
    private(set) var hotkeyActive = false
    private(set) var granted: Set<Permission> = []

    let settings: AppSettings

    @ObservationIgnored private let recorder = AudioRecorder()
    @ObservationIgnored private lazy var overlay = OverlayPanel(level: recorder.level)
    @ObservationIgnored private let transcriber: CohereTranscriber
    @ObservationIgnored private lazy var monitor = HotkeyMonitor { [weak self] event in
        Task { @MainActor in self?.handle(event) }
    }
    /// Every engine operation runs on this chain, in the order the hotkey events arrived, so a quick
    /// stop or cancel can never overtake the load and keep-warm that its start began.
    @ObservationIgnored private var engineQueue: Task<Void, Never>?
    /// Only one deadline can apply: the recording limit or the idle model expiry. Replacing it disarms the old one.
    @ObservationIgnored private var deadline: Task<Void, Never>? {
        didSet { oldValue?.cancel() }
    }

    private static let modelFolder = FileManager.default.homeDirectoryForCurrentUser
        .appending(path: ".cache/cohere-metal/nano-q8q4", directoryHint: .isDirectory)
    private static let minimumSamples = 16_000 * 3 / 10  // 0.3 s: shorter recordings are accidental taps
    private static let log = Logger(subsystem: "dev.tinymic.TinyMic", category: "dictation")

    init(settings: AppSettings) {
        self.settings = settings
        // Cannot throw: with preload off the initializer only records the folder (the weights load on the first press).
        transcriber = try! CohereTranscriber(folder: Self.modelFolder, preload: false)
        NotificationCenter.default.addObserver(forName: NSApplication.didBecomeActiveNotification, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.refreshPermissions() }
        }
    }

    /// A permission is missing or something failed: the window should be shown.
    var needsAttention: Bool { granted.count < Permission.allCases.count || error != nil }

    func start() {
        if !FileManager.default.fileExists(atPath: Self.modelFolder.appending(path: "weights.bin").path) {
            error = "Model not found in \(Self.modelFolder.path). Export it with cohere-metal's tools/export.py."
        }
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
    func setHotkey(_ key: HotkeyKey) {
        settings.hotkey = key
        monitor.configure(key: key, mode: settings.hotkeyMode)
    }

    /// Asks for `permission` (system prompt or System Settings), then re-reads all of them.
    func request(_ permission: Permission) {
        Task {
            await permission.request()
            refreshPermissions()
        }
    }

    func setHotkeyMode(_ mode: HotkeyMode) {
        settings.hotkeyMode = mode
        monitor.configure(key: settings.hotkey, mode: mode)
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
        if event == .start, phase != .recording { monitor.recordingEnded() }
    }

    private func beginRecording() {
        // A new attempt starts clean, so a failure that repeats is raised (and shown) again.
        error = nil
        // The cached answer keeps a live permission check (about 2 ms) out of the time before the mic opens. Only a "no"
        // is re-checked, since the user may have allowed it in System Settings without coming back to TinyMic.
        if !granted.contains(.microphone) { refreshPermissions() }
        // Never let the audio unit ask: it would block the main thread until the prompt is answered.
        guard granted.contains(.microphone) else {
            error = "Allow Microphone so TinyMic can hear you."
            request(.microphone)
            return
        }
        do {
            try recorder.start()
        } catch {
            self.error = "Couldn't start the microphone: \(error)"
            return
        }
        phase = .recording
        overlay.show()
        let limit = Task { [weak self] in
            try? await Task.sleep(for: AudioRecorder.maxDuration)
            // A sleep that ends as a stop arrives does not throw, so the cancel is checked here.
            guard !Task.isCancelled, let self else { return }
            monitor.recordingEnded()
            finishRecording()
        }
        deadline = limit
        enqueue { [transcriber] in
            do {
                try await transcriber.load() // a no-op if the previous dictation's model is still loaded
                // The recording may have ended while the model was loading.
                guard !limit.isCancelled else { return }
                // 900 ms keeps stop-to-text at ~33 ms vs ~57 ms without repeated passes. At 975 ms
                // the GPU sometimes clocked down, making the next pass more expensive than at 750 ms.
                await transcriber.startKeepingWarm(interval: .milliseconds(900))
            } catch {
                self.error = "Couldn't load the model: \(error.localizedDescription)"
            }
        }
    }

    private func finishRecording() {
        let stopped = ContinuousClock.now
        deadline = nil
        let samples = recorder.stop()
        phase = .transcribing  // the recorder's level is 0 from here, so the waves settle flat
        let mode: Engine.Mode = settings.verbatim ? .verbatim : .clean
        let language = settings.language
        enqueue { [transcriber] in
            await transcriber.stopKeepingWarm()
            if let text = await self.transcribe(samples, mode: mode, language: language) {
                self.paste(text, seconds: Double(samples.count) / 16_000, stopped: stopped)
            }
            self.enterIdle()
            self.recorder.prepareForNextStart()
        }
    }

    /// The trimmed transcript, or nil when there is nothing to paste (too short, silent, or failed).
    private func transcribe(_ samples: [Float], mode: Engine.Mode, language: String) async -> String? {
        Self.log.debug("recorded \(samples.count) samples")
        guard samples.count >= Self.minimumSamples else { return nil }
        do {
            let text = try await transcriber.transcribe(samples, mode: mode, language: language).text
                .trimmingCharacters(in: .whitespacesAndNewlines)
            Self.log.debug("transcript: \(text, privacy: .public)")
            return text.isEmpty ? nil : text
        } catch {
            self.error = "Transcription failed: \(error.localizedDescription)"
            return nil
        }
    }

    /// Puts the text on the clipboard (so Cmd+V pastes it again later) and pastes it into the focused app.
    private func paste(_ text: String, seconds: Double, stopped: ContinuousClock.Instant) {
        lastText = text
        // Trailing space so the next dictation doesn't run into this one.
        TextInserter.copy(text + " ")
        // Cached like the microphone check; only a "no" is re-checked before the paste.
        if !granted.contains(.accessibility) { refreshPermissions() }
        if granted.contains(.accessibility) {
            TextInserter.paste()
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
        _ = recorder.stop()
        enterIdle()
        enqueue { [transcriber] in
            await transcriber.stopKeepingWarm()
            self.recorder.prepareForNextStart()
        }
    }

    private func enterIdle() {
        overlay.hide()
        phase = .idle
        deadline = Task { [weak self, transcriber] in
            try? await Task.sleep(for: .seconds(120), tolerance: .seconds(1))
            guard !Task.isCancelled else { return }
            // Queue only the unload, never the sleep, so the next press can start immediately.
            self?.enqueue { await transcriber.unload() }
        }
    }

    private func enqueue(_ work: @escaping @MainActor () async -> Void) {
        let previous = engineQueue
        engineQueue = Task {
            await previous?.value
            await work()
        }
    }
}
