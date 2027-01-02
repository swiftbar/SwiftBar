import Combine
import Foundation
import Testing

@testable import SwiftBar

struct RefreshIntervalTests {
    @Test func ignoresNonDurationPartsOfPluginNames() {
        // In status.k8s.5m.sh, "k8s" must not override the five-minute interval.
        for part in ["k8s", "2hosts", "v1beta2m", "-5s"] {
            #expect(parseRefreshInterval(intervalStr: part, baseUpdateinterval: pluginNeverUpdateInterval) == nil)
        }
    }

    @Test func acceptsDurationUnits() {
        for (part, seconds) in [("500ms", 0.5), ("1.5s", 1.5), ("5m", 300), ("2h", 7200), ("1d", 86400)] {
            #expect(parseRefreshInterval(intervalStr: part, baseUpdateinterval: pluginNeverUpdateInterval) == seconds)
        }
    }
}

@MainActor
@Suite(.serialized)
struct PluginRunLifecycleTests {
    private func makePlugin(in root: URL, packaged: Bool, metadata: String = "", interval: String = "1h", queue: OperationQueue? = nil, _ body: String) throws -> (any TimerArmingPlugin, URL) {
        let directory = packaged ? root.appendingPathComponent("run.swiftbar") : root
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let script = try makeTestScript(packaged ? "plugin.\(interval).sh" : "run.\(interval).sh", in: directory,
                                    "# <swiftbar.runInBash>false</swiftbar.runInBash>\n\(metadata)\n\(body)")
        if packaged {
            return (try #require(PackagedPlugin(packageDirectory: directory, createSupportDirectories: false)), script)
        }
        return (ExecutablePlugin(fileURL: script, createSupportDirectories: false), script)
    }

    private static let stubborn = """
    if [ -e "$0.quick" ]; then echo quick; exit 0; fi
    trap '' TERM
    sleep 30 &
    echo $! > "$0.child"
    echo $$ > "$0.pid"
    while :; do sleep 0.05; done
    """

    private func waitForStart(_ script: URL) async throws -> pid_t {
        let file = URL(fileURLWithPath: script.path + ".pid")
        try await waitForPluginCondition { processID(in: file) != nil }
        return try #require(processID(in: file))
    }

    @Test(arguments: [false, true], ["refresh", "disable", "terminate", "cancel", "queue"])
    func endedRunsKillTheirProcess(packaged: Bool, action: String) async throws {
        let root = try makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let (plugin, script) = try makePlugin(in: root, packaged: packaged, Self.stubborn)
        defer {
            plugin.terminate()
            PreferencesStore.shared.disabledPlugins.removeAll { $0 == plugin.id }
        }
        let pid = try await waitForStart(script)
        let operation = try #require(plugin.operation)
        try Data().write(to: URL(fileURLWithPath: script.path + ".quick"))
        switch action {
        case "refresh": plugin.refresh(reason: .MenuAction)
        case "disable": plugin.disable()
        case "terminate": plugin.terminate()
        case "queue": delegate.pluginManager.pluginInvokeQueue.operations.first { $0 === operation }?.cancel()
        default: operation.cancel()
        }
        try await waitForPluginCondition(timeout: 5) { !isAlive(pid) }
        try await waitForPluginOperation(operation)
        if action == "refresh" {
            try await waitForPluginCondition { plugin.content == "quick\n" }
            #expect(plugin.lastState == .Success)
        } else {
            #expect(plugin.content == "...")
            #expect(plugin.error == nil)
        }
    }

    @Test(arguments: [false, true]) func completedPluginRunReleasesItsProcess(packaged: Bool) async throws {
        let root = try makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let (plugin, _) = try makePlugin(in: root, packaged: packaged, "echo ok")
        defer { plugin.terminate() }
        try await waitForPluginOperation(plugin.operation)
        let run = ScriptRun()
        weak var process: Process?
        let invocation = plugin.prepareInvocation(isCurrent: { true }, run: run) {
            autoreleasepool {
                let output = try? runScript(to: "/bin/echo", args: ["ok"], runInBash: false, launchProcess: {
                    process = $0
                    try run.launch($0)
                })
                return PluginInvocationResult(content: output?.out)
            }
        }
        #expect(invocation() == "ok\n")
        try await waitForPluginCondition(timeout: 5) { process == nil }
    }

    @Test func commandsStartedByTheScriptEndWithIt() async throws {
        let root = try makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let (plugin, script) = try makePlugin(in: root, packaged: false, "echo $$ > \"$0.parent\"\nsleep 30 &\necho $! > \"$0.pid\"\nwait")
        let child = try await waitForStart(script)
        plugin.terminate()
        try await waitForPluginCondition(timeout: 5) { !isAlive(child) }
    }

    private static let cron = "# <swiftbar.schedule>0 0 1 1 *</swiftbar.schedule>"

    /// Interval, cron, and never refreshing plugins, as metadata and the interval in the file name.
    @Test(arguments: [false, true], [("", "1h"), (cron, "1h"), ("", "never")])
    func runInterruptedBySleepRunsAgainOnWake(packaged: Bool, schedule: (metadata: String, interval: String)) async throws {
        let root = try makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let (plugin, script) = try makePlugin(in: root, packaged: packaged, metadata: schedule.metadata, interval: schedule.interval,
                                              "echo run >> \"$0.runs\"\n" + Self.stubborn)
        defer { plugin.terminate() }
        func runs() -> String? { try? String(contentsOfFile: script.path + ".runs", encoding: .utf8) }
        let pid = try await waitForStart(script)
        let interrupted = plugin.operation
        plugin.terminate()
        plugin.terminate()
        try await waitForPluginOperation(interrupted)
        #expect(!isAlive(pid))
        #expect(runs() == "run\n", "A stopped plugin must stay stopped until it is started")

        try Data().write(to: URL(fileURLWithPath: script.path + ".quick"))
        plugin.start()
        try #require(plugin.operation !== interrupted)
        #expect(plugin.lastRefreshReason == .WakeFromSleep)
        try await waitForPluginOperation(plugin.operation)
        #expect(plugin.content == "quick\n")
        #expect(runs() == "run\nrun\n")

        // The repeated run completed, so the next wake follows the schedule again.
        guard schedule.interval != "never" else { return }
        let completed = plugin.operation
        plugin.terminate()
        plugin.start()
        #expect(plugin.operation === completed)
        #expect(runs() == "run\nrun\n")
    }

    @Test(arguments: [false, true]) func queuedRunInterruptedBySleepRunsOnWakeUnlessDisabled(packaged: Bool) async throws {
        let root = try makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let (plugin, script) = try makePlugin(in: root, packaged: packaged, "echo run >> \"$0.runs\"\n")
        defer {
            plugin.terminate()
            PreferencesStore.shared.disabledPlugins.removeAll { $0 == plugin.id }
        }
        func runs() -> String? { try? String(contentsOfFile: script.path + ".runs", encoding: .utf8) }
        try await waitForPluginOperation(plugin.operation)
        let queue = OperationQueue()
        (plugin as? ExecutablePlugin)?.invokeQueue = queue
        (plugin as? PackagedPlugin)?.invokeQueue = queue

        queue.isSuspended = true
        plugin.refresh(reason: .MenuAction)
        plugin.terminate()
        queue.isSuspended = false
        plugin.start()
        try await waitForPluginOperation(plugin.operation)
        #expect(runs() == "run\nrun\n")

        queue.isSuspended = true
        plugin.refresh(reason: .MenuAction)
        plugin.terminate()
        plugin.disable()
        PreferencesStore.shared.disabledPlugins.removeAll { $0 == plugin.id }
        let disabled = plugin.operation
        queue.isSuspended = false
        plugin.start()
        #expect(plugin.operation === disabled)
        try await waitForPluginCondition { queue.operationCount == 0 }
        #expect(runs() == "run\nrun\n")
    }

    @Test(arguments: [false, true]) func cancelledQueuedRunNeverLaunches(packaged: Bool) async throws {
        let root = try makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let (plugin, script) = try makePlugin(in: root, packaged: packaged, "echo run >> \"$0.runs\"\n")
        defer { plugin.terminate() }
        try await waitForPluginOperation(plugin.operation)
        let queue = OperationQueue()
        queue.isSuspended = true
        (plugin as? ExecutablePlugin)?.invokeQueue = queue
        (plugin as? PackagedPlugin)?.invokeQueue = queue
        for _ in 0 ..< 5 { plugin.refresh(reason: .MenuAction) }
        plugin.terminate()
        queue.isSuspended = false
        try await waitForPluginCondition { queue.operationCount == 0 }
        #expect(try String(contentsOfFile: script.path + ".runs", encoding: .utf8) == "run\n")
    }

    @Test(arguments: [false, true]) func timeoutEndsTheRunAndKeepsTheSchedule(packaged: Bool) async throws {
        let root = try makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let (plugin, script) = try makePlugin(in: root, packaged: packaged, metadata: "# <swiftbar.timeout>0.5</swiftbar.timeout>",
                                              interval: "100ms", Self.stubborn)
        defer { plugin.terminate() }
        let pid = try await waitForStart(script)
        try await waitForPluginCondition(timeout: 5) { plugin.lastState == .Failed }
        #expect(!isAlive(pid))
        #expect(plugin.content == nil)
        #expect((plugin.error as? ScriptTimeoutError)?.timeout == 0.5)
        #expect(PluginErrorView(plugin: plugin).errorMessage().contains("0.5"))
        try Data().write(to: URL(fileURLWithPath: script.path + ".quick"))
        try await waitForPluginCondition(timeout: 5) { plugin.content == "quick\n" }
        #expect(plugin.error == nil)
        #expect(plugin.lastRefreshReason == .Schedule)
    }

    @Test func timeoutAppliesToRunsOnTheMainThread() async throws {
        let root = try makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let (plugin, script) = try makePlugin(in: root, packaged: false, metadata: "# <swiftbar.timeout>0.3</swiftbar.timeout>",
                                              "[ -e \"$0.slow\" ] && sleep 30\necho ok")
        defer { plugin.terminate() }
        try await waitForPluginOperation(plugin.operation)
        #expect(plugin.content == "ok\n")
        try Data().write(to: URL(fileURLWithPath: script.path + ".slow"))
        let start = Date()
        #expect(plugin.invoke() == nil)
        #expect(Date().timeIntervalSince(start) < 5)
        #expect(plugin.error is ScriptTimeoutError)
    }

    @Test func disablingTheTimerClearsTheCronTimer() async throws {
        let root = try makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let (timed, _) = try makePlugin(in: root, packaged: false, metadata: "# <swiftbar.schedule>0 0 1 1 *</swiftbar.schedule>", "echo ok")
        let plugin = try #require(timed as? ExecutablePlugin)
        defer { plugin.terminate() }
        try await waitForPluginCondition { plugin.cronTimer != nil }
        let timer = try #require(plugin.cronTimer)
        plugin.disableTimer()
        #expect(!timer.isValid)
        #expect(plugin.cronTimer == nil)
    }

    @Test func packageVariablesReachTheScriptAndItsMenuActions() async throws {
        let root = try makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let (plugin, _) = try makePlugin(in: root, packaged: true, "printf '%s\\n' \"$PACKAGE_DIR\" \"$PACKAGE_LIB_DIR\" \"$PACKAGE_BIN_DIR\" \"$PACKAGE_ASSETS_DIR\" \"$PACKAGE_RESOURCES_DIR\"")
        defer { plugin.terminate() }
        try await waitForPluginOperation(plugin.operation)
        let package = root.appendingPathComponent("run.swiftbar").path
        let expected = [package, package + "/lib", package + "/bin", package + "/assets", package + "/resources"]
        #expect(plugin.content == expected.joined(separator: "\n") + "\n")
        let erased: any Plugin = plugin
        let environment = erased.env
        #expect(environment["PACKAGE_LIB_DIR"] == package + "/lib")
        #expect(environment["SWIFTBAR_PLUGIN_PACKAGE_PATH"] == package)
    }

    @Test(arguments: [false, true]) func refreshParametersOverrideDefaultsButNotSavedValues(packaged: Bool) async throws {
        let root = try makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let (plugin, script) = try makePlugin(in: root, packaged: packaged, metadata: """
        # <swiftbar.environment>[TAGGED=tag, PLAIN=plain]</swiftbar.environment>
        # <xbar.var>string(UNSAVED="default"): Unsaved.</xbar.var>
        # <xbar.var>string(SAVED="default"): Saved.</xbar.var>
        """, "echo \"$TAGGED $PLAIN $UNSAVED $SAVED $EXTRA\"")
        defer { plugin.terminate() }
        PluginVariableStorage.saveUserValues(["SAVED": "user", "UNKNOWN": "ignored"], pluginFile: script.path)
        try await waitForPluginOperation(plugin.operation)
        plugin.refreshEnv = ["TAGGED": "url", "UNSAVED": "url", "SAVED": "url", "EXTRA": "url"]
        plugin.refresh(reason: .URLScheme)
        try await waitForPluginOperation(plugin.operation)
        #expect(plugin.content == "url plain url user url\n")
        plugin.refresh(reason: .MenuAction)
        try await waitForPluginOperation(plugin.operation)
        #expect(plugin.content == "tag plain default user \n")
    }

    @Test func pluginBecomesExecutableWithoutTouchingOtherModeBits() async throws {
        let root = try makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let target = try makeTestScript("target's (1).sh", in: root, permissions: 0o640,
                                        "# <swiftbar.runInBash>false</swiftbar.runInBash>\necho ok")
        let link = root.appendingPathComponent("link.sh")
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: target)
        let plugin = ExecutablePlugin(fileURL: link, createSupportDirectories: false)
        defer { plugin.terminate() }
        #expect(try FileManager.default.attributesOfItem(atPath: target.path)[.posixPermissions] as? Int == 0o751)
        try await waitForPluginOperation(plugin.operation)
        #expect(plugin.content == "ok\n")

        let executable = try makeTestScript("executable.sh", in: root, permissions: 0o700, "echo ok")
        plugin.makeScriptExecutable(file: executable.path)
        #expect(try FileManager.default.attributesOfItem(atPath: executable.path)[.posixPermissions] as? Int == 0o700)
    }
}

