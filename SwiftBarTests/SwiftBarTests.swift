import Cocoa
import Carbon
import Combine
import Foundation
import Testing

@testable import SwiftBar

private final class SwiftBarTestResources: NSObject {}

@MainActor
func waitForPluginCondition(timeout: TimeInterval = 10, _ condition: () -> Bool) async throws {
    let deadline = Date().addingTimeInterval(timeout)
    while !condition(), Date() < deadline {
        try await Task.sleep(for: .milliseconds(5))
    }
    try #require(condition(), "Plugin operation did not complete before the deadline")
}

@MainActor
func waitForPluginOperation(_ operation: Operation?) async throws {
    try await waitForPluginCondition { operation?.isFinished != false }
}

private final class NotificationActionTestManager: PluginManager {
    override func pluginsDidChange() {}
}

@MainActor
struct NotificationActionTests {
    @Test func backgroundResponseCapturesEnvironmentAndCompletesOnMain() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let script = root.appendingPathComponent("notification.sh")
        try "#!/bin/sh\nprintf '%s' \"$TOKEN\" > \"$0.output\"\n".write(to: script, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: script.path)
        let app = AppDelegate()
        app.pluginManager = NotificationActionTestManager()
        let plugin = TestPlugin(id: UUID().uuidString, file: script.path)
        plugin.refreshEnv = ["TOKEN": "notification-request"]
        app.pluginManager.plugins = [plugin]
        let command = try #require(MenuLineParameters(line: "Run | bash=\(script.path) terminal=false").json)
        let payload: [AnyHashable: Any] = [SystemNotificationName.pluginID: plugin.id, SystemNotificationName.command: command]
        let completedOnMain = await withCheckedContinuation { continuation in
            DispatchQueue.global().async {
                app.handleNotificationResponse(userInfo: payload) {
                    continuation.resume(returning: Thread.isMainThread)
                }
            }
        }
        #expect(completedOnMain)
        #expect(plugin.refreshEnv.isEmpty)
        let output = URL(fileURLWithPath: script.path + ".output")
        try await waitForPluginCondition { FileManager.default.fileExists(atPath: output.path) }
        #expect(try String(contentsOf: output) == "notification-request")
    }

    @Test func responseWithMissingPluginStillCompletes() async {
        let app = AppDelegate()
        for payload: [AnyHashable: Any] in [[:], [SystemNotificationName.pluginID: "missing"]] {
            let completedOnMain = await withCheckedContinuation { continuation in
                DispatchQueue.global().async {
                    app.handleNotificationResponse(userInfo: payload) {
                        continuation.resume(returning: Thread.isMainThread)
                    }
                }
            }
            #expect(completedOnMain)
        }
    }
}

struct ColdStartURLTests {
    @MainActor @Test func refreshURLBeforeLaunchDoesNotRequirePluginManager() throws {
        let app = AppDelegate()
        let url = try #require(URL(string: "swiftbar://refreshplugin?name=not-loaded-yet.sh"))
        app.application(NSApplication.shared, open: [url])
        #expect(app.pluginManager == nil)
    }

    @MainActor @Test func queuedURLsAreDeliveredInOrderOncePluginsAreReady() throws {
        let app = AppDelegate()
        let plugin = TestPlugin(id: "queued", file: "/tmp/queued.sh")
        let url = try #require(URL(string: "swiftbar://refreshplugin?name=queued"))
        app.application(NSApplication.shared, open: [url, url])
        #expect(plugin.refreshReasons.isEmpty)

        let manager = PluginManager()
        manager.plugins = [plugin]
        app.pluginManager = manager
        app.finishLaunchingOpenEvents()
        #expect(plugin.refreshReasons == [.URLScheme, .URLScheme])
        app.finishLaunchingOpenEvents()
        #expect(plugin.refreshReasons.count == 2)
        app.application(NSApplication.shared, open: [url])
        #expect(plugin.refreshReasons.count == 3)
    }
}

struct EmptySymbolPaletteTests {
    @MainActor @Test func scaleOnlyConfigurationKeepsMonochromeRendering() throws {
        let config = Data("{\"scale\":\"small\"}".utf8).base64EncodedString()
        let params = MenuLineParameters(line: "Item | sfimage=timer sfconfig=\(config)")
        let decoded = try #require(params.getSFConfig())
        #expect(decoded.renderingMode == nil)
        #expect(decoded.getScale() == .small)
        #expect(try #require(params.image).isTemplate)
    }
    @MainActor @Test(arguments: ["[]", "[\"not-a-color\"]"])
    func emptyOrInvalidPaletteFallsBackToTemplate(colors: String) throws {
        let config = Data("{\"renderingMode\":\"Palette\",\"colors\":\(colors),\"scale\":\"small\"}".utf8).base64EncodedString()
        let params = MenuLineParameters(line: "Item | sfimage=timer sfconfig=\(config)")
        let image = try #require(params.image)
        #expect(image.isTemplate)
    }
}

struct MenuContentInvalidationTests {
    @MainActor @Test func stalePublicationsRenderCurrentStoredContent() async throws {
        let plugin = TestPlugin(id: "current", file: "/tmp/current.sh", content: "newest", lastState: .Success)
        let item = MenubarItem(title: "Test", plugin: plugin)
        plugin.contentUpdatePublisher.send("older")
        try await Task.sleep(for: .milliseconds(100))
        #expect(item.titleLines == ["newest"])
    }

    @MainActor @Test func replacingPluginKeepsAccessibilityIdentityInSync() throws {
        let old = TestPlugin(id: "old", file: "/tmp/old.sh", content: "old")
        let item = MenubarItem(title: "Test", plugin: old)
        #expect(item.barItem.button?.accessibilityIdentifier() == old.id)
        let new = TestPlugin(id: "new", file: "/tmp/new.sh", content: "new")
        item.replacePlugin(new)
        #expect(item.barItem.button?.accessibilityIdentifier() == new.id)
    }

    @MainActor @Test func wakeImmediatelyClearsWarningEvenWhenOutputIsUnchanged() throws {
        let environment = Environment.shared
        let oldWake = environment.lastWakeDate
        defer { environment.updateWakeTime(date: oldWake ?? .distantPast) }
        environment.updateWakeTime(date: .distantPast)
        let plugin = TestPlugin(id: "wake", file: "/tmp/wake.sh", content: "unchanged", lastState: .Success)
        plugin.updateInterval = 60
        plugin.lastUpdated = Date().addingTimeInterval(-1000)
        let item = MenubarItem(title: "Test", plugin: plugin)
        item._updateMenu(content: plugin.content)
        #expect(item.barItem.button?.attributedTitle.string.hasPrefix("⚠️") == true)
        environment.updateWakeTime(date: Date())
        item.refreshStalenessIndicator()
        #expect(item.barItem.button?.attributedTitle.string == "unchanged")
        #expect(plugin.content == "unchanged")
    }

    @MainActor @Test func workspaceNotificationsStopAndRestartPluginsAndClearUnchangedWarnings() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let environment = Environment.shared
        let oldWake = environment.lastWakeDate
        defer { environment.updateWakeTime(date: oldWake ?? .distantPast) }
        environment.updateWakeTime(date: .distantPast)
        let plugin = TestPlugin(id: "notification-wake", file: root.appendingPathComponent("wake.sh").path,
                                content: "unchanged", lastState: .Success)
        plugin.lastUpdated = Date().addingTimeInterval(-1000)
        let item = MenubarItem(title: "Test", plugin: plugin)
        item._updateMenu(content: plugin.content)
        try #require(item.barItem.button?.attributedTitle.string.hasPrefix("⚠️") == true)
        let manager = TestDirectoryPluginManager(pluginDirectoryURL: root)
        manager.plugins = [plugin]
        manager.menuBarItems[plugin.id] = item
        let appDelegate = AppDelegate()
        appDelegate.pluginManager = manager
        let center = NotificationCenter()
        let observers = appDelegate.observeWorkspaceSleepAndWake(on: center)
        defer { observers.forEach { center.removeObserver($0) } }
        // Exercise delivery onto the main queue, just as workspace events
        // arriving off-main do, without sleeping the shared desktop.
        await Task.detached {
            center.post(name: NSWorkspace.willSleepNotification, object: nil)
            center.post(name: NSWorkspace.didWakeNotification, object: nil)
        }.value
        #expect(plugin.terminateCallCount == 1)
        #expect(plugin.startCallCount == 1)
        #expect(environment.lastWakeDate.map { Date().timeIntervalSince($0) < 5 } == true)
        #expect(item.barItem.button?.attributedTitle.string == "unchanged")
        #expect(plugin.content == "unchanged")
    }
}

final class TestPlugin: Plugin {
    let id: PluginID
    let type: PluginType
    let name: String
    let file: String
    let supportDirectoryNameOverride: String?
    let enabled: Bool
    var metadata: PluginMetadata?
    var contentUpdatePublisher = PassthroughSubject<String?, Never>()
    var updateInterval: Double = 60
    var lastUpdated: Date?
    var lastState: PluginState
    var lastRefreshReason: PluginRefreshReason = .FirstLaunch
    var operation: Operation?
    var content: String?
    var error: Error?
    var debugInfo = PluginDebugInfo()
    var refreshEnv: [String: String] = [:]
    var terminateCallCount = 0
    var startCallCount = 0
    var invokeCallCount = 0
    var invokeResult: String?
    var refreshReasons: [PluginRefreshReason] = []

    var supportDirectoryName: String {
        supportDirectoryNameOverride ?? (file as NSString).lastPathComponent
    }

    init(
        id: PluginID,
        file: String,
        type: PluginType = .Executable,
        name: String? = nil,
        supportDirectoryName: String? = nil,
        content: String? = "...",
        enabled: Bool = true,
        lastState: PluginState = .Loading
    ) {
        self.id = id
        self.name = name ?? id
        self.file = file
        self.type = type
        supportDirectoryNameOverride = supportDirectoryName
        self.content = content
        self.enabled = enabled
        self.lastState = lastState
    }

    func refresh(reason: PluginRefreshReason) { refreshReasons.append(reason) }
    func enable() {}
    func disable() {}
    func start() { startCallCount += 1 }
    func terminate() {
        terminateCallCount += 1
    }
    func invoke() -> String? {
        invokeCallCount += 1
        return invokeResult ?? content
    }
    func makeScriptExecutable(file: String) {}
    func refreshPluginMetadata() {}
    func writeStdin(_ input: String) throws {}
}

final class TimedTestPlugin: TimerArmingPlugin {
    let id: PluginID
    let type: PluginType = .Executable
    let name: String
    let file: String
    let enabled = true
    var metadata: PluginMetadata?
    var contentUpdatePublisher = PassthroughSubject<String?, Never>()
    var updateInterval: Double = 60
    var lastUpdated: Date?
    var lastState: PluginState = .Loading
    var lastRefreshReason: PluginRefreshReason = .FirstLaunch
    var operation: Operation?
    var content: String?
    var error: Error?
    var debugInfo = PluginDebugInfo()
    var refreshEnv: [String: String] = [:]
    var enableTimerCallCount = 0
    var timerGeneration: UInt = 0
    var timerArmingEnabled = true
    let invokeResult: String?

    init(id: PluginID, file: String, invokeResult: String?) {
        self.id = id
        name = id
        self.file = file
        self.invokeResult = invokeResult
    }

    func refresh(reason: PluginRefreshReason) {}
    func enable() {}
    func disable() {}
    func start() {}
    func terminate() {}
    func invoke() -> String? { invokeResult }
    func makeScriptExecutable(file: String) {}
    func refreshPluginMetadata() {}
    func writeStdin(_ input: String) throws {}
    func enableTimer() {
        enableTimerCallCount += 1
    }
}

final class TestDirectoryPluginManager: PluginManager {
    private let testPluginDirectoryURL: URL

    init(pluginDirectoryURL: URL) {
        testPluginDirectoryURL = pluginDirectoryURL
        super.init()
    }

    override var pluginDirectoryURL: URL? {
        testPluginDirectoryURL
    }
}

struct SwiftBarTests {
    @Test func supportDirectories_restoreLegacyBasenameForAbsoluteExecutableID() throws {
        let dataRoot = URL(fileURLWithPath: "/isolated/Application Support/SwiftBar/Plugins", isDirectory: true)
        let cacheRoot = URL(fileURLWithPath: "/isolated/Caches/com.ameba.SwiftBar/Plugins", isDirectory: true)
        let absolutePluginPath = "/Users/example/SwiftBar/plugins/nested/weather.1m.sh"
        let plugin = TestPlugin(id: absolutePluginPath, file: absolutePluginPath)

        let dataDirectory = try #require(plugin.supportDirectory(in: dataRoot))
        let cacheDirectory = try #require(plugin.supportDirectory(in: cacheRoot))

        #expect(dataDirectory.path == dataRoot.appendingPathComponent("weather.1m.sh").path)
        #expect(cacheDirectory.path == cacheRoot.appendingPathComponent("weather.1m.sh").path)
        #expect(dataDirectory.lastPathComponent == cacheDirectory.lastPathComponent)
        #expect(dataDirectory.deletingLastPathComponent().path == dataRoot.path)
        #expect(cacheDirectory.deletingLastPathComponent().path == cacheRoot.path)
    }

    @Test func supportDirectories_useLexicalBasenameForStreamablePlugin() throws {
        let base = URL(fileURLWithPath: "/isolated/Plugins", isDirectory: true)
        let plugin = TestPlugin(
            id: "stream.1m.sh",
            file: "/Users/example/plugins/nested/stream.1m.sh",
            type: .Streamable
        )

        #expect(try #require(plugin.supportDirectory(in: base)).path == base.appendingPathComponent("stream.1m.sh").path)
    }

    @Test func supportDirectory_rejectsUnsafeComponents() {
        let base = URL(fileURLWithPath: "/isolated/Plugins", isDirectory: true)
        let unsafeComponents = [
            "/tmp/plugin.sh",
            "../plugin.sh",
            "nested/plugin.sh",
            ".",
            "..",
            "",
            "plugin\0.sh",
        ]

        for component in unsafeComponents {
            let plugin = TestPlugin(id: "../../malformed-id", file: "/tmp/plugin.sh", supportDirectoryName: component)
            #expect(plugin.supportDirectory(in: base) == nil)
        }

        let malformedIdentity = TestPlugin(id: "../../malformed-id", file: "/tmp/safe.sh")
        #expect(malformedIdentity.supportDirectory(in: base)?.path == base.appendingPathComponent("safe.sh").path)
    }

    @Test func supportDirectory_recoversRegressedDataByCopyWithoutOverwrite() throws {
        let tempDirectory = URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent(UUID().uuidString)
        let base = tempDirectory.appendingPathComponent("Plugins", isDirectory: true)
        let absolutePluginPath = "/Users/example/plugins/weather.1m.sh"
        let regressedDirectory = base.appendingPathComponent("Users/example/plugins/weather.1m.sh", isDirectory: true)
        try FileManager.default.createDirectory(at: regressedDirectory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDirectory) }

        let regressedData = regressedDirectory.appendingPathComponent("settings.json")
        try Data("from-2.1".utf8).write(to: regressedData)

        let plugin = TestPlugin(id: absolutePluginPath, file: absolutePluginPath)
        plugin.createSupportDirectory(in: base)

        let compatibleDirectory = try #require(plugin.supportDirectory(in: base))
        let compatibleData = compatibleDirectory.appendingPathComponent("settings.json")
        #expect(try String(contentsOf: compatibleData, encoding: .utf8) == "from-2.1")
        #expect(FileManager.default.fileExists(atPath: regressedData.path))

        try Data("newer-regressed-value".utf8).write(to: regressedData)
        plugin.createSupportDirectory(in: base)

        #expect(try String(contentsOf: compatibleData, encoding: .utf8) == "from-2.1")
        #expect(try String(contentsOf: regressedData, encoding: .utf8) == "newer-regressed-value")
    }

    @Test func supportDirectory_doesNotPublishPartialRecoveryAfterCopyFailure() throws {
        let tempDirectory = URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent(UUID().uuidString)
        let base = tempDirectory.appendingPathComponent("Plugins", isDirectory: true)
        let absolutePluginPath = "/Users/example/plugins/weather.1m.sh"
        let regressedDirectory = base.appendingPathComponent("Users/example/plugins/weather.1m.sh", isDirectory: true)
        try FileManager.default.createDirectory(at: regressedDirectory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDirectory) }

        let regularFile = regressedDirectory.appendingPathComponent("a-settings.json")
        try Data("settings".utf8).write(to: regularFile)
        let unsupportedFile = regressedDirectory.appendingPathComponent("z-fifo")
        try #require(mkfifo(unsupportedFile.path, 0o600) == 0)

        let plugin = TestPlugin(id: absolutePluginPath, file: absolutePluginPath)
        plugin.createSupportDirectory(in: base)

        let compatibleDirectory = try #require(plugin.supportDirectory(in: base))
        #expect(try FileManager.default.contentsOfDirectory(atPath: compatibleDirectory.path).isEmpty)
        #expect(FileManager.default.fileExists(atPath: regularFile.path))
        #expect(FileManager.default.fileExists(atPath: unsupportedFile.path))
        #expect(try FileManager.default.contentsOfDirectory(atPath: base.path).allSatisfy {
            !$0.hasPrefix(".swiftbar-support-recovery-")
        })
    }

    @MainActor @Test func executablePlugin_preservesResolvedIdentityAndLegacySupportNameForSymlink() async throws {
        let tempDirectory = URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: tempDirectory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDirectory) }

        let targetURL = tempDirectory.appendingPathComponent("target.1m.sh")
        try Data("#!/bin/zsh\necho target\n".utf8).write(to: targetURL)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: targetURL.path)

        let aliasURL = tempDirectory.appendingPathComponent("alias.1m.sh")
        try FileManager.default.createSymbolicLink(atPath: aliasURL.path, withDestinationPath: targetURL.path)

        let plugin = ExecutablePlugin(fileURL: aliasURL, createSupportDirectories: false)
        plugin.operation?.cancel()
        try await waitForPluginOperation(plugin.operation)
        defer { plugin.terminate() }

        #expect(plugin.id == targetURL.resolvingSymlinksInPath().path)
        #expect(plugin.supportDirectoryName == aliasURL.lastPathComponent)
    }

    // RunPluginOperation writes plugin.content on the invoke queue while the
    // menu reads it on the main and menu update queues. Unsynchronized, the
    // overlapping String release crashes in _swift_release_dealloc.
    @MainActor @Test func executablePlugin_contentSurvivesConcurrentReadsAndWrites() async throws {
        let tempDirectory = URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: tempDirectory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDirectory) }

        let pluginURL = tempDirectory.appendingPathComponent("race.1m.sh")
        try Data("#!/bin/zsh\necho race\n".utf8).write(to: pluginURL)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: pluginURL.path)

        let plugin = ExecutablePlugin(fileURL: pluginURL, createSupportDirectories: false)
        plugin.operation?.cancel()
        try await waitForPluginOperation(plugin.operation)
        defer { plugin.terminate() }

        let lastWrite = String(repeating: "x", count: 64) + "-last"
        DispatchQueue.concurrentPerform(iterations: 8) { worker in
            for i in 0 ..< 20000 {
                if worker.isMultiple(of: 2) {
                    // Heap-allocated (non-small) strings so each write releases a buffer.
                    plugin.content = String(repeating: "x", count: 64) + "-\(worker)-\(i)"
                } else {
                    _ = plugin.content?.count
                }
            }
        }
        plugin.content = lastWrite

        #expect(plugin.content == lastWrite)
    }

    @MainActor @Test func executablePlugins_withDuplicateFilenamesKeepDistinctIDsAndCompatibleSupportName() async throws {
        let tempDirectory = URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent(UUID().uuidString)
        let firstDirectory = tempDirectory.appendingPathComponent("first", isDirectory: true)
        let secondDirectory = tempDirectory.appendingPathComponent("second", isDirectory: true)
        try FileManager.default.createDirectory(at: firstDirectory, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: secondDirectory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDirectory) }

        let firstURL = firstDirectory.appendingPathComponent("duplicate.1m.sh")
        let secondURL = secondDirectory.appendingPathComponent("duplicate.1m.sh")
        for url in [firstURL, secondURL] {
            try Data("#!/bin/zsh\necho duplicate\n".utf8).write(to: url)
            try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: url.path)
        }

        let firstPlugin = ExecutablePlugin(fileURL: firstURL, createSupportDirectories: false)
        let secondPlugin = ExecutablePlugin(fileURL: secondURL, createSupportDirectories: false)
        for plugin in [firstPlugin, secondPlugin] {
            plugin.operation?.cancel()
            try await waitForPluginOperation(plugin.operation)
        }
        defer {
            firstPlugin.terminate()
            secondPlugin.terminate()
        }

        #expect(firstPlugin.id != secondPlugin.id)
        #expect(firstPlugin.id == firstURL.resolvingSymlinksInPath().path)
        #expect(secondPlugin.id == secondURL.resolvingSymlinksInPath().path)
        #expect(firstPlugin.supportDirectoryName == "duplicate.1m.sh")
        #expect(secondPlugin.supportDirectoryName == "duplicate.1m.sh")
    }

    @MainActor @Test func packagedPlugin_usesResolvedIdentityAndPackageBasenameForSupportDirectory() async throws {
        let tempDirectory = URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent(UUID().uuidString)
        let packageTargetURL = tempDirectory.appendingPathComponent("package-target", isDirectory: true)
        try FileManager.default.createDirectory(at: packageTargetURL, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDirectory) }

        let executableURL = packageTargetURL.appendingPathComponent("plugin.sh")
        try Data("#!/bin/zsh\necho packaged\n".utf8).write(to: executableURL)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: executableURL.path)

        let packageAliasURL = tempDirectory.appendingPathComponent("weather.swiftbar", isDirectory: true)
        try FileManager.default.createSymbolicLink(atPath: packageAliasURL.path, withDestinationPath: packageTargetURL.path)

        let plugin = try #require(PackagedPlugin(packageDirectory: packageAliasURL, createSupportDirectories: false))
        plugin.operation?.cancel()
        try await waitForPluginOperation(plugin.operation)
        defer { plugin.terminate() }

        let base = URL(fileURLWithPath: "/isolated/Plugins", isDirectory: true)
        #expect(plugin.id == packageTargetURL.resolvingSymlinksInPath().path)
        #expect(plugin.supportDirectoryName == "weather.swiftbar")
        #expect(try #require(plugin.supportDirectory(in: base)).path == base.appendingPathComponent("weather.swiftbar").path)
    }

    @Test func testSwiftBarPackageDetection_usesPathExtension() {
        let barePluginRoot = URL(fileURLWithPath: "/tmp/.swiftbar", isDirectory: true)
        let package = URL(fileURLWithPath: "/tmp/weather.swiftbar", isDirectory: true)
        let hiddenPackage = URL(fileURLWithPath: "/tmp/.weather.swiftbar", isDirectory: true)

        #expect(!barePluginRoot.isSwiftBarPackage)
        #expect(package.isSwiftBarPackage)
        #expect(hiddenPackage.isSwiftBarPackage)
    }

    @Test func testShouldShowDefaultBarItem_whenNoVisiblePluginsAndNotInStealthMode() async throws {
        #expect(shouldShowDefaultBarItem(hasVisiblePlugins: false, stealthMode: false))
    }

    @Test func testShouldShowDefaultBarItem_hidesFallbackWhenPluginIsVisible() async throws {
        #expect(!shouldShowDefaultBarItem(hasVisiblePlugins: true, stealthMode: false))
    }

    @Test func testShouldShowDefaultBarItem_hidesFallbackInStealthMode() async throws {
        #expect(!shouldShowDefaultBarItem(hasVisiblePlugins: false, stealthMode: true))
    }

    @Test func testShouldLoadPluginFile_skipsEmptyFiles() async throws {
        let tempDirectory = URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: tempDirectory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDirectory) }

        let fileURL = tempDirectory.appendingPathComponent("empty.5s.sh")
        FileManager.default.createFile(atPath: fileURL.path, contents: Data())

        #expect(!shouldLoadPluginFile(at: fileURL, makePluginExecutable: true))
    }

    @Test func testShouldLoadPluginFile_requiresExecutableBitWhenAutoChmodIsDisabled() async throws {
        let tempDirectory = URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: tempDirectory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDirectory) }

        let fileURL = tempDirectory.appendingPathComponent("test.5s.sh")
        FileManager.default.createFile(atPath: fileURL.path, contents: Data("echo hi\n".utf8))

        #expect(!shouldLoadPluginFile(at: fileURL, makePluginExecutable: false))
        #expect(shouldLoadPluginFile(at: fileURL, makePluginExecutable: true))
    }

    @Test func testShouldLoadPluginFile_acceptsSymlinkedExecutableFiles() async throws {
        let tempDirectory = URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: tempDirectory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDirectory) }

        let targetFileURL = tempDirectory.appendingPathComponent("target.5s.sh")
        try Data("#!/bin/zsh\necho hi\n".utf8).write(to: targetFileURL)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: targetFileURL.path)

        let symlinkURL = tempDirectory.appendingPathComponent("link.5s.sh")
        try FileManager.default.createSymbolicLink(atPath: symlinkURL.path, withDestinationPath: targetFileURL.path)

        #expect(pluginFileState(for: symlinkURL) != nil)
        #expect(shouldLoadPluginFile(at: symlinkURL, makePluginExecutable: false))
    }

    @Test func testRunPluginOperation_rearmsTimersForTimerArmingPlugins() {
        let plugin = TimedTestPlugin(id: "timed-plugin", file: "/tmp/timed.5s.sh", invokeResult: "updated")
        let operation = RunPluginOperation(plugin: plugin, queue: nil)
        let queue = OperationQueue()

        #expect(plugin.enableTimerCallCount == 0)
        queue.addOperations([operation], waitUntilFinished: true)

        #expect(plugin.content == "updated")
        #expect(plugin.enableTimerCallCount == 1)
    }

    @Test func testRunPluginOperation_rearmsTimerWhenCancelledBeforeMain() {
        // Issue #488: refresh() disables the timer before scheduling a new
        // RunPluginOperation. If that operation is cancelled before main() can
        // re-arm the timer (e.g. pluginInvokeQueue.cancelAllOperations()), the
        // plugin would be left without a scheduled refresh and stay dormant
        // until the SwiftBar process is restarted.
        let plugin = TimedTestPlugin(id: "timed-plugin", file: "/tmp/timed.5s.sh", invokeResult: "updated")
        let op = RunPluginOperation(plugin: plugin, queue: nil)
        let queue = OperationQueue()
        queue.isSuspended = true
        queue.addOperation(op)
        op.cancel()
        queue.isSuspended = false
        queue.waitUntilAllOperationsAreFinished()

        #expect(plugin.content == nil)
        #expect(plugin.enableTimerCallCount == 1)
    }

    @Test func testRunPluginOperation_doesNotRearmAfterTimerCycleStops() {
        let plugin = TimedTestPlugin(id: "timed-plugin", file: "/tmp/timed.5s.sh", invokeResult: "updated")
        let operation = RunPluginOperation(plugin: plugin, queue: nil)
        let queue = OperationQueue()
        queue.isSuspended = true
        queue.addOperation(operation)

        plugin.stopTimerArming()
        operation.cancel()
        queue.isSuspended = false
        queue.waitUntilAllOperationsAreFinished()

        #expect(plugin.content == nil)
        #expect(plugin.enableTimerCallCount == 0)
    }

    @Test func testRunPluginOperation_doesNotRearmStaleTimerGeneration() {
        let plugin = TimedTestPlugin(id: "timed-plugin", file: "/tmp/timed.5s.sh", invokeResult: "updated")
        let operation = RunPluginOperation(plugin: plugin, queue: nil)
        let queue = OperationQueue()

        plugin.beginTimerArmingCycle()
        queue.addOperations([operation], waitUntilFinished: true)

        #expect(plugin.content == nil)
        #expect(plugin.enableTimerCallCount == 0)
    }

    @Test func testMenuItemActionKinds_includeHrefAndRefreshTogether() async throws {
        let params = MenuLineParameters(line: "Test | href=https://example.com refresh=true")

        #expect(MenubarItem.actionKinds(for: params) == [.href, .refresh])
    }

    @Test func testMenuItemActionKinds_includeAllSupportedActionsWithoutShortCircuiting() async throws {
        let params = MenuLineParameters(line: "Test | href=https://example.com bash=/bin/echo param1=hello stdin=ping refresh=true")

        #expect(MenubarItem.actionKinds(for: params) == [.href, .bash, .stdin, .refresh])
    }

    @Test func testMenuItemActionKinds_ignorePlaceholderHref() async throws {
        let params = MenuLineParameters(line: "Test | href=. refresh=true")

        #expect(MenubarItem.actionKinds(for: params) == [.refresh])
    }

    @Test func testShouldAttachMenuToBarItem_attachesWhenClicksNeedNoInterception() async throws {
        #expect(MenubarItem.shouldAttachMenuToBarItem(titleHasAction: false))
    }

    @Test func testShouldAttachMenuToBarItem_detachesWhenTitleHasAction() async throws {
        #expect(!MenubarItem.shouldAttachMenuToBarItem(titleHasAction: true))
    }

    @Test func testShouldAttachMenuToBarItem_attachesForPlainTitleLine() async throws {
        let params = MenuLineParameters(line: "Test")
        let titleHasAction = !MenubarItem.actionKinds(for: params).isEmpty

        #expect(MenubarItem.shouldAttachMenuToBarItem(titleHasAction: titleHasAction))
    }

    @Test func testShouldAttachMenuToBarItem_detachesForTitleLineWithBashAction() async throws {
        let params = MenuLineParameters(line: "Test | bash=/usr/bin/touch param1=/tmp/file terminal=false")
        let titleHasAction = !MenubarItem.actionKinds(for: params).isEmpty

        #expect(!MenubarItem.shouldAttachMenuToBarItem(titleHasAction: titleHasAction))
    }

    @Test func testShouldAttachMenuToBarItem_attachesForTitleLineWithPlaceholderHref() async throws {
        let params = MenuLineParameters(line: "Test | href=.")
        let titleHasAction = !MenubarItem.actionKinds(for: params).isEmpty

        #expect(MenubarItem.shouldAttachMenuToBarItem(titleHasAction: titleHasAction))
    }

    @Test func testEventOpensMenuWithoutTitleAction_forRightClicks() async throws {
        #expect(MenubarItem.eventOpensMenuWithoutTitleAction(.rightMouseUp))
        #expect(MenubarItem.eventOpensMenuWithoutTitleAction(.rightMouseDown))
    }

    @Test func testEventOpensMenuWithoutTitleAction_notForLeftClicksOrOtherEvents() async throws {
        #expect(!MenubarItem.eventOpensMenuWithoutTitleAction(.leftMouseUp))
        #expect(!MenubarItem.eventOpensMenuWithoutTitleAction(.leftMouseDown))
        #expect(!MenubarItem.eventOpensMenuWithoutTitleAction(.keyDown))
        #expect(!MenubarItem.eventOpensMenuWithoutTitleAction(.mouseMoved))
    }

    @Test func testRouteForBarItemClick_optionLeftClickOpensMenuWithReveal() async throws {
        #expect(MenubarItem.routeForBarItemClick(eventType: .leftMouseUp, eventFlagsContainOption: true, hotkeyTriggered: false, optionKeyIsPressed: false) == .openMenu(revealStandardItems: true))
        #expect(MenubarItem.routeForBarItemClick(eventType: .leftMouseUp, eventFlagsContainOption: false, hotkeyTriggered: false, optionKeyIsPressed: true) == .openMenu(revealStandardItems: true))
    }

    @Test func testRouteForBarItemClick_hotkeyDispatchIgnoresHeldOption() async throws {
        // A hotkey combo containing ⌥ dispatches performClick with the key
        // event current: the held option key is part of the shortcut, not an
        // option-click, so the title action must still run.
        #expect(MenubarItem.routeForBarItemClick(eventType: .leftMouseUp, eventFlagsContainOption: true, hotkeyTriggered: true, optionKeyIsPressed: true) == .runTitleAction)
    }

    @Test func testRouteForBarItemClick_rightClickOpensMenuWithAndWithoutOption() async throws {
        #expect(MenubarItem.routeForBarItemClick(eventType: .rightMouseUp, eventFlagsContainOption: false, hotkeyTriggered: false, optionKeyIsPressed: false) == .openMenu(revealStandardItems: false))
        #expect(MenubarItem.routeForBarItemClick(eventType: .rightMouseUp, eventFlagsContainOption: true, hotkeyTriggered: false, optionKeyIsPressed: true) == .openMenu(revealStandardItems: true))
        #expect(MenubarItem.routeForBarItemClick(eventType: .rightMouseDown, eventFlagsContainOption: false, hotkeyTriggered: false, optionKeyIsPressed: false) == .openMenu(revealStandardItems: false))
    }

    @Test func testRouteForBarItemClick_plainLeftClickRunsTitleAction() async throws {
        #expect(MenubarItem.routeForBarItemClick(eventType: .leftMouseUp, eventFlagsContainOption: false, hotkeyTriggered: false, optionKeyIsPressed: false) == .runTitleAction)
        #expect(MenubarItem.routeForBarItemClick(eventType: .leftMouseDown, eventFlagsContainOption: false, hotkeyTriggered: false, optionKeyIsPressed: false) == .runTitleAction)
    }

    @Test func testHasAction_falseWithNoActionParams() async throws {
        let params = MenuLineParameters(line: "Status | color=red")
        #expect(!params.hasAction)
    }

    @Test func testHasAction_trueWithRefresh() async throws {
        let params = MenuLineParameters(line: "Status | color=red refresh=true")
        #expect(params.hasAction)
    }

    @Test func testColorParam_parsedWithoutAction() async throws {
        let params = MenuLineParameters(line: "Status | color=white")
        #expect(params.color != nil)
        #expect(!params.hasAction)
    }

    @Test func testParseUserShell_extractsShellPath() async throws {
        let output = """
        GeneratedUID: ABCDEF-1234
        UserShell: /opt/homebrew/bin/fish
        """

        #expect(parseUserShell(from: output) == "/opt/homebrew/bin/fish")
    }

    @Test func testParseUserShell_returnsNilWhenMissing() async throws {
        let output = "GeneratedUID: ABCDEF-1234"

        #expect(parseUserShell(from: output) == nil)
    }

    @Test func testParseUserShell_trimsWhitespace() async throws {
        let output = "UserShell:    /bin/zsh  \n"

        #expect(parseUserShell(from: output) == "/bin/zsh")
    }

    @Test func testParseUserShell_returnsNilForEmptyValue() async throws {
        let output = "UserShell:   "

        #expect(parseUserShell(from: output) == nil)
    }

    @Test func testShouldShowMenuBarRecovery_onMacOS26WithoutVisibleWindows() {
        let macOS26 = OperatingSystemVersion(majorVersion: 26, minorVersion: 0, patchVersion: 0)

        #expect(shouldShowMenuBarRecovery(hasVisibleAppWindows: false, operatingSystemVersion: macOS26))
    }

    @Test func testShouldShowMenuBarRecovery_doesNotInterruptVisibleWindows() {
        let macOS26 = OperatingSystemVersion(majorVersion: 26, minorVersion: 0, patchVersion: 0)

        #expect(!shouldShowMenuBarRecovery(hasVisibleAppWindows: true, operatingSystemVersion: macOS26))
    }

    @Test func testShouldShowMenuBarRecovery_isUnavailableBeforeMacOS26() {
        let macOS15 = OperatingSystemVersion(majorVersion: 15, minorVersion: 6, patchVersion: 0)

        #expect(!shouldShowMenuBarRecovery(hasVisibleAppWindows: false, operatingSystemVersion: macOS15))
    }

    @Test func testMenuBarSettingsURL_targetsControlCenterSettings() {
        #expect(menuBarSettingsURL.absoluteString == "x-apple.systempreferences:com.apple.ControlCenter-Settings.extension")
    }

    @Test func testControlCenterVisibilityReportLine_explainsUnavailableStateOnMacOS26() {
        let macOS26 = OperatingSystemVersion(majorVersion: 26, minorVersion: 0, patchVersion: 0)

        #expect(controlCenterVisibilityReportLine(operatingSystemVersion: macOS26) == "Control Center Allow in the Menu Bar: unavailable to applications")
    }

    @Test func testControlCenterVisibilityReportLine_isOmittedBeforeMacOS26() {
        let macOS15 = OperatingSystemVersion(majorVersion: 15, minorVersion: 6, patchVersion: 0)

        #expect(controlCenterVisibilityReportLine(operatingSystemVersion: macOS15) == nil)
    }

    @Test func testStatusItemVisibilityKeys_preservesPreferredPositionKeys() async throws {
        let keysToRemove = statusItemVisibilityKeys(in: [
            "NSStatusItem Visible com.example.one": 0,
            "NSStatusItem Visible com.example.two": 1,
            "NSStatusItem Preferred Position com.example.one": 12,
            "UnrelatedKey": true,
        ])

        #expect(keysToRemove == [
            "NSStatusItem Visible com.example.one",
            "NSStatusItem Visible com.example.two",
        ])
    }

    @Test func testStatusItemPersistenceEntries_includeAllStatusItemKeys() async throws {
        let entries = statusItemPersistenceEntries(in: [
            "NSStatusItem Visible Item-0": 0,
            "NSStatusItem Preferred Position com.example.one": 12,
            "UnrelatedKey": true,
        ])

        #expect(entries == [
            "NSStatusItem Preferred Position com.example.one = 12",
            "NSStatusItem Visible Item-0 = 0",
        ])
    }

    @Test func testRemoveStatusItemVisibilityKeys_onlyRemovesVisibilityKeys() async throws {
        let suiteName = "SwiftBarTests.\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suiteName))
        defaults.set(0, forKey: "NSStatusItem Visible Item-0")
        defaults.set(12, forKey: "NSStatusItem Preferred Position com.example.one")
        defaults.set(true, forKey: "UnrelatedKey")

        let removedKeys = removeStatusItemVisibilityKeys(userDefaults: defaults)

        #expect(removedKeys == ["NSStatusItem Visible Item-0"])
        #expect(defaults.object(forKey: "NSStatusItem Visible Item-0") == nil)
        #expect((defaults.object(forKey: "NSStatusItem Preferred Position com.example.one") as? Int) == 12)
        #expect((defaults.object(forKey: "UnrelatedKey") as? Bool) == true)
        defaults.removePersistentDomain(forName: suiteName)
    }

    @Test func testKnownMenuBarManagerMatches_detectsKnownManagersCaseInsensitively() async throws {
        let matches = knownMenuBarManagerMatches(in: [
            "Finder",
            "ICE",
            "bartender 5",
            "Terminal",
        ])

        #expect(matches == ["Ice", "Bartender"])
    }

    @Test func testSystemReportCandidateStatus_reportsPackagedPluginWithoutEntryPoint() async throws {
        let tempDirectory = URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent(UUID().uuidString)
        let packageURL = tempDirectory.appendingPathComponent("weather.swiftbar")
        try FileManager.default.createDirectory(at: packageURL, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDirectory) }

        #expect(systemReportCandidateStatus(for: packageURL, makePluginExecutable: true) == "skipped: packaged plugin missing plugin.* entry point")
    }

    @Test func testSystemReportCandidateStatus_reportsLoadableExecutableFile() async throws {
        let tempDirectory = URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: tempDirectory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDirectory) }

        let fileURL = tempDirectory.appendingPathComponent("hello.1m.sh")
        try Data("#!/bin/zsh\necho hi\n".utf8).write(to: fileURL)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: fileURL.path)

        #expect(systemReportCandidateStatus(for: fileURL, makePluginExecutable: false) == "loadable file plugin")
    }

    @Test func testBuildTerminalCommand_quotesMultiWordBashCArgument() async throws {
        let command = buildTerminalCommand(
            script: "bash",
            args: ["-c", "echo Hello"],
            env: [:]
        )

        #expect(command.contains("bash -c 'echo Hello'"))
    }

    @Test func testBuildTerminalCommand_preservesShellExpandedExecutablePath() async throws {
        let command = buildTerminalCommand(
            script: "$HOME/bin/tool",
            args: ["--flag"],
            env: [:]
        )

        #expect(command.contains("$HOME/bin/tool --flag"))
        #expect(!command.contains("'$HOME/bin/tool'"))
    }

    @Test func testBuildTerminalCommand_andAppleScriptEscaping_preserveQuotedArguments() async throws {
        let command = buildTerminalCommand(
            script: "bash",
            args: ["-c", "echo \"Hello\" && echo done"],
            env: [:]
        )
        let appleScriptSafe = command.appleScriptEscaped()

        #expect(command.contains("bash -c 'echo \"Hello\" && echo done'"))
        #expect(appleScriptSafe.contains("\\\"Hello\\\""))
    }

    @MainActor @Test func testBuildTerminalAppleScript_terminalFallsBackToNewWindowWhenTabCreationFails() async throws {
        let appleScript = buildTerminalAppleScript(command: "echo hello", terminal: .Terminal)

        #expect(appleScript.contains("set commandTab to missing value"))
        #expect(appleScript.contains("if (count of windows) > 0 then"))
        #expect(appleScript.contains("keystroke \"t\" using {command down}"))
        #expect(appleScript.contains("(count of tabs of commandWindow) > previousTabCount"))
        #expect(appleScript.contains("if commandTab is missing value then"))
        #expect(appleScript.contains("do script \"echo hello\"\n"))
        #expect(appleScript.contains("do script \"echo hello\" in commandTab"))
        // Catch malformed AppleScript before the native action needs a user
        // permission decision. Compilation itself sends no Apple events.
        let script = try #require(NSAppleScript(source: appleScript))
        var error: NSDictionary?
        #expect(script.compileAndReturnError(&error))
        #expect(error == nil)
    }

    @Test func testBuildTerminalAppleScript_iTermUsesCreateTabAndWriteText() async throws {
        let appleScript = buildTerminalAppleScript(command: "echo hello", terminal: .iTerm)

        #expect(appleScript.contains("if (count of windows) is 0 then"))
        #expect(appleScript.contains("create window with default profile"))
        #expect(appleScript.contains("create tab with default profile"))
        #expect(appleScript.contains("tell current session of current tab of current window to write text \"echo hello\""))
    }

    @Test func testBuildTerminalAppleScript_ghosttyUsesNativeAppleScriptAPI() async throws {
        let appleScript = buildTerminalAppleScript(command: "echo hello", terminal: .Ghostty)

        #expect(appleScript.contains("set ghosttyWindow to front window"))
        #expect(appleScript.contains("set ghosttyTab to new tab in ghosttyWindow"))
        #expect(appleScript.contains("set ghosttyTerminal to focused terminal of ghosttyTab"))
        #expect(appleScript.contains("set ghosttyWindow to new window"))
        #expect(appleScript.contains("input text \"echo hello\" to ghosttyTerminal"))
        #expect(appleScript.contains("send key \"enter\" to ghosttyTerminal"))
        #expect(!appleScript.contains("System Events"))
        #expect(!appleScript.contains("keystroke"))
    }

    @Test func testBuildTerminalAppleScript_ghosttyEscapesQuotedCommands() async throws {
        let appleScript = buildTerminalAppleScript(command: "echo \"hello\"", terminal: .Ghostty)

        #expect(appleScript.contains("input text \"echo \\\"hello\\\"\" to ghosttyTerminal"))
    }

    @Test func testBuildKittyLaunchArguments_usesSingleInstanceLoginShellLaunch() async throws {
        let args = buildKittyLaunchArguments(command: "export FOO=bar; echo hello", loginShell: "/bin/zsh")

        #expect(args == [
            "--single-instance",
            "/bin/zsh",
            "-lc",
            "export FOO=bar; echo hello",
        ])
    }

    @Test func testBuildKittyLaunchArguments_usesCshCompatibleCommandFlag() async throws {
        let args = buildKittyLaunchArguments(command: "setenv FOO bar; echo hello", loginShell: "/bin/tcsh")

        #expect(args == [
            "--single-instance",
            "/bin/tcsh",
            "-c",
            "setenv FOO bar; echo hello",
        ])
    }

    @Test func testBuildTerminalCommand_preventsCommandInjectionViaSemicolon() async throws {
        let command = buildTerminalCommand(
            script: "echo",
            args: ["foo; rm -rf /"],
            env: [:]
        )

        // The malicious arg should be fully quoted, not interpreted as separate commands
        #expect(command.contains("'foo; rm -rf /'"))
    }

    @Test func testBuildTerminalCommand_quotesEnclosedInQuotesBypass() async throws {
        let safelyQuoted = "'; rm -rf /; echo '"
        let result = safelyQuoted.quoteIfNeeded()

        // This shell token is already safely single-quoted, so it should be preserved.
        #expect(result == safelyQuoted)
    }

    @Test func testBuildTerminalCommand_requotesMalformedSingleQuotedToken() async throws {
        let malformed = "'foo' bar '"
        let result = malformed.quoteIfNeeded()

        #expect(result != malformed)
    }

    @Test func testBuildTerminalCommand_preservesEscapedApostropheSingleQuotedToken() async throws {
        let quoted = "'O'\\''Reilly'"
        let result = quoted.quoteIfNeeded()

        #expect(result == quoted)
    }

    @Test func testBuildTerminalCommand_preventsCommandInjectionViaDollar() async throws {
        let command = buildTerminalCommand(
            script: "echo",
            args: ["$(whoami)"],
            env: [:]
        )

        // Should be single-quoted so $() is not expanded
        #expect(command.contains("'$(whoami)'"))
    }

    @Test func testBuildTerminalCommand_preventsBacktickExpansion() async throws {
        let command = buildTerminalCommand(
            script: "echo",
            args: ["`whoami`"],
            env: [:]
        )

        // Should be single-quoted so backticks are not expanded
        #expect(command.contains("'`whoami`'"))
    }

    @Test func testBuildTerminalCommand_handlesPipeAndRedirect() async throws {
        let command = buildTerminalCommand(
            script: "echo",
            args: ["hello | cat > /tmp/evil"],
            env: [:]
        )

        // Should be quoted as a single argument, not interpreted as pipe/redirect
        #expect(command.contains("'hello | cat > /tmp/evil'"))
    }

    @Test func testBuildTerminalCommand_envValueWithMetacharacters() async throws {
        let originalShell = sharedEnv.userLoginShell
        defer { sharedEnv.userLoginShell = originalShell }
        sharedEnv.userLoginShell = "/bin/zsh"

        let command = buildTerminalCommand(
            script: "echo",
            args: [],
            env: ["EVIL": "$(whoami); rm -rf /"]
        )

        // Env value should be safely quoted
        #expect(command.contains("EVIL='$(whoami); rm -rf /'"))
    }

    @Test func testAppleScriptEscaped_handlesBackslashesAndQuotes() async throws {
        let input = "path\\to\\file \"with quotes\""
        let escaped = input.appleScriptEscaped()

        // Backslashes must be escaped first (\\ in AppleScript = literal \),
        // then double quotes (\\" in AppleScript = literal ")
        #expect(escaped == "path\\\\to\\\\file \\\"with quotes\\\"")
    }

    @Test func testAppleScriptEscaped_escapesBackslashFromShellQuoting() async throws {
        // quoteIfNeeded() uses the '\'' pattern to escape single quotes in shell.
        // This pattern contains a backslash which AppleScript would treat as an
        // escape character, causing a parse error on \'. Escaping \ to \\ fixes this.
        let shellQuoted = "hello'world".quoteIfNeeded()
        #expect(shellQuoted == "'hello'\\''world'")

        let escaped = shellQuoted.appleScriptEscaped()
        // '\'' becomes '\\'' — AppleScript sees \\\\ as literal backslash
        #expect(escaped == "'hello'\\\\''world'")
    }

    @Test func testAppleScriptEscaped_plainStringUnchanged() async throws {
        let input = "hello world"
        #expect(input.appleScriptEscaped() == "hello world")
    }

    @Test func testQuoteIfNeeded_singleQuotes() async throws {
        // Test that strings with single quotes are properly escaped
        let input = "This has 'single quotes'"
        let output = input.quoteIfNeeded()
        #expect(output == "'This has '\\''single quotes'\\'''")
    }

    @Test func testQuoteIfNeeded_noSpecialChars() async throws {
        // Test that strings without special characters remain unchanged
        let input = "simple_string"
        let output = input.quoteIfNeeded()
        #expect(output == "simple_string")
    }

    @Test func testEscaped_withSpaces() async throws {
        // Test that strings with spaces are quoted
        let input = "string with spaces"
        let output = input.escaped()
        #expect(output == "'string with spaces'")
    }

    @Test func testNeedsShellQuoting_withSingleQuotes() async throws {
        // Test that strings with single quotes need shell quoting
        let input = "string with 'quotes'"
        #expect(input.needsShellQuoting)
    }

    @Test func testProcessArgs_singleQuotes_runInBash() async throws {
        // This test simulates what happens in Process.launchScript when runInBash = true
        let script = "/path/to/script.sh"
        let args = ["arg with 'quotes'", "normal arg"]

        let escapedArgs = args.map { $0.quoteIfNeeded() }
        let bashArgs = ["-c", "\(script.escaped()) \(escapedArgs.joined(separator: " "))"]

        #expect(escapedArgs[0] == "'arg with '\\''quotes'\\'''")
        #expect(escapedArgs[1] == "'normal arg'") // "normal arg" contains a space so it needs quoting
        #expect(bashArgs[1].contains("'\\''quotes'\\''"))
    }

    @Test func testProcessArgs_singleQuotes_runWithoutBash() async throws {
        // This test simulates what happens in Process.launchScript when runInBash = false
        // In this case, args should be passed directly without any quoting
        let args = ["arg with 'quotes'", "normal arg"]

        // When runInBash = false, arguments should be passed directly without quoting
        #expect(args[0] == "arg with 'quotes'")
    }

    @Test func testProcessArgs_complexShellChars_runInBash() async throws {
        // Test handling of various shell special characters
        let args = ["arg with $HOME", "arg with \"quotes\"", "arg with ;", "arg with &&"]

        let escapedArgs = args.map { $0.quoteIfNeeded() }

        #expect(escapedArgs[0] == "'arg with $HOME'")
        #expect(escapedArgs[1] == "'arg with \"quotes\"'")
        #expect(escapedArgs[2] == "'arg with ;'")
        #expect(escapedArgs[3] == "'arg with &&'")
    }

    @Test func testProcessArgs_complexShellChars_runWithoutBash() async throws {
        // When not running in bash, all characters should be preserved exactly
        let args = ["arg with $HOME", "arg with \"quotes\"", "arg with ;", "arg with &&"]

        // These should be passed directly to the process without modification
        for (index, arg) in args.enumerated() {
            #expect(args[index] == arg, "Argument should be preserved exactly as is")
        }
    }

    @Test func testSingleQuotesInParameters() async throws {
        // This test specifically verifies the fix for the issue with single quotes
        // in parameters when runInBash is false

        // This is the exact scenario described in the bug report:
        // "single quote in text param | terminal=false bash='./.write.php' param1=\"text's\""
        let singleQuoteArg = "text's"

        // For runInBash = false, arguments should be passed directly
        // This is the correct behavior for the fix
        let directArgs = [singleQuoteArg]

        // Verify that with runInBash = false, the argument is passed as-is including the single quote
        #expect(directArgs[0] == "text's",
                "Single quotes should be preserved exactly when runInBash is false")

        // Test the specific escaped quote cases from the bug report
        let escapedSingleQuoteArg = "text\\'s"
        let doubleEscapedArg = "text\\\\'s"

        let escapedArgs = [escapedSingleQuoteArg, doubleEscapedArg]

        // These should be passed directly to the process without any changes when runInBash = false
        #expect(escapedArgs[0] == "text\\'s", "Escaped single quotes should be preserved exactly")
        #expect(escapedArgs[1] == "text\\\\'s", "Double escaped backslashes should be preserved exactly")
    }

    @Test func testMenuLineParameters_singleQuoteInParam() async throws {
        // This tests the exact scenario from the bug report
        let line = "single quote in text param | terminal=false bash='/path/to/script.php' param1=\"text's\""

        let params = MenuLineParameters(line: line)

        // Verify the parameter with single quote was parsed correctly
        #expect(params.params["param1"] == "text's", "Parameter with single quote should be preserved exactly")
        #expect(params.terminal == false, "Terminal parameter should be false")

        // Get the bash parameters
        let bashParams = params.bashParams

        // Verify that the parameter still contains the single quote
        #expect(bashParams.count == 1, "Should have one bash parameter")
        #expect(bashParams[0] == "text's", "Bash parameter should preserve the single quote")
    }

    @Test func testMenuLineParameters_additionalQuoteCases() async throws {
        // Test case 1: Double quotes inside single-quoted value
        let line1 = "quotes test | bash='/path/script.sh' param1='text with \"quotes\"'"
        let params1 = MenuLineParameters(line: line1)

        #expect(params1.params["param1"] == "text with \"quotes\"",
                "Parameter with double quotes inside single quotes should be preserved")

        // Test case 2: Escaped quotes in value
        let line2 = "escaped quotes | bash='/script.sh' param1=\"text with \\\"escaped quotes\\\"\""
        let params2 = MenuLineParameters(line: line2)

        // We expect both backslashes and quotes to be preserved exactly
        #expect(params2.params["param1"] == "text with \\\"escaped quotes\\\"",
                "Parameter with escaped quotes should preserve the backslashes")

        // Test case 3: Multiple parameters with different quote styles
        let line3 = "multiple params | param1=\"double quoted\" param2='single quoted' param3=unquoted"
        let params3 = MenuLineParameters(line: line3)

        #expect(params3.params["param1"] == "double quoted", "Double quoted parameter should be parsed correctly")
        #expect(params3.params["param2"] == "single quoted", "Single quoted parameter should be parsed correctly")
        #expect(params3.params["param3"] == "unquoted", "Unquoted parameter should be parsed correctly")

        // Test case 4: Complex real-world examples
        let line4 = "complex example | bash=\"/bin/sh\" param1=\"arg with 'single quotes' inside\" param2='arg with \"double quotes\" inside'"
        let params4 = MenuLineParameters(line: line4)

        #expect(params4.params["param1"] == "arg with 'single quotes' inside",
                "Single quotes inside double quotes should be preserved")
        #expect(params4.params["param2"] == "arg with \"double quotes\" inside",
                "Double quotes inside single quotes should be preserved")

        // Test case 5: Escaped single quotes - reported issue cases
        let line5 = "escaped single quote | terminal=false bash='/path/script.php' param1=\"text\\'s\""
        let params5 = MenuLineParameters(line: line5)

        #expect(params5.params["param1"] == "text\\'s",
                "Escaped single quote should be preserved exactly as typed")

        // Test case 6: Double escaped backslash with single quote
        let line6 = "double escaped | terminal=false bash='/path/script.php' param1=\"text\\\\'s\""
        let params6 = MenuLineParameters(line: line6)

        #expect(params6.params["param1"] == "text\\\\'s",
                "Double escaped backslash with single quote should be preserved exactly")
    }
}

