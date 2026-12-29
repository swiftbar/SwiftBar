import AppKit
import Dispatch
import Foundation
import os

let sharedEnv = Environment.shared

struct UTF8ChunkDecoder {
    private var pendingBytes: [UInt8] = []

    mutating func decode(_ data: Data) -> String {
        pendingBytes.append(contentsOf: data)

        let completeBytesEnd = incompleteSequenceStart() ?? pendingBytes.endIndex
        let decoded = String(decoding: pendingBytes[..<completeBytesEnd], as: UTF8.self)
        pendingBytes = Array(pendingBytes[completeBytesEnd...])
        return decoded
    }

    mutating func finish() -> String {
        defer { pendingBytes.removeAll() }
        return String(decoding: pendingBytes, as: UTF8.self)
    }

    private func incompleteSequenceStart() -> Int? {
        guard !pendingBytes.isEmpty else { return nil }

        var sequenceStart = pendingBytes.index(before: pendingBytes.endIndex)
        while sequenceStart > pendingBytes.startIndex,
              pendingBytes[sequenceStart] & 0b1100_0000 == 0b1000_0000
        {
            sequenceStart = pendingBytes.index(before: sequenceStart)
        }

        let expectedLength: Int
        switch pendingBytes[sequenceStart] {
        case 0b1100_0010 ... 0b1101_1111:
            expectedLength = 2
        case 0b1110_0000 ... 0b1110_1111:
            expectedLength = 3
        case 0b1111_0000 ... 0b1111_0100:
            expectedLength = 4
        default:
            return nil
        }

        let actualLength = pendingBytes.distance(from: sequenceStart, to: pendingBytes.endIndex)
        guard actualLength < expectedLength else { return nil }
        guard pendingBytes[pendingBytes.index(after: sequenceStart)...]
            .allSatisfy({ $0 & 0b1100_0000 == 0b1000_0000 })
        else {
            return nil
        }
        return sequenceStart
    }
}

private func isCsh(_ loginShell: String) -> Bool {
    loginShell.lowercased().contains("csh")
}

/// csh ends a command at a newline even inside single quotes, unless a backslash precedes it.
private func continuingLines(_ command: String, in loginShell: String) -> String {
    guard isCsh(loginShell) else { return command }
    var continued = String.UnicodeScalarView()
    for scalar in command.unicodeScalars {
        if scalar == "\n" { continued.append("\\") }
        continued.append(scalar)
    }
    return String(continued)
}

func getEnvExportString(env: [String: String], loginShell: String = sharedEnv.userLoginShell) -> String {
    // Names are written into the command unquoted, so anything that is not a
    // plain identifier would be executed as shell text.
    let dict = sharedEnv.systemEnvStr.merging(env) { current, _ in current }
        .filter { $0.key.isShellIdentifier }
    let shell = loginShell.lowercased()

    // Check for tcsh/csh
    if isCsh(shell) {
        // tcsh/csh uses: setenv VAR value
        return continuingLines(dict.map { "setenv \($0.key) \($0.value.shellQuoted())" }.joined(separator: "; "), in: shell)
    }

    // Check for fish
    if shell.contains("fish") {
        // fish uses: set -x VAR value
        return dict.map { "set -x \($0.key) \($0.value.shellQuoted())" }.joined(separator: "; ")
    }

    // Default to bash/zsh/sh syntax: export VAR=value
    return "export \(dict.map { "\($0.key)=\($0.value.shellQuoted())" }.joined(separator: " "))"
}

/// - Parameter literalArguments: Passes the arguments exactly as they are. Needed for values that
///   do not come from a plugin, because quotes and operators such as `;` are otherwise respected.
func buildTerminalCommand(script: String, args: [String] = [], env: [String: String] = [:], literalArguments: Bool = false,
                          loginShell: String = sharedEnv.userLoginShell) -> String
{
    let command = ([script.shellCommandWord()] + args.map { literalArguments ? $0.shellQuoted() : $0.quoteIfNeeded() }).joined(separator: " ")
    return "\(getEnvExportString(env: env, loginShell: loginShell)); \(continuingLines(command, in: loginShell))"
}

