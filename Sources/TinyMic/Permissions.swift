import AppKit
import AVFoundation
import CoreGraphics

/// The three permissions dictation needs.
enum Permission: CaseIterable, Hashable {
    case microphone, inputMonitoring, accessibility

    var title: String {
        switch self {
        case .microphone: "Microphone"
        case .inputMonitoring: "Input Monitoring"
        case .accessibility: "Accessibility"
        }
    }

    var purpose: String {
        switch self {
        case .microphone: "Hear what you say"
        case .inputMonitoring: "Notice when you press the hotkey"
        case .accessibility: "Paste the text into the app you're using"
        }
    }

    var isGranted: Bool {
        switch self {
        case .microphone: AVCaptureDevice.authorizationStatus(for: .audio) == .authorized
        case .inputMonitoring: CGPreflightListenEventAccess()
        case .accessibility: CGPreflightPostEventAccess()
        }
    }

    /// Shows the system prompt the first time; once macOS has asked, opens the right Privacy pane instead.
    @MainActor func request() async {
        switch self {
        case .microphone:
            if AVCaptureDevice.authorizationStatus(for: .audio) == .notDetermined {
                _ = await AVCaptureDevice.requestAccess(for: .audio)
                return
            }
        case .inputMonitoring:
            // Adds TinyMic to the list in System Settings so the user only has to switch it on.
            _ = CGRequestListenEventAccess()
        case .accessibility:
            _ = CGRequestPostEventAccess()
        }
        NSWorkspace.shared.open(settingsURL)
    }

    private var settingsURL: URL {
        let pane = switch self {
        case .microphone: "Privacy_Microphone"
        case .inputMonitoring: "Privacy_ListenEvent"
        case .accessibility: "Privacy_Accessibility"
        }
        return URL(string: "x-apple.systempreferences:com.apple.preference.security?\(pane)")!
    }
}
