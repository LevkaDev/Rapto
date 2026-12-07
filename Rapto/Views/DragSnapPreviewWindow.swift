//
//  DragSnapPreviewWindow.swift
//  Rapto
//
//  Theme-aware preview overlay, shared hint pill, and layout zone tiles for Drag to Snap
//  and WindowSwapService (macOS Liquid Glass and Neumorphic).
//

import Foundation
import AppKit
import QuartzCore
import SwiftUI

// MARK: - Spring Physics

/// Damped spring stepped by the display link so zone transitions can redirect mid-flight.
nonisolated struct DragSnapSpring: Equatable, Sendable {
    var value: CGFloat
    var target: CGFloat
    var velocity: CGFloat = 0
    var stiffness: CGFloat
    var damping: CGFloat
    var settleEpsilon: CGFloat

    init(
        _ value: CGFloat,
        stiffness: CGFloat = 440,
        damping: CGFloat = 37,
        settleEpsilon: CGFloat = 0.25
    ) {
        self.value = value
        self.target = value
        self.stiffness = stiffness
        self.damping = damping
        self.settleEpsilon = settleEpsilon
    }

    var isSettled: Bool {
        abs(value - target) <= settleEpsilon && abs(velocity) <= settleEpsilon * 10
    }

    mutating func step(_ dt: TimeInterval) {
        var remaining = min(max(dt, 0), 0.05)
        while remaining > 0 {
            let h = CGFloat(min(remaining, 1.0 / 240.0))
            velocity += (-stiffness * (value - target) - damping * velocity) * h
            value += velocity * h
            remaining -= TimeInterval(h)
        }
        if isSettled {
            value = target
            velocity = 0
        }
    }

    mutating func jump(to newValue: CGFloat) {
        value = newValue
        target = newValue
        velocity = 0
    }
}

/// Pure geometry and sizing helpers for drag previews, kept `nonisolated` for unit testing.
nonisolated enum DragSnapPreviewGeometry {
    static let defaultCornerRadius: CGFloat = 18
    static let minWidthForHint: CGFloat = 160
    static let minHeightForHint: CGFloat = 76
    static let minWidthForHintDetail: CGFloat = 250
    static let minHeightForHintDetail: CGFloat = 112

    /// Chooses the opening frame (in screen-local coordinates) for a newly appearing preview.
    /// Starts from `startLocalFrame` when it lies on the same display, blending closer if far away
    /// so the zone unfolds cleanly into view rather than racing across an ultrawide display.
    static func initialLocalFrame(
        targetLocalFrame: CGRect,
        startLocalFrame: CGRect?,
        screenBounds: CGRect,
        reduceMotion: Bool
    ) -> CGRect {
        guard !reduceMotion else { return targetLocalFrame }

        if let start = startLocalFrame, screenBounds.intersects(start) {
            let distance = hypot(start.midX - targetLocalFrame.midX, start.midY - targetLocalFrame.midY)
            if distance <= 520 {
                return start
            }
            let blend: CGFloat = 0.42
            return CGRect(
                x: start.origin.x + (targetLocalFrame.origin.x - start.origin.x) * blend,
                y: start.origin.y + (targetLocalFrame.origin.y - start.origin.y) * blend,
                width: start.width + (targetLocalFrame.width - start.width) * blend,
                height: start.height + (targetLocalFrame.height - start.height) * blend
            )
        }

        let insetX = min(16, targetLocalFrame.width * 0.06)
        let insetY = min(16, targetLocalFrame.height * 0.06)
        return targetLocalFrame.insetBy(dx: insetX, dy: insetY)
    }

    static func clampedCornerRadius(for size: CGSize, base: CGFloat = defaultCornerRadius) -> CGFloat {
        let limit = max(0, min(size.width, size.height) / 4)
        return min(base, limit)
    }

    enum HintDisplayMode: Equatable, Sendable {
        case hidden
        case titleOnly
        case titleAndDetail
    }

    static func hintDisplayMode(for zoneSize: CGSize, hasDetail: Bool) -> HintDisplayMode {
        guard zoneSize.width >= minWidthForHint, zoneSize.height >= minHeightForHint else {
            return .hidden
        }
        if hasDetail && zoneSize.width >= minWidthForHintDetail && zoneSize.height >= minHeightForHintDetail {
            return .titleAndDetail
        }
        return .titleOnly
    }
}

// MARK: - Display Link Proxy

/// Weak-referencing target so `CADisplayLink` never retains its owner.
@MainActor
final class DisplayLinkProxy: NSObject {
    private let onTick: (CADisplayLink) -> Void

    init(onTick: @escaping (CADisplayLink) -> Void) {
        self.onTick = onTick
        super.init()
    }

    @objc func tick(_ link: CADisplayLink) {
        onTick(link)
    }
}

// MARK: - Drag Snap Preview Window

@MainActor
class DragSnapPreviewWindow {

    private var window: NSWindow?
    private let overlayView = LiquidGlassPreviewOverlayView()
    private var isVisible: Bool = false
    private var targetFrame: CGRect?
    private var hostScreenFrame: CGRect?
    private var currentHint: DragHint?

    private var xSpring = DragSnapSpring(0)
    private var ySpring = DragSnapSpring(0)
    private var widthSpring = DragSnapSpring(0)
    private var heightSpring = DragSnapSpring(0)
    private var alphaSpring = DragSnapSpring(0, stiffness: 520, damping: 42, settleEpsilon: 0.008)

    private var displayLink: CADisplayLink?
    private var lastTimestamp: CFTimeInterval = 0
    private var reduceTransparencyObserver: NSObjectProtocol?

    // MARK: - Initialization

