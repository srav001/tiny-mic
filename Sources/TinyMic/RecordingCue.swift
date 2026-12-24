import AudioToolbox
import Foundation

/// Keep the two system sound IDs for the life of the app. Load and submit in order,
/// off the main thread so neither microphone startup nor transcription waits for audio.
enum RecordingCue {
    private static let queue = DispatchQueue(label: "tinymic.cues", qos: .userInitiated)
    private static let start = load("Start")
    private static let stop = load("Stop")

    static func play(recording: Bool) {
        queue.async {
            if let sound = recording ? start : stop {
                AudioServicesPlaySystemSound(sound)
            }
        }
    }

    private static func load(_ name: String) -> SystemSoundID? {
        guard let url = Bundle.main.url(forResource: name, withExtension: "wav") else { return nil }
        var id: SystemSoundID = 0
        return AudioServicesCreateSystemSoundID(url as CFURL, &id) == noErr ? id : nil
    }
}
