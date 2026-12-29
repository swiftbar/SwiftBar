import Combine
import Foundation
import os

/// Represents a packaged plugin — a `.swiftbar` directory containing a main
/// executable script (`plugin.*`) alongside supporting files (libraries, assets, etc.).
class PackagedPlugin: TimerArmingPlugin {
    var id: PluginID
    var type: PluginType = .Executable
    var name: String
    var file: String
    let packageDirectory: URL
    let mainExecutable: URL
    var urlSchemeFileName: String? { packageDirectory.lastPathComponent }
    var supportDirectoryName: String {
        packageDirectory.lastPathComponent
    }

    var updateInterval: Double = pluginNeverUpdateInterval
    var refreshEnv: [String: String] = [:]

    private var _metadata: PluginMetadata?
    private let metadataQueue = DispatchQueue(label: "com.ameba.SwiftBar.PackagedPlugin.metadata", attributes: .concurrent)

    var metadata: PluginMetadata? {
        get {
            metadataQueue.sync { _metadata }
        }
        set {
            metadataQueue.async(flags: .barrier) { [weak self] in
                self?._metadata = newValue
            }
        }
    }

    var lastUpdated: Date?
    var lastState: PluginState
    var lastRefreshReason: PluginRefreshReason = .FirstLaunch
    var contentUpdatePublisher = PassthroughSubject<String?, Never>()
    var operation: Operation?

    private let contentStorage = LockedValue<String?>("...")
    var content: String? {
        get { contentStorage.current }
        set {
            let oldValue = contentStorage.exchange(newValue)
            guard newValue != oldValue || PluginRefreshReason.manualReasons().contains(lastRefreshReason) else { return }
            contentUpdatePublisher.send(newValue)
        }
    }

    var error: Error?
    var debugInfo = PluginDebugInfo()

    lazy var invokeQueue: OperationQueue = delegate.pluginManager.pluginInvokeQueue

    var updateTimerPublisher: Timer.TimerPublisher {
        Timer.TimerPublisher(interval: updateInterval, runLoop: .main, mode: .common)
    }

    var cronTimer: Timer?

    var cancellable: Set<AnyCancellable> = []
    var timerGeneration: UInt = 0
    var timerArmingEnabled = true
    /// Set when terminate() ended a run before it finished, so that start() repeats it.
    private var wasInterrupted = false

    let prefs = PreferencesStore.shared

    // MARK: - Initialization

    /// Initialize with a `.swiftbar` directory URL.
    init?(packageDirectory: URL, createSupportDirectories: Bool = true) {
        guard packageDirectory.isSwiftBarPackage else {
            os_log("Directory %{public}@ is not a valid packaged plugin (must end with .swiftbar)",
                   log: Log.plugin, type: .error, packageDirectory.path)
            return nil
        }

        self.packageDirectory = packageDirectory
        name = packageDirectory.lastPathComponent.replacingOccurrences(of: ".swiftbar", with: "")
        id = packageDirectory.resolvingSymlinksInPath().path

        guard let mainExecutable = PackagedPlugin.findMainExecutable(in: packageDirectory) else {
            os_log("Failed to find plugin.* entry point in packaged plugin %{public}@",
                   log: Log.plugin, type: .error, packageDirectory.path)
            return nil
        }

        self.mainExecutable = mainExecutable
        file = mainExecutable.path
        lastState = .Loading

        makeScriptExecutable(file: file)
        refreshPluginMetadata()

        if metadata?.type == .Streamable {
            os_log("Ignoring unsupported streamable metadata for packaged plugin %{public}@",
                   log: Log.plugin, type: .info, packageDirectory.path)
        }

        let nameComponents = mainExecutable.lastPathComponent.components(separatedBy: ".")
        if metadata?.nextDate == nil, nameComponents.count > 2 {
            updateInterval = nameComponents.dropFirst()
                .compactMap { parseRefreshInterval(intervalStr: $0, baseUpdateinterval: updateInterval) }
                .reduce(updateInterval, min)
        }

        if createSupportDirectories {
            createSupportDirs()
        }
        os_log("Initialized packaged plugin\n%{public}@", log: Log.plugin, description)
        refresh(reason: .FirstLaunch)
    }

    // MARK: - Entry Point Discovery

    /// Finds the `plugin.*` entry point inside a `.swiftbar` directory.
    static func findMainExecutable(in directory: URL) -> URL? {
        guard directory.isSwiftBarPackage else {
            return nil
        }

        // contentsOfDirectory(at:) does not follow a directory-typed URL that is
        // a symlink (it returns ENOTDIR), so resolve the link before enumerating.
        // The `.swiftbar` extension check above already used the unresolved URL.
        let fileManager = FileManager.default
        let enumerationURL = directory.resolvingSymlinksInPath()
        let contents: [URL]
        do {
            contents = try fileManager.contentsOfDirectory(at: enumerationURL, includingPropertiesForKeys: nil)
        } catch {
            os_log("Failed to read packaged plugin directory %{public}@: %{public}@",
                   log: Log.plugin, type: .error, directory.path, error.localizedDescription)
            return nil
        }

        var candidates = contents.filter { url in
            var isDir: ObjCBool = false
            guard fileManager.fileExists(atPath: url.path, isDirectory: &isDir), !isDir.boolValue else {
                return false
            }
            return url.lastPathComponent.hasPrefix("plugin.")
        }

        // Prefer already-executable files, break ties alphabetically for determinism
        candidates.sort {
            let exec0 = fileManager.isExecutableFile(atPath: $0.path)
            let exec1 = fileManager.isExecutableFile(atPath: $1.path)
            if exec0 != exec1 { return exec0 && !exec1 }
            return $0.lastPathComponent < $1.lastPathComponent
        }

        if let pluginFile = candidates.first {
            // Keep the caller's package path (including a `.swiftbar` symlink)
            // as the public identity of the entry point. Returning the resolved
            // target path would make sync treat the same package as a new plugin
            // on every directory scan.
            let entryPoint = directory.appendingPathComponent(pluginFile.lastPathComponent)
            os_log("Found plugin entry point: %{public}@", log: Log.plugin, type: .debug, entryPoint.path)
            return entryPoint
        }

        os_log("No plugin.* entry point found in %{public}@", log: Log.plugin, type: .error, directory.path)
        return nil
    }

