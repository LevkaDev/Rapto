//
//  DesktopCommandReply.swift
//  Rapto
//

import Foundation

/// A CLI command may fail during validation, finish immediately, or hand its
/// reply to a switch or move. URL actions and hotkeys never wait on the socket.
@MainActor
final class DesktopCommandReply {
    private var continuation: CheckedContinuation<RaptoControlResponse, Never>?
    private var cancelOperation: (() -> Void)?

    func run(_ start: () -> RaptoControlResponse) async -> RaptoControlResponse {
        await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                self.continuation = continuation
                guard !Task.isCancelled else {
                    cancel()
                    return
                }
                let immediate = start()
                if cancelOperation == nil { finish(immediate) }
            }
        } onCancel: {
            Task { @MainActor in self.cancel() }
        }
    }

    func waitForResult(onCancel: @escaping () -> Void) {
        cancelOperation = onCancel
    }

    private func cancel() {
        let abort = cancelOperation
        finish(.failure("Desktop command cancelled."))
        abort?()
    }

    func finish(_ response: RaptoControlResponse) {
        guard let continuation else { return }
        self.continuation = nil
        cancelOperation = nil
        continuation.resume(returning: response)
    }
}

/// The mouse release and the return to the original desktop can finish in
/// either order. The CLI needs both outcomes, even when the bar is hidden.
@MainActor
final class DesktopMoveConfirmation {
    let reply: DesktopCommandReply
    let handle: SpaceBarNavigationHandle
    let window: SpaceBarWindowRef
    let displayID: String
    let target: UInt64
    let home: UInt64
    let destination: String
    var token: SpaceBarMoveLifecycle.MoveToken?
    var remoteSource: UInt64?
    var sourceGeneration: Int?
    var landed: Bool?
    var returnedHome: Bool?

    init(reply: DesktopCommandReply, handle: SpaceBarNavigationHandle, window: SpaceBarWindowRef,
         displayID: String, target: UInt64, home: UInt64, destination: String) {
        self.reply = reply
        self.handle = handle
        self.window = window
        self.displayID = displayID
        self.target = target
        self.home = home
        self.destination = destination
        if home == target { returnedHome = true }
    }
}