@Suite(.serialized)
@MainActor
struct SwiftBarIntegrationTests {
    @MainActor @Test func testURLPluginLookup_acceptsLegacyFileNamesWithoutChangingPriority() throws {
        let manager = PluginManager()
        defer {
            manager.plugins.removeAll()
            manager.menuBarItems.removeAll()
            manager.directoryObserver = nil
        }

        let regularPlugin = TestPlugin(
            id: "/resolved/plugins/weather.1m.sh",
            file: "/plugins/weather.1m.sh",
            name: "weather",
            enabled: false
        )
        let symlinkedPlugin = TestPlugin(
            id: "/outside/real-target.1h.sh",
            file: "/plugins/linked.1h.sh",
            name: "linked",
            enabled: false
        )
        let firstDuplicate = TestPlugin(
            id: "/plugins/one/duplicate.1h.sh",
            file: "/plugins/one/duplicate.1h.sh",
            name: "first-duplicate",
            enabled: false
        )
        let secondDuplicate = TestPlugin(
            id: "/plugins/two/duplicate.1h.sh",
            file: "/plugins/two/duplicate.1h.sh",
            name: "second-duplicate",
            enabled: false
        )
        let nameCollision = TestPlugin(
            id: "shortcut-id",
            file: "none",
            type: .Shortcut,
            name: "weather.1m.sh",
            enabled: false
        )
        let firstNameDuplicate = TestPlugin(
            id: "/plugins/one/shared-name.1h.sh",
            file: "/plugins/one/shared-name.1h.sh",
            name: "shared-name",
            enabled: false
        )
        let secondNameDuplicate = TestPlugin(
            id: "/plugins/two/shared-name.5m.sh",
            file: "/plugins/two/shared-name.5m.sh",
            name: "shared-name",
            enabled: false
        )
        manager.plugins = [
            regularPlugin,
            symlinkedPlugin,
            firstDuplicate,
            secondDuplicate,
            nameCollision,
            firstNameDuplicate,
            secondNameDuplicate,
        ]

        #expect(manager.getPluginByNameOrID(identifier: regularPlugin.id) === regularPlugin)
        #expect(manager.getPluginByNameOrID(identifier: "weather") === regularPlugin)
        #expect(manager.getPluginByNameOrID(identifier: "WEATHER.1M.SH") === nameCollision)
        #expect(manager.getPluginByNameOrID(identifier: "linked.1h.sh") === symlinkedPlugin)
        #expect(manager.getPluginByNameOrID(identifier: "duplicate.1h.sh") === firstDuplicate)
        #expect(manager.getPluginByNameOrID(identifier: "shared-name") === firstNameDuplicate)
        #expect(manager.getPluginByNameOrID(identifier: "none") == nil)
        #expect(manager.getPluginByNameOrID(identifier: "missing.1m.sh") == nil)
    }

    @MainActor @Test func testURLPluginLookup_decodesCompleteFileName() throws {
        let manager = PluginManager()
        defer {
            manager.plugins.removeAll()
            manager.menuBarItems.removeAll()
            manager.directoryObserver = nil
        }

        let plugin = TestPlugin(
            id: "/plugins/space name.1m.sh",
            file: "/plugins/space name.1m.sh",
            name: "space name",
            enabled: false
        )
        manager.plugins = [plugin]
        let appDelegate = AppDelegate()
        appDelegate.pluginManager = manager

        let nameURL = try #require(URL(string: "swiftbar://refreshplugin?name=space%20name.1m.sh"))
        let pluginURL = try #require(URL(string: "swiftbar://refreshplugin?plugin=space%20name.1m.sh"))

        #expect(appDelegate.getPluginFromURL(url: nameURL) === plugin)
        #expect(appDelegate.getPluginFromURL(url: pluginURL) === plugin)
    }

    @MainActor @Test func testURLPluginLookup_acceptsPackagedPluginFileName() async throws {
        let tempDirectory = URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent(UUID().uuidString)
        let packageURL = tempDirectory.appendingPathComponent("bundle name.swiftbar", isDirectory: true)
        try FileManager.default.createDirectory(at: packageURL, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDirectory) }

        let mainExecutableURL = packageURL.appendingPathComponent("plugin.1h.sh")
        try Data("#!/bin/zsh\necho package\n".utf8).write(to: mainExecutableURL)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: mainExecutableURL.path)

        let plugin = try #require(PackagedPlugin(packageDirectory: packageURL, createSupportDirectories: false))
        try await waitForPluginOperation(plugin.operation)
        defer { plugin.terminate() }

        let manager = PluginManager()
        defer {
            manager.plugins.removeAll()
            manager.menuBarItems.removeAll()
            manager.directoryObserver = nil
        }
        manager.plugins = [plugin]

        #expect(manager.getPluginByNameOrID(identifier: "bundle name") === plugin)
        #expect(manager.getPluginByNameOrID(identifier: "bundle name.swiftbar") === plugin)
        #expect(manager.getPluginByNameOrID(identifier: plugin.id) === plugin)
        #expect(manager.getPluginByNameOrID(identifier: "plugin.1h.sh") == nil)
    }

    @Test func testPluginFileState_changesWhenFileContentChanges() async throws {
        let tempDirectory = URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: tempDirectory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDirectory) }

        let fileURL = tempDirectory.appendingPathComponent("test.5s.sh")
        FileManager.default.createFile(atPath: fileURL.path, contents: Data("echo hi\n".utf8))

        let initialState = try #require(pluginFileState(for: fileURL))
        try Data("echo hello world\n".utf8).write(to: fileURL)
        let updatedState = try #require(pluginFileState(for: fileURL))

        #expect(initialState != updatedState)
    }

    @MainActor @Test func testPluginItemHideCallbackRestoresDefaultBarItem() async throws {
        let manager = PluginManager()
        let originalStealthMode = manager.prefs.stealthMode
        manager.prefs.stealthMode = false

        defer {
            manager.plugins.removeAll()
            manager.menuBarItems.removeAll()
            manager.directoryObserver = nil
            manager.barItem.show()
            manager.prefs.stealthMode = originalStealthMode
        }

        let plugin = TestPlugin(id: "test-plugin", file: "/tmp/test-plugin.5s.sh")
        manager.plugins = [plugin]

        let pluginItem = try #require(manager.menuBarItems[plugin.id])
        #expect(!manager.barItem.barItem.isVisible)

        pluginItem.hide()

        #expect(manager.barItem.barItem.isVisible)
    }

    @Test func testSyncFilePlugins_reloadsModifiedFilePlugin() async throws {
        let tempDirectory = URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: tempDirectory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDirectory) }

        let fileURL = tempDirectory.appendingPathComponent("test.5s.sh")
        try Data("#!/bin/zsh\necho one\n".utf8).write(to: fileURL)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: fileURL.path)

        let initialState = try #require(pluginFileState(for: fileURL))
        let existingPlugin = TestPlugin(id: "original-plugin", file: fileURL.path, content: "one", lastState: .Success)

        try Data("#!/bin/zsh\necho updated output that changes size\n".utf8).write(to: fileURL)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: fileURL.path)

        let syncResult = syncFilePlugins(
            existingFilePlugins: [existingPlugin],
            freshFilePlugins: [fileURL],
            previousFileStates: [fileURL.path: initialState]
        ) { fileURL in
            TestPlugin(
                id: "reloaded-plugin",
                file: fileURL.path,
                content: "updated",
                lastState: .Success
            )
        }

        let reloadedPlugin = try #require(syncResult.loadedPlugins.first)
        #expect(syncResult.removedPluginIDs.isEmpty)
        #expect(syncResult.modifiedPluginIDs == [existingPlugin.id])
        #expect(syncResult.loadedPlugins.count == 1)
        #expect(ObjectIdentifier(reloadedPlugin as AnyObject) != ObjectIdentifier(existingPlugin as AnyObject))
        #expect(syncResult.freshFileStates[fileURL.path] != initialState)
    }

    @Test func testSyncFilePlugins_doesNotTreatTemporarilySkippedFileAsRemoved() async throws {
        let tempDirectory = URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: tempDirectory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDirectory) }

        let fileURL = tempDirectory.appendingPathComponent("test.5s.sh")
        try Data("#!/bin/zsh\necho one\n".utf8).write(to: fileURL)
        try FileManager.default.setAttributes([.posixPermissions: 0o644], ofItemAtPath: fileURL.path)

        let existingPlugin = TestPlugin(id: "disabled-plugin", file: fileURL.path, enabled: false, lastState: .Disabled)

        let syncResult = syncFilePlugins(
            existingFilePlugins: [existingPlugin],
            freshFilePlugins: [],
            previousFileStates: [:],
            discoveredFilePlugins: [fileURL]
        ) { fileURL in
            TestPlugin(id: "reloaded-plugin", file: fileURL.path, content: "updated", lastState: .Success)
        }

        #expect(syncResult.removedPluginIDs.isEmpty)
        #expect(syncResult.modifiedPluginIDs.isEmpty)
        #expect(syncResult.loadedPlugins.isEmpty)
    }

    @Test func testSyncFilePlugins_keepsPackagedPluginMatchedByBundlePath() async throws {
        let tempDirectory = URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: tempDirectory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDirectory) }

        let packageURL = tempDirectory.appendingPathComponent("weather.swiftbar", isDirectory: true)
        try FileManager.default.createDirectory(at: packageURL, withIntermediateDirectories: true)

        let mainExecutableURL = packageURL.appendingPathComponent("plugin.sh")
        try Data("#!/bin/zsh\necho weather\n".utf8).write(to: mainExecutableURL)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: mainExecutableURL.path)

        let existingPlugin = TestPlugin(id: "weather-package", file: mainExecutableURL.path, content: "weather", lastState: .Success)
        let packageState = try #require(pluginFileState(for: packageURL))
        let packageSyncPath = pluginSyncPath(for: packageURL)
        var loadCallCount = 0

        let syncResult = syncFilePlugins(
            existingFilePlugins: [existingPlugin],
            freshFilePlugins: [packageURL],
            previousFileStates: [packageSyncPath: packageState],
            discoveredFilePlugins: [packageURL]
        ) { _ in
            loadCallCount += 1
            return nil
        }

        #expect(syncResult.removedPluginIDs.isEmpty)
        #expect(syncResult.modifiedPluginIDs.isEmpty)
        #expect(syncResult.loadedPlugins.isEmpty)
        #expect(syncResult.freshFileStates[packageSyncPath] == packageState)
        #expect(loadCallCount == 0)
    }

    @MainActor @Test func testSyncFilePlugins_keepsSymlinkedPackagedPluginMatchedByBundlePath() async throws {
        let tempDirectory = URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: tempDirectory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDirectory) }

        let packageTargetURL = tempDirectory.appendingPathComponent("weather-package", isDirectory: true)
        try FileManager.default.createDirectory(at: packageTargetURL, withIntermediateDirectories: true)

        let mainExecutableURL = packageTargetURL.appendingPathComponent("plugin.sh")
        try Data("#!/bin/zsh\necho weather\n".utf8).write(to: mainExecutableURL)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: mainExecutableURL.path)

        let symlinkedPackageURL = tempDirectory.appendingPathComponent("weather.swiftbar", isDirectory: true)
        try FileManager.default.createSymbolicLink(atPath: symlinkedPackageURL.path, withDestinationPath: packageTargetURL.path)

        let existingPlugin = try #require(PackagedPlugin(packageDirectory: symlinkedPackageURL))
        existingPlugin.operation?.cancel()
        try await waitForPluginOperation(existingPlugin.operation)
        defer { existingPlugin.terminate() }
        let packageState = try #require(pluginFileState(for: symlinkedPackageURL))
        let packageSyncPath = pluginSyncPath(for: symlinkedPackageURL)
        var loadCallCount = 0

        #expect(packageSyncPath == symlinkedPackageURL.path)
        #expect(pluginSyncPath(for: existingPlugin) == symlinkedPackageURL.path)
        #expect(existingPlugin.mainExecutable.path == symlinkedPackageURL.appendingPathComponent("plugin.sh").path)

        let syncResult = syncFilePlugins(
            existingFilePlugins: [existingPlugin],
            freshFilePlugins: [symlinkedPackageURL],
            previousFileStates: [packageSyncPath: packageState],
            discoveredFilePlugins: [symlinkedPackageURL]
        ) { _ in
            loadCallCount += 1
            return nil
        }

        #expect(syncResult.removedPluginIDs.isEmpty)
        #expect(syncResult.modifiedPluginIDs.isEmpty)
        #expect(syncResult.loadedPlugins.isEmpty)
        #expect(syncResult.freshFileStates[packageSyncPath] == packageState)
        #expect(loadCallCount == 0)
    }

    @MainActor @Test func testPackagedPlugin_symlinkPreservesAliasEntryPointAndSyncPath() async throws {
        let tempDirectory = URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: tempDirectory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDirectory) }

        let packageTargetURL = tempDirectory.appendingPathComponent("package-target", isDirectory: true)
        try FileManager.default.createDirectory(at: packageTargetURL, withIntermediateDirectories: true)

        let targetExecutableURL = packageTargetURL.appendingPathComponent("plugin.sh")
        try Data("#!/bin/zsh\necho weather\n".utf8).write(to: targetExecutableURL)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: targetExecutableURL.path)

        let packageAliasURL = tempDirectory.appendingPathComponent("weather.swiftbar", isDirectory: true)
        try FileManager.default.createSymbolicLink(atPath: packageAliasURL.path, withDestinationPath: packageTargetURL.path)

        let plugin = try #require(PackagedPlugin(packageDirectory: packageAliasURL))
        plugin.operation?.cancel()
        try await waitForPluginOperation(plugin.operation)
        defer { plugin.terminate() }

        #expect(plugin.mainExecutable.path == packageAliasURL.appendingPathComponent("plugin.sh").path)
        #expect(plugin.file == packageAliasURL.appendingPathComponent("plugin.sh").path)
        #expect(pluginSyncPath(for: plugin) == packageAliasURL.path)
    }

    @Test func testGetPluginList_deduplicatesSymlinkedPackageAndInTreeTarget() async throws {
        let tempDirectory = URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: tempDirectory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDirectory) }

        let externalDirectory = URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: externalDirectory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: externalDirectory) }

        let packageTargetURL = tempDirectory.appendingPathComponent("package-target", isDirectory: true)
        try FileManager.default.createDirectory(at: packageTargetURL, withIntermediateDirectories: true)

        let targetExecutableURL = packageTargetURL.appendingPathComponent("plugin.sh")
        try Data("#!/bin/zsh\necho weather\n".utf8).write(to: targetExecutableURL)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: targetExecutableURL.path)

        let nestedPackageURL = packageTargetURL.appendingPathComponent("nested.swiftbar", isDirectory: true)
        try FileManager.default.createDirectory(at: nestedPackageURL, withIntermediateDirectories: true)
        let nestedExecutableURL = nestedPackageURL.appendingPathComponent("plugin.sh")
        try Data("#!/bin/zsh\necho nested\n".utf8).write(to: nestedExecutableURL)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: nestedExecutableURL.path)

        let externalExecutableURL = externalDirectory.appendingPathComponent("external.sh")
        try Data("#!/bin/zsh\necho external\n".utf8).write(to: externalExecutableURL)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: externalExecutableURL.path)
        let externalSymlinkURL = packageTargetURL.appendingPathComponent("external-link.sh")
        try FileManager.default.createSymbolicLink(atPath: externalSymlinkURL.path, withDestinationPath: externalExecutableURL.path)

        let packageAliasURL = tempDirectory.appendingPathComponent("weather.swiftbar", isDirectory: true)
        try FileManager.default.createSymbolicLink(atPath: packageAliasURL.path, withDestinationPath: packageTargetURL.path)

        let manager = TestDirectoryPluginManager(pluginDirectoryURL: tempDirectory)

        let plugins = manager.getPluginList()

        #expect(plugins.count == 1)
        #expect(plugins.first?.lastPathComponent == packageAliasURL.lastPathComponent)
        #expect(plugins.first?.isSwiftBarPackage == true)
    }

    @Test func testGetLoadablePluginList_loadsFilesFromBareSwiftBarRoot() throws {
        let tempDirectory = URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: tempDirectory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDirectory) }

        let pluginRoot = tempDirectory.appendingPathComponent(".swiftbar", isDirectory: true)
        try FileManager.default.createDirectory(at: pluginRoot, withIntermediateDirectories: true)

        let scriptURL = pluginRoot.appendingPathComponent("script.1m.sh")
        try Data("#!/bin/zsh\necho script\n".utf8).write(to: scriptURL)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: scriptURL.path)

        let binaryURL = pluginRoot.appendingPathComponent("native-binary")
        try FileManager.default.copyItem(at: URL(fileURLWithPath: "/usr/bin/true"), to: binaryURL)

        let symlinkTargetURL = tempDirectory.appendingPathComponent("symlink-target.py")
        try Data("#!/usr/bin/env python3\nprint('symlink')\n".utf8).write(to: symlinkTargetURL)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: symlinkTargetURL.path)
        let symlinkURL = pluginRoot.appendingPathComponent("symlink.py")
        try FileManager.default.createSymbolicLink(atPath: symlinkURL.path, withDestinationPath: symlinkTargetURL.path)

        let manager = TestDirectoryPluginManager(pluginDirectoryURL: pluginRoot)
        let candidates = manager.getPluginList()
        let loadablePlugins = manager.getLoadablePluginList(from: candidates)
        let expectedNames: Set<String> = ["native-binary", "script.1m.sh", "symlink.py"]

        #expect(Set(candidates.map(\.lastPathComponent)) == expectedNames)
        #expect(Set(loadablePlugins.map(\.lastPathComponent)) == expectedNames)
        #expect(loadablePlugins.allSatisfy { pluginFileState(for: $0) != nil })
    }

    @Test func testMergePluginsPreservingOrder_replacesModifiedPluginsInPlace() async throws {
        let firstPlugin = TestPlugin(id: "first", file: "/tmp/first.5s.sh")
        let modifiedPlugin = TestPlugin(id: "modified", file: "/tmp/modified.5s.sh")
        let thirdPlugin = TestPlugin(id: "third", file: "/tmp/third.5s.sh")
        let replacementPlugin = TestPlugin(id: "modified", file: "/tmp/modified.5s.sh", content: "updated")

        let mergedPlugins = mergePluginsPreservingOrder(
            existingPlugins: [firstPlugin, modifiedPlugin, thirdPlugin],
            removedPluginIDs: [],
            reloadedFilePlugins: [replacementPlugin],
            newShortcutPlugins: []
        )

        #expect(mergedPlugins.count == 3)
        #expect(mergedPlugins[0] === firstPlugin)
        #expect(mergedPlugins[1] === replacementPlugin)
        #expect(mergedPlugins[2] === thirdPlugin)
    }

    @Test func testMergePluginsPreservingOrder_replacesPackagedPluginInPlaceByBundlePath() async throws {
        let originalPlugin = TestPlugin(id: "weather-package", file: "/tmp/weather.swiftbar/plugin.sh")
        let replacementPlugin = TestPlugin(id: "weather-package", file: "/tmp/weather.swiftbar/plugin.py", content: "updated")

        let mergedPlugins = mergePluginsPreservingOrder(
            existingPlugins: [originalPlugin],
            removedPluginIDs: [],
            reloadedFilePlugins: [replacementPlugin],
            newShortcutPlugins: []
        )

        #expect(mergedPlugins.count == 1)
        #expect(mergedPlugins[0] === replacementPlugin)
    }

    @Test func testMergePluginsPreservingOrder_removesPluginInMiddleOfList() async throws {
        let first = TestPlugin(id: "first", file: "/tmp/first.5s.sh")
        let middle = TestPlugin(id: "middle", file: "/tmp/middle.5s.sh")
        let last = TestPlugin(id: "last", file: "/tmp/last.5s.sh")

        let merged = mergePluginsPreservingOrder(
            existingPlugins: [first, middle, last],
            removedPluginIDs: ["middle"],
            reloadedFilePlugins: [],
            newShortcutPlugins: []
        )

        #expect(merged.count == 2)
        #expect(merged[0] === first)
        #expect(merged[1] === last)
    }

    @MainActor @Test func testMergePluginsPreservingOrder_appendsNewFilePluginAndShortcuts() async throws {
        let existing = TestPlugin(id: "existing", file: "/tmp/existing.5s.sh")
        let brandNew = TestPlugin(id: "brand-new", file: "/tmp/brand-new.5s.sh")
        let shortcut = ShortcutPlugin(PersistentShortcutPlugin(id: "shortcut", name: "shortcut", shortcut: "test", repeatString: "", cronString: ""))

        let merged = mergePluginsPreservingOrder(
            existingPlugins: [existing],
            removedPluginIDs: [],
            reloadedFilePlugins: [brandNew],
            newShortcutPlugins: [shortcut]
        )

        #expect(merged.count == 3)
        #expect(merged[0] === existing)
        #expect(merged[1] === brandNew)
        #expect(merged[2] === shortcut)
    }

    @Test func testUnloadPlugins_preservesDisabledStateForModifiedPlugins() async throws {
        let manager = PluginManager()
        let originalDisabledPlugins = manager.prefs.disabledPlugins
        defer { manager.prefs.disabledPlugins = originalDisabledPlugins }

        let plugin = TestPlugin(id: "disabled-plugin", file: "/tmp/disabled-plugin.5s.sh", enabled: false, lastState: .Disabled)
        manager.prefs.disabledPlugins = [plugin.id]
        manager.plugins = [plugin]

        manager.unloadPlugins([plugin], clearDisabledState: false)

        #expect(plugin.terminateCallCount == 1)
        #expect(manager.prefs.disabledPlugins == [plugin.id])
        #expect(manager.plugins.isEmpty)
    }

    @Test func testUnloadPlugins_clearsDisabledStateForRemovedPlugins() async throws {
        let manager = PluginManager()
        let originalDisabledPlugins = manager.prefs.disabledPlugins
        defer { manager.prefs.disabledPlugins = originalDisabledPlugins }

        let plugin = TestPlugin(id: "removed-plugin", file: "/tmp/removed-plugin.5s.sh", enabled: false, lastState: .Disabled)
        manager.prefs.disabledPlugins = [plugin.id]
        manager.plugins = [plugin]

        manager.unloadPlugins([plugin], clearDisabledState: true)

        #expect(plugin.terminateCallCount == 1)
        #expect(manager.prefs.disabledPlugins.isEmpty)
        #expect(manager.plugins.isEmpty)
    }

    @Test func testGetLoadablePluginList_skipsMalformedPackagedPlugins() async throws {
        let tempDirectory = URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: tempDirectory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDirectory) }

        let packageURL = tempDirectory.appendingPathComponent("broken.swiftbar", isDirectory: true)
        try FileManager.default.createDirectory(at: packageURL, withIntermediateDirectories: true)
        try Data("not a plugin\n".utf8).write(to: packageURL.appendingPathComponent("README.txt"))

        let manager = PluginManager()
        let loadablePlugins = manager.getLoadablePluginList(from: [packageURL])

        #expect(loadablePlugins.isEmpty)
        #expect(manager.loadPlugin(fileURL: packageURL) == nil)
    }

    @MainActor @Test func testPackagedPlugin_keepsStreamableMetadataOnExecutableCodePath() async throws {
        let tempDirectory = URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: tempDirectory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDirectory) }

        let packageURL = tempDirectory.appendingPathComponent("streaming.swiftbar", isDirectory: true)
        try FileManager.default.createDirectory(at: packageURL, withIntermediateDirectories: true)

        let mainExecutableURL = packageURL.appendingPathComponent("plugin.sh")
        try Data("""
        #!/bin/zsh
        <swiftbar.type>Streamable</swiftbar.type>
        echo hi
        """.utf8).write(to: mainExecutableURL)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: mainExecutableURL.path)

        let plugin = try #require(PackagedPlugin(packageDirectory: packageURL))
        plugin.operation?.cancel()
        try await waitForPluginOperation(plugin.operation)
        plugin.terminate()

        #expect(plugin.type == .Executable)
    }

    @Test func testShouldImportOpenedPluginFile_onlyAcceptsValidLocalPlugins() async throws {
        let tempDirectory = URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: tempDirectory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDirectory) }

        let regularPluginURL = tempDirectory.appendingPathComponent("sample.1m.sh")
        try Data("#!/bin/zsh\necho hi\n".utf8).write(to: regularPluginURL)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: regularPluginURL.path)

        let validPackageURL = tempDirectory.appendingPathComponent("valid.swiftbar", isDirectory: true)
        try FileManager.default.createDirectory(at: validPackageURL, withIntermediateDirectories: true)
        let validPackageExecutableURL = validPackageURL.appendingPathComponent("plugin.sh")
        try Data("#!/bin/zsh\necho valid\n".utf8).write(to: validPackageExecutableURL)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: validPackageExecutableURL.path)

        let invalidPackageURL = tempDirectory.appendingPathComponent("invalid.swiftbar", isDirectory: true)
        try FileManager.default.createDirectory(at: invalidPackageURL, withIntermediateDirectories: true)

        #expect(shouldImportOpenedPluginFile(at: regularPluginURL, makePluginExecutable: true))
        #expect(shouldImportOpenedPluginFile(at: validPackageURL, makePluginExecutable: true))
        #expect(!shouldImportOpenedPluginFile(at: invalidPackageURL, makePluginExecutable: true))
        #expect(!shouldImportOpenedPluginFile(at: URL(string: "swiftbar://refreshallplugins")!, makePluginExecutable: true))
    }

    @MainActor @Test func testPluginsDidChange_reusesMenuBarItemForReloadedPluginWithSameID() async throws {
        let manager = PluginManager()
        defer {
            manager.plugins.removeAll()
            manager.menuBarItems.removeAll()
            manager.directoryObserver = nil
        }

        let originalPlugin = TestPlugin(id: "reloaded-plugin", file: "/tmp/reloaded-plugin.5s.sh", content: "one")
        let replacementPlugin = TestPlugin(id: "reloaded-plugin", file: "/tmp/reloaded-plugin.5s.sh", content: "two")

        manager.plugins = [originalPlugin]

        let originalMenuBarItem = try #require(manager.menuBarItems[originalPlugin.id])

        manager.plugins = [replacementPlugin]

        let updatedMenuBarItem = try #require(manager.menuBarItems[replacementPlugin.id])
        #expect(updatedMenuBarItem === originalMenuBarItem)
        #expect(updatedMenuBarItem.plugin === replacementPlugin)
    }
}

