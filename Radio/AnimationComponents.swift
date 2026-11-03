import SwiftUI
#if os(macOS)
import AppKit
#endif

// MARK: - Live Indicator

/// Red "live" dot with a pulsing halo. `isActive` should track panel visibility so the
/// pulse only runs while the panel is on screen.
struct LiveIndicator: View {
    let isActive: Bool

    var body: some View {
        #if os(macOS)
        CoreAnimationLiveDot(isActive: isActive)
            .frame(width: 8, height: 8)
        #else
        SwiftUILiveDot(isActive: isActive)
        #endif
    }
}

#if os(macOS)
/// The endless pulse runs on the render server via `CABasicAnimation`, so it never wakes
/// SwiftUI's update loop. A plain `.repeatForever` SwiftUI animation here instead forces a
/// full panel + `glassEffect` display-list recommit every frame — ~20% CPU while the panel
/// is merely open.
private struct CoreAnimationLiveDot: NSViewRepresentable {
    let isActive: Bool

    func makeNSView(context: Context) -> NSView {
        let view = NSView(frame: CGRect(x: 0, y: 0, width: 8, height: 8))
        view.wantsLayer = true

        let halo = CALayer()
        halo.frame = view.bounds
        halo.cornerRadius = 4
        halo.backgroundColor = NSColor.systemRed.cgColor
        halo.opacity = 0

        let core = CALayer()
        core.frame = CGRect(x: 1.5, y: 1.5, width: 5, height: 5)
        core.cornerRadius = 2.5
        core.backgroundColor = NSColor.systemRed.cgColor

        view.layer?.addSublayer(halo)
        view.layer?.addSublayer(core)
        context.coordinator.halo = halo
        return view
    }

    func updateNSView(_ nsView: NSView, context: Context) {
        context.coordinator.setActive(isActive)
    }

    func makeCoordinator() -> Coordinator { Coordinator() }

    final class Coordinator {
        weak var halo: CALayer?

        func setActive(_ active: Bool) {
            guard let halo else { return }
            if active {
                guard halo.animation(forKey: "pulse") == nil else { return }
                let anim = CABasicAnimation(keyPath: "opacity")
                anim.fromValue = 0.35
                anim.toValue = 0.0
                anim.duration = 1.2
                anim.autoreverses = true
                anim.repeatCount = .infinity
                anim.timingFunction = CAMediaTimingFunction(name: .easeInEaseOut)
                anim.isRemovedOnCompletion = false
                halo.add(anim, forKey: "pulse")
            } else {
                halo.removeAnimation(forKey: "pulse")
                halo.opacity = 0
            }
        }
    }
}
#else
private struct SwiftUILiveDot: View {
    let isActive: Bool
    @State private var pulse = false

    var body: some View {
        ZStack {
            if isActive {
                Circle()
                    .fill(Color.red.opacity(pulse ? 0.0 : 0.35))
                    .frame(width: 8, height: 8)
                    .animation(.easeInOut(duration: 1.2).repeatForever(autoreverses: true), value: pulse)
                    .onAppear { pulse = true }
                    .onDisappear { pulse = false }
            }
            Circle()
                .fill(Color.red)
                .frame(width: 5, height: 5)
        }
    }
}
#endif

// MARK: - Waveform Animation

/// Five-bar "equaliser" shown on the artwork while a stream is playing. `isActive` should
/// track panel visibility so the bars only animate while the panel is on screen.
struct WaveformView: View {
    var isActive: Bool = true
    /// Live spectrum to draw. `nil` falls back to the decorative keyframe loop (previews, iOS).
    var levels: AudioLevels? = nil

    var body: some View {
        #if os(macOS)
        // The NSView fills this box and lays the bars out itself, so it can pick the bar
        // width for the screen's scale and snap the group to whole device pixels.
        CoreAnimationWaveform(isActive: isActive, levels: levels)
            .frame(width: WaveformMetrics.frameWidth, height: WaveformMetrics.maxBarHeight)
        #else
        SwiftUIWaveform(isActive: isActive)
        #endif
    }
}

