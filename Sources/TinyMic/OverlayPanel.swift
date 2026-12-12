import AppKit
import QuartzCore
import IOSurface
import Synchronization
import simd

/// A native Liquid Glass pill at the bottom centre of the screen under the mouse. A translucent greyscale ribbon
/// rolls across the glass, rising with loudness and tightening with higher frequencies.
/// Never takes focus or activates the app, so the user's text field keeps the keyboard.
///
/// The display link pauses when the ribbon settles flat. Sound, a scale change or dismissal wakes the
/// render thread. Hiding the overlay ends the thread entirely.
@MainActor final class OverlayPanel {
    private let level: AudioLevel
    /// Created on first `show`, then reused.
    private var panel: Panel?

    init(level: AudioLevel) { self.level = level }

    func show() {
        guard let screen = NSScreen.screens.first(where: { NSMouseInRect(NSEvent.mouseLocation, $0.frame, false) })
            ?? NSScreen.main else { return }
        let panel = self.panel ?? Panel(level: level)
        self.panel = panel
        panel.present(on: screen)
    }

    func hide() {
        panel?.dismiss()
    }

    private final class Panel: NSPanel {
        static let size = NSSize(width: 168, height: 40)

        private let waves: WaveView

        init(level: AudioLevel) {
            let bounds = NSRect(origin: .zero, size: Panel.size)
            waves = WaveView(frame: bounds.insetBy(dx: 12, dy: 6), level: level)
            super.init(contentRect: bounds, styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: true)
            isFloatingPanel = true
            self.level = .statusBar
            collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary, .ignoresCycle]
            ignoresMouseEvents = true
            hidesOnDeactivate = false
            isOpaque = false
            backgroundColor = .clear
            hasShadow = false // Liquid Glass draws its own edge highlight and shadow.
            animationBehavior = .none

            let glass = NSGlassEffectView(frame: bounds)
            glass.cornerRadius = Panel.size.height / 2
            let content = NSView(frame: bounds)
            content.addSubview(waves)
            glass.contentView = content
            contentView = glass
        }

        override var canBecomeKey: Bool { false }
        override var canBecomeMain: Bool { false }

        func present(on screen: NSScreen) {
            let area = screen.visibleFrame
            setFrameOrigin(NSPoint(x: area.midX - Panel.size.width / 2, y: area.minY + 72))
            waves.renderer.start(link: waves.displayLink(target: waves.renderer, selector: #selector(Renderer.step)))
            orderFrontRegardless()
        }

        func dismiss() {
            waves.renderer.stop()
            orderOut(nil)
        }
    }
}

/// Hosts the renderer's layer and tells it the screen's scale.
private final class WaveView: NSView {
    let renderer: Renderer

    init(frame: NSRect, level: AudioLevel) {
        renderer = Renderer(level: level, size: SIMD2(Float(frame.width), Float(frame.height)))
        super.init(frame: frame)
        wantsLayer = true
    }

    @available(*, unavailable) required init?(coder: NSCoder) { fatalError() }

    override func makeBackingLayer() -> CALayer { renderer.layer }

    override func viewDidChangeBackingProperties() {
        super.viewDidChangeBackingProperties()
        renderer.setScale(Float(window?.backingScaleFactor ?? 2))
    }
}

/// Silk: loudness sets the height, relative energy in the three frequency bands sets the wavelength.
/// Integrate both phases so changes in the voice never jump the ribbon to a different position.
private struct WaveMotion {
    private(set) var volume: Float = 0
    private(set) var cycles: Float = 0
    private(set) var phase: Float = 0
    private(set) var echo: Float = 0

    mutating func update(_ rms: SIMD4<Float>, dt: Float) {
        // -50 dB (room noise) to -20 dB (loud speech). A fast attack and a slower fall between syllables.
        let target = rms.x > AudioLevel.noiseFloor ? min(1, log10(rms.x / AudioLevel.noiseFloor) / 1.5) : 0
        if target > 0 {
            let bands = SIMD3(rms.y, rms.z, rms.w)
            let energy = bands * bands
            let brightness = (0.5 * energy.y + energy.z) / max(energy.sum(), 1e-12)
            let pitch = 1.6 + 2.8 * brightness
            if volume == 0 { cycles = pitch }
            // Across half the width a change of one cycle moves crests by half a turn. Limit that
            // change to less than the forward travel, so a sudden consonant can't reverse the wave.
            let change = (pitch - cycles) * (1 - exp(-dt / 0.16))
            let limit = 1.8 * dt
            cycles += min(limit, max(-limit, change))
        } else if volume == 0 { return }
        volume += (target - volume) * (1 - exp(-dt / (target > volume ? 0.046 : 0.165)))
        if target == 0 && volume < 0.002 { self = WaveMotion(); return }
        phase += dt * (0.80 + 0.16 * cycles + 0.44 * volume)
        echo += dt * (0.62 + 0.58 * volume)
        phase -= floor(phase)
        echo -= floor(echo)
    }
}

/// All frame state belongs to one render thread. A new show waits for the previous thread to finish.
/// The main thread publishes only scale changes and dismissal via atomics.
private final class Renderer: NSObject, @unchecked Sendable {
    let layer = CALayer()
    /// Pixels per point of the view's screen. Written by the main thread, read by the render thread every frame.
    private let scale = Atomic<Float>(2)
    private let stopping = Atomic<Bool>(false)
    private let level: AudioLevel
    private let size: SIMD2<Float> // points
    /// Signalled while no render thread exists.
    private let threadEnded = DispatchSemaphore(value: 1)
    /// The render thread's run loop; written by that thread before `start` returns.
    private var runLoop: CFRunLoop?

