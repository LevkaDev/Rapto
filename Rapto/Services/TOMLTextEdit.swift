//
//  TOMLTextEdit.swift
//  Rapto
//

import Foundation

extension TOMLNode {
    /// The value as one line of TOML.
    nonisolated var literal: String {
        switch self {
        case .string(let text): return Self.quoted(text)
        case .integer(let number): return String(number)
        case .float(let bits): return String(Double(bitPattern: bits))
        case .boolean(let flag): return String(flag)
        case .array(let items): return "[" + items.map(\.literal).joined(separator: ", ") + "]"
        case .table(let members):
            // "x, y, width, height" reads better than the alphabet
            let order = ["x", "y", "width", "height"]
            let names = members.keys.sorted {
                (order.firstIndex(of: $0) ?? order.count, $0) < (order.firstIndex(of: $1) ?? order.count, $1)
            }
            return "{ " + names.map { "\($0) = \(members[$0]!.literal)" }.joined(separator: ", ") + " }"
        case .date: return "\"\""
        }
    }

    private nonisolated static func quoted(_ text: String) -> String {
        var result = "\""
        for scalar in text.unicodeScalars {
            switch scalar {
            case "\"", "\\": result += "\\" + String(scalar)
            case _ where scalar.value < 0x20 || scalar.value == 0x7F:
                result += "\\u" + String(format: "%04X", scalar.value)
            default: result.unicodeScalars.append(scalar)
            }
        }
        return result + "\""
    }
}