    init() {
        setupWindow()
        reduceTransparencyObserver = NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.accessibilityDisplayOptionsDidChangeNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor [weak self] in
                self?.overlayView.refreshAccessibilityStyle()
            }
        }
    }

    deinit {
        displayLink?.invalidate()
        if let observer = reduceTransparencyObserver {
            NSWorkspace.shared.notificationCenter.removeObserver(observer)
        }
    }

    // MARK: - Window Setup

    private func setupWindow() {
        let window = NSWindow(
            contentRect: .zero,
            styleMask: [.borderless],
            backing: .buffered,
            defer: false
        )

        window.isOpaque = false
        window.backgroundColor = .clear
        window.hasShadow = false
        window.ignoresMouseEvents = true
        // Above the layout zone outlines
        window.level = NSWindow.Level(rawValue: NSWindow.Level.floating.rawValue + 1)
        window.collectionBehavior = [.stationary, .fullScreenAuxiliary, .ignoresCycle]
        window.contentView = overlayView

        self.window = window
    }

    // MARK: - Public Methods

    var isShowing: Bool { isVisible }

    /// - Parameters:
    ///   - frame: The frame where the preview should appear (AppKit screen coordinates)
    ///   - screenFrame: The host display's full frame (AppKit screen coordinates); inferred if omitted
    ///   - startFrame: When the preview appears, it unfolds from here (the dragged window)
    func showPreview(
        frame: CGRect,
        on screenFrame: CGRect? = nil,
        growingFrom startFrame: CGRect? = nil,
        hint: DragHint? = nil
    ) {
        guard let window else { return }

        let resolvedScreenFrame = screenFrame
            ?? NSScreen.screens.first(where: { $0.frame.intersects(frame) })?.frame
            ?? frame

        if currentHint != hint {
            currentHint = hint
            overlayView.updateHint(hint)
        }

        let screenChanged = hostScreenFrame != resolvedScreenFrame
        guard !isVisible || targetFrame != frame || screenChanged || !window.isVisible else { return }

        let wasVisible = isVisible && window.isVisible
        targetFrame = frame
        hostScreenFrame = resolvedScreenFrame

        if screenChanged || window.frame != resolvedScreenFrame {
            window.setFrame(resolvedScreenFrame, display: false)
        }

        let targetLocal = frame.offsetBy(dx: -resolvedScreenFrame.minX, dy: -resolvedScreenFrame.minY)
        let reduceMotion = NSWorkspace.shared.accessibilityDisplayShouldReduceMotion

        if !wasVisible || screenChanged {
            let startLocal = startFrame?.offsetBy(dx: -resolvedScreenFrame.minX, dy: -resolvedScreenFrame.minY)
            let initial = DragSnapPreviewGeometry.initialLocalFrame(
                targetLocalFrame: targetLocal,
                startLocalFrame: startLocal,
                screenBounds: CGRect(origin: .zero, size: resolvedScreenFrame.size),
                reduceMotion: reduceMotion
            )
            xSpring.jump(to: initial.minX)
            ySpring.jump(to: initial.minY)
            widthSpring.jump(to: initial.width)
            heightSpring.jump(to: initial.height)
            if !wasVisible {
                alphaSpring.jump(to: 0)
            }
            overlayView.apply(previewFrame: initial, alpha: alphaSpring.value)
        }

        isVisible = true
        if !window.isVisible {
            window.orderFront(nil)
        }

        if reduceMotion {
            xSpring.jump(to: targetLocal.minX)
            ySpring.jump(to: targetLocal.minY)
            widthSpring.jump(to: targetLocal.width)
            heightSpring.jump(to: targetLocal.height)
        } else {
            xSpring.target = targetLocal.minX
            ySpring.target = targetLocal.minY
            widthSpring.target = targetLocal.width
            heightSpring.target = targetLocal.height
        }
        alphaSpring.target = 1

        startDisplayLinkIfNeeded()
    }

    func hidePreview() {
        guard let window, isVisible else { return }

        isVisible = false
        targetFrame = nil

        if NSWorkspace.shared.accessibilityDisplayShouldReduceMotion {
            alphaSpring.target = 0
            startDisplayLinkIfNeeded()
            return
        }

        // Subtle inward settle while dissolving so leaving an edge feels weightless
        let current = CGRect(x: xSpring.value, y: ySpring.value, width: widthSpring.value, height: heightSpring.value)
        let inset = min(6, min(current.width, current.height) * 0.03)
        let settled = current.insetBy(dx: inset, dy: inset)
        xSpring.target = settled.minX
        ySpring.target = settled.minY
        widthSpring.target = settled.width
        heightSpring.target = settled.height
        alphaSpring.target = 0

        if window.isVisible {
            startDisplayLinkIfNeeded()
        }
    }

    /// Takes the preview off screen at once, without the fade. Call before dropping this object.
    func remove() {
        stopDisplayLink()
        isVisible = false
        targetFrame = nil
        hostScreenFrame = nil
        alphaSpring.jump(to: 0)
        overlayView.apply(previewFrame: .zero, alpha: 0)
        window?.orderOut(nil)
    }

    // MARK: - Animation Loop

    private func startDisplayLinkIfNeeded() {
        guard displayLink == nil, let window else { return }
        lastTimestamp = 0
        let proxy = DisplayLinkProxy { [weak self] link in
            self?.stepAnimation(link)
        }
        let link = window.displayLink(target: proxy, selector: #selector(DisplayLinkProxy.tick(_:)))
        link.add(to: .main, forMode: .common)
        displayLink = link
    }

    private func stopDisplayLink() {
        displayLink?.invalidate()
        displayLink = nil
        lastTimestamp = 0
    }

    private func stepAnimation(_ link: CADisplayLink) {
        let now = link.timestamp
        let dt: TimeInterval
        if lastTimestamp == 0 {
            dt = 1.0 / 120.0
        } else {
            dt = min(max(now - lastTimestamp, 1.0 / 240.0), 0.05)
        }
        lastTimestamp = now

        xSpring.step(dt)
        ySpring.step(dt)
        widthSpring.step(dt)
        heightSpring.step(dt)
        alphaSpring.step(dt)

        let rect = CGRect(
            x: xSpring.value,
            y: ySpring.value,
            width: max(4, widthSpring.value),
            height: max(4, heightSpring.value)
        )
        let alpha = min(max(alphaSpring.value, 0), 1)
        overlayView.apply(previewFrame: rect, alpha: alpha)

        let settled = xSpring.isSettled
            && ySpring.isSettled
            && widthSpring.isSettled
            && heightSpring.isSettled
            && alphaSpring.isSettled

        if settled {
            stopDisplayLink()
            if !isVisible {
                window?.orderOut(nil)
            }
        }
    }
}