    // Render-thread state.
    private var motion = WaveMotion()
    /// The scale the layer shows the flat line at, so silent frames need no drawing. nil while it shows the waves
    /// or nothing.
    private var flatScale: Float?
    private var lastTime: CFTimeInterval = 0
    private var targets: [IOSurface] = []
    private var current = 0

    init(level: AudioLevel, size: SIMD2<Float>) {
        self.level = level
        self.size = size
    }

    func setScale(_ value: Float) {
        if scale.exchange(value, ordering: .sequentiallyConsistent) != value { level.wake() }
    }

    /// Starts the render thread with `link` and waits (~0.1 ms) until it runs.
    func start(link: CADisplayLink) {
        threadEnded.wait()
        stopping.store(false, ordering: .sequentiallyConsistent)
        nonisolated(unsafe) let link = link
        let running = DispatchSemaphore(value: 0)
        let thread = Thread { [self] in
            runLoop = CFRunLoopGetCurrent()
            link.preferredFrameRateRange = CAFrameRateRange(minimum: 60, maximum: 60, preferred: 60)
            link.add(to: .current, forMode: .default)
            running.signal()
            while !stopping.load(ordering: .sequentiallyConsistent) {
                lastTime = CACurrentMediaTime()
                link.isPaused = false
                CFRunLoopRun() // stopped by the first flat frame or by dismissal
                if stopping.load(ordering: .sequentiallyConsistent) { break }
                link.isPaused = true
                level.waitForSound {
                    !stopping.load(ordering: .sequentiallyConsistent) && flatScale == scale.load(ordering: .sequentiallyConsistent)
                }
            }
            link.invalidate()
            motion = WaveMotion()
            let factor = scale.load(ordering: .relaxed)
            if flatScale != factor { flatScale = draw(factor) ? factor : nil }
            threadEnded.signal()
        }
        thread.name = "TinyMic overlay"
        thread.qualityOfService = .userInteractive
        thread.start()
        running.wait()
    }

    /// The thread can be running frames, between frames, or asleep waiting for speech.
    func stop() {
        stopping.store(true, ordering: .sequentiallyConsistent)
        CFRunLoopPerformBlock(runLoop, CFRunLoopMode.defaultMode.rawValue) { CFRunLoopStop(CFRunLoopGetCurrent()) }
        CFRunLoopWakeUp(runLoop)
        level.wake()
    }

    @objc func step(_ link: CADisplayLink) {
        let time = link.targetTimestamp
        motion.update(level.value, dt: Float(time - lastTime))
        lastTime = time
        let scale = scale.load(ordering: .relaxed)
        if motion.volume > 0 {
            flatScale = nil
            draw(scale)
        } else if flatScale == scale || draw(scale) {
            flatScale = scale
            CFRunLoopStop(CFRunLoopGetCurrent())
        }
    }

