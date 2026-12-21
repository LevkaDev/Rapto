//
//  ConfigDump.swift
//  rapto
//

#if DEBUG
import Darwin
import Foundation

enum ConfigDump {
    static func run(_ arguments: [String], target: RaptoControlClient.SocketTarget) -> RaptoControlResponse {
        let path = arguments.first
        guard arguments.count <= 1, path?.hasPrefix("-") != true,
              path?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty != true else {
            return .failure("Usage: rapto config dump [path]", exitCode: 2)
        }
        // Never fall back to the installed app when Debug is unavailable.
        switch target {
        case .explicitDebug, .explicitSocket: break
        case .auto, .explicitRelease:
            return .failure("Use RAPTO_DEBUG=1 with Rapto Debug for config dump.")
        }
        let response = RaptoControlClient.send(arguments: SettingsProfile.request, to: target)
        if !response.ok, response.exitCode == 1,
           [ProfilePatch.restartMessage, ProfilePatch.recoveryMessage, ProfileAppName.shortcutRecoveryMessage]
            .contains(where: { response.stderr == $0 + "\n" }) {
            return .failure(response.stderr)
        }
        guard response.ok, response.exitCode == 0, response.stderr.isEmpty,
              let profile = try? JSONDecoder().decode(SettingsProfile.self, from: Data(response.stdout.utf8)),
              let output = profile.render() else {
            return .failure("Could not read the settings profile. Check that the matching Rapto Debug is running.")
        }
        let warnings = output.skipped.isEmpty ? "" :
            "Skipped unavailable or unsupported settings: \(output.skipped.joined(separator: ", ")).\n"
        do {
            let data = Data(output.toml.utf8)
            // Validate the exact bytes before publishing anything to a file or stdout.
            _ = try ConfigProfile.parse(data)
            if let path {
                try createFile(data, at: path)
            } else {
                try FileHandle.standardOutput.write(contentsOf: data)
            }
        } catch POSIXError.EEXIST {
            return .failure("The destination already exists. Choose a new file.")
        } catch {
            return .failure("Could not write the TOML profile.")
        }
        return RaptoControlResponse(ok: true, exitCode: 0, stdout: "", stderr: warnings)
    }

    /// Keep a private temporary file in the destination directory. Publish it
    /// only once, without following or replacing even a dangling symlink.
    private static func createFile(_ data: Data, at path: String) throws {
        guard !path.hasSuffix("/") else { throw POSIXError(.EISDIR) }
        let expanded = (path as NSString).expandingTildeInPath as NSString
        let parent = expanded.deletingLastPathComponent
        let directory = open(parent.isEmpty ? "." : parent, O_RDONLY | O_DIRECTORY | O_CLOEXEC)
        guard directory >= 0 else { throw POSIXError(.EIO) }
        defer { close(directory) }

        let name = ".rapto-\(UUID().uuidString)"
        let fd = openat(directory, name, O_WRONLY | O_CREAT | O_EXCL | O_CLOEXEC, 0o600)
        guard fd >= 0 else { throw POSIXError(.EIO) }
        do {
            let file = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
            try file.write(contentsOf: data)
            try file.close()
            guard renameatx_np(directory, name, directory, expanded.lastPathComponent, UInt32(RENAME_EXCL)) == 0 else {
                throw POSIXError(errno == EEXIST ? .EEXIST : .EIO)
            }
        } catch {
            unlinkat(directory, name, 0)
            throw error
        }
    }
}
#endif
