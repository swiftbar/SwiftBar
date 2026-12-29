import Combine
import Foundation
import Testing

@testable import SwiftBar

private final class CountingFileManager: FileManager {
    var listings = 0

    override func contentsOfDirectory(at url: URL, includingPropertiesForKeys keys: [URLResourceKey]?, options mask: FileManager.DirectoryEnumerationOptions = []) throws -> [URL] {
        listings += 1
        return try super.contentsOfDirectory(at: url, includingPropertiesForKeys: keys, options: mask)
    }
}

private struct TemporaryFolder {
    let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)

    init() throws { try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true) }

    func remove() { try? FileManager.default.removeItem(at: url) }

    @discardableResult func add(_ path: String, _ content: String = "#!/bin/sh\necho hi\n") throws -> URL {
        let file = url.appendingPathComponent(path)
        try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data(content.utf8).write(to: file)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: file.path)
        return file
    }

    func link(_ path: String, to target: URL) throws {
        try FileManager.default.createSymbolicLink(at: url.appendingPathComponent(path), withDestinationURL: target)
    }

    func discovered(ignoring patterns: String = "") -> Set<String> {
        Set(discoverPluginFiles(in: url, ignoreRules: PluginIgnoreRules(content: patterns)).files
            .map { String($0.path.dropFirst(url.path.count + 1)) })
    }
}

struct PluginDiscoveryTests {
    @Test func symlinkedFoldersAreTraversedOnceAndCyclesEnd() throws {
        let folder = try TemporaryFolder(), outside = try TemporaryFolder()
        defer { folder.remove(); outside.remove() }
        try folder.add("real/a.sh")
        try outside.add("nested/b.sh")
        try outside.link("back", to: folder.url)
        try outside.link("self", to: outside.url)
        try folder.link("alias", to: folder.url.appendingPathComponent("real"))
        try folder.link("parent", to: folder.url.deletingLastPathComponent())
        try folder.link("outside", to: outside.url)

        #expect(folder.discovered() == ["real/a.sh", "outside/nested/b.sh"])
        let linked = discoverPluginFiles(in: folder.url, ignoreRules: PluginIgnoreRules(content: nil)).linkedDirectories
        #expect(linked.map(\.path) == [outside.url.resolvingSymlinksInPath().path])
    }

    @Test func largeSymlinkedFoldersAreSkippedEarly() throws {
        let folder = try TemporaryFolder(), large = try TemporaryFolder(), small = try TemporaryFolder(), deep = try TemporaryFolder()
        defer { [folder, large, small, deep].forEach { $0.remove() } }
        for index in 0 ..< 45 { try folder.add("own\(index).sh") }
        for index in 0 ..< 60 { try large.add("a/\(index).sh") }
        for index in 0 ..< 20 { try large.add("b\(index)/x.sh") }
        for index in 0 ..< 4 { try small.add("s\(index).sh") }
        for index in 0 ..< 30 { try deep.add("d\(index)/data.json") }
        try folder.link("large", to: large.url)
        try folder.link("small", to: small.url)
        try folder.link("deep", to: deep.url)

        let fileManager = CountingFileManager()
        let discovery = discoverPluginFiles(in: folder.url, ignoreRules: PluginIgnoreRules(content: nil), linkedEntryLimit: 25, fileManager: fileManager)
        #expect(discovery.files.count == 49)
        #expect(discovery.linkedDirectories.map(\.path) == [small.url.resolvingSymlinksInPath().path])
        #expect(fileManager.listings < 45)
    }

    @Test func ignoredContentsAreNotListed() throws {
        let folder = try TemporaryFolder(), outside = try TemporaryFolder()
        defer { folder.remove(); outside.remove() }
        try folder.add("sub/deep/a.sh")
        try folder.add("other/sub/b.sh")
        try outside.add("c.sh")
        try folder.link("linked", to: outside.url)
        let fileManager = CountingFileManager()
        let discovery = discoverPluginFiles(in: folder.url, ignoreRules: PluginIgnoreRules(content: "sub/**\nlinked/**"), fileManager: fileManager)
        #expect(discovery.files.map(\.lastPathComponent) == ["b.sh"])
        #expect(discovery.linkedDirectories.isEmpty)
        #expect(fileManager.listings == 3) // the plugin folder, other and other/sub
    }

