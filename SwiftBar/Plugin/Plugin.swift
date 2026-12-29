import Combine
import Foundation
import os

/// Update interval value that effectively means "never refresh automatically".
/// Used as the default for plugins that are not on a timed schedule.
let pluginNeverUpdateInterval: Double = 60 * 60 * 24 * 100

enum PluginType: String {
    case Executable
    case Streamable
    case Shortcut
    case Ephemeral

    static var debugable: [Self] {
        [.Executable, .Streamable]
    }

    static var runnableInTerminal: [Self] {
        [.Executable, .Streamable]
    }

    static var disableable: [Self] {
        [.Executable, .Streamable, .Shortcut]
    }
}

enum PluginState {
    case Loading
    case Streaming
    case Success
    case Failed
    case Disabled
}

enum PluginRefreshReason: String {
    case FirstLaunch
    case Schedule
    case MenuAction
    case RefreshAllMenu
    case RefreshAllURLScheme
    case URLScheme
    case Shortcut
    case DebugView
    case NotificationAction
    case PluginSettings
    case MenuOpen
    case WakeFromSleep

    static func manualReasons() -> [Self] {
        [
            .MenuAction,
            .RefreshAllMenu,
            .RefreshAllURLScheme,
            .URLScheme,
            .Shortcut,
            .NotificationAction,
            .PluginSettings,
            .DebugView,
            .MenuOpen,
        ]
    }
}

typealias PluginID = String

protocol Plugin: AnyObject {
    var id: PluginID { get }
    var supportDirectoryName: String { get }
    var type: PluginType { get }
    var name: String { get }
    var file: String { get }
    var urlSchemeFileName: String? { get }
    var enabled: Bool { get }
    var metadata: PluginMetadata? { get set }
    var contentUpdatePublisher: PassthroughSubject<String?, Never> { get set }
    var updateInterval: Double { get }
    var lastUpdated: Date? { get set }
    var lastState: PluginState { get set }
    var lastRefreshReason: PluginRefreshReason { get set }
    /// Most recent refresh-initiated run, kept so a newer refresh (or a
    /// menu-open refresh) can cancel it before starting its own run.
    var operation: Operation? { get set }
    var content: String? { get set }
    var error: Error? { get set }
    var debugInfo: PluginDebugInfo { get set }
    var refreshEnv: [String: String] { get set }
    var env: [String: String] { get }
    func refresh(reason: PluginRefreshReason)
    func enable()
    func disable()
    func start()
    func terminate()
    func invoke() -> String?
    /// Capture mutable request state before an invocation enters the worker queue.
    /// Stopping `run` ends the script it launched, or keeps it from launching at all.
    func prepareInvocation(run: ScriptRun, isCurrent: @escaping () -> Bool) -> () -> String?
    func makeScriptExecutable(file: String)
    func refreshPluginMetadata()
    func writeStdin(_ input: String) throws
}

/// A plugin that manages its own refresh timer.
///
/// Conforming types can be generically re-armed by `RunPluginOperation`
/// after each invocation, without the caller knowing the concrete plugin type.
protocol TimerArmingPlugin: Plugin {
    var timerGeneration: UInt { get set }
    var timerArmingEnabled: Bool { get set }
    func enableTimer()
}

extension TimerArmingPlugin {
    func beginTimerArmingCycle() {
        timerArmingEnabled = true
        timerGeneration &+= 1
    }

    func stopTimerArming() {
        timerArmingEnabled = false
        timerGeneration &+= 1
    }
}

extension Plugin {
    func prepareInvocation(run _: ScriptRun, isCurrent: @escaping () -> Bool) -> () -> String? {
        { [weak self] in
            guard isCurrent() else { return nil }
            return self?.invoke()
        }
    }

    var urlSchemeFileName: String? {
        guard type == .Executable || type == .Streamable else { return nil }
        return (file as NSString).lastPathComponent
    }

    var description: String {
        """
        id: \(id)
        type: \(type)
        name: \(name)
        path: \(file)
        """
    }

    var isStale: Bool {
        isStale(at: Date(), lastWakeDate: Environment.shared.lastWakeDate)
    }