// MARK: - Shared Theme-Aware Preview Overlay View

/// Shared by `DragSnapPreviewWindow` and `SwapPreviewWindow`.
/// Keeps the large zone itself crystal-clear (no milky blur obscuring target windows) across all
/// themes while rendering the centered hint capsule in each theme's signature material.
@MainActor
final class LiquidGlassPreviewOverlayView: NSView {

    private let zoneSurface = PreviewZoneSurfaceView()
    private let hintPill = LiquidGlassHintPillView()

    private var currentHint: DragHint?
    private var currentPreviewFrame: CGRect = .zero
    private var currentAlpha: CGFloat = 0
    private var themeObserver: NSObjectProtocol?

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
        layer?.masksToBounds = false

        addSubview(zoneSurface)

        hintPill.isHidden = true
        addSubview(hintPill)

        refreshAccessibilityStyle()
        applyTheme()

        themeObserver = NotificationCenter.default.addObserver(
            forName: ThemeManager.didChangeNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor [weak self] in
                self?.applyTheme()
            }
        }
    }

    deinit {
        if let themeObserver {
            NotificationCenter.default.removeObserver(themeObserver)
        }
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) is not used") }

    /// Sets an optional semantic accent (used by Swap/Move to distinguish swap vs move).
    func setAccentTint(_ color: NSColor?) {
        zoneSurface.accentColor = color
        hintPill.accentColor = color
        if currentPreviewFrame != .zero {
            positionHintPill(in: currentPreviewFrame)
        }
    }

    func applyTheme() {
        let theme = ThemeManager.shared.current
        zoneSurface.applyTheme(theme)
        hintPill.applyTheme(theme)
        if currentPreviewFrame != .zero {
            apply(previewFrame: currentPreviewFrame, alpha: currentAlpha)
        }
    }

    func refreshAccessibilityStyle() {
        let reduced = NSWorkspace.shared.accessibilityDisplayShouldReduceTransparency
        zoneSurface.reduceTransparency = reduced
        hintPill.refreshAccessibilityStyle()
    }

    func updateHint(_ hint: DragHint?) {
        currentHint = hint
        hintPill.configure(hint: hint, zoneSize: currentPreviewFrame.size)
        positionHintPill(in: currentPreviewFrame)
    }

    func apply(previewFrame: CGRect, alpha: CGFloat) {
        currentPreviewFrame = previewFrame
        currentAlpha = alpha

        let theme = ThemeManager.shared.current
        let baseRadius = theme.metrics.previewZoneRadius
        let radius = DragSnapPreviewGeometry.clampedCornerRadius(for: previewFrame.size, base: baseRadius)

        CATransaction.begin()
        CATransaction.setDisableActions(true)

        zoneSurface.frame = previewFrame
        zoneSurface.alphaValue = alpha
        zoneSurface.updateGeometry(size: previewFrame.size, cornerRadius: radius)

        hintPill.configure(hint: currentHint, zoneSize: previewFrame.size)
        positionHintPill(in: previewFrame)
        hintPill.alphaValue = alpha

        CATransaction.commit()
    }

    private func positionHintPill(in zoneFrame: CGRect) {
        guard !hintPill.isHidden else { return }
        let pillSize = hintPill.measuredSize
        let origin = CGPoint(
            x: round(zoneFrame.midX - pillSize.width / 2),
            y: round(zoneFrame.midY - pillSize.height / 2)
        )
        hintPill.frame = CGRect(origin: origin, size: pillSize)
        hintPill.updateCornerRadius(for: pillSize)
    }
}

/// GPU-composited crystal-clear preview zone supporting macOS Liquid Glass and Neumorphic.
/// Intentionally avoids full-zone backdrop blur so the target window underneath remains sharp and legible.
@MainActor
private final class PreviewZoneSurfaceView: NSView {

    private let fillGradient = CAGradientLayer()
    private let specularStrokeGradient = CAGradientLayer()
    private let specularStrokeMask = CAShapeLayer()
    private let outerHairlineLayer = CAShapeLayer()

    private var theme: RaptoTheme = ThemeManager.shared.current
    private var lastSize: CGSize = .zero
    private var lastCornerRadius: CGFloat = DragSnapPreviewGeometry.defaultCornerRadius
    private var lastStrokeWidth: CGFloat = 1.5

    var reduceTransparency: Bool = false {
        didSet {
            applyStyleColors()
            if lastSize != .zero {
                updateGeometry(size: lastSize, cornerRadius: lastCornerRadius)
            }
        }
    }

    /// Optional semantic accent (orange for Swap, teal for Move); nil for Drag to Snap.
    var accentColor: NSColor? = nil {
        didSet {
            applyStyleColors()
            if lastSize != .zero {
                updateGeometry(size: lastSize, cornerRadius: lastCornerRadius)
            }
        }
    }

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
        layer?.masksToBounds = false

        fillGradient.startPoint = CGPoint(x: 0.5, y: 1.0)
        fillGradient.endPoint = CGPoint(x: 0.5, y: 0.0)
        fillGradient.cornerCurve = .continuous
        fillGradient.masksToBounds = true
        layer?.addSublayer(fillGradient)

        specularStrokeGradient.startPoint = CGPoint(x: 0.5, y: 1.0)
        specularStrokeGradient.endPoint = CGPoint(x: 0.5, y: 0.0)
        specularStrokeMask.fillColor = nil
        specularStrokeMask.strokeColor = NSColor.white.cgColor
        specularStrokeGradient.mask = specularStrokeMask
        layer?.addSublayer(specularStrokeGradient)

        outerHairlineLayer.fillColor = nil
        outerHairlineLayer.lineWidth = 0.75
        layer?.addSublayer(outerHairlineLayer)

