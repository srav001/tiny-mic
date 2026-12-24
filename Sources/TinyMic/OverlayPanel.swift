import AppKit
import QuartzCore
import IOSurface
import Synchronization
import simd

/// A native Liquid Glass pill at the bottom centre of the screen under the mouse. A translucent greyscale ribbon
/// opens into rolling folds with each syllable. Higher frequencies bring out finer ripples.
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
            // Join other apps’ full-screen Spaces even when reusing a panel created on the desktop.
            collectionBehavior = [.canJoinAllApplications, .canJoinAllSpaces, .fullScreenAuxiliary,
                                  .stationary, .ignoresCycle]
            ignoresMouseEvents = true
            hidesOnDeactivate = false
            isOpaque = false
            backgroundColor = .clear
            hasShadow = false
            animationBehavior = .none

            let glass = NSGlassEffectView(frame: bounds)
            glass.style = .regular
            glass.cornerRadius = Panel.size.height / 2
            let content = NSView(frame: bounds)
            content.addSubview(waves)
            glass.contentView = content
            contentView = glass
        }

        override var canBecomeKey: Bool { false }
        override var canBecomeMain: Bool { false }

        // AppKit otherwise dulls the glass because this panel never takes focus. This undocumented
        // appearance hook is local to the overlay; the focused app keeps all keyboard input.
        @objc(_hasActiveAppearance) private func showsActiveGlass() -> Bool { true }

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

/// A slow fold opens the ribbon. Two quicker ripples bend its path and reshape individual crests.
/// The right side follows the left a little later, so syllables don't inflate the entire ribbon at once.
private struct WaveMotion {
    private var drive: Float = 0
    private(set) var volume: Float = 0
    private var tail: Float = 0
    private var brightness: Float = 0
    private var phase = SIMD3<Float>(0, 0.22, 0.58)

