import UIKit
import SwiftUI
import QuartzCore

/// Visual theme for the 60 FPS automotive cockpit cluster.
enum CockpitStyle: String, CaseIterable, Identifiable {
    case suzukiSportOemPlus
    case minimalNocturno

    var id: String { rawValue }

    var displayName: String {
        switch self {
        case .suzukiSportOemPlus: return "SPORT OEM+"
        case .minimalNocturno: return "NOCTURNO"
        }
    }

    var shortToggleLabel: String {
        switch self {
        case .suzukiSportOemPlus: return "SPORT"
        case .minimalNocturno: return "NOCHE"
        }
    }

    var toggled: CockpitStyle {
        self == .suzukiSportOemPlus ? .minimalNocturno : .suzukiSportOemPlus
    }
}

/// Weak target proxy preventing `CADisplayLink` from strongly retaining `CockpitClusterUIView`.
private final class DisplayLinkProxy: NSObject {
    private weak var target: CockpitClusterUIView?

    init(target: CockpitClusterUIView) {
        self.target = target
        super.init()
    }

    @objc func handleTick(_ link: CADisplayLink) {
        target?.displayLinkTick(link)
    }
}

/// Cached layout geometry shared between static `CGImage` backdrop baking and 60 FPS draws.
private struct ClusterLayout {
    let size: CGSize
    let leftCenter: CGPoint
    let rightCenter: CGPoint
    let dialRadius: CGFloat
    let centerRect: CGRect
    let tileRects: [CGRect]
    let obdPillRect: CGRect
    let ledPillRect: CGRect
    let demoPillRect: CGRect
    let standbyRect: CGRect
    let rpmBarRect: CGRect
    let boostBarRect: CGRect

    static func compute(for size: CGSize) -> ClusterLayout {
        let w = max(size.width, 320.0)
        let h = max(size.height, 240.0)

        let dialRadius = min(h * 0.36, w * 0.158)
        let dialY = h * 0.535
        let leftCenter = CGPoint(x: w * 0.192, y: dialY)
        let rightCenter = CGPoint(x: w * 0.808, y: dialY)

        let bezelPad: CGFloat = 9.0
        let sideGap: CGFloat = max(12.0, w * 0.013)
        let centerLeft = leftCenter.x + dialRadius + bezelPad + sideGap
        let centerRight = rightCenter.x - dialRadius - bezelPad - sideGap
        let centerW = max(210.0, centerRight - centerLeft)
        let centerH = min(h * 0.72, dialRadius * 2.30)
        let centerY = dialY - centerH * 0.5
        let centerRect = CGRect(x: centerLeft, y: centerY, width: centerW, height: centerH)

        let pad: CGFloat = max(9.0, centerW * 0.045)
        let pillH: CGFloat = max(26.0, centerH * 0.074)
        let pillGap: CGFloat = 7.0
        let pillW = (centerW - pad * 2.0 - pillGap) * 0.5
        let obdPillRect = CGRect(x: centerRect.minX + pad, y: centerRect.minY + pad, width: pillW, height: pillH)
        let ledPillRect = CGRect(x: obdPillRect.maxX + pillGap, y: centerRect.minY + pad, width: pillW, height: pillH)
        let demoPillRect = CGRect(x: centerRect.midX - 58.0, y: centerRect.maxY - pad - 24.0, width: 116.0, height: 22.0)

        let gridTop = obdPillRect.maxY + max(10.0, centerH * 0.032)
        let gridBottom = demoPillRect.minY - max(10.0, centerH * 0.032)
        let gridH = max(170.0, gridBottom - gridTop)
        let colGap: CGFloat = max(7.0, centerW * 0.032)
        let rowGap: CGFloat = max(7.0, gridH * 0.028)
        let tileW = (centerW - pad * 2.0 - colGap) * 0.5
        let tileH = (gridH - rowGap * 3.0) * 0.25

        var tiles: [CGRect] = []
        tiles.reserveCapacity(8)
        for row in 0..<4 {
            for col in 0..<2 {
                let tx = centerRect.minX + pad + CGFloat(col) * (tileW + colGap)
                let ty = gridTop + CGFloat(row) * (tileH + rowGap)
                tiles.append(CGRect(x: tx, y: ty, width: tileW, height: tileH))
            }
        }

        let standbyW = min(w * 0.50, 460.0)
        let standbyRect = CGRect(x: (w - standbyW) * 0.5, y: 18.0, width: standbyW, height: 42.0)

        let barMarginX = max(48.0, w * 0.068)
        let rpmBarRect = CGRect(x: barMarginX, y: h * 0.088, width: w - barMarginX * 2.0, height: max(22.0, h * 0.044))

        let boostW = min(w * 0.62, 620.0)
        let boostBarRect = CGRect(x: (w - boostW) * 0.5, y: h * 0.675, width: boostW, height: max(18.0, h * 0.034))

        return ClusterLayout(
            size: CGSize(width: w, height: h),
            leftCenter: leftCenter,
            rightCenter: rightCenter,
            dialRadius: dialRadius,
            centerRect: centerRect,
            tileRects: tiles,
            obdPillRect: obdPillRect,
            ledPillRect: ledPillRect,
            demoPillRect: demoPillRect,
            standbyRect: standbyRect,
            rpmBarRect: rpmBarRect,
            boostBarRect: boostBarRect
        )
    }
}

/// Cached font set rebuilt only when `bounds.size` changes so 60 Hz drawing stays allocation-light.
private struct ClusterFonts {
    let dialTick: UIFont
    let dialSub: UIFont
    let speedHero: UIFont
    let speedUnit: UIFont
    let rpmDigital: UIFont
    let gearBadge: UIFont
    let sportBadge: UIFont
    let boostHero: UIFont
    let boostPeak: UIFont
    let tileLabel: UIFont
    let tileValue: UIFont
    let tileValueSmall: UIFont
    let pillText: UIFont
    let bannerTitle: UIFont
    let bannerSub: UIFont
    let monoTiny: UIFont
    let minimalSpeed: UIFont
    let minimalGear: UIFont
    let minimalMeta: UIFont
    let minimalMetaLabel: UIFont

    static func build(for layout: ClusterLayout) -> ClusterFonts {
        let r = layout.dialRadius
        let h = layout.size.height
        return ClusterFonts(
            dialTick: UIFont.monospacedDigitSystemFont(ofSize: max(12.0, r * 0.112), weight: .semibold),
            dialSub: UIFont.systemFont(ofSize: max(9.5, r * 0.058), weight: .semibold),
            speedHero: UIFont.monospacedDigitSystemFont(ofSize: max(36.0, r * 0.35), weight: .bold),
            speedUnit: UIFont.systemFont(ofSize: max(10.0, r * 0.068), weight: .semibold),
            rpmDigital: UIFont.monospacedDigitSystemFont(ofSize: max(12.0, r * 0.082), weight: .semibold),
            gearBadge: UIFont.systemFont(ofSize: max(18.0, r * 0.135), weight: .heavy),
            sportBadge: UIFont.systemFont(ofSize: max(9.0, r * 0.056), weight: .heavy),
            boostHero: UIFont.monospacedDigitSystemFont(ofSize: max(30.0, r * 0.275), weight: .bold),
            boostPeak: UIFont.monospacedDigitSystemFont(ofSize: max(11.0, r * 0.072), weight: .semibold),
            tileLabel: UIFont.systemFont(ofSize: max(9.5, min(11.5, h * 0.016)), weight: .semibold),
            tileValue: UIFont.monospacedDigitSystemFont(ofSize: max(17.0, min(23.0, (layout.tileRects.first?.height ?? 60.0) * 0.38)), weight: .bold),
            tileValueSmall: UIFont.monospacedDigitSystemFont(ofSize: max(13.5, min(17.5, (layout.tileRects.first?.height ?? 60.0) * 0.30)), weight: .bold),
            pillText: UIFont.monospacedSystemFont(ofSize: max(9.5, min(10.5, layout.obdPillRect.height * 0.38)), weight: .bold),
            bannerTitle: UIFont.systemFont(ofSize: 12.0, weight: .heavy),
            bannerSub: UIFont.monospacedDigitSystemFont(ofSize: 10.5, weight: .medium),
            monoTiny: UIFont.monospacedDigitSystemFont(ofSize: 10.0, weight: .medium),
            minimalSpeed: UIFont.monospacedDigitSystemFont(ofSize: max(96.0, min(176.0, h * 0.245)), weight: .bold),
            minimalGear: UIFont.systemFont(ofSize: max(34.0, min(56.0, h * 0.078)), weight: .heavy),
            minimalMeta: UIFont.monospacedDigitSystemFont(ofSize: max(18.0, min(26.0, h * 0.036)), weight: .semibold),
            minimalMetaLabel: UIFont.systemFont(ofSize: 11.0, weight: .semibold)
        )
    }
}

/// High-performance UIKit + CoreGraphics automotive cluster running at 60 FPS on iPad Air 3 (2224x1668 @ 60 Hz).
///
/// Static bezel rings, ticks, carbon texture, panel frames, and labels are pre-baked into a
/// single `CGImage` backdrop rebuilt strictly when `bounds.size`, `style`, or display scale changes.
final class CockpitClusterUIView: UIView {
    // Sweep angles (radians, UIKit coordinate space where +Y is downward)
    private let startAngle: CGFloat = 135.0 * .pi / 180.0
    private let sweepAngle: CGFloat = 270.0 * .pi / 180.0
    private let maxRpm: Double = 7000.0
    private let minBoost: Double = -1.0
    private let maxBoost: Double = 1.5
    private let minimalSegmentCount: Int = 35