        applyStyleColors()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) is not used") }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        applyStyleColors()
    }

    func applyTheme(_ newTheme: RaptoTheme) {
        theme = newTheme
        applyStyleColors()
        if lastSize != .zero {
            let size = lastSize
            let radius = lastCornerRadius
            lastSize = .zero
            updateGeometry(size: size, cornerRadius: radius)
        }
    }

    func updateGeometry(size: CGSize, cornerRadius: CGFloat) {
        let strokeWidth = currentStrokeWidth
        guard size != lastSize || cornerRadius != lastCornerRadius || strokeWidth != lastStrokeWidth else { return }
        lastSize = size
        lastCornerRadius = cornerRadius
        lastStrokeWidth = strokeWidth

        guard size.width >= 4, size.height >= 4 else {
            specularStrokeMask.path = nil
            outerHairlineLayer.path = nil
            return
        }

        let rect = CGRect(origin: .zero, size: size)
        let safeRadius = min(max(0, cornerRadius), min(size.width, size.height) / 2)

        fillGradient.frame = rect
        fillGradient.cornerRadius = safeRadius

        specularStrokeGradient.frame = rect
        let strokeInset = strokeWidth / 2 + 0.4
        let innerRect = rect.insetBy(dx: strokeInset, dy: strokeInset)
        let innerRadius = min(max(0, safeRadius - strokeInset), min(innerRect.width, innerRect.height) / 2)
        specularStrokeMask.frame = rect
        specularStrokeMask.lineWidth = strokeWidth
        specularStrokeMask.path = CGPath(
            roundedRect: innerRect,
            cornerWidth: innerRadius,
            cornerHeight: innerRadius,
            transform: nil
        )

        outerHairlineLayer.frame = rect
        let outerRect = rect.insetBy(dx: 0.375, dy: 0.375)
        let outerRadius = min(max(0, safeRadius - 0.375), min(outerRect.width, outerRect.height) / 2)
        outerHairlineLayer.path = CGPath(
            roundedRect: outerRect,
            cornerWidth: outerRadius,
            cornerHeight: outerRadius,
            transform: nil
        )
    }

    private var currentStrokeWidth: CGFloat {
        switch theme.surfaceStyle {
        case .neumorphism:
            return accentColor == nil ? 2.5 : 2.75
        case .liquidGlass:
            if reduceTransparency { return 2.5 }
            return accentColor == nil ? 2.25 : 2.5
        }
    }

    private func applyStyleColors() {
        let isDark = effectiveAppearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua

        effectiveAppearance.performAsCurrentDrawingAppearance {
            CATransaction.begin()
            CATransaction.setDisableActions(true)

            specularStrokeMask.lineWidth = currentStrokeWidth

            switch theme.surfaceStyle {
            case .neumorphism:
                let accent = accentColor ?? theme.palette.resolvedAccentNSColor(isDark: isDark)
                let lightShadow = theme.palette.shadowLight.nsColor(isDark: isDark)
                let isSemanticAction = accentColor != nil
                let topAlpha: CGFloat = reduceTransparency ? 0.34 : (isSemanticAction ? 0.28 : (isDark ? 0.22 : 0.20))
                let midAlpha: CGFloat = reduceTransparency ? 0.28 : (isSemanticAction ? 0.21 : (isDark ? 0.14 : 0.13))
                let bottomAlpha: CGFloat = reduceTransparency ? 0.32 : (isSemanticAction ? 0.25 : (isDark ? 0.18 : 0.17))

                fillGradient.colors = [
                    accent.withAlphaComponent(topAlpha).cgColor,
                    accent.withAlphaComponent(midAlpha).cgColor,
                    accent.withAlphaComponent(bottomAlpha).cgColor
                ]
                fillGradient.locations = [0.0, 0.50, 1.0]

                let srgbAccent = accent.usingColorSpace(.sRGB) ?? accent
                let srgbLightShadow = lightShadow.usingColorSpace(.sRGB) ?? lightShadow
                let rimTop = srgbLightShadow.blended(withFraction: 0.45, of: srgbAccent) ?? srgbAccent
                specularStrokeGradient.colors = [
                    rimTop.withAlphaComponent(0.95).cgColor,
                    accent.withAlphaComponent(isSemanticAction ? 0.92 : 0.88).cgColor,
                    accent.withAlphaComponent(isSemanticAction ? 0.84 : 0.78).cgColor
                ]
                specularStrokeGradient.locations = [0.0, 0.24, 1.0]

                outerHairlineLayer.isHidden = false
                outerHairlineLayer.lineWidth = 1.0
                outerHairlineLayer.strokeColor = NSColor.black.withAlphaComponent(isDark ? 0.38 : 0.24).cgColor

            case .liquidGlass:
                outerHairlineLayer.isHidden = false
                if let semanticAccent = accentColor {
                    // Swap (orange) and Move (teal): crystal-clear tinted glass lens with specular rim
                    outerHairlineLayer.lineWidth = 0.75
                    if reduceTransparency {
                        fillGradient.colors = [
                            semanticAccent.withAlphaComponent(0.30).cgColor,
                            semanticAccent.withAlphaComponent(0.26).cgColor
                        ]
                        fillGradient.locations = [0.0, 1.0]
                        specularStrokeGradient.colors = [
                            semanticAccent.withAlphaComponent(0.94).cgColor,
                            semanticAccent.withAlphaComponent(0.82).cgColor
                        ]
                        specularStrokeGradient.locations = [0.0, 1.0]
                        outerHairlineLayer.strokeColor = NSColor.black.withAlphaComponent(0.28).cgColor
                    } else {
                        fillGradient.colors = [
                            semanticAccent.withAlphaComponent(0.28).cgColor,
                            semanticAccent.withAlphaComponent(0.21).cgColor,
                            semanticAccent.withAlphaComponent(0.25).cgColor
                        ]
                        fillGradient.locations = [0.0, 0.50, 1.0]

                        let srgbTint = semanticAccent.usingColorSpace(.sRGB) ?? semanticAccent
                        let srgbWhite = NSColor.white.usingColorSpace(.sRGB) ?? NSColor.white
                        let rimTop = srgbWhite.blended(withFraction: 0.22, of: srgbTint) ?? srgbWhite
                        specularStrokeGradient.colors = [
                            rimTop.withAlphaComponent(isDark ? 0.88 : 0.94).cgColor,
                            semanticAccent.withAlphaComponent(0.90).cgColor,
                            semanticAccent.withAlphaComponent(0.82).cgColor
                        ]
                        specularStrokeGradient.locations = [0.0, 0.22, 1.0]
                        outerHairlineLayer.strokeColor = NSColor.black.withAlphaComponent(isDark ? 0.24 : 0.26).cgColor
                    }
                } else {
                    // Drag to Snap: neutral native macOS window-tiling glass (no blue tint; blue is reserved for Move)
                    outerHairlineLayer.lineWidth = 1.0
                    if reduceTransparency {
                        fillGradient.colors = isDark
                            ? [NSColor.white.withAlphaComponent(0.24).cgColor, NSColor.white.withAlphaComponent(0.20).cgColor]
                            : [NSColor.black.withAlphaComponent(0.16).cgColor, NSColor.black.withAlphaComponent(0.14).cgColor]
                        fillGradient.locations = [0.0, 1.0]
                        specularStrokeGradient.colors = isDark
                            ? [NSColor.white.withAlphaComponent(0.92).cgColor, NSColor.white.withAlphaComponent(0.82).cgColor]
                            : [NSColor.white.withAlphaComponent(0.96).cgColor, NSColor.white.withAlphaComponent(0.86).cgColor]
                        specularStrokeGradient.locations = [0.0, 1.0]
                        outerHairlineLayer.strokeColor = NSColor.black.withAlphaComponent(isDark ? 0.45 : 0.48).cgColor
                    } else if isDark {
                        fillGradient.colors = [
                            NSColor.white.withAlphaComponent(0.18).cgColor,
                            NSColor.white.withAlphaComponent(0.11).cgColor,
                            NSColor.white.withAlphaComponent(0.14).cgColor
                        ]
                        fillGradient.locations = [0.0, 0.50, 1.0]
                        specularStrokeGradient.colors = [
                            NSColor.white.withAlphaComponent(0.94).cgColor,
                            NSColor.white.withAlphaComponent(0.72).cgColor,
                            NSColor.white.withAlphaComponent(0.82).cgColor
                        ]
                        specularStrokeGradient.locations = [0.0, 0.45, 1.0]
                        outerHairlineLayer.strokeColor = NSColor.black.withAlphaComponent(0.40).cgColor
                    } else {
                        fillGradient.colors = [
                            NSColor.white.withAlphaComponent(0.28).cgColor,
                            NSColor.black.withAlphaComponent(0.09).cgColor,
                            NSColor.black.withAlphaComponent(0.12).cgColor
                        ]
                        fillGradient.locations = [0.0, 0.42, 1.0]
                        specularStrokeGradient.colors = [
                            NSColor.white.withAlphaComponent(0.96).cgColor,
                            NSColor.white.withAlphaComponent(0.78).cgColor,
                            NSColor.white.withAlphaComponent(0.86).cgColor
                        ]
                        specularStrokeGradient.locations = [0.0, 0.45, 1.0]
                        outerHairlineLayer.strokeColor = NSColor.black.withAlphaComponent(0.36).cgColor
                    }
                }
            }

            CATransaction.commit()
        }
    }
}

