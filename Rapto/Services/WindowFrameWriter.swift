//
//  WindowFrameWriter.swift
//  Rapto
//

import ApplicationServices
import Foundation

// MARK: - Workaround: Animated frame writes
// Cause: With AXEnhancedUserInterface enabled, a resize can interrupt a pending
// position change. A growing window is then clamped at the old screen edge.
// Context: Suspend the app's setting only for the synchronous writes. Never
// hold it through a verification delay or while moving a different app.
nonisolated enum WindowFrameWriter {
    static func withoutAnimations<T>(pid: pid_t, timeout: Float? = nil, _ body: () -> T) -> T {
        let app = AXUIElementCreateApplication(pid)
        if let timeout { AXUIElementSetMessagingTimeout(app, timeout) }
        let attribute = "AXEnhancedUserInterface" as CFString
        var value: CFTypeRef?
        let enhanced = AXUIElementCopyAttributeValue(app, attribute, &value) == .success && value as? Bool == true
        return withoutAnimations(enhanced: enhanced, setEnhanced: { enabled in
            AXUIElementSetAttributeValue(app, attribute, enabled ? kCFBooleanTrue : kCFBooleanFalse) == .success
        }, body)
    }

    static func withoutAnimations<T>(enhanced: Bool, setEnhanced: (Bool) -> Bool, _ body: () -> T) -> T {
        // Some apps change the flag even if the setter reports an error.
        if enhanced { _ = setEnhanced(false) }
        defer { if enhanced { _ = setEnhanced(true) } }
        return body()
    }

    static func frame(of axWindow: AXUIElement) -> CGRect? {
        var positionRef: CFTypeRef?
        var sizeRef: CFTypeRef?
        guard AXUIElementCopyAttributeValue(axWindow, kAXPositionAttribute as CFString, &positionRef) == .success,
              AXUIElementCopyAttributeValue(axWindow, kAXSizeAttribute as CFString, &sizeRef) == .success,
              let positionRef, let sizeRef,
              CFGetTypeID(positionRef) == AXValueGetTypeID(), CFGetTypeID(sizeRef) == AXValueGetTypeID() else { return nil }
        var position = CGPoint.zero
        var size = CGSize.zero
        guard AXValueGetValue(positionRef as! AXValue, .cgPoint, &position),
              AXValueGetValue(sizeRef as! AXValue, .cgSize, &size) else { return nil }
        return CGRect(origin: position, size: size)
    }

    @discardableResult
    static func setPosition(_ origin: CGPoint, of window: AXUIElement) -> Bool {
        var origin = origin
        guard let value = AXValueCreate(.cgPoint, &origin) else { return false }
        return AXUIElementSetAttributeValue(window, kAXPositionAttribute as CFString, value) == .success
    }

    @discardableResult
    static func setSize(_ size: CGSize, of window: AXUIElement) -> Bool {
        var size = size
        guard let value = AXValueCreate(.cgSize, &size) else { return false }
        return AXUIElementSetAttributeValue(window, kAXSizeAttribute as CFString, value) == .success
    }

    /// Only intervene for a failed resize at a display edge. An app already at
    /// its real minimum elsewhere must still count as placed after settling.
    static func pinnedDisplayBounds(
        initial: CGRect?, actual: CGRect, target: CGRect, expected: CGRect, displayBounds: () -> CGRect?
    ) -> CGRect? {
        guard let initial else { return nil }
        let missedWidth = abs(actual.width - target.width) >= 1 && abs(actual.width - expected.width) >= 1
        let missedHeight = abs(actual.height - target.height) >= 1 && abs(actual.height - expected.height) >= 1
        guard missedWidth || missedHeight, let bounds = displayBounds(),
              target.width <= bounds.width, target.height <= bounds.height else { return nil }
        if !bounds.contains(target) { return bounds }

        // AppKit can leave the right or bottom edge pinned within 24 points of a seam.
        let pinnedWidth = missedWidth && abs(actual.width - initial.width) < 1 && abs(actual.maxX - bounds.maxX) <= 24
        let pinnedHeight = missedHeight && abs(actual.height - initial.height) < 1 && abs(actual.maxY - bounds.maxY) <= 24
        return pinnedWidth || pinnedHeight ? bounds : nil
    }

    /// The caller suspends animations once per app, even for a batch of windows.
    @discardableResult
    static func write(
        _ window: AXUIElement, from current: CGRect?, to target: CGRect,
        retryingGapChange: Bool = false, retryBounds: CGRect? = nil
    ) -> (position: Bool, size: Bool) {
        var moved = true
        var resized = true
        apply(from: current, to: target, retryingGapChange: retryingGapChange, retryBounds: retryBounds,
              position: { moved = setPosition($0, of: window) },
              size: { resized = setSize($0, of: window) })
        return (moved, resized)
    }

    static func apply(
        from current: CGRect?, to target: CGRect, threshold: CGFloat = 1, retryingGapChange: Bool = false,
        retryBounds: CGRect? = nil, position: (CGPoint) -> Void, size: (CGSize) -> Void
    ) {
        guard let current else {
            position(target.origin)
            size(target.size)
            return
        }

        // MARK: - Workaround: Restoring a window that was partly off screen
        // Cause: AppKit can refuse even a horizontal resize if the bottom edge
        // would extend past the display. Repeating the same size has no effect.
        // Context: Only after a measured failure, size where the window fits,
        // then put it back at the user's original position.
        if let bounds = retryBounds, !bounds.contains(target),
           target.width <= bounds.width, target.height <= bounds.height {
            let origin = CGPoint(x: max(bounds.minX, min(target.minX, bounds.maxX - target.width)),
                                 y: max(bounds.minY, min(target.minY, bounds.maxY - target.height)))
            position(origin)
            size(target.size)
            position(target.origin)
            return
        }

        // Shrink before crossing an edge, grow only once the window has room.
        // CG rounds fractional slot bounds, so avoid restarting a completed resize.
        var interim = CGSize(width: min(current.width, target.width), height: min(current.height, target.height))
        // MARK: - Workaround: Small gap changes at a display edge
        // Cause: AppKit can acknowledge a shrink but keep the edge pinned within 24 points of a seam.
        // Context: On the first retry only, pull the affected edge clear before growing to the target.
        // Leave small windows at least half their requested size during the two synchronous writes.
        if retryingGapChange || retryBounds != nil {
            if current.width - target.width >= threshold {
                interim.width -= min(32, target.width / 2)
            }
            if current.height - target.height >= threshold {
                interim.height -= min(32, target.height / 2)
            }
        }
        if current.width - interim.width >= threshold || current.height - interim.height >= threshold {
            size(interim)
        }
        if abs(current.minX - target.minX) >= threshold || abs(current.minY - target.minY) >= threshold {
            position(target.origin)
        }
        if target.width - interim.width >= threshold || target.height - interim.height >= threshold {
            size(target.size)
        }
    }
}