/// Launches a script and returns its stdout/stderr output.
///
/// - Parameter workingDirectory: If non-nil, sets `Process.currentDirectoryURL`
///   so the script runs with this as its working directory (used by packaged plugins).
/// - Parameter literalArguments: See `buildTerminalCommand`.
@discardableResult func runScript(to command: String,
                                  args: [String] = [],
                                  process: Process = Process(),
                                  env: [String: String] = [:],
                                  workingDirectory: String? = nil,
                                  runInBash: Bool = true,
                                  literalArguments: Bool = false,
                                  streamOutput: Bool = false,
                                  stdinPipe: Pipe? = nil,
                                  launchProcess: ((Process) throws -> Void)? = nil,
                                  onOutputUpdate: @escaping (String?) -> Void = { _ in }) throws -> (out: String, err: String?)
{
    // Sleep/wake and preference changes update the system environment on main.
    let swiftbarEnv = onPluginMain { sharedEnv.systemEnvStr.merging(env) { _, new in new } }
    process.environment = swiftbarEnv.merging(ProcessInfo.processInfo.environment) { current, _ in current }
    if let workingDirectory {
        process.currentDirectoryURL = URL(fileURLWithPath: workingDirectory)
    }
    return try process.launchScript(with: command, args: args, runInBash: runInBash, literalArguments: literalArguments, streamOutput: streamOutput, stdinPipe: stdinPipe, launchProcess: launchProcess, onOutputUpdate: onOutputUpdate)
}

/// A single script launch that can be stopped from any thread, before or after its process starts.
final class ScriptRun {
    private let lock = NSLock()
    private let timeout: TimeInterval?
    private let registry: RunningScriptRegistry
    private var script: RunningScript?
    private var isStopped = false
    private var timedOut = false

    init(timeout: TimeInterval? = nil, registry: RunningScriptRegistry = .shared) {
        self.timeout = timeout
        self.registry = registry
    }

    /// Set when the run was stopped because it exceeded its timeout.
    var timeoutError: ScriptTimeoutError? {
        lock.lock()
        defer { lock.unlock() }
        guard timedOut, let timeout else { return nil }
        return ScriptTimeoutError(timeout: timeout)
    }

    /// Starts the process, unless the run was stopped first.
    func launch(_ process: Process) throws {
        lock.lock()
        defer { lock.unlock() }
        guard !isStopped else { throw CocoaError(.userCancelled) }
        script = try registry.launch(process)
        if let timeout {
            DispatchQueue.global(qos: .userInitiated).asyncAfter(deadline: .now() + timeout) { [weak self] in
                self?.stop(becauseOfTimeout: true)
            }
        }
    }

    /// Lets go of a process that has exited, along with its pipes. Whatever it left
    /// running in the background is none of our business from here on.
    func finish() {
        lock.lock()
        defer { lock.unlock() }
        if let script { registry.remove(script) }
        script = nil
    }

    /// Asks the script to exit, then kills what is left of it a second later.
    func stop() {
        stop(becauseOfTimeout: false)
    }

    private func stop(becauseOfTimeout: Bool) {
        lock.lock()
        defer { lock.unlock() }
        guard !isStopped else { return }
        isStopped = true
        guard let script, script.process.isRunning else { return }
        timedOut = becauseOfTimeout
        registry.terminate(script)
    }
}

/// A launched process and the process group it leads.
private final class RunningScript {
    let process: Process
    /// What to pass to kill(): the negated group, so that the commands started by the script are
    /// reached as well, even after the script itself has exited.
    let target: pid_t

    init(_ process: Process) {
        self.process = process
        let pid = process.processIdentifier
        // Process starts every child as the leader of its own process group.
        target = getpgid(pid) == pid ? -pid : pid
    }
}

private func processExists(_ target: pid_t) -> Bool {
    kill(target, 0) == 0 || errno == EPERM
}

/// Knows every running plugin process, so that none of them outlives the app.
final class RunningScriptRegistry {
    static let shared = RunningScriptRegistry()

    private let lock = NSLock()
    private let queue = DispatchQueue(label: "com.ameba.SwiftBar.RunningScriptRegistry", qos: .userInitiated)
    private var running: [ObjectIdentifier: RunningScript] = [:]
    /// Targets that were sent SIGTERM and may still exist.
    private var terminating: Set<pid_t> = []
    private var isClosed = false
    private var observer: NSObjectProtocol?

    init(notificationCenter: NotificationCenter = .default) {
        observer = notificationCenter.addObserver(forName: NSApplication.willTerminateNotification, object: nil, queue: nil) { [weak self] _ in
            self?.terminateAll()
        }
    }

