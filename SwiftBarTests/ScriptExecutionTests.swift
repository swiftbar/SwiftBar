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

    @Test func outputWrittenByAHelperJustAfterExitIsKept() throws {
        let result = try runScript(to: "/bin/sh", args: ["-c", "(sleep 0.1; echo late) & echo early"], runInBash: false)
        #expect(result.out == "early\nlate\n")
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

        let terminal = try runScript(to: "/bin/bash", args: ["-c", buildTerminalCommand(script: script.path, args: ["", "x y"])], runInBash: false)
        #expect(terminal.out == "ran||x y|")
    }

    @Test func commandsKeepShellExpansion() throws {
        #expect(try runScript(to: "/bin/bash", args: ["-c", buildTerminalCommand(script: "$SHELL_TOOL", args: ["hi"], env: ["SHELL_TOOL": "echo"])], runInBash: false).out == "hi\n")
    }

    @Test func invalidVariableNamesDoNotReachTheShell() {
        let export = getEnvExportString(env: ["GOOD_1": "yes", "X;touch /tmp/x;Y": "1", "1BAD": "1", "A-B": "1", "": "1", "É": "1", "LINE\n": "1"])
        #expect(export.contains("GOOD_1=yes"))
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