    // MARK: - Plugin Protocol

    func enableTimer() {
        if let nextDate = metadata?.nextDate {
            cronTimer?.invalidate()
            cronTimer = Timer(fireAt: nextDate, interval: 0, target: self,
                              selector: #selector(scheduledContentUpdate), userInfo: nil, repeats: false)
            if let cronTimer {
                RunLoop.main.add(cronTimer, forMode: .common)
            }
            return
        }
        guard cancellable.isEmpty else { return }
        updateTimerPublisher
            .autoconnect()
            .receive(on: DispatchQueue.main)
            .sink(receiveValue: { [weak self] _ in
                self?.refresh(reason: .Schedule, reloadMetadata: false)
            }).store(in: &cancellable)
    }

    func disableTimer() {
        cancellable.forEach { $0.cancel() }
        cancellable.removeAll()
        cronTimer?.invalidate()
        cronTimer = nil
    }

    func disable() {
        lastState = .Disabled
        // Values for a run that was requested do not apply to a later one.
        refreshEnv.removeAll()
        stopTimerArming()
        disableTimer()
        operation?.cancel()
        wasInterrupted = false
        prefs.disabledPlugins.append(id)
    }

    func terminate() {
        stopTimerArming()
        disableTimer()
        if let operation, !operation.isFinished, !operation.isCancelled {
            wasInterrupted = true
        }
        operation?.cancel()
    }

    func enable() {
        prefs.disabledPlugins.removeAll(where: { $0 == id })
        refresh(reason: .FirstLaunch)
    }

    func start() {
        beginTimerArmingCycle()
        // lastUpdated already counts the interrupted run, so the schedule would skip it.
        if wasInterrupted {
            refresh(reason: .WakeFromSleep)
            return
        }
        if lastUpdated != nil {
            if let metadata, metadata.nextDate != nil {
                refreshPluginMetadata()
                enableTimer()
            } else if updateInterval > 0, updateInterval < pluginNeverUpdateInterval {
                if needsWakeRefresh(at: Date()) {
                    refresh(reason: .WakeFromSleep)
                } else {
                    enableTimer()
                }
            } else {
                refresh(reason: .WakeFromSleep)
            }
        } else {
            refresh(reason: .FirstLaunch)
        }
    }

    func refresh(reason: PluginRefreshReason) {
        refresh(reason: reason, reloadMetadata: true)
    }

    private func refresh(reason: PluginRefreshReason, reloadMetadata: Bool) {
        // plugin.operation ownership is serialized on the main queue
        // (see RunPluginOperation.scheduleRetry).
        dispatchPrecondition(condition: .onQueue(.main))
        guard enabled else {
            os_log("Skipping refresh for disabled plugin\n%{public}@", log: Log.plugin, description)
            return
        }
        os_log("Requesting refresh for packaged plugin\n%{public}@", log: Log.plugin, description)
        debugInfo.addEvent(type: .PluginRefresh, value: "Requesting refresh")
        beginTimerArmingCycle()
        disableTimer()
        operation?.cancel()
        wasInterrupted = false

        if reloadMetadata { refreshPluginMetadata() }
        lastRefreshReason = reason
        operation = RunPluginOperation<PackagedPlugin>(plugin: self, queue: invokeQueue)
        invokeQueue.addOperation(operation!)
    }

    func invoke() -> String? {
        prepareInvocation(run: ScriptRun(timeout: metadata?.timeout), isCurrent: { true })()
    }

    func prepareInvocation(run: ScriptRun, isCurrent: @escaping () -> Bool) -> () -> String? {
        onPluginMain {
            let environment = env
            let runInBash = metadata?.shouldRunInBash ?? true
            let command = mainExecutable.path
            let directory = packageDirectory.path
            return prepareInvocation(isCurrent: isCurrent, run: run) {
                do {
                    let output = try runScript(to: command, env: environment, workingDirectory: directory, runInBash: runInBash, launchProcess: run.launch)
                    return PluginInvocationResult(content: output.out, errorOutput: output.err)
                } catch {
                    return PluginInvocationResult(error: error, message: (error as? ShellOutError)?.message ?? error.localizedDescription)
                }
            }
        }
    }

    @objc func scheduledContentUpdate() {
        refresh(reason: .Schedule)
    }

    // MARK: - Environment

    var env: [String: String] {
        func path(of directory: String) -> String {
            packageDirectory.appendingPathComponent(directory, isDirectory: true).path
        }
        return buildEnvironment(adding: [
            Environment.Variables.swiftBarPluginPackagePath.rawValue: packageDirectory.path,
            Environment.Variables.packageDir.rawValue: packageDirectory.path,
            Environment.Variables.packageLibDir.rawValue: path(of: "lib"),
            Environment.Variables.packageBinDir.rawValue: path(of: "bin"),
            Environment.Variables.packageAssetsDir.rawValue: path(of: "assets"),
            Environment.Variables.packageResourcesDir.rawValue: path(of: "resources"),
        ])
    }
}