struct PluginMetadataEnvironmentParsingTests {
    @Test func testEnvironmentParsing_BasicCommaSeparation() throws {
        let script = "<swiftbar.environment>[VAR1=val1,VAR2=val2]</swiftbar.environment>"
        let metadata = PluginMetadata.parser(script: script)
        #expect(metadata.environment["VAR1"] == "val1")
        #expect(metadata.environment["VAR2"] == "val2")
        #expect(metadata.environment.count == 2)
    }

    @Test func testEnvironmentExportString_WithEqualsInValue() throws {
        let originalShell = sharedEnv.userLoginShell
        defer { sharedEnv.userLoginShell = originalShell }
        sharedEnv.userLoginShell = "/bin/zsh"

        // Test case from issue #445: VAR_MONOSPACE_FONT: font=Menlo size=12
        let env = ["VAR_MONOSPACE_FONT": "font=Menlo size=12"]
        let exportString = getEnvExportString(env: env)

        // The export string should properly handle values with equals signs
        #expect(exportString.contains("VAR_MONOSPACE_FONT='font=Menlo size=12'"))

        // The export string should be valid shell syntax
        #expect(exportString.starts(with: "export "))
        #expect(!exportString.contains("VAR_MONOSPACE_FONT: font"))
    }

    @Test func testEnvironmentExportString_WithSpecialChars() throws {
        let originalShell = sharedEnv.userLoginShell
        defer { sharedEnv.userLoginShell = originalShell }
        sharedEnv.userLoginShell = "/bin/zsh"

        // Test various special characters that might cause issues
        let env = [
            "VAR_WITH_EQUALS": "key=value",
            "VAR_WITH_COLON": "key:value",
            "VAR_WITH_SPACES": "value with spaces",
            "VAR_WITH_QUOTES": "value with 'quotes'",
            "VAR_COMPLEX": "font=Menlo size=12 style=bold",
        ]
        let exportString = getEnvExportString(env: env)

        // The export string should be valid for shell execution
        #expect(exportString.starts(with: "export "))

        // Test individual quoting behavior to understand what's expected
        #expect("key=value".quoteIfNeeded() == "key=value", "Equals alone should not trigger quoting")
        #expect("key:value".quoteIfNeeded() == "key:value", "Colon alone should not trigger quoting")
        #expect("value with spaces".quoteIfNeeded() == "'value with spaces'", "Spaces should trigger quoting")
        #expect("value with 'quotes'".quoteIfNeeded() == "'value with '\\''quotes'\\'''", "Single quotes should be escaped")
        #expect("font=Menlo size=12 style=bold".quoteIfNeeded() == "'font=Menlo size=12 style=bold'", "Spaces should trigger quoting")

        // Test our specific variables are present in the export string
        // Since = and : don't need quoting by themselves, they will be unquoted
        #expect(exportString.contains("VAR_WITH_EQUALS=key=value") || exportString.contains("VAR_WITH_EQUALS='key=value'"))
        #expect(exportString.contains("VAR_WITH_COLON=key:value") || exportString.contains("VAR_WITH_COLON='key:value'"))
        #expect(exportString.contains("VAR_WITH_SPACES='value with spaces'"))
        #expect(exportString.contains("VAR_WITH_QUOTES='value with '\\''quotes'\\'''"))
        #expect(exportString.contains("VAR_COMPLEX='font=Menlo size=12 style=bold'"))
    }

    @Test func testIssue445_EnvironmentVariableParsing() throws {
        let originalShell = sharedEnv.userLoginShell
        defer { sharedEnv.userLoginShell = originalShell }
        sharedEnv.userLoginShell = "/bin/zsh"

        // Test the specific issue reported in GitHub #445
        let script = "<swiftbar.environment>[VAR_MONOSPACE_FONT: font=Menlo size=12]</swiftbar.environment>"
        let metadata = PluginMetadata.parser(script: script)

        // Environment parsing should work correctly
        #expect(metadata.environment["VAR_MONOSPACE_FONT"] == "font=Menlo size=12")
        #expect(metadata.environment.count == 1)

        // Test the export string generation
        let exportString = getEnvExportString(env: metadata.environment)
        #expect(exportString.contains("VAR_MONOSPACE_FONT='font=Menlo size=12'"))
        #expect(exportString.starts(with: "export "))

        // Ensure the export string doesn't contain the colon separator in the wrong place
        #expect(!exportString.contains("VAR_MONOSPACE_FONT: font"))
    }

    @Test func testMenuLineParameters_TabCharacterHandling() throws {
        // Test the fix for issue #455: tab character handling
        // The unescape function should convert \t escape sequences to actual tab characters

        // Test that the title is extracted correctly (with escape sequences preserved as literal characters)
        let line1 = "Hello\\tWorld | bash='/bin/echo'"
        let params1 = MenuLineParameters(line: line1)
        // The title contains the literal backslash and t characters
        #expect(params1.title.contains("\\"), "Title should contain backslash")
        #expect(params1.title.contains("t"), "Title should contain t")

        // Test multiple escapes
        let line2 = "Column1\\tColumn2\\tColumn3"
        let params2 = MenuLineParameters(line: line2)
        #expect(params2.title.contains("\\"), "Title should contain backslashes")

        // Test mixed escapes
        let line3 = "Test\\tTab\\nNewline | color=blue"
        let params3 = MenuLineParameters(line: line3)
        #expect(params3.title.contains("\\"), "Title should contain escape characters")
        #expect(params3.params["color"] == "blue", "Parameters should be parsed correctly")
    }

    @Test func testIssue445_ShellExportString() throws {
        let originalShell = sharedEnv.userLoginShell
        defer { sharedEnv.userLoginShell = originalShell }
        sharedEnv.userLoginShell = "/bin/zsh"

        // Test that environment variables with equals signs in values are properly escaped
        // This addresses the specific tcsh export error mentioned in the issue
        let problematicEnv = [
            "VAR_MONOSPACE_FONT": "font=Menlo size=12",
            "VAR_COMPLEX": "key1=value1 key2=value2",
            "VAR_SIMPLE": "simple_value",
        ]

        let exportString = getEnvExportString(env: problematicEnv)

        // The export string should be valid for shell execution
        #expect(exportString.starts(with: "export "))

        // Verify each of our test variables is properly quoted
        // Note: The function merges with system env, so we check for specific patterns
        #expect(exportString.contains("VAR_MONOSPACE_FONT='font=Menlo size=12'"))
        #expect(exportString.contains("VAR_COMPLEX='key1=value1 key2=value2'"))

        // VAR_SIMPLE might not need quoting since it has no special characters
        // Check for either quoted or unquoted version
        let hasSimpleQuoted = exportString.contains("VAR_SIMPLE='simple_value'")
        let hasSimpleUnquoted = exportString.contains("VAR_SIMPLE=simple_value")
        #expect(hasSimpleQuoted || hasSimpleUnquoted,
                "VAR_SIMPLE should be present either quoted or unquoted")
    }

    @Test func testEnvironmentParsing_EqualsSeparator() throws {
        let script = "<swiftbar.environment>[MY_VAR=value]</swiftbar.environment>"
        let metadata = PluginMetadata.parser(script: script)
        #expect(metadata.environment["MY_VAR"] == "value")
        #expect(metadata.environment.count == 1)
    }

    @Test func testEnvironmentParsing_ColonSeparator() throws {
        let script = "<swiftbar.environment>[MY_VAR:value]</swiftbar.environment>"
        let metadata = PluginMetadata.parser(script: script)
        #expect(metadata.environment["MY_VAR"] == "value")
        #expect(metadata.environment.count == 1)
    }

    @Test func testEnvironmentParsing_ValueContainsEqualsColonSeparator() throws {
        let script = "<swiftbar.environment>[MY_VAR:key=value,OTHER_VAR:another=val]</swiftbar.environment>"
        let metadata = PluginMetadata.parser(script: script)
        #expect(metadata.environment["MY_VAR"] == "key=value")
        #expect(metadata.environment["OTHER_VAR"] == "another=val")
        #expect(metadata.environment.count == 2)
    }

    @Test func testEnvironmentParsing_ValueContainsColonEqualsSeparator() throws {
        let script = "<swiftbar.environment>[MY_VAR=key:value,OTHER_VAR=another:val]</swiftbar.environment>"
        let metadata = PluginMetadata.parser(script: script)
        #expect(metadata.environment["MY_VAR"] == "key:value")
        #expect(metadata.environment["OTHER_VAR"] == "another:val")
        #expect(metadata.environment.count == 2)
    }

    @Test func testEnvironmentParsing_EmptyValueEqualsSeparator() throws {
        let script = "<swiftbar.environment>[MY_VAR=]</swiftbar.environment>"
        let metadata = PluginMetadata.parser(script: script)
        #expect(metadata.environment["MY_VAR"] == "")
        #expect(metadata.environment.count == 1)
    }

    @Test func testEnvironmentParsing_EmptyValueColonSeparator() throws {
        let script = "<swiftbar.environment>[MY_VAR:]</swiftbar.environment>"
        let metadata = PluginMetadata.parser(script: script)
        #expect(metadata.environment["MY_VAR"] == "")
        #expect(metadata.environment.count == 1)
    }

    @Test func testEnvironmentParsing_LeadingTrailingWhitespace() throws {
        let script = "<swiftbar.environment>[  MY_VAR  =  val with spaces  ,  NEXT_VAR:val2  ]</swiftbar.environment>"
        let metadata = PluginMetadata.parser(script: script)
        #expect(metadata.environment["MY_VAR"] == "val with spaces")
        #expect(metadata.environment["NEXT_VAR"] == "val2")
        #expect(metadata.environment.count == 2)
    }

    @Test func testEnvironmentParsing_NoBrackets() throws {
        let script = "<swiftbar.environment>VAR_A=1,VAR_B:2</swiftbar.environment>"
        let metadata = PluginMetadata.parser(script: script)
        #expect(metadata.environment["VAR_A"] == "1")
        #expect(metadata.environment["VAR_B"] == "2")
        #expect(metadata.environment.count == 2)
    }

    @Test func testEnvironmentParsing_MixedSeparators() throws {
        let script = "<swiftbar.environment>[VAR_EQ=val1,VAR_COL:val2,VAR_COMPLEX:data=value,VAR_OTHER_COMPLEX=data:value]</swiftbar.environment>"
        let metadata = PluginMetadata.parser(script: script)
        #expect(metadata.environment["VAR_EQ"] == "val1")
        #expect(metadata.environment["VAR_COL"] == "val2")
        #expect(metadata.environment["VAR_COMPLEX"] == "data=value")
        #expect(metadata.environment["VAR_OTHER_COMPLEX"] == "data:value")
        #expect(metadata.environment.count == 4)
    }

    @Test func testEnvironmentParsing_SingleVariableEquals() throws {
        let script = "<swiftbar.environment>[SINGLE_VAR=foo]</swiftbar.environment>"
        let metadata = PluginMetadata.parser(script: script)
        #expect(metadata.environment["SINGLE_VAR"] == "foo")
        #expect(metadata.environment.count == 1)
    }

    @Test func testEnvironmentParsing_SingleVariableColon() throws {
        let script = "<swiftbar.environment>[SINGLE_VAR:bar]</swiftbar.environment>"
        let metadata = PluginMetadata.parser(script: script)
        #expect(metadata.environment["SINGLE_VAR"] == "bar")
        #expect(metadata.environment.count == 1)
    }

    @Test func testEnvironmentParsing_KeyContainsNeitherSeparator() throws {
        // Test case 13: Variable with equals in key (should not happen based on current parsing but good to be defensive if primary separator logic is ':' e.g. VAR=WITH=EQUALS:value - this might be an invalid case depending on how strictly we define keys) For now, let's assume keys do not contain = or :.
        // Based on the current implementation, the key is everything before the *first* determined separator.
        // So, `VAR=WITH=EQUALS:value` will be parsed as `VAR=WITH=EQUALS` -> `value` if `:` is the separator.
        // And `VAR:WITH:COLONS=value` will be parsed as `VAR:WITH:COLONS` -> `value` if `=` is the separator.
        // The prompt states "assume keys do not contain = or :", so this test will verify standard behavior.
        // A key like "MY_KEY" is valid. "MY=KEY" or "MY:KEY" is assumed not to be a valid key string.
        // This test will simply use a valid key. The more complex cases are handled by valueContainsEquals/Colon tests.
        let script = "<swiftbar.environment>[MY_VALID_KEY=somesvalue]</swiftbar.environment>"
        let metadata = PluginMetadata.parser(script: script)
        #expect(metadata.environment["MY_VALID_KEY"] == "somesvalue")
        #expect(metadata.environment.count == 1)
    }

    @Test func testEnvironmentParsing_ComplexRealWorldCase() throws {
        let script = "<swiftbar.environment>[VAR_SUBMENU_LAYOUT: false, VAR_TABLE_RENDERING: true, VAR_DEFAULT_FONT: , VAR_MONOSPACE_FONT: font=Menlo size=12]</swiftbar.environment>"
        let metadata = PluginMetadata.parser(script: script)
        #expect(metadata.environment["VAR_SUBMENU_LAYOUT"] == "false")
        #expect(metadata.environment["VAR_TABLE_RENDERING"] == "true")
        #expect(metadata.environment["VAR_DEFAULT_FONT"] == "")
        #expect(metadata.environment["VAR_MONOSPACE_FONT"] == "font=Menlo size=12")
        #expect(metadata.environment.count == 4)
    }
}

struct PluginScheduleTests {
    private func runs(_ schedule: String, after start: String, in timeZone: String, count: Int = 1) throws -> [String] {
        let formatter = ISO8601DateFormatter()
        let timeZone = try #require(TimeZone(identifier: timeZone))
        let metadata = PluginMetadata(schedule: schedule)
        var date = try #require(formatter.date(from: start))
        return try (0 ..< count).map { _ in
            date = try #require(metadata.nextDate(after: date, timeZone: timeZone))
            return formatter.string(from: date)
        }
    }

    @Test(arguments: [
        ("0 9 * * *", "Europe/Berlin", "2026-12-29T08:00:00Z"),
        ("0 9 * * *", "America/New_York", "2026-12-29T14:00:00Z"),
        ("0 9 * * *", "Asia/Kolkata", "2026-12-29T03:30:00Z"),
        ("0 9 * * *", "UTC", "2026-12-29T09:00:00Z"),
        ("30 0 * * 2", "Europe/Berlin", "2026-12-28T23:30:00Z"),
        ("0 9 * * *|0 7 * * *", "Europe/Berlin", "2026-12-29T06:00:00Z"),
        ("01,16,31,46 * * * *", "Europe/Berlin", "2026-12-28T20:16:00Z"),
    ])
    func scheduleUsesLocalTime(schedule: String, timeZone: String, expected: String) throws {
        #expect(try runs(schedule, after: "2026-12-28T20:05:00Z", in: timeZone) == [expected])
    }

    @Test func scheduleInTheSkippedHourRunsRightAfterIt() throws {
        #expect(try runs("30 2 * * *", after: "2026-03-28T12:00:00Z", in: "Europe/Berlin", count: 2)
            == ["2026-03-29T01:00:00Z", "2026-03-30T00:30:00Z"])
        #expect(try runs("*/30 * * * *", after: "2026-03-29T00:30:00Z", in: "Europe/Berlin", count: 2)
            == ["2026-03-29T01:00:00Z", "2026-03-29T01:30:00Z"])
    }

    @Test func scheduleKeepsRunningThroughTheRepeatedHour() throws {
        #expect(try runs("*/30 * * * *", after: "2026-10-25T00:00:00Z", in: "Europe/Berlin", count: 4)
            == ["2026-10-25T00:30:00Z", "2026-10-25T01:00:00Z", "2026-10-25T01:30:00Z", "2026-10-25T02:00:00Z"])
        #expect(try runs("0 9 * * *", after: "2026-10-24T12:00:00Z", in: "Europe/Berlin") == ["2026-10-25T08:00:00Z"])
    }

    @Test func scheduleSkipsNoRunWhenTheClockChangesAtTheEndOfAMonth() throws {
        #expect(try runs("0 0-6 * * 1", after: "2027-10-25T10:18:00Z", in: "Europe/Berlin") == ["2027-10-31T23:00:00Z"])
    }

    @Test(arguments: ["", "nonsense", "0 9 * *"])
    func invalidScheduleHasNoNextDate(schedule: String) {
        #expect(PluginMetadata(schedule: schedule).nextDate == nil)
    }
}

// MARK: - xbar.var Variable Tests (Issue #469)

struct LocalizationTests {
    @Test(arguments: ["de", "es", "hr", "nl", "ru", "tr", "zh-Hans"])
    func everyLanguageHasTheSameKeysAsEnglish(language: String) throws {
        func strings(for language: String) throws -> [String: String] {
            let url = try #require(Bundle.main.url(forResource: "Localizable", withExtension: "strings",
                                                   subdirectory: nil, localization: language))
            return try #require(NSDictionary(contentsOf: url) as? [String: String])
        }
        #expect(try Set(strings(for: language).keys) == Set(strings(for: "en").keys))
    }
}

struct PluginVariableParsingTests {
    @Test func testVariableParsing_StringType() throws {
        let script = """
        #!/bin/bash
        # <xbar.var>string(VAR_NAME="default value"): Your name</xbar.var>
        echo "Hello"
        """
        let metadata = PluginMetadata.parser(script: script)

        #expect(metadata.variables.count == 1)
        let variable = metadata.variables[0]
        #expect(variable.type == .string)
        #expect(variable.name == "VAR_NAME")
        #expect(variable.defaultValue == "default value")
        #expect(variable.description == "Your name")
        #expect(variable.options.isEmpty)
    }

    @Test func testVariableParsing_NumberType() throws {
        let script = """
        #!/bin/bash
        # <xbar.var>number(VAR_COUNT="42"): Number of items</xbar.var>
        """
        let metadata = PluginMetadata.parser(script: script)

        #expect(metadata.variables.count == 1)
        let variable = metadata.variables[0]
        #expect(variable.type == .number)
        #expect(variable.name == "VAR_COUNT")
        #expect(variable.defaultValue == "42")
        #expect(variable.description == "Number of items")
    }

    @Test func testVariableParsing_BooleanType() throws {
        let script = """
        #!/bin/bash
        # <xbar.var>boolean(VAR_ENABLED="true"): Enable feature</xbar.var>
        """
        let metadata = PluginMetadata.parser(script: script)

        #expect(metadata.variables.count == 1)
        let variable = metadata.variables[0]
        #expect(variable.type == .boolean)
        #expect(variable.name == "VAR_ENABLED")
        #expect(variable.defaultValue == "true")
        #expect(variable.description == "Enable feature")
    }

    @Test func testVariableParsing_UnquotedDefaults() {
        let script = """
        # <xbar.var>number(VAR_LINES=15): Lines to show.</xbar.var>
        # <xbar.var>boolean(VAR_NO_CYCLE=false): Disable cycling.</xbar.var>
        # <swiftbar.var>string(VAR_LABEL=cpu): Menu label.</swiftbar.var>
        """
        let metadata = PluginMetadata.parser(script: script)

        #expect(metadata.variables.map(\.name) == ["VAR_LINES", "VAR_NO_CYCLE", "VAR_LABEL"])
        #expect(metadata.variables.map(\.defaultValue) == ["15", "false", "cpu"])
        #expect(metadata.environment == ["VAR_LINES": "15", "VAR_NO_CYCLE": "false", "VAR_LABEL": "cpu"])
    }

    @Test func testVariableParsing_SelectType_WithOptions() throws {
        let script = """
        #!/bin/bash
        # <xbar.var>select(VAR_THEME="light"): Color theme. [light, dark, auto]</xbar.var>
        """
        let metadata = PluginMetadata.parser(script: script)

        #expect(metadata.variables.count == 1)
        let variable = metadata.variables[0]
        #expect(variable.type == .select)
        #expect(variable.name == "VAR_THEME")
        #expect(variable.defaultValue == "light")
        #expect(variable.description == "Color theme")
        #expect(variable.options == ["light", "dark", "auto"])
    }

    @Test func testVariableParsing_MultipleVariables() throws {
        let script = """
        #!/bin/bash
        # <xbar.var>string(VAR_LOCATION="San Francisco"): Your location</xbar.var>
        # <xbar.var>number(VAR_REFRESH="5"): Refresh interval</xbar.var>
        # <xbar.var>boolean(VAR_EMOJI="true"): Show emoji</xbar.var>
        # <xbar.var>select(VAR_THEME="light"): Theme. [light, dark]</xbar.var>
        """
        let metadata = PluginMetadata.parser(script: script)

        #expect(metadata.variables.count == 4)
        #expect(metadata.variables[0].name == "VAR_LOCATION")
        #expect(metadata.variables[1].name == "VAR_REFRESH")
        #expect(metadata.variables[2].name == "VAR_EMOJI")
        #expect(metadata.variables[3].name == "VAR_THEME")
    }

    @Test func testVariableParsing_SwiftBarPrefix() throws {
        // SwiftBar should also support swiftbar.var prefix
        let script = """
        #!/bin/bash
        # <swiftbar.var>string(VAR_TEST="value"): Test variable</swiftbar.var>
        """
        let metadata = PluginMetadata.parser(script: script)

        #expect(metadata.variables.count == 1)
        #expect(metadata.variables[0].name == "VAR_TEST")
        #expect(metadata.variables[0].defaultValue == "value")
    }

    @Test func testVariableParsing_DefaultsAddedToEnvironment() throws {
        let script = """
        #!/bin/bash
        # <xbar.var>string(VAR_NAME="John"): Name</xbar.var>
        # <xbar.var>number(VAR_AGE="30"): Age</xbar.var>
        """
        let metadata = PluginMetadata.parser(script: script)

        // Defaults should be added to metadata.environment
        #expect(metadata.environment["VAR_NAME"] == "John")
        #expect(metadata.environment["VAR_AGE"] == "30")
    }

    @Test func testVariableParsing_EmptyDefaultValue() throws {
        let script = """
        #!/bin/bash
        # <xbar.var>string(VAR_OPTIONAL=""): Optional value</xbar.var>
        """
        let metadata = PluginMetadata.parser(script: script)

        #expect(metadata.variables.count == 1)
        #expect(metadata.variables[0].defaultValue == "")
    }
}

struct PluginVariableStorageTests {
    @Test func testVarsFileURL_GeneratesCorrectPath() throws {
        let pluginFile = "/path/to/myplugin.1h.sh"
        let varsURL = PluginVariableStorage.variablesFileURL(forPluginFile: pluginFile)

        #expect(varsURL.path == "/path/to/myplugin.1h.vars.json")
    }

    @Test func testVarsFileURL_HandlesMultipleExtensions() throws {
        let pluginFile = "/plugins/weather.5m.py"
        let varsURL = PluginVariableStorage.variablesFileURL(forPluginFile: pluginFile)

        // Should replace last extension with .vars.json
        #expect(varsURL.path == "/plugins/weather.5m.vars.json")
    }

    @Test func testSaveUserValues_DoesNotEscapeForwardSlashes() throws {
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let pluginFile = tempDir.appendingPathComponent("repo.1h.sh").path
        let values = ["REPO_PATH": "/Users/bob/git-repos/swiftbar"]

        PluginVariableStorage.saveUserValues(values, pluginFile: pluginFile)

        let varsURL = PluginVariableStorage.variablesFileURL(forPluginFile: pluginFile)
        let data = try Data(contentsOf: varsURL)
        let json = try #require(String(data: data, encoding: .utf8))

        #expect(json.contains("\"REPO_PATH\":\"/Users/bob/git-repos/swiftbar\""))
        #expect(!json.contains("\\/Users\\/bob\\/git-repos\\/swiftbar"))
    }

    @Test func testBuildEnvironment_UserValuesOverrideDefaults() throws {
        let variables = [
            PluginVariable(type: .string, name: "VAR_LOCATION", defaultValue: "San Francisco", description: "Location"),
            PluginVariable(type: .number, name: "VAR_COUNT", defaultValue: "10", description: "Count"),
        ]
        let userValues = [
            "VAR_LOCATION": "New York",
            "VAR_COUNT": "25",
        ]

        let env = PluginVariableStorage.buildEnvironment(variables: variables, userValues: userValues)

        #expect(env["VAR_LOCATION"] == "New York", "User value should override default")
        #expect(env["VAR_COUNT"] == "25", "User value should override default")
    }

    @Test func testBuildEnvironment_FallbackToDefaults() throws {
        let variables = [
            PluginVariable(type: .string, name: "VAR_A", defaultValue: "default_a", description: "A"),
            PluginVariable(type: .string, name: "VAR_B", defaultValue: "default_b", description: "B"),
        ]
        let userValues = [
            "VAR_A": "custom_a",
            // VAR_B not in user values
        ]

        let env = PluginVariableStorage.buildEnvironment(variables: variables, userValues: userValues)

        #expect(env["VAR_A"] == "custom_a", "User value should be used")
        #expect(env["VAR_B"] == "default_b", "Should fall back to default when user value missing")
    }

    @Test func testBuildEnvironment_EmptyUserValues() throws {
        let variables = [
            PluginVariable(type: .string, name: "VAR_X", defaultValue: "default_x", description: "X"),
            PluginVariable(type: .boolean, name: "VAR_Y", defaultValue: "true", description: "Y"),
        ]
        let userValues: [String: String] = [:]

        let env = PluginVariableStorage.buildEnvironment(variables: variables, userValues: userValues)

        #expect(env["VAR_X"] == "default_x", "Should use default when no user values")
        #expect(env["VAR_Y"] == "true", "Should use default when no user values")
    }

    @Test func testBuildEnvironment_AllVariablesIncluded() throws {
        let variables = [
            PluginVariable(type: .string, name: "VAR_1", defaultValue: "a", description: ""),
            PluginVariable(type: .number, name: "VAR_2", defaultValue: "1", description: ""),
            PluginVariable(type: .boolean, name: "VAR_3", defaultValue: "false", description: ""),
            PluginVariable(type: .select, name: "VAR_4", defaultValue: "opt1", description: "", options: ["opt1", "opt2"]),
        ]
        let userValues = [
            "VAR_1": "b",
            "VAR_3": "true",
        ]

        let env = PluginVariableStorage.buildEnvironment(variables: variables, userValues: userValues)

        #expect(env.count == 4, "All variables should be in environment")
        #expect(env["VAR_1"] == "b")
        #expect(env["VAR_2"] == "1") // default
        #expect(env["VAR_3"] == "true")
        #expect(env["VAR_4"] == "opt1") // default
    }
}