    private var style: CockpitStyle = .suzukiSportOemPlus
    private var telemetry = TelemetrySnapshot()
    private var obdState: ObdConnectionState = .disconnected
    private var transportKind: ObdTransportKind = .btstack
    private var obdHz: Double = 0.0
    private var obdRttMs: Double = 0.0
    private var btstackInstalled: Bool = false

    private var accentRGB: (UInt8, UInt8, UInt8) = (225, 29, 36)
    private var haloRGB: (UInt8, UInt8, UInt8) = (162, 21, 26)
    private var isNightMode: Bool = false
    private var thermalWarning: Bool = false

    private var rpmSmoother = CriticallyDampedSmoother(initialValue: 0.0, omega: 18.0, minValue: 0.0, maxValue: 7000.0)
    private var boostSmoother = CriticallyDampedSmoother(initialValue: 0.0, omega: 20.0, minValue: -1.0, maxValue: 1.5)
    private var speedSmoother = CriticallyDampedSmoother(initialValue: 0.0, omega: 14.0, minValue: 0.0, maxValue: 260.0)
    private var peakHoldBar: Double = 0.0
    private var peakHoldTimestamp: TimeInterval = 0.0

    private var displayLink: CADisplayLink?
    private var lastFrameTimestamp: CFTimeInterval = 0.0
    private var fpsFrameCount: Int = 0
    private var fpsWindowStart: CFTimeInterval = 0.0
    private var lastReportedFps: Double = 60.0

    // Pre-baked static backdrop cache
    private var backdropImage: CGImage?
    private var backdropSize: CGSize = .zero
    private var backdropStyle: CockpitStyle = .suzukiSportOemPlus
    private var backdropScale: CGFloat = 0.0
    private var layout: ClusterLayout = ClusterLayout.compute(for: CGSize(width: 1024, height: 704))
    private var fonts: ClusterFonts = ClusterFonts.build(for: ClusterLayout.compute(for: CGSize(width: 1024, height: 704)))

    private let centerParagraph: NSParagraphStyle = {
        let p = NSMutableParagraphStyle()
        p.alignment = .center
        p.lineBreakMode = .byClipping
        return p
    }()

    private let leftParagraph: NSParagraphStyle = {
        let p = NSMutableParagraphStyle()
        p.alignment = .left
        p.lineBreakMode = .byClipping
        return p
    }()

    private let rightParagraph: NSParagraphStyle = {
        let p = NSMutableParagraphStyle()
        p.alignment = .right
        p.lineBreakMode = .byClipping
        return p
    }()

    /// Callback fired when the user double-taps the cluster to toggle visual style.
    var onStyleToggleRequested: (() -> Void)?
    /// Callback reporting measured rendering FPS once every 1.0 s.
    var onFpsSample: ((Double) -> Void)?

    // Cached static palette colors (avoid allocating UIColor repeatedly in 60 Hz draw)
    private let colorObsidian = UIColor(red: 10/255, green: 11/255, blue: 14/255, alpha: 1.0)
    private let colorPanelBg = UIColor(red: 15/255, green: 17/255, blue: 22/255, alpha: 1.0)
    private let colorTileBg = UIColor(red: 19/255, green: 21/255, blue: 27/255, alpha: 1.0)
    private let colorHairline = UIColor(red: 40/255, green: 46/255, blue: 58/255, alpha: 1.0)
    private let colorTextPrimary = UIColor(red: 238/255, green: 242/255, blue: 247/255, alpha: 1.0)
    private let colorTextMuted = UIColor(red: 122/255, green: 132/255, blue: 148/255, alpha: 1.0)
    private let colorTextDim = UIColor(red: 78/255, green: 86/255, blue: 100/255, alpha: 1.0)
    private let colorSportRed = UIColor(red: 225/255, green: 29/255, blue: 36/255, alpha: 1.0)
    private let colorAmber = UIColor(red: 245/255, green: 158/255, blue: 11/255, alpha: 1.0)
    private let colorEmerald = UIColor(red: 34/255, green: 197/255, blue: 94/255, alpha: 1.0)
    private let colorVacuumCyan = UIColor(red: 56/255, green: 189/255, blue: 248/255, alpha: 1.0)
    private let colorNightIvory = UIColor(red: 224/255, green: 212/255, blue: 204/255, alpha: 1.0)
    private let colorNightMuted = UIColor(red: 116/255, green: 92/255, blue: 88/255, alpha: 1.0)

    override init(frame: CGRect) {
        super.init(frame: frame)
        commonInit()
    }

    required init?(coder: NSCoder) {
        super.init(coder: coder)
        commonInit()
    }

