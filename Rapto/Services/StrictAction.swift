import Foundation

nonisolated struct StrictAction: Equatable, Sendable {
    enum Operation: Equatable, Sendable {
        case mode(String)
        case layout(UUID)
    }

    let sessionID: UUID
    let displayID: String
    let desktopID: String
    let operation: Operation
    let json: Bool

    static func parse(_ args: [String]) -> Result<StrictAction, RaptoCommandError> {
        let usage = RaptoCommandError(
            "Usage: rapto --strict [--json] --if-session <uuid> --display <id> --if-desktop <id> mode <manual|auto|snap|off> or layout <uuid>"
        )
        var values: [String: String] = [:]
        var flags: Set<String> = []
        var rest = args[...]
        while let option = rest.first, option.hasPrefix("--") {
            rest = rest.dropFirst()
            switch option {
            case "--strict", "--json":
                guard flags.insert(option).inserted else { return .failure(usage) }
            case "--if-session", "--display", "--if-desktop":
                guard values[option] == nil, let value = rest.first, !value.hasPrefix("-"),
                      !value.isEmpty, !value.contains(where: \.isWhitespace) else {
                    return .failure(usage)
                }
                values[option] = value
                rest = rest.dropFirst()
            default:
                return .failure(usage)
            }
        }
        guard flags.contains("--strict"), let token = values["--if-session"], let session = UUID(uuidString: token),
              let display = values["--display"], let desktop = values["--if-desktop"],
              rest.count == 2, let verb = rest.first, let value = rest.last else { return .failure(usage) }
        let operation: Operation
        switch verb {
        case "mode":
            guard case .mode(let raw) = RaptoModeTarget.parse(value) else { return .failure(usage) }
            operation = .mode(raw)
        case "layout":
            guard let id = UUID(uuidString: value) else { return .failure(usage) }
            operation = .layout(id)
        default:
            return .failure(usage)
        }
        return .success(Self(sessionID: session, displayID: display, desktopID: desktop,
                             operation: operation, json: flags.contains("--json")))
    }
}