/// Replaces values in TOML text and leaves every other byte alone: comments, blank lines,
/// order, indentation and line endings stay as the user wrote them.
///
/// This is not a parser. The caller parses the text first, and parses the result again
/// before it keeps it.
nonisolated enum TOMLTextEdit {
    struct Failure: Error, Equatable {}

    static func replacing(_ values: [String: TOMLNode], in source: Data) throws(Failure) -> Data {
        let bytes = Array(source)
        var scanner = Scanner(bytes: bytes)
        var edits: [(range: Range<Int>, text: [UInt8])] = []
        var section: [String] = []
        var remaining = values
        // Values in an array of tables have no path of their own
        var reachable = true
        while scanner.skipToContent() {
            if scanner.peek() == UInt8(ascii: "[") {
                scanner.index += 1
                reachable = scanner.peek() != UInt8(ascii: "[")
                if !reachable { scanner.index += 1 }
                section = try scanner.keyPath()
                scanner.skipLine()
                continue
            }
            let path = (section + (try scanner.keyPath())).joined(separator: ".")
            guard scanner.peek() == UInt8(ascii: "=") else { throw Failure() }
            scanner.index += 1
            scanner.skipSpaces()
            let start = scanner.index
            try scanner.skipValue()
            if reachable, let value = remaining.removeValue(forKey: path) {
                let old = bytes[start..<scanner.index]
                edits.append((start..<scanner.index, replacement(for: old, with: value)))
            }
            scanner.skipLine()
        }
        guard remaining.isEmpty else { throw Failure() }

        var result: [UInt8] = []
        var position = 0
        for edit in edits {
            result += bytes[position..<edit.range.lowerBound] + edit.text
            position = edit.range.upperBound
        }
        return Data(result + bytes[position...])
    }

    private static func replacement(for old: ArraySlice<UInt8>, with value: TOMLNode) -> [UInt8] {
        if case .array(let items) = value, old.contains(UInt8(ascii: "\n")),
           let list = multilineList(String(decoding: old, as: UTF8.self), items: items) {
            return Array(list.utf8)
        }
        let literal = value.literal
        if old.first == UInt8(ascii: "'"), case .string(let text) = value,
           !text.contains("'"), !literal.contains("\\") {
            return Array("'\(text)'".utf8)
        }
        return Array(literal.utf8)
    }

    /// Keeps the lines, with their comments, of a list written one string per line. Nil for
    /// a list written any other way: that one is replaced as a whole.
    private static func multilineList(_ old: String, items: [TOMLNode]) -> String? {
        let newline = old.contains("\r\n") ? "\r\n" : "\n"
        let lines = old.replacingOccurrences(of: "\r\n", with: "\n").components(separatedBy: "\n")
        guard lines.count > 1, lines[0].trimmingCharacters(in: .whitespaces) == "[",
              lines[lines.count - 1].trimmingCharacters(in: .whitespaces) == "]" else { return nil }
        let entry = #/([ \t]*)(?:"([^"\\]*)"|'([^']*)')[ \t]*,?([ \t]*#.*)?[ \t]*/#
        var missing = items.compactMap { item -> String? in
            if case .string(let text) = item { text } else { nil }
        }
        guard missing.count == items.count else { return nil }
        var indent: String?
        var kept: [String] = []
        for line in lines[1..<(lines.count - 1)] {
            let text = line.trimmingCharacters(in: .whitespaces)
            if text.isEmpty || text.hasPrefix("#") { kept.append(line); continue }
            guard let match = line.wholeMatch(of: entry), let name = match.2 ?? match.3 else { return nil }
            indent = indent ?? String(match.1)
            guard let index = missing.firstIndex(of: String(name)) else { continue }
            missing.remove(at: index)
            let quote = match.2 == nil ? "'" : "\""
            kept.append("\(match.1)\(quote)\(name)\(quote),\(match.4 ?? "")")
        }
        kept += missing.map { (indent ?? "  ") + TOMLNode.string($0).literal + "," }
        return ([lines[0]] + kept + [lines[lines.count - 1]]).joined(separator: newline)
    }

    private struct Scanner {
        let bytes: [UInt8]
        var index = 0

        func peek(_ offset: Int = 0) -> UInt8? {
            index + offset < bytes.count ? bytes[index + offset] : nil
        }

        mutating func skipSpaces() {
            while let byte = peek(), byte == 0x20 || byte == 0x09 { index += 1 }
        }

        mutating func skipLine() {
            while let byte = peek() {
                index += 1
                if byte == 0x0A { return }
            }
        }

        /// To the next key or header. False at the end of the text.
        mutating func skipToContent() -> Bool {
            while let byte = peek() {
                switch byte {
                case 0x20, 0x09, 0x0A, 0x0D: index += 1
                case UInt8(ascii: "#"): skipLine()
                default: return true
                }
            }
            return false
        }

        mutating func keyPath() throws(Failure) -> [String] {
            var names: [String] = []
            while true {
                skipSpaces()
                guard let first = peek() else { throw Failure() }
                let start = index
                if first == UInt8(ascii: "\"") || first == UInt8(ascii: "'") {
                    try skipString(first)
                    // A quoted name with escapes matches no setting, and that is enough here
                    names.append(String(decoding: bytes[(start + 1)..<(index - 1)], as: UTF8.self))
                } else {
                    while let byte = peek(), Self.isBareKey(byte) { index += 1 }
                    guard index > start else { throw Failure() }
                    names.append(String(decoding: bytes[start..<index], as: UTF8.self))
                }
                skipSpaces()
                guard peek() == UInt8(ascii: ".") else { return names }
                index += 1
            }
        }

        private static func isBareKey(_ byte: UInt8) -> Bool {
            switch byte {
            case UInt8(ascii: "a")...UInt8(ascii: "z"), UInt8(ascii: "A")...UInt8(ascii: "Z"),
                 UInt8(ascii: "0")...UInt8(ascii: "9"), UInt8(ascii: "_"), UInt8(ascii: "-"): true
            default: false
            }
        }

        /// A string of any of the four kinds, from its first quote to its last.
        private mutating func skipString(_ quote: UInt8) throws(Failure) {
            let long = peek(1) == quote && peek(2) == quote
            index += long ? 3 : 1
            while let byte = peek() {
                if byte == UInt8(ascii: "\\"), quote == UInt8(ascii: "\"") {
                    index += 2
                } else if byte != quote {
                    index += 1
                } else if !long {
                    index += 1
                    return
                } else {
                    var count = 0
                    while peek(count) == quote { count += 1 }
                    index += count
                    if count >= 3 { return }
                }
            }
            throw Failure()
        }

        mutating func skipValue() throws(Failure) {
            var depth = 0
            let start = index
            while let byte = peek() {
                switch byte {
                case UInt8(ascii: "\""), UInt8(ascii: "'"):
                    try skipString(byte)
                    if depth == 0 { return }
                case UInt8(ascii: "["), UInt8(ascii: "{"):
                    depth += 1
                    index += 1
                case UInt8(ascii: "]"), UInt8(ascii: "}"):
                    depth -= 1
                    index += 1
                    if depth == 0 { return }
                    if depth < 0 { throw Failure() }
                case UInt8(ascii: "#") where depth > 0:
                    skipLine()
                case 0x20, 0x09, 0x0A, 0x0D, UInt8(ascii: "#"):
                    if depth == 0 {
                        guard index > start else { throw Failure() }
                        return
                    }
                    index += 1
                default:
                    index += 1
                }
            }
            guard depth == 0, index > start else { throw Failure() }
        }
    }
}