private enum WaveformMetrics {
    /// Bar width on 2x (and denser) screens; 1x screens use `barWidth1x` instead, since a
    /// 2.5pt bar can't land on whole pixels there.
    static let barWidth: CGFloat = 2.5
    static let barWidth1x: CGFloat = 3
    static let spacing: CGFloat = 2
    static let barCount = 5
    static let maxBarHeight: CGFloat = 14
    /// Silent bars rest as dots rather than vanishing.
    static let minBarHeight: CGFloat = 2.5
    /// How far past SDR white the bars glow on EDR/XDR displays (1 = plain SDR white).
    /// SDR screens tone-map this back down to solid white.
    static let hdrHeadroom: CGFloat = 2

    /// Fully opaque white in extended linear Display P3, tagged with `hdrHeadroom` so a
    /// layer with `preferredDynamicRange = .constrainedHigh` renders it brighter than UI white.
    static let barColor: CGColor = {
        let h = hdrHeadroom
        if let space = CGColorSpace(name: CGColorSpace.extendedLinearDisplayP3),
           let color = CGColor(headroom: Float(h), colorSpace: space, red: h, green: h, blue: h, alpha: 1) {
            return color
        }
        return CGColor(gray: 1, alpha: 1)
    }()
    /// Room for the widest (1x) layout.
    static let frameWidth = groupWidth(barWidth: barWidth1x)

    static func barWidth(forScale scale: CGFloat) -> CGFloat {
        scale >= 2 ? barWidth : barWidth1x
    }

    static func groupWidth(barWidth: CGFloat) -> CGFloat {
        CGFloat(barCount) * barWidth + CGFloat(barCount - 1) * spacing
    }

    /// Two keyframes the bars ease between; every value is <= `maxBarHeight`.
    static let heights: [[CGFloat]] = [
        [4, 14, 8, 12, 5],
        [10, 6, 14, 4, 12]
    ]
}

#if os(macOS)
/// Like `CoreAnimationLiveDot`: the endless bar animation runs on the render server via
/// `CABasicAnimation`, so it never wakes SwiftUI's update loop and never forces a panel +
/// `glassEffect` display-list recommit. A `.repeatForever` SwiftUI animation here instead
/// costs ~30% CPU while the panel is open (~2% otherwise).
///
/// With `levels`, a 30 fps display link sets each bar's height straight on its layer from the
/// live spectrum — still no SwiftUI involvement — so the bars follow the music and go flat
/// on dead air.
///
/// Bars are sized via `bounds.size.height` rather than a y-scale transform so the
/// `cornerRadius` caps stay fully round at every height.
private struct CoreAnimationWaveform: NSViewRepresentable {
    let isActive: Bool
    let levels: AudioLevels?

    func makeNSView(context: Context) -> WaveformBarsView {
        let m = WaveformMetrics.self
        let view = WaveformBarsView(frame: CGRect(x: 0, y: 0, width: m.frameWidth, height: m.maxBarHeight))
        for i in 0..<m.barCount {
            let bar = CALayer()
            // Anchor at the bottom edge so changing the height grows the bar upward.
            bar.anchorPoint = CGPoint(x: 0.5, y: 0)
            bar.backgroundColor = m.barColor
            bar.preferredDynamicRange = .constrainedHigh
            // Resting height matches the animation's `fromValue`, so there's no snap on add/remove.
            bar.bounds = CGRect(x: 0, y: 0, width: m.barWidth, height: m.heights[0][i])
            view.layer?.addSublayer(bar)
            view.bars.append(bar)
        }
        context.coordinator.view = view
        view.needsLayout = true
        return view
    }

    func updateNSView(_ nsView: WaveformBarsView, context: Context) {
        context.coordinator.levels = levels
        context.coordinator.attach(to: nsView)
        context.coordinator.setActive(isActive)
    }

    static func dismantleNSView(_ nsView: WaveformBarsView, coordinator: Coordinator) {
        coordinator.invalidate()
    }

    func makeCoordinator() -> Coordinator { Coordinator() }

    final class WaveformBarsView: NSView {
        var bars: [CALayer] = []

        override init(frame: NSRect) {
            super.init(frame: frame)
            wantsLayer = true
        }

        required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

        override var isFlipped: Bool { false }

        override func viewDidChangeBackingProperties() {
            super.viewDidChangeBackingProperties()
            needsLayout = true
        }

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            needsLayout = true
        }