    fileprivate func launch(_ process: Process) throws -> RunningScript {
        lock.lock()
        let mayLaunch = !isClosed
        lock.unlock()
        guard mayLaunch else { throw CocoaError(.userCancelled) }

        try process.run()
        let script = RunningScript(process)

        lock.lock()
        running[ObjectIdentifier(script)] = script
        let closedDuringLaunch = isClosed
        lock.unlock()
        if closedDuringLaunch, process.isRunning { kill(script.target, SIGKILL) }
        return script
    }

    fileprivate func remove(_ script: RunningScript) {
        lock.lock()
        defer { lock.unlock() }
        running[ObjectIdentifier(script)] = nil
    }

    /// Gives a cooperative script time to clean up, but does not let one that ignores
    /// SIGTERM, or a command it started, keep running indefinitely.
    fileprivate func terminate(_ script: RunningScript) {
        lock.lock()
        defer { lock.unlock() }
        kill(script.target, SIGTERM)
        terminating.insert(script.target)
        killAfterGracePeriod(script.target, deadline: .now() + scriptTerminationGracePeriod)
    }

    /// Keeps checking, because the ID of a group that is gone can be given to a new process.
    private func killAfterGracePeriod(_ target: pid_t, deadline: DispatchTime) {
        queue.asyncAfter(deadline: .now() + .milliseconds(50)) { [self] in
            lock.lock()
            defer { lock.unlock() }
            if processExists(target), DispatchTime.now() < deadline {
                killAfterGracePeriod(target, deadline: deadline)
                return
            }
            if processExists(target) { kill(target, SIGKILL) }
            terminating.remove(target)
        }
    }

    /// Stops every script and waits until they are gone. Delayed work would never run once the app has quit.
    func terminateAll() {
        lock.lock()
        isClosed = true
        let processes = running.values.map(\.process).filter(\.isRunning)
        for script in running.values where script.process.isRunning && !terminating.contains(script.target) {
            kill(script.target, SIGTERM)
            terminating.insert(script.target)
        }
        var targets = terminating
        lock.unlock()

        let deadline = Date().addingTimeInterval(scriptTerminationGracePeriod)
        repeat {
            targets = targets.filter(processExists)
            if targets.isEmpty, !processes.contains(where: \.isRunning) { return }
            usleep(10000)
        } while Date() < deadline
        for target in targets where processExists(target) { kill(target, SIGKILL) }
    }
}

/// How long a script may keep running after SIGTERM before it is killed.
private let scriptTerminationGracePeriod: TimeInterval = 1

struct ScriptTimeoutError: LocalizedError {
    let timeout: TimeInterval

    var errorDescription: String? {
        Localizable.App.PluginTimedOutMessage.localized
            .replacingOccurrences(of: "<seconds>", with: String(format: "%g", timeout))
    }
}

// Code below is adopted from https://github.com/JohnSundell/ShellOut

/// Error type thrown by the `shellOut()` function, in case the given command failed
public struct ShellOutError: Swift.Error {
    /// The termination status of the command that was run
    public let terminationStatus: Int32
    /// The error message as a UTF8 string, as returned through `STDERR`
    public var message: String { errorData.shellOutput() }
    /// The raw error buffer data, as returned through `STDERR`
    public let errorData: Data
    /// The raw output buffer data, as retuned through `STDOUT`
    public let outputData: Data
    /// The output of the command as a UTF8 string, as returned through `STDOUT`
    public var output: String { outputData.shellOutput() }
}

// MARK: - Private

