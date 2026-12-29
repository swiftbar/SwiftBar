import Combine
import Foundation
import os

class ExecutablePlugin: TimerArmingPlugin {
    var id: PluginID
    let type: PluginType = .Executable
    let name: String
    let file: String
    var refreshEnv: [String: String] = [:]

    var updateInterval: Double = pluginNeverUpdateInterval
    private var _metadata: PluginMetadata?
    private let metadataQueue = DispatchQueue(label: "com.ameba.SwiftBar.ExecutablePlugin.metadata", attributes: .concurrent)
    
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
            // force update menu if refresh triggered manually, even if the output of the plugin didn't changed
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

    init(fileURL: URL, createSupportDirectories: Bool = true) {
        let nameComponents = fileURL.lastPathComponent.components(separatedBy: ".")
        // Use resolved path as ID to ensure uniqueness even with symlinks
        id = fileURL.resolvingSymlinksInPath().path
        name = nameComponents.first ?? ""
        file = fileURL.path

        lastState = .Loading
        makeScriptExecutable(file: file)
        refreshPluginMetadata()

        if metadata?.nextDate == nil, nameComponents.count > 2 {
            updateInterval = nameComponents.dropFirst().compactMap { parseRefreshInterval(intervalStr: $0, baseUpdateinterval: updateInterval) }.reduce(updateInterval, min)
        }
        if createSupportDirectories {
            createSupportDirs()
        }
        os_log("Initialized executable plugin\n%{public}@", log: Log.plugin, description)
        refresh(reason: .FirstLaunch)
    }

    // this function called each time plugin updated(manual or scheduled)
    func enableTimer() {
        // handle cron scheduled plugins
        if let nextDate = metadata?.nextDate {
            cronTimer?.invalidate()
            cronTimer = Timer(fireAt: nextDate, interval: 0, target: self, selector: #selector(scheduledContentUpdate), userInfo: nil, repeats: false)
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
        // Check if this is a wake from sleep event by checking if lastUpdated exists
        if lastUpdated != nil {
            // Handle wake from sleep differently - check if it's time to update based on schedule
            if let metadata, metadata.nextDate != nil {
                // For cron-scheduled plugins, calculate next date and set timer
                refreshPluginMetadata()
                enableTimer()
            } else if updateInterval > 0, updateInterval < pluginNeverUpdateInterval {
                // For interval-based plugins (excluding "never" plugins), check if the
                // scheduled time has passed or the last run needs a redo
                if needsWakeRefresh(at: Date()) {
                    refresh(reason: .WakeFromSleep)
                } else {
                    // Not yet time to update, just re-enable the timer
                    enableTimer()
                }
            } else {
                // For plugins without a specific interval ("never" plugins), always refresh on wake
                refresh(reason: .WakeFromSleep)
            }
        } else {
            // First start of the plugin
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
        os_log("Requesting manual refresh for plugin\n%{public}@", log: Log.plugin, description)
        debugInfo.addEvent(type: .PluginRefresh, value: "Requesting manual refresh")
        beginTimerArmingCycle()
        disableTimer()
        operation?.cancel()
        wasInterrupted = false

        if reloadMetadata { refreshPluginMetadata() }
        lastRefreshReason = reason
        operation = RunPluginOperation<ExecutablePlugin>(plugin: self, queue: invokeQueue)
        invokeQueue.addOperation(operation!)
    }

    func invoke() -> String? {
        prepareInvocation(run: ScriptRun(timeout: metadata?.timeout), isCurrent: { true })()
    }

    func prepareInvocation(run: ScriptRun, isCurrent: @escaping () -> Bool) -> () -> String? {
        onPluginMain {
            let environment = env
            let runInBash = metadata?.shouldRunInBash ?? true
            let command = file
            return prepareInvocation(isCurrent: isCurrent, run: run) {
                do {
                    let output = try runScript(to: command, env: environment, runInBash: runInBash, launchProcess: run.launch)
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
}
