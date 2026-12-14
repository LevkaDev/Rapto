//
//  DirectDesktopMove.swift
//  Rapto
//

import AppKit
import ObjectiveC

/// WindowManager accepts a request for one window without visiting either desktop.
/// The request is asynchronous. Even a rejected request can return normally.
@MainActor
enum DirectDesktopMove {
    private typealias Initialize = @convention(c) (
        Unmanaged<AnyObject>, Selector, NSArray, UInt64
    ) -> Unmanaged<AnyObject>?
    private typealias Submit = @convention(c) (AnyObject, Selector) -> Void

    /// Resolve and check the private 64-bit signatures before calling either implementation.
    /// A missing or changed method leaves the existing drag path available.
    static func submit(windowID: CGWindowID, target: UInt64) -> Bool {
        let initSelector = NSSelectorFromString("initWithWindows:spaceID:")
        let submitSelector = NSSelectorFromString("performWithWMBridgeDelegate")
        guard AccessibilityService.allowsWindowControl(),
              let cls = NSClassFromString("SLSBridgedMoveWindowsToManagedSpaceOperation"),
              let initializer = class_getInstanceMethod(cls, initSelector),
              let perform = class_getInstanceMethod(cls, submitSelector),
              let initType = method_getTypeEncoding(initializer), String(cString: initType) == "@32@0:8@16Q24",
              let submitType = method_getTypeEncoding(perform), String(cString: submitType) == "v16@0:8",
              let instance = class_createInstance(cls, 0) else { return false }

        let initialize = unsafeBitCast(method_getImplementation(initializer), to: Initialize.self)
        // An Objective-C initializer consumes a retained receiver and returns a retained object.
        guard let operation = initialize(.passRetained(instance as AnyObject), initSelector,
                                         [NSNumber(value: windowID)], target)?.takeRetainedValue() else { return false }
        let performRequest = unsafeBitCast(method_getImplementation(perform), to: Submit.self)
        performRequest(operation, submitSelector)
        return true
    }

    enum Outcome {
        case landed
        case unchanged
        case unconfirmed
    }

    /// A transient empty or duplicate membership is possible between leaving and joining.
    /// Never start a second move if the first may already have taken effect.
    static func verify(source: UInt64, target: UInt64, memberships: () -> [UInt64]) async -> Outcome {
        let clock = ContinuousClock()
        let deadline = clock.now + .milliseconds(850)
        var arrived: ContinuousClock.Instant?
        var stayedOnSource = true
        while !Task.isCancelled {
            let ids = memberships()
            let now = clock.now
            if ids == [target] {
                if let arrived, now - arrived >= .milliseconds(60) { return .landed }
                if arrived == nil { arrived = now }
            } else {
                arrived = nil
            }
            if ids != [source] { stayedOnSource = false }
            if now >= deadline {
                return stayedOnSource ? .unchanged : .unconfirmed
            }
            try? await Task.sleep(for: .milliseconds(20))
        }
        return .unconfirmed
    }
}
