import Foundation
import os

func onPluginMain<Value>(_ action: () -> Value) -> Value {
    if Thread.isMainThread { return action() }
    return DispatchQueue.main.sync(execute: action)
}

struct PluginInvocationResult {
    let content: String?
    let error: Error?
    let errorOutput: String?

    init(content: String?, errorOutput: String? = nil) {
        self.content = content
        error = nil
        self.errorOutput = errorOutput
    }

    init(error: Error, message: String) {
        content = nil
        self.error = error
        errorOutput = message
    }
}

extension TimerArmingPlugin {
    /// Workers execute an immutable request. Only the current request may
    /// change UI-visible state; cancellation must gate errors as well as output.
    func prepareInvocation(isCurrent: @escaping () -> Bool,
                           run: ScriptRun? = nil,
                           work: @escaping () -> PluginInvocationResult) -> () -> String?
    {
        let generation = onPluginMain { timerGeneration }
        return { [weak self] in
            guard let self else { return nil }
            let canRun = onPluginMain {
                guard self.timerGeneration == generation, isCurrent() else { return false }
                self.lastUpdated = Date()
                return true
            }
            guard canRun else { return nil }
            var result = work()
            run?.finish()
            if let error = run?.timeoutError {
                result = PluginInvocationResult(error: error, message: error.localizedDescription)
            }
            return onPluginMain {
                guard self.timerGeneration == generation, isCurrent() else { return nil }
                self.error = result.error
                self.lastState = result.error == nil ? .Success : .Failed
                if result.error == nil, let content = result.content {
                    self.debugInfo.addEvent(type: .ContentUpdate, value: content)
                    os_log("Successfully executed plugin %{public}@", log: Log.plugin, self.name)
                }
                if let output = result.errorOutput, !output.isEmpty {
                    self.debugInfo.addEvent(type: .ContentUpdateError, value: output)
                    os_log("Plugin error output %{public}@: %{public}@", log: Log.plugin, self.name, output)
                }
                return result.content
            }
        }
    }
}

func parseRefreshInterval(intervalStr: String, baseUpdateinterval: Double) -> Double? {
    guard let interval = Double(intervalStr.filter("0123456789.".contains)) else { return nil }
    var updateInterval: Double = baseUpdateinterval

    if intervalStr.hasSuffix("s") {
        updateInterval = interval
        if intervalStr.hasSuffix("ms") {
            updateInterval = interval / 1000
        }
    }
    if intervalStr.hasSuffix("m") {
        updateInterval = interval * 60
    }
    if intervalStr.hasSuffix("h") {
        updateInterval = interval * 60 * 60
    }
    if intervalStr.hasSuffix("d") {
        updateInterval = interval * 60 * 60 * 24
    }

    return updateInterval
}

/// Lock-protected storage for plugin state that is written on the invoke
/// queue (or a stream output queue) while the menu reads it on the main and
/// menu update queues. Plain stored properties race there: two threads
/// releasing the same String buffer crash in _swift_release_dealloc.
final class LockedValue<Value> {
    private var value: Value
    private let lock = NSLock()

    init(_ value: Value) {
        self.value = value
    }

    var current: Value {
        lock.lock()
        defer { lock.unlock() }
        return value
    }

    /// Stores `newValue` and returns the value it replaced.
    func exchange(_ newValue: Value) -> Value {
        lock.lock()
        defer { lock.unlock() }
        let oldValue = value
        value = newValue
        return oldValue
    }
}

/// Delay before re-running a plugin invocation that just failed, or nil when
/// the failure should surface immediately.
///
/// A wake-from-sleep refresh races the network stack coming back up, so
/// network-dependent plugins can fail spuriously right after wake. Such runs
/// get a few short retries before the failure is published to the menu bar;
/// every other refresh reason keeps the regular fail-fast behavior. The
/// plugin's error state is still recorded between attempts, so a menu opened
/// mid-retry can show the error until a retry recovers or the budget runs out.
func wakeRefreshRetryDelay(reason: PluginRefreshReason, failedAttempts: Int) -> TimeInterval? {
    guard reason == .WakeFromSleep else { return nil }
    let delays: [TimeInterval] = [2, 4, 8]
    guard failedAttempts >= 1, failedAttempts <= delays.count else { return nil }
    return delays[failedAttempts - 1]
}

final class RunPluginOperation<T: Plugin>: Operation {
    weak var plugin: T?
    private weak var queue: OperationQueue?
    private let scheduledTimerGeneration: UInt?
    private let timerRearmLock = NSLock()
    private var timerRearmHandled = false
    /// Refresh reason captured at creation so concurrent changes to the
    /// plugin's shared state cannot alter the retry decision mid-flight.
    private let refreshReason: PluginRefreshReason
    /// Number of attempts of this refresh that already failed before this one.
    private let failedAttempts: Int
    private let retryDelay: (PluginRefreshReason, Int) -> TimeInterval?
    private let run: ScriptRun
    private var invocation: (() -> String?)!