    @Test func everyFolderIsListedOnce() throws {
        let folder = try TemporaryFolder()
        defer { folder.remove() }
        try folder.add("a/b/c/d/x.sh")
        try folder.add("ignored/deep/y.sh")
        let fileManager = CountingFileManager()
        let files = discoverPluginFiles(in: folder.url, ignoreRules: PluginIgnoreRules(content: "ignored"), fileManager: fileManager).files
        #expect(files.count == 1)
        #expect(fileManager.listings == 5)
    }

    @Test(arguments: [
        ("lib", ["keep.sh", "sub/keep.sh"]),
        ("lib/", ["keep.sh", "sub/keep.sh"]),
        ("sub/**", ["keep.sh", "lib/a.sh"]),
        ("sub/lib", ["keep.sh", "lib/a.sh", "sub/keep.sh"]),
        ("**/keep.sh", ["lib/a.sh", "sub/lib/deep/b.sh"]),
        ("**/lib/**", ["keep.sh", "sub/keep.sh"]),
        ("keep.sh/", ["keep.sh", "lib/a.sh", "sub/keep.sh", "sub/lib/deep/b.sh"]),
        ("# lib\n\n  k??p.*  ", ["lib/a.sh", "sub/lib/deep/b.sh"]),
        ("*.sh", []),
    ] as [(String, Set<String>)])
    func ignorePatterns(patterns: String, expected: Set<String>) throws {
        let folder = try TemporaryFolder()
        defer { folder.remove() }
        for path in ["keep.sh", "lib/a.sh", "sub/keep.sh", "sub/lib/deep/b.sh"] { try folder.add(path) }
        #expect(folder.discovered(ignoring: patterns) == expected)
    }

    @Test func managerReadsTheIgnoreFile() throws {
        let folder = try TemporaryFolder()
        defer { folder.remove() }
        try folder.add("lib/a.sh")
        try folder.add("b.sh")
        try folder.add(".swiftbarignore", "lib/\n")
        #expect(TestDirectoryPluginManager(pluginDirectoryURL: folder.url).getPluginList().map(\.lastPathComponent) == ["b.sh"])
    }

    @Test func filesSharingASyncPathDoNotTrap() throws {
        let folder = try TemporaryFolder()
        defer { folder.remove() }
        // A plugin folder that is itself named like a package.
        let first = try folder.add("Plugins.swiftbar/plugin.sh"), second = try folder.add("Plugins.swiftbar/other.sh")
        let result = syncFilePlugins(existingFilePlugins: [], freshFilePlugins: [first, second], previousFileStates: [:]) {
            TestPlugin(id: $0.path, file: $0.path)
        }
        #expect(result.loadedPlugins.count == 2)

        let old = [first, second].map { TestPlugin(id: $0.path, file: $0.path) }
        let merged = mergePluginsPreservingOrder(existingPlugins: old, removedPluginIDs: [], reloadedFilePlugins: result.loadedPlugins.reversed(), newShortcutPlugins: [])
        #expect(merged.map(\.id) == [first.path, second.path])
        #expect(!merged.contains { plugin in old.contains { $0 === plugin } })
    }
}

/// Serialized: some tests change shared preferences, always without suspending.
@Suite(.serialized)
@MainActor
struct PluginFolderLoadingTests {
    private func makeManager(_ url: URL) -> TestDirectoryPluginManager {
        let manager = TestDirectoryPluginManager(pluginDirectoryURL: url)
        manager.diagnosticsDirectoryURL = nil
        return manager
    }

    private func unload(_ manager: PluginManager) {
        manager.directoryObserver = nil
        manager.unloadPlugins(manager.plugins, clearDisabledState: false)
        manager.barItem.hide()
    }

