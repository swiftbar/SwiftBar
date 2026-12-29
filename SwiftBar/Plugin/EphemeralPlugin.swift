import Combine
import Foundation
import os

class EphemeralPlugin: Plugin {
    var id: PluginID
    let type: PluginType = .Ephemeral
    var name: String {
        "Ephemeral: \(id)"
    }

    let file: String = "none"
    var refreshEnv: [String: String] = [:]
    /// The content came through a swiftbar:// link, so its commands need consent.
    var isFromLink = false {
        didSet {
            // Global hotkeys depend on the source, even when the content stays the same.
            if isFromLink != oldValue { contentUpdatePublisher.send(content) }
        }
    }

    var updateInterval: Double = pluginNeverUpdateInterval {
        didSet { scheduleExit() }
    }

    private var _metadata: PluginMetadata?
    private let metadataQueue = DispatchQueue(label: "com.ameba.SwiftBar.EphemeralPlugin.metadata", attributes: .concurrent)
    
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
            guard newValue != oldValue else { return }
            lastUpdated = Date()
            contentUpdatePublisher.send(newValue)
        }
    }

    var error: Error?
    var debugInfo = PluginDebugInfo()

    lazy var invokeQueue: OperationQueue = delegate.pluginManager.pluginInvokeQueue

    var updateTimerPublisher: Timer.TimerPublisher {
        Timer.TimerPublisher(interval: updateInterval, runLoop: .main, mode: .default)
    }

    var cronTimer: Timer?

    var cancellable: Set<AnyCancellable> = []

    let prefs = PreferencesStore.shared

    init(id: PluginID, content: String, exitAfter: Double) {
        self.id = id
        lastState = .Success
        os_log("Initialized ephemeral plugin\n%{public}@", log: Log.plugin, description)
        refresh(reason: .FirstLaunch)
        self.content = content
        lastUpdated = Date()
        if exitAfter != 0 {
            // didSet does not run for assignments in the initializer.
            updateInterval = exitAfter
            scheduleExit()
        }
    }

    /// Removes the plugin after `updateInterval` seconds. Zero and values that are not a duration mean never.
    private func scheduleExit() {
        cancellable.forEach { $0.cancel() }
        cancellable.removeAll()

        guard updateInterval.isFinite, updateInterval > 0 else {
            if updateInterval != 0 { updateInterval = 0 }
            return
        }
        updateTimerPublisher
            .autoconnect()
            .receive(on: DispatchQueue.main)
            .sink(receiveValue: { [weak self] _ in
                self?.terminate()
            }).store(in: &cancellable)
    }

    func disable() {}

    func terminate() {
        cancellable.removeAll()
        delegate.pluginManager.setEphemeralPlugin(pluginId: id, content: "")
    }

    func enable() {}

    func start() {}

    func refresh(reason _: PluginRefreshReason) {}

    func invoke() -> String? {
        nil
    }
}
