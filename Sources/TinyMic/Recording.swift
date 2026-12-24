import CohereMetal
import Darwin
import Dispatch
import Foundation
import Synchronization

/// One recording, never reused. The audio callback is the only writer; it publishes a
/// growing, immutable prefix. Only the ordered engine actor reads and retires that prefix.
/// Reserving the full limit up front means even a stalled decoder can't block or lose audio.
final class Recording: @unchecked Sendable {
    static let capacity = Int(AudioRecorder.maxDuration.components.seconds) * 16_000
    private static let bytes = capacity * MemoryLayout<Float>.stride
    private static let pageMask = ~(Int(getpagesize()) - 1)
    private let samples: UnsafeMutablePointer<Float>
    private let published = Atomic<Int>(0)
    private let boundary = Atomic<Int>(SpeechSegment.limit)
    private let ready: DispatchSourceUserDataOr
    private let language: String
    private let mode: Engine.Mode
    private var consumed = 0
    private var parts: [String] = []
    private var section: [Float] = []

    init(language: String, mode: Engine.Mode, onReady: @escaping @MainActor @Sendable (Recording) -> Void) throws {
        guard let storage = mmap(nil, Self.bytes, PROT_READ | PROT_WRITE, MAP_ANON | MAP_PRIVATE, -1, 0),
              storage != MAP_FAILED else { throw POSIXError(.ENOMEM) }
        samples = storage.bindMemory(to: Float.self, capacity: Self.capacity)
        self.language = language
        self.mode = mode
        ready = DispatchSource.makeUserDataOrSource(queue: .main)
        ready.setEventHandler { [weak self] in
            if let self { MainActor.assumeIsolated { onReady(self) } }
        }
        ready.activate()
    }

    deinit {
        ready.cancel()
        munmap(samples, Self.bytes)
    }

    var count: Int { published.load(ordering: .sequentiallyConsistent) }

    // MARK: Audio callback only

    var tail: UnsafeMutableBufferPointer<Float> {
        let start = published.load(ordering: .relaxed)
        return UnsafeMutableBufferPointer(start: samples + start, count: Self.capacity - start)
    }

    func commit(_ frames: Int) {
        let start = published.load(ordering: .relaxed)
        published.store(start + frames, ordering: .sequentiallyConsistent)
        let mark = boundary.load(ordering: .sequentiallyConsistent)
        if start <= mark && start + frames > mark { ready.or(data: 1) }
    }

    // MARK: Engine actor only

    /// Decode one complete section, then give stop/cancel a chance before starting another.
    func advance(on engine: isolated CohereTranscriber) {
        guard !ready.isCancelled, count - consumed > SpeechSegment.limit else { return }
        let first = consumed * MemoryLayout<Float>.stride & Self.pageMask
        // On error stop early processing. Keep this section intact for one retry at stop.
        do { try decode(on: engine) } catch { ready.cancel(); return }
        // Only whole pages behind the reader are expendable. The next section
        // can begin on the same page as the end of the one we just decoded.
        let end = consumed * MemoryLayout<Float>.stride & Self.pageMask
        madvise(UnsafeMutableRawPointer(samples) + first, end - first, MADV_FREE_REUSABLE)

        let mark = consumed + SpeechSegment.limit
        boundary.store(mark, ordering: .sequentiallyConsistent)
        // Arm before rechecking: either the writer sees this mark or we see its publication.
        if count > mark { ready.or(data: 1) }
    }

    func finish(on engine: isolated CohereTranscriber) throws -> String? {
        engine.stopKeepingWarm()
        guard count >= 16_000 * 3 / 10 else { return nil }  // Ignore taps, not short final sections.
        while consumed < count { try decode(on: engine) }
        let separator = language == "zh" || language == "ja" ? "" : " "
        let text = parts.joined(separator: separator).trimmingCharacters(in: .whitespacesAndNewlines)
        return text.isEmpty ? nil : text
    }

    private func decode(on engine: isolated CohereTranscriber) throws {
        let input = UnsafeBufferPointer(start: samples + consumed, count: count - consumed)
        let size = input.count > SpeechSegment.limit ? SpeechSegment.split(input) : input.count
        // The engine takes an Array. Reuse one section rather than allocating a
        // new 2 MiB buffer each time. No scratch space until the first decode.
        section.removeAll(keepingCapacity: true)
        section.reserveCapacity(min(input.count, SpeechSegment.limit))
        section.append(contentsOf: input.prefix(size))
        let text = try engine.transcribe(section, mode: mode, language: language).text
        if !text.isEmpty { parts.append(text) }
        consumed += size
    }
}