private extension Process {
    @discardableResult func launchScript(with script: String, args: [String], runInBash: Bool = true, literalArguments: Bool, streamOutput: Bool, stdinPipe: Pipe? = nil, launchProcess: ((Process) throws -> Void)?, onOutputUpdate: @escaping (String?) -> Void) throws -> (out: String, err: String?) {
        let launch = {
            if let launchProcess {
                try launchProcess(self)
            } else {
                try self.run()
            }
        }
        if !runInBash {
            executableURL = URL(fileURLWithPath: script)
            arguments = args
        } else {
            let shell = onPluginMain { delegate.prefs.shell }
            executableURL = URL(fileURLWithPath: shell.path)
            // When executing in a shell, we need to properly escape arguments to handle special characters
            let escapedArgs = args.map { literalArguments ? $0.shellQuoted() : $0.quoteIfNeeded() }
            arguments = ["-c", continuingLines("\(script.shellCommandWord()) \(escapedArgs.joined(separator: " "))", in: shell.path)]
            if shell.path.hasSuffix("bash") || shell.path.hasSuffix("zsh") {
                arguments?.insert("-l", at: 1)
            }
        }

        guard let executableURL, FileManager.default.fileExists(atPath: executableURL.path) else {
            return (out: "", err: nil)
        }

        var outputData = Data()
        var errorData = Data()

        let outputPipe = Pipe()
        standardOutput = outputPipe

        let errorPipe = Pipe()
        standardError = errorPipe

        // Set up stdin pipe if provided
        if let stdinPipe = stdinPipe {
            standardInput = stdinPipe
        }

        guard streamOutput else { // horrible hack, code below this guard doesn't work reliably and I can't fugire out why.
            // Writing to this pipe wakes the reader below when the process exits.
            let exitPipe = Pipe()
            let exited = DispatchSemaphore(value: 0)
            terminationHandler = { _ in
                exited.signal()
                try? exitPipe.fileHandleForWriting.write(contentsOf: Data([0]))
            }

            do {
                try launch()
            } catch {
                os_log("Failed to launch plugin", log: Log.plugin, type: .error)
                // Process keeps the handler, and with it the exit pipe, if it never launched.
                terminationHandler = nil
                // An unlaunched Process has no terminationStatus, and its
                // unwritten pipes cannot be drained to EOF while still open.
                throw ShellOutError(terminationStatus: -1, errorData: Data(error.localizedDescription.utf8), outputData: Data())
            }

            (outputData, errorData) = readScriptOutput(output: outputPipe, error: errorPipe, exit: exitPipe, exited: exited)

            if terminationStatus != 0 {
                throw ShellOutError(
                    terminationStatus: terminationStatus,
                    errorData: errorData,
                    outputData: outputData
                )
            }
            let output = String(decoding: outputData, as: UTF8.self)
            let err = String(decoding: errorData, as: UTF8.self)
            return (out: output, err: err)
        }

        let outputQueue = DispatchQueue(label: "bash-output-queue")
        let pipeClosed = DispatchSemaphore(value: 0)
        var outputDecoder = UTF8ChunkDecoder()
        // The handlers can outlive this call, but must not keep the caller's callback and process
        // alive with them. They reach the collectors through these variables, cleared at the end.
        var collectOutput: ((Data) -> Void)? = { data in
            outputData.appendKeepingTail(data, limit: streamedOutputTailLimit)
            let decoded = data.isEmpty ? outputDecoder.finish() : outputDecoder.decode(data)
            if !decoded.isEmpty {
                onOutputUpdate(decoded)
            }
            if data.isEmpty { pipeClosed.signal() }
        }
        var collectError: ((Data) -> Void)? = { data in
            errorData.appendKeepingTail(data, limit: streamedOutputTailLimit)
            if data.isEmpty { pipeClosed.signal() }
        }

        // A streamable plugin runs for days: keep only the tail of what it printed, for the error view.
        // Every chunk already went to onOutputUpdate; keeping all of it grows without bound.
        // At end of file the handler fires continuously, so it is removed on the first empty read.
        // Until then it keeps its pipe open: a child left in the background may go on printing
        // after the script has exited, and would be killed by SIGPIPE if nobody read that.
        outputPipe.fileHandleForReading.readabilityHandler = { handler in
            let data = handler.availableData
            if data.isEmpty { outputPipe.fileHandleForReading.readabilityHandler = nil }
            outputQueue.async { collectOutput?(data) }
        }

        errorPipe.fileHandleForReading.readabilityHandler = { handler in
            let data = handler.availableData
            if data.isEmpty { errorPipe.fileHandleForReading.readabilityHandler = nil }
            outputQueue.async { collectError?(data) }
        }

        do {
            try launch()
        } catch {
            os_log("Failed to launch plugin", log: Log.plugin, type: .error)
            outputPipe.fileHandleForReading.readabilityHandler = nil
            errorPipe.fileHandleForReading.readabilityHandler = nil
            throw ShellOutError(terminationStatus: -1, errorData: Data(error.localizedDescription.utf8), outputData: Data())
        }

        waitUntilExit()
        // A child left in the background can hold the pipes open for as long as it runs.
        let outputDeadline = DispatchTime.now() + scriptOutputGracePeriod
        for _ in 0 ..< 2 where pipeClosed.wait(timeout: outputDeadline) == .timedOut { break }

        return try outputQueue.sync {
            collectOutput = nil
            collectError = nil
            if terminationStatus != 0 {
                throw ShellOutError(
                    terminationStatus: terminationStatus,
                    errorData: errorData,
                    outputData: outputData
                )
            }
            let output = String(decoding: outputData, as: UTF8.self)
            let err = String(decoding: errorData, as: UTF8.self)
            return (out: output, err: err)
//            return outputData.shellOutput()
        }
    }
}

