import Cocoa
import os
import SwiftUI

private let kittyBundleIdentifier = "net.kovidgoyal.kitty"

struct PreparedTerminalCommand {
    let command: String
    let temporaryDirectory: URL?
}

/// Terminal may accept a command before its login shell leaves canonical input
/// mode, where a line is limited to 1024 bytes. Source a private file for long
/// commands so neither environment exports nor arguments are truncated.
func prepareTerminalCommand(_ command: String, in temporaryDirectory: URL = FileManager.default.temporaryDirectory) throws -> PreparedTerminalCommand {
    guard command.utf8.count >= 900 else {
        return PreparedTerminalCommand(command: command, temporaryDirectory: nil)
    }
    let directory = temporaryDirectory.appendingPathComponent("swiftbar-terminal-\(UUID().uuidString)", isDirectory: true)
    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false,
                                          attributes: [.posixPermissions: 0o700])
    do {
        let file = directory.appendingPathComponent("command")
        // Source keeps the user's current shell and environment semantics. The
        // open file remains readable after unlinking; cleanup precedes the user
        // command so even exec/exit and a failed command leave no private data.
        let source = "/bin/rm -- \(file.path.quoteIfNeeded())\n/bin/rmdir -- \(directory.path.quoteIfNeeded())\n\(command)\n"
        try source.write(to: file, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: file.path)
        return PreparedTerminalCommand(command: "source \(file.path.quoteIfNeeded())", temporaryDirectory: directory)
    } catch {
        try? FileManager.default.removeItem(at: directory)
        throw error
    }
}

func buildTerminalAppleScript(command: String, terminal: TerminalOptions) -> String {
    let escapedCommand = command.appleScriptEscaped()

    switch terminal {
    case .Terminal:
        return """
        tell application "Terminal"
            activate
            set commandTab to missing value
            if (count of windows) > 0 then
                set commandWindow to front window
                set previousTabCount to count of tabs of commandWindow
                try
                    tell application "System Events" to keystroke "t" using {command down}
                    repeat 20 times
                        if (count of tabs of commandWindow) > previousTabCount then
                            set commandTab to selected tab of commandWindow
                            exit repeat
                        end if
                        delay 0.05
                    end repeat
                end try
            end if
            if commandTab is missing value then
                -- Terminal's native command opens a new window without requiring
                -- Accessibility permission. Never reuse an existing shell if
                -- tab creation was denied or did not complete.
                do script "\(escapedCommand)"
            else
                do script "\(escapedCommand)" in commandTab
            end if
            activate
        end tell
        """
    case .iTerm:
        return """
        tell application "iTerm"
            activate
            if (count of windows) is 0 then
                create window with default profile
            else
                tell current window
                    create tab with default profile
                end tell
            end if
            tell current session of current tab of current window to write text "\(escapedCommand)"
        end tell
        """
    case .Ghostty:
        return """
        tell application "Ghostty"
            activate
            try
                set ghosttyWindow to front window
                set ghosttyTab to new tab in ghosttyWindow
                set ghosttyTerminal to focused terminal of ghosttyTab
            on error
                set ghosttyWindow to new window
                set ghosttyTerminal to focused terminal of selected tab of ghosttyWindow
            end try
            input text "\(escapedCommand)" to ghosttyTerminal
            send key "enter" to ghosttyTerminal
        end tell
        """
    case .Kitty:
        assertionFailure("Kitty should be handled via runInKitty(), not AppleScript")
        return ""
    }
}

func buildKittyLaunchArguments(command: String, loginShell: String) -> [String] {
    let shellPath = loginShell.lowercased()
    let shellArgs = if shellPath.hasSuffix("tcsh") || shellPath.hasSuffix("csh") {
        ["-c", command]
    } else {
        ["-lc", command]
    }

    return ["--single-instance", loginShell] + shellArgs
}

func kittyExecutableURL(workspace: NSWorkspace = .shared) -> URL? {
    if let appURL = workspace.urlForApplication(withBundleIdentifier: kittyBundleIdentifier) {
        let executableURL = appURL.appendingPathComponent("Contents/MacOS/kitty")
        if FileManager.default.isExecutableFile(atPath: executableURL.path) {
            return executableURL
        }
    }

    let fallbackPaths = [
        "/Applications/kitty.app/Contents/MacOS/kitty",
        "/Applications/Kitty.app/Contents/MacOS/kitty",
        "/opt/homebrew/bin/kitty",
        "/usr/local/bin/kitty",
    ]

    for path in fallbackPaths where FileManager.default.isExecutableFile(atPath: path) {
        return URL(fileURLWithPath: path)
    }

    return nil
}

/// A command that reached SwiftBar through a swiftbar:// link.
struct LinkCommand: Codable, Equatable {
    enum Kind: String, Codable {
        case bash
        case stdin
    }