    init(plugin: T,
         queue: OperationQueue?,
         reason: PluginRefreshReason? = nil,
         timerGeneration: UInt? = nil,
         failedAttempts: Int = 0,
         retryDelay: @escaping (PluginRefreshReason, Int) -> TimeInterval? = wakeRefreshRetryDelay(reason:failedAttempts:))
    {
        self.plugin = plugin
        self.queue = queue
        refreshReason = reason ?? plugin.lastRefreshReason
        self.failedAttempts = failedAttempts
        self.retryDelay = retryDelay
        // A retry inherits the generation captured at chain start; reading
        // the current value here could adopt a newer refresh cycle's
        // generation and let a stale retry pass the currency check.
        scheduledTimerGeneration = timerGeneration ?? (plugin as? TimerArmingPlugin)?.timerGeneration
        run = ScriptRun(timeout: plugin.metadata?.timeout)
        super.init()
        invocation = plugin.prepareInvocation(run: run) { [weak self] in
            guard let self else { return false }
            return onPluginMain {
                !self.isCancelled && self.isCurrentTimerGeneration && self.plugin?.enabled == true
            }
        }
    }

    override func cancel() {
        super.cancel()
        run.stop()
        if !isExecuting {
            rearmTimerIfCurrent()
        }
    }

    override func main() {
        defer { rearmTimerIfCurrent() }
        guard let plugin else { return }
        let canRun = onPluginMain {
            guard !isCancelled, isCurrentTimerGeneration else { return false }
            if failedAttempts > 0 {
                // A retry only runs while its failure is still current: the
                // plugin may have been disabled or terminated during the wait,
                // recovered through another refresh path, or entered a new
                // refresh cycle that owns the schedule now.
                guard plugin.enabled, plugin.lastState == .Failed else { return false }
            }
            return true
        }
        guard canRun else { return }
        let previousContent = onPluginMain { plugin.content }
        let result = invocation()
        onPluginMain {
            // The operation may have been replaced while its script was running.
            guard !isCancelled, isCurrentTimerGeneration else { return }

            if result == nil, plugin.lastState == .Failed,
               let delay = retryDelay(refreshReason, failedAttempts + 1),
               let queue
            {
                // The chain owns the timer until it ends: rearming here would
                // let a short-interval schedule fire into the still-broken
                // window the backoff is waiting out and publish the very error
                // the retry budget is meant to suppress. The successor rearms
                // when it finishes or is cancelled.
                handOffTimerRearm()
                scheduleRetry(after: delay, for: plugin, on: queue)
                return
            }

            guard plugin.enabled else { return }
            plugin.content = result
            if failedAttempts > 0, result != nil, result == previousContent {
                // The content didSet guard drops updates with unchanged output.
                // That matters when the menu redrew during the backoff (e.g. it
                // was opened) and rendered the error state — publish explicitly
                // so recovery clears it.
                plugin.contentUpdatePublisher.send(result)
            }
        }
    }

    /// Runs the retry chain without occupying an invoke-queue slot during
    /// the wait: the successor operation is installed into
    /// `plugin.operation`, so a newer refresh can cancel it, but it is
    /// enqueued only once the backoff delay elapses.
    private func scheduleRetry(after delay: TimeInterval, for plugin: T, on queue: OperationQueue) {
        let successor = RunPluginOperation(plugin: plugin,
                                           queue: queue,
                                           reason: refreshReason,
                                           timerGeneration: scheduledTimerGeneration,
                                           failedAttempts: failedAttempts + 1,
                                           retryDelay: retryDelay)
        // Installation is serialized on the main queue with the refresh
        // paths that assign plugin.operation: install only while this chain
        // still owns the slot, so a stale wake retry can never replace the
        // operation of a newer refresh that took over in the meantime.
        DispatchQueue.main.async { [weak plugin] in
            guard let plugin, !self.isCancelled, plugin.operation === self else {
                // Ownership was lost during scheduling. Cancelling the
                // never-installed successor returns timer control to this
                // chain's generation — a no-op when a newer refresh cycle
                // owns the timer already.
                successor.cancel()
                return
            }
            plugin.operation = successor
            DispatchQueue.global().asyncAfter(deadline: .now() + delay) { [weak queue] in
                guard !successor.isCancelled else { return }
                queue?.addOperation(successor)
            }
        }
    }

    /// Marks timer rearming as handled without rearming, transferring the
    /// responsibility to the retry successor.
    private func handOffTimerRearm() {
        timerRearmLock.lock()
        timerRearmHandled = true
        timerRearmLock.unlock()
    }

    private var isCurrentTimerGeneration: Bool {
        guard let timerPlugin = plugin as? TimerArmingPlugin else { return true }
        return timerPlugin.timerGeneration == scheduledTimerGeneration
    }

    private func rearmTimerIfCurrent() {
        timerRearmLock.lock()
        guard !timerRearmHandled else {
            timerRearmLock.unlock()
            return
        }
        timerRearmHandled = true
        timerRearmLock.unlock()

        onPluginMain {
            guard let timerPlugin = plugin as? TimerArmingPlugin,
                  timerPlugin.timerArmingEnabled,
                  timerPlugin.timerGeneration == scheduledTimerGeneration
            else {
                return
            }
            timerPlugin.enableTimer()
        }
    }
}
