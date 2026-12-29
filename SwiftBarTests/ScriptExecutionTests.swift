import AppKit
import Foundation
import Testing

@testable import SwiftBar

func makeTemporaryDirectory() throws -> URL {
    let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
    return url.resolvingSymlinksInPath()
}

func makeTestScript(_ name: String, in directory: URL, permissions: Int = 0o755, _ body: String) throws -> URL {
    let url = directory.appendingPathComponent(name)
    try ("#!/bin/sh\n" + body).write(to: url, atomically: true, encoding: .utf8)
    try FileManager.default.setAttributes([.posixPermissions: permissions], ofItemAtPath: url.path)
    return url
}

func processID(in file: URL) -> pid_t? {
    (try? String(contentsOf: file, encoding: .utf8)).flatMap { pid_t($0.trimmingCharacters(in: .whitespacesAndNewlines)) }
}

func isAlive(_ pid: pid_t) -> Bool {
    kill(pid, 0) == 0
}

struct ScriptOutputTests {
    @Test func failedLaunchesReleaseTheirPipes() throws {
        let directory = try makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let script = directory.appendingPathComponent("broken.sh")
        try "#!/missing/interpreter\n".write(to: script, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: script.path)
        func openDescriptors() -> Int { (0 ..< getdtablesize()).filter { fcntl($0, F_GETFD) != -1 }.count }

        let before = openDescriptors()
        for _ in 0 ..< 200 {
            autoreleasepool {
                _ = #expect(throws: ShellOutError.self) { try runScript(to: script.path, runInBash: false) }
            }
        }
        // Tests that run at the same time open some too, but not the 400 of a leak.
        let leaked = openDescriptors() - before
        #expect(leaked < 200)
    }

    @Test(.timeLimit(.minutes(1)), arguments: [false, true])
    func bothPipesAreDrainedTogether(fails: Bool) throws {
        let directory = try makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let script = try makeTestScript("noisy.sh", in: directory, """
        head -c 300000 /dev/zero | tr '\\0' e >&2
        head -c 300000 /dev/zero | tr '\\0' o
        head -c 300000 /dev/zero | tr '\\0' e >&2
        exit \(fails ? 3 : 0)
        """)
        do {
            let result = try runScript(to: script.path, runInBash: false)
            #expect(!fails)
            #expect(result.out == String(repeating: "o", count: 300_000))
            #expect(result.err == String(repeating: "e", count: 600_000))
        } catch let error as ShellOutError {
            #expect(fails)
            #expect(error.terminationStatus == 3)
            #expect(error.output.count == 300_000)
            #expect(error.message.count == 600_000)
        }
    }

    @Test(arguments: [false, true]) func backgroundChildDoesNotBlockTheRun(streaming: Bool) throws {
        let directory = try makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let script = try makeTestScript("daemon.sh", in: directory, """
        sleep 20 &
        echo $! > "$0.pid"
        head -c 50000 /dev/zero | tr '\\0' x
        echo done
        """)
        defer { processID(in: URL(fileURLWithPath: script.path + ".pid")).map { _ = kill($0, SIGKILL) } }
        let start = Date()
        let result = try runScript(to: script.path, runInBash: false, streamOutput: streaming)
        #expect(Date().timeIntervalSince(start) < 10)
        #expect(result.out == String(repeating: "x", count: 50000) + "done\n")
    }

    private func readOutput(of script: String, gracePeriod: TimeInterval = scriptOutputGracePeriod,
                            poll: (UnsafeMutablePointer<pollfd>?, nfds_t, Int32) -> Int32 = Darwin.poll) throws -> (Process, String)
    {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/bin/sh")
        process.arguments = ["-c", script]
        let (output, error, exit, exited) = (Pipe(), Pipe(), Pipe(), DispatchSemaphore(value: 0))
        process.standardOutput = output
        process.standardError = error
        process.terminationHandler = { _ in
            exited.signal()
            try? exit.fileHandleForWriting.write(contentsOf: Data([0]))
        }
        try process.run()
        let result = readScriptOutput(output: output, error: error, exit: exit, exited: exited, gracePeriod: gracePeriod, poll: poll)
        return (process, String(decoding: result.output, as: UTF8.self))
    }

    // Reading ends with the pipes, so the long grace period only matters on a busy machine.
    @Test func outputWrittenByAHelperAfterExitIsKept() throws {
        #expect(try readOutput(of: "(while kill -0 $$ 2>/dev/null; do sleep 0.02; done; echo late) & echo early", gracePeriod: 60).1 == "early\nlate\n")
    }

    @Test func childThatKeepsPrintingAfterTheExitIsBounded() throws {
        let (process, output) = try readOutput(of: "(while kill -0 $$ 2>/dev/null; do sleep 0.02; done; exec yes) & echo early")
        defer { kill(-process.processIdentifier, SIGKILL) }
        #expect(output.hasPrefix("early\ny\n"))
        #expect(output.utf8.count < 2 * 1024 * 1024)
    }