/// Compact capsule drawn as a sibling centered over a drag preview zone.
/// Renders as native Liquid Glass or a carved matte Neumorphic capsule.
@MainActor
final class LiquidGlassHintPillView: NSView {

    private let glassView = NSGlassEffectView()
    private let contentContainer = NSView()
    private let fallbackBackdrop = CALayer()
    private let neumorphicLightShadow = CALayer()
    private let neumorphicCardLayer = CALayer()
    private let accentDot = CALayer()
    private let titleField = NSTextField(labelWithString: "")
    private let detailField = NSTextField(labelWithString: "")

    private var theme: RaptoTheme = ThemeManager.shared.current
    private var lastHint: DragHint?
    private var lastMode: DragSnapPreviewGeometry.HintDisplayMode = .hidden
    private var lastMaxWidth: CGFloat = 0
    private var lastHadAccentDot = false
    private var lastThemeID: String = ""

    private(set) var measuredSize: CGSize = .zero

    /// Optional status dot tint shown next to the title (e.g. orange for Swap, teal for Move).
    var accentColor: NSColor? = nil {
        didSet {
            accentDot.backgroundColor = accentColor?.cgColor
            applyPillChrome()
            if let hint = lastHint {
                let savedHint = hint
                lastHint = nil
                configure(hint: savedHint, zoneSize: CGSize(width: max(300, lastMaxWidth + 32), height: 300))
            }
        }
    }

    private let dotSize: CGFloat = 8
    private let dotSpacing: CGFloat = 6

    private let horizontalPadding: CGFloat = 16
    private let verticalPadding: CGFloat = 8
    private let lineSpacing: CGFloat = 1.5
    private var showsAccentDot: Bool { accentColor != nil }

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
        layer?.masksToBounds = false

        neumorphicLightShadow.cornerCurve = .continuous
        neumorphicLightShadow.isHidden = true
        layer?.addSublayer(neumorphicLightShadow)

        neumorphicCardLayer.cornerCurve = .continuous
        neumorphicCardLayer.isHidden = true
        layer?.addSublayer(neumorphicCardLayer)

        glassView.style = .regular
        glassView.tintColor = nil

        contentContainer.wantsLayer = true
        fallbackBackdrop.cornerCurve = .continuous
        fallbackBackdrop.isHidden = true
        contentContainer.layer?.addSublayer(fallbackBackdrop)

        accentDot.cornerRadius = dotSize / 2
        accentDot.isHidden = true
        contentContainer.layer?.addSublayer(accentDot)