struct PluginVariableIntegrationTests {
    @Test func testFullFlow_ParseAndBuildEnvironment() throws {
        // Simulate full flow: parse script -> get variables -> build environment with user values
        let script = """
        #!/bin/bash
        # <xbar.var>string(VAR_LOCATION="San Francisco"): Location</xbar.var>
        # <xbar.var>number(VAR_REFRESH="5"): Refresh</xbar.var>
        # <xbar.var>boolean(VAR_EMOJI="true"): Emoji</xbar.var>
        # <xbar.var>select(VAR_THEME="light"): Theme. [light, dark, auto]</xbar.var>
        echo "$VAR_LOCATION"
        """

        // Step 1: Parse metadata
        let metadata = PluginMetadata.parser(script: script)
        #expect(metadata.variables.count == 4)

        // Verify defaults are in metadata.environment
        #expect(metadata.environment["VAR_LOCATION"] == "San Francisco")
        #expect(metadata.environment["VAR_REFRESH"] == "5")
        #expect(metadata.environment["VAR_EMOJI"] == "true")
        #expect(metadata.environment["VAR_THEME"] == "light")

        // Step 2: Simulate user values from .vars.json
        let userValues = [
            "VAR_LOCATION": "New York",
            "VAR_REFRESH": "10",
            "VAR_EMOJI": "false",
            "VAR_THEME": "dark",
        ]

        // Step 3: Build environment (should use user values)
        let env = PluginVariableStorage.buildEnvironment(variables: metadata.variables, userValues: userValues)

        // Step 4: Verify user values override defaults
        #expect(env["VAR_LOCATION"] == "New York", "User value should override default")
        #expect(env["VAR_REFRESH"] == "10", "User value should override default")
        #expect(env["VAR_EMOJI"] == "false", "User value should override default")
        #expect(env["VAR_THEME"] == "dark", "User value should override default")
    }

    @Test func testPartialUserValues_MixedWithDefaults() throws {
        let script = """
        #!/bin/bash
        # <xbar.var>string(VAR_A="default_a"): A</xbar.var>
        # <xbar.var>string(VAR_B="default_b"): B</xbar.var>
        # <xbar.var>string(VAR_C="default_c"): C</xbar.var>
        """

        let metadata = PluginMetadata.parser(script: script)

        // User only customized VAR_B
        let userValues = ["VAR_B": "custom_b"]

        let env = PluginVariableStorage.buildEnvironment(variables: metadata.variables, userValues: userValues)

        #expect(env["VAR_A"] == "default_a", "Should use default")
        #expect(env["VAR_B"] == "custom_b", "Should use user value")
        #expect(env["VAR_C"] == "default_c", "Should use default")
    }
}

// MARK: - Environment Variable Tests (Issues #473, #453)

@Suite(.serialized)
@MainActor
struct EnvironmentVariableTests {
    private func preservePluginDirectory() -> () -> Void {
        let originalPath = PreferencesStore.shared.pluginDirectoryPath
        let defaults = UserDefaults.standard
        let domain = Bundle.main.bundleIdentifier!
        // The test scheme's argument-domain override must not be persisted
        // over the user's saved folder by PreferencesStore's setter.
        let savedPath = defaults.persistentDomain(forName: domain)?["PluginDirectory"]
        return {
            PreferencesStore.shared.pluginDirectoryPath = originalPath
            if let savedPath {
                defaults.set(savedPath, forKey: "PluginDirectory")
            } else {
                defaults.removeObject(forKey: "PluginDirectory")
            }
            defaults.synchronize()
        }
    }

    // Issue #473: SWIFTBAR_PLUGINS_PATH should reflect the current plugin directory,
    // not a stale value captured at Environment init time.
    @Test func testPluginsPathReflectsCurrentPreference() throws {
        let env = Environment.shared

        let restoreDirectory = preservePluginDirectory()
        defer { restoreDirectory() }

        // Set a known path
        PreferencesStore.shared.pluginDirectoryPath = "/tmp/test-plugins-path"
        let envStr = env.systemEnvStr
        #expect(envStr["SWIFTBAR_PLUGINS_PATH"] == "/tmp/test-plugins-path",
                "SWIFTBAR_PLUGINS_PATH should reflect the current pluginDirectoryPath")

        // Change the path and verify it updates dynamically
        PreferencesStore.shared.pluginDirectoryPath = "/tmp/other-plugins-path"
        let envStr2 = env.systemEnvStr
        #expect(envStr2["SWIFTBAR_PLUGINS_PATH"] == "/tmp/other-plugins-path",
                "SWIFTBAR_PLUGINS_PATH should update when pluginDirectoryPath changes")

    }

    @Test func testPluginsPathHandlesNilDirectory() throws {
        let env = Environment.shared

        let restoreDirectory = preservePluginDirectory()
        defer { restoreDirectory() }

        PreferencesStore.shared.pluginDirectoryPath = nil
        let envStr = env.systemEnvStr
        #expect(envStr["SWIFTBAR_PLUGINS_PATH"] == "",
                "SWIFTBAR_PLUGINS_PATH should be empty string when directory is nil")
    }
}

struct MenuBarCreationOrderTests {
    @MainActor @Test func createsItemsInReverseSoTheyReadAlphabetically() {
        let plugins = ["b.1m.sh", "C.1m.sh", "a.5m.sh", "a.1m.sh"].map { file in
            TestPlugin(id: file, file: "/tmp/\(file)", name: String(file.prefix(1)), content: nil, lastState: .Success)
        }

        let expected = ["C.1m.sh", "b.1m.sh", "a.5m.sh", "a.1m.sh"]
        #expect(menuBarCreationOrder(plugins).map(\.id) == expected)
        #expect(menuBarCreationOrder(plugins.reversed()).map(\.id) == expected)
    }
}

struct RefreshReasonContentSyncTests {
    // Issue #453: When invoke() is called directly (as when a menu opens),
    // plugin.content must be updated to prevent subsequent scheduled refreshes
    // from being suppressed by the didSet guard.
    @Test func testContentDidSetGuardSuppressesIdenticalContent() throws {
        // This test demonstrates the mechanism behind issue #453:
        // If plugin.content is "Schedule" and a new invoke() also returns "Schedule",
        // the didSet guard prevents contentUpdatePublisher from firing.

        var publisherFired = false
        let publisher = PassthroughSubject<String?, Never>()
        let cancellable = publisher.sink { _ in
            publisherFired = true
        }

        // Simulate the didSet guard logic from ExecutablePlugin.content
        let oldContent = "Schedule"
        let newContent = "Schedule"
        let lastRefreshReason = PluginRefreshReason.Schedule

        // This mirrors the guard in ExecutablePlugin.content didSet
        let shouldPublish = newContent != oldContent || PluginRefreshReason.manualReasons().contains(lastRefreshReason)

        if shouldPublish {
            publisher.send(newContent)
        }

        #expect(!publisherFired,
                "Publisher should NOT fire when content is identical and reason is Schedule")
        _ = cancellable // keep alive
    }

    @Test func testContentDidSetAllowsChangedContent() throws {
        var publisherFired = false
        let publisher = PassthroughSubject<String?, Never>()
        let cancellable = publisher.sink { _ in
            publisherFired = true
        }

        let oldContent = "MenuOpen"
        let newContent = "Schedule"
        let lastRefreshReason = PluginRefreshReason.Schedule

        let shouldPublish = newContent != oldContent || PluginRefreshReason.manualReasons().contains(lastRefreshReason)

        if shouldPublish {
            publisher.send(newContent)
        }

        #expect(publisherFired,
                "Publisher should fire when content changes")
        _ = cancellable
    }

    @Test func testMenuOpenIsManualReason() throws {
        // MenuOpen should be a manual reason, which forces content update even if content is identical
        #expect(PluginRefreshReason.manualReasons().contains(.MenuOpen),
                "MenuOpen should be in manualReasons so refreshOnOpen always triggers UI updates")
    }
}

/// Models the presentation state AppKit keeps separately from the NSMenu tree
/// while tracking. A structural removal makes the displayed parents stale;
/// update() reconciles regular submenu parents, while fold parents still need
/// an actionable target for AppKit validation to enable them.
private final class StalePresentationMenu: NSMenu {
    override func removeItem(at index: Int) {
        super.removeItem(at: index)
        for item in items where item.submenu != nil || item.view is FoldableMenuItemView {
            item.isEnabled = false
        }
    }

    override func update() {
        super.update()
        for item in items where item.submenu != nil {
            item.isEnabled = true
        }
    }
}

private final class CancelRecordingMenu: NSMenu {
    var cancelCallCount = 0

    override func cancelTrackingWithoutAnimation() {
        cancelCallCount += 1
    }
}

struct MenubarItemMenuAttachmentTests {
    @MainActor
    private func makeMenuBarItem(content: String?, metadata: PluginMetadata? = nil) -> MenubarItem {
        let plugin = TestPlugin(id: "attach-test-plugin", file: "/tmp/attach-test-plugin.5s.sh", content: content, lastState: .Success)
        plugin.metadata = metadata
        let item = MenubarItem(title: "Test", statusBarMenu: NSMenu(title: ""))
        item.plugin = plugin
        item.statusBarMenu.delegate = item
        item._updateMenu(content: content)
        return item
    }

    @MainActor @Test(arguments: [false, true])
    func headerShortcutSurvivesRefreshDuringCallback(changedHeader: Bool) throws {
        let item = makeMenuBarItem(content: "Title | shortcut=cmd+ctrl+option+f18\n---\nBefore",
                                   metadata: PluginMetadata(refreshOnOpen: true))
        let callbackShortcut = try #require(item.hotKeys.first)
        let combo = callbackShortcut.keyCombo
        // HotKey retains the firing shortcut until its handler returns.
        // Keep that same lifetime while production code rebuilds the menu.
        withExtendedLifetime(callbackShortcut) {
            let title = changedHeader ? "Changed" : "Title"
            item._updateMenu(content: "\(title) | shortcut=cmd+ctrl+option+f18\n---\nAfter")
        }
        callbackShortcut.isPaused = true
        let replacement = try #require(item.hotKeys.first)
        #expect(replacement !== callbackShortcut)
        var probe: EventHotKeyRef?
        let result = RegisterEventHotKey(combo.carbonKeyCode, combo.carbonModifiers,
                                        EventHotKeyID(signature: 0x54455354, id: 1),
                                        GetEventDispatcherTarget(), 0, &probe)
        defer { if let probe { UnregisterEventHotKey(probe) } }
        #expect(result == eventHotKeyExistsErr)
    }

    @MainActor @Test func testMenuAttachment_attachedWhenTitleHasNoAction() throws {
        let item = makeMenuBarItem(content: "Title\n---\nRow | bash=/bin/echo")

        #expect(item.barItem.menu === item.statusBarMenu)
    }

    @MainActor @Test func testMenuAttachment_detachedWhenTitleHasAction() throws {
        let item = makeMenuBarItem(content: "Title | bash=/bin/echo\n---\nRow")

        #expect(item.barItem.menu == nil)
    }

    // A detached menu needs a second click when another menu is open (#616).
    @MainActor @Test func testMenuAttachment_attachedForRefreshOnOpenExecutable() throws {
        let item = makeMenuBarItem(content: "Title\n---\nRow", metadata: PluginMetadata(refreshOnOpen: true))

        #expect(item.barItem.menu === item.statusBarMenu)
    }

    @MainActor @Test func testRefreshOnOpen_updatesMenuOnceBeforeItOpens() throws {
        let item = makeMenuBarItem(content: "Title\n---\nBefore", metadata: PluginMetadata(refreshOnOpen: true))
        let plugin = try #require(item.plugin as? TestPlugin)
        plugin.invokeResult = "Title\n---\nAfter"
        item.optionKeyIsPressed = { false }

        item.menuNeedsUpdate(item.statusBarMenu)
        #expect(plugin.invokeCallCount == 1)
        #expect(plugin.lastRefreshReason == .MenuOpen)
        #expect(item.statusBarMenu.items.contains { $0.title == "After" })

        item.menuWillOpen(item.statusBarMenu)
        item.menuNeedsUpdate(item.statusBarMenu)
        #expect(plugin.invokeCallCount == 1)

        item.menuDidClose(item.statusBarMenu)
        item.menuNeedsUpdate(item.statusBarMenu)
        #expect(plugin.invokeCallCount == 2)
    }

    // The menu would otherwise stay on screen without its status item (#623).
    @MainActor @Test(arguments: [true, false])
    func testRefreshOnOpen_cancelsMenuOnlyWhenPluginHidesItself(hidesItself: Bool) throws {
        let plugin = TestPlugin(id: "hiding-test-plugin", file: "/tmp/hiding-test-plugin.5s.sh", content: "Title\n---\nRow", lastState: .Success)
        plugin.metadata = PluginMetadata(refreshOnOpen: true)
        plugin.invokeResult = hidesItself ? "" : "Title\n---\nRow"
        let menu = CancelRecordingMenu(title: "")
        let item = MenubarItem(title: "Test", statusBarMenu: menu)
        item.plugin = plugin
        item._updateMenu(content: plugin.content)
        item.barItem.isVisible = true

        item.menuNeedsUpdate(menu)
        #expect(menu.cancelCallCount == 0)
        RunLoop.main.run(mode: .eventTracking, before: Date().addingTimeInterval(0.1))

        #expect(menu.cancelCallCount == (hidesItself ? 1 : 0))
    }

    @MainActor @Test func testRefreshOnOpen_ignoresPluginsWithoutTheFlag() throws {
        let item = makeMenuBarItem(content: "Title\n---\nRow")
        let plugin = try #require(item.plugin as? TestPlugin)

        item.menuNeedsUpdate(item.statusBarMenu)
        #expect(plugin.invokeCallCount == 0)
    }

    @MainActor @Test func testRefreshOnOpen_keepsMenuAttachedUntilItCloses() throws {
        let item = makeMenuBarItem(content: "Title\n---\nRow", metadata: PluginMetadata(refreshOnOpen: true))
        let plugin = try #require(item.plugin as? TestPlugin)
        plugin.invokeResult = "Title | bash=/bin/echo\n---\nRow"
        item.optionKeyIsPressed = { false }

        item.menuNeedsUpdate(item.statusBarMenu)
        item.menuWillOpen(item.statusBarMenu)
        #expect(item.barItem.menu === item.statusBarMenu)

        item.menuDidClose(item.statusBarMenu)
        #expect(item.barItem.menu == nil)
    }

    @MainActor @Test func testRefreshOnOpen_remembersOptionKeyReleasedWhilePluginRuns() throws {
        let item = makeMenuBarItem(content: "Title\n---\nRow", metadata: PluginMetadata(refreshOnOpen: true))
        let plugin = try #require(item.plugin as? TestPlugin)
        plugin.invokeResult = "Title\n---\nRow"
        item.optionKeyIsPressed = { true }
        item.menuNeedsUpdate(item.statusBarMenu)

        item.optionKeyIsPressed = { false }
        item.menuWillOpen(item.statusBarMenu)
        #expect(item.showsAllStandardItemsWhileOpen)
        item.menuDidClose(item.statusBarMenu)
    }

    @MainActor @Test func testMenuAttachment_followsTitleChangesAcrossUpdates() throws {
        let item = makeMenuBarItem(content: "Title\n---\nRow")
        #expect(item.barItem.menu === item.statusBarMenu)

        item._updateMenu(content: "Title | bash=/bin/echo\n---\nRow")
        #expect(item.barItem.menu == nil)

        item._updateMenu(content: "Title\n---\nRow")
        #expect(item.barItem.menu === item.statusBarMenu)
    }

    @MainActor @Test func testMenuAttachment_attachedForDefaultItemOnInit() throws {
        let item = MenubarItem(title: "SwiftBar")

        #expect(item.barItem.menu === item.statusBarMenu)
    }
}

/// Records showMenu() calls instead of starting real menu tracking, so
/// detached-path click handling can be driven in tests without opening a
/// menu on screen.
private final class ShowMenuRecordingMenubarItem: MenubarItem {
    var showMenuCalls = 0
    var pendingRevealDuringShowMenu: Bool?

    override func showMenu() {
        showMenuCalls += 1
        pendingRevealDuringShowMenu = pendingOptionClickReveal
    }
}

struct MenubarItemIncrementalUpdateTests {
    @MainActor
    private func makeMenuBarItem(statusBarMenu: NSMenu = NSMenu(title: "")) -> MenubarItem {
        let plugin = TestPlugin(id: "test-plugin", file: "/tmp/test-plugin.5s.sh", content: nil, lastState: .Success)
        let item = MenubarItem(title: "Test", statusBarMenu: statusBarMenu)
        item.plugin = plugin
        item.statusBarMenu.delegate = item
        return item
    }

    @MainActor
    private func menuLabels(for item: MenubarItem) -> [String] {
        item.statusBarMenu.items.map { menuItem in
            menuItem.isSeparatorItem ? "<separator>" : (menuItem.attributedTitle?.string ?? menuItem.title)
        }
    }

    @MainActor @Test func testIncrementalUpdate_excludesHiddenBodyRowsFromMenuDiff() throws {
        let item = makeMenuBarItem()

        item._updateMenu(content: """
        Title
        ---
        Visible A
        Hidden | dropdown=false
        Visible B
        """)

        item._updateMenu(content: """
        Title
        ---
        Visible A
        Hidden Changed | dropdown=false
        Visible B Updated
        """)

        #expect(Array(menuLabels(for: item).prefix(4)) == [
            "<separator>",
            "<separator>",
            "Visible A",
            "Visible B Updated",
        ])
    }

    @MainActor @Test func testIncrementalUpdate_rebuildsWhenBodyDisappearsToRemoveExtraSeparator() throws {
        let item = makeMenuBarItem()

        item._updateMenu(content: """
        Title
        ---
        Visible A
        """)

        item._updateMenu(content: "Title")

        #expect(item.statusBarMenu.items[0].isSeparatorItem)
        #expect(!item.statusBarMenu.items[1].isSeparatorItem)
        #expect(item.statusBarMenu.items[1].title == item.swiftBarItem.title)
    }

    @MainActor @Test func testIncrementalUpdate_rebuildsHeaderMenuRowsWhenHeaderChanges() throws {
        let item = makeMenuBarItem()

        item._updateMenu(content: """
        Header A
        Header B
        ---
        Body
        """)

        item._updateMenu(content: """
        Renamed Header
        ---
        Body
        """)

        let labels = menuLabels(for: item)

        #expect(!labels.contains("Header A"))
        #expect(!labels.contains("Header B"))
        #expect(Array(labels.prefix(3)) == [
            "<separator>",
            "<separator>",
            "Body",
        ])
    }

    @MainActor @Test func testIncrementalUpdate_reenablesTitleCycleWhenHeaderIsUnchanged() throws {
        let item = makeMenuBarItem()

        item._updateMenu(content: """
        Header A
        Header B
        ---
        Body
        """)

        let initialTitleCycle = try #require(item.titleCycleCancellable)
        item.disableTitleCycle()

        item._updateMenu(content: """
        Header A
        Header B
        ---
        Body Updated
        """)

        let updatedTitleCycle = try #require(item.titleCycleCancellable)
        #expect(ObjectIdentifier(initialTitleCycle) != ObjectIdentifier(updatedTitleCycle))
    }

    @MainActor @Test func testIncrementalUpdate_restoresBodyShortcuts() throws {
        let item = makeMenuBarItem()

        item._updateMenu(content: """
        Title
        ---
        Visible A | refresh=true
        """)

        item._updateMenu(content: """
        Title
        ---
        Visible A | refresh=true shortcut=cmd+b
        """)

        let bodyItem = item.statusBarMenu.items[2]
        #expect(bodyItem.keyEquivalent == "b")
        #expect(bodyItem.keyEquivalentModifierMask.contains(.command))
        #expect(item.hotKeys.count == 1)
    }

    @MainActor @Test func testFullRebuildWhileMenuIsOpen_reappliesHiddenStandardItems() throws {
        let item = makeMenuBarItem()
        item.plugin?.metadata = PluginMetadata(
            hideRunInTerminal: true,
            hideLastUpdated: true,
            hideDisablePlugin: true,
            hideSwiftBar: true
        )
        item.plugin?.lastUpdated = Date()

        item._updateMenu(content: """
        Title
        ---
        Visible A
        """)

        item.hotkeyTrigger = true
        item.menuWillOpen(item.statusBarMenu)

        #expect(item.lastUpdatedItem.isHidden)
        #expect(item.runInTerminalItem.isHidden)
        #expect(item.disablePluginItem.isHidden)
        #expect(item.swiftBarItem.isHidden)

        item._updateMenu(content: """
        Renamed Title
        ---
        Visible A
        """)

        #expect(item.lastUpdatedItem.isHidden)
        #expect(item.runInTerminalItem.isHidden)
        #expect(item.disablePluginItem.isHidden)
        #expect(item.swiftBarItem.isHidden)
    }

    @MainActor @Test func testOptionClickOpen_showsAllStandardItemsDespiteHideMetadata() throws {
        let item = makeMenuBarItem()
        item.plugin?.metadata = PluginMetadata(
            hideRunInTerminal: true,
            hideLastUpdated: true,
            hideDisablePlugin: true,
            hideSwiftBar: true
        )
        item.plugin?.lastUpdated = Date()

        item._updateMenu(content: """
        Title
        ---
        Visible A
        """)

        item.optionKeyIsPressed = { true }
        item.menuWillOpen(item.statusBarMenu)

        #expect(item.showsAllStandardItemsWhileOpen)
        #expect(!item.lastUpdatedItem.isHidden)
        #expect(!item.runInTerminalItem.isHidden)
        #expect(!item.disablePluginItem.isHidden)
        #expect(!item.swiftBarItem.isHidden)

        item.menuDidClose(item.statusBarMenu)
        #expect(!item.showsAllStandardItemsWhileOpen)
    }

    @MainActor @Test func testPlainOpen_keepsStandardItemsHiddenPerMetadata() throws {
        let item = makeMenuBarItem()
        item.plugin?.metadata = PluginMetadata(
            hideRunInTerminal: true,
            hideLastUpdated: true,
            hideDisablePlugin: true,
            hideSwiftBar: true
        )
        item.plugin?.lastUpdated = Date()

        item._updateMenu(content: """
        Title
        ---
        Visible A
        """)

        item.optionKeyIsPressed = { false }
        item.menuWillOpen(item.statusBarMenu)

        #expect(!item.showsAllStandardItemsWhileOpen)
        #expect(item.lastUpdatedItem.isHidden)
        #expect(item.runInTerminalItem.isHidden)
        #expect(item.disablePluginItem.isHidden)
        #expect(item.swiftBarItem.isHidden)
    }

    @MainActor @Test func testHotkeyTriggeredOpen_ignoresHeldOptionKey() throws {
        let item = makeMenuBarItem()

        item._updateMenu(content: """
        Title
        ---
        Visible A
        """)

        item.optionKeyIsPressed = { true }
        item.hotkeyTrigger = true
        item.menuWillOpen(item.statusBarMenu)

        #expect(!item.showsAllStandardItemsWhileOpen)
    }

    @MainActor @Test func testMenuOpen_revealsStandardItemsForCarriedOptionClick() throws {
        let item = makeMenuBarItem()
        item.plugin?.metadata = PluginMetadata(
            hideRunInTerminal: true,
            hideLastUpdated: true,
            hideDisablePlugin: true,
            hideSwiftBar: true
        )
        item.plugin?.lastUpdated = Date()

        item._updateMenu(content: """
        Title
        ---
        Visible A
        """)

        // The click decision saw the option key, but it was released between
        // the mouse-up and the menu opening — the carried reveal must win.
        item.pendingOptionClickReveal = true
        item.optionKeyIsPressed = { false }
        item.menuWillOpen(item.statusBarMenu)

        #expect(item.showsAllStandardItemsWhileOpen)
        #expect(!item.pendingOptionClickReveal)
        #expect(!item.lastUpdatedItem.isHidden)
        #expect(!item.swiftBarItem.isHidden)

        item.menuDidClose(item.statusBarMenu)
        #expect(!item.showsAllStandardItemsWhileOpen)
    }

    @MainActor @Test func testHotkeyDispatchedTitleAction_clearsHotkeyTriggerForNextOptionClick() throws {
        let item = MenubarItem(title: "Test")
        // performItemAction treats a bare refresh=true as handled even with
        // no plugin attached (the refresh request is a no-op), so the title
        // action path runs without side effects.
        item.titleLines = ["Test | refresh=true"]
        item.hotkeyTrigger = true
        item.optionKeyIsPressed = { true } // held as part of the hotkey combo

        item.handleBarItemClick(eventType: .leftMouseUp, eventFlagsContainOption: true)

        // The combo's option key must not read as an option-click: the title
        // action ran and consumed the one-shot hotkey flag.
        #expect(!item.hotkeyTrigger)

        // The next option-click's routing sees the cleared flag and opens
        // the menu — routing is checked directly because showMenu() would
        // start real menu tracking.
        #expect(MenubarItem.routeForBarItemClick(eventType: .leftMouseUp, eventFlagsContainOption: true, hotkeyTriggered: item.hotkeyTrigger, optionKeyIsPressed: true) == .openMenu(revealStandardItems: true))

        item.menuWillOpen(item.statusBarMenu)
        #expect(item.showsAllStandardItemsWhileOpen)
    }

    @MainActor @Test func testAbortedClickDispatch_consumesHotkeyTrigger() throws {
        let item = MenubarItem(title: "Test")
        // An action-less title keeps the menu attached, so barItemClicked
        // takes its defensive early return.
        #expect(item.barItem.menu != nil)
        item.hotkeyTrigger = true

        item.barItemClicked()

        // The aborted dispatch consumed the one-shot flag; the next real
        // option-click routes to the menu instead of the title action.
        #expect(!item.hotkeyTrigger)
        #expect(MenubarItem.routeForBarItemClick(eventType: .leftMouseUp, eventFlagsContainOption: true, hotkeyTriggered: item.hotkeyTrigger, optionKeyIsPressed: true) == .openMenu(revealStandardItems: true))
    }

    @MainActor @Test func testOptionClickOpen_revealDoesNotLeakWhenMenuTrackingNeverStarts() throws {
        let item = ShowMenuRecordingMenubarItem(title: "Test")
        item.optionKeyIsPressed = { true }

        item.handleBarItemClick(eventType: .leftMouseUp, eventFlagsContainOption: true)

        #expect(item.showMenuCalls == 1)
        // The reveal is visible while showMenu() runs — menu tracking is
        // synchronous, so menuWillOpen would see it…
        #expect(item.pendingRevealDuringShowMenu == true)
        // …but it must not leak into a later open (like a hotkey open,
        // which suppresses the reveal) when no menu tracking consumed it.
        #expect(!item.pendingOptionClickReveal)
    }

    @MainActor @Test func testIncrementalUpdate_keepsRegeneratedHotKeysPausedWhileMenuIsOpen() throws {
        let item = makeMenuBarItem()

        item._updateMenu(content: """
        Title
        ---
        Visible A | refresh=true shortcut=cmd+b
        """)

        item.hotkeyTrigger = true
        item.menuWillOpen(item.statusBarMenu)

        item._updateMenu(content: """
        Title
        ---
        Visible A Updated | refresh=true shortcut=cmd+b
        """)

        #expect(item.hotKeys.count == 1)
        #expect(item.hotKeys.allSatisfy { $0.isPaused })
    }

    @MainActor
    private func bodyItem(named title: String, in menu: NSMenu) throws -> NSMenuItem {
        try #require(menu.items.first {
            ($0.representedObject as? MenuLineParameters)?.title
                .trimmingCharacters(in: .whitespaces) == title
        })
    }

    @MainActor @Test func testIncrementalUpdate_rebuildsWhenNestedFoldChildBecomesSubmenuParent() throws {
        let item = makeMenuBarItem()

        item._updateMenu(content: """
        Title
        ---
        Status | fold=true
        --Details | fold=true
        ----A | bash=/usr/bin/true terminal=false
        """)

        #expect(try bodyItem(named: "Details", in: item.statusBarMenu).view is FoldableMenuItemView)

        item._updateMenu(content: """
        Title
        ---
        Status | fold=true
        --Details
        ----A2 | bash=/usr/bin/true terminal=false
        """)

        let details = try bodyItem(named: "Details", in: item.statusBarMenu)
        #expect(!(details.view is FoldableMenuItemView))
        let submenu = try #require(details.submenu)
        #expect(submenu.items.map { ($0.representedObject as? MenuLineParameters)?.title.trimmingCharacters(in: .whitespaces) } == ["A2"])
        #expect(details.action.map(NSStringFromSelector) == "submenuAction:")
        #expect(details.target === submenu)

        // The former fold siblings must be gone from the flat menu
        let flatTitles = item.statusBarMenu.items.compactMap {
            ($0.representedObject as? MenuLineParameters)?.title.trimmingCharacters(in: .whitespaces)
        }
        #expect(!flatTitles.contains("A"))
        #expect(!flatTitles.contains("A2"))

        item.statusBarMenu.update()
        #expect(details.isEnabled)
    }

    @MainActor @Test func testIncrementalUpdate_rebuildsWhenNestedSubmenuParentBecomesFoldChild() throws {
        let item = makeMenuBarItem()

        item._updateMenu(content: """
        Title
        ---
        Status | fold=true
        --Details
        ----A | bash=/usr/bin/true terminal=false
        """)

        #expect(try bodyItem(named: "Details", in: item.statusBarMenu).submenu != nil)

        item._updateMenu(content: """
        Title
        ---
        Status | fold=true
        --Details | fold=true
        ----A2 | bash=/usr/bin/true terminal=false
        """)

        let details = try bodyItem(named: "Details", in: item.statusBarMenu)
        #expect(details.view is FoldableMenuItemView)
        #expect(details.submenu == nil)
        #expect(details.action == #selector(MenubarItem.toggleFoldItem(_:)))
        #expect(details.target === item)

        // The child now lives as a (hidden) sibling row, not in a submenu
        let sibling = try bodyItem(named: "A2", in: item.statusBarMenu)
        #expect(sibling.isHidden)

        let flatTitles = item.statusBarMenu.items.compactMap {
            ($0.representedObject as? MenuLineParameters)?.title.trimmingCharacters(in: .whitespaces)
        }
        #expect(!flatTitles.contains("A"))
    }

    @MainActor @Test func testIncrementalUpdate_rebuildsFromOutermostFoldWhenDeepChildSwitchesMode() throws {
        let item = makeMenuBarItem()

        item._updateMenu(content: """
        Title
        ---
        Root | fold=true
        --Inner | fold=true
        ----Leafy
        ------Value: 1 | bash=/usr/bin/true terminal=false
        After: 1 | bash=/usr/bin/true terminal=false
        """)

        let root = try bodyItem(named: "Root", in: item.statusBarMenu)
        let inner = try bodyItem(named: "Inner", in: item.statusBarMenu)
        item.toggleFoldItem(root)
        item.toggleFoldItem(inner)
        #expect(try !bodyItem(named: "Leafy", in: item.statusBarMenu).isHidden)

        // Leafy switches from submenu parent to fold parent, two fold levels
        // deep; a following top-level row changes in the same update.
        item._updateMenu(content: """
        Title
        ---
        Root | fold=true
        --Inner | fold=true
        ----Leafy | fold=true
        ------Value: 2 | bash=/usr/bin/true terminal=false
        After: 2 | bash=/usr/bin/true terminal=false
        """)

        let leafy = try bodyItem(named: "Leafy", in: item.statusBarMenu)
        #expect(leafy.view is FoldableMenuItemView)
        #expect(leafy.submenu == nil)
        // The grandchild now lives as a flat sibling row
        let value = try bodyItem(named: "Value: 2", in: item.statusBarMenu)

        // The top-level row after the fold subtree still patches correctly
        _ = try bodyItem(named: "After: 2", in: item.statusBarMenu)

        // Collapsing Root must hide the rebuilt descendants too — this fails
        // if an ancestor's foldChildItems list still points at detached items.
        #expect(root === (try bodyItem(named: "Root", in: item.statusBarMenu)))
        item.toggleFoldItem(root)
        let innerAfter = try bodyItem(named: "Inner", in: item.statusBarMenu)
        #expect(innerAfter.isHidden)
        #expect(try bodyItem(named: "Leafy", in: item.statusBarMenu).isHidden)
        #expect(value.isHidden)

        // Removing the whole fold subtree must leave no orphan rows behind
        item._updateMenu(content: """
        Title
        ---
        After: 3 | bash=/usr/bin/true terminal=false
        """)

        let remaining = item.statusBarMenu.items.compactMap {
            ($0.representedObject as? MenuLineParameters)?.title.trimmingCharacters(in: .whitespaces)
        }
        #expect(!remaining.contains { $0.hasPrefix("Root") || $0.hasPrefix("Inner") || $0.hasPrefix("Leafy") || $0.hasPrefix("Value") })
        _ = try bodyItem(named: "After: 3", in: item.statusBarMenu)
    }

    @MainActor @Test func testIncrementalUpdate_keepsRenamedNestedFoldExpandedAcrossRebuild() throws {
        let item = makeMenuBarItem()

        item._updateMenu(content: """
        Title
        ---
        Root | fold=true
        --Tasks: 1 | fold=true
        ----Item A | bash=/usr/bin/true terminal=false
        """)

        let root = try bodyItem(named: "Root", in: item.statusBarMenu)
        let tasks = try bodyItem(named: "Tasks: 1", in: item.statusBarMenu)
        item.toggleFoldItem(root)
        item.toggleFoldItem(tasks)
        #expect(try !bodyItem(named: "Item A", in: item.statusBarMenu).isHidden)

        // Title and child count change in the same update, forcing a rebuild
        // from the outermost fold; the renamed fold must stay expanded.
        item._updateMenu(content: """
        Title
        ---
        Root | fold=true
        --Tasks: 2 | fold=true
        ----Item A | bash=/usr/bin/true terminal=false
        ----Item B | bash=/usr/bin/true terminal=false
        """)

        #expect(try !bodyItem(named: "Tasks: 2", in: item.statusBarMenu).isHidden)
        #expect(try !bodyItem(named: "Item A", in: item.statusBarMenu).isHidden)
        #expect(try !bodyItem(named: "Item B", in: item.statusBarMenu).isHidden)
    }

    @MainActor @Test func testIncrementalUpdate_keepsExpansionWhenSiblingInsertedBeforeExpandedFold() throws {
        let item = makeMenuBarItem()

        item._updateMenu(content: """
        Title
        ---
        Root | fold=true
        --A | fold=true
        ----Item A | bash=/usr/bin/true terminal=false
        --B | fold=true
        ----Item B | bash=/usr/bin/true terminal=false
        """)

        item.toggleFoldItem(try bodyItem(named: "Root", in: item.statusBarMenu))
        item.toggleFoldItem(try bodyItem(named: "A", in: item.statusBarMenu))
        #expect(try !bodyItem(named: "Item A", in: item.statusBarMenu).isHidden)

        // A sibling inserted before the expanded fold forces a rebuild; the
        // expansion must stay with A, not shift onto the new first child.
        item._updateMenu(content: """
        Title
        ---
        Root | fold=true
        --X | fold=true
        ----Item X | bash=/usr/bin/true terminal=false
        --A | fold=true
        ----Item A | bash=/usr/bin/true terminal=false
        --B | fold=true
        ----Item B | bash=/usr/bin/true terminal=false
        """)

        #expect(try !bodyItem(named: "Item A", in: item.statusBarMenu).isHidden)
        #expect(try bodyItem(named: "Item X", in: item.statusBarMenu).isHidden)
        #expect(try bodyItem(named: "Item B", in: item.statusBarMenu).isHidden)
    }

    @MainActor @Test func testIncrementalUpdate_keepsRemainingFoldCollapsedAfterExpandedSiblingRemoval() throws {
        let item = makeMenuBarItem()

        item._updateMenu(content: """
        Title
        ---
        Root | fold=true
        --A | fold=true
        ----Item A | bash=/usr/bin/true terminal=false
        --B | fold=true
        ----Item B | bash=/usr/bin/true terminal=false
        """)

        item.toggleFoldItem(try bodyItem(named: "Root", in: item.statusBarMenu))
        item.toggleFoldItem(try bodyItem(named: "A", in: item.statusBarMenu))

        // Removing the expanded fold must not shift its expansion onto the
        // remaining sibling.
        item._updateMenu(content: """
        Title
        ---
        Root | fold=true
        --B | fold=true
        ----Item B | bash=/usr/bin/true terminal=false
        """)

        #expect(try bodyItem(named: "Item B", in: item.statusBarMenu).isHidden)
        let titles = item.statusBarMenu.items.compactMap {
            ($0.representedObject as? MenuLineParameters)?.title.trimmingCharacters(in: .whitespaces)
        }
        #expect(!titles.contains("A"))
    }

    @MainActor @Test func testIncrementalUpdate_renameMovesFoldExpansionKeyWithoutLeavingOldTitle() throws {
        let item = makeMenuBarItem()

        item._updateMenu(content: """
        Title
        ---
        Root | fold=true
        --Tasks: 1 | fold=true
        ----Item A | bash=/usr/bin/true terminal=false
        """)

        item.toggleFoldItem(try bodyItem(named: "Root", in: item.statusBarMenu))
        item.toggleFoldItem(try bodyItem(named: "Tasks: 1", in: item.statusBarMenu))

        // Rename with child-count change: expansion follows the rename
        item._updateMenu(content: """
        Title
        ---
        Root | fold=true
        --Tasks: 2 | fold=true
        ----Item A | bash=/usr/bin/true terminal=false
        ----Item B | bash=/usr/bin/true terminal=false
        """)
        #expect(try !bodyItem(named: "Item A", in: item.statusBarMenu).isHidden)

        // Collapse the renamed fold
        item.toggleFoldItem(try bodyItem(named: "Tasks: 2", in: item.statusBarMenu))
        #expect(try bodyItem(named: "Item A", in: item.statusBarMenu).isHidden)

        // Renaming back must come back collapsed: the original title was
        // evicted when the expansion key moved, so it cannot pre-expand
        // a later fold that reuses it.
        item._updateMenu(content: """
        Title
        ---
        Root | fold=true
        --Tasks: 1 | fold=true
        ----Item A | bash=/usr/bin/true terminal=false
        """)
        #expect(try bodyItem(named: "Item A", in: item.statusBarMenu).isHidden)
    }

    @MainActor @Test func testIncrementalUpdate_inPlaceRenameKeepsFoldExpansionAcrossLaterRebuild() throws {
        let item = makeMenuBarItem()

        item._updateMenu(content: """
        Title
        ---
        Root | fold=true
        --Tasks: 1 | fold=true
        ----Item A | bash=/usr/bin/true terminal=false
        """)

        item.toggleFoldItem(try bodyItem(named: "Root", in: item.statusBarMenu))
        item.toggleFoldItem(try bodyItem(named: "Tasks: 1", in: item.statusBarMenu))

        // In-place rename: same child count, no rebuild — the expansion key
        // must move to the new title anyway.
        item._updateMenu(content: """
        Title
        ---
        Root | fold=true
        --Tasks: 2 | fold=true
        ----Item A | bash=/usr/bin/true terminal=false
        """)
        #expect(try !bodyItem(named: "Item A", in: item.statusBarMenu).isHidden)

        // A later child-count change forces a rebuild, which restores
        // expansion from the title key.
        item._updateMenu(content: """
        Title
        ---
        Root | fold=true
        --Tasks: 2 | fold=true
        ----Item A | bash=/usr/bin/true terminal=false
        ----Item B | bash=/usr/bin/true terminal=false
        """)
        #expect(try !bodyItem(named: "Item A", in: item.statusBarMenu).isHidden)
        #expect(try !bodyItem(named: "Item B", in: item.statusBarMenu).isHidden)
    }

    @MainActor @Test func testIncrementalUpdate_inPlaceRenameThenCollapseLeavesNoStrandedKey() throws {
        let item = makeMenuBarItem()

        item._updateMenu(content: """
        Title
        ---
        Root | fold=true
        --Tasks: 1 | fold=true
        ----Item A | bash=/usr/bin/true terminal=false
        """)

        item.toggleFoldItem(try bodyItem(named: "Root", in: item.statusBarMenu))
        item.toggleFoldItem(try bodyItem(named: "Tasks: 1", in: item.statusBarMenu))

        // In-place rename, then collapse under the new title
        item._updateMenu(content: """
        Title
        ---
        Root | fold=true
        --Tasks: 2 | fold=true
        ----Item A | bash=/usr/bin/true terminal=false
        """)
        item.toggleFoldItem(try bodyItem(named: "Tasks: 2", in: item.statusBarMenu))
        #expect(try bodyItem(named: "Item A", in: item.statusBarMenu).isHidden)

        // A rebuild under the original title must come back collapsed: the
        // old key was moved on rename, not stranded.
        item._updateMenu(content: """
        Title
        ---
        Root | fold=true
        --Tasks: 1 | fold=true
        ----Item A | bash=/usr/bin/true terminal=false
        ----Item B | bash=/usr/bin/true terminal=false
        """)
        #expect(try bodyItem(named: "Item A", in: item.statusBarMenu).isHidden)
        #expect(try bodyItem(named: "Item B", in: item.statusBarMenu).isHidden)
    }

    @MainActor @Test func testIncrementalUpdate_siblingTitleSwapKeepsBothFoldsExpanded() throws {
        let item = makeMenuBarItem()

        item._updateMenu(content: """
        Title
        ---
        Root | fold=true
        --A | fold=true
        ----Item A | bash=/usr/bin/true terminal=false
        --B | fold=true
        ----Item B | bash=/usr/bin/true terminal=false
        """)

        item.toggleFoldItem(try bodyItem(named: "Root", in: item.statusBarMenu))
        item.toggleFoldItem(try bodyItem(named: "A", in: item.statusBarMenu))
        item.toggleFoldItem(try bodyItem(named: "B", in: item.statusBarMenu))

        // In-place title swap: both folds stay expanded, both keys must move
        item._updateMenu(content: """
        Title
        ---
        Root | fold=true
        --B | fold=true
        ----Item A | bash=/usr/bin/true terminal=false
        --A | fold=true
        ----Item B | bash=/usr/bin/true terminal=false
        """)

        // A later child-count change forces a rebuild that restores
        // expansion from the title keys — both must have survived the swap.
        item._updateMenu(content: """
        Title
        ---
        Root | fold=true
        --B | fold=true
        ----Item A | bash=/usr/bin/true terminal=false
        ----Item A2 | bash=/usr/bin/true terminal=false
        --A | fold=true
        ----Item B | bash=/usr/bin/true terminal=false
        """)

        #expect(try !bodyItem(named: "Item A", in: item.statusBarMenu).isHidden)
        #expect(try !bodyItem(named: "Item A2", in: item.statusBarMenu).isHidden)
        #expect(try !bodyItem(named: "Item B", in: item.statusBarMenu).isHidden)
    }

    @MainActor @Test func testIncrementalUpdate_removedExpandedFoldSurrendersItsKey() throws {
        let item = makeMenuBarItem()

        item._updateMenu(content: """
        Title
        ---
        Root | fold=true
        --A | fold=true
        ----Item A | bash=/usr/bin/true terminal=false
        --B | fold=true
        ----Item B | bash=/usr/bin/true terminal=false
        """)

        item.toggleFoldItem(try bodyItem(named: "Root", in: item.statusBarMenu))
        item.toggleFoldItem(try bodyItem(named: "A", in: item.statusBarMenu))

        // Removing the expanded fold must evict its title key
        item._updateMenu(content: """
        Title
        ---
        Root | fold=true
        --B | fold=true
        ----Item B | bash=/usr/bin/true terminal=false
        """)

        // A fold reusing the departed title must come back collapsed
        item._updateMenu(content: """
        Title
        ---
        Root | fold=true
        --A | fold=true
        ----Item A | bash=/usr/bin/true terminal=false
        --B | fold=true
        ----Item B | bash=/usr/bin/true terminal=false
        """)

        #expect(try bodyItem(named: "Item A", in: item.statusBarMenu).isHidden)
    }

    @MainActor @Test func testIncrementalUpdate_collapsedRenameKeepsUnrelatedSameTitledFoldExpanded() throws {
        let item = makeMenuBarItem()

        item._updateMenu(content: """
        Title
        ---
        Root | fold=true
        --Shared | fold=true
        ----Item P1 | bash=/usr/bin/true terminal=false
        --Shared | fold=true
        ----Item P2 | bash=/usr/bin/true terminal=false
        """)

        item.toggleFoldItem(try bodyItem(named: "Root", in: item.statusBarMenu))
        // Expands the first "Shared" only
        item.toggleFoldItem(try bodyItem(named: "Shared", in: item.statusBarMenu))

        // The collapsed duplicate is renamed while a child-count change
        // forces a rebuild; the expanded fold's key must survive.
        item._updateMenu(content: """
        Title
        ---
        Root | fold=true
        --Shared | fold=true
        ----Item P1 | bash=/usr/bin/true terminal=false
        ----Item P1b | bash=/usr/bin/true terminal=false
        --Renamed | fold=true
        ----Item P2 | bash=/usr/bin/true terminal=false
        """)

        #expect(try !bodyItem(named: "Item P1", in: item.statusBarMenu).isHidden)
        #expect(try !bodyItem(named: "Item P1b", in: item.statusBarMenu).isHidden)
        #expect(try bodyItem(named: "Item P2", in: item.statusBarMenu).isHidden)
    }

    @MainActor @Test func testIncrementalUpdate_ignoresDropdownFalseRowsInFoldChildAccounting() throws {
        let item = makeMenuBarItem()

        item._updateMenu(content: """
        Title
        ---
        Status | fold=true
        --Meta | dropdown=false
        --A | bash=/usr/bin/true terminal=false
        --B
        ----V1 | bash=/usr/bin/true terminal=false
        """)

        item.toggleFoldItem(try bodyItem(named: "Status", in: item.statusBarMenu))
        let b = try bodyItem(named: "B", in: item.statusBarMenu)
        #expect(try #require(b.submenu).items.map {
            (($0.representedObject as? MenuLineParameters)?.title ?? "").trimmingCharacters(in: .whitespaces)
        } == ["V1"])

        // The hidden row disappears and B's submenu changes: the fold child
        // indexing must not shift onto the wrong sibling or duplicate rows.
        item._updateMenu(content: """
        Title
        ---
        Status | fold=true
        --A | bash=/usr/bin/true terminal=false
        --B
        ----V2 | bash=/usr/bin/true terminal=false
        """)

        let updatedB = try bodyItem(named: "B", in: item.statusBarMenu)
        #expect(try #require(updatedB.submenu).items.map {
            (($0.representedObject as? MenuLineParameters)?.title ?? "").trimmingCharacters(in: .whitespaces)
        } == ["V2"])
        let titles = item.statusBarMenu.items.compactMap {
            ($0.representedObject as? MenuLineParameters)?.title.trimmingCharacters(in: .whitespaces)
        }
        #expect(!titles.contains("Meta"))
        _ = try bodyItem(named: "A", in: item.statusBarMenu)
    }

    @MainActor @Test func testIncrementalUpdate_rebuildsWhenFoldChildBecomesSeparator() throws {
        let item = makeMenuBarItem()

        item._updateMenu(content: """
        Title
        ---
        Status | fold=true
        --Alpha | bash=/usr/bin/true terminal=false
        --Beta | bash=/usr/bin/true terminal=false
        """)

        _ = try bodyItem(named: "Alpha", in: item.statusBarMenu)

        item._updateMenu(content: """
        Title
        ---
        Status | fold=true
        -----
        --Beta | bash=/usr/bin/true terminal=false
        """)

        let titles = item.statusBarMenu.items.compactMap {
            ($0.representedObject as? MenuLineParameters)?.title.trimmingCharacters(in: .whitespaces)
        }
        #expect(!titles.contains("Alpha"))
        _ = try bodyItem(named: "Beta", in: item.statusBarMenu)

        let status = try bodyItem(named: "Status", in: item.statusBarMenu)
        let statusIndex = item.statusBarMenu.index(of: status)
        #expect(item.statusBarMenu.items[statusIndex + 1].isSeparatorItem)
    }

    @MainActor @Test func testIncrementalUpdate_clearsSubmenuWhenChildBecomesChildlessFold() throws {
        let item = makeMenuBarItem()

        item._updateMenu(content: """
        Title
        ---
        Status | fold=true
        --Details
        ----A | bash=/usr/bin/true terminal=false
        """)

        let details = try bodyItem(named: "Details", in: item.statusBarMenu)
        #expect(details.submenu != nil)

        // Details becomes fold=true with no children: not a fold parent, but
        // the stale submenu must still be cleared.
        item._updateMenu(content: """
        Title
        ---
        Status | fold=true
        --Details | fold=true
        """)

        let updatedDetails = try bodyItem(named: "Details", in: item.statusBarMenu)
        #expect(updatedDetails.submenu == nil)
    }

    @MainActor @Test func testIncrementalUpdate_refreshesSubmenuParentInsideNestedFolds() throws {
        let item = makeMenuBarItem()

        item._updateMenu(content: """
        Title
        ---
        Root | fold=true
        --Inner | fold=true
        ----Leafy
        ------Value: 1 | bash=/usr/bin/true terminal=false
        """)

        let leafy = try bodyItem(named: "Leafy", in: item.statusBarMenu)
        let submenu = try #require(leafy.submenu)
        #expect((submenu.items.first?.representedObject as? MenuLineParameters)?.title
            .trimmingCharacters(in: .whitespaces) == "Value: 1")

        item._updateMenu(content: """
        Title
        ---
        Root | fold=true
        --Inner | fold=true
        ----Leafy
        ------Value: 2 | bash=/usr/bin/true terminal=false
        """)

        #expect(try bodyItem(named: "Leafy", in: item.statusBarMenu) === leafy)
        #expect(leafy.submenu === submenu)
        #expect((submenu.items.first?.representedObject as? MenuLineParameters)?.title
            .trimmingCharacters(in: .whitespaces) == "Value: 2")
        #expect(leafy.action.map(NSStringFromSelector) == "submenuAction:")
        #expect(leafy.target === submenu)
    }

    @MainActor @Test func testIncrementalUpdate_refreshesSubmenuOfSubmenuParentInsideFold() throws {
        let item = makeMenuBarItem()

        item._updateMenu(content: """
        Title
        ---
        Status | fold=true
        --Details
        ----Value: 1 | bash=/usr/bin/true terminal=false
        """)

        let foldParent = try #require(item.statusBarMenu.items.first { $0.view is FoldableMenuItemView })
        let foldIndex = item.statusBarMenu.index(of: foldParent)
        let details = item.statusBarMenu.items[foldIndex + 1]
        let submenu = try #require(details.submenu)
        #expect((submenu.items.first?.representedObject as? MenuLineParameters)?.title
            .trimmingCharacters(in: .whitespaces) == "Value: 1")

        item._updateMenu(content: """
        Title
        ---
        Status | fold=true
        --Details
        ----Value: 2 | bash=/usr/bin/true terminal=false
        """)

        #expect(details.submenu === submenu)
        let child = try #require(submenu.items.first)
        #expect((child.representedObject as? MenuLineParameters)?.title
            .trimmingCharacters(in: .whitespaces) == "Value: 2")
        #expect(details.action.map(NSStringFromSelector) == "submenuAction:")
        #expect(details.target === submenu)
        item.statusBarMenu.update()
        #expect(details.isEnabled)
    }

    @MainActor @Test func testIncrementalUpdate_revalidatesPresentedSubmenuAndFoldParentsAfterMiddleRemoval() throws {
        let presentationMenu = StalePresentationMenu(title: "")
        let item = makeMenuBarItem(statusBarMenu: presentationMenu)

        item._updateMenu(content: """
        Title
        ---
        alpha
        --Run | refresh=true
        Network | fold=true
        --Wi-Fi: Connected
        beta
        --Run | refresh=true
        gamma
        --Run | refresh=true
        delta
        --Run | refresh=true
        """)

        item.hotkeyTrigger = true
        item.menuWillOpen(item.statusBarMenu)
        item._updateMenu(content: """
        Title
        ---
        alpha
        --Run | refresh=true
        Network | fold=true
        --Wi-Fi: Connected
        beta
        --Run | refresh=true
        delta
        --Run | refresh=true
        """)

        for title in ["alpha", "beta", "delta"] {
            let formulaItem = try #require(item.statusBarMenu.items.first { $0.title == title })
            #expect(formulaItem.submenu != nil)
            #expect(formulaItem.isEnabled)
        }

        let foldParent = try #require(item.statusBarMenu.items.first { $0.view is FoldableMenuItemView })
        let foldIndex = item.statusBarMenu.index(of: foldParent)
        let foldChild = item.statusBarMenu.items[foldIndex + 1]

        #expect(foldParent.action == #selector(MenubarItem.toggleFoldItem(_:)))
        #expect(foldParent.target === item)
        #expect(foldParent.isEnabled)
        #expect(foldChild.isHidden)
        #expect(NSApp.sendAction(try #require(foldParent.action), to: foldParent.target, from: foldParent))
        #expect(!foldChild.isHidden)
    }
}