    @Test func failedPollStillWaitsForTheExit() throws {
        // More output than a pipe holds: the script can only exit if somebody keeps reading.
        let (process, _) = try readOutput(of: "sleep 0.3; head -c 300000 /dev/zero; exit 7", poll: { _, _, _ in
            errno = ENOMEM
            return -1
        })
        #expect(!process.isRunning)
        #expect(process.terminationStatus == 7)
    }

    @Test(arguments: [false, true]) func backgroundChildCanPrintAfterTheRun(streaming: Bool) throws {
        let directory = try makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let script = try makeTestScript("later.sh", in: directory, """
        (
          while [ ! -e "$0.returned" ]; do sleep 0.05; done
          sleep 0.2
          head -c 300000 /dev/zero && head -c 300000 /dev/zero >&2 && touch "$0.survived"
        ) &
        echo done
        """)
        let lock = NSLock()
        var updates = 0
        let result = try runScript(to: script.path, runInBash: false, streamOutput: streaming,
                                   onOutputUpdate: { _ in lock.withLock { updates += 1 } })
        #expect(result.out == "done\n")
        let updatesDuringRun = lock.withLock { updates }
        try Data().write(to: URL(fileURLWithPath: script.path + ".returned"))
        let deadline = Date().addingTimeInterval(20)
        while !FileManager.default.fileExists(atPath: script.path + ".survived"), Date() < deadline { usleep(20000) }
        #expect(FileManager.default.fileExists(atPath: script.path + ".survived"))
        #expect(lock.withLock { updates } == updatesDuringRun)
    }

    @Test func invalidBytesDoNotDiscardTheOutput() throws {
        let result = try runScript(to: "/bin/sh", args: ["-c", "printf 'caf\\351 ok\\n'; printf 'e\\377r' >&2"], runInBash: false)
        #expect(result.out == "caf\u{FFFD} ok\n")
        #expect(result.err == "e\u{FFFD}r")
        do {
            try runScript(to: "/bin/sh", args: ["-c", "printf 'e\\377r\\n' >&2; exit 1"], runInBash: false)
            Issue.record("The script must fail")
        } catch let error as ShellOutError {
            #expect(error.message == "e\u{FFFD}r")
        }
    }

    @Test func streamingStopsReadingClosedPipes() throws {
        var handlersAfterClose: [Bool] = []
        _ = try runScript(to: "/bin/sh", args: ["-c", "echo x; exec >&- 2>&-; sleep 0.6"], runInBash: false,
                          streamOutput: true, launchProcess: { process in
                              try process.run()
                              DispatchQueue.global().asyncAfter(deadline: .now() + 0.4) {
                                  for pipe in [process.standardOutput, process.standardError] {
                                      handlersAfterClose.append((pipe as? Pipe)?.fileHandleForReading.readabilityHandler != nil)
                                  }
                              }
                          })
        #expect(handlersAfterClose == [false, false])
    }
}

struct ShellQuotingTests {
    private static let names = ["John's_Plugin.1m.sh", "a(1).sh", "a&b.sh", "a$HOME.sh", "a b.sh", "a;b.sh", "a`b.sh", "a\"b.sh", "it's (1) $x.sh"]

    @Test(arguments: names) func scriptPathsAreTakenLiterally(name: String) throws {
        let directory = try makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let script = try makeTestScript(name, in: directory, "printf '%s|' ran \"$@\"")
        #expect(try runScript(to: script.path, args: ["", "x y"]).out == "ran||x y|")

        let terminal = try runScript(to: "/bin/bash", args: ["-c", buildTerminalCommand(script: script.path, args: ["", "x y"], loginShell: "/bin/bash")], runInBash: false)
        #expect(terminal.out == "ran||x y|")
    }

    @Test func commandsKeepShellExpansion() throws {
        #expect(try runScript(to: "/bin/bash", args: ["-c", buildTerminalCommand(script: "$SHELL_TOOL", args: ["hi"], env: ["SHELL_TOOL": "echo"], loginShell: "/bin/bash")], runInBash: false).out == "hi\n")
    }

