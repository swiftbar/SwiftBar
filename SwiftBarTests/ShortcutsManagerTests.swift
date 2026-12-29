import Foundation
import Testing

@testable import SwiftBar

@MainActor
struct ShortcutsManagerTests {
    @Test func longShortcutListsLoadWithoutBlockingTheMainThread() async throws {
        let directory = try makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        // More than a pipe holds, after a delay that would be noticed on the main thread.
        let tool = try makeTestScript("shortcuts", in: directory, """
        sleep 0.5
        [ "$2" = --folders ] && { echo "Folder"; exit; }
        i=0; while [ $i -lt 3000 ]; do echo "Shortcut with a fairly long name $i"; i=$((i + 1)); done
        """)
        let start = Date()
        let manager = ShortcutsManager(shortcutsURL: tool)
        #expect(Date().timeIntervalSince(start) < 0.4)
        #expect(manager.shortcuts.isEmpty)
        try await waitForPluginCondition { manager.shortcuts.count == 3001 }
        #expect(manager.folders == ["", "Folder"])
    }
}