/// How long to wait for the end of the output after a script has exited.
let scriptOutputGracePeriod: TimeInterval = 0.5

/// Reads both output pipes side by side, so that a script filling one of them never
/// blocks, until they close or the script has exited and left them open in a child.
/// Always waits for the exit, which has to signal `exited` and write to `exit`.
func readScriptOutput(output: Pipe, error: Pipe, exit: Pipe, exited: DispatchSemaphore,
                      gracePeriod: TimeInterval = scriptOutputGracePeriod,
                      poll: (UnsafeMutablePointer<pollfd>?, nfds_t, Int32) -> Int32 = Darwin.poll) -> (output: Data, error: Data)
{
    let descriptors = [output, error, exit].map(\.fileHandleForReading.fileDescriptor)
    let exitIndex = 2
    // More than the pipes can hold, so everything written before the exit is read, while
    // a child that never stops printing cannot fill the memory until the deadline.
    var lateBytesAllowed = 1024 * 1024
    var polled = descriptors.map { pollfd(fd: $0, events: Int16(POLLIN), revents: 0) }
    var collected = [Data(), Data()]
    var buffer = [UInt8](repeating: 0, count: 64 * 1024)
    var deadline: TimeInterval?

    // poll() ignores negative descriptors, which marks the ones already closed.
    while polled.contains(where: { $0.fd >= 0 }) {
        let remaining = deadline.map { max(0, $0 - ProcessInfo.processInfo.systemUptime) }
        let ready = poll(&polled, nfds_t(polled.count), remaining.map { Int32(($0 * 1000).rounded(.up)) } ?? -1)
        if ready < 0, errno == EINTR { continue }
        guard ready > 0 else { break }

        for index in polled.indices where polled[index].fd >= 0 && polled[index].revents != 0 {
            if index == exitIndex {
                polled[index].fd = -1
                deadline = ProcessInfo.processInfo.systemUptime + gracePeriod
                continue
            }
            let count = read(polled[index].fd, &buffer, buffer.count)
            if count > 0 {
                collected[index].append(contentsOf: buffer[..<count])
                if deadline != nil { lateBytesAllowed -= count }
            } else if count == 0 || errno != EINTR {
                polled[index].fd = -1
            }
        }
        if lateBytesAllowed <= 0 { break }
    }
    for (index, pipe) in [output, error].enumerated() where polled[index].fd >= 0 {
        discardOutput(of: pipe)
    }
    // The exit status must not be read earlier, even if polling failed.
    exited.wait()
    return withExtendedLifetime((output, error, exit)) { (collected[0], collected[1]) }
}

/// Reads and drops whatever still arrives, without occupying a thread, until the other end closes.
/// A child left in the background would be killed by SIGPIPE if the pipe were closed before that.
private func discardOutput(of pipe: Pipe) {
    pipe.fileHandleForReading.readabilityHandler = { handler in
        // Referring to the pipe keeps it open until the handler is removed.
        if handler.availableData.isEmpty { pipe.fileHandleForReading.readabilityHandler = nil }
    }
}

private extension FileHandle {
    var isStandard: Bool {
        self === FileHandle.standardOutput ||
            self === FileHandle.standardError ||
            self === FileHandle.standardInput
    }
}

/// How much of a streamed stdout or stderr is kept for the error view.
let streamedOutputTailLimit = 64 * 1024

extension Data {
    /// Appends `data`, then drops the oldest bytes beyond `limit`, never starting inside a UTF-8 sequence.
    mutating func appendKeepingTail(_ data: Data, limit: Int) {
        append(data)
        guard count > limit else { return }
        var start = endIndex - limit
        while start < endIndex, self[start] & 0xC0 == 0x80 {
            start += 1
        }
        self = subdata(in: start..<endIndex)
    }
}

private extension Data {
    func shellOutput() -> String {
        let output = String(decoding: self, as: UTF8.self)

        guard !output.hasSuffix("\n") else {
            let endIndex = output.index(before: output.endIndex)
            return String(output[..<endIndex])
        }

        return output
    }
}
