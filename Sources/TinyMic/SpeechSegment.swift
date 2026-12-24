/// The pinned Nano model closes a section only once *more* than 35 s are available.
/// Match CohereMetal's internal Engine.split exactly, including its first-wins Float
/// RMS comparison and exclusive last window. The rest of the recording can't affect it.
enum SpeechSegment {
    static let limit = 35 * 16_000

    static func split(_ samples: UnsafeBufferPointer<Float>) -> Int {
        let start = limit - 5 * 16_000, window = 1_600
        var cut = start, best = Float.infinity
        for i in stride(from: start, to: limit - window, by: window) {
            var energy: Float = 0
            for j in i..<(i + window) { energy += samples[j] * samples[j] }
            let rms = (energy / Float(window)).squareRoot()
            if rms < best { best = rms; cut = i }
        }
        return cut
    }
}
