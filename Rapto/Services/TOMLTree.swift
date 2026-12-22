//
//  TOMLTree.swift
//  Rapto and rapto
//

import Foundation

/// A parsed TOML value as the app and its bundled helper exchange it. Only the helper links
/// the TOML library, so this is the one form in which the app ever sees a document.
///
/// Swift calls two strings equal when they only look the same, such as "é" written as one
/// character or as "e" with an accent. TOML does not, so every comparison here is by bytes.
nonisolated indirect enum TOMLNode: Equatable, Sendable {
    case string(String)
    case integer(Int64)
    /// The bit pattern, so that 0.0, -0.0 and each NaN stay distinct and compare exactly.
    case float(UInt64)
    case boolean(Bool)
    case array([TOMLNode])
    case table([String: TOMLNode])
    /// A date or time. No setting uses one, so only its presence is carried.
    case date

    static func == (a: TOMLNode, b: TOMLNode) -> Bool {
        switch (a, b) {
        case (.string(let x), .string(let y)): x.utf8.elementsEqual(y.utf8)
        case (.integer(let x), .integer(let y)): x == y
        case (.float(let x), .float(let y)): x == y
        case (.boolean(let x), .boolean(let y)): x == y
        case (.date, .date): true
        case (.array(let x), .array(let y)): x.count == y.count && zip(x, y).allSatisfy { $0 == $1 }
        case (.table(let x), .table(let y)):
            x.count == y.count && x.allSatisfy { name, value in member(name, of: y) == value }
        default: false
        }
    }

    /// The member spelled exactly `name`, byte for byte.
    static func member(_ name: String, of members: [String: TOMLNode]) -> TOMLNode? {
        guard let index = members.index(forKey: name), members[index].key.utf8.elementsEqual(name.utf8) else { return nil }
        return members[index].value
    }

    /// The value at a path that goes through tables only.
    subscript(path: [String]) -> TOMLNode? {
        var node = self
        for name in path {
            guard case .table(let members) = node, let next = Self.member(name, of: members) else { return nil }
            node = next
        }
        return node
    }
}

// One member names the kind. Integers and floats travel as text: JSON numbers would round
// a 64-bit integer and could not tell 1 from 1.0.
extension TOMLNode: Codable {
    private struct Kind: CodingKey {
        let stringValue: String
        var intValue: Int? { nil }
        init(_ name: String) { stringValue = name }
        init?(stringValue: String) { self.stringValue = stringValue }
        init?(intValue: Int) { nil }
    }

    init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: Kind.self)
        func corrupted() -> DecodingError {
            .dataCorrupted(.init(codingPath: decoder.codingPath, debugDescription: "Not a TOML tree node"))
        }
        // An unknown or second member means a different format, never a value to guess at.
        guard container.allKeys.count == 1, let kind = container.allKeys.first else { throw corrupted() }
        switch kind.stringValue {
        case "s": self = .string(try container.decode(String.self, forKey: kind))
        case "i":
            guard let value = Int64(try container.decode(String.self, forKey: kind)) else { throw corrupted() }
            self = .integer(value)
        case "f":
            guard let bits = UInt64(try container.decode(String.self, forKey: kind)) else { throw corrupted() }
            self = .float(bits)
        case "b": self = .boolean(try container.decode(Bool.self, forKey: kind))
        case "a": self = .array(try container.decode([TOMLNode].self, forKey: kind))
        case "t": self = .table(try container.decode([String: TOMLNode].self, forKey: kind))
        case "d":
            guard try container.decode(Bool.self, forKey: kind) else { throw corrupted() }
            self = .date
        default: throw corrupted()
        }
    }

    func encode(to encoder: any Encoder) throws {
        var container = encoder.container(keyedBy: Kind.self)
        switch self {
        case .string(let value): try container.encode(value, forKey: Kind("s"))
        case .integer(let value): try container.encode(String(value), forKey: Kind("i"))
        case .float(let bits): try container.encode(String(bits), forKey: Kind("f"))
        case .boolean(let value): try container.encode(value, forKey: Kind("b"))
        case .array(let items): try container.encode(items, forKey: Kind("a"))
        case .table(let members): try container.encode(members, forKey: Kind("t"))
        case .date: try container.encode(true, forKey: Kind("d"))
        }
    }
}

/// What the helper prints for `rapto __toml-tree-v1`: the tree of the TOML text on its
/// standard input, or the reason there is none.
nonisolated struct TOMLTreeReply: Codable, Equatable, Sendable {
    static let command = "__toml-tree-v1"
    static let format = "rapto-toml-tree"
    static let version = 1

    static let maxInputBytes = 256 * 1024
    static let maxDepth = 16
    static let maxTableKeys = 512
    static let maxArrayLength = 4096
    static let maxStringBytes = 64 * 1024

    struct Failure: Codable, Equatable, Sendable {
        enum Kind: String, Codable, Sendable {
            case size, encoding, syntax, limit
        }
        let kind: Kind
        var line: Int? = nil
        var column: Int? = nil
    }

    var format = TOMLTreeReply.format
    var version = TOMLTreeReply.version
    var root: TOMLNode? = nil
    var failure: Failure? = nil
}