    /// Rotate three sRGB surfaces. Don't overwrite the last submission or one still held by WindowServer.
    /// If both spares are busy, keep the last complete frame rather than tearing or blocking the render thread.
    @discardableResult private func draw(_ scale: Float) -> Bool {
        let width = Int(size.x * scale), height = Int(size.y * scale)
        if targets.first?.width != width || targets.first?.height != height {
            let sRGB = CGColorSpace(name: CGColorSpace.sRGB)!.copyPropertyList()!
            targets = (0..<3).map { _ in
                let surface = IOSurface(properties: [.width: width, .height: height, .bytesPerElement: 4,
                                                     .pixelFormat: 0x42475241 /* BGRA */])!
                IOSurfaceSetValue(surface as IOSurfaceRef, kIOSurfaceColorSpace, sRGB)
                return surface
            }
        }
        for offset in 1..<targets.count {
            let index = (current + offset) % targets.count
            let surface = targets[index]
            guard !surface.isInUse, surface.lock(options: [], seed: nil) == KERN_SUCCESS else { continue }
            motion.paint(surface.baseAddress, width: width, height: height, bytesPerRow: surface.bytesPerRow, scale: scale)
            surface.unlock(options: [], seed: nil)
            current = index
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            layer.contents = surface
            CATransaction.commit()
            return true
        }
        return false
    }
}

private extension WaveMotion {
    /// At 288 × 56 pixels, painting four columns at a time costs less than submitting and waiting for a GPU job.
    /// Work in pixels so each edge gets a one-pixel transition at both 1× and 2×.
    func paint(_ base: UnsafeMutableRawPointer, width: Int, height: Int, bytesPerRow: Int, scale: Float) {
        typealias V = SIMD4<Float>
        typealias Pixels = SIMD4<UInt32>
        func unit(_ v: V) -> V { simd_clamp(v, .zero, V(repeating: 1)) }
        func bytes(_ values: V) -> Pixels {
            // Float spacing is one at 2²³. Adding it rounds each 0…255 channel into the low byte
            // without Swift's four scalar conversions per vector.
            unsafeBitCast(values + 0x1p23, to: Pixels.self) & 0xff
        }

        let pitch = bytesPerRow / MemoryLayout<Pixels>.stride
        let pixels = base.bindMemory(to: Pixels.self, capacity: pitch * height)
        memset(base, 0, bytesPerRow * height)

        let inset = 7 * scale, span = Float(width) * 0.5 - inset
        let mid = Float(height) * 0.5 - 0.5
        let start = Int(inset) / 4, end = (width - Int(inset) + 3) / 4
        let x = V(0.5, 1.5, 2.5, 3.5) + (Float(start * 4) - Float(width) * 0.5)
        let t0 = x / span
        let roll = min(volume / 0.35, 1)
        let turn = roll * roll * (3 - 2 * roll)

        // Start the two travelling waves at the left edge. Rotate by four pixels per step instead of
        // evaluating trigonometric functions at every column. Reset each frame so error can't accumulate.
        let k = Float.pi * cycles, delta = k * 4 / span
        var (s, c) = sincos(k * t0 - (2 * Float.pi * phase))
        var (os, oc) = sincos((0.62 * k) * t0 + (2 * Float.pi * echo))
        let ds = sin(delta), dc = cos(delta)
        let dos = sin(0.62 * delta), doc = cos(0.62 * delta)
        for i in start..<end {
            let t = t0 + Float(i - start) * (4 / span)
            let taper = simd_max(1 - t * t, .zero)
            let a = volume * taper * taper
            let sway = 5.4 * s + 0.8 * os
            let band = 4.6 * (0.2 + 0.8 * s * s)
            let center = mid + scale * a * sway
            let radius = scale * (1.6 + a * band)

            // Project each edge's antialiasing width onto the vertical axis using its slope.
            let da = (-4 * volume * scale / span) * t * taper
            let ak = a * (k * scale / span)
            let slope = ak * (5.4 * c + 0.496 * oc) + da * sway
            let edge = (7.36 * ak) * s * c + da * band
            let top = slope - edge, bottom = slope + edge
            let upper = (1 + top * top).squareRoot(), lower = (1 + bottom * bottom).squareRoot()
            let topScale = 1 / upper, bottomScale = 1 / lower

            // Draw only rows touched by the front ribbon or its translucent rear fold.
            let behind = 7.2 * (cosf(0.42) * s - sinf(0.42) * c) + 1.4 * oc
            let rear = mid - scale * a * behind
            let thickness = 0.5 + scale * (1.1 + 2.0 * a)
            let first = max(0, Int(simd_reduce_min(simd_min(center - radius - 0.5 * upper, rear - thickness)).rounded(.up)))
            let last = min(height - 1, Int(simd_reduce_max(simd_max(center + radius + 0.5 * lower, rear + thickness))))
            let f = unit((1 - simd_abs(t)) / 0.53)
            let fade = 255 * f * f * (3 - 2 * f)
            let inv = 1 / radius, bias = 0.70 + (0.08 * turn) * c
            let flip = 0.5 + (turn / 0.44) * s, tilt = (0.95 - 0.46 * a) / 0.44
            let glint = 0.62 + 0.32 * c
            (s, c) = (s * dc + c * ds, c * dc - s * ds)
            (os, oc) = (os * doc + oc * dos, oc * doc - os * dos)

            var y = Float(first) - center, rearY = Float(first) - rear
            var above = 0.5 + (radius + y) * topScale
            var below = 0.5 + (radius - y) * bottomScale
            for row in first...last {
                let front = 0.88 * unit(simd_min(above, below))
                var light = V.zero
                if simd_reduce_max(front) > 0 {
                    let d = y * inv
                    let face = unit(flip.addingProduct(d, -tilt))
                    let lighting = simd_max(V(repeating: 1).addingProduct(d, -d), .zero).squareRoot()
                    let shade = bias.addingProduct(-0.15, d).addingProduct(0.17, lighting)
                    let h = simd_max(1 - simd_abs(d + 0.45), .zero)
                    let graphite = (0.16 * shade).addingProduct(0.12 * h, h * h)
                    let pearl = V(repeating: 0.25).addingProduct(0.75, shade)
                    let mix = face * face * (3 - 2 * face)
                    light = unit(graphite.addingProduct(pearl - graphite, mix))
                }
                let back = 0.55 * a * (1 - front) * unit(thickness - simd_abs(rearY))
                let grey = (light * front).addingProduct(glint, back) * fade
                let alpha = (front + back) * fade
                pixels[row &* pitch &+ i] = (bytes(grey) &* 0x010101) | (bytes(alpha) &<< 24)
                above += topScale
                below -= bottomScale
                y += 1
                rearY += 1
            }
        }
    }
}
