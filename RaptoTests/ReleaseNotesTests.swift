import Foundation
import Testing
@testable import Rapto

@Suite("Release notes")
struct ReleaseNotesTests {

    private func parts(of item: AttributedString, _ intent: InlinePresentationIntent) -> [String] {
        item.runs
            .filter { $0.inlinePresentationIntent?.contains(intent) == true }
            .map { String(item[$0.range].characters) }
    }

    @Test("Commands show as code and bold text as bold, without the marks")
    func showsCommandsAndBoldText() {
        let item = ReleaseNotes.styled("Run `rapto space <number>` or press **⌃⌥S**")

        #expect(String(item.characters) == "Run rapto space <number> or press ⌃⌥S")
        #expect(parts(of: item, .code) == ["rapto space <number>"])
        #expect(parts(of: item, .stronglyEmphasized) == ["⌃⌥S"])
    }

    @Test("Every note in the app keeps its text")
    func keepsEveryNoteAsWritten() {
        let items = ReleaseNotes.all.flatMap(\.sections).flatMap(\.items)
        #expect(!items.isEmpty)

        for item in items {
            let written = item.replacingOccurrences(of: "`", with: "").replacingOccurrences(of: "**", with: "")
            #expect(String(ReleaseNotes.styled(item).characters) == written)
        }
    }
}
