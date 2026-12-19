//
//  RaptoControlClient.swift
//  Rapto
//
//  Shared Unix domain socket wire types, socket path resolution, and client transport
//  used by both the `rapto` CLI binary and the main app / test target.
//

import Foundation
import Darwin

nonisolated struct RaptoControlRequest: Codable, Sendable, Equatable {
    let argv: [String]

    /// A remote move may need two desktop switches (up to five seconds each)
    /// in addition to waking the app, finding a grab point and verifying the drag.
    var additionalWait: TimeInterval {
        switch argv.first?.lowercased() {
        case "move-to-space", "move-to-desktop": return 12
        default: return 0
        }
    }
}

nonisolated struct RaptoControlResponse: Codable, Sendable, Equatable {
    let ok: Bool
    let exitCode: Int32
    let stdout: String
    let stderr: String

    static func success(_ output: String = "") -> RaptoControlResponse {
        RaptoControlResponse(ok: true, exitCode: 0, stdout: output, stderr: "")
    }

    static func failure(_ message: String, exitCode: Int32 = 1) -> RaptoControlResponse {
        let normalized = message.hasSuffix("\n") ? message : "\(message)\n"
        return RaptoControlResponse(ok: false, exitCode: exitCode, stdout: "", stderr: normalized)
    }
}