    private static let hostileValues = [
        "a\\'; echo INJECTED; echo '", "x\\", "\\\\", "\\", "'foo\\'", "'foo'", "'O'\\''Reilly'", "'", "''", "", "a\\ b", "tab\there",
        "$HOME `id` $(id)", "a!b !! !$", ";", "&&", "|", ">", "*", "~", "#x", "%self", "{a,b}", "\"q\"", "é ● 🌍",
        "a'\u{301}; echo INJECTED; echo '\u{301}", "a \u{301};b", "'foo'\u{301}; echo INJECTED; echo '\u{301}'",
    ] + combinedCharacters
    /// Characters that quoting has to recognize even when they are the start of a longer grapheme.
    private static let combinedCharacters = ["'", "\\", "!", "\""].flatMap { character in
        ["\u{301}", "\u{200D}", "\u{FE0F}"].map { "a\(character)\($0)b" }
    }
    private static let multilineValues = ["a\nb", "a\r\nb", "\n", "a\\\nb", "'a\n'; echo INJECTED\necho '", "a!\n\nb"]
    private static let shells = ["/bin/sh", "/bin/bash", "/bin/zsh", "/bin/tcsh", "/bin/csh", "/bin/dash", "/bin/ksh",
                                 "/opt/homebrew/bin/fish", "/usr/local/bin/fish"]
        .filter { FileManager.default.isExecutableFile(atPath: $0) }

    /// Compared as bytes, so that a mismatch cannot hide in equal looking strings.
    /// Process hands arguments over decomposed, which is not what these tests are about.
    private func bytes(_ values: [String]) -> [[UInt8]] {
        values.map { Array($0.decomposedStringWithCanonicalMapping.utf8) }
    }

    private func run(_ command: String, in shell: String) throws -> [String] {
        let options = shell.hasSuffix("csh") ? ["-f"] : shell.hasSuffix("fish") ? ["--no-config"] : []
        let output = try runScript(to: shell, args: options + ["-c", command], runInBash: false).out
        return output.components(separatedBy: "\u{1}").dropLast()
    }

    @Test(arguments: shells) func quotedValuesSurviveEveryShell(shell: String) throws {
        let values = Self.hostileValues
        #expect(try bytes(run("/usr/bin/printf '%s\\001' " + values.map { $0.shellQuoted() }.joined(separator: " "), in: shell)) == bytes(values))
        // Quoting twice must not change what a quoted word stands for.
        for value in values { #expect(bytes([value.shellQuoted().quoteIfNeeded()]) == bytes([value.shellQuoted()])) }
        #expect(try run("/usr/bin/printf '%s\\001' " + ["'foo\\'", "'it'\\''s'"].map { $0.quoteIfNeeded() }.joined(separator: " "), in: shell)
            == ["foo\\", "it's"])
    }

    @Test(arguments: shells) func terminalCommandsPassValuesLiterally(shell: String) throws {
        let values = Self.hostileValues + Self.multilineValues
        let directory = try makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let script = try makeTestScript("back\\slash's\nline '\u{301}.sh", in: directory, """
        printf '%s\\001' "$@"
        i=0; while [ $i -lt \(values.count) ]; do eval "printf '%s\\\\001' \\"\\$V_$i\\""; i=$((i + 1)); done
        """)
        let environment = Dictionary(uniqueKeysWithValues: values.enumerated().map { ("V_\($0)", $1) })
        let command = buildTerminalCommand(script: script.path, args: values, env: environment, literalArguments: true, loginShell: shell)
        #expect(try bytes(run(command, in: shell)) == bytes(values + values))
        let background = try runScript(to: script.path, args: values, env: environment, literalArguments: true).out
        #expect(bytes(background.components(separatedBy: "\u{1}").dropLast()) == bytes(values + values))
    }

    @Test func appleScriptStringsKeepTheirValue() throws {
        for value in Self.hostileValues + Self.multilineValues {
            let output = try runScript(to: "/usr/bin/osascript", args: ["-e", "return \"\(value.appleScriptEscaped())\""], runInBash: false).out
            #expect(bytes([output]) == bytes([value + "\n"]))
        }
    }

    @Test func invalidVariableNamesDoNotReachTheShell() {
        let export = getEnvExportString(env: ["GOOD_1": "yes", "X;touch /tmp/x;Y": "1", "1BAD": "1", "A-B": "1", "": "1", "É": "1", "LINE\n": "1"], loginShell: "/bin/zsh")
        #expect(export.contains("GOOD_1='yes'"))
        for fragment in ["touch", "1BAD", "A-B", "É", "LINE"] { #expect(!export.contains(fragment)) }
    }
}

struct ScriptRunTests {
    private func launch(_ body: String, run: ScriptRun, in directory: URL) throws -> (Process, URL) {
        let script = try makeTestScript("run.sh", in: directory, "echo $$ > \"$0.pid\"\n" + body)
        let process = Process()
        process.executableURL = script
        try run.launch(process)
        let ready = directory.appendingPathComponent("run.sh.ready")
        let deadline = Date().addingTimeInterval(5)
        while !FileManager.default.fileExists(atPath: ready.path), Date() < deadline { usleep(5000) }
        try #require(FileManager.default.fileExists(atPath: ready.path))
        return (process, ready)
    }

