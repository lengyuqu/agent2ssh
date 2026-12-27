import AppKit
import Foundation
import GhosttyVt
import Testing
@testable import Agent2SSHNative

@MainActor
struct M9ClipboardTests {
    private let esc = "\u{1B}"
    private let bel = "\u{07}"

    @Test func streamingBelAndSTAreIndependentOfFrameBoundaries() {
        let payload = Data("中文 🐚".utf8).base64EncodedString()
        for (selector, end) in [("c", bel), ("", esc + "\\")] {
            let sequence = Data("\(esc)]52;\(selector);\(payload)\(end)".utf8)
            for split in 1..<sequence.count {
                let view = makeTerminal()
                var requests = [String]()
                view.feed(sequence.prefix(split)) { requests.append($0) }
                #expect(requests.isEmpty)
                view.feed(sequence.dropFirst(split)) { requests.append($0) }
                #expect(requests == ["中文 🐚"], "split at byte \(split)")
                #expect(view.visibleText().trimmingCharacters(in: .newlines).isEmpty)
            }
        }
    }

    @Test func acceptsWrappedAndEmptyUTF8Payloads() {
        let view = makeTerminal()
        var offers = [String]()
        view.feed(Data("\(esc)]52;c;T Q=\(bel)\(esc)]52;;\(bel)".utf8)) { offers.append($0) }
        #expect(offers == ["M", ""])
    }

    @Test func malformedFramesAndQueriesNeverProduceAnOfferOrPTYReply() {
        let view = makeTerminal()
        var offers = [String]()
        var replies = [Data]()
        view.sendTerminalReply = { replies.append($0) }
        let malformed = [
            "52;p;T0s=", "52;cc;T0s=", "52;cq;T0s=", "52;c;?",
            "52;c;A", "52;c;X==A", "52;c;/w==", "52;c;%%%%",
        ]
        for payload in malformed {
            view.feed(Data("\(esc)]\(payload)\(bel)".utf8)) { offers.append($0) }
        }
        for terminator in ["\u{18}", "\u{1A}", esc + "[0m", esc + esc + "\\"] {
            view.feed(Data("\(esc)]52;c;T0s=\(terminator)".utf8)) { offers.append($0) }
        }
        view.feed(Data("T0s=\(bel)\(esc)]52;c;T0".utf8)) { offers.append($0) }
        view.feed(Data("\(esc)]52;c;TkVX\(bel)".utf8)) { offers.append($0) }
        #expect(offers == ["NEW"])
        #expect(replies.isEmpty)
    }

    @Test func stateIsPerPaneAndIneligibleFramesDiscardIncompleteOffers() {
        let first = makeTerminal()
        let second = makeTerminal()
        var offers = [String]()
        first.feed(Data("\(esc)]52;c;T0s=\(esc)".utf8)) { offers.append($0) }
        second.feed(Data("\\\(bel)".utf8)) { offers.append($0) }
        #expect(offers.isEmpty)
        second.feed(Data("\(esc)]52;c;T0".utf8))
        second.feed(Data("s=\(bel)".utf8)) { offers.append($0) }
        first.terminal.discardClipboardOSC()
        first.feed(Data("\\".utf8)) { offers.append($0) }
        #expect(offers.isEmpty)
        first.feed(Data("\(esc)]52;c;QU4=\(bel)".utf8)) { offers.append($0) }
        #expect(offers == ["AN"])
    }

    @Test func acceptsExactByteLimitAndRejectsOneExtraByteAndExcessWhitespace() {
        let view = makeTerminal()
        var size = [Int]()
        let limit = TerminalClipboardOSC.maxUTF8Bytes
        for count in [limit, limit + 1] {
            let data = Data(repeating: 0x61, count: count).base64EncodedData()
            view.feed(Data("\(esc)]52;c;".utf8)) { size.append($0.utf8.count) }
            for offset in stride(from: 0, to: data.count, by: 262_144) {
                view.feed(data[offset..<min(data.count, offset + 262_144)]) { size.append($0.utf8.count) }
            }
            view.feed(Data(bel.utf8)) { size.append($0.utf8.count) }
        }
        view.feed(Data("\(esc)]52;c;".utf8)) { size.append($0.utf8.count) }
        let spaces = Data(repeating: 0x20, count: 1_048_576)
        for _ in 0..<3 { view.feed(spaces) { size.append($0.utf8.count) } }
        view.feed(Data("YQ==\(bel)".utf8)) { size.append($0.utf8.count) }
        #expect(size == [limit])
    }

    @Test func surroundingOSCAndTerminalTextStillReachTheirExistingHandlers() {
        let view = makeTerminal()
        var requests = [String]()
        view.feed(Data((
            "\(esc)]133;A\(bel)poc> \(esc)]133;B\(bel)" +
            "\(esc)]7;file://fixture/tmp/check\(bel)" +
            "\(esc)]8;;https://example.invalid/file\(esc)\\LINK\(esc)]8;;\(esc)\\" +
            "\(esc)]52;;YQ\(bel) 中文"
        ).utf8)) { requests.append($0) }
        #expect(requests == ["a"])
        #expect(view.visibleText().trimmingCharacters(in: .newlines) == "poc> LINK 中文")
        #expect(view.terminal.canSearchCommandHistory)
        #expect(view.terminal.hyperlink(at: GhosttyPointCoordinate(x: 5, y: 0)) == "https://example.invalid/file")
    }

    private func makeTerminal() -> TerminalInputView {
        TerminalInputView(frame: NSRect(x: 0, y: 0, width: 640, height: 480))
    }
}
