import Foundation
import Testing
@testable import Rapto

@Suite("Editing TOML text")
struct TOMLTextEditTests {
    private func edit(_ source: String, _ values: [String: TOMLNode]) throws -> String {
        String(decoding: try TOMLTextEdit.replacing(values, in: Data(source.utf8)), as: UTF8.self)
    }

    @Test("Only the value changes, with everything around it kept")
    func surroundings() throws {
        let source = """
        # My setup\r
        schema = 1\r
        \r
        [ appearance ] # look\r
          windowGap   =  4   # tight\r
        "settingsTheme" = 'dark'\r
        [shortcuts]\r
        focus_left = "alt-h"
        """
        let result = try edit(source, [
            "appearance.windowGap": .integer(12), "appearance.settingsTheme": .string("light"),
            "shortcuts.focus_left": .string("alt-left")
        ])
        #expect(result == source.replacingOccurrences(of: "4   #", with: "12   #")
            .replacingOccurrences(of: "'dark'", with: "'light'").replacingOccurrences(of: "alt-h", with: "alt-left"))
    }

    @Test("Dotted keys, strings with brackets and long strings do not confuse the search")
    func lookalikes() throws {
        let source = """
        note = "[appearance] windowGap = 1 # \\" "
        long = \"\"\"
        [appearance]
        windowGap = 2 ""
        \"\"\"
        appearance.windowGap = 3
        """
        #expect(try edit(source, ["appearance.windowGap": .integer(8)])
            == source.replacingOccurrences(of: "windowGap = 3", with: "windowGap = 8"))
    }

    @Test("A setting that is not in the text is refused, not added")
    func missing() {
        #expect(throws: TOMLTextEdit.Failure.self) { try edit("a = 1\n", ["b": .integer(2)]) }
        #expect(throws: TOMLTextEdit.Failure.self) { try edit("[[t]]\na = 1\n", ["t.a": .integer(2)]) }
    }

    @Test("A list written one item per line keeps its lines and comments")
    func list() throws {
        let source = """
        [apps]
        ignored = [
          # Games
          "com.example.one", # first
          'com.example.two'
        ]
        passthrough = []
        """
        let result = try edit(source, ["apps.ignored": .array([.string("com.example.new"), .string("com.example.one")])])
        #expect(result == """
        [apps]
        ignored = [
          # Games
          "com.example.one", # first
          "com.example.new",
        ]
        passthrough = []
        """)
    }

    @Test("Values are written so that TOML reads them back")
    func literals() {
        #expect(TOMLNode.string("a\"b\\c\n").literal == #""a\"b\\c\u000A""#)
        #expect(TOMLNode.float(0.5.bitPattern).literal == "0.5")
        #expect(TOMLNode.array([.string("a"), .integer(1)]).literal == #"["a", 1]"#)
        #expect(TOMLNode.table(["height": .integer(1), "x": .integer(0), "width": .integer(1), "y": .integer(0)]).literal
            == "{ x = 0, y = 0, width = 1, height = 1 }")
    }
}
