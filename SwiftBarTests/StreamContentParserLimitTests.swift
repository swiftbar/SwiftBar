import Foundation
import Testing

@testable import SwiftBar

struct StreamContentParserLimitTests {
    @Test func outputWaitingForTheMainThreadIsJoinedAndBounded() throws {
        let pending = PendingStreamOutput(limit: 1000)
        // Only the first chunk needs a main thread block, no matter how many follow.
        #expect((0 ..< 5000).map { pending.append("line \($0)\n") } == [true] + Array(repeating: false, count: 4999))
        let text = pending.take()
        #expect(text.utf8.count <= 1000 && text.hasSuffix("line 4998\nline 4999\n"))
        #expect(text.hasPrefix("line "))
        #expect(pending.take().isEmpty)
        #expect(pending.append("a") && !pending.append("b"))
        #expect(pending.take() == "ab")
    }

    @Test func blockWithoutSeparatorKeepsTheNewestWholeLines() throws {
        for trailing in [false, true] {
            var parser = StreamContentParser(useTrailingSeparator: trailing, blockLimit: 1000)
            var last = ""
            for index in 0 ..< 5000 {
                if let block = parser.consume("line \(index)\n").last { last = block }
                if !trailing { #expect(last.utf8.count <= 1000) }
            }
            if trailing { last = try #require(parser.consume("~~~\n").last) }
            let lines = last.split(separator: "\n")
            #expect(last.utf8.count <= 1000 && last.utf8.count > 500)
            #expect(lines.last == "line 4999")
            let first = try #require(lines.first.flatMap { Int($0.dropFirst(5)) })
            #expect(lines.map(String.init) == (first ... 4999).map { "line \($0)" })
        }
    }

    @Test func lineWithoutEndIsBounded() {
        var parser = StreamContentParser(useTrailingSeparator: false, blockLimit: 1000)
        var last = ""
        for _ in 0 ..< 500 { last = parser.consume(String(repeating: "●", count: 50)).last ?? last }
        #expect(last.utf8.count <= 1000)
        #expect(last.allSatisfy { $0 == "●" })
        #expect(parser.consume("\n~~~\nnext\n") == ["next\n"])
    }

    @Test(arguments: [false, true]) func singleLineLongerThanTheLimitIsCut(trailing: Bool) throws {
        var parser = StreamContentParser(useTrailingSeparator: trailing, blockLimit: 1000)
        // The odd prefix puts the cut in the middle of a character.
        for line in ["x" + String(repeating: "●", count: 2000), "xx" + String(repeating: "●", count: 2000)] {
            let unfinished = parser.consume(line).last
            let block = try #require(parser.consume(trailing ? "\n~~~\n" : "\n").last)
            for text in [unfinished, block].compactMap({ $0 }) {
                #expect(text.utf8.count <= 1000 && text.utf8.count > 400)
                #expect(text.allSatisfy { $0 == "●" || $0 == "\n" })
            }
            let whole = parser.consume("first\n" + line + "\n" + (trailing ? "~~~\n" : "")).last
            #expect(try #require(whole).utf8.count <= 1000)
            #expect(parser.consume("~~~\nlast\n~~~\n").last == (trailing ? "last\n" : ""))
        }
    }

    @Test func finishedAndUnfinishedLinesShareTheLimit() {
        var parser = StreamContentParser(useTrailingSeparator: false, blockLimit: 1000)
        let last = parser.consume(String(repeating: "line\n", count: 190) + String(repeating: "y", count: 900)).last
        #expect((last?.utf8.count ?? .max) <= 1000)
        #expect(last?.hasSuffix("yyy") == true)
    }

    @Test func unchangedContentIsNotEmittedAgain() {
        var parser = StreamContentParser(useTrailingSeparator: false)
        #expect(parser.consume("~~~\n") == [""])
        #expect(parser.consume("~~~\n~~~\n").isEmpty)
        #expect(parser.consume("same\n") == ["same\n"])
        #expect(parser.consume("~~~\nsame\n").isEmpty)
        #expect(parser.consume("~~~\n") == [""])
    }
}