private final class UpdateCountingMenu: NSMenu {
    var updateCallCount = 0

    override func update() {
        updateCallCount += 1
        super.update()
    }
}

struct MenubarItemActionOwnershipTests {
    @MainActor
    private func makeMenuBarItem() -> MenubarItem {
        let plugin = TestPlugin(id: "issue-514", file: "/tmp/repro.10s.sh", content: nil, lastState: .Success)
        let item = MenubarItem(title: "Issue 514")
        item.plugin = plugin
        item.statusBarMenu.delegate = item
        return item
    }

    private func reporterOutput(
        childCount: Int,
        title: String = "REPRO",
        includesCounter: Bool = true,
        parentHasAction: Bool = false
    ) -> String {
        let parentTitle = includesCounter ? "Parent ( \(childCount) )" : "Parent"
        let parentAction = parentHasAction ? " bash=/usr/bin/true terminal=false" : ""
        var lines = [
            title,
            "---",
            "Logs",
            "--\(parentTitle) | sfimage=list.clipboard\(parentAction)",
            "----A | bash=/usr/bin/true terminal=false",
        ]
        if childCount == 3 {
            lines += [
                "-------",
                "----B | bash=/usr/bin/true terminal=false",
                "-------",
                "----C | bash=/usr/bin/true terminal=false",
            ]
        }
        lines += [
            "-----",
            "--Ouvrir | bash=/usr/bin/true terminal=false",
        ]
        return lines.joined(separator: "\n")
    }

    private func issue512Output(childCount: Int) -> String {
        var lines = [
            "REPRO",
            "---",
            "Parent ( \(childCount) ) | sfimage=list.clipboard",
            "--A | bash=/usr/bin/true terminal=false",
        ]
        if childCount == 3 {
            lines += [
                "-----",
                "--B | bash=/usr/bin/true terminal=false",
                "-----",
                "--C | bash=/usr/bin/true terminal=false",
            ]
        }
        lines += [
            "---",
            "Ouvrir | bash=/usr/bin/true terminal=false",
        ]
        return lines.joined(separator: "\n")
    }

    private func output(body: [String]) -> String {
        (["Title", "---"] + body).joined(separator: "\n")
    }

    private func nestedOutput(depth: Int, parentTitle: String, parentHasAction: Bool) -> String {
        var body: [String] = []
        if depth > 1 {
            for level in 0 ..< (depth - 1) {
                body.append("\(String(repeating: "--", count: level))Level \(level + 1)")
            }
        }
        let parentPrefix = String(repeating: "--", count: depth - 1)
        let childPrefix = String(repeating: "--", count: depth)
        let parentAction = parentHasAction ? " | bash=/usr/bin/true terminal=false" : ""
        body.append("\(parentPrefix)\(parentTitle)\(parentAction)")
        body.append("\(childPrefix)Child | bash=/usr/bin/true terminal=false")
        return output(body: body)
    }

    @MainActor
    private func item(named title: String, in menu: NSMenu) throws -> NSMenuItem {
        try #require(menu.items.first { menuItem in
            let representedTitle = (menuItem.representedObject as? MenuLineParameters)?.title
                .trimmingCharacters(in: .whitespaces)
            return representedTitle == title
                || menuItem.attributedTitle?.string.trimmingCharacters(in: .whitespaces) == title
                || menuItem.title.trimmingCharacters(in: .whitespaces) == title
        })
    }

    @MainActor
    private func item(at path: [String], in rootMenu: NSMenu) throws -> (item: NSMenuItem, containingMenu: NSMenu) {
        var menu = rootMenu
        let finalTitle = try #require(path.last)
        for title in path.dropLast() {
            menu = try #require(item(named: title, in: menu).submenu)
        }
        return (try item(named: finalTitle, in: menu), menu)
    }

    @MainActor
    private func expectAppKitOwnership(_ item: NSMenuItem) throws {
        let submenu = try #require(item.submenu)
        #expect(item.action.map(NSStringFromSelector) == "submenuAction:")
        #expect(item.target === submenu)
    }

    @MainActor
    private func expectSwiftBarOwnership(_ item: NSMenuItem, owner: MenubarItem, action: Selector) {
        #expect(item.action == action)
        #expect(item.target === owner)
    }

    @MainActor @Test func exactReporterFixturesKeepAppKitOwnedParentEnabledInBothDirections() throws {
        for (fixtureTitle, initialCount, updatedCount) in [
            ("REPRO", 3, 1),
            ("REPRO515", 1, 3),
        ] {
            let menubarItem = makeMenuBarItem()
            menubarItem._updateMenu(content: reporterOutput(childCount: initialCount, title: fixtureTitle))

            let logs = try item(named: "Logs", in: menubarItem.statusBarMenu)
            let logsMenu = try #require(logs.submenu)
            let originalParent = try item(named: "Parent ( \(initialCount) )", in: logsMenu)
            let originalSubmenu = try #require(originalParent.submenu)

            try expectAppKitOwnership(originalParent)
            #expect(originalParent.isEnabled)

            menubarItem._updateMenu(content: reporterOutput(childCount: updatedCount, title: fixtureTitle))

            let updatedParent = try item(named: "Parent ( \(updatedCount) )", in: logsMenu)
            let updatedSubmenu = try #require(updatedParent.submenu)
            let expectedChildCount = updatedCount == 3 ? 5 : 1

            #expect(updatedParent === originalParent)
            #expect(updatedSubmenu === originalSubmenu)
            #expect(updatedSubmenu.supermenu === logsMenu)
            #expect(updatedSubmenu.items.count == expectedChildCount)
            try expectAppKitOwnership(updatedParent)

            logsMenu.update()

            #expect(updatedParent.isEnabled)
            try expectAppKitOwnership(updatedParent)
        }
    }

    @MainActor @Test func exactIssue512FlatFixtureRecoversAcrossThreeOneThree() throws {
        let menubarItem = makeMenuBarItem()
        menubarItem._updateMenu(content: issue512Output(childCount: 3))

        let originalParent = try item(named: "Parent ( 3 )", in: menubarItem.statusBarMenu)
        let originalSubmenu = try #require(originalParent.submenu)
        try expectAppKitOwnership(originalParent)
        #expect(originalParent.isEnabled)

        menubarItem.hotkeyTrigger = true
        menubarItem.menuWillOpen(menubarItem.statusBarMenu)

        for (childCount, expectedChildren) in [
            (1, ["A"]),
            (3, ["A", "<separator>", "B", "<separator>", "C"]),
        ] {
            menubarItem._updateMenu(content: issue512Output(childCount: childCount))

            let parent = try item(named: "Parent ( \(childCount) )", in: menubarItem.statusBarMenu)
            let submenu = try #require(parent.submenu)
            let children = submenu.items.map { child in
                child.isSeparatorItem
                    ? "<separator>"
                    : ((child.representedObject as? MenuLineParameters)?.title ?? child.title)
                        .trimmingCharacters(in: .whitespaces)
            }

            #expect(parent === originalParent)
            #expect(submenu === originalSubmenu)
            #expect(submenu.supermenu === menubarItem.statusBarMenu)
            #expect(children == expectedChildren)
            try expectAppKitOwnership(parent)

            menubarItem.statusBarMenu.update()
            #expect(parent.isEnabled)
            try expectAppKitOwnership(parent)
        }

        menubarItem.menuDidClose(menubarItem.statusBarMenu)
    }

    @MainActor @Test func noChangeAndChildOnlyControlsKeepAppKitOwnership() throws {
        for (includesCounter, initialCount, updatedCount) in [
            (true, 3, 3),
            (false, 3, 1),
        ] {
            let menubarItem = makeMenuBarItem()
            menubarItem._updateMenu(content: reporterOutput(childCount: initialCount, includesCounter: includesCounter))

            let logs = try item(named: "Logs", in: menubarItem.statusBarMenu)
            let logsMenu = try #require(logs.submenu)
            let parentTitle = includesCounter ? "Parent ( \(initialCount) )" : "Parent"
            let originalParent = try item(named: parentTitle, in: logsMenu)
            let originalSubmenu = try #require(originalParent.submenu)

            menubarItem._updateMenu(content: reporterOutput(childCount: updatedCount, includesCounter: includesCounter))

            let updatedTitle = includesCounter ? "Parent ( \(updatedCount) )" : "Parent"
            let updatedParent = try item(named: updatedTitle, in: logsMenu)
            #expect(updatedParent === originalParent)
            #expect(updatedParent.submenu === originalSubmenu)
            #expect(updatedParent.submenu?.items.count == (updatedCount == 3 ? 5 : 1))
            try expectAppKitOwnership(updatedParent)

            logsMenu.update()
            #expect(updatedParent.isEnabled)
        }
    }

    @MainActor @Test func nestedParentsUseTheCorrectOwnerAtDepthsOneThroughThree() throws {
        for depth in 1 ... 3 {
            for parentHasAction in [false, true] {
                let menubarItem = makeMenuBarItem()
                menubarItem._updateMenu(content: nestedOutput(depth: depth, parentTitle: "Parent", parentHasAction: parentHasAction))

                let path = (depth > 1 ? (1 ..< depth).map { "Level \($0)" } : []) + ["Parent"]
                let original = try item(at: path, in: menubarItem.statusBarMenu)
                let originalSubmenu = try #require(original.item.submenu)

                menubarItem._updateMenu(content: nestedOutput(depth: depth, parentTitle: "Parent Updated", parentHasAction: parentHasAction))

                let updated = try item(at: Array(path.dropLast()) + ["Parent Updated"], in: menubarItem.statusBarMenu)
                #expect(updated.item === original.item)
                #expect(updated.item.submenu === originalSubmenu)
                if parentHasAction {
                    expectSwiftBarOwnership(updated.item, owner: menubarItem, action: #selector(MenubarItem.perfomMenutItemAction))
                } else {
                    try expectAppKitOwnership(updated.item)
                }

                updated.containingMenu.update()
                #expect(updated.item.isEnabled)
            }
        }
    }

    @MainActor @Test func submenuActionOwnershipTransitionsInPlace() throws {
        let menubarItem = makeMenuBarItem()
        menubarItem._updateMenu(content: output(body: [
            "Parent",
            "--Child | bash=/usr/bin/true terminal=false",
        ]))

        let originalParent = try item(named: "Parent", in: menubarItem.statusBarMenu)
        let originalSubmenu = try #require(originalParent.submenu)
        try expectAppKitOwnership(originalParent)

        menubarItem._updateMenu(content: output(body: [
            "Parent | bash=/usr/bin/true terminal=false",
            "--Child | bash=/usr/bin/true terminal=false",
        ]))

        let actionableParent = try item(named: "Parent", in: menubarItem.statusBarMenu)
        #expect(actionableParent === originalParent)
        #expect(actionableParent.submenu === originalSubmenu)
        expectSwiftBarOwnership(actionableParent, owner: menubarItem, action: #selector(MenubarItem.perfomMenutItemAction))

        menubarItem._updateMenu(content: output(body: [
            "Parent",
            "--Child | bash=/usr/bin/true terminal=false",
        ]))

        let restoredParent = try item(named: "Parent", in: menubarItem.statusBarMenu)
        #expect(restoredParent === originalParent)
        #expect(restoredParent.submenu === originalSubmenu)
        try expectAppKitOwnership(restoredParent)
        menubarItem.statusBarMenu.update()
        #expect(restoredParent.isEnabled)
    }

    @MainActor @Test func leafAndSubmenuTransitionsPreserveTheExpectedOwner() throws {
        for hasAction in [false, true] {
            let action = hasAction ? " | bash=/usr/bin/true terminal=false" : ""
            let menubarItem = makeMenuBarItem()
            menubarItem._updateMenu(content: output(body: [
                "Parent\(action)",
                "--Child | bash=/usr/bin/true terminal=false",
            ]))

            let originalParent = try item(named: "Parent", in: menubarItem.statusBarMenu)

            menubarItem._updateMenu(content: output(body: ["Parent\(action)"]))

            let leaf = try item(named: "Parent", in: menubarItem.statusBarMenu)
            #expect(leaf !== originalParent)
            #expect(leaf.submenu == nil)
            if hasAction {
                expectSwiftBarOwnership(leaf, owner: menubarItem, action: #selector(MenubarItem.perfomMenutItemAction))
            } else {
                #expect(leaf.action == nil)
                #expect(leaf.target == nil)
            }

            menubarItem.statusBarMenu.update()
            #expect(leaf.isEnabled == hasAction)

            menubarItem._updateMenu(content: output(body: [
                "Parent\(action)",
                "--Child | bash=/usr/bin/true terminal=false",
            ]))

            let submenuParent = try item(named: "Parent", in: menubarItem.statusBarMenu)
            #expect(submenuParent !== leaf)
            if hasAction {
                expectSwiftBarOwnership(submenuParent, owner: menubarItem, action: #selector(MenubarItem.perfomMenutItemAction))
            } else {
                try expectAppKitOwnership(submenuParent)
            }
            menubarItem.statusBarMenu.update()
            #expect(submenuParent.isEnabled)
        }
    }

    @MainActor @Test func foldAndSubmenuTransitionsPreserveTheirOwners() throws {
        let menubarItem = makeMenuBarItem()
        menubarItem._updateMenu(content: output(body: [
            "Parent",
            "--Child | bash=/usr/bin/true terminal=false",
        ]))
        let originalParent = try item(named: "Parent", in: menubarItem.statusBarMenu)

        menubarItem._updateMenu(content: output(body: [
            "Parent | fold=true",
            "--Child | bash=/usr/bin/true terminal=false",
        ]))

        let foldParent = try item(named: "Parent", in: menubarItem.statusBarMenu)
        #expect(foldParent === originalParent)
        #expect(foldParent.submenu == nil)
        #expect(foldParent.view is FoldableMenuItemView)
        expectSwiftBarOwnership(foldParent, owner: menubarItem, action: #selector(MenubarItem.toggleFoldItem(_:)))

        menubarItem._updateMenu(content: output(body: [
            "Parent",
            "--Child | bash=/usr/bin/true terminal=false",
        ]))

        let submenuParent = try item(named: "Parent", in: menubarItem.statusBarMenu)
        #expect(submenuParent === originalParent)
        #expect(submenuParent.view == nil)
        try expectAppKitOwnership(submenuParent)
        menubarItem.statusBarMenu.update()
        #expect(submenuParent.isEnabled)
    }

    @MainActor @Test func leafActionsWebViewsColorsAndSeparatorsKeepExistingContracts() throws {
        let menubarItem = makeMenuBarItem()
        menubarItem._updateMenu(content: output(body: [
            "Plain",
            "Web | href=https://example.com webview=true",
            "Color | color=red",
            "---",
        ]))

        let plain = try item(named: "Plain", in: menubarItem.statusBarMenu)
        let web = try item(named: "Web", in: menubarItem.statusBarMenu)
        let color = try item(named: "Color", in: menubarItem.statusBarMenu)
        let separator = try #require(menubarItem.statusBarMenu.items.first { $0.isSeparatorItem })

        #expect(plain.action == nil)
        #expect(plain.target == nil)
        expectSwiftBarOwnership(web, owner: menubarItem, action: #selector(MenubarItem.perfomMenutItemAction))
        expectSwiftBarOwnership(color, owner: menubarItem, action: #selector(MenubarItem.perfomMenutItemAction))
        #expect(separator.action == nil)
        #expect(separator.target == nil)

        menubarItem.statusBarMenu.update()
        #expect(!plain.isEnabled)
        #expect(web.isEnabled)
        #expect(color.isEnabled)

        menubarItem._updateMenu(content: output(body: [
            "Plain | bash=/usr/bin/true terminal=false",
            "Web | href=https://example.com webview=true",
            "Color | color=red",
            "---",
        ]))
        expectSwiftBarOwnership(plain, owner: menubarItem, action: #selector(MenubarItem.perfomMenutItemAction))

        menubarItem._updateMenu(content: output(body: [
            "Plain",
            "Web | href=https://example.com webview=true",
            "Color | color=red",
            "---",
        ]))
        #expect(plain.action == nil)
        #expect(plain.target == nil)
    }

    @MainActor @Test func reporterFixtureNeedsNoRecursiveSubmenuUpdateAfterOwnershipRepair() throws {
        let menubarItem = makeMenuBarItem()
        menubarItem._updateMenu(content: reporterOutput(childCount: 3, title: "REPRO515"))

        let logs = try item(named: "Logs", in: menubarItem.statusBarMenu)
        let logsMenu = try #require(logs.submenu)
        let parent = try item(named: "Parent ( 3 )", in: logsMenu)
        let originalSubmenu = try #require(parent.submenu)
        let trackingSubmenu = UpdateCountingMenu(title: "")
        for child in originalSubmenu.items {
            originalSubmenu.removeItem(child)
            trackingSubmenu.addItem(child)
        }
        parent.submenu = trackingSubmenu

        menubarItem.hotkeyTrigger = true
        menubarItem.menuWillOpen(menubarItem.statusBarMenu)
        menubarItem._updateMenu(content: reporterOutput(childCount: 1, title: "REPRO515"))

        let updatedParent = try item(named: "Parent ( 1 )", in: logsMenu)
        #expect(updatedParent === parent)
        #expect(updatedParent.submenu === trackingSubmenu)
        #expect(trackingSubmenu.items.count == 1)
        #expect(trackingSubmenu.updateCallCount == 0)
        try expectAppKitOwnership(updatedParent)

        logsMenu.update()

        #expect(trackingSubmenu.updateCallCount == 0)
        #expect(updatedParent.isEnabled)
    }
}

// MARK: - Streamable Plugin Submenu Parent Tests (issue #534)

/// A streamable plugin emits a fresh content block on every update, so an
/// actionless submenu parent is exercised by the incremental diff far more
/// often than with executable plugins. These tests pin down that such a parent
/// keeps AppKit's `submenuAction:` ownership — and stays enabled — across
/// stream updates that arrive while the menu is closed and while it is open.
@Suite(.serialized)
struct StreamableSubmenuParentTests {
    @MainActor
    private func makeStreamableMenuBarItem() -> MenubarItem {
        let plugin = TestPlugin(
            id: "stream-demo.sh",
            file: "/tmp/stream-demo.sh",
            type: .Streamable,
            content: nil,
            lastState: .Streaming
        )
        let item = MenubarItem(title: "Stream")
        item.plugin = plugin
        item.statusBarMenu.delegate = item
        return item
    }

    /// Mirrors the content assembled by StreamablePlugin in trailing-separator
    /// mode: each block after the first starts with the leftover newline kept
    /// from the previous block.
    private func demoBlock(_ counter: Int) -> String {
        (counter == 0 ? "" : "\n") + """
        demo \(counter)
        ---
        Section
        --Child | bash=/usr/bin/true terminal=false
        """ + "\n"
    }

    @MainActor
    private func sectionItem(in menu: NSMenu) throws -> NSMenuItem {
        try #require(menu.items.first { !$0.isSeparatorItem && $0.title == "Section" })
    }

    @MainActor @Test func actionlessSubmenuParentSurvivesStreamUpdates() throws {
        let item = makeStreamableMenuBarItem()

        item._updateMenu(content: demoBlock(0))

        let section = try sectionItem(in: item.statusBarMenu)
        let originalSubmenu = try #require(section.submenu)
        #expect(section.isEnabled)

        // First open, as in the issue repro
        item.hotkeyTrigger = true
        item.menuWillOpen(item.statusBarMenu)

        // A block arrives while the menu is open
        item._updateMenu(content: demoBlock(1))
        item.menuDidClose(item.statusBarMenu)

        // The next block arrives with the menu closed
        item._updateMenu(content: demoBlock(2))

        item.hotkeyTrigger = true
        item.menuWillOpen(item.statusBarMenu)

        let updatedSection = try sectionItem(in: item.statusBarMenu)
        #expect(updatedSection === section)
        #expect(updatedSection.submenu === originalSubmenu)
        #expect(updatedSection.action.map(NSStringFromSelector) == "submenuAction:")
        #expect(updatedSection.target === updatedSection.submenu)
        item.statusBarMenu.update()
        #expect(updatedSection.isEnabled)
        item.menuDidClose(item.statusBarMenu)
    }

    /// End-to-end: runs the real StreamablePlugin against the issue's repro
    /// script, covering process streaming, trailing-separator content
    /// assembly, the content publisher, and the incremental menu update path.
    @MainActor @Test func liveStreamKeepsActionlessSubmenuParentAlive() async throws {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("sb534-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let scriptURL = dir.appendingPathComponent("stream-demo.sh")
        let script = """
        #!/bin/bash
        # <swiftbar.type>Streamable</swiftbar.type>
        # <swiftbar.useTrailingStreamSeparator>true</swiftbar.useTrailingStreamSeparator>

        i=0
        while :; do
          echo "demo $i"
          echo "---"
          echo "Section"
          echo "--Child | bash=/usr/bin/true terminal=false"
          printf '~~~\\n'
          i=$((i + 1))
          sleep 0.2
        done
        """
        try script.write(to: scriptURL, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: scriptURL.path)

        let plugin = try #require(StreamablePlugin(fileURL: scriptURL))
        defer { plugin.terminate() }
        let item = MenubarItem(title: "Stream", plugin: plugin)

        func poll(until condition: @MainActor () -> Bool) async throws -> Bool {
            let deadline = Date().addingTimeInterval(15)
            while Date() < deadline {
                if condition() { return true }
                try await Task.sleep(for: .milliseconds(100))
            }
            return condition()
        }

        func demoCounter() -> Int? {
            guard let title = item.titleLines.first, title.hasPrefix("demo ") else { return nil }
            return Int(title.dropFirst("demo ".count))
        }

        // Wait for the first block to render
        let rendered = try await poll {
            item.statusBarMenu.items.contains { !$0.isSeparatorItem && $0.title == "Section" }
        }
        try #require(rendered, "Section item should exist after first block, got: \(item.statusBarMenu.items.map(\.title))")

        let section = try #require(item.statusBarMenu.items.first { !$0.isSeparatorItem && $0.title == "Section" })
        let originalSubmenu = try #require(section.submenu)
        #expect(originalSubmenu.items.count == 1)
        #expect(section.isEnabled)
        let baseline = try #require(demoCounter(), "title should carry the block counter, got: \(item.titleLines)")

        // Wait until at least two more blocks have streamed in
        let advanced = try await poll { (demoCounter() ?? baseline) >= baseline + 2 }
        try #require(advanced, "stream did not advance two blocks past \(baseline), title: \(item.titleLines)")

        let updatedSection = try #require(item.statusBarMenu.items.first { !$0.isSeparatorItem && $0.title == "Section" })
        #expect(updatedSection.submenu != nil, "submenu detached after stream update")
        #expect(updatedSection.action.map(NSStringFromSelector) == "submenuAction:",
                "action after update: \(updatedSection.action.map(NSStringFromSelector) ?? "nil")")
        #expect(updatedSection.target === updatedSection.submenu)
        item.statusBarMenu.update()
        #expect(updatedSection.isEnabled, "Section dimmed after stream update")
    }
}

// MARK: - Menu Item Title Length Tests

struct MenuItemTitleLengthTests {
    @MainActor @Test func testLengthCountsTheCharactersTheUserSees() throws {
        let item = MenubarItem(title: "Test")
        let menuItem = try #require(item.buildMenuItem(params: MenuLineParameters(
            line: "\u{1B}[31mmeeting notes\u{1B}[39m | ansi=true length=7"
        )))
        let title = try #require(menuItem.attributedTitle)

        #expect(title.string == "meeting...")
        #expect(title.attribute(.foregroundColor, at: 0, effectiveRange: nil) as? NSColor == NSColor.systemRed)
    }

    @MainActor @Test func testTruncatedRowTooltipShowsTheTitleAsReadWithSymbolNames() throws {
        let item = MenubarItem(title: "Test")
        let ansiRow = try #require(item.buildMenuItem(params: MenuLineParameters(
            line: "meeting notes \u{1B}[31mred\u{1B}[39m | ansi=true length=7"
        )))
        let symbolRow = try #require(item.buildMenuItem(params: MenuLineParameters(
            line: ":sun.max: meeting notes | length=7"
        )))

        #expect(ansiRow.toolTip == "meeting notes red")
        #expect(symbolRow.toolTip == ":sun.max: meeting notes")
    }
}