    let kind: Kind
    let command: String
    let arguments: [String]

    /// The exact command, one argument per line. Nothing in it can pass as
    /// another argument, change the text direction or stay invisible.
    var displayText: String {
        ([command.showingInvisibleCharacters] + arguments.enumerated().map { index, argument in
            "[\(index + 1)] \(argument.showingInvisibleCharacters)"
        }).joined(separator: "\n")
    }
}

extension String {
    /// Line breaks, control, formatting and unusual space characters as `\u{…}`.
    var showingInvisibleCharacters: String {
        unicodeScalars.map { scalar in
            switch scalar.properties.generalCategory {
            case .control, .format, .lineSeparator, .paragraphSeparator, .privateUse, .unassigned:
                return "\\u{\(String(scalar.value, radix: 16, uppercase: true))}"
            case .spaceSeparator where scalar != " ":
                return "\\u{\(String(scalar.value, radix: 16, uppercase: true))}"
            default:
                return String(scalar)
            }
        }.joined()
    }
}

/// Decides whether a command from a link may run. `prompt` asks the user.
final class LinkCommandApproval {
    enum Decision {
        case cancel
        case runOnce
        case alwaysAllow
    }

    static let shared = LinkCommandApproval()
    private let prefs: PreferencesStore
    var prompt: (LinkCommand) -> Decision

    init(prefs: PreferencesStore = .shared, prompt: @escaping (LinkCommand) -> Decision = LinkConsentAlert.askToRun) {
        self.prefs = prefs
        self.prompt = prompt
    }

    func isAllowed(_ command: LinkCommand) -> Bool {
        dispatchPrecondition(condition: .onQueue(.main))
        guard !prefs.allowedLinkCommands.contains(command) else { return true }

        switch prompt(command) {
        case .cancel:
            os_log("User declined a command from a link", log: Log.plugin, type: .info)
            return false
        case .runOnce:
            return true
        case .alwaysAllow:
            prefs.allowedLinkCommands.append(command)
            return true
        }
    }
}

/// Alerts for requests that come from links. Cancel is the default button.
enum LinkConsentAlert {
    private static var isShowing = false

    static func makeAlert(title: String, message: String, details: String, actions: [String]) -> NSAlert {
        let alert = NSAlert()
        alert.alertStyle = .warning
        alert.messageText = title
        alert.informativeText = message
        alert.addButton(withTitle: Localizable.App.CancelButton.localized).keyEquivalent = "\r"
        for action in actions {
            alert.addButton(withTitle: action).keyEquivalent = ""
        }

        // Scrolls, so that long text cannot push the buttons off the screen.
        let scrollView = NSTextView.scrollableTextView()
        scrollView.frame = NSRect(x: 0, y: 0, width: 420, height: 110)
        scrollView.borderType = .bezelBorder
        if let textView = scrollView.documentView as? NSTextView {
            textView.isEditable = false
            textView.font = .monospacedSystemFont(ofSize: NSFont.smallSystemFontSize, weight: .regular)
            textView.string = details
        }
        alert.accessoryView = scrollView
        return alert
    }

    static func makeRunAlert(for command: LinkCommand) -> NSAlert {
        makeAlert(title: Localizable.App.LinkCommandTitle.localized,
                  message: Localizable.App.LinkCommandInfo.localized,
                  details: command.displayText,
                  actions: [Localizable.App.LinkCommandRunOnce.localized, Localizable.App.LinkCommandAlwaysAllow.localized])
    }

    static func makeImportAlert(source: URL, fileName: String) -> NSAlert {
        makeAlert(title: Localizable.App.ImportFromLinkTitle.localized,
                  message: String(format: Localizable.App.ImportFromLinkInfo.localized, fileName.showingInvisibleCharacters),
                  details: source.absoluteString.showingInvisibleCharacters,
                  actions: [Localizable.App.ImportFromLinkAction.localized])
    }

    static func askToRun(_ command: LinkCommand) -> LinkCommandApproval.Decision {
        switch run(makeRunAlert(for: command)) {
        case .alertSecondButtonReturn:
            return .runOnce
        case .alertThirdButtonReturn:
            return .alwaysAllow
        default:
            return .cancel
        }
    }

    static func askToImport(source: URL, fileName: String) -> Bool {
        run(makeImportAlert(source: source, fileName: fileName)) == .alertSecondButtonReturn
    }

    /// Declines while another request is on screen, so that links cannot stack
    /// alerts, and in tests, where nobody can answer.
    private static func run(_ alert: @autoclosure () -> NSAlert) -> NSApplication.ModalResponse {
        guard !AppDelegate.isRunningTests, !isShowing else { return .cancel }
        isShowing = true
        defer { isShowing = false }
        NSApp.activate(ignoringOtherApps: true)
        return alert().runModal()
    }
}