    @Test func observerReportsNestedAndLinkedChangesAndARecreatedFolder() async throws {
        let folder = try TemporaryFolder(), linked = try TemporaryFolder()
        defer { folder.remove(); linked.remove() }
        try folder.add("sub/deep/a.sh")
        let changes = LockedValue(0)
        let observer = try DirectoryObserver(url: folder.url, linkedURLs: [linked.url]) { _ in _ = changes.exchange(changes.current + 1) }
        func expectChange(_ change: () throws -> Void) async throws {
            try await Task.sleep(for: .milliseconds(700))
            let count = changes.current
            try change()
            try await waitForPluginCondition { changes.current > count }
        }
        try await expectChange { try folder.add("sub/deep/a.sh", "changed content") }
        try await expectChange { try linked.add("b.sh") }
        try await expectChange { folder.remove() }
        try await expectChange { try folder.add("c.sh") }
        withExtendedLifetime(observer) {}
    }

    @Test func choosingTheSameFolderAgainKeepsPluginsRunning() async throws {
        let folder = try TemporaryFolder()
        defer { folder.remove() }
        try folder.add("a.1s.sh", "#!/bin/sh\necho run >> \"$0.runs\"\necho a\n")
        try folder.add(".swiftbarignore", "*.runs\n")
        let manager = makeManager(folder.url)
        defer { unload(manager) }
        manager.loadPlugins()
        let plugin = try #require(manager.plugins.first)
        func runs() -> Int { ((try? String(contentsOf: folder.url.appendingPathComponent("a.1s.sh.runs"))) ?? "").split(separator: "\n").count }
        try await waitForPluginCondition { runs() > 0 }

        manager.pluginFolderChosen()
        #expect(manager.plugins.first === plugin)
        let count = runs()
        try await waitForPluginCondition { runs() > count + 1 }
    }

    @Test func changesInSubfoldersReloadPlugins() async throws {
        let folder = try TemporaryFolder()
        defer { folder.remove() }
        try folder.add("sub/a.1d.sh")
        let manager = makeManager(folder.url)
        defer { unload(manager) }
        manager.loadPlugins()
        #expect(manager.plugins.count == 1)
        try await Task.sleep(for: .milliseconds(500))
        try folder.add("sub/b.1d.sh")
        try await waitForPluginCondition { manager.plugins.count == 2 }
    }

    @Test func unchangedReloadPublishesNothing() throws {
        let folder = try TemporaryFolder()
        defer { folder.remove() }
        try folder.add("a.1d.sh")
        let manager = makeManager(folder.url)
        defer { unload(manager) }
        manager.loadPlugins()
        let plugin = try #require(manager.plugins.first)
        var publications = 0
        let subscription = manager.objectWillChange.sink { publications += 1 }
        manager.loadPlugins()
        #expect(publications == 0)
        #expect(manager.plugins.first === plugin)
        subscription.cancel()
    }

    @Test func largeSymlinkedFolderDoesNotStopOtherPlugins() throws {
        let folder = try TemporaryFolder(), large = try TemporaryFolder()
        defer { folder.remove(); large.remove() }
        try folder.add("a.1d.sh")
        for index in 0 ..< 2000 { try Data("x".utf8).write(to: large.url.appendingPathComponent("\(index).sh")) }
        try folder.link("large", to: large.url)
        let manager = makeManager(folder.url)
        defer { unload(manager) }
        manager.warnedDirectoryURL = folder.url // an alert would block the test
        manager.loadPlugins()
        #expect(manager.plugins.map(\.name) == ["a"])
    }

    @Test func installedPluginReplacesLinkContentWithItsID() throws {
        let folder = try TemporaryFolder()
        defer { folder.remove() }
        let manager = makeManager(folder.url)
        defer { unload(manager) }
        try folder.add("a.1d.sh")
        manager.loadPlugins()
        let id = try #require(manager.plugins.first).id.replacingOccurrences(of: "a.1d.sh", with: "b.1d.sh")
        manager.setEphemeralPlugin(pluginId: id, content: "fake", isFromLink: true)
        manager.setEphemeralPlugin(pluginId: "other", content: "stays", isFromLink: true)
        #expect(manager.plugins.count == 3)

        try folder.add("b.1d.sh")
        manager.loadPlugins()
        #expect(manager.plugins.filter { $0.id == id }.map(\.type) == [.Executable])
        #expect(manager.menuBarItems[id]?.plugin?.type == .Executable)
        #expect(manager.plugins.contains { $0.id == "other" })
    }