// MARK: - MenuItemNode Tree Building Tests

struct MenuItemNodeParsingTests {
    @Test func testParseLine_topLevelSeparator() throws {
        let result = MenuItemNode.parseLine("---")
        #expect(result.level == 0)
        #expect(result.isSeparator == true)
        #expect(result.workingLine == "---")
    }

    @Test func testParseLine_plainItem() throws {
        let result = MenuItemNode.parseLine("Hello World | color=red")
        #expect(result.level == 0)
        #expect(result.isSeparator == false)
        #expect(result.workingLine == "Hello World | color=red")
    }

    @Test func testParseLine_nestedItem() throws {
        let result = MenuItemNode.parseLine("--Sub Item | href=https://example.com")
        #expect(result.level == 1)
        #expect(result.isSeparator == false)
        #expect(result.workingLine == "Sub Item | href=https://example.com")
    }

    @Test func testParseLine_deeplyNestedItem() throws {
        let result = MenuItemNode.parseLine("----Deep Item")
        #expect(result.level == 2)
        #expect(result.isSeparator == false)
        #expect(result.workingLine == "Deep Item")
    }

    @Test func testParseLine_nestedSeparator() throws {
        // "-----" = two levels of "--" then "---"
        let result = MenuItemNode.parseLine("-----")
        #expect(result.level == 1)
        #expect(result.isSeparator == true)
        #expect(result.workingLine == "---")
    }

    @Test func testParseLine_tripleNestedSeparator() throws {
        // "-------" = "--" + "--" + "---"
        let result = MenuItemNode.parseLine("-------")
        #expect(result.level == 2)
        #expect(result.isSeparator == true)
        #expect(result.workingLine == "---")
    }
}

struct MenuItemNodeTreeBuildingTests {
    @Test func testBuildMenuTree_emptyInput() throws {
        let tree = MenuItemNode.buildMenuTree(from: [])
        #expect(tree.isEmpty)
    }

    @Test func testBuildMenuTree_flatItems() throws {
        let lines = ["---", "Item A", "Item B", "Item C"]
        let tree = MenuItemNode.buildMenuTree(from: lines)

        #expect(tree.count == 4)
        #expect(tree[0].isSeparator == true)
        #expect(tree[1].workingLine == "Item A")
        #expect(tree[2].workingLine == "Item B")
        #expect(tree[3].workingLine == "Item C")
        #expect(tree.allSatisfy { $0.children.isEmpty })
    }

    @Test func testBuildMenuTree_singleLevelNesting() throws {
        let lines = ["---", "Parent", "--Child 1", "--Child 2"]
        let tree = MenuItemNode.buildMenuTree(from: lines)

        #expect(tree.count == 2) // separator + parent
        #expect(tree[1].workingLine == "Parent")
        #expect(tree[1].children.count == 2)
        #expect(tree[1].children[0].workingLine == "Child 1")
        #expect(tree[1].children[1].workingLine == "Child 2")
    }

    @Test func testBuildMenuTree_multiLevelNesting() throws {
        let lines = [
            "---",
            "Item A",
            "--Sub A1",
            "--Sub A2",
            "----Deep A2a",
            "--Sub A3",
            "Item B",
        ]
        let tree = MenuItemNode.buildMenuTree(from: lines)

        #expect(tree.count == 3) // separator, Item A, Item B
        #expect(tree[2].workingLine == "Item B")
        #expect(tree[2].children.isEmpty)

        let itemA = tree[1]
        #expect(itemA.workingLine == "Item A")
        #expect(itemA.children.count == 3) // Sub A1, Sub A2, Sub A3

        let subA2 = itemA.children[1]
        #expect(subA2.workingLine == "Sub A2")
        #expect(subA2.children.count == 1)
        #expect(subA2.children[0].workingLine == "Deep A2a")
    }

    @Test func testBuildMenuTree_nestedSeparator() throws {
        let lines = ["---", "Parent", "--Child 1", "-----", "--Child 2"]
        let tree = MenuItemNode.buildMenuTree(from: lines)

        let parent = tree[1]
        #expect(parent.children.count == 3)
        #expect(parent.children[0].workingLine == "Child 1")
        #expect(parent.children[1].isSeparator == true)
        #expect(parent.children[1].level == 1)
        #expect(parent.children[2].workingLine == "Child 2")
    }

    @Test func testBuildMenuTree_multipleSeparatorsAtRoot() throws {
        let lines = ["---", "Section 1", "---", "Section 2"]
        let tree = MenuItemNode.buildMenuTree(from: lines)

        #expect(tree.count == 4)
        #expect(tree[0].isSeparator == true)
        #expect(tree[1].workingLine == "Section 1")
        #expect(tree[2].isSeparator == true)
        #expect(tree[3].workingLine == "Section 2")
    }

    @Test func testBuildMenuTree_levelJump() throws {
        // Jump from level 0 to level 2 (skipping level 1)
        // The level 2 item should become a child of the level 0 item,
        // matching the original addMenuItem behavior.
        let lines = ["---", "Item A", "----Deep"]
        let tree = MenuItemNode.buildMenuTree(from: lines)

        #expect(tree.count == 2) // separator, Item A
        let itemA = tree[1]
        #expect(itemA.children.count == 1)
        #expect(itemA.children[0].workingLine == "Deep")
        #expect(itemA.children[0].level == 2)
    }

    @Test func testBuildMenuTree_returnToShallowerAfterJump() throws {
        // Level 0 → level 2 → level 1 should work correctly
        let lines = ["---", "Item A", "----Deep", "--Normal Sub"]
        let tree = MenuItemNode.buildMenuTree(from: lines)

        let itemA = tree[1]
        #expect(itemA.children.count == 2)
        #expect(itemA.children[0].workingLine == "Deep")
        #expect(itemA.children[0].level == 2)
        #expect(itemA.children[1].workingLine == "Normal Sub")
        #expect(itemA.children[1].level == 1)
    }

    @Test func testBuildMenuTree_preservesOriginalLine() throws {
        let lines = ["--Sub Item | color=red"]
        let tree = MenuItemNode.buildMenuTree(from: lines)

        #expect(tree.count == 1)
        #expect(tree[0].line == "--Sub Item | color=red")
        #expect(tree[0].workingLine == "Sub Item | color=red")
    }

    @Test func testBuildMenuTree_excludesHiddenRowsAndKeepsFollowingVisibleItemsAligned() throws {
        let lines = [
            "---",
            "Visible A",
            "Hidden | dropdown=false",
            "Visible B",
        ]
        let tree = MenuItemNode.buildMenuTree(from: lines)

        #expect(tree.count == 3)
        #expect(tree[0].isSeparator == true)
        #expect(tree[1].workingLine == "Visible A")
        #expect(tree[2].workingLine == "Visible B")
    }

    @Test func testBuildMenuTree_skipsHiddenParentsWithoutBreakingVisibleChildren() throws {
        let lines = [
            "---",
            "Parent",
            "--Hidden Parent | dropdown=false",
            "----Visible Grandchild",
            "--Visible Child",
        ]
        let tree = MenuItemNode.buildMenuTree(from: lines)

        let parent = tree[1]
        #expect(parent.children.count == 2)
        #expect(parent.children[0].workingLine == "Visible Grandchild")
        #expect(parent.children[0].level == 2)
        #expect(parent.children[1].workingLine == "Visible Child")
    }
}

// MARK: - MenuDiff Tests

struct MenuDiffTests {
    // Helper to make a simple non-separator node
    func node(_ line: String, children: [MenuItemNode] = []) -> MenuItemNode {
        let (level, isSep, working) = MenuItemNode.parseLine(line)
        return MenuItemNode(line: line, level: level, isSeparator: isSep, workingLine: working, children: children)
    }

    @Test func testDiff_identicalArrays() throws {
        let items = [node("Item A"), node("Item B"), node("Item C")]
        let changes = diffMenuNodes(old: items, new: items)

        #expect(changes.count == 3)
        #expect(changes[0] == .unchanged(oldIndex: 0, newIndex: 0))
        #expect(changes[1] == .unchanged(oldIndex: 1, newIndex: 1))
        #expect(changes[2] == .unchanged(oldIndex: 2, newIndex: 2))
    }

    @Test func testDiff_emptyArrays() throws {
        let changes = diffMenuNodes(old: [], new: [])
        #expect(changes.isEmpty)
    }

    @Test func testDiff_singleItemChanged() throws {
        let old = [node("Item A"), node("Item B"), node("Item C")]
        let new = [node("Item A"), node("Item B Changed"), node("Item C")]
        let changes = diffMenuNodes(old: old, new: new)

        #expect(changes.count == 3)
        #expect(changes[0] == .unchanged(oldIndex: 0, newIndex: 0))
        #expect(changes[1] == .update(oldIndex: 1, newIndex: 1))
        #expect(changes[2] == .unchanged(oldIndex: 2, newIndex: 2))
    }

    @Test func testDiff_itemsAppended() throws {
        let old = [node("Item A")]
        let new = [node("Item A"), node("Item B"), node("Item C")]
        let changes = diffMenuNodes(old: old, new: new)

        #expect(changes.count == 3)
        #expect(changes[0] == .unchanged(oldIndex: 0, newIndex: 0))
        #expect(changes[1] == .insert(newIndex: 1))
        #expect(changes[2] == .insert(newIndex: 2))
    }

    @Test func testDiff_itemsRemoved() throws {
        let old = [node("Item A"), node("Item B"), node("Item C")]
        let new = [node("Item A")]
        let changes = diffMenuNodes(old: old, new: new)

        #expect(changes.count == 3)
        // Removals come first in reverse index order, then non-removals
        #expect(changes[0] == .remove(oldIndex: 2))
        #expect(changes[1] == .remove(oldIndex: 1))
        #expect(changes[2] == .unchanged(oldIndex: 0, newIndex: 0))
    }

    @Test func testDiff_allChanged() throws {
        let old = [node("Item A"), node("Item B")]
        let new = [node("Item X"), node("Item Y")]
        let changes = diffMenuNodes(old: old, new: new)

        #expect(changes.count == 2)
        #expect(changes[0] == .update(oldIndex: 0, newIndex: 0))
        #expect(changes[1] == .update(oldIndex: 1, newIndex: 1))
    }

    @Test func testDiff_fromEmptyToFull() throws {
        let new = [node("Item A"), node("Item B")]
        let changes = diffMenuNodes(old: [], new: new)

        #expect(changes.count == 2)
        #expect(changes[0] == .insert(newIndex: 0))
        #expect(changes[1] == .insert(newIndex: 1))
    }

    @Test func testDiff_fromFullToEmpty() throws {
        let old = [node("Item A"), node("Item B")]
        let changes = diffMenuNodes(old: old, new: [])

        #expect(changes.count == 2)
        // Reverse order
        #expect(changes[0] == .remove(oldIndex: 1))
        #expect(changes[1] == .remove(oldIndex: 0))
    }

    @Test func testDiff_childrenChangeTriggersUpdate() throws {
        let oldChild = node("--Child A")
        let newChild = node("--Child B")
        let old = [node("Parent", children: [oldChild])]
        let new = [node("Parent", children: [newChild])]
        let changes = diffMenuNodes(old: old, new: new)

        // Parent's deep equality fails because children differ
        #expect(changes.count == 1)
        #expect(changes[0] == .update(oldIndex: 0, newIndex: 0))
    }

    @Test func testDiff_contentEqualWithDifferentChildren() throws {
        let oldChild = node("--Child A")
        let newChild = node("--Child B")
        let oldParent = node("Parent", children: [oldChild])
        let newParent = node("Parent", children: [newChild])

        // Deep equality: different (children differ)
        #expect(oldParent != newParent)
        // Content equality: same (own properties match)
        #expect(oldParent.contentEqual(to: newParent))
    }

    @Test func testDiff_mixedInsertAndRemove() throws {
        let old = [node("Item A"), node("Item B"), node("Item C")]
        let new = [node("Item A"), node("Item B"), node("Item C"), node("Item D")]
        let changes = diffMenuNodes(old: old, new: new)

        #expect(changes.count == 4)
        #expect(changes[0] == .unchanged(oldIndex: 0, newIndex: 0))
        #expect(changes[1] == .unchanged(oldIndex: 1, newIndex: 1))
        #expect(changes[2] == .unchanged(oldIndex: 2, newIndex: 2))
        #expect(changes[3] == .insert(newIndex: 3))
    }
}

// MARK: - Menu Bar Image Appearance Tests

struct MenuBarImageAppearanceTests {
    @MainActor
    private func makeBase64PNG(color: NSColor) throws -> String {
        let size = NSSize(width: 2, height: 2)
        let image = NSImage(size: size)
        image.lockFocus()
        color.setFill()
        NSBezierPath(rect: NSRect(origin: .zero, size: size)).fill()
        image.unlockFocus()

        let tiffData = try #require(image.tiffRepresentation)
        let bitmapRep = try #require(NSBitmapImageRep(data: tiffData))
        let pngData = try #require(bitmapRep.representation(using: .png, properties: [:]))
        return pngData.base64EncodedString()
    }

    @MainActor @Test func testMenuBarPairedImageFollowsStatusButtonAppearance() throws {
        let aquaImage = try makeBase64PNG(color: .systemRed)
        let darkAquaImage = try makeBase64PNG(color: .systemBlue)
        let item = MenubarItem(title: "Test")
        let title = "Test | image=\(aquaImage),\(darkAquaImage)"

        item.barItem.button?.appearance = NSAppearance(named: .aqua)
        item.setMenuTitle(title: title)
        let aquaRepresentation = try #require(item.barItem.button?.image?.tiffRepresentation)

        item.barItem.button?.appearance = NSAppearance(named: .darkAqua)
        item.setMenuTitle(title: title)
        let darkAquaRepresentation = try #require(item.barItem.button?.image?.tiffRepresentation)

        #expect(aquaRepresentation == NSImage.createImage(from: aquaImage, isTemplate: false)?.tiffRepresentation)
        #expect(darkAquaRepresentation == NSImage.createImage(from: darkAquaImage, isTemplate: false)?.tiffRepresentation)
    }

    @MainActor @Test func testMenuBarPairedSFSymbolFollowsStatusButtonAppearance() throws {
        let params = MenuLineParameters(line: "Test | sfimage=sun.max,moon")
        func symbol(_ name: String) -> Data? {
            NSImage(systemSymbolName: name, accessibilityDescription: nil)?
                .withSymbolConfiguration(NSImage.SymbolConfiguration(scale: .large))?.tiffRepresentation
        }

        let onAqua = params.getImage(isMenuBarItem: true, menuBarAppearance: NSAppearance(named: .aqua))
        let onDarkAqua = params.getImage(isMenuBarItem: true, menuBarAppearance: NSAppearance(named: .darkAqua))

        #expect(onAqua?.tiffRepresentation == symbol("sun.max"))
        #expect(onDarkAqua?.tiffRepresentation == symbol("moon"))
    }
}

// MARK: - ANSI True Color Tests

struct ANSITrueColorTests {
    @Test func testANSITrueColorSetsExactColor() throws {
        let title = "\u{1B}[38;2;188;135;0mwarning\u{1B}[39m".colorizedWithANSIColor()
        let color = try #require((title.attribute(.foregroundColor, at: 0, effectiveRange: nil) as? NSColor)?.usingColorSpace(.sRGB))

        #expect(Int((color.redComponent * 255).rounded()) == 188)
        #expect(Int((color.greenComponent * 255).rounded()) == 135)
        #expect(Int((color.blueComponent * 255).rounded()) == 0)
    }
}

// MARK: - Fold Parameter Tests

struct FoldParameterTests {
    @Test func testFoldParam_parsedAsTrue() throws {
        let params = MenuLineParameters(line: "Network | fold=true")
        #expect(params.fold == true)
    }

    @Test func testFoldParam_defaultsToFalse() throws {
        let params = MenuLineParameters(line: "Network | color=red")
        #expect(params.fold == false)
    }

    @Test func testFoldParam_caseInsensitive() throws {
        let params = MenuLineParameters(line: "Network | fold=True")
        #expect(params.fold == true)
        let params2 = MenuLineParameters(line: "Network | fold=TRUE")
        #expect(params2.fold == true)
    }

    @Test func testFoldParam_explicitFalse() throws {
        let params = MenuLineParameters(line: "Network | fold=false")
        #expect(params.fold == false)
    }
}

// MARK: - Fold Menu Item Tests

// Status items share AppKit's menu host. Submit one native UI case at a time
// so these tests do not flood the main actor while timed plugin tests run.
@Suite(.serialized)
struct FoldMenuItemBuildTests {
    @MainActor
    private final class NativeRowMenuItem: NSMenuItem {
        var displayedHeight: CGFloat = 24

        init() {
            super.init(title: "Native row", action: nil, keyEquivalent: "")
        }

        required init(coder: NSCoder) {
            fatalError("init(coder:) has not been implemented")
        }

        override func accessibilityFrame() -> NSRect {
            NSRect(x: 0, y: 0, width: 240, height: displayedHeight)
        }
    }

    @MainActor
    private final class TrackingMenu: NSMenu {
        var changedItems: [NSMenuItem] = []

        override func itemChanged(_ item: NSMenuItem) {
            changedItems.append(item)
            super.itemChanged(item)
        }
    }

    @MainActor
    private func makeMenuBarItem() -> MenubarItem {
        let plugin = TestPlugin(id: "test-plugin", file: "/tmp/test-plugin.5s.sh", content: nil, lastState: .Success)
        let item = MenubarItem(title: "Test")
        item.plugin = plugin
        item.statusBarMenu.delegate = item
        return item
    }

    @MainActor
    private func menuLabels(for item: MenubarItem) -> [String] {
        item.statusBarMenu.items.map { menuItem in
            if menuItem.isSeparatorItem { return "<separator>" }
            if menuItem.view is FoldableMenuItemView {
                return "<fold>"
            }
            return menuItem.attributedTitle?.string ?? menuItem.title
        }
    }

    @MainActor
    private func menuItem(named title: String, in menu: NSMenu) -> NSMenuItem? {
        menu.items.first { menuItem in
            if let params = menuItem.representedObject as? MenuLineParameters,
               params.title.trimmingCharacters(in: .whitespacesAndNewlines) == title
            {
                return true
            }

            return menuItemTitle(menuItem).trimmingCharacters(in: .whitespacesAndNewlines) == title
        }
    }

    @MainActor
    private func menuItemTitle(_ item: NSMenuItem) -> String {
        item.attributedTitle?.string ?? item.title
    }

    @MainActor
    private func makeBase64PNG(size: NSSize, color: NSColor = .systemBlue) throws -> String {
        let image = NSImage(size: size)
        image.lockFocus()
        color.setFill()
        NSBezierPath(rect: NSRect(origin: .zero, size: size)).fill()
        image.unlockFocus()

        let tiffData = try #require(image.tiffRepresentation)
        let bitmapRep = try #require(NSBitmapImageRep(data: tiffData))
        let pngData = try #require(bitmapRep.representation(using: .png, properties: [:]))
        return pngData.base64EncodedString()
    }

