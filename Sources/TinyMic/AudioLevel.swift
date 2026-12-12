import Dispatch
import Synchronization

/// The microphone's loudness, written by the audio thread once per slice and read by the overlay once per frame:
/// linear RMS in [0, 1] overall (x), below ~300 Hz (y: the voice's fundamental, hums), ~300 Hz to 2 kHz (z: vowels)
/// and above ~2 kHz (w: sibilants and consonants). All 0 when not recording.
/// Lock-free: the four levels are packed as Float16 into one atomic word, so a reader always sees one slice's values.
final class AudioLevel: Sendable {
    static let noiseFloor: Float = 0.00316227766 // −50 dB
    private let bits = Atomic<UInt64>(0)
    private let waiting = Atomic<Bool>(false)
    private let ready = DispatchSemaphore(value: 0)

    var value: SIMD4<Float> { SIMD4(unsafeBitCast(bits.load(ordering: .sequentiallyConsistent), to: SIMD4<Float16>.self)) }

    func store(_ levels: SIMD4<Float>) {
        let packed = SIMD4<Float16>(levels)
        bits.store(unsafeBitCast(packed, to: UInt64.self), ordering: .sequentiallyConsistent)
        if Float(packed.x) > Self.noiseFloor { wake() }
    }

    /// Render thread only. Arm before rechecking both producers so neither speech nor a window change
    /// can be lost between the check and the wait. Only the first wake per wait signals the semaphore.
    func waitForSound(while unchanged: () -> Bool) {
        waiting.store(true, ordering: .sequentiallyConsistent)
        if value.x > Self.noiseFloor || !unchanged() { wake() }
        ready.wait()
    }

    func wake() {
        if waiting.load(ordering: .sequentiallyConsistent), waiting.exchange(false, ordering: .sequentiallyConsistent) {
            ready.signal()
        }
    }
}