        override func layout() {
            super.layout()
            let m = WaveformMetrics.self
            let scale = window?.backingScaleFactor ?? NSScreen.main?.backingScaleFactor ?? 2
            let barWidth = m.barWidth(forScale: scale)
            let groupWidth = m.groupWidth(barWidth: barWidth)

            // Centre the group, then snap its left edge and baseline to whole device pixels
            // in window space (the view's own origin may sit on a fractional point).
            let ideal = CGPoint(x: (bounds.width - groupWidth) / 2,
                                y: (bounds.height - m.maxBarHeight) / 2)
            let backing = convertToBacking(ideal)
            let origin = convertFromBacking(CGPoint(x: backing.x.rounded(), y: backing.y.rounded()))

            CATransaction.begin()
            CATransaction.setDisableActions(true)
            for (i, bar) in bars.enumerated() {
                bar.contentsScale = scale
                bar.cornerRadius = barWidth / 2
                bar.bounds.size.width = barWidth
                bar.position = CGPoint(x: origin.x + CGFloat(i) * (barWidth + m.spacing) + barWidth / 2,
                                       y: origin.y)
            }
            CATransaction.commit()
        }
    }

    final class Coordinator: NSObject {
        weak var view: WaveformBarsView?
        var levels: AudioLevels?
        private var displayLink: CADisplayLink?
        /// Eased per-bar heights (0…1) so ~20 Hz analysis reads as smooth 30 fps motion.
        private var shown = [CGFloat](repeating: 0, count: WaveformMetrics.barCount)

        private var bars: [CALayer] { view?.bars ?? [] }

        func attach(to view: NSView) {
            guard displayLink == nil, levels != nil else { return }
            let link = view.displayLink(target: self, selector: #selector(tick))
            link.preferredFrameRateRange = CAFrameRateRange(minimum: 20, maximum: 30, preferred: 30)
            link.isPaused = true
            link.add(to: .main, forMode: .common)
            displayLink = link
        }

        func invalidate() {
            displayLink?.invalidate()
            displayLink = nil
        }

        @objc private func tick() {
            guard let levels else { return }
            let m = WaveformMetrics.self
            let target = levels.snapshot()
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            for (i, bar) in bars.enumerated() where i < target.count {
                shown[i] += (CGFloat(target[i]) - shown[i]) * 0.45
                bar.bounds.size.height = m.minBarHeight + (m.maxBarHeight - m.minBarHeight) * shown[i]
            }
            CATransaction.commit()
        }

        func setActive(_ active: Bool) {
            if levels != nil {
                displayLink?.isPaused = !active
                return
            }
            let m = WaveformMetrics.self
            for (i, bar) in bars.enumerated() {
                if active {
                    guard bar.animation(forKey: "eq") == nil else { continue }
                    let anim = CABasicAnimation(keyPath: "bounds.size.height")
                    anim.fromValue = m.heights[0][i]
                    anim.toValue = m.heights[1][i]
                    anim.duration = 0.45
                    anim.autoreverses = true
                    anim.repeatCount = .infinity
                    anim.timeOffset = Double(i) * 0.09
                    anim.timingFunction = CAMediaTimingFunction(name: .easeInEaseOut)
                    anim.isRemovedOnCompletion = false
                    bar.add(anim, forKey: "eq")
                } else {
                    bar.removeAnimation(forKey: "eq")
                }
            }
        }
    }
}
#else
private struct SwiftUIWaveform: View {
    let isActive: Bool
    @State private var phase = false

    var body: some View {
        HStack(spacing: WaveformMetrics.spacing) {
            ForEach(0..<WaveformMetrics.barCount, id: \.self) { i in
                Capsule()
                    .frame(
                        width: WaveformMetrics.barWidth,
                        height: phase ? WaveformMetrics.heights[1][i] : WaveformMetrics.heights[0][i]
                    )
                    .animation(
                        .easeInOut(duration: 0.45)
                            .repeatForever()
                            .delay(Double(i) * 0.09),
                        value: phase
                    )
            }
        }
        .onAppear { phase = isActive }
        .onChange(of: isActive) { phase = $0 }
    }
}
#endif