    @Test func stoppedRunNeverLaunches() throws {
        let run = ScriptRun()
        run.stop()
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/true")
        #expect(throws: CocoaError.self) { try run.launch(process) }
        #expect(process.processIdentifier == 0)
    }

    @Test func quittingStopsScriptsThatIgnoreTermination() throws {
        let directory = try makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let center = NotificationCenter()
        let registry = RunningScriptRegistry(notificationCenter: center)
        let (process, _) = try launch("trap '' TERM\ntouch \"$0.ready\"\nwhile :; do sleep 0.05; done", run: ScriptRun(registry: registry), in: directory)
        center.post(name: NSApplication.willTerminateNotification, object: nil)
        process.waitUntilExit()
        #expect(process.terminationReason == .uncaughtSignal)
        #expect(process.terminationStatus == SIGKILL)

        let late = Process()
        late.executableURL = URL(fileURLWithPath: "/usr/bin/true")
        #expect(throws: CocoaError.self) { try ScriptRun(registry: registry).launch(late) }
    }

    /// The shell exits on SIGTERM, but a command it started ignores it.
    private static let stubbornChild = """
    (trap '' TERM; touch "$0.ready"; while :; do sleep 0.05; done) &
    echo $! > "$0.child"
    wait
    """

    private func child(in directory: URL) throws -> pid_t {
        try #require(processID(in: directory.appendingPathComponent("run.sh.child")))
    }

    private func waitForEnd(of pid: pid_t) -> Bool {
        let deadline = Date().addingTimeInterval(10)
        while isAlive(pid), Date() < deadline { usleep(20000) }
        return !isAlive(pid)
    }

    @Test(arguments: ["stop", "timeout", "finished"]) func childIgnoringTerminationIsKilledWithItsScript(reason: String) throws {
        let directory = try makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let run = ScriptRun(timeout: reason == "timeout" ? 1 : nil)
        let (process, _) = try launch(Self.stubbornChild, run: run, in: directory)
        let child = try child(in: directory)
        defer { kill(child, SIGKILL) }
        if reason != "timeout" { run.stop() }
        process.waitUntilExit()
        if reason == "finished" { run.finish() }
        #expect(waitForEnd(of: child))
        #expect((run.timeoutError != nil) == (reason == "timeout"))
    }

    @Test(arguments: [false, true]) func quittingKillsChildrenThatIgnoreTermination(stoppedBefore: Bool) throws {
        let directory = try makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let registry = RunningScriptRegistry(notificationCenter: NotificationCenter())
        let run = ScriptRun(registry: registry)
        let (process, _) = try launch(Self.stubbornChild, run: run, in: directory)
        let child = try child(in: directory)
        defer { kill(child, SIGKILL) }
        let start = Date()
        if stoppedBefore {
            run.stop()
            process.waitUntilExit()
            run.finish()
        }
        registry.terminateAll()
        // The child only ends when it is killed, and quitting has to wait for that.
        #expect(Date().timeIntervalSince(start) > 0.9)
        #expect(waitForEnd(of: child))
    }

    @Test(arguments: [false, true]) func childrenLeftByAFinishedScriptStayAlive(finished: Bool) throws {
        let directory = try makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let registry = RunningScriptRegistry(notificationCenter: NotificationCenter())
        let run = ScriptRun(timeout: 0.5, registry: registry)
        let (process, _) = try launch("sleep 30 &\necho $! > \"$0.child\"\ntouch \"$0.ready\"", run: run, in: directory)
        let child = try child(in: directory)
        defer { kill(child, SIGKILL) }
        process.waitUntilExit()
        if finished { run.finish() }
        run.stop()
        registry.terminateAll()
        usleep(1_500_000)
        #expect(isAlive(child))
        #expect(run.timeoutError == nil)
    }

    @Test func finishedRunReleasesItsProcess() throws {
        let run = ScriptRun()
        weak var process: Process?
        try autoreleasepool {
            try runScript(to: "/bin/echo", runInBash: false, launchProcess: {
                process = $0
                try run.launch($0)
            })
            run.finish()
        }
        let deadline = Date().addingTimeInterval(5)
        while process != nil, Date() < deadline { usleep(10000) }
        #expect(process == nil)
    }

    @Test func quittingLetsScriptsCleanUp() throws {
        let directory = try makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let registry = RunningScriptRegistry(notificationCenter: NotificationCenter())
        let (process, _) = try launch("trap 'touch \"$0.cleaned\"; exit 0' TERM\ntouch \"$0.ready\"\nwhile :; do sleep 0.05; done", run: ScriptRun(registry: registry), in: directory)
        registry.terminateAll()
        #expect(!process.isRunning)
        #expect(FileManager.default.fileExists(atPath: directory.path + "/run.sh.cleaned"))
    }
}