/// Only snapshot uses a versioned JSON error on stderr. Older commands keep their text errors.
nonisolated struct SnapshotError: Codable {
    let schemaVersion: Int
    let code: String
    let message: String
    let displayID: String?

    static func failure(_ code: String, _ message: String, displayID: String? = nil, exitCode: Int32 = 1) -> RaptoControlResponse {
        let error = Self(schemaVersion: 1, code: code, message: message, displayID: displayID)
        guard let data = try? JSONEncoder().encode(error) else {
            return .failure(#"{"schemaVersion":1,"code":"encodingFailed","message":"Could not encode error."}"#)
        }
        return .failure(String(decoding: data, as: UTF8.self), exitCode: exitCode)
    }
}

nonisolated enum RaptoControlPaths {
    static let releaseBundleID = "app.rapto.mac"
    static let debugBundleID = "app.rapto.mac.debug"
    /// `sockaddr_un.sun_path` holds 104 bytes on macOS including the trailing NUL.
    static let maxUnixSocketPathBytes = 103

    static func socketFilename(forBundleID bundleID: String?) -> String {
        bundleID == debugBundleID ? "control-debug.sock" : "control.sock"
    }

    static func socketPath(
        bundleID: String? = Bundle.main.bundleIdentifier,
        homeDirectory: URL = FileManager.default.homeDirectoryForCurrentUser,
        uid: uid_t = getuid()
    ) -> String {
        let filename = socketFilename(forBundleID: bundleID)
        let preferred = homeDirectory
            .appendingPathComponent("Library/Application Support/Rapto", isDirectory: true)
            .appendingPathComponent(filename)
            .path
        if preferred.utf8.count <= maxUnixSocketPathBytes {
            return preferred
        }
        let suffix = bundleID == debugBundleID ? "debug" : "release"
        return "/tmp/rapto-\(uid)-\(suffix).sock"
    }
}

nonisolated enum RaptoControlClient {
    /// Strictly longer than `RaptoControlServer.defaultHandlerTimeoutSeconds` (10s)
    /// so a clean server-side timeout response reaches the CLI before the socket read times out.
    static let defaultReadTimeoutSeconds: TimeInterval = 12
    static let defaultSendTimeoutSeconds: TimeInterval = 5
    static let maxResponseBytes = 4 * 1024 * 1024

    enum SocketTarget: Equatable, Sendable {
        case explicitSocket(String)
        case explicitDebug(String)
        case explicitRelease(String)
        case auto(primary: String, fallback: String)

        var candidatePaths: [String] {
            switch self {
            case .explicitSocket(let path), .explicitDebug(let path), .explicitRelease(let path):
                return [path]
            case .auto(let primary, let fallback):
                return [primary, fallback]
            }
        }

        var notRunningMessage: String {
            switch self {
            case .explicitSocket(let path):
                return "Could not connect to Rapto socket at \(path)."
            case .explicitDebug:
                return "Rapto Debug is not running."
            case .explicitRelease, .auto:
                return "Rapto is not running. Start it with: open -a Rapto"
            }
        }
    }

    enum SendOutcome: Equatable, Sendable {
        case response(RaptoControlResponse)
        /// Pre-connect failure (socket missing, not listening, invalid path). Safe to try a fallback candidate.
        case unavailable
        /// Connected to a running Rapto instance, then writing the request failed. Never retry another instance.
        case sendFailed(String)
        /// Request was written, but the reply did not finish before the read timeout. Never retry another instance.
        case responseTimedOut
        /// Request was written, then the connection closed or returned unreadable/malformed data. Never retry another instance.
        case responseLost(String)
    }

    static func resolveSocketTarget(
        environment: [String: String],
        executablePath: String,
        homeDirectory: URL = FileManager.default.homeDirectoryForCurrentUser,
        uid: uid_t = getuid()
    ) -> SocketTarget {
        if let override = environment["RAPTO_SOCKET"]?.trimmingCharacters(in: .whitespacesAndNewlines),
           !override.isEmpty {
            return .explicitSocket(override)
        }

        let releasePath = RaptoControlPaths.socketPath(
            bundleID: RaptoControlPaths.releaseBundleID,
            homeDirectory: homeDirectory,
            uid: uid
        )
        let debugPath = RaptoControlPaths.socketPath(
            bundleID: RaptoControlPaths.debugBundleID,
            homeDirectory: homeDirectory,
            uid: uid
        )

        if let rawDebug = environment["RAPTO_DEBUG"]?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased(),
           !rawDebug.isEmpty {
            switch rawDebug {
            case "1", "true", "yes", "on":
                return .explicitDebug(debugPath)
            case "0", "false", "no", "off":
                return .explicitRelease(releasePath)
            default:
                break
            }
        }

        if executablePath.contains("Rapto Debug.app") || executablePath.contains("/Build/Products/Debug/") {
            return .explicitDebug(debugPath)
        }

        return .auto(primary: releasePath, fallback: debugPath)
    }

    static func send(
        arguments: [String],
        to target: SocketTarget,
        readTimeout: TimeInterval? = nil,
        sendTimeout: TimeInterval = defaultSendTimeoutSeconds
    ) -> RaptoControlResponse {
        send(
            arguments: arguments,
            candidatePaths: target.candidatePaths,
            notRunningMessage: target.notRunningMessage,
            readTimeout: readTimeout,
            sendTimeout: sendTimeout
        )
    }

    static func send(
        arguments: [String],
        candidatePaths: [String],
        notRunningMessage: String,
        readTimeout: TimeInterval? = nil,
        sendTimeout: TimeInterval = defaultSendTimeoutSeconds
    ) -> RaptoControlResponse {
        let snapshot = arguments.first?.lowercased() == "snapshot" && arguments.contains("--json")
        for path in candidatePaths {
            switch sendRequest(arguments, toSocket: path, readTimeout: readTimeout, sendTimeout: sendTimeout) {
            case .response(let response):
                return snapshot ? checkedSnapshot(response) : response
            case .unavailable:
                continue
            case .sendFailed(let reason):
                if snapshot { return SnapshotError.failure("outcomeUnknown", "Could not send the snapshot request.") }
                return .failure("Connected to Rapto, but sending the command failed (\(reason)). The command result is unknown.")
            case .responseTimedOut:
                if snapshot { return SnapshotError.failure("timeout", "Timed out waiting for a snapshot.") }
                return .failure("Sent command to Rapto, but timed out waiting for a reply. The command may still have run.")
            case .responseLost(let reason):
                if snapshot { return SnapshotError.failure("outcomeUnknown", "Did not receive a complete snapshot.") }
                return .failure("Sent command to Rapto, but did not receive a valid reply (\(reason)). The command result is unknown.")
            }
        }
        return snapshot ? SnapshotError.failure("unavailable", "Could not connect to Rapto.") : .failure(notRunningMessage)
    }

    private static func checkedSnapshot(_ response: RaptoControlResponse) -> RaptoControlResponse {
        let decoder = JSONDecoder()
        if response.ok {
            struct Header: Decodable { let schemaVersion: Int }
            guard let header = try? decoder.decode(Header.self, from: Data(response.stdout.utf8)),
                  header.schemaVersion == 1 else {
                return SnapshotError.failure("unsupported", "Unsupported snapshot format.")
            }
            return response
        }
        if let error = try? decoder.decode(SnapshotError.self, from: Data(response.stderr.utf8)),
           error.schemaVersion == 1 {
            return response
        }
        // Older apps reject the new verb with their plain-text usage error.
        if response.exitCode == 2 {
            return SnapshotError.failure("unsupported", "This version of Rapto does not support snapshot.")
        }
        let code = response.stderr.hasPrefix("Timed out") ? "timeout" : "outcomeUnknown"
        return SnapshotError.failure(code, "Rapto could not return a snapshot.")
    }

    static func sendRequest(
        _ args: [String],
        toSocket path: String,
        readTimeout: TimeInterval? = nil,
        sendTimeout: TimeInterval = defaultSendTimeoutSeconds
    ) -> SendOutcome {
        let request = RaptoControlRequest(argv: args)
        let readTimeout = readTimeout ?? (defaultReadTimeoutSeconds + request.additionalWait)
        guard var payload = try? JSONEncoder().encode(request) else {
            return .sendFailed("could not encode request")
        }
        payload.append(0x0A)

        var addr = sockaddr_un()
        addr.sun_family = sa_family_t(AF_UNIX)
        let pathBytes = Array(path.utf8CString)
        guard pathBytes.count <= MemoryLayout.size(ofValue: addr.sun_path) else {
            return .unavailable
        }
        withUnsafeMutableBytes(of: &addr.sun_path) { rawBuffer in
            rawBuffer.copyBytes(from: pathBytes.map { UInt8(bitPattern: $0) })
        }

        let fd = socket(AF_UNIX, SOCK_STREAM, 0)
        guard fd >= 0 else { return .unavailable }
        defer { close(fd) }

        var noSigPipe: Int32 = 1
        setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &noSigPipe, socklen_t(MemoryLayout<Int32>.size))

        var rcvTimeout = makeTimeval(seconds: readTimeout)
        var sndTimeout = makeTimeval(seconds: sendTimeout)
        setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &rcvTimeout, socklen_t(MemoryLayout<timeval>.size))
        setsockopt(fd, SOL_SOCKET, SO_SNDTIMEO, &sndTimeout, socklen_t(MemoryLayout<timeval>.size))

        let connected = withUnsafePointer(to: &addr) { ptr in
            ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sockPtr in
                connect(fd, sockPtr, socklen_t(MemoryLayout<sockaddr_un>.size))
            }
        }
        guard connected == 0 else { return .unavailable }

        let writeFailure: String? = payload.withUnsafeBytes { rawBuffer in
            guard let base = rawBuffer.baseAddress else { return "empty request buffer" }
            var total = 0
            while total < payload.count {
                let written = write(fd, base.advanced(by: total), payload.count - total)
                if written < 0 {
                    let err = errno
                    if err == EINTR { continue }
                    return posixErrorString(err)
                }
                if written == 0 {
                    return "connection closed"
                }
                total += written
            }
            return nil
        }
        if let writeFailure {
            return .sendFailed(writeFailure)
        }

        let clampedReadTimeout = max(0.05, readTimeout)
        let deadlineNs = DispatchTime.now().uptimeNanoseconds &+ UInt64(clampedReadTimeout * 1_000_000_000)

        var responseData = Data()
        var chunk = [UInt8](repeating: 0, count: 4096)
        var sawNewline = false

        while responseData.count < maxResponseBytes {
            let nowNs = DispatchTime.now().uptimeNanoseconds
            if nowNs >= deadlineNs {
                return .responseTimedOut
            }
            let remainingSeconds = Double(deadlineNs - nowNs) / 1_000_000_000
            var remainingTimeval = makeTimeval(seconds: remainingSeconds)
            setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &remainingTimeval, socklen_t(MemoryLayout<timeval>.size))

            let count = read(fd, &chunk, min(chunk.count, maxResponseBytes - responseData.count))
            if count < 0 {
                let err = errno
                if err == EINTR { continue }
                if err == EAGAIN || err == EWOULDBLOCK {
                    return .responseTimedOut
                }
                return .responseLost(posixErrorString(err))
            }
            if count == 0 { break }
            // Re-scanning the accumulated reply on each read can time out before a large
            // snapshot reaches the size limit. Only the new bytes can contain a newline.
            if let newlineIndex = chunk.prefix(count).firstIndex(of: 0x0A) {
                responseData.append(chunk, count: newlineIndex)
                sawNewline = true
                break
            }
            responseData.append(chunk, count: count)
        }

        if responseData.isEmpty {
            return .responseLost("connection closed before reply")
        }
        if !sawNewline && responseData.count >= maxResponseBytes {
            return .responseLost("reply exceeded size limit")
        }
        guard let decoded = try? JSONDecoder().decode(RaptoControlResponse.self, from: responseData) else {
            return .responseLost("malformed reply")
        }
        return .response(decoded)
    }

    private static func makeTimeval(seconds: TimeInterval) -> timeval {
        let clamped = max(0.05, seconds)
        let wholeSeconds = Int(clamped)
        let microseconds = Int32((clamped - Double(wholeSeconds)) * 1_000_000)
        return timeval(tv_sec: wholeSeconds, tv_usec: microseconds)
    }

    private static func posixErrorString(_ code: Int32) -> String {
        if let cString = strerror(code) {
            return String(cString: cString)
        }
        return "errno \(code)"
    }
}
