//
//  RaptoControlServer.swift
//  Rapto
//
//  Owner-only (`0600`) local Unix domain socket server allowing the bundled `rapto` CLI
//  to query and control the running Rapto app without opening a network port or requiring
//  macOS Automation prompts.
//

import Foundation
import Darwin

nonisolated final class RaptoControlServer: @unchecked Sendable {
    typealias Handler = @MainActor @Sendable (RaptoControlRequest) async -> RaptoControlResponse

    let socketPath: String
    let handlerTimeout: TimeInterval?

    private let queue = DispatchQueue(label: "app.rapto.control-server")
    private let handler: Handler
    private var serverFD: Int32 = -1
    private var acceptSource: DispatchSourceRead?

    private static let maxRequestBytes = 64 * 1024
    private static let readTimeoutSeconds = 2
    /// Kept strictly shorter than `RaptoControlClient.defaultReadTimeoutSeconds` (12s)
    /// so the CLI receives the server's timeout response instead of timing out blindly.
    static let defaultHandlerTimeoutSeconds: TimeInterval = 10

    init(
        socketPath: String = RaptoControlPaths.socketPath(),
        handlerTimeout: TimeInterval? = nil,
        handler: @escaping Handler
    ) {
        self.socketPath = socketPath
        self.handlerTimeout = handlerTimeout.map { max(0.05, $0) }
        self.handler = handler
    }

    deinit {
        stop()
    }

    @discardableResult
    func start() -> Bool {
        queue.sync {
            guard serverFD < 0 else { return true }

            let directory = URL(fileURLWithPath: socketPath).deletingLastPathComponent()
            try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            unlink(socketPath)

            let fd = socket(AF_UNIX, SOCK_STREAM, 0)
            guard fd >= 0 else { return false }

            var noSigPipe: Int32 = 1
            setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &noSigPipe, socklen_t(MemoryLayout<Int32>.size))

            var addr = sockaddr_un()
            addr.sun_family = sa_family_t(AF_UNIX)
            let pathBytes = Array(socketPath.utf8CString)
            guard pathBytes.count <= MemoryLayout.size(ofValue: addr.sun_path) else {
                close(fd)
                return false
            }
            withUnsafeMutableBytes(of: &addr.sun_path) { rawBuffer in
                rawBuffer.copyBytes(from: pathBytes.map { UInt8(bitPattern: $0) })
            }

            let bindResult = withUnsafePointer(to: &addr) { ptr in
                ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sockPtr in
                    bind(fd, sockPtr, socklen_t(MemoryLayout<sockaddr_un>.size))
                }
            }
            guard bindResult == 0 else {
                close(fd)
                return false
            }

            // Restrict socket access strictly to the logged-in user.
            chmod(socketPath, 0o600)

            guard listen(fd, 16) == 0 else {
                close(fd)
                unlink(socketPath)
                return false
            }

            let flags = fcntl(fd, F_GETFL, 0)
            if flags >= 0 {
                _ = fcntl(fd, F_SETFL, flags | O_NONBLOCK)
            }

            serverFD = fd
            let source = DispatchSource.makeReadSource(fileDescriptor: fd, queue: queue)
            source.setEventHandler { [weak self] in
                self?.acceptPendingConnections()
            }
            source.setCancelHandler { [fd] in
                close(fd)
            }
            acceptSource = source
            source.resume()
            return true
        }
    }

    func stop() {
        queue.sync {
            if let source = acceptSource {
                acceptSource = nil
                source.cancel()
            } else if serverFD >= 0 {
                close(serverFD)
            }
            serverFD = -1
            unlink(socketPath)
        }
    }

    private func acceptPendingConnections() {
        while serverFD >= 0 {
            let clientFD = accept(serverFD, nil, nil)
            if clientFD < 0 {
                if errno == EAGAIN || errno == EWOULDBLOCK {
                    break
                }
                break
            }

            // macOS accepted sockets inherit O_NONBLOCK from the listening socket; clear it so SO_RCVTIMEO applies cleanly.
            let clientFlags = fcntl(clientFD, F_GETFL, 0)
            if clientFlags >= 0 {
                _ = fcntl(clientFD, F_SETFL, clientFlags & ~O_NONBLOCK)
            }

            var noSigPipe: Int32 = 1
            setsockopt(clientFD, SOL_SOCKET, SO_NOSIGPIPE, &noSigPipe, socklen_t(MemoryLayout<Int32>.size))

            var timeout = timeval(tv_sec: Self.readTimeoutSeconds, tv_usec: 0)
            setsockopt(clientFD, SOL_SOCKET, SO_RCVTIMEO, &timeout, socklen_t(MemoryLayout<timeval>.size))
            setsockopt(clientFD, SOL_SOCKET, SO_SNDTIMEO, &timeout, socklen_t(MemoryLayout<timeval>.size))

            let handler = self.handler
            let handlerTimeout = self.handlerTimeout
            DispatchQueue.global(qos: .userInitiated).async {
                Self.serveClient(fd: clientFD, handler: handler, handlerTimeout: handlerTimeout)
            }
        }
    }

    private static func serveClient(fd: Int32, handler: @escaping Handler, handlerTimeout: TimeInterval?) {
        guard let requestData = readLine(from: fd) else {
            send(response: .failure("Empty or invalid request."), to: fd)
            close(fd)
            return
        }

        let request: RaptoControlRequest
        do {
            request = try JSONDecoder().decode(RaptoControlRequest.self, from: requestData)
        } catch {
            send(response: .failure("Malformed control request."), to: fd)
            close(fd)
            return
        }

        final class ReplySlot: @unchecked Sendable {
            private let lock = NSLock()
            private var response: RaptoControlResponse?
            private var didTimeOut = false

            func store(_ value: RaptoControlResponse) {
                lock.lock()
                defer { lock.unlock() }
                guard !didTimeOut else { return }
                response = value
            }

            func takeOrMarkTimedOut() -> RaptoControlResponse? {
                lock.lock()
                defer { lock.unlock() }
                if let response {
                    return response
                }
                didTimeOut = true
                return nil
            }
        }

        let semaphore = DispatchSemaphore(value: 0)
        let replySlot = ReplySlot()
        let task = Task { @MainActor in
            guard !Task.isCancelled else { return }
            replySlot.store(await handler(request))
            semaphore.signal()
        }

        let handlerTimeout = handlerTimeout ?? (defaultHandlerTimeoutSeconds + request.additionalWait)
        let waitResult = semaphore.wait(timeout: .now() + handlerTimeout)
        let response: RaptoControlResponse
        if let reply = replySlot.takeOrMarkTimedOut() {
            response = reply
        } else if waitResult == .timedOut {
            task.cancel()
            response = request.isStrictJSON
                ? RaptoJSONError.failure("timeout", "Timed out. Check the current state before continuing.")
                : .failure("Timed out waiting for Rapto to finish the command.")
        } else {
            response = .failure("Internal error.")
        }

        send(response: response, to: fd)
        close(fd)
    }

    private static func readLine(from fd: Int32) -> Data? {
        var buffer = Data()
        var chunk = [UInt8](repeating: 0, count: 4096)
        while buffer.count < maxRequestBytes {
            let count = read(fd, &chunk, chunk.count)
            if count < 0 {
                if errno == EINTR { continue }
                return nil
            }
            if count == 0 { break }
            buffer.append(chunk, count: count)
            if let newlineIndex = buffer.firstIndex(of: 0x0A) {
                return buffer.prefix(upTo: newlineIndex)
            }
        }
        return buffer.isEmpty ? nil : buffer
    }

    private static func send(response: RaptoControlResponse, to fd: Int32) {
        guard var data = try? JSONEncoder().encode(response) else { return }
        data.append(0x0A)
        data.withUnsafeBytes { rawBuffer in
            guard let base = rawBuffer.baseAddress else { return }
            var totalSent = 0
            while totalSent < data.count {
                let written = write(fd, base.advanced(by: totalSent), data.count - totalSent)
                if written <= 0 {
                    if written < 0 && errno == EINTR { continue }
                    break
                }
                totalSent += written
            }
        }
    }
}