    private func commonInit() {
        isOpaque = true
        clearsContextBeforeDrawing = false
        backgroundColor = .black
        contentMode = .redraw
        isMultipleTouchEnabled = false

        let doubleTap = UITapGestureRecognizer(target: self, action: #selector(handleDoubleTap))
        doubleTap.numberOfTapsRequired = 2
        addGestureRecognizer(doubleTap)
    }

    deinit {
        stopDisplayLink()
    }

    override func didMoveToWindow() {
        super.didMoveToWindow()
        if window != nil {
            ensureBackdropReady()
            startDisplayLink()
        } else {
            stopDisplayLink()
        }
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        ensureBackdropReady()
    }

    // MARK: - Public Direct Feed API (decoupled from SwiftUI diffs)

    func updateTelemetry(_ snapshot: TelemetrySnapshot) {
        let wasDemo = telemetry.isDemoMode
        telemetry = snapshot

        if let rpm = snapshot.rpm, rpm.isFinite {
            if wasDemo != snapshot.isDemoMode {
                rpmSmoother.snap(to: rpm)
            } else {
                rpmSmoother.setTarget(rpm)
            }
        } else {
            rpmSmoother.setTarget(0.0)
        }

        if let boost = snapshot.boostBar, boost.isFinite {
            if wasDemo != snapshot.isDemoMode {
                boostSmoother.snap(to: boost)
            } else {
                boostSmoother.setTarget(boost)
            }
            let now = ProcessInfo.processInfo.systemUptime
            if boost > peakHoldBar {
                peakHoldBar = boost
                peakHoldTimestamp = now
            }
        } else {
            boostSmoother.setTarget(0.0)
        }

        if snapshot.peakBoostBar > peakHoldBar {
            peakHoldBar = snapshot.peakBoostBar
            peakHoldTimestamp = ProcessInfo.processInfo.systemUptime
        } else if snapshot.peakBoostBar <= 0.001 && snapshot.boostBar == nil {
            // Session was purged or ECU entered sleep; drop stale peak hold marker cleanly.
            peakHoldBar = 0.0
        }

        if let speed = snapshot.speedKmh, speed.isFinite {
            if wasDemo != snapshot.isDemoMode {
                speedSmoother.snap(to: speed)
            } else {
                speedSmoother.setTarget(speed)
            }
        } else {
            speedSmoother.setTarget(0.0)
        }
    }

    func updateStatus(
        obdState: ObdConnectionState,
        transportKind: ObdTransportKind,
        obdHz: Double,
        obdRttMs: Double,
        btstackInstalled: Bool
    ) {
        self.obdState = obdState
        self.transportKind = transportKind
        self.obdHz = obdHz
        self.obdRttMs = obdRttMs
        self.btstackInstalled = btstackInstalled
    }

    func updateAccent(
        rgb: (UInt8, UInt8, UInt8),
        halo: (UInt8, UInt8, UInt8),
        isNightMode: Bool,
        thermalWarning: Bool
    ) {
        self.accentRGB = rgb
        self.haloRGB = halo
        self.isNightMode = isNightMode
        self.thermalWarning = thermalWarning
    }

    func resetPeakBoost() {
        peakHoldBar = max(0.0, telemetry.boostBar ?? 0.0)
        peakHoldTimestamp = ProcessInfo.processInfo.systemUptime
    }

    func setStyle(_ newStyle: CockpitStyle) {
        guard style != newStyle else { return }
        style = newStyle
        ensureBackdropReady()
        setNeedsDisplay()
    }

    func currentStyle() -> CockpitStyle {
        style
    }

    @objc private func handleDoubleTap() {
        setStyle(style.toggled)
        onStyleToggleRequested?()
    }

    // MARK: - DisplayLink Lifecycle

    private func startDisplayLink() {
        guard displayLink == nil else { return }
        let proxy = DisplayLinkProxy(target: self)
        let link = CADisplayLink(target: proxy, selector: #selector(DisplayLinkProxy.handleTick(_:)))
        link.preferredFramesPerSecond = 60
        link.add(to: .main, forMode: .common)
        lastFrameTimestamp = 0.0
        fpsFrameCount = 0
        fpsWindowStart = 0.0
        displayLink = link
    }

    private func stopDisplayLink() {
        displayLink?.invalidate()
        displayLink = nil
        lastFrameTimestamp = 0.0
    }

    fileprivate func displayLinkTick(_ link: CADisplayLink) {
        let now = link.timestamp
        if lastFrameTimestamp == 0.0 {
            lastFrameTimestamp = now
            fpsWindowStart = now
        }
        let dt = max(0.001, min(now - lastFrameTimestamp, 0.05))
        lastFrameTimestamp = now

        rpmSmoother.step(dt: dt)
        boostSmoother.step(dt: dt)
        speedSmoother.step(dt: dt)

        // Subtle peak decay only if snapshot didn't pin a higher peak (keeps peak visible ~2.8 s)
        let sysNow = ProcessInfo.processInfo.systemUptime
        if telemetry.boostBar != nil && peakHoldBar > max(telemetry.peakBoostBar, 0.02) {
            if sysNow - peakHoldTimestamp > 2.8 {
                peakHoldBar = max(telemetry.peakBoostBar, peakHoldBar - 0.12 * dt)
            }
        }

        fpsFrameCount += 1
        let elapsed = now - fpsWindowStart
        if elapsed >= 1.0 {
            let fps = Double(fpsFrameCount) / elapsed
            lastReportedFps = fps
            fpsFrameCount = 0
            fpsWindowStart = now
            onFpsSample?(fps)
        }

        setNeedsDisplay()
    }

    // MARK: - Pre-Baked Static CGImage Backdrop

    private func ensureBackdropReady() {
        let size = bounds.size
        guard size.width >= 32.0, size.height >= 32.0 else { return }
        let rawScale = window?.screen.scale ?? UIScreen.main.scale
        let scale = min(max(rawScale, 1.0), 2.0)

        if backdropImage != nil && backdropSize == size && backdropStyle == style && backdropScale == scale {
            return
        }

        layout = ClusterLayout.compute(for: size)
        fonts = ClusterFonts.build(for: layout)
        backdropSize = size
        backdropStyle = style
        backdropScale = scale

        let format = UIGraphicsImageRendererFormat()
        format.opaque = true
        format.scale = scale
        let renderer = UIGraphicsImageRenderer(size: size, format: format)

        let image = renderer.image { rendererCtx in
            let ctx = rendererCtx.cgContext
            switch style {
            case .suzukiSportOemPlus:
                bakeSuzukiSportBackdrop(in: ctx, layout: layout)
            case .minimalNocturno:
                bakeMinimalNocturnoBackdrop(in: ctx, layout: layout)
            }
        }
        backdropImage = image.cgImage
    }

    private func bakeSuzukiSportBackdrop(in ctx: CGContext, layout: ClusterLayout) {
        let rect = CGRect(origin: .zero, size: layout.size)
        ctx.setFillColor(colorObsidian.cgColor)
        ctx.fill(rect)

        // Subtle woven carbon-fiber diagonal micro-texture
        ctx.saveGState()
        let step: CGFloat = 10.0
        ctx.setLineWidth(1.0)
        ctx.setStrokeColor(UIColor(white: 1.0, alpha: 0.022).cgColor)
        var x: CGFloat = -layout.size.height
        while x < layout.size.width + layout.size.height {
            ctx.move(to: CGPoint(x: x, y: 0.0))
            ctx.addLine(to: CGPoint(x: x + layout.size.height, y: layout.size.height))
            x += step
        }
        ctx.strokePath()

        ctx.setStrokeColor(UIColor(white: 0.0, alpha: 0.25).cgColor)
        x = 0.0
        while x < layout.size.width + layout.size.height {
            ctx.move(to: CGPoint(x: x, y: 0.0))
            ctx.addLine(to: CGPoint(x: x - layout.size.height, y: layout.size.height))
            x += step
        }
        ctx.strokePath()
        ctx.restoreGState()

        // Soft radial vignette to anchor attention on the cluster
        let colorSpace = CGColorSpaceCreateDeviceRGB()
        let vignetteColors = [
            UIColor(red: 22/255, green: 26/255, blue: 34/255, alpha: 0.0).cgColor,
            UIColor(red: 0, green: 0, blue: 0, alpha: 0.56).cgColor
        ] as CFArray
        if let grad = CGGradient(colorsSpace: colorSpace, colors: vignetteColors, locations: [0.38, 1.0]) {
            let center = CGPoint(x: layout.size.width * 0.5, y: layout.size.height * 0.5)
            ctx.drawRadialGradient(
                grad,
                startCenter: center,
                startRadius: layout.size.height * 0.16,
                endCenter: center,
                endRadius: max(layout.size.width, layout.size.height) * 0.68,
                options: [.drawsAfterEndLocation]
            )
        }

        // Top & bottom subtle hairline accents
        ctx.setFillColor(UIColor(red: 225/255, green: 29/255, blue: 36/255, alpha: 0.45).cgColor)
        ctx.fill(CGRect(x: layout.size.width * 0.12, y: 2.0, width: layout.size.width * 0.76, height: 1.5))

        // Bake left Tachometer static frame
        bakeTachometerStatic(in: ctx, center: layout.leftCenter, radius: layout.dialRadius)

        // Bake right Turbo Boost static frame
        bakeBoostStatic(in: ctx, center: layout.rightCenter, radius: layout.dialRadius)

        // Bake center telemetry console chassis and 8 static tile frames
        bakeCenterConsoleStatic(in: ctx, layout: layout)

        // Ultra-subtle double-tap hint in lower-right corner
        let hintAttrs: [NSAttributedString.Key: Any] = [
            .font: UIFont.systemFont(ofSize: 9.5, weight: .medium),
            .foregroundColor: UIColor(white: 1.0, alpha: 0.22),
            .paragraphStyle: rightParagraph
        ]
        ("2× estilo" as NSString).draw(
            in: CGRect(x: layout.size.width - 90.0, y: layout.size.height - 18.0, width: 78.0, height: 14.0),
            withAttributes: hintAttrs
        )
    }

    private func bakeDialShell(in ctx: CGContext, center: CGPoint, radius: CGFloat) {
        let colorSpace = CGColorSpaceCreateDeviceRGB()

        // Outer metallic bezel
        ctx.saveGState()
        ctx.setFillColor(UIColor(red: 24/255, green: 27/255, blue: 33/255, alpha: 1.0).cgColor)
        ctx.addArc(center: center, radius: radius + 9.0, startAngle: 0, endAngle: .pi * 2.0, clockwise: false)
        ctx.fillPath()

        ctx.setLineWidth(1.5)
        ctx.setStrokeColor(UIColor(red: 66/255, green: 74/255, blue: 88/255, alpha: 0.85).cgColor)
        ctx.addArc(center: center, radius: radius + 8.5, startAngle: 0, endAngle: .pi * 2.0, clockwise: false)
        ctx.strokePath()

        // Inner dial face radial gradient
        ctx.addArc(center: center, radius: radius + 2.0, startAngle: 0, endAngle: .pi * 2.0, clockwise: false)
        ctx.clip()
        let faceColors = [
            UIColor(red: 20/255, green: 23/255, blue: 30/255, alpha: 1.0).cgColor,
            UIColor(red: 9/255, green: 10/255, blue: 13/255, alpha: 1.0).cgColor
        ] as CFArray
        if let grad = CGGradient(colorsSpace: colorSpace, colors: faceColors, locations: [0.0, 1.0]) {
            ctx.drawRadialGradient(
                grad,
                startCenter: CGPoint(x: center.x, y: center.y - radius * 0.25),
                startRadius: 6.0,
                endCenter: center,
                endRadius: radius + 4.0,
                options: [.drawsAfterEndLocation]
            )
        }
        ctx.restoreGState()

        // Subtle inner ring hairline
        ctx.setLineWidth(1.0)
        ctx.setStrokeColor(UIColor(white: 1.0, alpha: 0.08).cgColor)
        ctx.addArc(center: center, radius: radius * 0.62, startAngle: 0, endAngle: .pi * 2.0, clockwise: false)
        ctx.strokePath()

        // Base arc track
        ctx.setLineWidth(max(7.0, radius * 0.055))
        ctx.setLineCap(.butt)
        ctx.setStrokeColor(UIColor(red: 36/255, green: 40/255, blue: 50/255, alpha: 0.92).cgColor)
        ctx.addArc(
            center: center,
            radius: radius * 0.89,
            startAngle: startAngle,
            endAngle: startAngle + sweepAngle,
            clockwise: false
        )
        ctx.strokePath()
    }

    private func bakeTachometerStatic(in ctx: CGContext, center: CGPoint, radius: CGFloat) {
        bakeDialShell(in: ctx, center: center, radius: radius)

        let arcR = radius * 0.89
        let trackW = max(7.0, radius * 0.055)

        // Amber shift warning zone (5.2k - 6.0k)
        let amberStart = startAngle + sweepAngle * CGFloat(5200.0 / maxRpm)
        let redStart = startAngle + sweepAngle * CGFloat(6000.0 / maxRpm)
        let endA = startAngle + sweepAngle

        ctx.setLineWidth(trackW)
        ctx.setStrokeColor(colorAmber.withAlphaComponent(0.32).cgColor)
        ctx.addArc(center: center, radius: arcR, startAngle: amberStart, endAngle: redStart, clockwise: false)
        ctx.strokePath()

        // Redline zone (6.0k - 7.0k)
        ctx.setStrokeColor(colorSportRed.withAlphaComponent(0.82).cgColor)
        ctx.addArc(center: center, radius: arcR, startAngle: redStart, endAngle: endA, clockwise: false)
        ctx.strokePath()

        // Thin outer redline accent
        ctx.setLineWidth(2.2)
        ctx.setStrokeColor(colorSportRed.cgColor)
        ctx.addArc(center: center, radius: radius * 0.96, startAngle: redStart, endAngle: endA, clockwise: false)
        ctx.strokePath()

        // Ticks every 250 RPM (0..28)
        let totalSteps = 28
        for step in 0...totalSteps {
            let rpm = Double(step) * 250.0
            let frac = CGFloat(rpm / maxRpm)
            let ang = startAngle + sweepAngle * frac
            let isMajor = (step % 4 == 0)
            let isMid = (step % 2 == 0) && !isMajor
            let isRed = rpm >= 6000.0

            let outerR = radius * 0.935
            let innerR = isMajor ? radius * 0.805 : (isMid ? radius * 0.845 : radius * 0.87)
            ctx.setLineWidth(isMajor ? 2.6 : (isMid ? 1.5 : 1.0))
            let tickColor: UIColor = isRed
                ? colorSportRed
                : (isMajor ? colorTextPrimary : UIColor(white: 1.0, alpha: isMid ? 0.50 : 0.25))
            ctx.setStrokeColor(tickColor.cgColor)
            ctx.move(to: pointOnCircle(center: center, radius: innerR, angle: ang))
            ctx.addLine(to: pointOnCircle(center: center, radius: outerR, angle: ang))
            ctx.strokePath()

            if isMajor {
                let labelR = radius * 0.695
                let pt = pointOnCircle(center: center, radius: labelR, angle: ang)
                let labelText = "\(step / 4)" as NSString
                let attrs: [NSAttributedString.Key: Any] = [
                    .font: fonts.dialTick,
                    .foregroundColor: isRed ? colorSportRed : colorTextPrimary,
                    .paragraphStyle: centerParagraph
                ]
                let box = CGRect(x: pt.x - 16.0, y: pt.y - 11.0, width: 32.0, height: 22.0)
                labelText.draw(in: box, withAttributes: attrs)
            }
        }

        // Static captions inside dial
        let capAttrs: [NSAttributedString.Key: Any] = [
            .font: fonts.dialSub,
            .foregroundColor: colorTextMuted,
            .paragraphStyle: centerParagraph
        ]
        ("×1000 RPM" as NSString).draw(
            in: CGRect(x: center.x - radius * 0.45, y: center.y + radius * 0.77, width: radius * 0.90, height: 18.0),
            withAttributes: capAttrs
        )
        ("km/h" as NSString).draw(
            in: CGRect(x: center.x - 40.0, y: center.y + radius * 0.11, width: 80.0, height: 18.0),
            withAttributes: [
                .font: fonts.speedUnit,
                .foregroundColor: colorTextMuted,
                .paragraphStyle: centerParagraph
            ]
        )

        // Subtle recessed divider slot for TA6 gear badge
        let gearW = radius * 0.44
        let gearH = radius * 0.22
        let gearRect = CGRect(x: center.x - gearW * 0.5, y: center.y + radius * 0.28, width: gearW, height: gearH)
        let gearPath = UIBezierPath(roundedRect: gearRect, cornerRadius: 8.0)
        colorTileBg.setFill()
        gearPath.fill()
        colorHairline.setStroke()
        gearPath.lineWidth = 1.0
        gearPath.stroke()
    }

    private func bakeBoostStatic(in ctx: CGContext, center: CGPoint, radius: CGFloat) {
        bakeDialShell(in: ctx, center: center, radius: radius)

        let arcR = radius * 0.89
        let trackW = max(7.0, radius * 0.055)
        let zeroFrac = CGFloat((0.0 - minBoost) / (maxBoost - minBoost))
        let overFrac = CGFloat((1.2 - minBoost) / (maxBoost - minBoost))

        let zeroA = startAngle + sweepAngle * zeroFrac
        let overA = startAngle + sweepAngle * overFrac
        let endA = startAngle + sweepAngle

        // Subtle vacuum track tint
        ctx.setLineWidth(trackW)
        ctx.setStrokeColor(colorVacuumCyan.withAlphaComponent(0.20).cgColor)
        ctx.addArc(center: center, radius: arcR, startAngle: startAngle, endAngle: zeroA, clockwise: false)
        ctx.strokePath()

        // Overboost warning band (+1.2 to +1.5 BAR)
        ctx.setStrokeColor(colorSportRed.withAlphaComponent(0.75).cgColor)
        ctx.addArc(center: center, radius: arcR, startAngle: overA, endAngle: endA, clockwise: false)
        ctx.strokePath()

        // Minor ticks every 0.1 BAR (25 steps)
        for step in 0...25 {
            let val = minBoost + Double(step) * 0.1
            let frac = CGFloat(step) / 25.0
            let ang = startAngle + sweepAngle * frac
            let isMajor = (step % 5 == 0)
            let isZero = (step == 10)
            let isOver = val >= 1.199

            let outerR = radius * 0.935
            let innerR = isMajor ? radius * 0.805 : radius * 0.865
            ctx.setLineWidth(isZero ? 3.2 : (isMajor ? 2.4 : 1.0))
            let tickCol: UIColor
            if isZero {
                tickCol = colorTextPrimary
            } else if isOver {
                tickCol = colorSportRed
            } else if val < 0.0 {
                tickCol = colorVacuumCyan.withAlphaComponent(isMajor ? 0.85 : 0.40)
            } else {
                tickCol = isMajor ? colorTextPrimary : UIColor(white: 1.0, alpha: 0.30)
            }
            ctx.setStrokeColor(tickCol.cgColor)
            ctx.move(to: pointOnCircle(center: center, radius: innerR, angle: ang))
            ctx.addLine(to: pointOnCircle(center: center, radius: outerR, angle: ang))
            ctx.strokePath()

            if isMajor {
                let labelR = radius * 0.675
                let pt = pointOnCircle(center: center, radius: labelR, angle: ang)
                let labelStr: String
                if abs(val) < 0.01 {
                    labelStr = "0"
                } else if val > 0 {
                    labelStr = String(format: "+%.1f", val)
                } else {
                    labelStr = String(format: "%.1f", val)
                }
                let attrs: [NSAttributedString.Key: Any] = [
                    .font: UIFont.monospacedDigitSystemFont(ofSize: max(10.0, radius * 0.082), weight: .semibold),
                    .foregroundColor: isOver ? colorSportRed : (val < 0 ? colorVacuumCyan.withAlphaComponent(0.88) : colorTextPrimary),
                    .paragraphStyle: centerParagraph
                ]
                let box = CGRect(x: pt.x - 24.0, y: pt.y - 10.0, width: 48.0, height: 20.0)
                (labelStr as NSString).draw(in: box, withAttributes: attrs)
            }
        }

        // Static captions inside boost dial
        ("TURBO · BAR" as NSString).draw(
            in: CGRect(x: center.x - radius * 0.45, y: center.y + radius * 0.77, width: radius * 0.90, height: 18.0),
            withAttributes: [
                .font: fonts.dialSub,
                .foregroundColor: colorTextMuted,
                .paragraphStyle: centerParagraph
            ]
        )
        ("BOOST / VAC" as NSString).draw(
            in: CGRect(x: center.x - radius * 0.45, y: center.y - radius * 0.36, width: radius * 0.90, height: 16.0),
            withAttributes: [
                .font: fonts.dialSub,
                .foregroundColor: colorTextDim,
                .paragraphStyle: centerParagraph
            ]
        )
        ("BAR" as NSString).draw(
            in: CGRect(x: center.x - 30.0, y: center.y + radius * 0.12, width: 60.0, height: 16.0),
            withAttributes: [
                .font: fonts.speedUnit,
                .foregroundColor: colorTextMuted,
                .paragraphStyle: centerParagraph
            ]
        )
    }

    private func bakeCenterConsoleStatic(in ctx: CGContext, layout: ClusterLayout) {
        let panelPath = UIBezierPath(roundedRect: layout.centerRect, cornerRadius: 16.0)
        colorPanelBg.setFill()
        panelPath.fill()
        colorHairline.setStroke()
        panelPath.lineWidth = 1.0
        panelPath.stroke()

        let titles = ["TPS", "LOAD", "ECT", "ATF", "IAT", "VOLT", "BARO", "RAIL MPa"]
        let labelAttrs: [NSAttributedString.Key: Any] = [
            .font: fonts.tileLabel,
            .foregroundColor: colorTextMuted,
            .paragraphStyle: leftParagraph
        ]

        for (index, rect) in layout.tileRects.enumerated() where index < titles.count {
            let p = UIBezierPath(roundedRect: rect, cornerRadius: 10.0)
            colorTileBg.setFill()
            p.fill()
            UIColor(red: 34/255, green: 39/255, blue: 50/255, alpha: 1.0).setStroke()
            p.lineWidth = 1.0
            p.stroke()

            let titleRect = CGRect(x: rect.minX + 10.0, y: rect.minY + 7.0, width: rect.width - 20.0, height: 15.0)
            (titles[index] as NSString).draw(in: titleRect, withAttributes: labelAttrs)
        }
    }

    private func bakeMinimalNocturnoBackdrop(in ctx: CGContext, layout: ClusterLayout) {
        // Pure OLED-style #000000 for minimal glare at night
        ctx.setFillColor(UIColor.black.cgColor)
        ctx.fill(CGRect(origin: .zero, size: layout.size))

        // Top segmented RPM bar inactive track
        let segCount = minimalSegmentCount
        let gap: CGFloat = 5.0
        let segW = (layout.rpmBarRect.width - gap * CGFloat(segCount - 1)) / CGFloat(segCount)
        let inactiveFill = UIColor(red: 22/255, green: 18/255, blue: 20/255, alpha: 1.0)
        for i in 0..<segCount {
            let sx = layout.rpmBarRect.minX + CGFloat(i) * (segW + gap)
            let segRect = CGRect(x: sx, y: layout.rpmBarRect.minY, width: segW, height: layout.rpmBarRect.height)
            let p = UIBezierPath(roundedRect: segRect, cornerRadius: 3.0)
            inactiveFill.setFill()
            p.fill()
        }

        // Quiet 0..7 scale markers beneath RPM bar
        let scaleAttrs: [NSAttributedString.Key: Any] = [
            .font: UIFont.monospacedDigitSystemFont(ofSize: 11.0, weight: .medium),
            .foregroundColor: UIColor(red: 90/255, green: 72/255, blue: 70/255, alpha: 0.9),
            .paragraphStyle: centerParagraph
        ]
        for k in 0...7 {
            let fx = layout.rpmBarRect.minX + layout.rpmBarRect.width * CGFloat(k) / 7.0
            let col = k >= 6 ? colorSportRed.withAlphaComponent(0.75) : UIColor(red: 98/255, green: 80/255, blue: 78/255, alpha: 0.9)
            var attrs = scaleAttrs
            attrs[.foregroundColor] = col
            ("\(k)" as NSString).draw(in: CGRect(x: fx - 12.0, y: layout.rpmBarRect.maxY + 6.0, width: 24.0, height: 15.0), withAttributes: attrs)
        }

        // Horizontal boost bar track (-1.0 to +1.5 BAR)
        let bPath = UIBezierPath(roundedRect: layout.boostBarRect, cornerRadius: layout.boostBarRect.height * 0.5)
        UIColor(red: 20/255, green: 18/255, blue: 22/255, alpha: 1.0).setFill()
        bPath.fill()
        UIColor(red: 52/255, green: 44/255, blue: 44/255, alpha: 1.0).setStroke()
        bPath.lineWidth = 1.0
        bPath.stroke()

        // Zero marker tick on boost bar
        let zeroX = layout.boostBarRect.minX + layout.boostBarRect.width * CGFloat(1.0 / 2.5)
        ctx.setFillColor(UIColor(white: 1.0, alpha: 0.35).cgColor)
        ctx.fill(CGRect(x: zeroX - 1.0, y: layout.boostBarRect.minY - 5.0, width: 2.0, height: layout.boostBarRect.height + 10.0))

        let bLabelAttrs: [NSAttributedString.Key: Any] = [
            .font: UIFont.monospacedDigitSystemFont(ofSize: 10.5, weight: .medium),
            .foregroundColor: UIColor(red: 96/255, green: 82/255, blue: 80/255, alpha: 1.0),
            .paragraphStyle: centerParagraph
        ]
        ("-1.0" as NSString).draw(in: CGRect(x: layout.boostBarRect.minX - 16.0, y: layout.boostBarRect.maxY + 7.0, width: 40.0, height: 15.0), withAttributes: bLabelAttrs)
        ("0.0" as NSString).draw(in: CGRect(x: zeroX - 18.0, y: layout.boostBarRect.maxY + 7.0, width: 36.0, height: 15.0), withAttributes: bLabelAttrs)
        ("+1.5 BAR" as NSString).draw(in: CGRect(x: layout.boostBarRect.maxX - 42.0, y: layout.boostBarRect.maxY + 7.0, width: 64.0, height: 15.0), withAttributes: bLabelAttrs)

        // Quiet bottom divider hairline
        let divY = layout.size.height * 0.835
        ctx.setFillColor(UIColor(red: 42/255, green: 30/255, blue: 30/255, alpha: 0.8).cgColor)
        ctx.fill(CGRect(x: layout.size.width * 0.10, y: divY, width: layout.size.width * 0.80, height: 1.0))

        // Quiet micro labels for ECT / ATF / VOLT
        let cols: [(String, CGFloat)] = [
            ("ECT", layout.size.width * 0.25),
            ("ATF", layout.size.width * 0.50),
            ("VOLT", layout.size.width * 0.75)
        ]
        for (title, cx) in cols {
            (title as NSString).draw(
                in: CGRect(x: cx - 50.0, y: divY + 14.0, width: 100.0, height: 15.0),
                withAttributes: [
                    .font: fonts.minimalMetaLabel,
                    .foregroundColor: colorNightMuted,
                    .paragraphStyle: centerParagraph
                ]
            )
        }

        // Ultra-dim double-tap hint
        ("2× estilo" as NSString).draw(
            in: CGRect(x: layout.size.width - 90.0, y: layout.size.height - 18.0, width: 78.0, height: 14.0),
            withAttributes: [
                .font: UIFont.systemFont(ofSize: 9.5, weight: .medium),
                .foregroundColor: UIColor(white: 1.0, alpha: 0.16),
                .paragraphStyle: rightParagraph
            ]
        )
    }

    // MARK: - 60 FPS Dynamic Draw

    override func draw(_ rect: CGRect) {
        guard let ctx = UIGraphicsGetCurrentContext() else { return }
        ensureBackdropReady()

        if let bg = backdropImage {
            ctx.saveGState()
            // CoreGraphics CGContext.draw(_:in:) expects inverted Y vs UIKit top-left origin
            ctx.translateBy(x: 0.0, y: bounds.height)
            ctx.scaleBy(x: 1.0, y: -1.0)
            ctx.draw(bg, in: bounds)
            ctx.restoreGState()
        } else {
            ctx.setFillColor(UIColor.black.cgColor)
            ctx.fill(bounds)
        }

        let accentColor = UIColor(
            red: CGFloat(accentRGB.0) / 255.0,
            green: CGFloat(accentRGB.1) / 255.0,
            blue: CGFloat(accentRGB.2) / 255.0,
            alpha: 1.0
        )

        switch style {
        case .suzukiSportOemPlus:
            drawSuzukiSportDynamic(in: ctx, accent: accentColor)
        case .minimalNocturno:
            drawMinimalNocturnoDynamic(in: ctx, accent: accentColor)
        }

        if obdState == .ecuSleepStandby {
            drawStandbyBanner(in: ctx)
        }
    }

    private func drawSuzukiSportDynamic(in ctx: CGContext, accent: UIColor) {
        drawTachometerDynamic(in: ctx, accent: accent)
        drawBoostDynamic(in: ctx, accent: accent)
        drawCenterConsoleDynamic(in: ctx, accent: accent)
    }

    private func drawTachometerDynamic(in ctx: CGContext, accent: UIColor) {
        let c = layout.leftCenter
        let r = layout.dialRadius
        let arcR = r * 0.89
        let trackW = max(7.0, r * 0.055)
        let hasRpm = telemetry.rpm != nil
        let rpmVal = hasRpm ? max(0.0, min(maxRpm, rpmSmoother.value)) : 0.0
        let rpmFrac = CGFloat(rpmVal / maxRpm)

        if hasRpm && rpmVal > 40.0 {
            let activeColor: UIColor
            if thermalWarning || rpmVal >= 6000.0 {
                activeColor = colorSportRed
            } else if rpmVal >= 5200.0 {
                activeColor = colorAmber
            } else {
                activeColor = accent
            }
            let endAng = startAngle + sweepAngle * rpmFrac

            // Simulated optical glow via layered semi-transparent arcs (no slow CGShadow on A8X)
            ctx.setLineCap(.butt)
            ctx.setLineWidth(trackW + 8.0)
            ctx.setStrokeColor(activeColor.withAlphaComponent(0.18).cgColor)
            ctx.addArc(center: c, radius: arcR, startAngle: startAngle, endAngle: endAng, clockwise: false)
            ctx.strokePath()

            ctx.setLineWidth(trackW)
            ctx.setStrokeColor(activeColor.cgColor)
            ctx.addArc(center: c, radius: arcR, startAngle: startAngle, endAngle: endAng, clockwise: false)
            ctx.strokePath()
        }

        // Tapered precision needle
        let needleAngle = startAngle + sweepAngle * rpmFrac
        let needleColor: UIColor = {
            if !hasRpm { return UIColor(white: 1.0, alpha: 0.16) }
            if rpmVal >= 6000.0 || thermalWarning { return colorSportRed }
            return colorTextPrimary
        }()
        drawNeedle(in: ctx, center: c, outerRadius: r * 0.90, innerRadius: r * 0.56, angle: needleAngle, color: needleColor, tipColor: hasRpm ? accent : needleColor, width: 4.0)

        // Digital speed hero
        let speedStr: String
        if telemetry.speedKmh != nil {
            speedStr = String(format: "%.0f", max(0.0, speedSmoother.value))
        } else {
            speedStr = "--"
        }
        (speedStr as NSString).draw(
            in: CGRect(x: c.x - r * 0.54, y: c.y - r * 0.27, width: r * 1.08, height: r * 0.38),
            withAttributes: [
                .font: fonts.speedHero,
                .foregroundColor: telemetry.speedKmh == nil ? colorTextDim : colorTextPrimary,
                .paragraphStyle: centerParagraph
            ]
        )

        // Digital RPM sub-readout
        let rpmStr = hasRpm ? String(format: "%.0f RPM", rpmVal) : "-- RPM"
        (rpmStr as NSString).draw(
            in: CGRect(x: c.x - r * 0.48, y: c.y - r * 0.43, width: r * 0.96, height: 20.0),
            withAttributes: [
                .font: fonts.rpmDigital,
                .foregroundColor: hasRpm ? (rpmVal >= 6000 ? colorSportRed : colorTextMuted) : colorTextDim,
                .paragraphStyle: centerParagraph
            ]
        )

        // Bold TA6 Gear Badge (P/N, D1-D6, --)
        let gearW = r * 0.44
        let gearH = r * 0.22
        let gearRect = CGRect(x: c.x - gearW * 0.5, y: c.y + r * 0.28, width: gearW, height: gearH)
        let rawGear = telemetry.gearDisplay.trimmingCharacters(in: .whitespacesAndNewlines)
        let gearText = rawGear.isEmpty ? "--" : rawGear
        let gearColor: UIColor = (gearText == "--") ? colorTextDim : (telemetry.isSportMode ? colorSportRed : colorTextPrimary)
        if telemetry.isSportMode && gearText != "--" {
            let p = UIBezierPath(roundedRect: gearRect, cornerRadius: 8.0)
            colorSportRed.withAlphaComponent(0.18).setFill()
            p.fill()
            colorSportRed.withAlphaComponent(0.85).setStroke()
            p.lineWidth = 1.4
            p.stroke()
        }
        let gearYOffset = gearRect.minY + (gearRect.height - fonts.gearBadge.lineHeight) * 0.5
        (gearText as NSString).draw(
            in: CGRect(x: gearRect.minX, y: gearYOffset, width: gearRect.width, height: fonts.gearBadge.lineHeight),
            withAttributes: [
                .font: fonts.gearBadge,
                .foregroundColor: gearColor,
                .paragraphStyle: centerParagraph
            ]
        )

        // SPORT badge
        let sportW = r * 0.38
        let sportH = max(18.0, r * 0.105)
        let sportRect = CGRect(x: c.x - sportW * 0.5, y: gearRect.maxY + 7.0, width: sportW, height: sportH)
        let sportPath = UIBezierPath(roundedRect: sportRect, cornerRadius: sportH * 0.5)
        if telemetry.isSportMode {
            colorSportRed.setFill()
            sportPath.fill()
        } else {
            UIColor(white: 1.0, alpha: 0.04).setFill()
            sportPath.fill()
            UIColor(white: 1.0, alpha: 0.15).setStroke()
            sportPath.lineWidth = 1.0
            sportPath.stroke()
        }
        let sportY = sportRect.minY + (sportRect.height - fonts.sportBadge.lineHeight) * 0.5
        ("SPORT" as NSString).draw(
            in: CGRect(x: sportRect.minX, y: sportY, width: sportRect.width, height: fonts.sportBadge.lineHeight),
            withAttributes: [
                .font: fonts.sportBadge,
                .foregroundColor: telemetry.isSportMode ? UIColor.white : colorTextDim,
                .paragraphStyle: centerParagraph
            ]
        )
    }

    private func drawBoostDynamic(in ctx: CGContext, accent: UIColor) {
        let c = layout.rightCenter
        let r = layout.dialRadius
        let arcR = r * 0.89
        let trackW = max(7.0, r * 0.055)
        let hasBoost = telemetry.boostBar != nil
        let boostVal = hasBoost ? max(minBoost, min(maxBoost, boostSmoother.value)) : 0.0
        let zeroFrac = CGFloat((0.0 - minBoost) / (maxBoost - minBoost))
        let valFrac = CGFloat((boostVal - minBoost) / (maxBoost - minBoost))
        let zeroA = startAngle + sweepAngle * zeroFrac
        let valA = startAngle + sweepAngle * valFrac

        if hasBoost && abs(boostVal) > 0.015 {
            let activeColor: UIColor
            if boostVal >= 1.2 || thermalWarning {
                activeColor = colorSportRed
            } else if boostVal > 0.0 {
                activeColor = accent
            } else {
                activeColor = colorVacuumCyan
            }
            let arcStart = boostVal >= 0.0 ? zeroA : valA
            let arcEnd = boostVal >= 0.0 ? valA : zeroA

            ctx.setLineCap(.butt)
            ctx.setLineWidth(trackW + 8.0)
            ctx.setStrokeColor(activeColor.withAlphaComponent(0.18).cgColor)
            ctx.addArc(center: c, radius: arcR, startAngle: arcStart, endAngle: arcEnd, clockwise: false)
            ctx.strokePath()

            ctx.setLineWidth(trackW)
            ctx.setStrokeColor(activeColor.cgColor)
            ctx.addArc(center: c, radius: arcR, startAngle: arcStart, endAngle: arcEnd, clockwise: false)
            ctx.strokePath()
        }

        // Peak Hold tick mark on outer ring
        if peakHoldBar > 0.02 {
            let clampedPeak = max(0.0, min(maxBoost, peakHoldBar))
            let peakFrac = CGFloat((clampedPeak - minBoost) / (maxBoost - minBoost))
            let peakAng = startAngle + sweepAngle * peakFrac
            let pIn = pointOnCircle(center: c, radius: r * 0.78, angle: peakAng)
            let pOut = pointOnCircle(center: c, radius: r * 0.96, angle: peakAng)
            ctx.setLineWidth(3.0)
            ctx.setStrokeColor((clampedPeak >= 1.2 ? colorSportRed : colorAmber).cgColor)
            ctx.move(to: pIn)
            ctx.addLine(to: pOut)
            ctx.strokePath()
        }

        // Boost needle
        let needleCol: UIColor = hasBoost ? (boostVal >= 1.2 ? colorSportRed : colorTextPrimary) : UIColor(white: 1.0, alpha: 0.16)
        let tipCol: UIColor = hasBoost ? (boostVal >= 0.0 ? accent : colorVacuumCyan) : needleCol
        drawNeedle(in: ctx, center: c, outerRadius: r * 0.90, innerRadius: r * 0.56, angle: valA, color: needleCol, tipColor: tipCol, width: 4.0)

        // Hero numeric Boost readout
        let boostStr: String
        let boostTextCol: UIColor
        if hasBoost {
            boostStr = String(format: "%+.2f", boostVal)
            boostTextCol = boostVal >= 1.2 ? colorSportRed : (boostVal > 0.02 ? colorTextPrimary : colorVacuumCyan)
        } else {
            boostStr = "--"
            boostTextCol = colorTextDim
        }
        (boostStr as NSString).draw(
            in: CGRect(x: c.x - r * 0.56, y: c.y - r * 0.21, width: r * 1.12, height: r * 0.30),
            withAttributes: [
                .font: fonts.boostHero,
                .foregroundColor: boostTextCol,
                .paragraphStyle: centerParagraph
            ]
        )

        // Peak readout + MAP readout
        let peakStr = peakHoldBar > 0.02 ? String(format: "PICO %+.2f BAR", peakHoldBar) : "PICO --"
        (peakStr as NSString).draw(
            in: CGRect(x: c.x - r * 0.52, y: c.y + r * 0.30, width: r * 1.04, height: 20.0),
            withAttributes: [
                .font: fonts.boostPeak,
                .foregroundColor: peakHoldBar > 0.02 ? colorAmber : colorTextDim,
                .paragraphStyle: centerParagraph
            ]
        )

        let mapStr: String
        if let map = telemetry.mapKpa, map.isFinite {
            mapStr = String(format: "MAP %.0f kPa", map)
        } else {
            mapStr = "MAP --"
        }
        (mapStr as NSString).draw(
            in: CGRect(x: c.x - r * 0.48, y: c.y + r * 0.45, width: r * 0.96, height: 18.0),
            withAttributes: [
                .font: fonts.monoTiny,
                .foregroundColor: telemetry.mapKpa == nil ? colorTextDim : colorTextMuted,
                .paragraphStyle: centerParagraph
            ]
        )
    }

    private func drawCenterConsoleDynamic(in ctx: CGContext, accent: UIColor) {
        // OBD2 state & active transport / polling rate pills
        let obdColor = statusColor(for: obdState)
        drawStatusPill(
            in: ctx,
            rect: layout.obdPillRect,
            label: "OBD2 \(shortObdLabel(obdState))",
            dotColor: obdColor
        )

        let linkLabel: String
        if obdState == .streaming && obdHz > 0.2 {
            linkLabel = String(format: "%@ %.0fHz", transportKind.shortBadge, obdHz)
        } else {
            linkLabel = transportKind.shortBadge
        }
        let linkDotColor: UIColor = (transportKind == .btstack && !btstackInstalled) ? colorAmber : obdColor
        drawStatusPill(
            in: ctx,
            rect: layout.ledPillRect,
            label: linkLabel,
            dotColor: linkDotColor
        )

        // 8 Telemetry tile values (nil ALWAYS renders "--")
        let voltVal = telemetry.controlVoltageV ?? telemetry.atrvBatteryV
        let voltIsAtrv = (telemetry.controlVoltageV == nil && telemetry.atrvBatteryV != nil)

        let tileSpecs: [(value: String, color: UIColor, barFrac: Double?)] = [
            (
                telemetry.tpsPercent.map { String(format: "%.0f%%", $0) } ?? "--",
                telemetry.tpsPercent == nil ? colorTextDim : colorTextPrimary,
                telemetry.tpsPercent.map { max(0.0, min(1.0, $0 / 100.0)) }
            ),
            (
                telemetry.engineLoadPercent.map { String(format: "%.0f%%", $0) } ?? "--",
                telemetry.engineLoadPercent == nil ? colorTextDim : colorTextPrimary,
                telemetry.engineLoadPercent.map { max(0.0, min(1.0, $0 / 100.0)) }
            ),
            (
                telemetry.coolantTempC.map { String(format: "%.0f°C", $0) } ?? "--",
                tempColor(telemetry.coolantTempC, warn: 100.0, crit: 106.0),
                nil
            ),
            (
                telemetry.atfTempC.map { String(format: "%.0f°C", $0) } ?? "--",
                tempColor(telemetry.atfTempC, warn: 105.0, crit: 120.0),
                nil
            ),
            (
                telemetry.intakeAirTempC.map { String(format: "%.0f°C", $0) } ?? "--",
                telemetry.intakeAirTempC == nil ? colorTextDim : colorTextPrimary,
                nil
            ),
            (
                voltVal.map { String(format: "%.1fV", $0) + (voltIsAtrv ? "*" : "") } ?? "--",
                voltColor(voltVal),
                nil
            ),
            (
                String(format: "%.0f kPa", telemetry.baroKpa) + (telemetry.baroCalibrated ? "" : "*"),
                telemetry.baroCalibrated ? colorTextPrimary : colorTextMuted,
                nil
            ),
            (
                telemetry.fuelRailMpa.map { String(format: "%.1f", $0) } ?? "--",
                telemetry.fuelRailMpa == nil ? colorTextDim : colorTextPrimary,
                nil
            )
        ]

        for (index, rect) in layout.tileRects.enumerated() where index < tileSpecs.count {
            let spec = tileSpecs[index]
            let fontToUse = (index == 6) ? fonts.tileValueSmall : fonts.tileValue
            let textY = rect.minY + max(22.0, (rect.height - fontToUse.lineHeight) * 0.56)
            (spec.value as NSString).draw(
                in: CGRect(x: rect.minX + 10.0, y: textY, width: rect.width - 18.0, height: fontToUse.lineHeight + 2.0),
                withAttributes: [
                    .font: fontToUse,
                    .foregroundColor: spec.color,
                    .paragraphStyle: leftParagraph
                ]
            )

            // Micro bar for TPS and LOAD tiles
            if let frac = spec.barFrac {
                let barRect = CGRect(x: rect.minX + 10.0, y: rect.maxY - 8.0, width: rect.width - 20.0, height: 3.0)
                UIColor(white: 1.0, alpha: 0.08).setFill()
                ctx.fill(barRect)
                if frac > 0.005 {
                    let fillW = barRect.width * CGFloat(frac)
                    accent.withAlphaComponent(0.9).setFill()
                    ctx.fill(CGRect(x: barRect.minX, y: barRect.minY, width: fillW, height: barRect.height))
                }
            }
        }

        // Bottom row: DEMO pill or quiet OBD telemetry strip
        if telemetry.isDemoMode {
            let p = UIBezierPath(roundedRect: layout.demoPillRect, cornerRadius: 11.0)
            colorAmber.withAlphaComponent(0.22).setFill()
            p.fill()
            colorAmber.setStroke()
            p.lineWidth = 1.2
            p.stroke()

            let dy = layout.demoPillRect.minY + (layout.demoPillRect.height - fonts.pillText.lineHeight) * 0.5
            ("MODO DEMO" as NSString).draw(
                in: CGRect(x: layout.demoPillRect.minX, y: dy, width: layout.demoPillRect.width, height: fonts.pillText.lineHeight),
                withAttributes: [
                    .font: fonts.pillText,
                    .foregroundColor: colorAmber,
                    .paragraphStyle: centerParagraph
                ]
            )
        } else if telemetry.milOn || telemetry.dtcCount > 0 {
            let p = UIBezierPath(roundedRect: layout.demoPillRect, cornerRadius: 11.0)
            colorSportRed.withAlphaComponent(0.24).setFill()
            p.fill()
            colorSportRed.setStroke()
            p.lineWidth = 1.2
            p.stroke()

            let label = telemetry.dtcCount > 0 ? "MIL · \(telemetry.dtcCount) DTC" : "CHECK MIL"
            let dy = layout.demoPillRect.minY + (layout.demoPillRect.height - fonts.pillText.lineHeight) * 0.5
            (label as NSString).draw(
                in: CGRect(x: layout.demoPillRect.minX, y: dy, width: layout.demoPillRect.width, height: fonts.pillText.lineHeight),
                withAttributes: [
                    .font: fonts.pillText,
                    .foregroundColor: colorSportRed,
                    .paragraphStyle: centerParagraph
                ]
            )
        } else {
            let meta = String(format: "%.1f Hz · %.0f ms · %.0f FPS", obdHz, obdRttMs, lastReportedFps)
            (meta as NSString).draw(
                in: CGRect(x: layout.centerRect.minX + 6.0, y: layout.demoPillRect.minY + 4.0, width: layout.centerRect.width - 12.0, height: 16.0),
                withAttributes: [
                    .font: fonts.monoTiny,
                    .foregroundColor: colorTextDim,
                    .paragraphStyle: centerParagraph
                ]
            )
        }
    }

    private func drawMinimalNocturnoDynamic(in ctx: CGContext, accent: UIColor) {
        let w = layout.size.width
        let h = layout.size.height

        // Top segmented RPM bar
        let hasRpm = telemetry.rpm != nil
        let rpmVal = hasRpm ? max(0.0, min(maxRpm, rpmSmoother.value)) : 0.0
        let activeSegs = hasRpm ? Int((rpmVal / maxRpm) * Double(minimalSegmentCount) + 0.35) : 0
        let gap: CGFloat = 5.0
        let segW = (layout.rpmBarRect.width - gap * CGFloat(minimalSegmentCount - 1)) / CGFloat(minimalSegmentCount)

        for i in 0..<min(activeSegs, minimalSegmentCount) {
            let frac = Double(i + 1) / Double(minimalSegmentCount)
            let segColor: UIColor
            if frac >= 6.0 / 7.0 || thermalWarning {
                segColor = colorSportRed
            } else if frac >= 5.2 / 7.0 {
                segColor = colorAmber
            } else {
                segColor = accent.withAlphaComponent(0.88)
            }
            let sx = layout.rpmBarRect.minX + CGFloat(i) * (segW + gap)
            let segRect = CGRect(x: sx, y: layout.rpmBarRect.minY, width: segW, height: layout.rpmBarRect.height)
            let p = UIBezierPath(roundedRect: segRect, cornerRadius: 3.0)
            segColor.setFill()
            p.fill()
        }

        // Oversized center km/h + TA6 gear badge
        let speedStr = telemetry.speedKmh != nil ? String(format: "%.0f", max(0.0, speedSmoother.value)) : "--"
        let speedBoxW = w * 0.44
        let speedBoxY = h * 0.255
        let speedRect = CGRect(x: w * 0.5 - speedBoxW * 0.58, y: speedBoxY, width: speedBoxW, height: fonts.minimalSpeed.lineHeight)
        (speedStr as NSString).draw(
            in: speedRect,
            withAttributes: [
                .font: fonts.minimalSpeed,
                .foregroundColor: telemetry.speedKmh == nil ? colorNightMuted.withAlphaComponent(0.5) : colorNightIvory,
                .paragraphStyle: rightParagraph
            ]
        )

        ("km/h" as NSString).draw(
            in: CGRect(x: speedRect.maxX - 96.0, y: speedRect.maxY - 12.0, width: 96.0, height: 22.0),
            withAttributes: [
                .font: UIFont.systemFont(ofSize: 16.0, weight: .semibold),
                .foregroundColor: colorNightMuted,
                .paragraphStyle: rightParagraph
            ]
        )

        // TA6 gear badge beside oversized speed
        let rawGear = telemetry.gearDisplay.trimmingCharacters(in: .whitespacesAndNewlines)
        let gearStr = rawGear.isEmpty ? "--" : rawGear
        let gearRect = CGRect(x: speedRect.maxX + 28.0, y: speedRect.midY - 46.0, width: 122.0, height: 90.0)
        let gPath = UIBezierPath(roundedRect: gearRect, cornerRadius: 14.0)
        UIColor(red: 20/255, green: 14/255, blue: 14/255, alpha: 1.0).setFill()
        gPath.fill()
        (telemetry.isSportMode ? colorSportRed.withAlphaComponent(0.75) : UIColor(red: 76/255, green: 48/255, blue: 46/255, alpha: 0.9)).setStroke()
        gPath.lineWidth = 1.6
        gPath.stroke()

        let gy = gearRect.minY + (gearRect.height - fonts.minimalGear.lineHeight) * 0.5
        (gearStr as NSString).draw(
            in: CGRect(x: gearRect.minX, y: gy, width: gearRect.width, height: fonts.minimalGear.lineHeight),
            withAttributes: [
                .font: fonts.minimalGear,
                .foregroundColor: gearStr == "--" ? colorNightMuted : (telemetry.isSportMode ? colorSportRed : colorNightIvory),
                .paragraphStyle: centerParagraph
            ]
        )

        if telemetry.isSportMode {
            ("SPORT" as NSString).draw(
                in: CGRect(x: gearRect.minX, y: gearRect.maxY + 8.0, width: gearRect.width, height: 18.0),
                withAttributes: [
                    .font: fonts.sportBadge,
                    .foregroundColor: colorSportRed,
                    .paragraphStyle: centerParagraph
                ]
            )
        }

        // Horizontal Boost bar (-1.0 to +1.5 BAR) + Peak Hold tick
        let hasBoost = telemetry.boostBar != nil
        let boostVal = hasBoost ? max(minBoost, min(maxBoost, boostSmoother.value)) : 0.0
        let bRect = layout.boostBarRect
        let zeroX = bRect.minX + bRect.width * CGFloat(1.0 / 2.5)
        let valX = bRect.minX + bRect.width * CGFloat((boostVal - minBoost) / 2.5)

        if hasBoost && abs(boostVal) > 0.015 {
            let fillRect = boostVal >= 0.0
                ? CGRect(x: zeroX, y: bRect.minY + 2.0, width: max(2.0, valX - zeroX), height: bRect.height - 4.0)
                : CGRect(x: valX, y: bRect.minY + 2.0, width: max(2.0, zeroX - valX), height: bRect.height - 4.0)
            let barCol: UIColor = boostVal >= 1.2 ? colorSportRed : (boostVal > 0.0 ? accent.withAlphaComponent(0.9) : colorVacuumCyan.withAlphaComponent(0.65))
            let fp = UIBezierPath(roundedRect: fillRect, cornerRadius: (bRect.height - 4.0) * 0.45)
            barCol.setFill()
            fp.fill()
        }

        if peakHoldBar > 0.02 {
            let peakX = bRect.minX + bRect.width * CGFloat((min(maxBoost, peakHoldBar) - minBoost) / 2.5)
            ctx.setFillColor((peakHoldBar >= 1.2 ? colorSportRed : colorAmber).cgColor)
            ctx.fill(CGRect(x: peakX - 1.5, y: bRect.minY - 5.0, width: 3.0, height: bRect.height + 10.0))
        }

        let boostTitle = hasBoost ? String(format: "BOOST %+.2f BAR", boostVal) : "BOOST --"
        (boostTitle as NSString).draw(
            in: CGRect(x: bRect.minX, y: bRect.minY - 26.0, width: bRect.width, height: 22.0),
            withAttributes: [
                .font: UIFont.monospacedDigitSystemFont(ofSize: 15.0, weight: .semibold),
                .foregroundColor: hasBoost ? (boostVal >= 1.2 ? colorSportRed : colorNightIvory.withAlphaComponent(0.85)) : colorNightMuted,
                .paragraphStyle: centerParagraph
            ]
        )

        // Quiet ECT / ATF / VOLT bottom row
        let divY = h * 0.835
        let voltVal = telemetry.controlVoltageV ?? telemetry.atrvBatteryV
        let items: [(String, UIColor, CGFloat)] = [
            (telemetry.coolantTempC.map { String(format: "%.0f°C", $0) } ?? "--", tempColor(telemetry.coolantTempC, warn: 100, crit: 106, quietDefault: colorNightIvory.withAlphaComponent(0.82)), w * 0.25),
            (telemetry.atfTempC.map { String(format: "%.0f°C", $0) } ?? "--", tempColor(telemetry.atfTempC, warn: 105, crit: 120, quietDefault: colorNightIvory.withAlphaComponent(0.82)), w * 0.50),
            (voltVal.map { String(format: "%.1f V", $0) } ?? "--", voltColor(voltVal, quietDefault: colorNightIvory.withAlphaComponent(0.82)), w * 0.75)
        ]
        for (valStr, col, cx) in items {
            (valStr as NSString).draw(
                in: CGRect(x: cx - 72.0, y: divY + 32.0, width: 144.0, height: 32.0),
                withAttributes: [
                    .font: fonts.minimalMeta,
                    .foregroundColor: col,
                    .paragraphStyle: centerParagraph
                ]
            )
        }

        // Tiny OBD2 status dot at lower-left corner
        let obdDot = statusColor(for: obdState)
        ctx.setFillColor(obdDot.cgColor)
        ctx.fillEllipse(in: CGRect(x: 22.0, y: h - 22.0, width: 7.0, height: 7.0))
        if telemetry.isDemoMode {
            ("DEMO" as NSString).draw(
                in: CGRect(x: 48.0, y: h - 25.0, width: 48.0, height: 14.0),
                withAttributes: [
                    .font: fonts.monoTiny,
                    .foregroundColor: colorAmber,
                    .paragraphStyle: leftParagraph
                ]
            )
        }
    }

    private func drawStandbyBanner(in ctx: CGContext) {
        let r = layout.standbyRect
        let p = UIBezierPath(roundedRect: r, cornerRadius: 12.0)
        UIColor(red: 22/255, green: 18/255, blue: 12/255, alpha: 0.94).setFill()
        p.fill()
        colorAmber.withAlphaComponent(0.85).setStroke()
        p.lineWidth = 1.4
        p.stroke()

        ("STANDBY · MOTOR EN ESPERA" as NSString).draw(
            in: CGRect(x: r.minX + 12.0, y: r.minY + 6.0, width: r.width - 24.0, height: 16.0),
            withAttributes: [
                .font: fonts.bannerTitle,
                .foregroundColor: colorAmber,
                .paragraphStyle: centerParagraph
            ]
        )

        let batStr = (telemetry.atrvBatteryV ?? telemetry.controlVoltageV).map { String(format: "%.1f V", $0) } ?? "--"
        ("ECU sin ignición · Batería ATRV: \(batStr)" as NSString).draw(
            in: CGRect(x: r.minX + 12.0, y: r.minY + 23.0, width: r.width - 24.0, height: 15.0),
            withAttributes: [
                .font: fonts.bannerSub,
                .foregroundColor: colorTextPrimary.withAlphaComponent(0.88),
                .paragraphStyle: centerParagraph
            ]
        )
    }

    private func drawStatusPill(in ctx: CGContext, rect: CGRect, label: String, dotColor: UIColor) {
        let p = UIBezierPath(roundedRect: rect, cornerRadius: rect.height * 0.5)
        colorTileBg.setFill()
        p.fill()
        dotColor.withAlphaComponent(0.55).setStroke()
        p.lineWidth = 1.0
        p.stroke()

        let dotSize: CGFloat = 6.5
        let dotY = rect.midY - dotSize * 0.5
        ctx.setFillColor(dotColor.cgColor)
        ctx.fillEllipse(in: CGRect(x: rect.minX + 8.0, y: dotY, width: dotSize, height: dotSize))

        let ty = rect.minY + (rect.height - fonts.pillText.lineHeight) * 0.5
        (label as NSString).draw(
            in: CGRect(x: rect.minX + 18.0, y: ty, width: rect.width - 22.0, height: fonts.pillText.lineHeight),
            withAttributes: [
                .font: fonts.pillText,
                .foregroundColor: colorTextPrimary,
                .paragraphStyle: leftParagraph
            ]
        )
    }

    private func drawNeedle(
        in ctx: CGContext,
        center: CGPoint,
        outerRadius: CGFloat,
        innerRadius: CGFloat,
        angle: CGFloat,
        color: UIColor,
        tipColor: UIColor,
        width: CGFloat
    ) {
        let cosA = cos(angle)
        let sinA = sin(angle)
        let perpX = -sinA
        let perpY = cosA

        let pOut = CGPoint(x: center.x + cosA * outerRadius, y: center.y + sinA * outerRadius)
        let pIn = CGPoint(x: center.x + cosA * innerRadius, y: center.y + sinA * innerRadius)

        // Subtle outer halo bar behind needle tip
        ctx.setLineCap(.round)
        ctx.setLineWidth(width + 5.0)
        ctx.setStrokeColor(tipColor.withAlphaComponent(0.22).cgColor)
        ctx.move(to: pIn)
        ctx.addLine(to: pOut)
        ctx.strokePath()

        // Crisp tapered needle polygon along the dial rim (leaves center digital readout clear!)
        let halfW = width * 0.58
        let tipW = width * 0.24
        ctx.beginPath()
        ctx.move(to: CGPoint(x: pIn.x + perpX * halfW, y: pIn.y + perpY * halfW))
        ctx.addLine(to: CGPoint(x: pOut.x + perpX * tipW, y: pOut.y + perpY * tipW))
        ctx.addLine(to: CGPoint(x: pOut.x - perpX * tipW, y: pOut.y - perpY * tipW))
        ctx.addLine(to: CGPoint(x: pIn.x - perpX * halfW, y: pIn.y - perpY * halfW))
        ctx.closePath()
        ctx.setFillColor(color.cgColor)
        ctx.fillPath()
    }

    // MARK: - Helpers

    private func pointOnCircle(center: CGPoint, radius: CGFloat, angle: CGFloat) -> CGPoint {
        CGPoint(x: center.x + cos(angle) * radius, y: center.y + sin(angle) * radius)
    }

    private func tempColor(_ value: Double?, warn: Double, crit: Double, quietDefault: UIColor? = nil) -> UIColor {
        guard let v = value, v.isFinite else { return quietDefault == nil ? colorTextDim : colorNightMuted.withAlphaComponent(0.55) }
        if v >= crit { return colorSportRed }
        if v >= warn { return colorAmber }
        return quietDefault ?? colorTextPrimary
    }

    private func voltColor(_ value: Double?, quietDefault: UIColor? = nil) -> UIColor {
        guard let v = value, v.isFinite else { return quietDefault == nil ? colorTextDim : colorNightMuted.withAlphaComponent(0.55) }
        if v < 11.6 { return colorSportRed }
        if v < 12.2 { return colorAmber }
        return quietDefault ?? colorEmerald
    }

    private func statusColor(for state: ObdConnectionState) -> UIColor {
        switch state {
        case .streaming: return colorEmerald
        case .ecuSleepStandby, .initializingElm, .connecting, .reconnecting: return colorAmber
        case .error: return colorSportRed
        case .disconnected: return colorTextDim
        }
    }

    private func shortObdLabel(_ state: ObdConnectionState) -> String {
        switch state {
        case .streaming: return "LIVE"
        case .ecuSleepStandby: return "WAIT"
        case .initializingElm: return "INIT"
        case .connecting: return "CONN"
        case .reconnecting: return "RCON"
        case .error: return "ERR"
        case .disconnected: return "OFF"
        }
    }
}

/// SwiftUI wrapper hosting the decoupled 60 FPS `CockpitClusterUIView`.
struct CockpitClusterRepresentable: UIViewRepresentable {
    var telemetry: TelemetrySnapshot
    var obdState: ObdConnectionState
    var transportKind: ObdTransportKind
    var obdHz: Double
    var obdRttMs: Double
    var btstackInstalled: Bool
    var accentRGB: (UInt8, UInt8, UInt8)
    var haloRGB: (UInt8, UInt8, UInt8)
    var isNightMode: Bool
    var thermalWarning: Bool
    var style: CockpitStyle
    var onStyleToggle: () -> Void
    var onFpsSample: (Double) -> Void
    var onViewReady: ((CockpitClusterUIView) -> Void)?

    func makeUIView(context: Context) -> CockpitClusterUIView {
        let view = CockpitClusterUIView(frame: .zero)
        view.setStyle(style)
        view.onStyleToggleRequested = onStyleToggle
        view.onFpsSample = onFpsSample
        view.updateTelemetry(telemetry)
        view.updateStatus(
            obdState: obdState,
            transportKind: transportKind,
            obdHz: obdHz,
            obdRttMs: obdRttMs,
            btstackInstalled: btstackInstalled
        )
        view.updateAccent(
            rgb: accentRGB,
            halo: haloRGB,
            isNightMode: isNightMode,
            thermalWarning: thermalWarning
        )
        onViewReady?(view)
        return view
    }

    func updateUIView(_ uiView: CockpitClusterUIView, context: Context) {
        uiView.onStyleToggleRequested = onStyleToggle
        uiView.onFpsSample = onFpsSample
        uiView.setStyle(style)
        uiView.updateStatus(
            obdState: obdState,
            transportKind: transportKind,
            obdHz: obdHz,
            obdRttMs: obdRttMs,
            btstackInstalled: btstackInstalled
        )
        uiView.updateAccent(
            rgb: accentRGB,
            halo: haloRGB,
            isNightMode: isNightMode,
            thermalWarning: thermalWarning
        )
        // If not directly driven by a high-frequency sink, keep snapshot in sync.
        if onViewReady == nil {
            uiView.updateTelemetry(telemetry)
        }
    }
}