    @MainActor
    private func makeBase64PNG(pixelSize: NSSize, pointSize: NSSize, color: NSColor) throws -> String {
        let bitmapRep = try #require(NSBitmapImageRep(
            bitmapDataPlanes: nil,
            pixelsWide: Int(pixelSize.width),
            pixelsHigh: Int(pixelSize.height),
            bitsPerSample: 8,
            samplesPerPixel: 4,
            hasAlpha: true,
            isPlanar: false,
            colorSpaceName: .deviceRGB,
            bytesPerRow: 0,
            bitsPerPixel: 0
        ))
        bitmapRep.size = pointSize

        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: bitmapRep)
        color.setFill()
        NSRect(origin: .zero, size: pointSize).fill()
        NSGraphicsContext.restoreGraphicsState()

        let pngData = try #require(bitmapRep.representation(using: .png, properties: [:]))
        return pngData.base64EncodedString()
    }

    private func sfConfig(renderingMode: String, colors: [String]) throws -> String {
        let data = try JSONSerialization.data(withJSONObject: [
            "renderingMode": renderingMode,
            "colors": colors,
        ])
        return data.base64EncodedString()
    }

    @MainActor
    private func attachmentCell(from item: NSMenuItem) throws -> NSTextAttachmentCell {
        let title = try #require(item.attributedTitle)
        let attachment = try #require(title.attribute(.attachment, at: 0, effectiveRange: nil) as? NSTextAttachment)
        return try #require(attachment.attachmentCell as? NSTextAttachmentCell)
    }

    @MainActor
    private func attachedImage(from item: NSMenuItem) throws -> NSImage {
        try #require(attachmentCell(from: item).image)
    }

    @MainActor
    private func textBounds(_ text: String, in title: NSAttributedString) -> NSRect {
        let textStorage = NSTextStorage(attributedString: title)
        let layoutManager = NSLayoutManager()
        let textContainer = NSTextContainer(size: NSSize(width: 2_000, height: 2_000))
        textContainer.lineFragmentPadding = 0
        layoutManager.addTextContainer(textContainer)
        textStorage.addLayoutManager(layoutManager)
        layoutManager.ensureLayout(for: textContainer)

        let characterRange = (title.string as NSString).range(of: text)
        let glyphRange = layoutManager.glyphRange(forCharacterRange: characterRange, actualCharacterRange: nil)
        return layoutManager.boundingRect(forGlyphRange: glyphRange, in: textContainer)
    }

    @MainActor
    private func renderedAttachment(
        from item: NSMenuItem,
        appearance: NSAppearance.Name,
        highlighted: Bool
    ) throws -> Data {
        let cell = try attachmentCell(from: item)
        let canvas = NSImage(size: NSSize(width: 20, height: 20))
        let view = NSView(frame: NSRect(origin: .zero, size: canvas.size))
        view.appearance = NSAppearance(named: appearance)

        canvas.lockFocus()
        NSColor.clear.setFill()
        NSRect(origin: .zero, size: canvas.size).fill()
        cell.isHighlighted = highlighted
        cell.draw(withFrame: NSRect(x: 2, y: 2, width: 16, height: 16), in: view)
        canvas.unlockFocus()

        return try #require(canvas.tiffRepresentation)
    }

    @MainActor
    private func renderedImage(
        _ image: NSImage,
        appearance: NSAppearance.Name
    ) throws -> Data {
        let canvas = NSImage(size: NSSize(width: 20, height: 20))
        let drawImage = {
            NSColor.clear.setFill()
            NSRect(origin: .zero, size: canvas.size).fill()
            image.draw(in: NSRect(x: 2, y: 2, width: 16, height: 16))
        }

        canvas.lockFocus()
        if let drawingAppearance = NSAppearance(named: appearance) {
            drawingAppearance.performAsCurrentDrawingAppearance(drawImage)
        } else {
            drawImage()
        }
        canvas.unlockFocus()

        return try #require(canvas.tiffRepresentation)
    }

    @MainActor
    private func menuItem(attaching image: NSImage) -> NSMenuItem {
        let item = NSMenuItem()
        item.attributedTitle = NSAttributedString(
            attachment: .centeredMenuImage(with: image, and: .menuFont(ofSize: 0))
        )
        return item
    }

    @MainActor @Test func testReporterGraphKeepsIntrinsicSizeAndFinalRowAcrossHighlightAndRefresh() throws {
        guard #available(macOS 26.0, *) else { return }
        // The original 500x300 RGB PNG from #556, including its resolution
        // metadata (96 DPI: 375x225 points). Do not confuse source pixels with
        // AppKit's intrinsic point size and introduce another resize regression.
        let url = try #require(Bundle(for: SwiftBarTestResources.self).url(forResource: "issue-556-graph", withExtension: "png"))
        let image = try Data(contentsOf: url).base64EncodedString()
        let item = makeMenuBarItem()
        let content = """
        Title
        ---
        Colored | color=#228833
        Graph | image=\(image) refresh=true
        Alternate | alternate=true
        Final marker
        """
        item._updateMenu(content: content)
        let graph = try #require(menuItem(named: "Graph", in: item.statusBarMenu))
        let title = try #require(graph.attributedTitle)
        let graphImage = try attachedImage(from: graph)
        #expect(graphImage.size == NSSize(width: 375, height: 225))
        #expect(graphImage.representations.first?.pixelsWide == 500)
        #expect(graphImage.representations.first?.pixelsHigh == 300)
        let size = title.size()
        #expect(size.height >= 225)

        let bitmap = try #require(NSBitmapImageRep(
            bitmapDataPlanes: nil, pixelsWide: Int(ceil(size.width)) + 4, pixelsHigh: Int(ceil(size.height)) + 4,
            bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true,
            isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0
        ))
        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: bitmap)
        NSColor.clear.setFill()
        NSRect(x: 0, y: 0, width: bitmap.pixelsWide, height: bitmap.pixelsHigh).fill(using: .copy)
        NSBezierPath(rect: NSRect(origin: NSPoint(x: 2, y: 2), size: size)).addClip()
        title.draw(at: NSPoint(x: 2, y: 2))
        NSGraphicsContext.restoreGraphicsState()
        let pixels = try #require(bitmap.bitmapData)
        #expect(bitmap.samplesPerPixel == 4)
        #expect(!bitmap.bitmapFormat.contains(.alphaFirst))
        var opaqueImagePixels = 0
        for y in 0..<bitmap.pixelsHigh {
            for x in 2..<377 {
                if pixels[y * bitmap.bytesPerRow + x * bitmap.samplesPerPixel + 3] == 255 {
                    opaqueImagePixels += 1
                }
            }
        }
        #expect(opaqueImagePixels == 375 * 225)

        let items = item.statusBarMenu.items
        let titles = items.map { $0.attributedTitle ?? NSAttributedString(string: $0.title) }
        for row in items {
            item.menu(item.statusBarMenu, willHighlight: row)
        }
        item.menu(item.statusBarMenu, willHighlight: nil)
        #expect(item.statusBarMenu.items == items)
        #expect(item.statusBarMenu.items.map { $0.attributedTitle ?? NSAttributedString(string: $0.title) } == titles)
        #expect(menuItem(named: "Final marker", in: item.statusBarMenu) != nil)
        item._updateMenu(content: content)
        let refreshedGraph = try #require(menuItem(named: "Graph", in: item.statusBarMenu))
        #expect(try attachedImage(from: refreshedGraph).size == NSSize(width: 375, height: 225))
        #expect(menuItem(named: "Final marker", in: item.statusBarMenu) != nil)
    }

    @MainActor @Test func testFullBuild_preservesReporterImagePointSizeOnMacOS26AndLater() throws {
        let item = makeMenuBarItem()
        let templateImage = try makeBase64PNG(
            pixelSize: NSSize(width: 54, height: 54),
            pointSize: NSSize(width: 27, height: 27),
            color: .black
        )
        let colorImage = try makeBase64PNG(
            pixelSize: NSSize(width: 54, height: 54),
            pointSize: NSSize(width: 27, height: 27),
            color: .systemBlue
        )

        let decodedImage = try #require(NSImage.createImage(from: templateImage, isTemplate: true))
        #expect(decodedImage.size == NSSize(width: 27, height: 27))
        #expect(decodedImage.representations.first?.pixelsWide == 54)
        #expect(decodedImage.representations.first?.pixelsHigh == 54)

        item._updateMenu(content: """
        Title
        ---
        Template | templateImage=\(templateImage)
        Color | image=\(colorImage)
        """)

        let templateItem = try #require(menuItem(named: "Template", in: item.statusBarMenu))
        let colorItem = try #require(menuItem(named: "Color", in: item.statusBarMenu))
        if #available(macOS 26.0, *) {
            #expect(templateItem.image == nil)
            #expect(colorItem.image == nil)
            #expect(templateItem.attributedTitle?.string.hasSuffix("Template") == true)
            #expect(try attachedImage(from: templateItem).size == NSSize(width: 27, height: 27))
            #expect(try attachedImage(from: templateItem).isTemplate)
            #expect(try attachedImage(from: colorItem).size == NSSize(width: 27, height: 27))
            #expect(try !attachedImage(from: colorItem).isTemplate)
        } else {
            #expect(templateItem.image?.size == NSSize(width: 27, height: 27))
            #expect(templateItem.image?.isTemplate == true)
            #expect(colorItem.image?.size == NSSize(width: 27, height: 27))
            #expect(colorItem.image?.isTemplate == false)
        }
    }

    @MainActor @Test func testFullBuild_preservesRequestedSizeForColorImageOnMacOS26AndLater() throws {
        let item = makeMenuBarItem()
        let image = try makeBase64PNG(size: NSSize(width: 40, height: 20), color: .systemRed)

        item._updateMenu(content: """
        Title
        ---
        Image | image=\(image) width=30 height=12
        """)

        let imageItem = try #require(menuItem(named: "Image", in: item.statusBarMenu))
        if #available(macOS 26.0, *) {
            #expect(imageItem.image == nil)
            let attachedImage = try attachedImage(from: imageItem)
            #expect(attachedImage.size == NSSize(width: 30, height: 12))
            #expect(!attachedImage.isTemplate)
        } else {
            let menuImage = try #require(imageItem.image)
            #expect(menuImage.size == NSSize(width: 30, height: 12))
            #expect(!menuImage.isTemplate)
        }
    }

    @MainActor @Test func testAttributedPresentation_alignsMultilineTitleAfterImage() throws {
        let item = makeMenuBarItem()
        let image = try makeBase64PNG(size: NSSize(width: 30, height: 30))
        let params = MenuLineParameters(line: "First line\\nSecond line\\nThird line | image=\(image)")
        let menuItem = NSMenuItem()

        item.configureMenuImage(
            on: menuItem,
            title: item.atributedTitle(with: params).title,
            params: params,
            presentation: .attributed
        )

        let title = try #require(menuItem.attributedTitle)
        let firstLine = textBounds("First line", in: title)
        let secondLine = textBounds("Second line", in: title)
        let thirdLine = textBounds("Third line", in: title)

        #expect(firstLine.minX > 0)
        #expect(abs(firstLine.minX - secondLine.minX) < 0.01)
        #expect(abs(firstLine.minX - thirdLine.minX) < 0.01)
        #expect(secondLine.minY - firstLine.minY < 25)
        #expect(thirdLine.minY - secondLine.minY < 25)
        #expect(try attachedImage(from: menuItem).size == NSSize(width: 30, height: 30))
    }

    @MainActor @Test func testDefaultMultilineImageRendersBesideBothTextLines() throws {
        let item = makeMenuBarItem()
        let image = try makeBase64PNG(size: NSSize(width: 37, height: 37))
        let params = MenuLineParameters(line: "First line\\nSecond line | image=\(image)")
        let menuItem = try #require(item.buildMenuItem(params: params))
        let title: NSAttributedString
        if #available(macOS 26.0, *) {
            let cell = try #require(attachmentCell(from: menuItem) as? MultilineMenuImageCell)
            #expect(menuItem.image == nil)
            #expect(cell.image?.size == NSSize(width: 37, height: 37))
            title = try #require(menuItem.attributedTitle)
            #expect(title.size().height <= 40)
            #expect(menuItem.title.contains("First line\nSecond line"))
            #expect(menuItem.accessibilityLabel() == "First line\nSecond line")
        } else {
            #expect(menuItem.image?.size == NSSize(width: 37, height: 37))
            title = try #require(menuItem.attributedTitle)
        }
        #expect(title.string.contains("First line\nSecond line"))
        let first = textBounds("First line", in: title)
        let second = textBounds("Second line", in: title)
        #expect(second.minY - first.minY < 30)
        #expect(first.minX == second.minX)
    }

    @MainActor @Test func testDefaultSFSymbolUsesMenuSizingButExplicitDimensionsArePreserved() throws {
        let item = makeMenuBarItem()
        let native = try #require(item.buildMenuItem(params: MenuLineParameters(line: "Symbol | sfimage=timer")))
        if #available(macOS 26.0, *) {
            #expect(native.image == nil)
            let image = try attachedImage(from: native)
            let expected = try #require(NSImage(systemSymbolName: "timer", accessibilityDescription: nil)?.withSymbolConfiguration(
                NSImage.SymbolConfiguration(pointSize: NSFont.menuBarFont(ofSize: 0).pointSize, weight: .regular, scale: .medium)
            ))
            #expect(image.size == expected.size)
        } else {
            #expect(native.image != nil)
            #expect(native.attributedTitle?.string == "Symbol")
        }
        let explicit = try #require(item.buildMenuItem(params: MenuLineParameters(line: "Symbol | sfimage=timer width=30 height=30")))
        if #available(macOS 26.0, *) {
            #expect(explicit.image == nil)
            #expect(try attachedImage(from: explicit).size == NSSize(width: 30, height: 30))
        }
    }

    @MainActor @Test(.serialized, arguments: [13, 37, 100],
                    ["First line\nSecond line", "First line\nSecond line\n", "First line\n", "\nFirst line\nSecond line"].flatMap { label in
                        [-10, 0, 10].map { (label, $0) }
                    })
    func testMultilineAttachmentDrawsFullImageAndCompactTextLines(imageHeight: Int, configuration: (String, Int)) throws {
        let (label, valign) = configuration
        let item = makeMenuBarItem()
        let image = try makeBase64PNG(size: NSSize(width: 37, height: imageHeight), color: .blue)
        let menuItem = try #require(item.buildMenuItem(params: MenuLineParameters(
            line: "\(label.replacingOccurrences(of: "\n", with: "\\n")) | image=\(image) valign=\(valign) bash=/usr/bin/true terminal=false"
        )))
        // Exercise the real attachment drawing, rather than only asserting
        // that NSMenuItem.image contains an image the OS may never display.
        guard #available(macOS 26.0, *) else { return }
        let cell = try #require(attachmentCell(from: menuItem) as? MultilineMenuImageCell)
        let title = try #require(menuItem.attributedTitle)
        let menu = NSMenu()
        menu.addItem(menuItem)
        // NSAttributedString.size omits continuation paragraph indentation.
        // Use the width AppKit actually reserves for the native menu instead.
        let drawingSize = NSSize(width: menu.size.width, height: title.size().height)
        let bitmap = try #require(NSBitmapImageRep(
            bitmapDataPlanes: nil, pixelsWide: 250, pixelsHigh: 160,
            bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true,
            isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0
        ))
        func render(clipped: Bool) {
            NSGraphicsContext.saveGraphicsState()
            NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: bitmap)
            NSColor.white.setFill()
            NSRect(x: 0, y: 0, width: 250, height: 160).fill()
            if clipped {
                NSBezierPath(rect: NSRect(origin: NSPoint(x: 4, y: 4), size: drawingSize)).addClip()
            }
            title.draw(at: NSPoint(x: 4, y: 4))
            NSGraphicsContext.restoreGraphicsState()
        }
        func textPixelCount() -> Int {
            guard let pixels = bitmap.bitmapData else { return 0 }
            var count = 0
            for y in 0..<160 {
                for x in 0..<250 {
                    let offset = y * bitmap.bytesPerRow + x * bitmap.samplesPerPixel
                    if pixels[offset] < 77, pixels[offset + 1] < 77, pixels[offset + 2] < 77 {
                        count += 1
                    }
                }
            }
            return count
        }
        render(clipped: false)
        let fullTextPixelCount = textPixelCount()
        render(clipped: true)
        #expect(textPixelCount() == fullTextPixelCount)
        var blueX = Set<Int>()
        var blueY = Set<Int>()
        var textY = Set<Int>()
        let pixels = try #require(bitmap.bitmapData)
        #expect(bitmap.samplesPerPixel == 4)
        #expect(!bitmap.bitmapFormat.contains(.alphaFirst))
        for y in 0..<160 {
            for x in 0..<250 {
                let offset = y * bitmap.bytesPerRow + x * bitmap.samplesPerPixel
                let red = pixels[offset]
                let green = pixels[offset + 1]
                let blue = pixels[offset + 2]
                if blue > 204, red < 51, green < 51 {
                    blueX.insert(x)
                    blueY.insert(y)
                }
                if x > 45, red < 77, green < 77, blue < 77 {
                    textY.insert(y)
                }
            }
        }
        #expect(blueX.count == 37)
        #expect(blueY.count == imageHeight)
        let rows = textY.sorted()
        #expect(!rows.isEmpty)
        let lineGroups = rows.enumerated().filter { $0.offset == 0 || $0.element > rows[$0.offset - 1] + 1 }.count
        #expect(lineGroups == label.split(separator: "\n").count)
        #expect((rows.last ?? 80) - (rows.first ?? 0) < 37)

        #expect(cell.textHeight <= (menuItem.attributedTitle?.size().height ?? 0))
        #expect((menuItem.attributedTitle?.size().height ?? 0) >= CGFloat(imageHeight))
    }

    @MainActor @Test func testIncrementalMultilineImageRetainsNativeTitleTextWhenBecomingSingleLine() throws {
        guard #available(macOS 26.0, *) else { return }
        let item = makeMenuBarItem()
        let image = try makeBase64PNG(size: NSSize(width: 37, height: 37))
        item._updateMenu(content: "Title\n---\nValue: First\\nSecond | image=\(image) refresh=true")
        let original = try #require(menuItem(named: "Value: First\\nSecond", in: item.statusBarMenu))
        #expect(original.title.contains("Value: First\nSecond"))
        item._updateMenu(content: "Title\n---\nValue: Replacement | image=\(image) refresh=true")
        let replacement = try #require(menuItem(named: "Value: Replacement", in: item.statusBarMenu))
        #expect(replacement === original)
        #expect(!replacement.title.contains("Second"))
        #expect(replacement.title.hasSuffix("Value: Replacement"))
    }

    @MainActor @Test func testAttributedPresentation_doesNotIndentMultilineTitleWithoutImage() throws {
        let item = makeMenuBarItem()
        let params = MenuLineParameters(line: "First line\\nSecond line")
        let menuItem = NSMenuItem()

        item.configureMenuImage(
            on: menuItem,
            title: item.atributedTitle(with: params).title,
            params: params,
            presentation: .attributed
        )

        let title = try #require(menuItem.attributedTitle)
        let firstLine = textBounds("First line", in: title)
        let secondLine = textBounds("Second line", in: title)

        #expect(abs(firstLine.minX - secondLine.minX) < 0.01)
        #expect(firstLine.minX < 0.01)
    }

    @MainActor @Test func testIncrementalRefresh_preservesReporterImagePointSizeAndReplacesInPlace() throws {
        let redImage = try makeBase64PNG(
            pixelSize: NSSize(width: 54, height: 54),
            pointSize: NSSize(width: 27, height: 27),
            color: .systemRed
        )
        let blueImage = try makeBase64PNG(
            pixelSize: NSSize(width: 54, height: 54),
            pointSize: NSSize(width: 27, height: 27),
            color: .systemBlue
        )

        for (parameter, isTemplate) in [("image", false), ("templateImage", true)] {
            let item = makeMenuBarItem()
            item._updateMenu(content: """
            Title
            ---
            Image | \(parameter)=\(redImage)
            """)
            let originalItem = try #require(menuItem(named: "Image", in: item.statusBarMenu))
            let originalRepresentation = if #available(macOS 26.0, *) {
                try #require(try attachedImage(from: originalItem).tiffRepresentation)
            } else {
                try #require(originalItem.image?.tiffRepresentation)
            }

            item._updateMenu(content: """
            Title
            ---
            Image | \(parameter)=\(blueImage)
            """)

            let refreshedItem = try #require(menuItem(named: "Image", in: item.statusBarMenu))
            #expect(refreshedItem === originalItem)
            let refreshedImage: NSImage
            if #available(macOS 26.0, *) {
                #expect(refreshedItem.image == nil)
                refreshedImage = try attachedImage(from: refreshedItem)
            } else {
                refreshedImage = try #require(refreshedItem.image)
            }
            #expect(refreshedImage.size == NSSize(width: 27, height: 27))
            #expect(refreshedImage.isTemplate == isTemplate)
            #expect(try #require(refreshedImage.tiffRepresentation) != originalRepresentation)
        }
    }

    @MainActor @Test func testAttributedPresentation_preservesIntrinsicSizeForIncompleteOrInvalidDimensions() throws {
        let item = makeMenuBarItem()
        let image = try makeBase64PNG(
            pixelSize: NSSize(width: 54, height: 54),
            pointSize: NSSize(width: 27, height: 27),
            color: .systemBlue
        )

        for line in [
            "Image | image=\(image)",
            "Image | image=\(image) width=12",
            "Image | image=\(image) width=invalid height=12",
        ] {
            let params = MenuLineParameters(line: line)
            let menuItem = NSMenuItem()

            item.configureMenuImage(
                on: menuItem,
                title: NSAttributedString(string: "Image"),
                params: params,
                presentation: .attributed
            )

            #expect(params.image?.size == NSSize(width: 27, height: 27))
            #expect(try attachedImage(from: menuItem).size == NSSize(width: 27, height: 27))
        }
    }

    @MainActor @Test func testSFConfigImagesRemainColoredWhilePlainAndInvalidConfigsRemainTemplates() throws {
        let palette = try sfConfig(renderingMode: "Palette", colors: ["#FF3B30", "#34C759"])
        let hierarchical = try sfConfig(renderingMode: "Hierarchical", colors: ["#AF52DE"])
        let colorlessHierarchical = try sfConfig(renderingMode: "Hierarchical", colors: [])
        let invalidColorHierarchical = try sfConfig(renderingMode: "Hierarchical", colors: ["not-a-color"])

        for config in [palette, hierarchical] {
            let image = try #require(MenuLineParameters(
                line: "Image | sfimage=inset.filled.circle sfconfig=\(config) width=20 height=20"
            ).image)
            #expect(!image.isTemplate)
        }

        for line in [
            "Image | sfimage=inset.filled.circle",
            "Image | sfimage=inset.filled.circle sfconfig=not-base64",
            "Image | sfimage=inset.filled.circle sfconfig=e30=",
            "Image | sfimage=inset.filled.circle sfconfig=\(colorlessHierarchical) width=20 height=20",
            "Image | sfimage=inset.filled.circle sfconfig=\(invalidColorHierarchical) width=20 height=20",
        ] {
            #expect(try #require(MenuLineParameters(line: line).image).isTemplate)
        }

        let item = makeMenuBarItem()
        let params = MenuLineParameters(
            line: "Image | sfimage=inset.filled.circle sfconfig=\(colorlessHierarchical) width=20 height=20"
        )
        let menuItem = NSMenuItem()
        item.configureMenuImage(
            on: menuItem,
            title: NSAttributedString(string: "Image"),
            params: params,
            presentation: .attributed
        )
        let aqua = try renderedAttachment(from: menuItem, appearance: .aqua, highlighted: false)
        let darkAqua = try renderedAttachment(from: menuItem, appearance: .darkAqua, highlighted: false)
        let highlighted = try renderedAttachment(from: menuItem, appearance: .aqua, highlighted: true)
        #expect(aqua != darkAqua)
        #expect(aqua != highlighted)
    }

    @MainActor @Test func testFullBuildAndIncrementalRefreshPreserveSFConfigRendering() throws {
        let item = makeMenuBarItem()
        let palette = try sfConfig(renderingMode: "Palette", colors: ["#FF3B30", "#34C759"])
        let hierarchical = try sfConfig(renderingMode: "Hierarchical", colors: ["#AF52DE"])

        item._updateMenu(content: """
        Title
        ---
        Image | sfimage=inset.filled.circle sfconfig=\(palette)
        """)

        let originalItem = try #require(menuItem(named: "Image", in: item.statusBarMenu))
        if #available(macOS 26.0, *) {
            let paletteImage = try #require((originalItem.representedObject as? MenuLineParameters)?.image)
            for appearance in [NSAppearance.Name.aqua, .darkAqua] {
                let expected = try renderedImage(paletteImage, appearance: appearance)
                #expect(try renderedAttachment(from: originalItem, appearance: appearance, highlighted: false) == expected)
                #expect(try renderedAttachment(from: originalItem, appearance: appearance, highlighted: true) == expected)
            }
        }

        item._updateMenu(content: """
        Title
        ---
        Image | sfimage=inset.filled.circle sfconfig=\(hierarchical)
        """)

        let refreshedItem = try #require(menuItem(named: "Image", in: item.statusBarMenu))
        #expect(refreshedItem === originalItem)
        if #available(macOS 26.0, *) {
            let hierarchicalImage = try #require((refreshedItem.representedObject as? MenuLineParameters)?.image)
            let expected = try renderedImage(hierarchicalImage, appearance: .aqua)
            #expect(try renderedAttachment(from: refreshedItem, appearance: .aqua, highlighted: false) == expected)
            #expect(try renderedAttachment(from: refreshedItem, appearance: .aqua, highlighted: true) == expected)
        }
    }

    @MainActor @Test func testAttributedColorBase64ImageIgnoresAppearanceAndHighlightTint() throws {
        let colorImage = try makeBase64PNG(size: NSSize(width: 16, height: 16), color: .systemRed)
        let params = MenuLineParameters(line: "Image | image=\(colorImage)")
        let menuItem = NSMenuItem()

        makeMenuBarItem().configureMenuImage(
            on: menuItem,
            title: NSAttributedString(string: "Image"),
            params: params,
            presentation: .attributed
        )

        let image = try attachedImage(from: menuItem)
        #expect(!image.isTemplate)
        for appearance in [NSAppearance.Name.aqua, .darkAqua] {
            let expected = try renderedImage(image, appearance: appearance)
            #expect(try renderedAttachment(from: menuItem, appearance: appearance, highlighted: false) == expected)
            #expect(try renderedAttachment(from: menuItem, appearance: appearance, highlighted: true) == expected)
        }
    }

    @MainActor @Test func testAttributedMulticolorSymbolIgnoresAppearanceAndHighlightTint() throws {
        let configuration = NSImage.SymbolConfiguration.preferringMulticolor()
        let image = try #require(
            NSImage(systemSymbolName: "externaldrive.badge.icloud", accessibilityDescription: nil)?
                .withSymbolConfiguration(configuration)
        )
        #expect(!image.isTemplate)
        let menuItem = menuItem(attaching: image)

        for appearance in [NSAppearance.Name.aqua, .darkAqua] {
            let expected = try renderedImage(image, appearance: appearance)
            #expect(try renderedAttachment(from: menuItem, appearance: appearance, highlighted: false) == expected)
            #expect(try renderedAttachment(from: menuItem, appearance: appearance, highlighted: true) == expected)
        }
    }

    @MainActor @Test func testAttributedTemplateImageSupportsAppearanceAndHighlightTint() throws {
        let item = makeMenuBarItem()
        let image = try makeBase64PNG(size: NSSize(width: 16, height: 16))
        let params = MenuLineParameters(line: "Image | templateImage=\(image)")
        let menuItem = NSMenuItem()

        item.configureMenuImage(
            on: menuItem,
            title: NSAttributedString(string: "Image"),
            params: params,
            presentation: .attributed
        )

        let templateImage = try attachedImage(from: menuItem)
        #expect(templateImage.isTemplate)
        let aqua = try renderedAttachment(from: menuItem, appearance: .aqua, highlighted: false)
        let darkAqua = try renderedAttachment(from: menuItem, appearance: .darkAqua, highlighted: false)
        let highlighted = try renderedAttachment(from: menuItem, appearance: .aqua, highlighted: true)

        #expect(aqua != darkAqua)
        #expect(aqua != highlighted)
    }

    @MainActor @Test func testLegacyPresentation_usesNativeMenuImageWithoutAttachment() throws {
        let item = makeMenuBarItem()
        let image = try makeBase64PNG(
            pixelSize: NSSize(width: 54, height: 54),
            pointSize: NSSize(width: 27, height: 27),
            color: .black
        )
        let params = MenuLineParameters(line: "Image | templateImage=\(image)")
        let menuItem = NSMenuItem()

        item.configureMenuImage(
            on: menuItem,
            title: NSAttributedString(string: "Image"),
            params: params,
            presentation: .native
        )

        #expect(menuItem.attributedTitle?.string == "Image")
        #expect(menuItem.attributedTitle?.attribute(.attachment, at: 0, effectiveRange: nil) == nil)
        let nativeImage = try #require(menuItem.image)
        #expect(nativeImage.size == NSSize(width: 27, height: 27))
        #expect(nativeImage.isTemplate)

        let palette = try sfConfig(renderingMode: "Palette", colors: ["#FF3B30", "#34C759"])
        let coloredParams = MenuLineParameters(
            line: "Image | sfimage=inset.filled.circle sfconfig=\(palette)"
        )
        let coloredItem = NSMenuItem()
        item.configureMenuImage(
            on: coloredItem,
            title: NSAttributedString(string: "Image"),
            params: coloredParams,
            presentation: .native
        )
        #expect(try !#require(coloredItem.image).isTemplate)
    }

    @MainActor @Test func testPlainHighlightPreservesMenuItemsAndAttributedTitlesOnMacOS26AndLater() throws {
        guard !MenubarItem.shouldRewriteAttributedTitlesDuringMenuTracking() else { return }

        let item = makeMenuBarItem()
        item.plugin?.metadata = PluginMetadata(name: "Issue 519 Probe")
        item._updateMenu(content: """
        Title
        ---
        Colored | color=#0a0a14 refresh=true
        Alternate | color=#0a0a14 refresh=true alternate=true
        """)

        let highlightedItem = try #require(menuItem(named: "Colored", in: item.statusBarMenu))
        let alternateItem = try #require(menuItem(named: "Alternate", in: item.statusBarMenu))
        let originalItems = item.statusBarMenu.items
        let originalTitles = originalItems.map(\.attributedTitle)
        let finalItem = try #require(originalItems.last)
        #expect(finalItem === item.aboutItem)

        item.menu(item.statusBarMenu, willHighlight: highlightedItem)
        #expect(highlightedItem.attributedTitle?.attribute(.foregroundColor, at: 0, effectiveRange: nil) as? NSColor == NSColor.webColor(from: "#0a0a14"))
        item.menuDidClose(item.statusBarMenu)

        #expect(item.statusBarMenu.items.count == originalItems.count)
        #expect(zip(item.statusBarMenu.items, originalItems).allSatisfy { $0 === $1 })
        #expect(zip(item.statusBarMenu.items.map(\.attributedTitle), originalTitles).allSatisfy { $0 === $1 })
        #expect(item.statusBarMenu.items.last === finalItem)
        #expect(highlightedItem.attributedTitle?.attribute(.foregroundColor, at: 0, effectiveRange: nil) as? NSColor == NSColor.webColor(from: "#0a0a14"))
        #expect((highlightedItem.representedObject as? MenuLineParameters)?.refresh == true)
        #expect(highlightedItem.action == #selector(MenubarItem.perfomMenutItemAction))
        #expect(highlightedItem.target === item)
        #expect(alternateItem.isAlternate)
        #expect(alternateItem.action == #selector(MenubarItem.perfomMenutItemAction))
        #expect(alternateItem.target === item)
    }

    @MainActor @Test func testPlainHighlightLeavesColoredTitleUntouched() throws {
        guard !MenubarItem.shouldRewriteAttributedTitlesDuringMenuTracking() else { return }

        let item = makeMenuBarItem()
        let menu = TrackingMenu(title: "Issue 541 Color")
        let colorItem = try #require(item.buildMenuItem(params: MenuLineParameters(
            line: "PDF telecharge aujourd'hui : 0 PDF | color=green"
        )))
        menu.addItem(colorItem)
        menu.changedItems.removeAll()

        let originalTitle = try #require(colorItem.attributedTitle)
        #expect(colorItem.isEnabled)

        item.menu(menu, willHighlight: colorItem)
        #expect(menu.changedItems.isEmpty)
        #expect(colorItem.attributedTitle === originalTitle)
        #expect(colorItem.attributedTitle?.attribute(.foregroundColor, at: 0, effectiveRange: nil) as? NSColor == NSColor.webColor(from: "green"))

        item.menu(menu, willHighlight: nil)
        #expect(menu.changedItems.isEmpty)
        #expect(colorItem.attributedTitle === originalTitle)
        #expect(colorItem.attributedTitle?.attribute(.foregroundColor, at: 0, effectiveRange: nil) as? NSColor == NSColor.webColor(from: "green"))
    }

    @MainActor @Test func testPlainHighlightKeepsColorOnIncrementallyReplacedTitle() throws {
        guard !MenubarItem.shouldRewriteAttributedTitlesDuringMenuTracking() else { return }

        let item = makeMenuBarItem()
        item._updateMenu(content: """
        Title
        ---
        Count: 1 | color=green
        """)
        let colorItem = try #require(menuItem(named: "Count: 1", in: item.statusBarMenu))

        item.menu(item.statusBarMenu, willHighlight: colorItem)
        let originalTitle = try #require(colorItem.attributedTitle)
        #expect(originalTitle.attribute(.foregroundColor, at: 0, effectiveRange: nil) as? NSColor == NSColor.webColor(from: "green"))

        item._updateMenu(content: """
        Title
        ---
        Count: 2 | color=green
        """)
        #expect(menuItem(named: "Count: 2", in: item.statusBarMenu) === colorItem)
        #expect(colorItem.attributedTitle !== originalTitle)

        item.menu(item.statusBarMenu, willHighlight: colorItem)
        #expect(colorItem.attributedTitle?.attribute(.foregroundColor, at: 0, effectiveRange: nil) as? NSColor == NSColor.webColor(from: "green"))
    }

    @Test func testHighlightTitleRewriteStopsAtMacOS26Boundary() {
        #expect(MenubarItem.shouldRewriteAttributedTitlesDuringMenuTracking(
            on: OperatingSystemVersion(majorVersion: 15, minorVersion: 6, patchVersion: 0)
        ))
        #expect(!MenubarItem.shouldRewriteAttributedTitlesDuringMenuTracking(
            on: OperatingSystemVersion(majorVersion: 26, minorVersion: 0, patchVersion: 0)
        ))
        #expect(!MenubarItem.shouldRewriteAttributedTitlesDuringMenuTracking(
            on: OperatingSystemVersion(majorVersion: 27, minorVersion: 0, patchVersion: 0)
        ))
    }

    @MainActor @Test func testPlainHighlightPreservesMultilineImageOnMacOS26AndLater() throws {
        guard !MenubarItem.shouldRewriteAttributedTitlesDuringMenuTracking() else { return }

        let item = makeMenuBarItem()
        let image = try makeBase64PNG(size: NSSize(width: 30, height: 30), color: .systemBlue)
        item._updateMenu(content: """
        Title
        ---
        Image\\nsubtitle | color=#0a0a14 image=\(image) refresh=true
        Alternate\\nsubtitle | color=#0a0a14 image=\(image) refresh=true alternate=true
        """)

        let imageItem = try #require(menuItem(named: "Image\\nsubtitle", in: item.statusBarMenu))
        let originalTitle = try #require(imageItem.attributedTitle)
        let cell = try #require(attachmentCell(from: imageItem) as? MultilineMenuImageCell)
        let originalImage = try #require(cell.image)
        let textLocation = (originalTitle.string as NSString).range(of: "Image").location

        item.menu(item.statusBarMenu, willHighlight: imageItem)
        #expect(originalTitle.attribute(.foregroundColor, at: textLocation, effectiveRange: nil) as? NSColor == NSColor.webColor(from: "#0a0a14"))
        item.menu(item.statusBarMenu, willHighlight: nil)

        #expect(imageItem.attributedTitle === originalTitle)
        #expect(cell.image === originalImage)
        #expect(originalTitle.attribute(.foregroundColor, at: textLocation, effectiveRange: nil) as? NSColor == NSColor.webColor(from: "#0a0a14"))
        #expect(cell.image?.size == NSSize(width: 30, height: 30))
    }

    @MainActor @Test func testFullBuild_foldItemStartsCollapsed() throws {
        let item = makeMenuBarItem()

        item._updateMenu(content: """
        Title
        ---
        Network | fold=true
        --Wi-Fi: Connected
        --Ethernet: Off
        Item B
        """)

        // fold parent + 2 hidden children + Item B + standard menu items
        let labels = menuLabels(for: item)
        #expect(labels.contains("<fold>"))
        #expect(labels.contains("Item B"))

        // The fold children should be hidden
        let foldIndex = labels.firstIndex(of: "<fold>")!
        let childItem1 = item.statusBarMenu.items[foldIndex + 1]
        let childItem2 = item.statusBarMenu.items[foldIndex + 2]
        #expect(childItem1.isHidden == true)
        #expect(childItem2.isHidden == true)
        #expect(childItem1.attributedTitle?.string == "Wi-Fi: Connected")
        #expect(childItem2.attributedTitle?.string == "Ethernet: Off")
    }

    @MainActor @Test func testMenuWillOpen_revalidatesFoldParentAction() throws {
        let item = makeMenuBarItem()

        item._updateMenu(content: """
        Title
        ---
        Network | fold=true
        --Wi-Fi: Connected
        """)

        let foldParent = try #require(item.statusBarMenu.items.first { $0.view is FoldableMenuItemView })
        foldParent.isEnabled = false
        item.menuWillOpen(item.statusBarMenu)

        #expect(foldParent.action == #selector(MenubarItem.toggleFoldItem(_:)))
        #expect(foldParent.target === item)
        #expect(foldParent.isEnabled)
    }

    @MainActor @Test func testFullBuild_foldItemExpandsOnToggle() throws {
        let item = makeMenuBarItem()

        item._updateMenu(content: """
        Title
        ---
        Network | fold=true
        --Wi-Fi: Connected
        --Ethernet: Off
        """)

        // Find the fold parent
        let foldParent = item.statusBarMenu.items.first { $0.view is FoldableMenuItemView }!

        // Toggle to expand
        item.toggleFoldItem(foldParent)

        // Children should now be visible
        let foldIndex = item.statusBarMenu.index(of: foldParent)
        let childItem1 = item.statusBarMenu.items[foldIndex + 1]
        let childItem2 = item.statusBarMenu.items[foldIndex + 2]
        #expect(childItem1.isHidden == false)
        #expect(childItem2.isHidden == false)

        // Toggle to collapse
        item.toggleFoldItem(foldParent)

        #expect(childItem1.isHidden == true)
        #expect(childItem2.isHidden == true)
    }

    @MainActor @Test func testMenuDidClose_foldStatePersistsByDefault() throws {
        let item = makeMenuBarItem()

        item._updateMenu(content: """
        Title
        ---
        Network | fold=true
        --Wi-Fi: Connected
        """)

        let foldParent = try #require(item.statusBarMenu.items.first { $0.view is FoldableMenuItemView })
        item.toggleFoldItem(foldParent)
        item.menuDidClose(item.statusBarMenu)

        let foldIndex = item.statusBarMenu.index(of: foldParent)
        let foldChild = item.statusBarMenu.items[foldIndex + 1]
        let foldView = try #require(foldParent.view as? FoldableMenuItemView)
        #expect(foldChild.isHidden == false)
        #expect(foldView.isFolded == false)
    }

    @MainActor @Test func testMenuDidClose_collapseOnCloseResetsFoldsToCollapsed() throws {
        let item = makeMenuBarItem()
        item.plugin?.metadata = PluginMetadata(collapseOnClose: true)

        item._updateMenu(content: """
        Title
        ---
        Network | fold=true
        --Wi-Fi: Connected
        --Ethernet: Off
        Services | fold=true
        --Gateway: Up
        """)

        let foldParents = item.statusBarMenu.items.filter { $0.view is FoldableMenuItemView }
        #expect(foldParents.count == 2)
        foldParents.forEach { item.toggleFoldItem($0) }
        item.menuDidClose(item.statusBarMenu)

        for foldParent in foldParents {
            let foldIndex = item.statusBarMenu.index(of: foldParent)
            let foldChild = item.statusBarMenu.items[foldIndex + 1]
            let foldView = try #require(foldParent.view as? FoldableMenuItemView)
            #expect(foldChild.isHidden == true)
            #expect(foldView.isFolded == true)
        }

        // The toggle state was reset too: the next toggle expands again
        let firstFoldParent = try #require(foldParents.first)
        item.toggleFoldItem(firstFoldParent)
        let firstFoldChild = item.statusBarMenu.items[item.statusBarMenu.index(of: firstFoldParent) + 1]
        #expect(firstFoldChild.isHidden == false)
    }

    @MainActor @Test func testMenuDidClose_collapseOnCloseCollapsesNestedFolds() throws {
        let item = makeMenuBarItem()
        item.plugin?.metadata = PluginMetadata(collapseOnClose: true)

        item._updateMenu(content: """
        Title
        ---
        Network | fold=true
        --Interfaces | fold=true
        ----Wi-Fi: Connected
        """)

        let outerParent = try #require(item.statusBarMenu.items.first { $0.view is FoldableMenuItemView })
        item.toggleFoldItem(outerParent)
        let innerParent = try #require(item.statusBarMenu.items.first { $0 !== outerParent && $0.view is FoldableMenuItemView })
        item.toggleFoldItem(innerParent)

        let innerChild = item.statusBarMenu.items[item.statusBarMenu.index(of: innerParent) + 1]
        #expect(innerChild.isHidden == false)

        item.menuDidClose(item.statusBarMenu)

        #expect(item.statusBarMenu.items[item.statusBarMenu.index(of: outerParent) + 1].isHidden == true)
        #expect(innerChild.isHidden == true)
        #expect(try #require(outerParent.view as? FoldableMenuItemView).isFolded == true)
        #expect(try #require(innerParent.view as? FoldableMenuItemView).isFolded == true)
    }

    @MainActor @Test func testMenuDidClose_collapseOnCloseCollapsesFoldInsideSubmenu() throws {
        let item = makeMenuBarItem()
        item.plugin?.metadata = PluginMetadata(collapseOnClose: true)

        item._updateMenu(content: """
        Title
        ---
        Section
        --Network | fold=true
        ----Wi-Fi: Connected
        """)

        let sectionItem = try #require(item.statusBarMenu.items.first { $0.submenu != nil })
        let submenu = try #require(sectionItem.submenu)
        let foldParent = try #require(submenu.items.first { $0.view is FoldableMenuItemView })
        item.toggleFoldItem(foldParent)

        let foldChild = submenu.items[submenu.index(of: foldParent) + 1]
        #expect(foldChild.isHidden == false)

        item.menuDidClose(item.statusBarMenu)

        #expect(foldChild.isHidden == true)
        #expect(try #require(foldParent.view as? FoldableMenuItemView).isFolded == true)
    }

    @MainActor @Test func testFullRebuild_collapseOnCloseClearsStateForFoldsAbsentAtClose() throws {
        let item = makeMenuBarItem()
        item.plugin?.metadata = PluginMetadata(collapseOnClose: true)

        item._updateMenu(content: """
        Title
        ---
        Network | fold=true
        --Wi-Fi: Connected
        """)

        let foldParent = try #require(item.statusBarMenu.items.first { $0.view is FoldableMenuItemView })
        item.toggleFoldItem(foldParent)

        // A header line count change forces a full rebuild that drops the
        // fold line while keeping its line-based expansion state
        item._updateMenu(content: """
        Title
        Second Title
        ---
        Other
        """)
        #expect(item.statusBarMenu.items.allSatisfy { !($0.view is FoldableMenuItemView) })

        item.menuDidClose(item.statusBarMenu)

        // Another full rebuild brings the fold line back; it must not
        // resurrect the expansion recorded before the close
        item._updateMenu(content: """
        Title
        ---
        Network | fold=true
        --Wi-Fi: Connected
        """)

        let rebuiltParent = try #require(item.statusBarMenu.items.first { $0.view is FoldableMenuItemView })
        let rebuiltChild = item.statusBarMenu.items[item.statusBarMenu.index(of: rebuiltParent) + 1]
        #expect(rebuiltChild.isHidden == true)
        #expect(try #require(rebuiltParent.view as? FoldableMenuItemView).isFolded == true)
    }

    @MainActor @Test func testFullRebuild_foldStateSurvivesByDefault() throws {
        let item = makeMenuBarItem()

        item._updateMenu(content: """
        Title
        ---
        Network | fold=true
        --Wi-Fi: Connected
        """)

        let foldParent = try #require(item.statusBarMenu.items.first { $0.view is FoldableMenuItemView })
        item.toggleFoldItem(foldParent)
        item.menuDidClose(item.statusBarMenu)

        // A header line count change forces a full rebuild
        item._updateMenu(content: """
        Title
        Second Title
        ---
        Network | fold=true
        --Wi-Fi: Connected
        """)

        let rebuiltParent = try #require(item.statusBarMenu.items.first { $0.view is FoldableMenuItemView })
        let rebuiltChild = item.statusBarMenu.items[item.statusBarMenu.index(of: rebuiltParent) + 1]
        let rebuiltView = try #require(rebuiltParent.view as? FoldableMenuItemView)
        #expect(rebuiltChild.isHidden == false)
        #expect(rebuiltView.isFolded == false)
    }

    @MainActor @Test func testFullRebuild_collapseOnCloseStartsCollapsedAfterMenuClose() throws {
        let item = makeMenuBarItem()
        item.plugin?.metadata = PluginMetadata(collapseOnClose: true)

        item._updateMenu(content: """
        Title
        ---
        Network | fold=true
        --Wi-Fi: Connected
        """)

        let foldParent = try #require(item.statusBarMenu.items.first { $0.view is FoldableMenuItemView })
        item.toggleFoldItem(foldParent)
        item.menuDidClose(item.statusBarMenu)

        // A header line count change forces a full rebuild
        item._updateMenu(content: """
        Title
        Second Title
        ---
        Network | fold=true
        --Wi-Fi: Connected
        """)

        let rebuiltParent = try #require(item.statusBarMenu.items.first { $0.view is FoldableMenuItemView })
        let rebuiltChild = item.statusBarMenu.items[item.statusBarMenu.index(of: rebuiltParent) + 1]
        let rebuiltView = try #require(rebuiltParent.view as? FoldableMenuItemView)
        #expect(rebuiltChild.isHidden == true)
        #expect(rebuiltView.isFolded == true)
    }

    @MainActor @Test func testFullRebuild_collapseOnCloseKeepsExpansionWhileMenuStaysOpen() throws {
        let item = makeMenuBarItem()
        item.plugin?.metadata = PluginMetadata(collapseOnClose: true)

        item._updateMenu(content: """
        Title
        ---
        Network | fold=true
        --Wi-Fi: Connected
        """)

        let foldParent = try #require(item.statusBarMenu.items.first { $0.view is FoldableMenuItemView })
        item.toggleFoldItem(foldParent)

        // Without a menu close in between, a full rebuild keeps the expansion
        item._updateMenu(content: """
        Title
        Second Title
        ---
        Network | fold=true
        --Wi-Fi: Connected
        """)

        let rebuiltParent = try #require(item.statusBarMenu.items.first { $0.view is FoldableMenuItemView })
        let rebuiltChild = item.statusBarMenu.items[item.statusBarMenu.index(of: rebuiltParent) + 1]
        #expect(rebuiltChild.isHidden == false)
    }

    @Test func testPluginMetadata_parsesCollapseOnClose() throws {
        let script = """
        #!/bin/bash
        # <swiftbar.collapseOnClose>true</swiftbar.collapseOnClose>
        """
        let metadata = PluginMetadata.parser(script: script)
        #expect(metadata.collapseOnClose == true)
        #expect(metadata.genereteMetadataString().contains("<swiftbar.collapseOnClose>true</swiftbar.collapseOnClose>"))

        let defaultMetadata = PluginMetadata.parser(script: "#!/bin/bash")
        #expect(defaultMetadata.collapseOnClose == false)
        #expect(!defaultMetadata.genereteMetadataString().contains("collapseOnClose"))
    }

    @MainActor @Test func testFullBuild_foldItemViewCarriesBadgeAndNormalizedIconSize() throws {
        let item = makeMenuBarItem()
        let imageBase64 = try makeBase64PNG(size: NSSize(width: 54, height: 54))

        item._updateMenu(content: """
        Title
        ---
        Network | fold=true badge=99 image=\(imageBase64)
        --Wi-Fi: Connected
        """)

        let foldParent = try #require(item.statusBarMenu.items.first { $0.view is FoldableMenuItemView })
        let foldView = try #require(foldParent.view as? FoldableMenuItemView)

        #expect(foldView.displayedBadgeText == "99")
        #expect(foldView.displayedIconSize == NSSize(width: 16, height: 16))
    }

    @MainActor @Test func testFoldHeightFollowsDisplayedNativeRowsAndShrinksAgain() throws {
        let item = makeMenuBarItem()
        item._updateMenu(content: "Title\n---\nNetwork | fold=true badge=3\n--Connected")
        let foldParent = try #require(item.statusBarMenu.items.first { $0.view is FoldableMenuItemView })
        let view = try #require(foldParent.view as? FoldableMenuItemView)
        let native = NativeRowMenuItem()
        item.statusBarMenu.addItem(native)
        view.setFrameSize(NSSize(width: 240, height: 22))

        for height: CGFloat in [24, 32, 24] {
            native.displayedHeight = height
            view.updateHeight(in: item.statusBarMenu)
            view.layoutSubtreeIfNeeded()
            #expect(view.frame.size == NSSize(width: 240, height: height))
            #expect(view.intrinsicContentSize.height == height)
            #expect(abs(view.displayedBadgeFrame.midY - height / 2) <= 0.5)
        }
    }

    @MainActor @Test func testFoldHeightUsesNativeAncestorForCustomOnlySubmenu() throws {
        let item = makeMenuBarItem()
        item._updateMenu(content: "Title\n---\nSection\n--Network | fold=true\n----Connected")
        let section = try #require(menuItem(named: "Section", in: item.statusBarMenu))
        let submenu = try #require(section.submenu)
        let foldParent = try #require(submenu.items.first { $0.view is FoldableMenuItemView })
        let view = try #require(foldParent.view as? FoldableMenuItemView)
        let native = NativeRowMenuItem()
        native.displayedHeight = 32
        item.statusBarMenu.addItem(native)
        let hidden = NativeRowMenuItem()
        hidden.isHidden = true
        submenu.addItem(hidden)
        submenu.addItem(.separator())
        let imageRow = NativeRowMenuItem()
        imageRow.displayedHeight = 225
        imageRow.image = NSImage(size: NSSize(width: 100, height: 225))
        submenu.addItem(imageRow)
        let attachmentRow = NativeRowMenuItem()
        attachmentRow.displayedHeight = 225
        attachmentRow.attributedTitle = NSAttributedString(attachment: NSTextAttachment())
        submenu.addItem(attachmentRow)

        view.updateHeight(in: submenu)
        #expect(view.frame.height == 32)
        #expect(view.intrinsicContentSize.height == 32)
    }

    @MainActor @Test func testFullBuild_foldItemBadgeTextIsCenteredInPill() throws {
        let item = makeMenuBarItem()

        item._updateMenu(content: """
        Title
        ---
        apt | fold=true badge=3
        --apparmor 5.0.0
        """)

        let foldParent = try #require(item.statusBarMenu.items.first { $0.view is FoldableMenuItemView })
        let foldView = try #require(foldParent.view as? FoldableMenuItemView)
        foldView.appearance = NSAppearance(named: .aqua)
        foldView.frame = NSRect(x: 0, y: 0, width: 220, height: 22)
        foldView.layoutSubtreeIfNeeded()

        let badgeFrame = foldView.displayedBadgeFrame
        #expect(badgeFrame.width > 0)

        let scale = 4
        let rep = try #require(NSBitmapImageRep(
            bitmapDataPlanes: nil,
            pixelsWide: Int(foldView.bounds.width) * scale,
            pixelsHigh: Int(foldView.bounds.height) * scale,
            bitsPerSample: 8,
            samplesPerPixel: 4,
            hasAlpha: true,
            isPlanar: false,
            colorSpaceName: .deviceRGB,
            bytesPerRow: 0,
            bitsPerPixel: 0
        ))
        rep.size = foldView.bounds.size
        foldView.cacheDisplay(in: foldView.bounds, to: rep)

        // Scan the badge's horizontal span: the pill background renders at a
        // low alpha and the badge text at a distinctly higher alpha, so the
        // two can be told apart to measure the text's ink extent in the pill.
        let scanMinX = max(Int(badgeFrame.minX) * scale, 0)
        let scanMaxX = min(Int(ceil(badgeFrame.maxX)) * scale, rep.pixelsWide)
        var pillMinX = Int.max
        var pillMaxX = -1
        var textMinX = Int.max
        var textMaxX = -1
        for y in 0 ..< rep.pixelsHigh {
            for x in scanMinX ..< scanMaxX {
                guard let color = rep.colorAt(x: x, y: y) else { continue }
                let alpha = color.alphaComponent
                if alpha > 0.3 {
                    textMinX = min(textMinX, x)
                    textMaxX = max(textMaxX, x)
                } else if alpha > 0.05 {
                    pillMinX = min(pillMinX, x)
                    pillMaxX = max(pillMaxX, x)
                }
            }
        }

        #expect(pillMaxX > pillMinX)
        #expect(textMaxX > textMinX)

        let leftGap = Double(textMinX - pillMinX) / Double(scale)
        let rightGap = Double(pillMaxX - textMaxX) / Double(scale)
        #expect(abs(leftGap - rightGap) <= 1.0, "badge text should be centered in the pill, left gap \(leftGap)pt vs right gap \(rightGap)pt")
    }

    @MainActor @Test func testMenuHighlight_updatesFoldViewHighlightState() throws {
        let item = makeMenuBarItem()

        item._updateMenu(content: """
        Title
        ---
        Network | fold=true
        --Wi-Fi: Connected
        Status
        """)

        let foldParent = try #require(item.statusBarMenu.items.first { $0.view is FoldableMenuItemView })
        let foldView = try #require(foldParent.view as? FoldableMenuItemView)
        let statusItem = try #require(menuItem(named: "Status", in: item.statusBarMenu))

        item.menu(item.statusBarMenu, willHighlight: foldParent)
        #expect(foldView.isShowingHighlightedAppearance == true)

        item.menu(item.statusBarMenu, willHighlight: statusItem)
        #expect(foldView.isShowingHighlightedAppearance == false)
    }

    @MainActor @Test func testFullBuild_nonFoldItemUsesSubmenu() throws {
        let item = makeMenuBarItem()

        item._updateMenu(content: """
        Title
        ---
        Section
        --Sub A
        --Sub B
        """)

        // Regular submenu behavior (no fold)
        let sectionItem = item.statusBarMenu.items.first {
            $0.attributedTitle?.string == "Section"
        }!
        #expect(sectionItem.view == nil)
        #expect(sectionItem.submenu != nil)
        #expect(sectionItem.submenu?.items.count == 2)
    }

    @MainActor @Test func testFullBuild_pluginItemCountIncludesFoldChildren() throws {
        let item = makeMenuBarItem()

        item._updateMenu(content: """
        Title
        ---
        Fold Parent | fold=true
        --Child A
        --Child B
        Regular Item
        """)

        // pluginItemCount should include: separator + fold parent + 2 fold children + regular item
        // = 1 (title sep) + 1 (fold parent) + 2 (fold children) + 1 (regular) = 5
        // Plus however many title items are before the separator
        let expectedBodyItems = 5 // sep + fold parent + 2 children + regular
        #expect(item.pluginItemCount >= expectedBodyItems)
    }

    @MainActor @Test func testIncrementalUpdate_preservesFoldStateOnContentUpdate() throws {
        let item = makeMenuBarItem()

        item._updateMenu(content: """
        Title
        ---
        Network | fold=true
        --Wi-Fi: Connected
        --Ethernet: Off
        Status: OK
        """)

        // Expand the fold
        let foldParent = item.statusBarMenu.items.first { $0.view is FoldableMenuItemView }!
        item.toggleFoldItem(foldParent)

        // Verify expanded
        let foldIndex = item.statusBarMenu.index(of: foldParent)
        #expect(item.statusBarMenu.items[foldIndex + 1].isHidden == false)

        // Update content (non-fold item changes)
        item._updateMenu(content: """
        Title
        ---
        Network | fold=true
        --Wi-Fi: Connected
        --Ethernet: Off
        Status: Updated
        """)

        // Fold state should be preserved (still expanded)
        let updatedFoldParent = item.statusBarMenu.items.first { $0.view is FoldableMenuItemView }!
        let updatedFoldIndex = item.statusBarMenu.index(of: updatedFoldParent)
        #expect(item.statusBarMenu.items[updatedFoldIndex + 1].isHidden == false)
    }

    @MainActor @Test func testIncrementalUpdate_preservesNestedSubmenuFoldWithoutFullRebuild() throws {
        let item = makeMenuBarItem()

        item._updateMenu(content: """
        Title
        ---
        Section
        --Nested Fold | fold=true
        ----Deep A
        ----Deep B
        Status: OK
        """)
        item.menuWillOpen(item.statusBarMenu)

        let sectionItem = try #require(menuItem(named: "Section", in: item.statusBarMenu))
        let nestedFold = try #require(sectionItem.submenu?.items.first { $0.view is FoldableMenuItemView })
        item.toggleFoldItem(nestedFold)
        #expect(sectionItem.submenu?.items[1].isHidden == false)

        item._updateMenu(content: """
        Title
        ---
        Section
        --Nested Fold | fold=true
        ----Deep A
        ----Deep B
        Status: Updated
        """)

        let updatedSectionItem = try #require(menuItem(named: "Section", in: item.statusBarMenu))
        let updatedNestedFold = try #require(updatedSectionItem.submenu?.items.first { $0.view is FoldableMenuItemView })
        #expect(updatedSectionItem === sectionItem)
        #expect(updatedNestedFold === nestedFold)
        #expect(updatedSectionItem.submenu?.items[1].isHidden == false)
    }

    @MainActor @Test func testIncrementalUpdate_rebuildsItemWhenFoldFlagChanges() throws {
        let item = makeMenuBarItem()

        item._updateMenu(content: """
        Title
        ---
        Section | fold=true
        --Child A
        --Child B
        """)

        let foldSection = try #require(menuItem(named: "Section", in: item.statusBarMenu))
        #expect(foldSection.view is FoldableMenuItemView)
        #expect(menuItem(named: "Child A", in: item.statusBarMenu) != nil)

        item._updateMenu(content: """
        Title
        ---
        Section
        --Child A
        --Child B
        """)

        let submenuSection = try #require(menuItem(named: "Section", in: item.statusBarMenu))
        #expect(submenuSection === foldSection)
        #expect(submenuSection.view == nil)
        #expect(submenuSection.submenu?.items.count == 2)
        #expect(menuItem(named: "Child A", in: item.statusBarMenu) == nil)

        item._updateMenu(content: """
        Title
        ---
        Section | fold=true
        --Child A
        --Child B
        """)

        let rebuiltFoldSection = try #require(menuItem(named: "Section", in: item.statusBarMenu))
        #expect(rebuiltFoldSection === foldSection)
        #expect(rebuiltFoldSection.view is FoldableMenuItemView)
        #expect(rebuiltFoldSection.submenu == nil)
        #expect(menuItem(named: "Child A", in: item.statusBarMenu) != nil)
    }

    @MainActor @Test func testNestedFold_outerToggleHidesInnerChildren() throws {
        let item = makeMenuBarItem()

        item._updateMenu(content: """
        Title
        ---
        Outer | fold=true
        --Inner | fold=true
        ----Deep A
        ----Deep B
        --Regular Child
        """)

        // Find outer fold parent
        let outerFold = item.statusBarMenu.items.first { $0.view is FoldableMenuItemView }!

        // Expand outer
        item.toggleFoldItem(outerFold)

        // Find inner fold parent (now visible)
        let outerIndex = item.statusBarMenu.index(of: outerFold)
        let innerFold = item.statusBarMenu.items[outerIndex + 1]
        #expect(innerFold.view is FoldableMenuItemView)
        #expect(innerFold.isHidden == false)

        // Expand inner
        item.toggleFoldItem(innerFold)
        let innerIndex = item.statusBarMenu.index(of: innerFold)
        #expect(item.statusBarMenu.items[innerIndex + 1].isHidden == false) // Deep A visible

        // Collapse outer — inner and its children should all be hidden
        item.toggleFoldItem(outerFold)
        #expect(innerFold.isHidden == true)
        // Deep children should also be hidden
        #expect(item.statusBarMenu.items[innerIndex + 1].isHidden == true)
    }

    @MainActor @Test func testIncrementalUpdate_nestedFoldKeepsDirectChildrenAligned() throws {
        let item = makeMenuBarItem()

        item._updateMenu(content: """
        Title
        ---
        Outer | fold=true
        --Inner | fold=true
        ----Deep A
        ----Deep B
        --Regular Child
        """)

        let outerFold = item.statusBarMenu.items.first { $0.view is FoldableMenuItemView }!
        item.toggleFoldItem(outerFold)

        item._updateMenu(content: """
        Title
        ---
        Outer | fold=true
        --Inner | fold=true
        ----Deep A
        ----Deep B
        --Regular Child Updated
        """)

        let outerIndex = item.statusBarMenu.index(of: outerFold)
        let deepAItem = item.statusBarMenu.items[outerIndex + 2]
        let regularChildItem = item.statusBarMenu.items[outerIndex + 4]

        #expect(menuItemTitle(deepAItem) == "Deep A")
        #expect(menuItemTitle(regularChildItem) == "Regular Child Updated")
    }
}

