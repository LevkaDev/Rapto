//
//  TOMLHelper.swift
//  Rapto
//

import Darwin
import Foundation

/// Asks the command line tool inside this app bundle to parse TOML. The app never links the
/// parser and never trusts a tool found anywhere else, a shell, or its own socket for this.
nonisolated enum TOMLHelper {
    enum Failure: Error, Equatable {
        /// The tool is missing, is not a plain executable file or could not be started
        case unavailable
        case timedOut
        /// The tool ended badly or answered in another format or version
        case badReply
        /// The tool read the text and refused it
        case rejected(TOMLTreeReply.Failure)
    }

    static var bundled: URL { Bundle.main.bundleURL.appendingPathComponent("Contents/Helpers/rapto") }

    /// Blocks until the tool answers or the time is up. Call it off the main actor.
    static func parse(_ text: Data, helper: URL = bundled, timeout: TimeInterval = 2) throws(Failure) -> TOMLNode {
        // The tool would refuse it too. Do not start a process to learn that.
        guard text.count <= TOMLTreeReply.maxInputBytes else { throw .rejected(.init(kind: .size)) }
        var info = stat()
        guard lstat(helper.path, &info) == 0, info.st_mode & S_IFMT == S_IFREG, info.st_mode & 0o111 != 0 else {
            throw .unavailable
        }

        let process = Process()
        process.executableURL = helper
        process.arguments = [TOMLTreeReply.command]
        process.environment = [:]
        process.currentDirectoryURL = URL(fileURLWithPath: "/")
        let input = Pipe(), output = Pipe()
        process.standardInput = input
        process.standardOutput = output
        process.standardError = FileHandle.nullDevice
        do {
            try process.run()
        } catch {
            throw .unavailable
        }

        let state = State()
        // A stuck tool may not answer a polite request. Its closed pipes end the read below.
        let watchdog = DispatchWorkItem { state.stop(process, timedOut: true) }
        DispatchQueue.global(qos: .userInitiated).asyncAfter(deadline: .now() + timeout, execute: watchdog)
        defer { watchdog.cancel() }

        // The tool can exit before reading everything. A write to its closed pipe must fail
        // with an error instead of ending the app with SIGPIPE.
        let writer = input.fileHandleForWriting
        _ = fcntl(writer.fileDescriptor, F_SETNOSIGPIPE, 1)
        DispatchQueue.global(qos: .userInitiated).async {
            try? writer.write(contentsOf: text)
            try? writer.close()
        }

        // JSON spells out the kind of every value, so a reply is several times its input.
        let limit = 16 * TOMLTreeReply.maxInputBytes
        var reply = Data()
        let reader = output.fileHandleForReading
        while let chunk = try? reader.read(upToCount: 65536), !chunk.isEmpty {
            reply.append(chunk)
            if reply.count > limit {
                state.stop(process, timedOut: false)
                break
            }
        }
        try? reader.close()
        process.waitUntilExit()

        if state.timedOut { throw .timedOut }
        guard reply.count <= limit, process.terminationReason == .exit, process.terminationStatus == 0,
              let decoded = try? JSONDecoder().decode(TOMLTreeReply.self, from: reply),
              decoded.format == TOMLTreeReply.format, decoded.version == TOMLTreeReply.version else {
            throw .badReply
        }
        switch (decoded.root, decoded.failure) {
        case (.table(let members)?, nil): return .table(members)
        case (nil, let failure?): throw .rejected(failure)
        default: throw .badReply
        }
    }

    /// The watchdog and the reader can both want the tool gone. It is stopped once, and only
    /// while it is known to be running: a number of a process that has ended can belong to another.
    private final class State: @unchecked Sendable {
        private let lock = NSLock()
        private var stopped = false
        private var late = false

        var timedOut: Bool { lock.withLock { late } }

        func stop(_ process: Process, timedOut: Bool) {
            lock.withLock {
                guard !stopped, process.isRunning else { return }
                stopped = true
                late = timedOut
                kill(process.processIdentifier, SIGKILL)
            }
        }
    }
}
