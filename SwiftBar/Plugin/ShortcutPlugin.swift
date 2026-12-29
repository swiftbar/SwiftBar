import Combine
import Foundation
import os

class PersistentShortcutPlugin: Codable, Identifiable {
    var id: PluginID
    var name: String
    var shortcut: String
    var repeatString: String
    var cronString: String

    init(id: PluginID, name: String, shortcut: String, repeatString: String, cronString: String) {
        self.id = id
        self.name = name
        self.shortcut = shortcut
        self.repeatString = repeatString
        self.cronString = cronString
    }
}

class ShortcutPlugin: TimerArmingPlugin, Identifiable, ObservableObject {
    var id: PluginID
    var type: PluginType = .Shortcut
    var name: String
    var file: String = "none"
    private var _metadata: PluginMetadata?
    private let metadataQueue = DispatchQueue(label: "com.ameba.SwiftBar.ShortcutPlugin.metadata", attributes: .concurrent)
    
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
    
    var contentUpdatePublisher = PassthroughSubject<String?, Never>()
    var updateInterval: Double = pluginNeverUpdateInterval
    var lastUpdated: Date?
    var lastState: PluginState
    var lastRefreshReason: PluginRefreshReason = .FirstLaunch
    var shortcut: String
    var repeatString: String
    var cronString: String
    var refreshEnv: [String: String] = [:]
    private var enabledCancellable: AnyCancellable?
    var operation: Operation?

    private let contentStorage = LockedValue<String?>("...")
    var content: String? {
        get { contentStorage.current }
        set {
            _ = contentStorage.exchange(newValue)
            contentUpdatePublisher.send(newValue)
        }
    }

    var error: Error?
    var debugInfo = PluginDebugInfo()

    lazy var invokeQueue: OperationQueue = delegate.pluginManager.pluginInvokeQueue

    var updateTimerPublisher: Timer.TimerPublisher {
        Timer.TimerPublisher(interval: updateInterval, runLoop: .main, mode: .default)
    }

    var cancellable: Set<AnyCancellable> = []
    var timerGeneration: UInt = 0
    var timerArmingEnabled = true

    let shortcutsManager = ShortcutsManager.shared

    var persistentPlugin: PersistentShortcutPlugin {
        PersistentShortcutPlugin(id: id, name: name, shortcut: shortcut, repeatString: repeatString, cronString: cronString)
    }

    init(_ persistentItem: PersistentShortcutPlugin) {
        id = persistentItem.id
        name = persistentItem.name
        shortcut = persistentItem.shortcut
        repeatString = persistentItem.repeatString
        cronString = persistentItem.cronString
        lastState = .Loading
        if let interval = parseRefreshInterval(intervalStr: repeatString, baseUpdateinterval: updateInterval),
           interval > 0, interval.isFinite
        {
            updateInterval = interval
        }
        // Views read `enabled` straight from the preferences, so forward their changes.
        enabledCancellable = prefs.$disabledPlugins
            .map { [id] in $0.contains(id) }
            .removeDuplicates()
            .dropFirst()
            .sink { [weak self] _ in self?.objectWillChange.send() }
        os_log("Initialized Shortcut plugin\n%{public}@", log: Log.plugin, description)
        refresh(reason: .FirstLaunch)
    }

    func enableTimer() {
        guard cancellable.isEmpty else { return }
        updateTimerPublisher
            .autoconnect()
            .receive(on: DispatchQueue.main)
            .sink(receiveValue: { [weak self] _ in
                self?.refresh(reason: .Schedule)
            }).store(in: &cancellable)
    }

    func disableTimer() {
        cancellable.forEach { $0.cancel() }
        cancellable.removeAll()
    }

    func refresh(reason: PluginRefreshReason) {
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

        lastRefreshReason = reason
        operation = RunPluginOperation<ShortcutPlugin>(plugin: self, queue: invokeQueue)
        invokeQueue.addOperation(operation!)
    }

    func enable() {
        prefs.disabledPlugins.removeAll(where: { $0 == id })
        refresh(reason: .FirstLaunch)
    }

    func disable() {
        lastState = .Disabled
        stopTimerArming()
        disableTimer()
        prefs.disabledPlugins.append(id)
    }

    func start() {
        refresh(reason: .FirstLaunch)
    }

    func terminate() {
        stopTimerArming()
        disableTimer()
    }

    func invoke() -> String? {
        prepareInvocation(run: ScriptRun(), isCurrent: { true })()
    }

    func prepareInvocation(run _: ScriptRun, isCurrent: @escaping () -> Bool) -> () -> String? {
        onPluginMain {
            let manager = shortcutsManager
            let name = shortcut
            return prepareInvocation(isCurrent: isCurrent) {
                do {
                    return PluginInvocationResult(content: try manager.runShortcut(shortcut: name))
                } catch {
                    return PluginInvocationResult(error: error, message: (error as? RunShortcutError)?.message ?? error.localizedDescription)
                }
            }
        }
    }
}
