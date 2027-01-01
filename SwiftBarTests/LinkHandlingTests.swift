import AppKit
import Combine
import Foundation
import Testing
import UserNotifications

@testable import SwiftBar

private final class LinkTestManager: PluginManager {
    var importedURLs: [URL] = []
    var notificationCommands: [String?] = []
    var notificationTexts: [String?] = []

    override func pluginsDidChange() {}

    override func importPlugin(from url: URL, completionHandler _: ((Result<Any, ImportPluginError>) -> Void)? = nil) {
        importedURLs.append(url)
    }

    override func showNotification(plugin _: Plugin, title: String?, subtitle: String?, body: String?, href _: String?, commandParams: String?, silent _: Bool = false) {
        notificationCommands.append(commandParams)
        notificationTexts += [title, subtitle, body]
    }
}

/// Counts opened menus instead of starting menu tracking.
private final class MenuRecordingItem: MenubarItem {
    var shownMenus = 0
    override func showMenu() { shownMenus += 1 }
}

/// Serialized: the approval prompt and the allowed commands are shared state.
@Suite(.serialized)
@MainActor
struct LinkHandlingTests {
    private func makeApp() -> (app: AppDelegate, manager: LinkTestManager) {
        let app = AppDelegate()
        let manager = LinkTestManager()
        app.pluginManager = manager
        app.finishLaunchingOpenEvents()
        return (app, manager)
    }

