//
//  ConfigProfile.swift
//  rapto
//

import Darwin
import Foundation
import TOML

enum ConfigProfile {
    static func run(_ args: [String], target: RaptoControlClient.SocketTarget) -> RaptoControlResponse {
        let apply = args.first?.lowercased() == "apply"
        let preview = apply && args.count == 3 && args.last == "--dry-run"
        let writing = apply && !preview
        guard args.count == 2 || preview,
              !args[1].hasPrefix("-"), !args[1].trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            let usage = apply ? "apply <path> [--dry-run]" : "validate <path>"
            return .failure("Usage: rapto config " + usage, exitCode: 2)
        }
        do {
            let patch = try parse(read(args[1]))
            guard apply else {
                return .success("Valid TOML profile (schema 1). Settings checked: \(patch.fields.count).\n")
            }
            guard let target = target.profileTarget() else {
                return .failure("Use RAPTO_DEBUG=\(ProfileAppName.isDebugBuild ? 1 : 0) with \(ProfileAppName.current) to preview or apply this profile.")
            }
            let response = RaptoControlClient.send(arguments: try patch.arguments(writing: writing), to: target)
            if writing {
                switch response.profileApplyV1 {
                case .applied, .unchanged:
                    if response.ok, response.exitCode == 0, !response.stdout.isEmpty { return response }
                case .rejected, .rolledBack, .recoveryRequired:
                    if !response.ok, response.exitCode != 0, !response.stderr.isEmpty { return response }
                case nil:
                    if !response.ok, response.stderr == target.notRunningMessage + "\n" {
                        return .failure("Could not connect to \(ProfileAppName.current). Start the matching build to apply this file.")
                    }
                }
                return .failure("Could not confirm the result. Run config apply with --dry-run before trying again.")
            }
            if response.ok, response.exitCode == 0, response.stdout.hasPrefix(ProfilePatch.previewHeader) {
                return response
            }
            if !response.ok, response.exitCode == 2, response.stderr.hasPrefix("shortcuts.") {
                return .failure(response.stderr, exitCode: 2)
            }
            if !response.ok, response.exitCode == 1, response.stderr == target.notRunningMessage + "\n" {
                return .failure("Could not connect to \(ProfileAppName.current). Start the matching build to preview this file.")
            }
            if !response.ok, response.exitCode == 1,
               [ProfilePatch.restartMessage, ProfilePatch.recoveryMessage, ProfileAppName.shortcutRecoveryMessage,
                ProfilePatch.shortcutsMessage]
                .contains(response.stderr.trimmingCharacters(in: .newlines)) {
                return .failure(response.stderr)
            }
            return .failure("Could not read the preview. Use matching versions of \(ProfileAppName.current) and its command line tool.")
        } catch let error as ProfilePatch.Invalid {
            return .failure(error.message, exitCode: 2)
        } catch {
            return .failure("Cannot read the profile. Choose a readable regular file.")
        }
    }

    private static let limit = 64 * 1024

    /// Check the opened descriptor as well as the path. A link can change
    /// between stat and open, and an ordinary file can grow while being read.
    private static func read(_ path: String) throws -> Data {
        guard !path.hasSuffix("/") else { throw POSIXError(.EINVAL) }
        let file = (path as NSString).expandingTildeInPath
        var info = stat()
        guard stat(file, &info) == 0, info.st_mode & S_IFMT == S_IFREG else { throw POSIXError(.EINVAL) }
        let fd = open(file, O_RDONLY | O_CLOEXEC | O_NONBLOCK | O_NOCTTY)
        guard fd >= 0 else { throw POSIXError(.EIO) }
        defer { close(fd) }
        guard fstat(fd, &info) == 0, info.st_mode & S_IFMT == S_IFREG else { throw POSIXError(.EINVAL) }
        let tooLarge = ProfilePatch.Invalid("TOML profiles must be at most 64 KiB.")
        guard info.st_size <= limit else { throw tooLarge }
        var data = Data()
        var bytes = [UInt8](repeating: 0, count: 8192)
        while data.count <= limit {
            let count = Darwin.read(fd, &bytes, min(bytes.count, limit + 1 - data.count))
            if count == 0 { return data }
            if count < 0 {
                if errno == EINTR { continue }
                throw POSIXError(.EIO)
            }
            data.append(bytes, count: count)
        }
        throw tooLarge
    }

    static func parse(_ data: Data) throws -> ProfilePatch {
        guard let source = String(validating: data, as: UTF8.self) else {
            throw ProfilePatch.Invalid("The profile is not valid UTF-8. Save it as UTF-8 and try again.")
        }
        let decoder = TOMLDecoder()
        // The deepest supported value is autoTiling.layouts.<count>. Allow
        // one extra level for a useful field-specific type error.
        decoder.limits.maxInputSize = limit
        decoder.limits.maxDepth = 5
        decoder.limits.maxTableKeys = 32
        decoder.limits.maxArrayLength = 16
        decoder.limits.maxStringLength = 128
        let root: [String: TOMLValue]
        do {
            root = try decoder.decode([String: TOMLValue].self, from: source)
        } catch TOMLDecodingError.invalidSyntax(let line, let column, let message) {
            // Parser diagnostics may contain text controlled by the file.
            let detail = message.utf8.prefix(160).map { (32...126).contains($0) ? $0 : 63 }
            throw ProfilePatch.Invalid("Invalid TOML at line \(line), column \(column). \(String(decoding: detail, as: UTF8.self))")
        } catch {
            throw ProfilePatch.Invalid("The profile exceeds a TOML limit. Check nesting, table size and value lengths.")
        }
        guard case .integer(1) = root["schema"] else { throw ProfilePatch.Invalid("Expected schema = 1 as an integer.") }
        var fields: [String: ProfilePatch.Value] = [:]
        func visit(_ table: [String: TOMLValue], in section: String) throws {
            for key in table.keys.sorted() {
                if section.isEmpty && key == "schema" { continue }
                // A quoted key containing a dot is a single literal name.
                // Only real TOML tables can introduce a section.
                guard !key.contains("."), !key.isEmpty else {
                    throw ProfilePatch.Invalid("Use a section and field name instead of an empty or literal dotted key.")
                }
                let path = section.isEmpty ? key : section + "." + key
                if ProfilePatch.sections.contains(path) {
                    guard case .table(let child) = table[key] else { throw ProfilePatch.Invalid("\(path) must be a table.") }
                    try visit(child, in: path)
                    continue
                }
                switch table[key] {
                case .integer(let value): fields[path] = .integer(Int(value))
                case .boolean(let value): fields[path] = .boolean(value)
                case .string(let value): fields[path] = .string(value)
                default: try ProfilePatch.validate(path, nil)
                }
            }
        }
        try visit(root, in: "")
        return try ProfilePatch(fields)
    }
}
