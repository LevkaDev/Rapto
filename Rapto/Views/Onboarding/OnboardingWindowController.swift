//
//  OnboardingWindowController.swift
//  Rapto
//
//  Window controller for first-launch onboarding.
//

import SwiftUI
import AppKit

@MainActor
final class OnboardingWindowController: NSObject, NSWindowDelegate {
    
    static let shared = OnboardingWindowController()
    
    private var window: NSWindow?
    private var hostingController: NSHostingController<AnyView>?
    private weak var appState: AppState?
    private var activationObserver: NSObjectProtocol?
    
    private override init() { super.init() }
    
    func show(appState: AppState) {
        if let existingWindow = window {
            existingWindow.makeKeyAndOrderFront(nil)
            NSApp.activate()
            return
        }
        
        let onboardingView = OnboardingView(
            onComplete: { [weak self] in
                self?.close()
                appState.completeOnboarding(launchingTour: false)
            },
            onStartTour: { [weak self] mode, alreadyArranged in
                self?.close()
                appState.completeOnboarding(launchingTour: true)
                InteractiveTourController.shared.start(
                    appState: appState,
                    mode: mode,
                    alreadyArranged: alreadyArranged
                )
            }
        )
        .environmentObject(appState)
        
        let controller = NSHostingController(rootView: AnyView(onboardingView))
        controller.sizingOptions = []
        hostingController = controller
        
        let size = NSSize(width: 720, height: 620)
        let newWindow = NSWindow(contentViewController: controller)
        newWindow.title = "Welcome to Rapto"
        newWindow.appearance = NSAppearance(named: .darkAqua)
        newWindow.backgroundColor = WindowFlowThemeTokens.windowBackground
        // The atmospheric Window Flow sky runs edge-to-edge under the transparent title bar
        newWindow.styleMask = [.titled, .closable, .miniaturizable, .fullSizeContentView]
        newWindow.titlebarAppearsTransparent = true
        newWindow.titleVisibility = .hidden
        newWindow.isMovableByWindowBackground = true
        newWindow.setContentSize(size)
        newWindow.minSize = size
        newWindow.maxSize = size
        newWindow.center()
        newWindow.isReleasedWhenClosed = false
        
        // Keep setup visible without taking keyboard focus back from the app the user clicked.
        newWindow.hidesOnDeactivate = false
        newWindow.level = .floating
        activationObserver = NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.didActivateApplicationNotification,
            object: nil,
            queue: .main
        ) { [weak newWindow] notification in
            MainActor.assumeIsolated {
                guard let newWindow else { return }
                let app = notification.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication
                let level = Self.level(forFrontmostApp: app?.bundleIdentifier)
                guard newWindow.level != level else { return }
                newWindow.level = level
                // Changing levels alone can leave setup in front of an already open Settings window.
                if level == .normal, newWindow.isVisible, !newWindow.isMiniaturized {
                    newWindow.orderBack(nil)
                }
            }
        }
        
        // Showing it again from another desktop brings it there instead of raising it where it was opened
        newWindow.collectionBehavior = [.moveToActiveSpace]

        self.appState = appState
        newWindow.delegate = self
        self.window = newWindow
        newWindow.makeKeyAndOrderFront(nil)
        NSApp.activate()
    }
    
    static func level(forFrontmostApp bundleID: String?) -> NSWindow.Level {
        switch bundleID {
        case "com.apple.systempreferences", "com.apple.SecurityAgent",
             "com.apple.UserNotificationCenter", "com.apple.coreservices.uiagent":
            .normal
        default:
            .floating
        }
    }

    func close() {
        window?.close()
    }
    
    func windowDidBecomeKey(_ notification: Notification) {
        // Returning to setup from System Settings also works when Rapto is a menu bar app.
        guard let window, window.level != .floating else { return }
        window.level = .floating
    }

    func windowWillClose(_ notification: Notification) {
        if let activationObserver {
            NSWorkspace.shared.notificationCenter.removeObserver(activationObserver)
        }
        activationObserver = nil
        window = nil
        hostingController = nil
        // Closing with the red button leaves the user's setup and completion state alone.
        appState?.isOnboardingVisible = false
        appState = nil
    }
}