class AppShared: NSObject {
    public static func openPluginFolder(path: String? = nil) {
        let pluginDirectoryPath = PreferencesStore.shared.pluginDirectoryResolvedPath
        // A custom file viewer (NSFileViewer) gets no folder path when nothing is selected, only a reopen event.
        if path == nil, let pluginDirectoryPath, UserDefaults.standard.string(forKey: "NSFileViewer")?.isEmpty == false {
            NSWorkspace.shared.selectFile(pluginDirectoryPath, inFileViewerRootedAtPath: "")
        } else {
            NSWorkspace.shared.selectFile(path, inFileViewerRootedAtPath: pluginDirectoryPath ?? "")
        }
    }

    public static func changePluginFolder() {
        let dialog = NSOpenPanel()
        dialog.message = Localizable.App.ChoosePluginFolderTitle.localized
        dialog.showsResizeIndicator = true
        dialog.showsHiddenFiles = false
        dialog.canChooseDirectories = true
        dialog.canChooseFiles = false
        dialog.canCreateDirectories = true
        dialog.allowsMultipleSelection = false

        guard dialog.runModal() == .OK,
              let url = dialog.url
        else { return }

        var restrictedPaths =
            [FileManager.SearchPathDirectory.allApplicationsDirectory, .documentDirectory, .downloadsDirectory, .desktopDirectory, .libraryDirectory, .developerDirectory, .userDirectory, .musicDirectory, .moviesDirectory,
             .picturesDirectory]
            .map { FileManager.default.urls(for: $0, in: .allDomainsMask) }
            .flatMap { $0 }

        restrictedPaths.append(FileManager.default.homeDirectoryForCurrentUser)

        if restrictedPaths.contains(url) {
            let alert = NSAlert()
            alert.messageText = Localizable.App.FolderNotAllowedMessage.localized
            alert.informativeText = "\(url.path)"
            alert.addButton(withTitle: Localizable.App.FolderNotAllowedAction.localized)
            let modalResult = alert.runModal()

            switch modalResult {
            case .alertFirstButtonReturn:
                AppShared.changePluginFolder()
            default:
                break
            }
            return
        }

        PreferencesStore.shared.pluginDirectoryPath = url.path
        delegate.pluginManager.warnedDirectoryURL = nil
        delegate.pluginManager.terminateAllPlugins()
        delegate.pluginManager.loadPlugins()
        delegate.pluginManager.scheduleSystemReport(reason: "plugin-folder-changed")
    }

    public static func getPlugins() {
        while PreferencesStore.shared.pluginDirectoryPath == nil {
            let alert = NSAlert()
            alert.messageText = Localizable.App.ChoosePluginFolderMessage.localized
            alert.informativeText = Localizable.App.ChoosePluginFolderInfo.localized
            alert.addButton(withTitle: Localizable.App.OKButton.localized)
            alert.addButton(withTitle: Localizable.App.CancelButton.localized)
            let modalResult = alert.runModal()

            switch modalResult {
            case .alertFirstButtonReturn:
                AppShared.changePluginFolder()
            default:
                return
            }
        }

        defer {
            NSApp.setActivationPolicy(.regular)
            PluginRepository.shared.refreshIfNeeded()
            delegate.repositoryWindowController?.showWindow(self)
            delegate.repositoryWindowController?.window?.makeKeyAndOrderFront(nil)
            NSApp.activate(ignoringOtherApps: true)
        }
        guard delegate.repositoryWindowController == nil else { return }

        let myWindow = NSWindow(
            contentRect: .init(origin: .zero, size: CGSize(width: 400, height: 500)),
            styleMask: [.closable, .miniaturizable, .resizable, .titled],
            backing: .buffered,
            defer: false
        )
        myWindow.toolbar = .repositoryToolbar
        myWindow.title = Localizable.PluginRepository.PluginRepository.localized
        myWindow.center()

        delegate.repositoryWindowController = NSWindowController(window: myWindow)
        delegate.repositoryWindowController?.contentViewController = NSHostingController(rootView: PluginRepositoryView())
    }

    public static func refreshRepositoryData() {
        PluginRepository.shared.refreshRepositoryData(ignoreCache: true)
    }

    public static func openPreferences() {
        NSApp.setActivationPolicy(.regular)
        delegate.preferencesWindowController.show()
    }