        titleField.alignment = .center
        titleField.lineBreakMode = .byTruncatingTail
        titleField.maximumNumberOfLines = 1

        detailField.alignment = .center
        detailField.lineBreakMode = .byTruncatingTail
        detailField.maximumNumberOfLines = 1

        contentContainer.addSubview(titleField)
        contentContainer.addSubview(detailField)

        glassView.contentView = contentContainer
        addSubview(glassView)

        applyTheme(ThemeManager.shared.current)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) is not used") }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        applyPillChrome()
    }

    func applyTheme(_ newTheme: RaptoTheme) {
        theme = newTheme
        applyPillChrome()
        if let hint = lastHint {
            let saved = hint
            lastHint = nil
            configure(hint: saved, zoneSize: CGSize(width: max(300, lastMaxWidth + 32), height: 300))
        }
    }

    func refreshAccessibilityStyle() {
        applyPillChrome()
    }

    private func applyPillChrome() {
        let isDark = effectiveAppearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
        let reduced = NSWorkspace.shared.accessibilityDisplayShouldReduceTransparency

        effectiveAppearance.performAsCurrentDrawingAppearance {
            CATransaction.begin()
            CATransaction.setDisableActions(true)

            accentDot.backgroundColor = accentColor?.cgColor

            switch theme.surfaceStyle {
            case .neumorphism:
                if contentContainer.superview !== self {
                    glassView.contentView = nil
                    addSubview(contentContainer)
                }
                glassView.isHidden = true
                fallbackBackdrop.isHidden = true
                neumorphicLightShadow.isHidden = false
                neumorphicCardLayer.isHidden = false

                let base = theme.palette.resolvedBaseNSColor(isDark: isDark)
                let darkShadow = theme.palette.shadowDark.nsColor(isDark: isDark)
                let lightShadow = theme.palette.shadowLight.nsColor(isDark: isDark)

                neumorphicLightShadow.backgroundColor = base.cgColor
                neumorphicLightShadow.shadowColor = lightShadow.cgColor
                neumorphicLightShadow.shadowOpacity = isDark ? 0.85 : 0.95
                neumorphicLightShadow.shadowOffset = CGSize(width: -2.5, height: 2.5)
                neumorphicLightShadow.shadowRadius = 5

                neumorphicCardLayer.backgroundColor = base.cgColor
                if let semanticAccent = accentColor {
                    neumorphicCardLayer.borderWidth = 1.25
                    neumorphicCardLayer.borderColor = semanticAccent.withAlphaComponent(0.80).cgColor
                } else {
                    neumorphicCardLayer.borderWidth = 0.75
                    neumorphicCardLayer.borderColor = lightShadow.withAlphaComponent(isDark ? 0.35 : 0.85).cgColor
                }
                neumorphicCardLayer.shadowColor = darkShadow.cgColor
                neumorphicCardLayer.shadowOpacity = isDark ? 0.95 : 0.85
                neumorphicCardLayer.shadowOffset = CGSize(width: 3.5, height: -3.5)
                neumorphicCardLayer.shadowRadius = 7

                titleField.font = NSFont.systemFont(ofSize: 13, weight: .semibold)
                titleField.textColor = accentColor == nil
                    ? theme.palette.resolvedAccentNSColor(isDark: isDark)
                    : .labelColor
                detailField.font = NSFont.systemFont(ofSize: 11, weight: .medium)
                detailField.textColor = theme.palette.resolvedSecondaryTextNSColor(isDark: isDark)

            case .liquidGlass:
                if glassView.contentView !== contentContainer {
                    contentContainer.removeFromSuperview()
                    glassView.contentView = contentContainer
                }
                glassView.isHidden = false
                glassView.tintColor = accentColor?.withAlphaComponent(0.18)
                neumorphicLightShadow.isHidden = true
                neumorphicCardLayer.isHidden = true

                fallbackBackdrop.isHidden = !reduced
                if reduced {
                    fallbackBackdrop.backgroundColor = NSColor.windowBackgroundColor.withAlphaComponent(0.94).cgColor
                    fallbackBackdrop.borderColor = (accentColor ?? NSColor.separatorColor).cgColor
                    fallbackBackdrop.borderWidth = accentColor != nil ? 1.25 : 1
                }

                titleField.font = NSFont.systemFont(ofSize: 13, weight: .semibold)
                titleField.textColor = .labelColor
                detailField.font = NSFont.systemFont(ofSize: 11, weight: .medium)
                detailField.textColor = .secondaryLabelColor
            }

            CATransaction.commit()
        }
    }

    func configure(hint: DragHint?, zoneSize: CGSize) {
        guard let hint else {
            lastHint = nil
            lastMode = .hidden
            isHidden = true
            return
        }

        let hasDetail = hint.detail.map { !$0.isEmpty } ?? false
        let mode = DragSnapPreviewGeometry.hintDisplayMode(for: zoneSize, hasDetail: hasDetail)
        guard mode != .hidden else {
            lastHint = hint
            lastMode = .hidden
            isHidden = true
            return
        }

        let hasDot = showsAccentDot
        let maxPillWidth = max(100, zoneSize.width - 32)
        if hint == lastHint && mode == lastMode && abs(maxPillWidth - lastMaxWidth) < 1
            && hasDot == lastHadAccentDot && theme.id == lastThemeID && !isHidden {
            return
        }
        lastHint = hint
        lastMode = mode
        lastMaxWidth = maxPillWidth
        lastHadAccentDot = hasDot
        lastThemeID = theme.id

        isHidden = false
        titleField.stringValue = hint.title

        let hPad = horizontalPadding
        let vPad = verticalPadding
        let spacing = lineSpacing
        let dotAllowance: CGFloat = hasDot ? (dotSize + dotSpacing) : 0
        let maxTextWidth = max(48, maxPillWidth - hPad * 2)
        let titleSize = titleField.sizeThatFits(NSSize(width: max(36, maxTextWidth - dotAllowance), height: .greatestFiniteMagnitude))
        let clampedTitleWidth = min(ceil(titleSize.width), max(36, maxTextWidth - dotAllowance))
        let clampedTitleHeight = ceil(titleSize.height)
        let titleRowWidth = clampedTitleWidth + dotAllowance

        var contentWidth = titleRowWidth
        var contentHeight = clampedTitleHeight

        let titleY: CGFloat
        if mode == .titleAndDetail, let detail = hint.detail {
            detailField.isHidden = false
            detailField.stringValue = detail
            let detailSize = detailField.sizeThatFits(NSSize(width: maxTextWidth, height: .greatestFiniteMagnitude))
            let clampedDetailWidth = min(ceil(detailSize.width), maxTextWidth)
            let clampedDetailHeight = ceil(detailSize.height)
            contentWidth = max(contentWidth, clampedDetailWidth)
            contentHeight = clampedTitleHeight + spacing + clampedDetailHeight

            let pillWidth = contentWidth + hPad * 2
            let pillHeight = contentHeight + vPad * 2
            measuredSize = CGSize(width: ceil(pillWidth), height: ceil(pillHeight))

            detailField.frame = CGRect(
                x: hPad,
                y: vPad,
                width: contentWidth,
                height: clampedDetailHeight
            )
            titleY = detailField.frame.maxY + spacing
        } else {
            detailField.isHidden = true
            let pillWidth = contentWidth + hPad * 2
            let pillHeight = contentHeight + vPad * 2
            measuredSize = CGSize(width: ceil(pillWidth), height: ceil(pillHeight))
            titleY = vPad
        }

        let titleRowOriginX = round((measuredSize.width - titleRowWidth) / 2)
        if hasDot {
            accentDot.isHidden = false
            accentDot.frame = CGRect(
                x: titleRowOriginX,
                y: round(titleY + (clampedTitleHeight - dotSize) / 2),
                width: dotSize,
                height: dotSize
            )
            titleField.frame = CGRect(
                x: titleRowOriginX + dotSize + dotSpacing,
                y: titleY,
                width: clampedTitleWidth,
                height: clampedTitleHeight
            )
        } else {
            accentDot.isHidden = true
            titleField.frame = CGRect(
                x: hPad,
                y: titleY,
                width: contentWidth,
                height: clampedTitleHeight
            )
        }

        glassView.frame = CGRect(origin: .zero, size: measuredSize)
        contentContainer.frame = CGRect(origin: .zero, size: measuredSize)
        fallbackBackdrop.frame = contentContainer.bounds
        neumorphicLightShadow.frame = contentContainer.bounds
        neumorphicCardLayer.frame = contentContainer.bounds
    }

    func updateCornerRadius(for pillSize: CGSize) {
        let radius = pillSize.height / 2
        glassView.cornerRadius = radius
        fallbackBackdrop.cornerRadius = radius
        neumorphicLightShadow.cornerRadius = radius
        neumorphicCardLayer.cornerRadius = radius
    }
}

