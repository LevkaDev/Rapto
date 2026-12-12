//
//  WindowLogPrivacyTests.swift
//  RaptoTests
//

import Foundation
import Testing

@Suite("Window log privacy")
struct WindowLogPrivacyTests {
    @Test("System log messages use window IDs instead of titles")
    func systemLogMessagesOmitWindowTitles() throws {
        // Logger runs even when file logging is off. Check the arguments at the call
        // sites, since a redacted message in Console can hide a title passed to Logger.
        let sources = URL(fileURLWithPath: #filePath).resolvingSymlinksInPath()
            .deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("Rapto")
        let files = try #require(FileManager.default.enumerator(at: sources, includingPropertiesForKeys: nil))
        // Check explicit public arguments regardless of the logger's name. Also catch
        // direct reads and title lists in Rapto's usual logger calls, including multiline strings.
        let publicTitle = #"\b\w*titles?\s*,\s*privacy\s*:\s*\.public\b"#
        let logMessage = #"\blogger\s*\.\s*\w+\s*\(\s*"(?:(?!"\s*\)).)*?"#
        let titleArgument = #"(?:\.\s*title\b|\\\(\s*(?:\w*titles?|windowNames)\b)"#
        let titleInLog = try NSRegularExpression(
            pattern: publicTitle + "|" + logMessage + titleArgument,
            options: [.caseInsensitive, .dotMatchesLineSeparators]
        )
        var checkedLoggers = false
        var violations: [String] = []
        for case let file as URL in files where file.pathExtension == "swift" {
            let source = try String(contentsOf: file, encoding: .utf8)
            if source.contains("Logger(") { checkedLoggers = true }
            guard source.contains("logger") || source.contains("privacy") else { continue }
            for match in titleInLog.matches(in: source, range: NSRange(source.startIndex..., in: source)) {
                let line = (source as NSString).substring(to: match.range.location).components(separatedBy: "\n").count
                violations.append("\(file.lastPathComponent):\(line)")
            }
        }
        #expect(checkedLoggers)
        #expect(violations.isEmpty, "Window titles in system logs at \(violations.sorted())")
    }
}
