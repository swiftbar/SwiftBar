import Foundation
import Testing

@testable import SwiftBar

struct PluginDebugInfoTests {
    private func event(_ value: String) -> PluginDebugInfo.Event {
        .init(date: Date(), type: .ContentUpdate, value: value)
    }

    @Test func keepsTheNewestEvents() {
        let info = PluginDebugInfo()
        for index in 0 ..< PluginDebugInfo.maximumEventCount + 10 { info.append(event("event-\(index)")) }
        #expect(info.events.count == PluginDebugInfo.maximumEventCount)
        #expect(info.events.first?.value == "event-10")
        #expect(info.events.last?.value == "event-\(PluginDebugInfo.maximumEventCount + 9)")
    }

    @Test func boundsTheTotalSize() {
        let info = PluginDebugInfo()
        for index in 0 ..< 40 { info.append(event("\(index)" + String(repeating: "x", count: 100_000))) }
        #expect(info.events.reduce(0) { $0 + $1.value.utf8.count } <= PluginDebugInfo.maximumSize)
        #expect(info.events.last?.value.hasPrefix("39x") == true)
        info.append(event(String(repeating: "y", count: PluginDebugInfo.maximumSize * 2) + "end"))
        #expect(info.events.count == 1)
        #expect(info.events.last?.value.hasSuffix("yend") == true)
        #expect((info.events.last?.value.utf8.count ?? .max) <= PluginDebugInfo.maximumSize)
    }

    @Test func showsTheEndOfTheLog() {
        let info = PluginDebugInfo()
        for index in 0 ..< 100 { info.append(event("event-\(index)")) }
        let text = info.newestText(limit: 200)
        #expect(text.count == 200)
        #expect(text.hasSuffix("event-99"))
        let all = info.newestText(limit: 100_000)
        #expect(all.contains("event-0\n"))
        #expect(all.range(of: "event-1\n")!.lowerBound < all.range(of: "event-2\n")!.lowerBound)
    }
}
