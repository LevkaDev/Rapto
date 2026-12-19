import CoreGraphics
import Foundation

/// A missing value is explicit in the wire format, including an empty slot's primary.
@propertyWrapper
nonisolated struct SnapshotField<Value: Encodable & Equatable & Sendable>: Encodable, Equatable, Sendable {
    var wrappedValue: Value?

    init(wrappedValue: Value?) {
        self.wrappedValue = wrappedValue
    }

    func encode(to encoder: Encoder) throws {
        var container = encoder.singleValueContainer()
        try container.encode(wrappedValue)
    }
}

/// The comparable part of a snapshot contains no window titles, images or temporary model UUIDs.
nonisolated struct RaptoSnapshotState: Equatable, Sendable {
    struct Settings: Encodable, Equatable, Sendable {
        let windowGap: CGFloat
        let screenEdgeGap: CGFloat
    }

    struct Window: Encodable, Equatable, Sendable {
        let windowID: CGWindowID
        let pid: pid_t
        @SnapshotField var bundleID: String?
        let floating: Bool
    }

    struct Region: Encodable, Equatable, Sendable {
        let number: Int
        let frame: [CGFloat]
        @SnapshotField var windowIDs: [CGWindowID]?
        @SnapshotField var primaryWindowID: CGWindowID?
    }

    struct Display: Encodable, Equatable, Sendable {
        let id: String
        let visibleFrame: [CGFloat]
        let scale: CGFloat
        @SnapshotField var desktop: Int?
        @SnapshotField var desktopID: String?
        @SnapshotField var mode: String?
        @SnapshotField var layoutID: UUID?
        @SnapshotField var slots: [Region]?
        @SnapshotField var windows: [Window]?
        var partialWindows = false

        enum CodingKeys: CodingKey {
            case id, visibleFrame, scale, desktop, desktopID, mode, layoutID, slots, windows
        }

        func unknownPaths(at index: Int) -> [String] {
            var fields: [String] = []
            if desktop == nil { fields.append("desktop") }
            if desktopID == nil { fields.append("desktopID") }
            if mode == nil { fields.append("mode") }
            if layoutID == nil && slots == nil { fields.append("layoutID") }
            if slots == nil { fields.append("slots") }
            for (i, slot) in (slots ?? []).enumerated() where slot.windowIDs == nil {
                fields.append("slots[\(i)].windowIDs")
                fields.append("slots[\(i)].primaryWindowID")
            }
            if windows == nil || partialWindows { fields.append("windows") }
            for (i, window) in (windows ?? []).enumerated() where window.bundleID == nil {
                fields.append("windows[\(i)].bundleID")
            }
            return fields.map { "displays[\(index)].\($0)" }
        }
    }

    let paused: Bool
    let settings: Settings
    let displays: [Display]

    init(paused: Bool, settings: Settings, displays: [Display]) {
        self.paused = paused
        self.settings = settings
        self.displays = displays.sorted { $0.id < $1.id }
    }

    fileprivate struct Payload: Encodable {
        let schemaVersion = 1
        let sessionID: UUID
        let revision: UInt64
        let version: String
        let build: String
        @SnapshotField var bundleID: String?
        let paused: Bool
        let settings: RaptoSnapshotState.Settings
        // The layout's primary window is not a measurement of macOS keyboard focus.
        @SnapshotField var focusedWindowID: CGWindowID? = nil
        let unknown: [String]
        let displays: [RaptoSnapshotState.Display]

        func response() -> RaptoControlResponse {
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.sortedKeys]
            do {
                let data = try encoder.encode(self)
                let reply = RaptoControlResponse.success(String(decoding: data, as: UTF8.self) + "\n")
                // The socket wraps stdout in a second JSON string and terminates the reply with a newline.
                guard try encoder.encode(reply).count < RaptoControlClient.maxResponseBytes else {
                    return SnapshotError.failure("responseTooLarge", "Snapshot exceeds the reply limit.")
                }
                return reply
            } catch {
                return SnapshotError.failure("encodingFailed", "Could not encode the snapshot.")
            }
        }
    }
}

@MainActor
final class RaptoSnapshotSession {
    private let id = UUID()
    private var revision: UInt64 = 0
    private var lastState: RaptoSnapshotState?

    func response(
        to state: RaptoSnapshotState, displayID: String?, version: String, build: String, bundleID: String?
    ) -> RaptoControlResponse {
        let displays = state.displays.filter { displayID == nil || $0.id == displayID }
        if let displayID, displays.isEmpty {
            return SnapshotError.failure("notFound", "Display is not connected.", displayID: displayID)
        }
        guard Set(displays.map(\.id)).count == displays.count else {
            return SnapshotError.failure("ambiguousTarget", "Display ID is ambiguous.", displayID: displayID)
        }
        // Filter only the output. A change on a different screen is still a new revision.
        let next = state == lastState ? revision : revision + 1
        var unknown = ["focusedWindowID"]
        if bundleID == nil { unknown.append("bundleID") }
        for (index, display) in displays.enumerated() {
            unknown += display.unknownPaths(at: index)
        }
        let payload = RaptoSnapshotState.Payload(
            sessionID: id, revision: next, version: version, build: build, bundleID: bundleID,
            paused: state.paused, settings: state.settings, unknown: unknown, displays: displays
        )
        let response = payload.response()
        if response.ok {
            lastState = state
            revision = next
        }
        return response
    }
}