// MARK: - Layout Zones Window

/// Subtle crystal-clear zone outlines of the desktop's layout, shown under the preview while dragging.
@MainActor
class DragSnapZonesWindow {

    private let window: NSWindow
    private let zonesView = ZonesGridView()
    private var shownZones: [CGRect] = []
    private var shownScreenFrame: CGRect?
    private var shownActiveIndex: Int?
    private var isVisible = false

    init() {
        window = NSWindow(contentRect: .zero, styleMask: [.borderless], backing: .buffered, defer: false)
        window.isOpaque = false
        window.backgroundColor = .clear
        window.hasShadow = false
        window.ignoresMouseEvents = true
        window.level = .floating
        window.collectionBehavior = [.stationary, .fullScreenAuxiliary, .ignoresCycle]
        window.contentView = zonesView
    }

    /// - Parameters:
    ///   - zones: Zone frames in AppKit screen coordinates
    ///   - screenFrame: Host screen frame in AppKit coordinates
    ///   - activeIndex: Index of the currently hovered zone; its quiet outline fades aside for the active preview
    func show(zones: [CGRect], on screenFrame: CGRect, activeIndex: Int? = nil) {
        let geometryChanged = zones != shownZones || shownScreenFrame != screenFrame
        let activeChanged = activeIndex != shownActiveIndex
        guard geometryChanged || activeChanged || !isVisible || !window.isVisible else { return }

        shownZones = zones
        shownScreenFrame = screenFrame
        shownActiveIndex = activeIndex

        if geometryChanged || window.frame != screenFrame {
            window.setFrame(screenFrame, display: false)
            let localZones = zones.map { $0.offsetBy(dx: -screenFrame.minX, dy: -screenFrame.minY) }
            zonesView.setZones(localZones, activeIndex: activeIndex)
        } else {
            zonesView.setActiveIndex(activeIndex)
        }

        if !isVisible || !window.isVisible {
            isVisible = true
            window.alphaValue = 0
            window.orderFront(nil)
            NSAnimationContext.runAnimationGroup { context in
                context.duration = 0.14
                context.timingFunction = CAMediaTimingFunction(name: .easeOut)
                window.animator().alphaValue = 1
            }
        }
    }

    func hide() {
        guard isVisible || window.isVisible else { return }
        isVisible = false
        shownZones = []
        shownScreenFrame = nil
        shownActiveIndex = nil

        NSAnimationContext.runAnimationGroup { context in
            context.duration = 0.12
            context.timingFunction = CAMediaTimingFunction(name: .easeIn)
            window.animator().alphaValue = 0
        } completionHandler: { [weak self] in
            MainActor.assumeIsolated {
                guard let self, !self.isVisible else { return }
                self.window.orderOut(nil)
            }
        }
    }
}