    /// Check if plugin has timed updates and hasn't updated within 2x the interval.
    ///
    /// The refresh scheduler is paused while the machine sleeps, so a plugin has
    /// no chance to update during that gap. Staleness is therefore measured from
    /// the last wake when it is more recent than the last update — a plugin only
    /// counts as stale once it misses updates while the machine is awake.
    func isStale(at date: Date, lastWakeDate: Date?) -> Bool {
        guard updateInterval > 0,
              updateInterval < pluginNeverUpdateInterval,
              let lastUpdated
        else {
            return false
        }

        var referenceDate = lastUpdated
        if let lastWakeDate, lastWakeDate > referenceDate {
            referenceDate = lastWakeDate
        }

        let timeSinceLastUpdate = date.timeIntervalSince(referenceDate)
        return timeSinceLastUpdate > (updateInterval * 2)
    }

    /// Whether a wake-from-sleep start must run the plugin immediately
    /// instead of only rearming its timer.
    ///
    /// A plugin whose last run failed always refreshes on wake: a failed
    /// wake attempt records `lastUpdated`, and when the machine sleeps
    /// again mid-retry the pending retry is invalidated — judging by
    /// recency alone would leave the failure unresolved until the next
    /// regular interval.
    func needsWakeRefresh(at date: Date) -> Bool {
        if lastState == .Failed { return true }
        guard let lastUpdated else { return true }
        return date > lastUpdated.addingTimeInterval(updateInterval)
    }

    var prefs: PreferencesStore {
        PreferencesStore.shared
    }

    var enabled: Bool {
        !prefs.disabledPlugins.contains(id)
    }

    func makeScriptExecutable(file: String) {
        guard prefs.makePluginExecutable, !FileManager.default.isExecutableFile(atPath: file) else { return }
        var info = stat()
        guard stat(file, &info) == 0, chmod(file, info.st_mode & 0o7777 | 0o111) == 0 else {
            os_log("Failed to make plugin executable %{public}@: %{public}@",
                   log: Log.plugin, type: .error, file, String(cString: strerror(errno)))
            return
        }
    }

    func refreshPluginMetadata() {
        os_log("Refreshing plugin metadata \n%{public}@", log: Log.plugin, file)
        let url = URL(fileURLWithPath: file)

        // Parse metadata in a thread-safe way
        var newMetadata: PluginMetadata?
        var scriptVariables: [PluginVariable] = []

        // Always parse from script first to get variables (they're only defined in the script)
        if let script = try? String(contentsOf: url) {
            let scriptMetadata = PluginMetadata.parser(script: script)
            newMetadata = scriptMetadata
            scriptVariables = scriptMetadata.variables
        }

        // If there's metadata in extended attributes, use it but preserve variables from script
        if let md = PluginMetadata.parser(fileURL: url) {
            md.variables = scriptVariables
            newMetadata = md
        }

        // Only update if we got new metadata
        if let newMetadata = newMetadata {
            metadata = newMetadata
        }
    }

    /// Support directories retain the pre-2.1 file-name contract independently
    /// of the plugin ID. Duplicate file names therefore share support storage,
    /// while resolved absolute IDs continue to distinguish the plugins themselves.
    var supportDirectoryName: String {
        (file as NSString).lastPathComponent
    }

    func supportDirectory(in baseDirectory: URL?) -> URL? {
        guard let baseDirectory,
              !supportDirectoryName.isEmpty,
              supportDirectoryName != ".",
              supportDirectoryName != "..",
              !supportDirectoryName.contains("/"),
              !supportDirectoryName.unicodeScalars.contains("\0")
        else {
            return nil
        }
        return baseDirectory.appendingPathComponent(supportDirectoryName, isDirectory: true)
    }

    /// Locates support data written by 2.1.x when an absolute plugin ID was
    /// mistakenly appended below the support root. This is only a recovery
    /// source; plugins are never given this path.
    func regressedSupportDirectory(in baseDirectory: URL?) -> URL? {
        guard let baseDirectory,
              id.hasPrefix("/"),
              !id.unicodeScalars.contains("\0")
        else {
            return nil
        }

        let components = id.split(separator: "/", omittingEmptySubsequences: true)
        guard !components.isEmpty,
              components.allSatisfy({ $0 != "." && $0 != ".." })
        else {
            return nil
        }

        let candidate = components.reduce(baseDirectory) {
            $0.appendingPathComponent(String($1), isDirectory: true)
        }
        let resolvedBase = baseDirectory.resolvingSymlinksInPath().standardizedFileURL.path
        let resolvedCandidate = candidate.resolvingSymlinksInPath().standardizedFileURL.path
        guard resolvedCandidate.hasPrefix(resolvedBase + "/") else { return nil }
        return candidate
    }

