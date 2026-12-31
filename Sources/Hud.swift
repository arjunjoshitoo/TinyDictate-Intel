import AppKit
import Foundation

/// Click-through recording indicator that rises from the bottom of the screen.
final class RecordingHUD {
    enum Mode { case hidden, recording, transcribing }

    private let panel: NSPanel
    private let view: HUDView
    private var mode: Mode = .hidden
    private var timer: Timer?
    private static let size = NSSize(width: HUDView.width, height: HUDView.height)
    private static let margin: CGFloat = 18   // gap above the Dock or screen edge
    private static let rise: CGFloat = 14     // slide distance of the pop-up

    init() {
        panel = NSPanel(contentRect: NSRect(origin: .zero, size: Self.size),
                        styleMask: [.borderless, .nonactivatingPanel],
                        backing: .buffered,
                        defer: false)
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.hasShadow = false
        panel.ignoresMouseEvents = true
        panel.hidesOnDeactivate = false
        panel.level = NSWindow.Level(rawValue: NSWindow.Level.statusBar.rawValue + 1)
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .ignoresCycle, .stationary]
        view = HUDView(frame: NSRect(origin: .zero, size: Self.size))
        panel.contentView = view
    }

    /// Bottom centre of the screen with the mouse, above the Dock.
    private func restingFrame() -> NSRect {
        let mouse = NSEvent.mouseLocation
        let screen = NSScreen.screens.first { NSMouseInRect(mouse, $0.frame, false) } ?? NSScreen.main ?? NSScreen.screens[0]
        let area = screen.visibleFrame
        return NSRect(x: (area.midX - Self.size.width / 2).rounded(), y: area.minY + Self.margin,
                      width: Self.size.width, height: Self.size.height)
    }

    /// Feeds the current microphone level (0...1) and mode; call from main thread.
    func update(mode: Mode, level: CGFloat) {
        let previous = self.mode
        self.mode = mode
        if mode != previous {
            timer?.invalidate()
            timer = nil
            if mode == .hidden {
                // Sink and fade, keeping the last frame visible.
                let end = panel.frame.offsetBy(dx: 0, dy: -Self.rise)
                NSAnimationContext.runAnimationGroup({ context in
                    context.duration = 0.18
                    context.timingFunction = CAMediaTimingFunction(name: .easeIn)
                    self.panel.animator().setFrame(end, display: true)
                    self.panel.animator().alphaValue = 0
                }, completionHandler: { [weak self] in
                    if self?.mode == .hidden { self?.panel.orderOut(nil) }
                })
                return
            }
            if previous == .hidden {
                // Rise into place from just below the resting position.
                let rest = restingFrame()
                panel.setFrame(rest.offsetBy(dx: 0, dy: -Self.rise), display: false)
                panel.alphaValue = 0
                panel.orderFrontRegardless()
                NSAnimationContext.runAnimationGroup { context in
                    context.duration = 0.22
                    context.timingFunction = CAMediaTimingFunction(controlPoints: 0.2, 0.9, 0.3, 1.0)
                    self.panel.animator().setFrame(rest, display: true)
                    self.panel.animator().alphaValue = 1
                }
            }
            view.reduceMotion = NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
            if mode == .recording { view.wave = VoiceWave() }
            if mode == .transcribing {
                let timer = Timer(timeInterval: 1.0 / 60, repeats: true) { [weak self] _ in
                    self?.view.advance(transcribing: true, level: 0)
                }
                RunLoop.main.add(timer, forMode: .common)
                self.timer = timer
            }
        }
        if mode != .hidden { view.advance(transcribing: mode == .transcribing, level: level) }
    }

    deinit { timer?.invalidate() }
}

/// A short history of voice energy. Sample by elapsed time so the wave moves
/// at the same speed even when the main run loop misses a frame.
struct VoiceWave {
    static let count = 9
    private var samples = [CGFloat](repeating: 0, count: count)
    private var lastTime: TimeInterval?
    private var fraction: CGFloat = 0
    private(set) var energy: CGFloat = 0
    private(set) var processing: CGFloat = 0

    mutating func advance(to time: TimeInterval, transcribing: Bool, level: CGFloat) {
        let dt = max(0, time - (lastTime ?? time - 1.0 / 60))
        lastTime = time
        if transcribing {
            processing += dt
            return
        }
        // Suppress room tone, with a fast attack and a softer decay.
        let target = min(1, max(0, (level - 0.10) / 0.78))
        energy += (target - energy) * (1 - exp(-dt / (target > energy ? 0.022 : 0.065)))
        fraction += dt / 0.026
        let steps = min(samples.count, Int(fraction))
        fraction -= floor(fraction)
        if steps > 0 {
            samples.removeFirst(steps)
            samples.append(contentsOf: repeatElement(energy, count: steps))
        }
    }

    func amplitude(at index: Int) -> CGFloat {
        let next = index == Self.count - 1 ? energy : samples[index + 1]
        return samples[index] * (1 - fraction) + next * fraction
    }
}

final class HUDView: NSView {
    var wave = VoiceWave()
    var reduceMotion = false

    static let height: CGFloat = 30
    private static let barWidth: CGFloat = 2.5
    private static let barPitch: CGFloat = 4.5
    private static let barsWidth = CGFloat(VoiceWave.count - 1) * barPitch + barWidth
    static let width = barsWidth + 26
    private static let ink = NSColor(srgbRed: 0.96, green: 0.93, blue: 0.85, alpha: 1)

    // The middle responds first. Short, unequal delays on either side
    // let each syllable travel outwards without a synthetic oscillation.
    private let delays = [7, 5, 3, 1, 0, 2, 4, 6, 8]
    private let peaks: [CGFloat] = [9, 13, 16, 19, 20, 18, 15, 12, 8]

    func advance(transcribing: Bool, level: CGFloat) {
        wave.advance(to: ProcessInfo.processInfo.systemUptime, transcribing: transcribing, level: level)
        needsDisplay = true
    }

    override func draw(_ dirtyRect: NSRect) {
        NSColor.black.setFill()
        NSBezierPath(roundedRect: bounds, xRadius: bounds.height / 2, yRadius: bounds.height / 2).fill()

        let t = min(1, wave.processing / 0.2)
        let blend = reduceMotion && wave.processing > 0 ? 1 : t * t * (3 - 2 * t)
        let rest = Self.barWidth + 1.5
        Self.ink.setFill()
        for i in 0..<VoiceWave.count {
            let offset = CGFloat(i) - CGFloat(VoiceWave.count - 1) / 2
            let amplitude = reduceMotion ? wave.energy : wave.amplitude(at: VoiceWave.count - 1 - delays[i])
            let speaking = rest + amplitude * (peaks[i] - rest)
            // While transcribing, a low wave travels across the bars.
            let pulse = reduceMotion ? 0.5 : 0.5 + 0.5 * sin(wave.processing * 7 - offset * 0.8)
            let thinking = rest + pulse * 6
            let height = speaking * (1 - blend) + thinking * blend
            let x = bounds.midX + offset * Self.barPitch
            let bar = NSRect(x: x - Self.barWidth / 2, y: bounds.midY - height / 2, width: Self.barWidth, height: height)
            NSBezierPath(roundedRect: bar, xRadius: Self.barWidth / 2, yRadius: Self.barWidth / 2).fill()
        }
    }
}
