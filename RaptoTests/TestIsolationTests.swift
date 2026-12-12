//
//  TestIsolationTests.swift
//  RaptoTests
//
//  Guards against unit tests writing to the user's debug.log or starting
//  live hotkeys, window watchers, and SpaceManager observers.
//

import CoreGraphics
import Testing
import Foundation
@testable import Rapto

@MainActor
@Suite("Test Isolation Tests")
struct TestIsolationTests {

    @Test("FileLogger allows file logging outside tests and blocks it under XCTest")
    func fileLoggerEnvironmentGuard() {
        #expect(FileLogger.allowsFileLogging(environment: [:]))
        #expect(!FileLogger.allowsFileLogging(environment: ["XCTestConfigurationFilePath": "/tmp/test.xctestconfiguration"]))
    }

    @Test("FileLogger refuses to write to debug.log while running unit tests")
    func fileLoggerStaysDisabledInTests() {
        let wasEnabled = FileLogger.shared.isEnabled
        defer {
            FileLogger.shared.isEnabled = wasEnabled
        }

        FileLogger.shared.isEnabled = true
        #expect(!FileLogger.shared.isEnabled)
    }

    @Test("AppState created in tests stays idle without registering hotkeys or starting services")
    func appStateDoesNotStartLiveServicesInTests() {
        let appState = AppState()

        #expect(!appState.startsServices)
        #expect(!appState.hasFinishedLaunchSetup)
        #expect(appState.hotkeyManager.registeredActions.isEmpty)
        #expect(!appState.hotkeyManager.hasGroupCyclingHotkey)
        #expect(appState.spaceManager.currentSpaceID == "default-space")
        #expect(appState.dragSnapService == nil)
        #expect(appState.autoTilingService == nil)
        #expect(appState.windowHighlightService == nil)
        #expect(!appState.accessibilityService.allowsWindowControl)
    }

    @Test("AccessibilityService allows window control outside tests and blocks mutations under XCTest")
    func accessibilityServiceBlocksWindowControlInTests() {
        #expect(AccessibilityService.allowsWindowControl(environment: [:]))
        #expect(!AccessibilityService.allowsWindowControl(environment: ["XCTestConfigurationFilePath": "/tmp/test.xctestconfiguration"]))

        let service = AccessibilityService()
        #expect(!service.allowsWindowControl)

        let dummyWindow = WindowInfo(
            windowID: 1,
            ownerPID: ProcessInfo.processInfo.processIdentifier,
            title: "Dummy",
            ownerName: "TestApp",
            frame: CGRect(x: 0, y: 0, width: 400, height: 300)
        )
        #expect(!service.setWindowPosition(dummyWindow, position: CGPoint(x: 10, y: 10)))
        #expect(!service.setWindowSize(dummyWindow, size: CGSize(width: 500, height: 400)))
        #expect(service.setWindowPositionAndSize(dummyWindow, position: .zero, size: CGSize(width: 500, height: 400)) == (false, false))
        #expect(!service.setWindowFrame(dummyWindow, frame: CGRect(x: 0, y: 0, width: 500, height: 400)))
        #expect(service.batchSetWindowFrames([.init(window: dummyWindow, axWindow: nil, frame: CGRect(x: 0, y: 0, width: 500, height: 400))]).isEmpty)
        #expect(!service.minimizeWindow(dummyWindow))
        #expect(!service.closeWindow(dummyWindow))
        #expect(!service.raiseWindow(dummyWindow))
        #expect(!service.raiseNonFrontmostWindowAtPosition(dummyWindow))
        #expect(!service.raiseWindowByZOrder(dummyWindow))
    }
}
