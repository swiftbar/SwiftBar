import Combine
import Darwin
import Foundation
import os

/// Each invocation owns its parser. Pipe reads may split a separator anywhere,
/// and an old process must never share this buffer with its replacement.
struct StreamContentParser {
    let useTrailingSeparator: Bool
    /// Bytes kept of a block that no separator ends; the oldest lines are dropped beyond it.
    let blockLimit: Int
    private var pendingLine = ""
    private var block = ""
    private var lastLeadingBlock: String?

    init(useTrailingSeparator: Bool, blockLimit: Int = 1024 * 1024) {
        self.useTrailingSeparator = useTrailingSeparator
        self.blockLimit = blockLimit
    }

    mutating func consume(_ chunk: String) -> [String] {
        pendingLine += chunk
        var completedBlocks: [String] = []
        var changedLeadingBlock = false
        var lineStart = pendingLine.startIndex
        while let newline = pendingLine[lineStart...].firstIndex(where: { $0 == "\n" || $0 == "\r\n" }) {
            var line = String(pendingLine[lineStart..<newline])
            lineStart = pendingLine.index(after: newline)
            if line.last == "\r" { line.removeLast() }
            if line == "~~~" {
                if useTrailingSeparator { completedBlocks.append(block) }
                block = ""
                changedLeadingBlock = !useTrailingSeparator
            } else {
                block += line + "\n"
                block = Self.newestLines(of: block, limit: blockLimit)
                changedLeadingBlock = true
            }
        }
        pendingLine.removeSubrange(..<lineStart)
        if pendingLine.utf8.count > blockLimit {
            var tail = Data()
            tail.appendKeepingTail(Data(pendingLine.utf8), limit: blockLimit / 2)
            pendingLine = String(decoding: tail, as: UTF8.self)
        }
        if !useTrailingSeparator {
            // Hold possible separator fragments until their line is complete.
            let hasPartialText = !pendingLine.isEmpty && !"~~~".hasPrefix(pendingLine)
            if changedLeadingBlock || hasPartialText {
                let leadingBlock = Self.newestLines(of: block + (hasPartialText ? pendingLine : ""), limit: blockLimit)
                if leadingBlock != lastLeadingBlock {
                    lastLeadingBlock = leadingBlock
                    completedBlocks.append(leadingBlock)
                }
            }
        }
        return completedBlocks
    }

    /// Drops the oldest whole lines beyond the limit, or cuts the last line if it is too long on
    /// its own. Trims well below the limit, so that a long block is not moved again for every line.
    fileprivate static func newestLines(of text: String, limit: Int) -> String {
        guard text.utf8.count > limit else { return text }
        var tail = Data()
        tail.appendKeepingTail(Data(text.utf8), limit: limit * 3 / 4)
        if let newline = tail.firstIndex(of: UInt8(ascii: "\n")), newline + 1 < tail.endIndex {
            tail.removeSubrange(...newline)
        }
        return String(decoding: tail, as: UTF8.self)
    }
}

/// Output on its way to the main thread. A plugin can print faster than the menu
/// updates: chunks that wait are joined, and the oldest lines dropped beyond the limit.
final class PendingStreamOutput {
    private let lock = NSLock()
    private let limit: Int
    private var text = ""
    private var isScheduled = false

    init(limit: Int = 1024 * 1024) {
        self.limit = limit
    }

    /// Returns true if the caller has to schedule a `take()`.
    func append(_ chunk: String) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        text += chunk
        text = StreamContentParser.newestLines(of: text, limit: limit)
        defer { isScheduled = true }
        return !isScheduled
    }

    func take() -> String {
        lock.lock()
        defer { lock.unlock() }
        defer { text = "" }
        isScheduled = false
        return text
    }
}

private final class StreamInvocation {
    let pendingOutput = PendingStreamOutput()
    let process = Process()
    let run = ScriptRun()
    let stdin = Pipe()
    var parser: StreamContentParser