@MainActor
@Suite(.serialized)
struct StreamableIdentityTests {
    private static let body = """
    # <swiftbar.type>Streamable</swiftbar.type>
    # <swiftbar.runInBash>false</swiftbar.runInBash>
    echo ready
    exec 0<&-
    touch "$0.closed"
    sleep 20
    """

    private func makeStreamables(_ name: String, in root: URL) throws -> [URL] {
        try ["one", "two"].map {
            let directory = root.appendingPathComponent($0)
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            return try makeTestScript(name, in: directory, Self.body)
        }
    }

    @Test func sameNamedPluginsStayApartAndKeepTheirSavedState() throws {
        let root = try makeTemporaryDirectory()
        let prefs = PreferencesStore.shared
        let name = "\(UUID().uuidString).sh"
        let positionKey = "NSStatusItem Preferred Position "
        let urls = try makeStreamables(name, in: root)
        prefs.disabledPlugins.append(name)
        UserDefaults.standard.set(321, forKey: positionKey + name)
        var plugins: [StreamablePlugin] = []
        defer {
            plugins.forEach { $0.terminate() }
            prefs.disabledPlugins.removeAll { $0 == name || $0.hasPrefix(root.path) }
            for id in [name] + urls.map(\.path) { UserDefaults.standard.removeObject(forKey: positionKey + id) }
            try? FileManager.default.removeItem(at: root)
        }

        plugins = try urls.map { try #require(StreamablePlugin(fileURL: $0, createSupportDirectories: false)) }
        #expect(plugins.map(\.id) == urls.map(\.path))
        #expect(plugins.allSatisfy { !$0.enabled })
        #expect(!prefs.disabledPlugins.contains(name))
        for url in urls { #expect(UserDefaults.standard.integer(forKey: positionKey + url.path) == 321) }

        // Enabling sticks when the file is loaded again.
        plugins[0].enable()
        let reloaded = try #require(StreamablePlugin(fileURL: urls[0], createSupportDirectories: false))
        plugins.append(reloaded)
        #expect(reloaded.enabled)
        #expect(!plugins[1].enabled)
    }

    @Test func laterPluginDoesNotInheritTheDisabledStateOfItsFileName() throws {
        let root = try makeTemporaryDirectory()
        let prefs = PreferencesStore.shared
        let name = "\(UUID().uuidString).sh"
        let urls = try makeStreamables(name, in: root)
        let hidden = root.appendingPathComponent(".hidden")
        try FileManager.default.moveItem(at: urls[1].deletingLastPathComponent(), to: hidden)
        prefs.disabledPlugins.append(name)
        let manager = TestDirectoryPluginManager(pluginDirectoryURL: root)
        manager.diagnosticsDirectoryURL = nil
        defer {
            manager.directoryObserver = nil
            manager.unloadPlugins(manager.plugins, clearDisabledState: false)
            manager.barItem.hide()
            prefs.disabledPlugins.removeAll { $0 == name || $0.contains(root.lastPathComponent) }
            try? FileManager.default.removeItem(at: root)
        }
        manager.loadPlugins()
        #expect(manager.plugins.map(\.enabled) == [false])

        try FileManager.default.moveItem(at: hidden, to: urls[1].deletingLastPathComponent())
        manager.loadPlugins()
        #expect(Dictionary(uniqueKeysWithValues: manager.plugins.map { (($0.file as NSString).pathComponents.suffix(2).first!, $0.enabled) }) == ["one": false, "two": true])
    }

    @Test func urlSchemeStillFindsThePluginByFileName() throws {
        let root = try makeTemporaryDirectory()
        let name = "\(UUID().uuidString).sh"
        let url = try makeStreamables(name, in: root)[0]
        let plugin = try #require(StreamablePlugin(fileURL: url, createSupportDirectories: false))
        let manager = TestDirectoryPluginManager(pluginDirectoryURL: root)
        defer {
            plugin.terminate()
            manager.plugins.removeAll()
            try? FileManager.default.removeItem(at: root)
        }
        manager.plugins = [plugin]
        #expect(manager.getPluginByNameOrID(identifier: name) === plugin)
        #expect(manager.getPluginByNameOrID(identifier: url.path) === plugin)
    }

    @Test func writingToAClosedInputThrows() async throws {
        let root = try makeTemporaryDirectory()
        let url = try makeStreamables("closed.sh", in: root)[0]
        let plugin = try #require(StreamablePlugin(fileURL: url, createSupportDirectories: false))
        defer {
            plugin.terminate()
            try? FileManager.default.removeItem(at: root)
        }
        try await waitForPluginCondition { FileManager.default.fileExists(atPath: url.path + ".closed") }
        #expect(throws: (any Error).self) { try plugin.writeStdin("nobody reads this") }
        #expect(plugin.lastState == .Streaming)
    }

    @Test(arguments: [0, 1], [false, true])
    func endedStreamReleasesItsPipes(status: Int, childKeepsOutput: Bool) async throws {
        let root = try makeTemporaryDirectory()
        // The reader only sees the end of its input once SwiftBar has closed the pipe.
        // What it prints afterwards must still be read, or it would be killed by SIGPIPE.
        let url = try makeTestScript("ended.sh", in: root, """
        # <swiftbar.type>Streamable</swiftbar.type>
        # <swiftbar.runInBash>false</swiftbar.runInBash>
        exec 3<&0
        (cat <&3 >/dev/null; head -c 300000 /dev/zero && touch "$0.closed") \(childKeepsOutput ? "" : ">/dev/null 2>&1") &
        echo ready
        exit \(status)
        """)
        let plugin = try #require(StreamablePlugin(fileURL: url, createSupportDirectories: false))
        defer {
            plugin.terminate()
            try? FileManager.default.removeItem(at: root)
        }
        try await waitForPluginCondition { FileManager.default.fileExists(atPath: url.path + ".closed") }
        #expect(plugin.lastState == (status == 0 ? .Streaming : .Failed))
        #expect(plugin.content == (status == 0 ? "ready\n" : nil))
    }

    @Test func pluginDisabledAtLaunchGetsItsSupportDirectoriesWhenEnabled() throws {
        let root = try makeTemporaryDirectory()
        let url = try makeStreamables("\(UUID().uuidString).sh", in: root)[0]
        PreferencesStore.shared.disabledPlugins.append(url.path)
        let plugin = try #require(StreamablePlugin(fileURL: url))
        let directories = [plugin.cacheDirectoryPath, plugin.dataDirectoryPath]
        defer {
            plugin.terminate()
            PreferencesStore.shared.disabledPlugins.removeAll { $0 == url.path }
            for directory in directories + [root.path] { try? FileManager.default.removeItem(atPath: directory) }
        }
        for directory in directories { #expect(!FileManager.default.fileExists(atPath: directory)) }
        plugin.enable()
        for directory in directories { #expect(FileManager.default.fileExists(atPath: directory)) }
    }
}

@MainActor
@Suite(.serialized)
struct ShortcutAndEphemeralPluginTests {
    private func makeShortcutPlugin(_ interval: String = "1h") -> ShortcutPlugin {
        let plugin = ShortcutPlugin(PersistentShortcutPlugin(id: UUID().uuidString, name: "s", shortcut: "SwiftBar test: missing shortcut",
                                                             repeatString: interval, cronString: ""))
        plugin.operation?.cancel()
        return plugin
    }

    @Test func enabledFollowsThePreferences() throws {
        let prefs = PreferencesStore.shared
        let plugin = makeShortcutPlugin()
        defer {
            plugin.operation?.cancel()
            plugin.terminate()
            prefs.disabledPlugins.removeAll { $0 == plugin.id }
        }
        var changes = 0
        let cancellable = plugin.objectWillChange.sink { changes += 1 }
        defer { cancellable.cancel() }
        #expect(plugin.enabled)
        plugin.disable()
        #expect(!plugin.enabled)
        #expect(changes == 1)
        let stopped = plugin.operation
        plugin.refresh(reason: .MenuAction)
        #expect(plugin.operation === stopped)
        plugin.enable()
        #expect(plugin.enabled)
        #expect(plugin.operation !== stopped)
        #expect(changes == 2)
        prefs.disabledPlugins.append(plugin.id)
        #expect(!plugin.enabled)
        #expect(changes == 3)
    }

    @Test func refreshIntervalHasToBePositive() {
        for (interval, expected) in [("0s", pluginNeverUpdateInterval), ("0m", pluginNeverUpdateInterval), ("5m", 300)] {
            let plugin = makeShortcutPlugin(interval)
            #expect(plugin.updateInterval == expected)
            plugin.terminate()
        }
        if #available(macOS 12, *) {
            for value in ["", "0", "00", "-1", "1.5", "½", "x"] { #expect(!AddShortcutPluginView.isValidRefreshValue(value)) }
            #expect(AddShortcutPluginView.isValidRefreshValue("15"))
        }
    }

    @Test(arguments: [Double.nan, .infinity, -.infinity, -5, 0]) func invalidExitTimeMeansNever(exitAfter: Double) async throws {
        let plugin = EphemeralPlugin(id: UUID().uuidString, content: "x", exitAfter: exitAfter)
        #expect(plugin.cancellable.isEmpty)
        plugin.updateInterval = 60
        #expect(plugin.cancellable.count == 1)
        plugin.updateInterval = exitAfter
        #expect(plugin.cancellable.isEmpty)
        #expect(plugin.updateInterval == 0)
    }

    @Test func expiryIsDeliveredOnTheMainThread() async throws {
        let previousManager = delegate.pluginManager
        let manager = ExpiryRecordingManager()
        delegate.pluginManager = manager
        defer { delegate.pluginManager = previousManager }
        let plugin = EphemeralPlugin(id: UUID().uuidString, content: "x", exitAfter: 0.05)
        try await waitForPluginCondition { !manager.expiries.current.isEmpty }
        #expect(manager.expiries.current == [true])
        #expect(plugin.cancellable.isEmpty)
    }

    @Test func errorViewExplainsOtherErrors() {
        let plugin = TestPlugin(id: "error", file: "error.sh", type: .Streamable)
        #expect(PluginErrorView(plugin: plugin).errorMessage() == "none")
        plugin.error = CocoaError(.fileWriteUnknown)
        #expect(PluginErrorView(plugin: plugin).errorMessage() == CocoaError(.fileWriteUnknown).localizedDescription)
        plugin.error = ShellOutError(terminationStatus: 1, errorData: Data("broken\n".utf8), outputData: Data())
        #expect(PluginErrorView(plugin: plugin).errorMessage() == "broken")
    }
}

private final class ExpiryRecordingManager: PluginManager {
    let expiries = LockedValue<[Bool]>([])

    override func pluginsDidChange() {}
    override func setEphemeralPlugin(pluginId _: PluginID, content _: String, exitAfter _: Double = 0, isFromLink _: Bool = false) {
        _ = expiries.exchange(expiries.current + [Thread.isMainThread])
    }
}