    @Test func writesInsideALoadedPackageDoNotReloadIt() async throws {
        let folder = try TemporaryFolder()
        defer { folder.remove() }
        let main = try folder.add("tool.swiftbar/plugin.1d.sh")
        let manager = makeManager(folder.url)
        defer { unload(manager) }
        manager.loadPlugins()
        #expect(manager.plugins.count == 1)
        let package = main.deletingLastPathComponent().path
        #expect(manager.isWithinLoadedPackages([package, package + "/cache"]))
        // Events carry the real path, which starts with /private for temporary folders.
        #expect(manager.isWithinLoadedPackages([main.deletingLastPathComponent().path.replacingOccurrences(of: "/var/", with: "/private/var/")]))
        #expect(!manager.isWithinLoadedPackages([package, folder.url.path]))
        #expect(!manager.isWithinLoadedPackages([package + "2"]))
        #expect(!manager.isWithinLoadedPackages([]))
    }

    @Test func emptyFolderTerminatesFilePluginsAndKeepsEphemeralOnes() throws {
        let folder = try TemporaryFolder()
        defer { folder.remove() }
        let manager = makeManager(folder.url)
        defer { unload(manager) }
        let file = TestPlugin(id: "/gone.sh", file: "/gone.sh")
        let shortcut = TestPlugin(id: "shortcut-gone", file: "none", type: .Shortcut)
        let ephemeral = TestPlugin(id: "ephemeral-stays", file: "none", type: .Ephemeral)
        manager.plugins = [file, shortcut, ephemeral]

        manager.loadPlugins()

        #expect(file.terminateCallCount == 1)
        #expect(shortcut.terminateCallCount == 1)
        #expect(ephemeral.terminateCallCount == 0)
        #expect(manager.plugins.map(\.id) == [ephemeral.id])
        #expect(Array(manager.menuBarItems.keys) == [ephemeral.id])
    }

    @Test func loadedShortcutsAreNotCreatedAgain() throws {
        let folder = try TemporaryFolder()
        defer { folder.remove() }
        let manager = makeManager(folder.url)
        let prefs = manager.prefs
        let originalShortcuts = prefs.shortcutsPlugins, originalDisabled = prefs.disabledPlugins
        defer {
            unload(manager)
            prefs.shortcutsPlugins = originalShortcuts
            prefs.disabledPlugins = originalDisabled
        }
        func configuration(_ id: String) -> PersistentShortcutPlugin {
            PersistentShortcutPlugin(id: id, name: id, shortcut: "none", repeatString: "", cronString: "")
        }
        // Disabled, so that the test does not run any shortcut.
        prefs.disabledPlugins = ["shortcut-1", "shortcut-2"]
        prefs.shortcutsPlugins = [configuration("shortcut-1")]
        manager.loadPlugins()
        let first = try #require(manager.shortcutPlugins.first)
        #expect(manager.loadShortcutPlugins().isEmpty)

        prefs.shortcutsPlugins.append(configuration("shortcut-2"))
        #expect(manager.loadShortcutPlugins().map(\.id) == ["shortcut-2"])
        manager.loadPlugins()
        #expect(manager.shortcutPlugins.count == 2)
        #expect(manager.shortcutPlugins.first === first)

        prefs.shortcutsPlugins.removeFirst()
        manager.loadPlugins()
        #expect(manager.shortcutPlugins.map(\.id) == ["shortcut-2"])
    }

    @Test func missingFolderKeepsDisabledStateOfItsPlugins() throws {
        let folder = try TemporaryFolder()
        let manager = makeManager(folder.url)
        let prefs = manager.prefs
        let originalShortcuts = prefs.shortcutsPlugins, originalDisabled = prefs.disabledPlugins
        defer {
            unload(manager)
            prefs.shortcutsPlugins = originalShortcuts
            prefs.disabledPlugins = originalDisabled
        }
        let plugin = TestPlugin(id: "/volume/disabled.sh", file: "/volume/disabled.sh", enabled: false)
        manager.plugins = [plugin]
        prefs.disabledPlugins = [plugin.id, "shortcut-3"]
        prefs.shortcutsPlugins = [PersistentShortcutPlugin(id: "shortcut-3", name: "s", shortcut: "none", repeatString: "", cronString: "")]
        folder.remove()
        manager.loadPlugins()
        #expect(manager.plugins.map(\.id) == ["shortcut-3"])
        #expect(prefs.disabledPlugins.contains(plugin.id))
    }

