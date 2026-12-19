import Foundation
import Testing
@testable import Rapto

@MainActor
struct SnapshotTransportTests {
    private typealias Output = (status: Int32, stdout: Data, stderr: Data)

    private func runSnapshot(
        _ arguments: [String] = ["snapshot", "--json"],
        handler: @escaping RaptoControlServer.Handler
    ) async throws -> Output {
        let path = "/tmp/rapto-snapshot-\(UUID().uuidString).sock"
        var requests: [[String]] = []
        let server = RaptoControlServer(socketPath: path) { request in
            requests.append(request.argv)
            return await handler(request)
        }
        try #require(server.start())
        defer { server.stop() }

        // The socket handler needs the main actor while the bundled client waits for its reply.
        let binary = Bundle.main.bundleURL.appendingPathComponent("Contents/Helpers/rapto")
        let result = try await Task.detached {
            let process = Process()
            process.executableURL = binary
            process.arguments = arguments
            process.environment = ["RAPTO_SOCKET": path, "LLVM_PROFILE_FILE": "/dev/null"]
            process.currentDirectoryURL = FileManager.default.temporaryDirectory
            let out = Pipe()
            let err = Pipe()
            process.standardOutput = out
            process.standardError = err
            try process.run()
            let stdout = out.fileHandleForReading.readDataToEndOfFile()
            let stderr = err.fileHandleForReading.readDataToEndOfFile()
            process.waitUntilExit()
            return (process.terminationStatus, stdout, stderr)
        }.value
        #expect(requests == [arguments])
        return result
    }

    @Test("The bundled CLI returns one snapshot on stdout")
    func snapshot() async throws {
        let state = AppState(startServices: false)
        let result = try await runSnapshot { request in
            await RaptoCommandExecutor.handleCLI(arguments: request.argv, appState: state)
        }
        #expect(result.status == 0)
        #expect(result.stderr.isEmpty)
        let object = try #require(JSONSerialization.jsonObject(with: result.stdout) as? [String: Any])
        #expect(object["schemaVersion"] as? Int == 1)
        #expect(object["revision"] as? Int == 1)
        #expect(object["displays"] is [[String: Any]])
    }

    private func expectFailure(_ result: Output, code: String) throws {
        #expect(result.status == 1)
        #expect(result.stdout.isEmpty)
        let error = try #require(JSONSerialization.jsonObject(with: result.stderr) as? [String: Any])
        #expect(error["schemaVersion"] as? Int == 1)
        #expect(error["code"] as? String == code)
        #expect((error["message"] as? String)?.isEmpty == false)
    }

    @Test("The bundled CLI reports an older server without retrying another command")
    func olderServer() async throws {
        let result = try await runSnapshot(["snapshot", "--display", "display-42", "--json"]) { _ in
            .failure("Unknown command 'snapshot'. Run 'rapto --help' for usage.", exitCode: 2)
        }
        try expectFailure(result, code: "unsupported")
    }

    @Test("An unknown schema version cannot be used as a valid snapshot")
    func unknownSchema() async throws {
        let result = try await runSnapshot { _ in
            .success(#"{"schemaVersion":2,"displays":[]}"#)
        }
        try expectFailure(result, code: "unsupported")
    }

    @Test("An oversized reply produces one error without partial JSON or a retry")
    func oversizedReply() async throws {
        let result = try await runSnapshot { _ in
            .success(String(repeating: " ", count: RaptoControlClient.maxResponseBytes * 2))
        }
        try expectFailure(result, code: "outcomeUnknown")
    }
}