    init(useTrailingSeparator: Bool) {
        parser = StreamContentParser(useTrailingSeparator: useTrailingSeparator)
        // Writing to a script that closed its input must fail with an error instead of raising SIGPIPE.
        _ = fcntl(stdin.fileHandleForWriting.fileDescriptor, F_SETNOSIGPIPE, 1)
    }
}

/// Streamable plugins used to be identified by their bare file name. Carries the
/// settings saved under that name over to the path that identifies the plugin.
enum LegacyStreamableID {
    /// Plugins already looked at since launch, and file names found disabled. Plugins that
    /// share a file name also shared its disabled state, and each has to inherit it once.
    private static var migratedIDs: Set<PluginID> = []
    private static var disabledFileNames: Set<String> = []

    /// To be called when the plugins of the folder are loaded: a plugin added later
    /// does not inherit the state of another one with the same file name.
    static func finishMigration() {
        disabledFileNames.removeAll()
    }

    static func migrate(from fileName: String, to id: PluginID, prefs: PreferencesStore = .shared, defaults: UserDefaults = .standard) {
        dispatchPrecondition(condition: .onQueue(.main))
        guard migratedIDs.insert(id).inserted else { return }

        if prefs.disabledPlugins.contains(fileName) {
            disabledFileNames.insert(fileName)
            prefs.disabledPlugins.removeAll(where: { $0 == fileName })
        }
        if disabledFileNames.contains(fileName), !prefs.disabledPlugins.contains(id) {
            prefs.disabledPlugins.append(id)
        }

        let positionKey = "NSStatusItem Preferred Position "
        if defaults.object(forKey: positionKey + id) == nil,
           let position = defaults.object(forKey: positionKey + fileName)
        {
            defaults.set(position, forKey: positionKey + id)
        }
    }
}

class StreamablePlugin: Plugin {
    var id: PluginID
    let type: PluginType = .Streamable
    let name: String
    let file: String
    var refreshEnv: [String: String] = [:]

    private var _metadata: PluginMetadata?
    private let metadataQueue = DispatchQueue(label: "com.ameba.SwiftBar.StreamablePlugin.metadata", attributes: .concurrent)
    var metadata: PluginMetadata? {
        get { metadataQueue.sync { _metadata } }
        set {
            metadataQueue.async(flags: .barrier) { [weak self] in self?._metadata = newValue }
        }
    }

    var lastUpdated: Date?
    var lastState: PluginState
    var lastRefreshReason: PluginRefreshReason = .FirstLaunch
    var operation: Operation?
    var updateInterval = 0.0
    var contentUpdatePublisher = PassthroughSubject<String?, Never>()

    private let contentStorage = LockedValue<String?>("")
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
    let invokeQueue: OperationQueue
    let prefs = PreferencesStore.shared

    // Main owns lifecycle, parser mutations, and output application. Blocking
    // pipe reads and waitUntilExit remain on the invoke queue.
    private var currentInvocation: StreamInvocation?
    private let createSupportDirectories: Bool

    init?(fileURL: URL, invokeQueue: OperationQueue? = nil, createSupportDirectories: Bool = true) {
        // Every plugin file is offered to this initializer first, so rule out the others cheaply.
        guard PluginMetadata.pluginType(fileURL: fileURL) == .Streamable else { return nil }
        let nameComponents = fileURL.lastPathComponent.components(separatedBy: ".")
        // Use resolved path as ID to ensure uniqueness even with symlinks
        id = fileURL.resolvingSymlinksInPath().path
        name = nameComponents.first ?? ""
        file = fileURL.path
        self.invokeQueue = invokeQueue ?? delegate.pluginManager.pluginInvokeQueue
        self.createSupportDirectories = createSupportDirectories
        lastState = .Streaming
        LegacyStreamableID.migrate(from: fileURL.lastPathComponent, to: id)
        makeScriptExecutable(file: file)
        refreshPluginMetadata()
        guard enabled else { return }
        if createSupportDirectories { createSupportDirs() }
        start()
    }