    @Test func pluginsLoadWhenTheFolderReturns() async throws {
        let folder = try TemporaryFolder()
        folder.remove()
        defer { folder.remove() }
        let manager = makeManager(folder.url)
        defer { unload(manager) }
        manager.missingDirectoryCheckInterval = 0.05
        manager.loadPlugins()
        #expect(manager.plugins.isEmpty)
        #expect(manager.directoryObserver == nil)
        try folder.add("a.1d.sh")
        try await waitForPluginCondition { manager.plugins.count == 1 }
        #expect(manager.directoryObserver != nil)
    }

    @Test func missingFolderAtLaunchKeepsThePreference() throws {
        let folder = try TemporaryFolder()
        folder.remove()
        defer { folder.remove() }
        let app = AppDelegate()
        app.pluginManager = makeManager(folder.url)
        let originalPath = app.prefs.pluginDirectoryPath
        defer { app.prefs.pluginDirectoryPath = originalPath }
        app.prefs.pluginDirectoryPath = folder.url.path

        var answers: [MissingPluginFolderChoice] = [.retry, .chooseAnother, .continueWithoutPlugins]
        var askedPaths: [String] = []
        var chooserCount = 0
        app.resolveMissingPluginFolder(ask: { askedPaths.append($0); return answers.removeFirst() }, chooseFolder: { chooserCount += 1 })
        #expect(askedPaths == Array(repeating: folder.url.path, count: 3))
        #expect(chooserCount == 1)
        #expect(app.prefs.pluginDirectoryPath == folder.url.path)

        app.resolveMissingPluginFolder(ask: { _ in _ = try? folder.add("a.sh"); return .retry }, chooseFolder: {})
        app.resolveMissingPluginFolder(ask: { _ in Issue.record("The folder is back"); return .continueWithoutPlugins }, chooseFolder: {})
    }

    // MARK: System report

    @Test func routineReportsAreCombinedAndWrittenLater() async throws {
        let folder = try TemporaryFolder()
        defer { folder.remove() }
        let manager = makeManager(folder.url)
        defer { unload(manager) }
        manager.diagnosticsDirectoryURL = folder.url.appendingPathComponent("Diagnostics")
        manager.systemReportDelay = 0.2
        let report = try #require(manager.latestSystemReportURL())
        for index in 0 ..< 5 { manager.scheduleSystemReport(reason: "event-\(index)") }
        #expect(!FileManager.default.fileExists(atPath: report.path))
        try await waitForPluginCondition { FileManager.default.fileExists(atPath: report.path) }
        let text = try String(contentsOf: report, encoding: .utf8)
        #expect(text.contains("Reason: event-4"))
        #expect(text.contains("== Runtime Plugins =="))
    }

    @Test func explicitReportIsWrittenAtOnce() throws {
        let folder = try TemporaryFolder()
        defer { folder.remove() }
        try folder.add("candidate.sh")
        let manager = makeManager(folder.url)
        manager.diagnosticsDirectoryURL = folder.url.appendingPathComponent(".Diagnostics")
        manager.plugins = [TestPlugin(id: "reported", file: "/tmp/reported.sh")]
        defer { unload(manager) }
        let url = try #require(manager.persistLatestSystemReport(reason: "manual-open"))
        let text = try String(contentsOf: url, encoding: .utf8)
        #expect(text.contains("Reason: manual-open"))
        #expect(text.contains("candidate.sh"))
        #expect(text.contains("  id: reported"))
    }

    @Test func quarantineAttributeIsReadDirectly() throws {
        let folder = try TemporaryFolder()
        defer { folder.remove() }
        let file = try folder.add("a.sh")
        let manager = makeManager(folder.url)
        #expect(manager.quarantineAttribute(for: file) == nil)
        try file.setExtendedAttribute(data: Data("0081;0;Test;".utf8), forName: "com.apple.quarantine")
        #expect(manager.quarantineAttribute(for: file)?.contains("Test") == true)
    }
}