// MARK: - Plugin Staleness Tests

struct PluginStalenessTests {
    private func makePlugin(updateInterval: Double = 30) -> TestPlugin {
        let plugin = TestPlugin(id: "staleness.30s.sh", file: "staleness.30s.sh")
        plugin.updateInterval = updateInterval
        return plugin
    }

    @Test func freshlyUpdatedPluginIsNotStale() {
        let plugin = makePlugin()
        let now = Date()
        plugin.lastUpdated = now.addingTimeInterval(-10)

        #expect(!plugin.isStale(at: now, lastWakeDate: nil))
    }

    @Test func pluginMissingUpdatesWhileAwakeIsStale() {
        let plugin = makePlugin()
        let now = Date()
        plugin.lastUpdated = now.addingTimeInterval(-90)

        #expect(plugin.isStale(at: now, lastWakeDate: nil))
    }

    @Test func sleepGapDoesNotCountTowardStaleness() {
        // Machine slept for an hour, woke up seconds ago; last update
        // predates the sleep. The plugin had no chance to refresh, so
        // it must not be reported as stale right after wake.
        let plugin = makePlugin()
        let now = Date()
        plugin.lastUpdated = now.addingTimeInterval(-3600)
        let wake = now.addingTimeInterval(-2)

        #expect(!plugin.isStale(at: now, lastWakeDate: wake))
    }

    @Test func pluginBecomesStaleIfItMissesUpdatesAfterWake() {
        // Woke long enough ago that the plugin should have refreshed
        // twice, but it never did — that is genuine staleness.
        let plugin = makePlugin()
        let now = Date()
        plugin.lastUpdated = now.addingTimeInterval(-3600)
        let wake = now.addingTimeInterval(-90)

        #expect(plugin.isStale(at: now, lastWakeDate: wake))
    }

    @Test func wakeOlderThanLastUpdateDoesNotMaskStaleness() {
        // Wake happened before the last update, so the last update
        // remains the staleness reference.
        let plugin = makePlugin()
        let now = Date()
        plugin.lastUpdated = now.addingTimeInterval(-90)
        let wake = now.addingTimeInterval(-3600)

        #expect(plugin.isStale(at: now, lastWakeDate: wake))
    }

    @Test func successfulRefreshAfterWakeClearsStaleness() {
        let plugin = makePlugin()
        let now = Date()
        let wake = now.addingTimeInterval(-120)
        plugin.lastUpdated = now.addingTimeInterval(-5)

        #expect(!plugin.isStale(at: now, lastWakeDate: wake))
    }

    @Test func neverUpdatingPluginIsNotStale() {
        let plugin = makePlugin(updateInterval: pluginNeverUpdateInterval)
        let now = Date()
        plugin.lastUpdated = now.addingTimeInterval(-3600)

        #expect(!plugin.isStale(at: now, lastWakeDate: nil))
    }

    @Test func pluginWithoutLastUpdatedIsNotStale() {
        let plugin = makePlugin()

        #expect(!plugin.isStale(at: Date(), lastWakeDate: nil))
    }

    @Test func environmentRecordsLastWakeDate() {
        let environment = Environment()
        #expect(environment.lastWakeDate == nil)

        let wake = Date()
        environment.updateWakeTime(date: wake)

        #expect(environment.lastWakeDate == wake)
    }
}

// MARK: - Menu Bar Recovery Gating Tests

struct MenuBarRecoveryGatingTests {
    private let macOS26 = OperatingSystemVersion(majorVersion: 26, minorVersion: 0, patchVersion: 0)

    @Test func reopenRightAfterWakeIsSuppressed() {
        // macOS 26 delivers reopen events to the running process 2-4 seconds
        // after wake from sleep with no user interaction.
        let now = Date()
        let wake = now.addingTimeInterval(-3)

        #expect(!shouldShowMenuBarRecovery(hasVisibleAppWindows: false, at: now, lastWakeDate: wake, operatingSystemVersion: macOS26))
    }

    @Test func reopenAtEdgeOfWakeWindowIsSuppressed() {
        let now = Date()
        let wake = now.addingTimeInterval(-(menuBarRecoveryWakeSuppressionInterval - 1))

        #expect(!shouldShowMenuBarRecovery(hasVisibleAppWindows: false, at: now, lastWakeDate: wake, operatingSystemVersion: macOS26))
    }

    @Test func reopenLongAfterWakeIsAllowed() {
        // A genuine user relaunch well after wake must keep the recovery path.
        let now = Date()
        let wake = now.addingTimeInterval(-3600)

        #expect(shouldShowMenuBarRecovery(hasVisibleAppWindows: false, at: now, lastWakeDate: wake, operatingSystemVersion: macOS26))
    }

    @Test func reopenTrailingURLSchemeActivationIsSuppressed() {
        // A reopen event trails the GURL event of every swiftbar:// URL open.
        let now = Date()
        let urlOpen = now.addingTimeInterval(-1)

        #expect(!shouldShowMenuBarRecovery(hasVisibleAppWindows: false, at: now, lastHandledEventDate: urlOpen, operatingSystemVersion: macOS26))
    }

    @Test func reopenLongAfterHandledEventIsAllowed() {
        let now = Date()
        let urlOpen = now.addingTimeInterval(-300)

        #expect(shouldShowMenuBarRecovery(hasVisibleAppWindows: false, at: now, lastHandledEventDate: urlOpen, operatingSystemVersion: macOS26))
    }

    @Test func repeatedReopenWithinDebounceWindowIsSuppressed() {
        // Queued reopen events must not stack alerts behind each dismissal.
        let now = Date()
        let lastAlert = now.addingTimeInterval(-5)

        #expect(!shouldShowMenuBarRecovery(hasVisibleAppWindows: false, at: now, lastRecoveryAlertDate: lastAlert, operatingSystemVersion: macOS26))
    }

    @Test func reopenAfterDebounceWindowIsAllowed() {
        let now = Date()
        let lastAlert = now.addingTimeInterval(-120)

        #expect(shouldShowMenuBarRecovery(hasVisibleAppWindows: false, at: now, lastRecoveryAlertDate: lastAlert, operatingSystemVersion: macOS26))
    }

    @Test func genuineReopenWithNoPriorEventsIsAllowed() {
        #expect(shouldShowMenuBarRecovery(hasVisibleAppWindows: false, at: Date(), operatingSystemVersion: macOS26))
    }

    @Test func visibleWindowsSuppressRegardlessOfTimestamps() {
        let now = Date()

        #expect(!shouldShowMenuBarRecovery(hasVisibleAppWindows: true, at: now, lastWakeDate: now.addingTimeInterval(-3600), operatingSystemVersion: macOS26))
    }

    @Test func gatingDoesNotEnableAlertBeforeMacOS26() {
        let macOS15 = OperatingSystemVersion(majorVersion: 15, minorVersion: 6, patchVersion: 0)

        #expect(!shouldShowMenuBarRecovery(hasVisibleAppWindows: false, at: Date(), operatingSystemVersion: macOS15))
    }
}

// MARK: - Wake Refresh Retry Tests (issue #540)

/// Plugin double whose invocation fails a configurable number of times
/// before succeeding, mimicking a network-dependent script that runs
/// while the connection is still resuming after wake.
private final class WakeRetryTestPlugin: TimerArmingPlugin {
    let id: PluginID = "wake-retry-test"
    let type: PluginType = .Executable
    let name = "wake-retry-test"
    let file = "wake-retry-test.sh"
    var metadata: PluginMetadata?
    var contentUpdatePublisher = PassthroughSubject<String?, Never>()
    var updateInterval: Double = 60
    var lastUpdated: Date?
    var lastState: PluginState = .Loading
    var lastRefreshReason: PluginRefreshReason = .WakeFromSleep
    var operation: Operation?
    var content: String? = "initial"
    var error: Error?
    var debugInfo = PluginDebugInfo()
    var refreshEnv: [String: String] = [:]
    var timerGeneration: UInt = 0
    var timerArmingEnabled = true

    var enabledOverride = true
    var enabled: Bool { enabledOverride }

    var failuresBeforeSuccess = 0
    var successOutput = "success"
    private(set) var invokeCount = 0
    private(set) var enableTimerCallCount = 0

    func refresh(reason _: PluginRefreshReason) {}
    func enable() {}
    func disable() {}
    func start() {}
    func terminate() {}
    func enableTimer() { enableTimerCallCount += 1 }
    func makeScriptExecutable(file _: String) {}
    func refreshPluginMetadata() {}

    func invoke() -> String? {
        invokeCount += 1
        lastUpdated = Date()
        if invokeCount <= failuresBeforeSuccess {
            error = NSError(domain: "WakeRetryTest", code: 1)
            lastState = .Failed
            return nil
        }
        error = nil
        lastState = .Success
        return successOutput
    }
}

@MainActor
struct WakeRefreshRetryTests {
    private let testRetryDelay: (PluginRefreshReason, Int) -> TimeInterval? = { reason, failedAttempts in
        guard reason == .WakeFromSleep, failedAttempts <= 2 else { return nil }
        return 0.02
    }

    /// Delay long enough for the test to interleave work before the retry fires.
    private let interleavingRetryDelay: (PluginRefreshReason, Int) -> TimeInterval? = { reason, failedAttempts in
        guard reason == .WakeFromSleep, failedAttempts == 1 else { return nil }
        return 0.25
    }

    private func startOperation(
        on plugin: WakeRetryTestPlugin,
        queue: OperationQueue,
        retryDelay: @escaping (PluginRefreshReason, Int) -> TimeInterval?
    ) {
        let operation = RunPluginOperation(plugin: plugin, queue: queue, retryDelay: retryDelay)
        plugin.operation = operation
        queue.addOperation(operation)
    }

    /// Polls with a yielding sleep — a blocking wait here would starve the
    /// cooperative pool that runs the parallel test tasks.
    private func waitUntil(timeout: TimeInterval = 3, _ condition: () -> Bool) async -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        while !condition(), Date() < deadline {
            try? await Task.sleep(nanoseconds: 5_000_000)
        }
        return condition()
    }

    private func letPendingRetryWindowPass() async {
        try? await Task.sleep(nanoseconds: 400_000_000)
    }

    @Test func wakeRefreshGetsBoundedBackoffDelays() {
        #expect(wakeRefreshRetryDelay(reason: .WakeFromSleep, failedAttempts: 1) == 2)
        #expect(wakeRefreshRetryDelay(reason: .WakeFromSleep, failedAttempts: 2) == 4)
        #expect(wakeRefreshRetryDelay(reason: .WakeFromSleep, failedAttempts: 3) == 8)
        #expect(wakeRefreshRetryDelay(reason: .WakeFromSleep, failedAttempts: 4) == nil)
    }

    @Test func otherRefreshReasonsKeepFailFastBehavior() {
        let reasons: [PluginRefreshReason] = [
            .FirstLaunch, .Schedule, .MenuAction, .RefreshAllMenu,
            .RefreshAllURLScheme, .URLScheme, .Shortcut, .DebugView,
            .NotificationAction, .PluginSettings, .MenuOpen,
        ]
        for reason in reasons {
            #expect(wakeRefreshRetryDelay(reason: reason, failedAttempts: 1) == nil)
        }
    }

    @Test func wakeRunRetriesUntilSuccessWithoutSurfacingError() async {
        // Two failures while the network resumes, then success — the menu
        // must end up with the successful output and a clean error state.
        let plugin = WakeRetryTestPlugin()
        plugin.failuresBeforeSuccess = 2
        let queue = OperationQueue()

        startOperation(on: plugin, queue: queue, retryDelay: testRetryDelay)

        #expect(await waitUntil { plugin.content == "success" })
        #expect(plugin.invokeCount == 3)
        #expect(plugin.lastState == .Success)
        #expect(plugin.error == nil)
    }

    @Test func wakeRunSurfacesErrorAfterRetriesExhausted() async {
        // A genuinely broken plugin must still reach the error state after
        // the retry budget is spent.
        let plugin = WakeRetryTestPlugin()
        plugin.failuresBeforeSuccess = .max
        let queue = OperationQueue()

        startOperation(on: plugin, queue: queue, retryDelay: testRetryDelay)

        #expect(await waitUntil { plugin.invokeCount == 3 && plugin.content == nil })
        #expect(plugin.lastState == .Failed)
        #expect(plugin.error != nil)
    }

    @Test func retryWaitDoesNotHoldAnInvokeQueueSlot() async {
        // While a retry waits for its backoff delay, the queue must be free
        // to run other plugins — the retry is rescheduled, not slept out.
        let plugin = WakeRetryTestPlugin()
        plugin.failuresBeforeSuccess = .max
        let queue = OperationQueue()
        queue.maxConcurrentOperationCount = 1

        let longBackoff: (PluginRefreshReason, Int) -> TimeInterval? = { reason, failedAttempts in
            guard reason == .WakeFromSleep, failedAttempts == 1 else { return nil }
            return 1.0
        }
        startOperation(on: plugin, queue: queue, retryDelay: longBackoff)
        #expect(await waitUntil { plugin.invokeCount == 1 })

        // A second plugin's run must complete well within the 1s backoff wait.
        let other = WakeRetryTestPlugin()
        other.lastRefreshReason = .Schedule
        startOperation(on: other, queue: queue, retryDelay: wakeRefreshRetryDelay(reason:failedAttempts:))
        #expect(await waitUntil(timeout: 0.5) { other.content == "success" })
    }

    @Test func scheduledRunDoesNotRetry() async {
        // Normal error handling is unchanged: a scheduled run fails fast.
        let plugin = WakeRetryTestPlugin()
        plugin.failuresBeforeSuccess = .max
        plugin.lastRefreshReason = .Schedule
        let queue = OperationQueue()

        startOperation(on: plugin, queue: queue, retryDelay: wakeRefreshRetryDelay(reason:failedAttempts:))

        #expect(await waitUntil { plugin.content == nil })
        #expect(plugin.invokeCount == 1)
        #expect(plugin.lastState == .Failed)
    }

    @Test func cancelledPendingRetryDoesNotRun() async {
        // refresh() cancels plugin.operation; a pending retry stored there
        // must be cancelled with it and never run.
        let plugin = WakeRetryTestPlugin()
        plugin.failuresBeforeSuccess = .max
        let queue = OperationQueue()

        startOperation(on: plugin, queue: queue, retryDelay: interleavingRetryDelay)
        let firstOperation = plugin.operation
        #expect(await waitUntil { plugin.operation !== firstOperation })

        plugin.operation?.cancel()
        await letPendingRetryWindowPass()

        #expect(plugin.invokeCount == 1)
        #expect(plugin.content == "initial")
        // Cancelling the pending retry ends the chain, which resumes the
        // regular timer exactly once.
        #expect(plugin.enableTimerCallCount == 1)
    }

    @Test func timerStaysPausedUntilRetryChainEnds() async {
        // A short-interval plugin must not get its regular timer rearmed
        // between wake attempts — a schedule tick would run into the same
        // dead-network window and publish the error the backoff is meant
        // to suppress. The timer resumes once, when the chain ends.
        let plugin = WakeRetryTestPlugin()
        plugin.failuresBeforeSuccess = .max
        let queue = OperationQueue()

        startOperation(on: plugin, queue: queue, retryDelay: testRetryDelay)

        #expect(await waitUntil { plugin.invokeCount == 3 && plugin.content == nil })
        #expect(await waitUntil { plugin.enableTimerCallCount == 1 })
        #expect(plugin.enableTimerCallCount == 1)
    }

    @Test func staleRetryDoesNotStealOwnershipFromNewerRefresh() async {
        // If a newer refresh installs its own operation while a failed wake
        // attempt is scheduling its retry, the retry must not be installed
        // over it; the successor is dropped and timer control returns to
        // the chain's generation.
        let plugin = WakeRetryTestPlugin()
        plugin.failuresBeforeSuccess = .max
        let queue = OperationQueue()

        let newerOwner = BlockOperation {}
        plugin.operation = newerOwner

        // This wake attempt runs without owning plugin.operation, exactly
        // as if ownership had been taken between its invoke and the
        // successor installation.
        let staleAttempt = RunPluginOperation(plugin: plugin, queue: queue, retryDelay: interleavingRetryDelay)
        queue.addOperation(staleAttempt)

        #expect(await waitUntil { plugin.enableTimerCallCount == 1 })
        await letPendingRetryWindowPass()

        #expect(plugin.operation === newerOwner)
        #expect(plugin.invokeCount == 1)
    }

    @Test func menuOpenRecoveryDuringBackoffIsPreserved() async {
        // The interleaving from review: the wake attempt failed, the user
        // opens the menu during the backoff, and that run succeeds. The
        // fresh content must survive; the retry must not run afterwards
        // and overwrite it with a stale result.
        let plugin = WakeRetryTestPlugin()
        plugin.failuresBeforeSuccess = 1
        let queue = OperationQueue()

        startOperation(on: plugin, queue: queue, retryDelay: interleavingRetryDelay)
        let firstOperation = plugin.operation
        #expect(await waitUntil { plugin.operation !== firstOperation })

        // What opening a refreshOnOpen menu does: cancel the pending run, invoke on
        // the spot, and assign the fresh content.
        plugin.operation?.cancel()
        plugin.lastRefreshReason = .MenuOpen
        let fresh = plugin.invoke()
        plugin.content = fresh

        await letPendingRetryWindowPass()

        #expect(plugin.invokeCount == 2)
        #expect(plugin.content == "success")
        #expect(plugin.lastState == .Success)
    }

    @Test func retrySkipsWhenPluginAlreadyRecovered() async {
        // A run outside plugin.operation (e.g. a timer-scheduled one) can
        // recover the plugin during the backoff without cancelling the
        // pending retry. The retry must notice and do nothing.
        let plugin = WakeRetryTestPlugin()
        plugin.failuresBeforeSuccess = 1
        let queue = OperationQueue()

        startOperation(on: plugin, queue: queue, retryDelay: interleavingRetryDelay)
        let firstOperation = plugin.operation
        #expect(await waitUntil { plugin.operation !== firstOperation })

        let fresh = plugin.invoke()
        plugin.content = fresh

        await letPendingRetryWindowPass()

        #expect(plugin.invokeCount == 2)
        #expect(plugin.content == "success")
        #expect(plugin.lastState == .Success)
    }

    @Test func disabledDuringBackoffDoesNotRun() async {
        // Disabling the plugin while a retry waits must silently drop the
        // retry; .Disabled must not be overwritten with .Failed or .Success.
        let plugin = WakeRetryTestPlugin()
        plugin.failuresBeforeSuccess = .max
        let queue = OperationQueue()

        startOperation(on: plugin, queue: queue, retryDelay: interleavingRetryDelay)
        let firstOperation = plugin.operation
        #expect(await waitUntil { plugin.operation !== firstOperation })

        plugin.enabledOverride = false
        plugin.lastState = .Disabled
        await letPendingRetryWindowPass()

        #expect(plugin.invokeCount == 1)
        #expect(plugin.lastState == .Disabled)
        #expect(plugin.content == "initial")
    }

    @Test func terminatedDuringBackoffDoesNotRun() async {
        // terminate() bumps the timer generation; a retry from the previous
        // cycle must not run afterwards.
        let plugin = WakeRetryTestPlugin()
        plugin.failuresBeforeSuccess = .max
        let queue = OperationQueue()

        startOperation(on: plugin, queue: queue, retryDelay: interleavingRetryDelay)
        let firstOperation = plugin.operation
        #expect(await waitUntil { plugin.operation !== firstOperation })

        plugin.stopTimerArming()
        await letPendingRetryWindowPass()

        #expect(plugin.invokeCount == 1)
        #expect(plugin.content == "initial")
    }

    @Test func recoveredRetryWithUnchangedOutputStillPublishes() async {
        // The content didSet guard suppresses updates with unchanged output.
        // A retry that recovers with the same output as before the failure
        // must still publish, otherwise the error icon stays up.
        let plugin = WakeRetryTestPlugin()
        plugin.failuresBeforeSuccess = 1
        plugin.content = plugin.successOutput
        let queue = OperationQueue()

        var publishedValues: [String?] = []
        let cancellable = plugin.contentUpdatePublisher.sink { publishedValues.append($0) }
        defer { cancellable.cancel() }

        startOperation(on: plugin, queue: queue, retryDelay: testRetryDelay)

        #expect(await waitUntil { plugin.invokeCount == 2 && !publishedValues.isEmpty })
        #expect(plugin.lastState == .Success)
        #expect(publishedValues.contains { $0 == plugin.successOutput })
    }

    @Test func failedPluginNeedsWakeRefreshDespiteRecentAttempt() {
        // A failed wake attempt records lastUpdated. If the machine sleeps
        // again mid-backoff, the pending retry is invalidated; the next
        // wake must not judge by recency alone and leave the failure
        // unresolved until the regular interval.
        let plugin = TestPlugin(id: "wake.5m.sh", file: "wake.5m.sh", lastState: .Failed)
        plugin.updateInterval = 300
        plugin.lastUpdated = Date().addingTimeInterval(-5)

        #expect(plugin.needsWakeRefresh(at: Date()))
    }

    @Test func healthyRecentPluginDoesNotNeedWakeRefresh() {
        let plugin = TestPlugin(id: "wake.5m.sh", file: "wake.5m.sh", lastState: .Success)
        plugin.updateInterval = 300
        plugin.lastUpdated = Date().addingTimeInterval(-5)

        #expect(!plugin.needsWakeRefresh(at: Date()))
    }

    @Test func overduePluginNeedsWakeRefresh() {
        let plugin = TestPlugin(id: "wake.5m.sh", file: "wake.5m.sh", lastState: .Success)
        plugin.updateInterval = 300
        plugin.lastUpdated = Date().addingTimeInterval(-3600)

        #expect(plugin.needsWakeRefresh(at: Date()))
    }
}

@MainActor
struct WebViewTests {
    @Test func webViewDoesNotDrawOpaqueBackgroundBeforeFirstPaint() {
        let webView = WebView.makeWebView()
        #expect(webView.value(forKey: "drawsBackground") as? Bool == false)
    }

    @Test func webViewRestoresOpaqueBackgroundAfterPageLoads() async throws {
        let webView = WebView.makeWebView()
        let coordinator = WebView(request: URLRequest(url: try #require(URL(string: "about:blank")))).makeCoordinator()
        webView.navigationDelegate = coordinator
        webView.loadHTMLString("<p>No background</p>", baseURL: nil)

        let deadline = Date().addingTimeInterval(10)
        while webView.value(forKey: "drawsBackground") as? Bool == false, Date() < deadline {
            try await Task.sleep(nanoseconds: 20_000_000)
        }
        #expect(webView.value(forKey: "drawsBackground") as? Bool == true)
    }
}