    func createSupportDirectory(in baseDirectory: URL?, fileManager: FileManager = .default) {
        guard let directory = supportDirectory(in: baseDirectory) else { return }

        if !fileManager.fileExists(atPath: directory.path),
           let regressedDirectory = regressedSupportDirectory(in: baseDirectory)
        {
            var isDirectory: ObjCBool = false
            if fileManager.fileExists(atPath: regressedDirectory.path, isDirectory: &isDirectory),
               isDirectory.boolValue
            {
                let stagingDirectory = baseDirectory?.appendingPathComponent(
                    ".swiftbar-support-recovery-\(UUID().uuidString)",
                    isDirectory: true
                )
                if let stagingDirectory {
                    defer { try? fileManager.removeItem(at: stagingDirectory) }
                    do {
                        try fileManager.copyItem(at: regressedDirectory, to: stagingDirectory)
                        // Publish only a complete copy and never replace a destination
                        // another launch or same-named plugin has already created.
                        if !fileManager.fileExists(atPath: directory.path) {
                            try fileManager.moveItem(at: stagingDirectory, to: directory)
                        }
                    } catch {
                        // The source remains untouched; the plugin receives a new,
                        // empty safe directory instead of a partial recovery.
                    }
                }
            }
        }

        try? fileManager.createDirectory(at: directory, withIntermediateDirectories: true, attributes: nil)
    }

    var cacheDirectory: URL? {
        supportDirectory(in: AppShared.cacheDirectory)
    }

    var cacheDirectoryPath: String {
        cacheDirectory?.path ?? ""
    }

    var dataDirectory: URL? {
        supportDirectory(in: AppShared.dataDirectory)
    }

    var dataDirectoryPath: String {
        dataDirectory?.path ?? ""
    }

    func createSupportDirs() {
        createSupportDirectory(in: AppShared.cacheDirectory)
        createSupportDirectory(in: AppShared.dataDirectory)
    }

    var env: [String: String] {
        buildEnvironment()
    }

    func buildEnvironment(adding additionalVariables: [String: String] = [:]) -> [String: String] {
        var pluginEnv = [
            Environment.Variables.swiftBarPluginPath.rawValue: file,
            Environment.Variables.osAppearance.rawValue: AppShared.isDarkTheme ? "Dark" : "Light",
            Environment.Variables.swiftBarPluginCachePath.rawValue: cacheDirectoryPath,
            Environment.Variables.swiftBarPluginDataPath.rawValue: dataDirectoryPath,
            Environment.Variables.swiftBarPluginRefreshReason.rawValue: lastRefreshReason.rawValue,
        ]

        pluginEnv.merge(additionalVariables) { _, new in new }

        // Add metadata environment (contains defaults from script parsing)
        metadata?.environment.forEach { k, v in
            pluginEnv[k] = v
        }

        // Add xbar.var defaults, which win over the swiftbar.environment tag
        let variables = metadata?.variables ?? []
        pluginEnv.merge(PluginVariableStorage.buildEnvironment(variables: variables, userValues: [:])) { _, new in new }

        // Add refreshEnv (values passed for a single run, e.g. URL parameters)
        for (k, v) in refreshEnv {
            pluginEnv[k] = v
        }
        refreshEnv.removeAll()

        // Add the values the user saved for xbar.var variables LAST - they must take final precedence
        if !variables.isEmpty {
            let userValues = PluginVariableStorage.loadUserValues(pluginFile: file)
            for variable in variables {
                pluginEnv[variable.name] = userValues[variable.name] ?? pluginEnv[variable.name]
            }
        }

        return pluginEnv
    }

    func writeStdin(_ input: String) throws {
        throw NSError(domain: "SwiftBar.Plugin", code: 1, userInfo: [NSLocalizedDescriptionKey: "Plugin type \(type.rawValue) does not support stdin input"])
    }
}