    public static func showAbout() {
        if #available(macOS 14.0, *) {
            NSApp.activate()
        } else {
            NSApp.activate(ignoringOtherApps: true)
        }
        NSApp.orderFrontStandardAboutPanel()
    }

    public static func showPluginDebug(plugin: Plugin) {
        let myWindow = AnimatableWindow(
            contentRect: .init(origin: .zero, size: CGSize(width: 400, height: 500)),
            styleMask: [.closable, .miniaturizable, .resizable, .titled],
            backing: .buffered,
            defer: false
        )
        myWindow.title = "Plugin Debug"
        myWindow.center()

        let windowController = NSWindowController(window: myWindow)
        windowController.contentViewController = NSHostingController(rootView: DebugView(plugin: plugin, debugInfo: plugin.debugInfo))
        windowController.showWindow(self)
        windowController.window?.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
    }

    /// - Parameter literalArguments: See `buildTerminalCommand`.
    public static func runInTerminal(script: String, args: [String] = [], runInBackground: Bool = false, env: [String: String] = [:], runInBash: Bool, literalArguments: Bool = false, completionHandler: (() -> Void)? = nil) {
        if runInBackground {
            DispatchQueue.global(qos: .userInitiated).async {
                os_log("Executing script in background... \n%{public}@", log: Log.plugin, script)
                do {
                    try runScript(to: script, args: args, env: env, runInBash: runInBash, literalArguments: literalArguments)
                } catch {
                    os_log("Failed to execute script in background\n%{public}@", log: Log.plugin, type: .error, (error as? ShellOutError)?.message ?? error.localizedDescription)
                }
                // A failed command has completed as well, so refresh=true still applies.
                completionHandler?()
            }
            return
        }

        let runInTerminalScript = buildTerminalCommand(script: script, args: args, env: env, literalArguments: literalArguments)
        if PreferencesStore.shared.terminal == .Kitty {
            runInKitty(command: runInTerminalScript, completionHandler: completionHandler)
            return
        }

        let terminal = PreferencesStore.shared.terminal
        let prepared: PreparedTerminalCommand
        do {
            prepared = terminal == .Terminal ? try prepareTerminalCommand(runInTerminalScript) :
                PreparedTerminalCommand(command: runInTerminalScript, temporaryDirectory: nil)
        } catch {
            os_log("Failed to prepare Terminal command: %{public}@", log: Log.plugin, type: .error, error.localizedDescription)
            return
        }
        let appleScript = buildTerminalAppleScript(command: prepared.command, terminal: terminal)

        var error: NSDictionary?
        if let scriptObject = NSAppleScript(source: appleScript) {
            if let outputString = scriptObject.executeAndReturnError(&error).stringValue {
                print(outputString)
            } else if let error {
                if let directory = prepared.temporaryDirectory { try? FileManager.default.removeItem(at: directory) }
                os_log("Failed to execute script in Terminal \n%{public}@", log: Log.plugin, type: .error, error.description)
            }
            completionHandler?()
        } else if let directory = prepared.temporaryDirectory {
            try? FileManager.default.removeItem(at: directory)
        }
    }

    private static func runInKitty(command: String, completionHandler: (() -> Void)? = nil) {
        guard let executableURL = kittyExecutableURL() else {
            os_log("Failed to locate Kitty executable", log: Log.plugin, type: .error)
            return
        }

        let loginShell = sharedEnv.userLoginShell.isEmpty ? "/bin/zsh" : sharedEnv.userLoginShell
        let process = Process()
        process.executableURL = executableURL
        process.arguments = buildKittyLaunchArguments(command: command, loginShell: loginShell)

        do {
            try process.run()
            completionHandler?()
        } catch {
            os_log("Failed to execute script in Kitty \n%{public}@", log: Log.plugin, type: .error, String(describing: error))
        }
    }

    public static var isDarkTheme: Bool {
        UserDefaults.standard.string(forKey: "AppleInterfaceStyle") != nil
    }

    public static func isDarkStatusBar(appearance: NSAppearance?) -> Bool {
        appearance?.bestMatch(from: [.aqua, .darkAqua]) == .darkAqua
    }

    public static var isReduceTransparencyEnabled: Bool {
        UserDefaults(suiteName: "com.apple.universalaccess.plist")?.bool(forKey: "reduceTransparency") ?? false
    }

    public static var cacheDirectory: URL? {
        guard let bundleName = Bundle.main.bundleIdentifier,
              let url = try? FileManager.default.url(for: .cachesDirectory, in: .userDomainMask, appropriateFor: nil, create: false)
              .appendingPathComponent(bundleName)
              .appendingPathComponent("Plugins")
        else {
            return nil
        }
        return url
    }

    public static var dataDirectory: URL? {
        guard let appName = Bundle.main.infoDictionary?[kCFBundleNameKey as String] as? String,
              let url = try? FileManager.default.url(for: .applicationSupportDirectory, in: .userDomainMask, appropriateFor: nil, create: false)
              .appendingPathComponent(appName)
              .appendingPathComponent("Plugins")
        else {
            return nil
        }
        try? FileManager.default.createDirectory(at: url, withIntermediateDirectories: false, attributes: nil)
        return url
    }

    public static func checkForUpdates() {
        #if !MAC_APP_STORE
            delegate.softwareUpdater.checkForUpdates()
        #endif
    }
}
