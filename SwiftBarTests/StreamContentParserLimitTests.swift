import Foundation
import Testing

@testable import SwiftBar

struct StreamContentParserLimitTests {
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
        #expect(last.utf8.count <= 1200)
        #expect(last.allSatisfy { $0 == "●" })
        #expect(parser.consume("\n~~~\nnext\n") == ["next\n"])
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
