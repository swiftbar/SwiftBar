import AppKit
import Foundation
import Testing

@testable import SwiftBar

@Suite(.serialized)
@MainActor
struct AppSettingsTests {
    @Test func mainMenuHasTheStandardShortcuts() throws {
        let menu = AppMenu(title: "")
        #expect(menu.items.count == 3)
        #expect(menu.windowMenu === menu.items[2].submenu)
        let shortcuts = menu.items.flatMap { $0.submenu?.items ?? [] }.filter { !$0.keyEquivalent.isEmpty }.map { item in
            "\(item.keyEquivalentModifierMask.contains(.shift) ? "shift-" : "")\(item.keyEquivalentModifierMask.contains(.option) ? "option-" : "")\(item.keyEquivalent) \(item.action.map(NSStringFromSelector) ?? "none")"
        }
        for expected in ["q quit", ", openPreferences", "h hide:", "option-h hideOtherApplications:", "z undo:", "shift-z redo:",
                         "x cut:", "c copy:", "v paste:", "a selectAll:", "m performMiniaturize:", "w performClose:"]
        {
            #expect(shortcuts.contains(expected))
        }
        #expect(Set(shortcuts).count == shortcuts.count)
    }

    @Test func stealthModeAppliesAtOnceAndKeepsAnEmptyAppReachable() throws {
        let manager = try #require(delegate.pluginManager)
        let prefs = PreferencesStore.shared
        let originalStealthMode = prefs.stealthMode, originalPlugins = manager.plugins
        defer {
            manager.plugins = originalPlugins
            prefs.stealthMode = originalStealthMode
        }
        prefs.stealthMode = false
        manager.plugins = [TestPlugin(id: "stealth-disabled", file: "/tmp/stealth.sh", enabled: false)]
        #expect(manager.barItem.barItem.isVisible)
        prefs.stealthMode = true
        #expect(!manager.barItem.barItem.isVisible)
        prefs.stealthMode = false
        #expect(manager.barItem.barItem.isVisible)
        manager.plugins = []
        prefs.stealthMode = true
        #expect(manager.barItem.barItem.isVisible)
    }

    @Test func defaultShellIsTheLoginShellWhenItIsBashOrZsh() {
        #expect(ShellOptions.defaultPath(loginShell: "/bin/bash") == "/bin/bash")
        #expect(ShellOptions.defaultPath(loginShell: "/bin/zsh") == "/bin/zsh")
        for unusable in ["/bin/tcsh", "/bin/sh", "/bin/ksh", "/opt/homebrew/bin/fish", "", "bash", "/missing/bash", "/usr/bin/true", "/bin"] {
            #expect(ShellOptions.defaultPath(loginShell: unusable) == "/bin/zsh")
        }
        let originalShell = sharedEnv.userLoginShell
        defer { sharedEnv.userLoginShell = originalShell }
        sharedEnv.userLoginShell = "/bin/bash"
        #expect(ShellOptions.Default.path == "/bin/bash")
    }

    @Test func legacyLoginItemStateComesFromItsJob() {
        let jobs: [[String: Any]] = [["Label": "other", "OnDemand": true], ["Label": "helper", "OnDemand": true], ["Label": "off", "OnDemand": false]]
        #expect(ModernLaunchAtLogin.isLegacyLoginItemEnabled(identifier: "helper", jobs: jobs))
        #expect(!ModernLaunchAtLogin.isLegacyLoginItemEnabled(identifier: "off", jobs: jobs))
        #expect(!ModernLaunchAtLogin.isLegacyLoginItemEnabled(identifier: "missing", jobs: jobs))
    }

    @Test(arguments: ["/usr/bin/true", "/usr/bin/false", "/missing/command"], [true, false])
    func backgroundCommandCompletesEvenWhenItFails(command: String, runInBash: Bool) async throws {
        let completed = LockedValue(false)
        AppShared.runInTerminal(script: command, runInBackground: true, runInBash: runInBash) { _ = completed.exchange(true) }
        try await waitForPluginCondition { completed.current }
    }

    @Test(arguments: ["en", "hr", "nl"])
    func toggleHelpShowsItsSeparator(language: String) throws {
        let url = try #require(Bundle.main.url(forResource: "Localizable", withExtension: "strings", subdirectory: nil, localization: language))
        let strings = try #require(NSDictionary(contentsOf: url) as? [String: String])
        #expect(strings[Localizable.Preferences.ShortcutsColumnToggleHelp.rawValue]?.hasPrefix("Enable/Disable") == true)
    }

    // MARK: Plugin preferences

    @Test func selectionFollowsTheIDIntoTheCurrentList() {
        let old = TestPlugin(id: "a", file: "a"), other = TestPlugin(id: "b", file: "b")
        let reloaded = TestPlugin(id: "a", file: "a")
        #expect(PluginsView.selectedPlugin(id: old.id, in: [other, reloaded]) === reloaded)
        #expect(PluginsView.selectedPlugin(id: "removed", in: [other, reloaded]) === other)
        #expect(PluginsView.selectedPlugin(id: nil, in: [other]) === other)
        #expect(PluginsView.selectedPlugin(id: "a", in: []) == nil)
    }

    private func withPluginFile(_ content: Data, _ body: (URL) async throws -> Void) async throws {
        let file = FileManager.default.temporaryDirectory.appendingPathComponent("\(UUID().uuidString).1d.sh")
        try content.write(to: file)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: file.path)
        defer { try? FileManager.default.removeItem(at: file) }
        try await body(file)
    }

    @Test func toggleShowsTheRealState() async throws {
        try await withPluginFile(Data("#!/bin/sh\necho hi\n".utf8)) { file in
            let plugin = ExecutablePlugin(fileURL: file, createSupportDirectories: false)
            defer {
                plugin.terminate()
                plugin.prefs.disabledPlugins.removeAll { $0 == plugin.id }
            }
            let toggle = PluginRowView.enabledBinding(for: plugin)
            #expect(toggle.wrappedValue)
            plugin.disable() // from the menu, a link or Shortcuts
            #expect(!toggle.wrappedValue)
            toggle.wrappedValue = true
            #expect(plugin.enabled)
            #expect(toggle.wrappedValue)
            try await waitForPluginOperation(plugin.operation)
        }
    }

    @Test func dependencyTextIsParsedForSaving() {
        #expect(PluginDetailsView.dependencies(from: " python, jq ,,") == ["python", "jq"])
        #expect(PluginDetailsView.dependencies(from: "").isEmpty)
    }

    @Test func resetDropsSavedMetadata() async throws {
        let scriptWithTitle = Data("#!/bin/sh\n# <xbar.title>From script</xbar.title>\necho hi\n".utf8)
        let binary = Data([0x23, 0x21, 0xFF, 0xFE, 0x00])
        for (content, expectedName) in [(scriptWithTitle, "From script"), (binary, nil)] as [(Data, String?)] {
            try await withPluginFile(content) { file in
                PluginMetadata.writeMetadata(metadata: PluginMetadata(name: "Saved"), fileURL: file)
                let plugin = ExecutablePlugin(fileURL: file, createSupportDirectories: false)
                defer { plugin.terminate() }
                #expect(plugin.metadata?.name == "Saved")
                PluginDetailsView.resetMetadata(of: plugin)
                #expect(plugin.metadata?.name == expectedName)
                try await waitForPluginOperation(plugin.operation)
            }
        }
    }
}
