//
//  ConfigDocumentTree.swift
//  rapto
//

import Foundation
import TOML

/// Parses TOML for the app, which does not link the library. Text comes in on standard input
/// and one JSON reply goes out. Nothing is read from a path, the socket or the environment.
enum ConfigDocumentTree {
    static func run() -> Int32 {
        guard let reply = try? JSONEncoder().encode(parse(readInput())) else { return 1 }
        do {
            try FileHandle.standardOutput.write(contentsOf: reply)
        } catch {
            return 1
        }
        return 0
    }

    /// One byte over the limit is enough to know the input is too large.
    private static func readInput() -> Data {
        let limit = TOMLTreeReply.maxInputBytes + 1
        var data = Data()
        while data.count < limit,
              let chunk = try? FileHandle.standardInput.read(upToCount: min(65536, limit - data.count)),
              !chunk.isEmpty {
            data.append(chunk)
        }
        return data
    }

    static func parse(_ data: Data) -> TOMLTreeReply {
        guard data.count <= TOMLTreeReply.maxInputBytes else { return TOMLTreeReply(failure: .init(kind: .size)) }
        guard let source = String(validating: data, as: UTF8.self) else {
            return TOMLTreeReply(failure: .init(kind: .encoding))
        }
        do {
            let decoder = TOMLDecoder()
            decoder.limits = .init(
                maxInputSize: TOMLTreeReply.maxInputBytes, maxDepth: TOMLTreeReply.maxDepth,
                maxTableKeys: TOMLTreeReply.maxTableKeys, maxArrayLength: TOMLTreeReply.maxArrayLength,
                maxStringLength: TOMLTreeReply.maxStringBytes
            )
            let root = try decoder.decode([String: TOMLValue].self, from: source)
            return TOMLTreeReply(root: .table(root.mapValues(node)))
        } catch TOMLDecodingError.invalidSyntax(let line, let column, _) {
            // The parser's message can quote the file. The position is enough.
            return TOMLTreeReply(failure: .init(kind: .syntax, line: line, column: column))
        } catch {
            return TOMLTreeReply(failure: .init(kind: .limit))
        }
    }

    private static func node(_ value: TOMLValue) -> TOMLNode {
        switch value {
        case .string(let text): .string(text)
        case .integer(let number): .integer(number)
        case .float(let number): .float(number.bitPattern)
        case .boolean(let flag): .boolean(flag)
        case .array(let items): .array(items.map(node))
        case .table(let members): .table(members.mapValues(node))
        case .offsetDateTime, .localDateTime, .localDate, .localTime: .date
        }
    }
}