    mutating func update(_ rms: SIMD4<Float>, dt: Float) {
        // Map −50…−20 dB into a soft knee so quieter syllables still open the ribbon.
        let target = rms.x > AudioLevel.noiseFloor ? min(1, log10(rms.x / AudioLevel.noiseFloor) / 1.5) : 0
        if target > 0 {
            let bands = SIMD3(rms.y, rms.z, rms.w)
            let energy = bands * bands
            let tone = (0.5 * energy.y + energy.z) / max(energy.sum(), 1e-12)
            brightness += (tone - brightness) * (volume == 0 ? 1 : 1 - exp(-dt / 0.11))
        } else if volume == 0 { return }

        // Two stages ease into a syllable without a hard corner at its peak.
        let level = target * (1.80 - 0.80 * target)
        drive += (level - drive) * (1 - exp(-dt / (level > drive ? 0.030 : 0.19)))
        volume += (drive - volume) * (1 - exp(-dt / 0.048))
        tail += (volume - tail) * (1 - exp(-dt / 0.125))
        if target == 0 && max(volume, tail) < 0.012 {
            // Keep the phase through a pause rather than replaying the same first fold on every word.
            self = WaveMotion(phase: phase)
            return
        }

        // Turns per second: opening, shared bend, fine ripple. Change speed, never position.
        let speed = SIMD3<Float>(0.15, 1.02, 1.72) + volume * SIMD3(0.375, 1, 1.24)
            + brightness * SIMD3(0.10, 0.31, 0.60)
        phase += dt * speed
        phase -= floor(phase)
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
        let rise = min(volume / 0.35, 1)
        let turn = rise * rise * (3 - 2 * rise)

        // Mix spatial frequencies instead of stretching a moving sine wave mid-flight.
        let blend = 0.12 + 0.62 * brightness * brightness
        // A little over 1½ turns gives three broad openings. Advance four columns per rotation.
        let k = SIMD3<Float>(1.63, 2.03, 3.32) * Float.pi
        let step = k * (4 / span)
        let ds = sin(step), dc = cos(step)
        var (s, c) = sincos(k.x * t0 - (2 * Float.pi * phase.x))
        var (bend, bendCos) = sincos(k.y * t0 - (2 * Float.pi * phase.y))
        var (detail, detailCos) = sincos(k.z * t0 - (2 * Float.pi * phase.z))
        let lag = 0.5 * (tail - volume)
        for i in start..<end {
            let t = t0 + Float(i - start) * (4 / span)
            let t3 = t * t * t
            let taper = simd_max(1 - t3 * t, .zero)
            let envelope = volume + lag * (t + 1)
            let a = envelope * taper
            // The faces open in opposite directions but ride the same bend. Soften the crests
            // without moving the crossings, so a fold can widen as it travels.
            let roll = s + blend * (detail - s)
            let fold = roll * (1.44 - 0.44 * roll * roll)
            let lift = 1.55 * bend + 0.85 * detailCos
            let opening = 7.6 * fold
            let sway = opening + lift
            let band = 0.55 + 1.1 * fold * fold
            let center = mid + scale * a * sway
            let radius = scale * (1.6 + a * band)

            // Project each edge's antialiasing width onto the vertical axis using its slope.
            let da = (scale / span) * (lag * taper - 4 * t3 * envelope)
            let gain = a * (scale / span)
            let dRoll = (k.x * (1 - blend)) * c + (k.z * blend) * detailCos
            let dFold = dRoll * (1.44 - 1.32 * roll * roll)
            let slope = gain * (7.6 * dFold + (1.55 * k.y) * bendCos - (0.85 * k.z) * detail) + da * sway
            let edge = (2.2 * gain) * fold * dFold + da * band
            let top = slope - edge, bottom = slope + edge
            let upper = (1 + top * top).squareRoot(), lower = (1 + bottom * bottom).squareRoot()
            let topScale = 1 / upper, bottomScale = 1 / lower

            // Draw only rows touched by the front ribbon or its translucent rear fold.
            let rear = mid + scale * a * (lift - opening)
            let thickness = 0.5 + scale * (1.1 + 1.55 * a)
            let first = max(0, Int(simd_reduce_min(center - radius - 0.5 * upper).rounded(.up)))
            let last = min(height - 1, Int(simd_reduce_max(center + radius + 0.5 * lower)))
            let f = unit((1 - simd_abs(t)) / 0.53)
            let fade = 255 * f * f * (3 - 2 * f)
            let inv = 1 / radius, bias = 0.70 + (0.08 * turn) * c
            let flip = 0.5 + (turn / 0.44) * fold, tilt = (0.95 - 0.46 * a) / 0.44
            let glint = 0.62 + 0.32 * c
            (s, c) = (s * dc.x + c * ds.x, c * dc.x - s * ds.x)
            (bend, bendCos) = (bend * dc.y + bendCos * ds.y, bendCos * dc.y - bend * ds.y)
            (detail, detailCos) = (detail * dc.z + detailCos * ds.z, detailCos * dc.z - detail * ds.z)

            // Skip the transparent gap between the two folds. Composite their overlap in the front pass.
            func rearOnly(_ start: Int, _ end: Int) {
                if start >= end { return }
                var delta = Float(start) - rear
                let alpha = (0.55 * a) * fade
                for row in start..<end {
                    let back = alpha * unit(thickness - simd_abs(delta))
                    pixels[row &* pitch &+ i] = (bytes(glint * back) &* 0x010101) | (bytes(back) &<< 24)
                    delta += 1
                }
            }
            let rearFirst = max(0, Int(simd_reduce_min(rear - thickness).rounded(.up)))
            let rearEnd = min(height, Int(simd_reduce_max(rear + thickness)) + 1)
            rearOnly(rearFirst, min(first, rearEnd))
            rearOnly(max(last + 1, rearFirst), rearEnd)

            var y = Float(first) - center, rearY = Float(first) - rear
            var above = 0.5 + (radius + y) * topScale
            var below = 0.5 + (radius - y) * bottomScale
            for row in first...last {
                let front = 0.88 * unit(simd_min(above, below))
                let d = y * inv
                let face = unit(flip.addingProduct(d, -tilt))
                let lighting = simd_max(V(repeating: 1).addingProduct(d, -d), .zero).squareRoot()
                let shade = bias.addingProduct(-0.15, d).addingProduct(0.17, lighting)
                let h = simd_max(1 - simd_abs(d + 0.45), .zero)
                let graphite = (0.16 * shade).addingProduct(0.12 * h, h * h)
                let pearl = V(repeating: 0.25).addingProduct(0.75, shade)
                let mix = face * face * (3 - 2 * face)
                let light = unit(graphite.addingProduct(pearl - graphite, mix))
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