@MainActor
private final class ZonesGridView: NSView {
    private var tileViews: [ZoneOutlineTileView] = []
    private var activeIndex: Int?

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
        layer?.masksToBounds = false
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) is not used") }

    func setZones(_ zones: [CGRect], activeIndex: Int?) {
        self.activeIndex = activeIndex

        while tileViews.count > zones.count {
            tileViews.removeLast().removeFromSuperview()
        }
        while tileViews.count < zones.count {
            let tile = ZoneOutlineTileView()
            addSubview(tile)
            tileViews.append(tile)
        }

        let baseRadius: CGFloat = 16
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        for (index, rect) in zones.enumerated() {
            let tile = tileViews[index]
            tile.frame = rect
            tile.updateCornerRadius(DragSnapPreviewGeometry.clampedCornerRadius(for: rect.size, base: baseRadius))
            tile.setActive(index == activeIndex, animated: false)
        }
        CATransaction.commit()
    }

    func setActiveIndex(_ newIndex: Int?) {
        guard newIndex != activeIndex else { return }
        activeIndex = newIndex
        let animate = !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
        for (index, tile) in tileViews.enumerated() {
            tile.setActive(index == newIndex, animated: animate)
        }
    }
}

@MainActor
private final class ZoneOutlineTileView: NSView {
    private let fillLayer = CALayer()
    private let innerRim = CAShapeLayer()
    private let outerRim = CAShapeLayer()
    private var cornerRadius: CGFloat = 16
    private var themeObserver: NSObjectProtocol?

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
        layer?.masksToBounds = false

        fillLayer.cornerCurve = .continuous
        layer?.addSublayer(fillLayer)

        innerRim.fillColor = nil
        layer?.addSublayer(innerRim)

        outerRim.fillColor = nil
        outerRim.lineWidth = 0.65
        layer?.addSublayer(outerRim)

        applyTheme()
        themeObserver = NotificationCenter.default.addObserver(
            forName: ThemeManager.didChangeNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor [weak self] in
                self?.applyTheme()
            }
        }
    }

    deinit {
        if let themeObserver {
            NotificationCenter.default.removeObserver(themeObserver)
        }
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) is not used") }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        applyTheme()
    }

    override func layout() {
        super.layout()
        updatePaths()
    }

    func updateCornerRadius(_ radius: CGFloat) {
        cornerRadius = radius
        updatePaths()
    }

    func setActive(_ isActive: Bool, animated: Bool) {
        let targetAlpha: CGFloat = isActive ? 0 : 1
        if animated {
            NSAnimationContext.runAnimationGroup { context in
                context.duration = 0.14
                context.timingFunction = CAMediaTimingFunction(name: .easeOut)
                self.animator().alphaValue = targetAlpha
            }
        } else {
            alphaValue = targetAlpha
        }
    }

    private func applyTheme() {
        let theme = ThemeManager.shared.current
        let isDark = effectiveAppearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua

        effectiveAppearance.performAsCurrentDrawingAppearance {
            CATransaction.begin()
            CATransaction.setDisableActions(true)

            switch theme.surfaceStyle {
            case .neumorphism:
                let accent = theme.palette.resolvedAccentNSColor(isDark: isDark)
                fillLayer.backgroundColor = accent.withAlphaComponent(isDark ? 0.07 : 0.08).cgColor
                innerRim.strokeColor = accent.withAlphaComponent(isDark ? 0.44 : 0.48).cgColor
                innerRim.lineWidth = 1.25
                innerRim.lineDashPattern = nil
                outerRim.isHidden = false
                outerRim.strokeColor = NSColor.black.withAlphaComponent(isDark ? 0.28 : 0.20).cgColor

            case .liquidGlass:
                fillLayer.backgroundColor = isDark
                    ? NSColor.white.withAlphaComponent(0.08).cgColor
                    : NSColor.black.withAlphaComponent(0.05).cgColor
                innerRim.strokeColor = NSColor.white.withAlphaComponent(isDark ? 0.52 : 0.82).cgColor
                innerRim.lineWidth = 1.15
                innerRim.lineDashPattern = nil
                outerRim.isHidden = false
                outerRim.strokeColor = NSColor.black.withAlphaComponent(isDark ? 0.28 : 0.28).cgColor
            }

            CATransaction.commit()
        }
        updatePaths()
    }

    private func updatePaths() {
        guard bounds.width >= 4, bounds.height >= 4 else {
            innerRim.path = nil
            outerRim.path = nil
            return
        }
        let rect = bounds
        let safeRadius = min(max(0, cornerRadius), min(rect.width, rect.height) / 2)

        CATransaction.begin()
        CATransaction.setDisableActions(true)

        fillLayer.frame = rect
        fillLayer.cornerRadius = safeRadius

        let innerRect = rect.insetBy(dx: 0.9, dy: 0.9)
        let innerRadius = min(max(0, safeRadius - 0.9), min(innerRect.width, innerRect.height) / 2)
        innerRim.frame = rect
        innerRim.path = CGPath(roundedRect: innerRect, cornerWidth: innerRadius, cornerHeight: innerRadius, transform: nil)

        let outerRect = rect.insetBy(dx: 0.325, dy: 0.325)
        let outerRadius = min(max(0, safeRadius - 0.325), min(outerRect.width, outerRect.height) / 2)
        outerRim.frame = rect
        outerRim.path = CGPath(roundedRect: outerRect, cornerWidth: outerRadius, cornerHeight: outerRadius, transform: nil)

        CATransaction.commit()
    }
}

// MARK: - SwiftUI Preview Wrapper (for testing)

#if DEBUG
struct DragSnapPreviewView: NSViewRepresentable {
    let frame: CGRect

    func makeNSView(context: Context) -> NSView {
        let view = LiquidGlassPreviewOverlayView()
        view.updateHint(DragHint(title: "Snap here", detail: "Hold ⌥ to move freely"))
        view.apply(previewFrame: frame, alpha: 1)
        return view
    }

    func updateNSView(_ nsView: NSView, context: Context) {}
}

struct DragSnapPreviewWindow_Previews: PreviewProvider {
    static var previews: some View {
        DragSnapPreviewView(frame: CGRect(x: 0, y: 0, width: 400, height: 300))
            .frame(width: 400, height: 300)
    }
}
#endif