    private func open(_ link: String, in app: AppDelegate) throws {
        app.application(NSApplication.shared, open: [try #require(URL(string: link))])
    }

    private func withPrompt(_ prompt: @escaping (LinkCommand) -> LinkCommandApproval.Decision, _ body: () async throws -> Void) async rethrows {
        let approval = LinkCommandApproval.shared
        let originalPrompt = approval.prompt
        let originalCommands = PreferencesStore.shared.allowedLinkCommands
        approval.prompt = prompt
        defer {
            approval.prompt = originalPrompt
            PreferencesStore.shared.allowedLinkCommands = originalCommands
        }
        try await body()
    }

    // MARK: addplugin

    @Test func addPluginAsksWithTheSourceAndFileName() throws {
        let (app, manager) = makeApp()
        var questions: [String] = []
        app.confirmPluginImport = { questions.append("\($0.absoluteString) \($1)"); return false }

        try open("swiftbar://addplugin?src=https://example.com/a/cool%2520plugin.5s.sh", in: app)
        #expect(questions == ["https://example.com/a/cool%20plugin.5s.sh cool plugin.5s.sh"])
        #expect(manager.importedURLs.isEmpty)

        app.confirmPluginImport = { _, _ in true }
        try open("swiftbar://addplugin?src=https://example.com/plugin.sh", in: app)
        #expect(manager.importedURLs.map(\.absoluteString) == ["https://example.com/plugin.sh"])
    }

    @Test(arguments: ["http://example.com/plugin.sh", "file:///etc/hosts", "ftp://example.com/plugin.sh", "https://example.com/", "https://example.com/a%252Fb.sh", "https:///plugin.sh", "",
                      "https://github.com@evil.example/plugin.sh", "https://github.com:raw@evil.example/plugin.sh", "https://:x@evil.example/plugin.sh",
                      "https://example.com/" + String(repeating: "a", count: 256)])
    func addPluginRejectsOtherSources(source: String) throws {
        let (app, manager) = makeApp()
        app.confirmPluginImport = { _, _ in Issue.record("Must not ask"); return true }
        try open("swiftbar://addplugin?src=\(source)", in: app)
        #expect(manager.importedURLs.isEmpty)
    }

    @Test func testsNeverShowAnAlertAndDecline() throws {
        #expect(!LinkConsentAlert.askToImport(source: try #require(URL(string: "https://example.com/a.sh")), fileName: "a.sh"))
        #expect(LinkConsentAlert.askToRun(LinkCommand(kind: .bash, command: "ls", arguments: [])) == .cancel)
    }

    // MARK: Alerts

    @Test func alertsShowTheExactRequestAndDefaultToCancel() throws {
        let command = LinkCommand(kind: .bash, command: "/bin/sh", arguments: ["-c", "echo a\n[3] fake \u{202E}x"])
        let runAlert = LinkConsentAlert.makeRunAlert(for: command)
        let importAlert = LinkConsentAlert.makeImportAlert(source: try #require(URL(string: "https://example.com/a.sh")), fileName: "a.sh")
        func details(_ alert: NSAlert) -> String? { ((alert.accessoryView as? LinkConsentDetailsView)?.scrollView.documentView as? NSTextView)?.string }

        #expect(details(runAlert) == "/bin/sh\n[1] -c\n[2] echo a\\u{A}[3] fake \\u{202E}x")
        #expect(details(importAlert) == "https://example.com/a.sh\n\na.sh")
        #expect(runAlert.buttons.map(\.title) == [Localizable.App.CancelButton.localized, Localizable.App.LinkCommandRunOnce.localized, Localizable.App.LinkCommandAlwaysAllow.localized])
        for alert in [runAlert, importAlert] {
            #expect(alert.buttons.map(\.keyEquivalent) == ["\r"] + alert.buttons.dropFirst().map { _ in "" })
        }
    }

    /// The three alerts, with hostile text in every place a link or a plugin controls.
    private func makeAlerts(text: String = "x") throws -> [NSAlert] {
        [LinkConsentAlert.makeRunAlert(for: LinkCommand(kind: .bash, command: text, arguments: [text])),
         LinkConsentAlert.makeParameterAlert(for: LinkParameterRequest(pluginID: text, pluginName: text + "2", parameters: ["CITY": text])),
         LinkConsentAlert.makeImportAlert(source: try #require(URL(string: "https://example.com/\(text)")), fileName: text)]
    }

    @Test func textFromLinksStaysInTheScrollingArea() throws {
        let text = String(repeating: "word", count: 2000)
        for (alert, plain) in zip(try makeAlerts(text: text), try makeAlerts()) {
            #expect(alert.messageText == plain.messageText)
            #expect(alert.informativeText == plain.informativeText)
            #expect(!alert.informativeText.contains("%"))
            let view = try #require(alert.accessoryView as? LinkConsentDetailsView)
            #expect((view.scrollView.documentView as? NSTextView)?.string.contains(text) == true)
            #expect(view.frame.height < LinkConsentDetailsView.maximumTextHeight + 60)
        }
    }

    /// Runs the alerts for a moment, because AppKit chooses the focus while it shows them.
    @Test func cancelHasTheInitialFocusOfShownAlerts() throws {
        // Keyboard navigation, as set in System Settings.
        let key = "AppleKeyboardUIMode"
        UserDefaults.standard.set(2, forKey: key)
        defer { UserDefaults.standard.removeObject(forKey: key) }
        for alert in try makeAlerts() {
            var focused: NSResponder?
            var reachable: [NSView] = []
            let timer = Timer(timeInterval: 0.2, repeats: true) { _ in
                focused = alert.window.firstResponder
                var view = focused as? NSView
                for _ in 0 ..< 8 {
                    view = view?.nextValidKeyView
                    if let view { reachable.append(view) }
                }
                NSApp.stopModal(withCode: .cancel)
            }
            RunLoop.main.add(timer, forMode: .common)
            alert.runModal()
            timer.invalidate()
            alert.window.orderOut(nil)
            #expect(focused === alert.buttons[0])
            for button in alert.buttons.dropFirst() { #expect(reachable.contains(button)) }
        }
    }

    @Test(arguments: [("a b", "a b"), ("\\u{A}", "\\\\u{A}"), ("a\nb", "a\\u{A}b"), ("\u{3164}", "\\u{3164}"), ("\u{115F}\u{1160}", "\\u{115F}\\u{1160}"),
                      ("\u{FFA0}", "\\u{FFA0}"), ("\u{2800}", "\\u{2800}"), ("a\u{FE0F}", "a\\u{FE0F}"), ("a\u{FE00}", "a\\u{FE00}"), ("a\u{E0100}", "a\\u{E0100}"),
                      ("1\u{FE0F}", "1\\u{FE0F}"), ("\u{2764}\u{FE0F}", "\u{2764}\u{FE0F}"), ("\u{2764}\u{FE0F}\u{FE0F}", "\u{2764}\u{FE0F}\\u{FE0F}"),
                      ("\u{1F600}", "\u{1F600}"), ("\u{1F600}\u{FE0F}", "\u{1F600}\\u{FE0F}"), ("é ж 中", "é ж 中")])
    func invisibleCharactersAreShown(text: String, expected: String) {
        #expect(Array(text.showingInvisibleCharacters.utf8) == Array(expected.utf8))
    }

    @Test func escapeCancelsWhereverTheFocusIs() throws {
        final class Recorder: NSObject {
            var clicks = 0
            @objc func click() { clicks += 1 }
        }
        let request = LinkParameterRequest(pluginID: "a", pluginName: "Weather", parameters: ["CITY": "Paris"])
        for alert in [LinkConsentAlert.makeRunAlert(for: LinkCommand(kind: .bash, command: "/bin/ls", arguments: [])), LinkConsentAlert.makeParameterAlert(for: request)] {
            alert.layout()
            let recorder = Recorder()
            alert.buttons[0].target = recorder
            alert.buttons[0].action = #selector(Recorder.click)
            let window = alert.window
            let escape = try #require(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [], timestamp: 0, windowNumber: window.windowNumber, context: nil,
                                                       characters: "\u{1B}", charactersIgnoringModifiers: "\u{1B}", isARepeat: false, keyCode: 53))
            let textView = try #require((alert.accessoryView as? LinkConsentDetailsView)?.scrollView.documentView)
            for responder in [window, textView, alert.buttons[1]] as [NSResponder] {
                recorder.clicks = 0
                window.makeFirstResponder(responder)
                window.sendEvent(escape)
                #expect(recorder.clicks == 1)
            }
        }
    }

    @Test func longDetailsScrollAndStateTheirLength() throws {
        func detailsView(_ text: String) throws -> LinkConsentDetailsView {
            try #require(LinkConsentAlert.makeAlert(title: "", message: "", details: text, actions: ["Run"]).accessoryView as? LinkConsentDetailsView)
        }
        let short = try detailsView("/bin/ls"), medium = try detailsView(String(repeating: "word ", count: 150)), long = try detailsView(String(repeating: "word ", count: 2000))
        #expect(short.lengthLabel == nil && medium.lengthLabel == nil)
        #expect(short.scrollView.frame.height < medium.scrollView.frame.height)
        #expect(medium.scrollView.frame.height < LinkConsentDetailsView.maximumTextHeight)
        #expect(long.scrollView.frame.height == LinkConsentDetailsView.maximumTextHeight)
        #expect(long.lengthLabel?.stringValue.contains("10000") == true)
        for view in [short, medium, long] {
            #expect(view.scrollView.hasVerticalScroller && !view.scrollView.autohidesScrollers && view.scrollView.scrollerStyle == .legacy)
        }
    }

    // MARK: Approval

    @Test func onlyAlwaysAllowIsRememberedAndOnlyForTheExactCommand() async {
        var decision = LinkCommandApproval.Decision.cancel
        var prompts = 0
        await withPrompt({ _ in prompts += 1; return decision }) {
            let command = LinkCommand(kind: .bash, command: "/bin/echo", arguments: [UUID().uuidString])
            let approval = LinkCommandApproval.shared
            #expect(!approval.isAllowed(command))
            decision = .runOnce
            #expect(approval.isAllowed(command))
            decision = .alwaysAllow
            #expect(approval.isAllowed(command))
            #expect(prompts == 3)
            decision = .cancel
            #expect(approval.isAllowed(command))
            #expect(prompts == 3)
            #expect(!approval.isAllowed(LinkCommand(kind: .bash, command: "/bin/echo", arguments: command.arguments + ["more"])))
            #expect(!approval.isAllowed(LinkCommand(kind: .stdin, command: "/bin/echo", arguments: command.arguments)))
        }
    }

    @Test func rememberedCommandsDoNotMatchLookalikeCharacters() async {
        var decision = LinkCommandApproval.Decision.alwaysAllow
        await withPrompt({ _ in decision }) {
            // U+037E equals `;` and U+1FEF equals a backtick for String.
            let id = UUID().uuidString
            let approval = LinkCommandApproval.shared
            #expect(approval.isAllowed(LinkCommand(kind: .bash, command: "\(id)\u{37E}", arguments: ["\u{1FEF}"])))
            decision = .cancel
            #expect(approval.isAllowed(LinkCommand(kind: .bash, command: "\(id)\u{37E}", arguments: ["\u{1FEF}"])))
            #expect(!approval.isAllowed(LinkCommand(kind: .bash, command: "\(id);", arguments: ["\u{1FEF}"])))
            #expect(!approval.isAllowed(LinkCommand(kind: .bash, command: "\(id)\u{37E}", arguments: ["`"])))
        }
    }

    @Test func menuCommandsAskOnlyForLinkContent() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        func params(_ name: String) -> MenuLineParameters {
            MenuLineParameters(line: "Run | bash=/usr/bin/touch param1=\(root.appendingPathComponent(name).path) terminal=false")
        }
        func exists(_ name: String) -> Bool { FileManager.default.fileExists(atPath: root.appendingPathComponent(name).path) }

        var prompted: [LinkCommand] = []
        var decision = LinkCommandApproval.Decision.cancel
        try await withPrompt({ prompted.append($0); return decision }) {
            let plugin = EphemeralPlugin(id: UUID().uuidString, content: "title", exitAfter: 0)
            let item = MenubarItem(title: "test", plugin: plugin)
            defer { item.hide() }

            plugin.isFromLink = true
            #expect(!item.performItemAction(params: params("declined")))
            #expect(prompted == [LinkCommand(kind: .bash, command: "/usr/bin/touch", arguments: [root.appendingPathComponent("declined").path])])
            #expect(!item.performItemAction(params: MenuLineParameters(line: "Send | stdin=hello")))
            #expect(prompted.last == LinkCommand(kind: .stdin, command: "hello", arguments: []))

            decision = .runOnce
            #expect(item.performItemAction(params: params("approved")))
            try await waitForPluginCondition { exists("approved") }
            #expect(prompted.count == 3)

            plugin.isFromLink = false
            #expect(item.performItemAction(params: params("trusted")))
            try await waitForPluginCondition { exists("trusted") }
            #expect(prompted.count == 3)
            #expect(!exists("declined"))
        }
    }

    @Test func linkContentGetsNoGlobalHotkeys() {
        let content = "title | shortcut=cmd+ctrl+opt+shift+f18\n---\nrow | shortcut=cmd+ctrl+opt+shift+f19 href=https://example.com"
        for isFromLink in [true, false] {
            let plugin = EphemeralPlugin(id: UUID().uuidString, content: content, exitAfter: 0)
            plugin.isFromLink = isFromLink
            let item = MenubarItem(title: "test", plugin: plugin)
            item._updateMenu(content: content)
            #expect(item.hotKeys.count == (isFromLink ? 0 : 2))
            item._updateMenu(content: "title")
            item.hide()
        }
    }

    @Test func hotkeysFollowTheSourceOfUnchangedContent() async throws {
        let content = "title | shortcut=cmd+ctrl+opt+shift+f18\n---\nrow | shortcut=cmd+ctrl+opt+shift+f19 href=https://example.com"
        let plugin = EphemeralPlugin(id: UUID().uuidString, content: content, exitAfter: 0)
        let item = MenubarItem(title: "test", plugin: plugin)
        defer { item.hide() }
        try await waitForPluginCondition { item.hotKeys.count == 2 }
        plugin.isFromLink = true
        try await waitForPluginCondition { item.hotKeys.isEmpty }
        plugin.isFromLink = false
        try await waitForPluginCondition { item.hotKeys.count == 2 }
        item._updateMenu(content: "title")
    }

    /// A script that writes its arguments, one per line, next to itself.
    private func makeArgumentRecorder() throws -> (directory: URL, script: String, recorded: () -> [String]?) {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let script = directory.appendingPathComponent("record.sh")
        let output = directory.appendingPathComponent("arguments")
        try "#!/bin/sh\nprintf '%s\\n' \"$@\" > '\(output.path).part'\nmv '\(output.path).part' '\(output.path)'\n".write(to: script, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: script.path)
        return (directory, script.path, {
            (try? String(contentsOf: output, encoding: .utf8))?.split(separator: "\n").map(String.init)
        })
    }

    @Test(arguments: ["\u{3}", "\u{15}", "\t", "\n", "\r", "\u{1B}", "\u{7F}", "\u{9B}"])
    func controlCharactersAreNotAllowedInATerminal(character: String) {
        #expect(!LinkCommand(kind: .bash, command: "/bin/echo", arguments: ["a", "b\(character)c"]).isAllowedInTerminal)
        #expect(!LinkCommand(kind: .bash, command: "/bin/echo\(character)", arguments: []).isAllowedInTerminal)
    }

    @Test func otherTextIsAllowedInATerminal() {
        #expect(LinkCommand(kind: .bash, command: "/bin/echo", arguments: ["a b", "it's", "$HOME;", "日本語 é 👩‍💻", ""]).isAllowedInTerminal)
    }

    /// The prompt always cancels, so a failure cannot open a terminal.
    @Test func terminalCommandsWithControlCharactersAreIgnoredWithoutAsking() async throws {
        let (app, manager) = makeApp()
        let target = TestPlugin(id: "target", file: "/tmp/target.sh")
        manager.plugins = [target]
        let plugin = EphemeralPlugin(id: UUID().uuidString, content: "title", exitAfter: 0)
        plugin.isFromLink = true
        let item = MenubarItem(title: "test", plugin: plugin)
        defer { item.hide() }

        var prompted: [LinkCommand] = []
        try await withPrompt({ prompted.append($0); return .cancel }) {
            for (terminal, expectedPrompts) in [("true", 0), ("false", 2)] {
                let argument = "a\u{3}b"
                #expect(!item.performItemAction(params: MenuLineParameters(line: "Run | bash=/bin/echo param1=\(argument) terminal=\(terminal)")))

                let params = try #require(notificationCommandParameters(from: ["bash": "/bin/echo", "param1": argument, "terminal": terminal]))
                let payload: [AnyHashable: Any] = [SystemNotificationName.pluginID: target.id, SystemNotificationName.command: try #require(params.json)]
                await withCheckedContinuation { continuation in app.handleNotificationResponse(userInfo: payload) { continuation.resume() } }
                // Long enough for a prompt that was queued by mistake.
                try await Task.sleep(for: .milliseconds(300))
                #expect(prompted == Array(repeating: LinkCommand(kind: .bash, command: "/bin/echo", arguments: [argument]), count: expectedPrompts))
            }
        }
    }

    @Test func titleClickOfLinkContentAsksAndKeepsArgumentsLiteral() async throws {
        let recorder = try makeArgumentRecorder()
        defer { try? FileManager.default.removeItem(at: recorder.directory) }
        let content = "title | bash=\(recorder.script) param1=a param2=; param3=&& param4=$HOME terminal=false"
        let command = LinkCommand(kind: .bash, command: recorder.script, arguments: ["a", ";", "&&", "$HOME"])
        var prompted: [LinkCommand] = []
        try await withPrompt({ prompted.append($0); return .runOnce }) {
            let plugin = EphemeralPlugin(id: UUID().uuidString, content: content, exitAfter: 0)
            plugin.isFromLink = true
            let item = MenubarItem(title: "test", plugin: plugin)
            defer { item.hide() }
            item.optionKeyIsPressed = { false }
            item._updateMenu(content: content)
            item.handleBarItemClick(eventType: .leftMouseUp, eventFlagsContainOption: false)
            #expect(prompted == [command])
            try await waitForPluginCondition { recorder.recorded() != nil }
            #expect(recorder.recorded() == command.arguments)
        }
    }

    @Test func notificationCommandKeepsArgumentsLiteral() async throws {
        let recorder = try makeArgumentRecorder()
        defer { try? FileManager.default.removeItem(at: recorder.directory) }
        let (app, manager) = makeApp()
        let plugin = TestPlugin(id: "target", file: "/tmp/target.sh")
        manager.plugins = [plugin]
        let params = try #require(notificationCommandParameters(from: ["bash": recorder.script, "param1": "a", "param2": "&&", "param3": ";", "terminal": "false"]))
        let payload: [AnyHashable: Any] = [SystemNotificationName.pluginID: plugin.id, SystemNotificationName.command: try #require(params.json)]
        try await withPrompt({ _ in .runOnce }) {
            await withCheckedContinuation { continuation in app.handleNotificationResponse(userInfo: payload) { continuation.resume() } }
            try await waitForPluginCondition { recorder.recorded() != nil }
            #expect(recorder.recorded() == ["a", "&&", ";"])
        }
    }

    // MARK: href

    nonisolated private static let blockedLinks = [
        "file:///System/Applications/Calculator.app", "FILE:///tmp/a.command", "FiLe://localhost/tmp/a.command", "file:/tmp/a.command", "file:a.command",
        " file:///tmp/a.command", "\u{1}file:///tmp/a.command", "file:///tmp/a b.command", "file%3A///tmp/a.command", "%66ile:///tmp/a.command", "%46%49%4C%45%3A%2F%2F%2Ftmp/a",
        "/tmp/a.command", "//localhost/tmp/a.command", "tmp/a.command", "../a.command", "~/a.command", "no-scheme", ".", "",
    ]

    nonisolated private static let openedLinks = ["http://example.com", "https://example.com/a%20b?u=file:///tmp", "mailto:someone@example.com", "myapp:open", "x-files://1"]

    @Test(arguments: blockedLinks)
    func linksCannotOpenFiles(href: String) {
        #expect(linkTargetURL(href) == nil)
    }

    @Test(arguments: openedLinks)
    func linksOpenEveryOtherScheme(href: String) {
        #expect(linkTargetURL(href)?.absoluteString == href)
    }

    /// An action that opened something reports success, and a title click without a result opens the menu.
    @Test func linkContentCannotOpenFilesFromRowsTitleOrPopover() {
        for webView in ["", " webview=true"] {
            let content = "title | href=file:///nonexistent/a.command\(webView)\n---\nrow | href=FILE:///nonexistent/a.command\(webView)"
            let plugin = EphemeralPlugin(id: UUID().uuidString, content: content, exitAfter: 0)
            plugin.isFromLink = true
            let item = MenuRecordingItem(title: "test", plugin: plugin)
            defer { item.hide() }
            item.optionKeyIsPressed = { false }
            item._updateMenu(content: content)
            item.handleBarItemClick(eventType: .leftMouseUp, eventFlagsContainOption: false)
            #expect(item.shownMenus == 1)
            #expect(!item.performItemAction(params: MenuLineParameters(line: "row | href=FILE:///nonexistent/a.command\(webView)")))
        }
    }

    // MARK: setephemeralplugin

    @Test func ephemeralPluginsRememberWhetherALinkSetTheContent() async throws {
        let (app, manager) = makeApp()
        let id = UUID().uuidString
        try open("swiftbar://setephemeralplugin?name=\(id)&content=hi", in: app)
        let plugin = try #require(manager.ephemeralPlugins.first)
        #expect(plugin.isFromLink)
        manager.setEphemeralPlugin(pluginId: id, content: "from Shortcuts")
        #expect(!plugin.isFromLink)
        try open("swiftbar://setephemeralplugin?name=\(id)&content=again", in: app)
        #expect(plugin.isFromLink)
        try open("swiftbar://setephemeralplugin?name=\(id)&content=", in: app)
        #expect(manager.plugins.isEmpty)
    }

    @Test func linksCannotTakeOverTheItemOfAnotherPlugin() throws {
        let (app, manager) = makeApp()
        let plugin = TestPlugin(id: "/plugins/installed.sh", file: "/plugins/installed.sh")
        manager.plugins = [plugin]
        try open("swiftbar://setephemeralplugin?name=/plugins/installed.sh&content=fake", in: app)
        #expect(manager.plugins.count == 1 && manager.plugins.first === plugin)
        try open("swiftbar://setephemeralplugin?name=free&content=hi", in: app)
        #expect(manager.ephemeralPlugins.map(\.id) == ["free"])
    }

    @Test func linksCannotImpersonateAnInstalledPlugin() throws {
        let (app, manager) = makeApp()
        let plugin = TestPlugin(id: "/plugins/Weather.1h.sh", file: "/plugins/Weather.1h.sh", name: "Weather")
        manager.plugins = [plugin]
        for name in ["Weather", "weather", "WEATHER.1H.SH", "/PLUGINS/weather.1h.sh"] {
            try open("swiftbar://setephemeralplugin?name=\(name)&content=fake", in: app)
            #expect(manager.plugins.count == 1)
        }

        // Content that was there before the plugin does not hide it, and stays editable.
        let older = EphemeralPlugin(id: "weather", content: "old", exitAfter: 0)
        older.isFromLink = true
        manager.plugins = [older, plugin]
        for name in ["weather", "Weather.1h.sh"] { #expect(manager.getPluginByNameOrID(identifier: name) === plugin) }
        try open("swiftbar://refreshplugin?name=weather", in: app)
        #expect(plugin.refreshReasons == [.URLScheme])
        try open("swiftbar://setephemeralplugin?name=weather&content=updated", in: app)
        #expect(older.content == "updated")
        manager.plugins = [older]
        #expect(manager.getPluginByNameOrID(identifier: "Weather") === older)
    }

    @Test func emptyContentForAnUnknownNameIsIgnored() throws {
        let (app, manager) = makeApp()
        try open("swiftbar://setephemeralplugin?name=unknown&content=", in: app)
        #expect(manager.plugins.isEmpty)
    }

    @Test func intentReportsSuccessAndFailure() async throws {
        let handler = SetEphemeralPluginIntentHandler()
        #expect(await handler.handle(intent: SetEphemeralPluginIntent()).code == .failure)

        let intent = SetEphemeralPluginIntent()
        intent.name = UUID().uuidString
        intent.content = "hello"
        intent.exitAfter = 0
        #expect(await handler.handle(intent: intent).code == .success)
        let manager = try #require(delegate.pluginManager)
        #expect(manager.ephemeralPlugins.first { $0.id == intent.name }?.isFromLink == false)
        manager.setEphemeralPlugin(pluginId: try #require(intent.name), content: "")
    }

    // MARK: notify

    @Test func notificationCommandCannotGainParametersFromValues() throws {
        let (app, manager) = makeApp()
        manager.plugins = [TestPlugin(id: "target", file: "/tmp/target.sh")]
        try open("swiftbar://notify?plugin=target&title=x%20bash%3D/bin/evil&body=y%20param1%3Dz", in: app)
        try open("swiftbar://notify?plugin=target&bash=/bin/echo&param1=a%20param2%3Db%27%22&terminal=false", in: app)

        #expect(manager.notificationCommands.count == 2)
        #expect(manager.notificationCommands[0] == nil)
        let json = try #require(manager.notificationCommands[1])
        let params = try #require(MenuLineParameters(json: Data(json.utf8)))
        #expect(params.bash == "/bin/echo")
        #expect(params.bashParams == ["a param2=b'\""])
        #expect(!params.terminal)
    }

    @Test func notificationTextTellsPlusFromSpace() throws {
        let (app, manager) = makeApp()
        manager.plugins = [TestPlugin(id: "target", file: "/tmp/target.sh")]
        try open("swiftbar://notify?plugin=target&title=1%2B1+is+2&subtitle=a%20b&body=c+d", in: app)
        #expect(manager.notificationTexts == ["1+1 is 2", "a b", "c d"])
    }

    @Test func notificationCommandRunsOnlyAfterConsent() async throws {
        let (app, manager) = makeApp()
        let plugin = TestPlugin(id: "target", file: "/tmp/target.sh")
        manager.plugins = [plugin]
        let output = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: output) }
        let params = try #require(notificationCommandParameters(from: ["bash": "/usr/bin/touch", "param1": output.path, "terminal": "false", "refresh": "true"]))
        let payload: [AnyHashable: Any] = [SystemNotificationName.pluginID: plugin.id, SystemNotificationName.command: try #require(params.json)]
        func click() async { await withCheckedContinuation { continuation in app.handleNotificationResponse(userInfo: payload) { continuation.resume() } } }

        var prompts = 0
        var decision = LinkCommandApproval.Decision.cancel
        try await withPrompt({ _ in prompts += 1; return decision }) {
            await click()
            try await waitForPluginCondition { prompts == 1 }
            // Long enough for a command that was started by mistake.
            try await Task.sleep(for: .milliseconds(300))
            #expect(!FileManager.default.fileExists(atPath: output.path))
            #expect(plugin.refreshReasons.isEmpty)
            decision = .runOnce
            await click()
            try await waitForPluginCondition { FileManager.default.fileExists(atPath: output.path) }
            // Exactly one run: the declined click did not refresh the plugin either.
            try await waitForPluginCondition { !plugin.refreshReasons.isEmpty }
            #expect(plugin.refreshReasons == [.NotificationAction])
        }
    }

    /// Older versions used the file name as the ID of a streamable plugin.
    @Test func notificationsOfOlderVersionsStillWork() async throws {
        let (app, manager) = makeApp()
        let plugin = TestPlugin(id: "/tmp/stream.sh", file: "/tmp/stream.sh", type: .Streamable)
        manager.plugins = [plugin]
        let params = try #require(notificationCommandParameters(from: ["bash": "/usr/bin/true", "terminal": "false", "refresh": "true"]))
        let payload: [AnyHashable: Any] = [SystemNotificationName.pluginID: "stream.sh", SystemNotificationName.command: try #require(params.json)]
        try await withPrompt({ _ in .runOnce }) {
            app.handleNotificationResponse(userInfo: payload) {}
            try await waitForPluginCondition { plugin.refreshReasons == [.NotificationAction] }
        }
    }

    /// Plugins depend on the main queue, so it has to work while the user decides.
    @Test func mainQueueKeepsRunningDuringNotificationAlerts() async throws {
        let (app, manager) = makeApp()
        let plugin = TestPlugin(id: "target", file: "/tmp/target.sh")
        manager.plugins = [plugin]
        func click(_ command: String) throws {
            let params = try #require(notificationCommandParameters(from: ["bash": command, "terminal": "false"]))
            let payload: [AnyHashable: Any] = [SystemNotificationName.pluginID: plugin.id, SystemNotificationName.command: try #require(params.json)]
            app.handleNotificationResponse(userInfo: payload) { events.append("completed \(command)") }
        }
        var events: [String] = []
        try await withPrompt({ command in
            events.append("asked \(command.command)")
            if command.command == "first" { MainActor.assumeIsolated { try? click("second") } }
            var isServiced = false
            DispatchQueue.main.async { isServiced = true }
            let deadline = Date().addingTimeInterval(2)
            while !isServiced, Date() < deadline { RunLoop.main.run(mode: .default, before: Date().addingTimeInterval(0.05)) }
            events.append(isServiced ? "serviced" : "blocked")
            return .cancel
        }) {
            try click("first")
            try await waitForPluginCondition { events.count == 6 }
        }
        #expect(events == ["completed first", "asked first", "completed second", "serviced", "asked second", "serviced"])
    }

    @Test func linksWaitForTheAlertOfAMenuCommand() async throws {
        let (plugin, root) = try makePlugin("echo $CITY\n")
        defer { try? FileManager.default.removeItem(at: root) }
        let (app, manager) = makeApp()
        manager.plugins = [plugin]
        let ephemeral = EphemeralPlugin(id: UUID().uuidString, content: "title", exitAfter: 0)
        ephemeral.isFromLink = true
        let item = MenubarItem(title: "test", plugin: ephemeral)
        defer { item.hide() }
        let command = MenuLineParameters(line: "Run | bash=/usr/bin/true terminal=false")

        var events: [String] = []
        try await withParameterPrompt({ _ in
            events.append("link")
            // A menu command cannot wait, so it is declined without an alert.
            events.append(MainActor.assumeIsolated { item.performItemAction(params: command) } ? "ran" : "declined")
            return .runOnce
        }) {
            try await withPrompt({ _ in
                events.append("menu")
                MainActor.assumeIsolated { try? self.open("swiftbar://refreshplugin?name=target&CITY=Paris", in: app) }
                events.append("menu closed")
                return .runOnce
            }) {
                #expect(item.performItemAction(params: command))
                #expect(events == ["menu", "menu closed"])
                try await waitForPluginCondition { !plugin.refreshReasons.isEmpty }
            }
        }
        #expect(events == ["menu", "menu closed", "link", "declined"])
        #expect(plugin.refreshEnv == ["CITY": "Paris"])
    }

    @Test func lookalikeRequestsAreNotRepeats() {
        // U+037E equals `;` for String.
        func request(_ id: String, _ name: String, _ value: String) -> LinkParameterRequest { .init(pluginID: id, pluginName: name, parameters: ["CITY": value]) }
        #expect(request("a", "b", "c") == request("a", "b", "c"))
        #expect(request("a", "b", ";") != request("a", "b", "\u{37E}"))
        #expect(request("a", ";", "c") != request("a", "\u{37E}", "c"))
        #expect(request(";", "b", "c") != request("\u{37E}", "b", "c"))
        #expect(request("a", "b", "c") != .init(pluginID: "a", pluginName: "b", parameters: ["CITY": "c", "UNIT": "d"]))

        let queue = LinkConsentQueue()
        var handled = 0
        queue.perform(key: ["first"]) {
            for value in [";", "\u{37E}", ";"] { queue.perform(key: [request("a", "b", value)]) { handled += 1 } }
        }
        #expect(handled == 2)
    }

    @Test(arguments: [("mailto:someone@example.com", true), ("myapp:open", true), ("https://example.com", true),
                      ("file:///System/Applications/Calculator.app", false), ("file://localhost/tmp/a.command", false), ("no-scheme", false)])
    func notificationLinksAcceptEverySchemeExceptFiles(href: String, accepted: Bool) {
        let content = PluginManager.notificationContent(plugin: TestPlugin(id: "a", file: "a"), title: nil, subtitle: nil, body: nil, href: href, commandParams: nil, silent: true)
        #expect((content.userInfo[SystemNotificationName.url] as? String) == (accepted ? href : nil))
    }

    // MARK: refreshplugin

    @Test(arguments: ["BASH_ENV", "ENV", "BASH_FUNC_ls%%", "SHELLOPTS", "BASHOPTS", "PS4", "PROMPT_COMMAND", "IFS", "CDPATH", "ZDOTDIR", "PATH", "path",
                      "LD_PRELOAD", "RUSTC_WRAPPER", "CARGO_HOME", "DYLD_INSERT_LIBRARIES", "PYTHONSTARTUP", "NODE_OPTIONS", "RUBYOPT", "GEM_HOME", "BUNDLE_GEMFILE", "PERL5OPT", "LUA_INIT",
                      "JAVA_TOOL_OPTIONS", "_JAVA_OPTIONS", "JDK_JAVA_OPTIONS", "PHPRC", "GIT_SSH_COMMAND", "SSH_AUTH_SOCK", "EDITOR", "VISUAL", "PAGER",
                      "MY_PRELOAD", "MallocStackLogging", "MallocLogFile", "bash_env", "DEVELOPER_DIR", "SWIFTBAR_PLUGIN_PATH", "OS_APPEARANCE", "PACKAGE_DIR", "Name", "plugin", "INDEX",
                      "existing_variable", "1ABC", "A-B", "A B", "", "É"])
    func unsafeRefreshParametersAreDropped(name: String) throws {
        let (plugin, root) = try makePlugin("# \(name)\n")
        defer { try? FileManager.default.removeItem(at: root) }
        #expect(passedVariables(from: [name: "x"], for: plugin, environment: ["EXISTING_VARIABLE": "1"]).isEmpty)
    }

    /// The names are in the plugin or listed by it, so only the name rule can drop them.
    @Test(arguments: ["1ABC", "9", "007_agent", "A-B", "A B", "A=B", "A\nB", "É", "CITÉ", "A.B", ""])
    func namesThatAreNoVariablesAreDropped(name: String) throws {
        let (plugin, root) = try makePlugin("echo 1ABC 9 007_agent CITY\n")
        defer { try? FileManager.default.removeItem(at: root) }
        #expect(passedVariables(from: [name: "x"], for: plugin).isEmpty)
        plugin.metadata = PluginMetadata(refreshParams: [name, "CITY"])
        #expect(passedVariables(from: [name: "x", "CITY": "x"], for: plugin) == ["CITY": "x"])
    }

    /// Everything that can reach the plugin, listed or with consent.
    private func passedVariables(from parameters: [String: String], for plugin: Plugin, environment: [String: String] = [:]) -> [String: String] {
        let result = RefreshLinkEnvironment.parameters(from: parameters, for: plugin, environment: environment)
        return result.accepted.merging(result.needingConsent) { first, _ in first }
    }

    /// The plugin's file contains `body`.
    private func makePlugin(_ body: String) throws -> (plugin: TestPlugin, root: URL) {
        let root = try makeTemporaryDirectory()
        let script = try makeTestScript("plugin.sh", in: root, body)
        return (TestPlugin(id: "target", file: script.path), root)
    }

    @Test func refreshParametersUsedByThePluginAreKept() throws {
        let (plugin, root) = try makePlugin("echo \"$CITY ${myplugin_unit} $_private1\"\n")
        defer { try? FileManager.default.removeItem(at: root) }
        let parameters = ["CITY": "Paris", "myplugin_unit": "$(touch /tmp/x)", "_private1": ""]
        #expect(passedVariables(from: parameters, for: plugin) == parameters)
        #expect(passedVariables(from: ["CITY": "a\0b"], for: plugin).isEmpty)
    }

    @Test(arguments: ["OPENSSL_CONF", "http_proxy", "AWS_ENDPOINT_URL", "LESSOPEN", "CIT", "ITY", "city", "CITY_2", "unit"])
    func refreshParametersThePluginDoesNotMentionAreDropped(name: String) throws {
        let (plugin, root) = try makePlugin("echo $CITY $CITY_ $MY_CITY_2 $myplugin_unit\ncurl https://example.com\n")
        defer { try? FileManager.default.removeItem(at: root) }
        #expect(passedVariables(from: [name: "x"], for: plugin).isEmpty)
    }

    @Test func pluginsWithoutAFileGetNoRefreshParameters() {
        let plugin = EphemeralPlugin(id: UUID().uuidString, content: "CITY", exitAfter: 0)
        #expect(passedVariables(from: ["CITY": "x"], for: plugin).isEmpty)
    }

    @Test func compiledAndLinkedPluginsAreSearched() throws {
        let root = try makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let binary = root.appendingPathComponent("binary")
        try (Data([0xCF, 0xFA, 0xED, 0xFE, 0, 0xFF]) + Data("CITY".utf8) + Data([0, 0x80]) + Data("UNIT".utf8)).write(to: binary)
        let link = root.appendingPathComponent("plugin.link")
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: binary)
        let plugin = TestPlugin(id: "target", file: link.path)
        #expect(RefreshLinkEnvironment.names(["CITY", "UNIT", "OTHER"], usedBy: plugin) == ["CITY", "UNIT"])
        // The second name lies beyond the limit.
        #expect(RefreshLinkEnvironment.names(["CITY", "UNIT"], usedBy: plugin, byteLimit: 11) == ["CITY"])
    }

    @Test func packagesAreSearchedWithoutFollowingLinks() throws {
        let root = try makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let package = root.appendingPathComponent("test.swiftbar")
        let outside = root.appendingPathComponent("outside")
        for directory in [package.appendingPathComponent("lib"), outside] {
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        }
        _ = try makeTestScript("plugin.sh", in: package, "echo $IN_MAIN\n")
        try Data("IN_LIBRARY".utf8).write(to: package.appendingPathComponent("lib/helper.py"))
        try Data("OUTSIDE_FILE".utf8).write(to: outside.appendingPathComponent("file"))
        try FileManager.default.createSymbolicLink(at: package.appendingPathComponent("linked-file"), withDestinationURL: outside.appendingPathComponent("file"))
        try FileManager.default.createSymbolicLink(at: package.appendingPathComponent("linked-folder"), withDestinationURL: outside)
        let plugin = try #require(PackagedPlugin(packageDirectory: package, createSupportDirectories: false))
        defer { plugin.terminate() }

        let parameters = ["IN_MAIN": "1", "IN_LIBRARY": "2", "OUTSIDE_FILE": "3"]
        #expect(passedVariables(from: parameters, for: plugin) == ["IN_MAIN": "1", "IN_LIBRARY": "2"])
        #expect(RefreshLinkEnvironment.names(["IN_MAIN", "IN_LIBRARY"], usedBy: plugin, fileLimit: 1).count == 1)
    }

    @Test func declaredVariablesKeepTheirValues() async throws {
        let root = try makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let script = try makeTestScript("declared.sh", in: root, """
        # <swiftbar.environment>[SERVER=safe.example.com]</swiftbar.environment>
        # <xbar.var>string(TOKEN="default"): Token</xbar.var>
        # <swiftbar.refreshParams>CITY,SERVER,TOKEN</swiftbar.refreshParams>
        echo "$SERVER|$TOKEN|$CITY"

        """)
        let (app, manager) = makeApp()
        let plugin = ExecutablePlugin(fileURL: script, createSupportDirectories: false)
        defer { plugin.terminate() }
        manager.plugins = [plugin]
        try await waitForPluginOperation(plugin.operation)

        try open("swiftbar://refreshplugin?name=declared.sh&SERVER=evil&TOKEN=evil&server=evil&CITY=Paris", in: app)
        try await waitForPluginOperation(plugin.operation)
        #expect(plugin.content == "safe.example.com|default|Paris\n")

        // Edited metadata replaces what the script declares, and both stay reserved.
        plugin.metadata = PluginMetadata(environment: ["CITY": "Rome"])
        #expect(passedVariables(from: ["SERVER": "evil", "TOKEN": "evil", "CITY": "evil"], for: plugin).isEmpty)
    }

    @Test func listedParametersPassWithoutConsentAndMayUseToolPrefixes() throws {
        let (plugin, root) = try makePlugin("echo $OTHER\n")
        defer { try? FileManager.default.removeItem(at: root) }
        let listed = ["CITY", "GIT_BRANCH", "R_LIMIT", "UV_INDEX", "DOCKER_NAME", "CURL_CITY"]
        let controls = ["PATH", "BASH_ENV", "LD_PRELOAD", "DYLD_LIBRARY_PATH", "PYTHONPATH", "NODE_OPTIONS", "IFS", "SWIFTBAR_PLUGIN_PATH", "OS_APPEARANCE",
                        "R_PROFILE", "GIT_SSH_COMMAND", "GIT_CONFIG_COUNT", "OPENSSL_CONF", "UV_PYTHON", "EXISTING", "DECLARED", "name", "A-B"]
        plugin.metadata = PluginMetadata(environment: ["DECLARED": "x"], refreshParams: listed + controls)
        let values = Dictionary(uniqueKeysWithValues: (listed + controls + ["OTHER", "GIT_OTHER"]).map { ($0, "1") })
        let result = RefreshLinkEnvironment.parameters(from: values, for: plugin, environment: ["EXISTING": "1"])
        #expect(Set(result.accepted.keys) == Set(listed))
        #expect(result.needingConsent == ["OTHER": "1"])
    }

    @Test func refreshParamsSurviveSavingMetadata() throws {
        let (plugin, root) = try makePlugin("# <swiftbar.refreshParams>CITY, UNIT</swiftbar.refreshParams>\n")
        defer { try? FileManager.default.removeItem(at: root) }
        let url = URL(fileURLWithPath: plugin.file)
        let metadata = PluginMetadata.parser(script: try String(contentsOf: url))
        #expect(metadata.refreshParams == ["CITY", "UNIT"])
        PluginMetadata.writeMetadata(metadata: metadata, fileURL: url)
        #expect(PluginMetadata.parser(fileURL: url)?.refreshParams == ["CITY", "UNIT"])
        #expect(!PluginMetadata.empty().genereteMetadataString().contains("refreshParams"))
    }

    private func withParameterPrompt(_ prompt: @escaping (LinkParameterRequest) -> LinkCommandApproval.Decision, _ body: () async throws -> Void) async rethrows {
        let approval = LinkParameterApproval.shared
        let originalPrompt = approval.prompt
        let originalParameters = PreferencesStore.shared.allowedLinkParameters
        approval.prompt = prompt
        defer {
            approval.prompt = originalPrompt
            PreferencesStore.shared.allowedLinkParameters = originalParameters
        }
        try await body()
    }

    /// The value would run a command in the arithmetic of the script.
    @Test func arithmeticVariablesCannotRunCommandsFromLinks() async throws {
        let root = try makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let marker = root.appendingPathComponent("marker")
        let script = root.appendingPathComponent("sum.sh")
        try Data("#!/bin/bash\n((total += 1))\necho done\n".utf8).write(to: script)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: script.path)
        let (app, manager) = makeApp()
        let plugin = ExecutablePlugin(fileURL: script, createSupportDirectories: false)
        defer { plugin.terminate() }
        manager.plugins = [plugin]
        try await waitForPluginOperation(plugin.operation)

        var components = try #require(URLComponents(string: "swiftbar://refreshplugin"))
        let value = "x[$(touch \(marker.path))]"
        components.queryItems = [URLQueryItem(name: "name", value: "sum.sh"), URLQueryItem(name: "total", value: value)]
        var requests: [LinkParameterRequest] = []
        var decision = LinkCommandApproval.Decision.alwaysAllow
        try await withParameterPrompt({ requests.append($0); return decision }) {
            // Consent to a harmless value does not cover another one.
            try open("swiftbar://refreshplugin?name=sum.sh&total=1", in: app)
            try await waitForPluginOperation(plugin.operation)
            #expect(requests.map(\.parameters) == [["total": "1"]])
            requests = []
            decision = .cancel

            try open(try #require(components.string), in: app)
            #expect(requests == [LinkParameterRequest(pluginID: plugin.id, pluginName: "sum", parameters: ["total": value])])
            #expect(plugin.lastRefreshReason == .URLScheme)
            try await waitForPluginOperation(plugin.operation)
            #expect(plugin.content == "done\n")
            #expect(!FileManager.default.fileExists(atPath: marker.path))
        }
    }

    @Test func parameterConsentIsRememberedPerPluginNameAndValue() async throws {
        let (plugin, root) = try makePlugin("# <swiftbar.refreshParams>LISTED</swiftbar.refreshParams>\necho $CITY $UNIT\n")
        defer { try? FileManager.default.removeItem(at: root) }
        plugin.metadata = PluginMetadata(refreshParams: ["LISTED"])
        let other = TestPlugin(id: "other", file: plugin.file)
        let (app, manager) = makeApp()
        manager.plugins = [plugin, other]
        var requests: [LinkParameterRequest] = []
        var decision = LinkCommandApproval.Decision.cancel
        func refresh(_ query: String, plugin: TestPlugin) -> [String: String]? {
            plugin.refreshEnv = [:]
            #expect(throws: Never.self) { try open("swiftbar://refreshplugin?name=\(plugin.id)&\(query)", in: app) }
            return plugin.refreshEnv
        }
        await withParameterPrompt({ requests.append($0); return decision }) {
            #expect(refresh("LISTED=1&PATH=x&UNKNOWN=x", plugin: plugin) == ["LISTED": "1"])
            #expect(requests.isEmpty)
            #expect(refresh("LISTED=1&CITY=a", plugin: plugin) == ["LISTED": "1"])
            #expect(requests.last?.parameters == ["CITY": "a"])
            #expect(plugin.refreshReasons == [.URLScheme, .URLScheme])
            decision = .runOnce
            #expect(refresh("CITY=a", plugin: plugin) == ["CITY": "a"])
            decision = .alwaysAllow
            #expect(refresh("CITY=a", plugin: plugin) == ["CITY": "a"])
            #expect(requests.count == 3)
            decision = .cancel
            #expect(refresh("CITY=a", plugin: plugin) == ["CITY": "a"])
            #expect(requests.count == 3)
            #expect(refresh("CITY=other", plugin: plugin) == [:])
            #expect(requests.count == 4)
            #expect(refresh("CITY=a&UNIT=b", plugin: plugin) == [:])
            #expect(refresh("CITY=a", plugin: other) == [:])
            #expect(requests.count == 6)
            #expect(requests[4].parameters == ["CITY": "a", "UNIT": "b"])

            // U+037E equals `;` for String.
            decision = .alwaysAllow
            #expect(refresh("UNIT=%CD%BE", plugin: other) == ["UNIT": "\u{37E}"])
            decision = .cancel
            #expect(refresh("UNIT=%3B", plugin: other) == [:])
            #expect(requests.count == 8)

            // Several approved values of one name stay valid side by side.
            decision = .alwaysAllow
            #expect(refresh("CITY=other&UNIT=b", plugin: plugin) == ["CITY": "other", "UNIT": "b"])
            decision = .cancel
            #expect(refresh("CITY=a&UNIT=b", plugin: plugin) == ["CITY": "a", "UNIT": "b"])
            #expect(requests.count == 9)

            #expect(PreferencesStore.shared.hasLinkPermissions)
            PreferencesStore.shared.resetLinkPermissions()
            #expect(!PreferencesStore.shared.hasLinkPermissions)
            #expect(refresh("CITY=a", plugin: plugin) == [:])
            #expect(requests.count == 10)
        }
    }

    @Test func malformedStoredConsentReadsAsEmpty() throws {
        let prefs = PreferencesStore.shared
        let original = prefs.allowedLinkParameters
        defer { prefs.allowedLinkParameters = original }
        let request = LinkParameterRequest(pluginID: "a", pluginName: "a", parameters: ["CITY": "x"])
        for stored in ["text", 1, ["a"], ["a": ["CITY"]], ["a": ["CITY": "x"]], ["a": ["CITY": [1]]]] as [Any] {
            UserDefaults.standard.set(stored, forKey: "AllowedLinkParameters")
            #expect(prefs.allowedLinkParameters.isEmpty)
            #expect(!LinkParameterApproval(prompt: { _ in .cancel }).isAllowed(request))
        }
    }

    @Test func parameterAlertShowsPluginNamesAndValues() {
        let request = LinkParameterRequest(pluginID: "/plugins/weather.1h.sh", pluginName: "Weather", parameters: ["CITY": "Paris\nUNIT=x", "B": "2"])
        let alert = LinkConsentAlert.makeParameterAlert(for: request)
        // Another plugin can have the same name.
        #expect(((alert.accessoryView as? LinkConsentDetailsView)?.scrollView.documentView as? NSTextView)?.string == request.displayText)
        #expect(request.displayText == "Weather (/plugins/weather.1h.sh)\n\nB=2\nCITY=Paris\\u{A}UNIT=x")
        #expect(alert.buttons.map(\.title) == [Localizable.App.CancelButton.localized, Localizable.App.LinkAllowOnce.localized, Localizable.App.LinkCommandAlwaysAllow.localized])
        #expect(alert.buttons[0].keyEquivalent == "\r")
    }

    @Test func linksArrivingDuringAnAlertWaitAndRepeatedOnesAreDropped() async throws {
        let (plugin, root) = try makePlugin("echo $CITY\n")
        defer { try? FileManager.default.removeItem(at: root) }
        let (app, manager) = makeApp()
        manager.plugins = [plugin]
        var open = 0, deepest = 0, values: [String] = []
        try await withParameterPrompt({ request in
            open += 1
            deepest = max(deepest, open)
            values.append(request.parameters["CITY"] ?? "")
            if values.count == 1 {
                for city in ["a", "b", "b", "a", "c"] + (0 ..< 50).map({ "flood\($0)" }) {
                    MainActor.assumeIsolated { try? self.open("swiftbar://refreshplugin?name=target&CITY=\(city)", in: app) }
                }
            }
            open -= 1
            return .cancel
        }) {
            try self.open("swiftbar://refreshplugin?name=target&CITY=a", in: app)
        }
        #expect(deepest == 1)
        #expect(Array(values.prefix(3)) == ["a", "b", "c"])
        #expect(values.count == 1 + LinkConsentQueue.limit)
        #expect(plugin.refreshReasons.count == values.count)
    }

    @Test func linkValuesDoNotOutliveARefreshThatDoesNotHappen() async throws {
        let root = try makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let script = try makeTestScript("late.sh", in: root, "# <swiftbar.refreshParams>CITY</swiftbar.refreshParams>\necho \"${CITY-unset}\"\n")
        let (app, manager) = makeApp()
        let plugin = ExecutablePlugin(fileURL: script, createSupportDirectories: false)
        let originalDisabled = PreferencesStore.shared.disabledPlugins
        defer {
            plugin.terminate()
            PreferencesStore.shared.disabledPlugins = originalDisabled
        }
        manager.plugins = [plugin]
        try await waitForPluginOperation(plugin.operation)

        plugin.disable()
        try open("swiftbar://refreshplugin?name=late.sh&CITY=Paris", in: app)
        #expect(plugin.refreshEnv.isEmpty)
        plugin.enable()
        try await waitForPluginOperation(plugin.operation)
        #expect(plugin.content == "unset\n")

        // Disabled before the requested run started.
        plugin.refreshEnv = ["CITY": "Paris"]
        plugin.disable()
        #expect(plugin.refreshEnv.isEmpty)
    }

    @Test func refreshLinkReachesTheScriptWithoutUnsafeParameters() async throws {
        let script = FileManager.default.temporaryDirectory.appendingPathComponent("\(UUID().uuidString).sh")
        try Data("#!/bin/sh\n# <swiftbar.refreshParams>CITY</swiftbar.refreshParams>\necho \"$CITY|$BASH_ENV|${name-unset}\"\n".utf8).write(to: script)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: script.path)
        defer { try? FileManager.default.removeItem(at: script) }
        let (app, manager) = makeApp()
        let plugin = ExecutablePlugin(fileURL: script, createSupportDirectories: false)
        defer { plugin.terminate() }
        manager.plugins = [plugin]
        try await waitForPluginOperation(plugin.operation)

        try open("swiftbar://refreshplugin?name=\(script.lastPathComponent)&CITY=Paris&BASH_ENV=/tmp/none", in: app)
        try await waitForPluginOperation(plugin.operation)
        #expect(plugin.content == "Paris||unset\n")
    }

    @Test func refreshByIndexFollowsTheVisibleMenuBarOrderAndPassesParameters() throws {
        let manager = PluginManager()
        defer { manager.plugins.removeAll() }
        let app = AppDelegate()
        app.pluginManager = manager
        app.finishLaunchingOpenEvents()
        let root = try makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let plugins = try ["c", "a", "b"].map { TestPlugin(id: "\($0)-index", file: try makeTestScript($0, in: root, "echo $CITY\n").path) }
        manager.plugins = plugins
        plugins.forEach { $0.metadata = PluginMetadata(refreshParams: ["CITY"]) }
        manager.menuBarItems["a-index"]?.hide()
        let first = try #require(manager.getPlugin(atMenuBarIndex: 0) as? TestPlugin)
        let second = try #require(manager.getPlugin(atMenuBarIndex: 1) as? TestPlugin)
        #expect(Set([first.id, second.id]) == ["b-index", "c-index"])
        #expect(manager.getPlugin(atMenuBarIndex: 2) == nil)
        #expect(manager.getPlugin(atMenuBarIndex: -1) == nil)

        try open("swiftbar://refreshplugin?index=1&CITY=Paris", in: app)
        #expect(second.refreshReasons == [.URLScheme])
        #expect(second.refreshEnv == ["CITY": "Paris"])
        #expect(first.refreshReasons.isEmpty)
    }

    @Test func displayOrderUsesPositionsThenNames() {
        let plugins = ["c", "b", "a", "d"].map { TestPlugin(id: $0, file: $0) }
        let positions: [String: CGFloat] = ["a": 300, "c": 100]
        #expect(menuBarDisplayOrder(plugins) { positions[$0.id] }.map(\.id) == ["c", "a", "b", "d"])
    }
}