    func refresh(reason: PluginRefreshReason = .FirstLaunch) {
        lastRefreshReason = reason
        start()
    }

    func start() {
        dispatchPrecondition(condition: .onQueue(.main))
        stopCurrentInvocation()
        guard enabled else { return }

        let invocation = StreamInvocation(useTrailingSeparator: metadata?.useTrailingStreamSeparator == true)
        currentInvocation = invocation
        lastUpdated = Date()
        lastState = .Streaming
        error = nil
        let environment = env
        let runInBash = metadata?.shouldRunInBash ?? true
        let debugOutput = prefs.streamablePluginDebugOutput
        let file = file
        let name = name

        let operation = BlockOperation { [weak self] in
            defer { invocation.run.finish() }
            do {
                let output = try runScript(to: file, process: invocation.process,
                                           env: environment, runInBash: runInBash,
                                           streamOutput: true, stdinPipe: invocation.stdin,
                                           launchProcess: { process in
                                               // Serialize the actual launch with cancellation:
                                               // a cancelled queued run must never launch later.
                                               try DispatchQueue.main.sync {
                                                   guard self?.currentInvocation === invocation else {
                                                       throw CocoaError(.userCancelled)
                                                   }
                                                   try invocation.run.launch(process)
                                               }
                                           }, onOutputUpdate: { chunk in
                                               guard let chunk, invocation.pendingOutput.append(chunk) else { return }
                                               DispatchQueue.main.async { [weak self] in
                                                   guard let self, self.currentInvocation === invocation else { return }
                                                   let chunk = invocation.pendingOutput.take()
                                                   if debugOutput {
                                                       os_log("Streaming %{public}@: %{public}@", log: Log.plugin, name, chunk)
                                                   }
                                                   // Earlier blocks of the same chunk are already superseded.
                                                   if let block = invocation.parser.consume(chunk).last {
                                                       self.content = block
                                                   }
                                               }
                                           })
                DispatchQueue.main.async { [weak self] in
                    guard let self, self.currentInvocation === invocation else { return }
                    if let errorOutput = output.err, !errorOutput.isEmpty {
                        self.debugInfo.addEvent(type: .ContentUpdateError, value: errorOutput)
                    }
                    self.releaseInvocation()
                }
            } catch {
                DispatchQueue.main.async { [weak self] in
                    guard let self, self.currentInvocation === invocation else { return }
                    self.error = error
                    self.lastState = .Failed
                    self.content = nil
                    self.releaseInvocation()
                }
            }
        }
        self.operation = operation
        invokeQueue.addOperation(operation)
    }

    /// Lets go of an ended process and its pipes. The operation refers to them too.
    private func releaseInvocation() {
        currentInvocation = nil
        operation = nil
    }

    private func stopCurrentInvocation() {
        let previous = currentInvocation
        currentInvocation = nil
        operation?.cancel()
        operation = nil
        guard let previous else { return }
        try? previous.stdin.fileHandleForWriting.close()
        previous.run.stop()
    }

    func disable() {
        terminate()
        content = ""
        prefs.disabledPlugins.append(id)
    }

    func terminate() {
        dispatchPrecondition(condition: .onQueue(.main))
        stopCurrentInvocation()
        lastState = .Disabled
    }

    func enable() {
        prefs.disabledPlugins.removeAll(where: { $0 == id })
        if createSupportDirectories { createSupportDirs() }
        start()
    }

    @discardableResult func invoke() -> String? {
        // A streaming invocation delivers asynchronously; never block main
        // waiting for a long-lived process to exit.
        start()
        return content
    }

    func writeStdin(_ input: String) throws {
        dispatchPrecondition(condition: .onQueue(.main))
        guard let invocation = currentInvocation, invocation.process.isRunning else {
            throw CocoaError(.fileWriteUnknown)
        }
        try invocation.stdin.fileHandleForWriting.write(contentsOf: Data((input + "\n").utf8))
    }
}
