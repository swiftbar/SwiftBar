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
struct LinkCommand: Codable, Hashable {
    enum Kind: String, Codable {
        case bash
        case stdin
    }

    let kind: Kind
    let command: String
    let arguments: [String]

    /// Compares bytes, because String equality treats some other characters as `;` or a backtick.
    static func == (lhs: LinkCommand, rhs: LinkCommand) -> Bool {
        lhs.kind == rhs.kind && lhs.command.utf8.elementsEqual(rhs.command.utf8) &&
            lhs.arguments.elementsEqual(rhs.arguments) { $0.utf8.elementsEqual($1.utf8) }
    }

    /// Whether the command can be handed to a terminal. Terminals receive it as typed
    /// input, where control characters are keys that act before the shell reads the quotes.
    var isAllowedInTerminal: Bool {
        let isAllowed = ([command] + arguments).allSatisfy { text in
            text.unicodeScalars.allSatisfy { $0.properties.generalCategory != .control }
        }
        if !isAllowed {
            os_log("Ignoring a terminal command from a link, it contains control characters", log: Log.plugin, type: .error)
        }
        return isAllowed
    }

    /// The exact command, one argument per line. Nothing in it can pass as
    /// another argument, change the text direction or stay invisible.
    var displayText: String {
        ([command.showingInvisibleCharacters] + arguments.enumerated().map { index, argument in
            "[\(index + 1)] \(argument.showingInvisibleCharacters)"
        }).joined(separator: "\n")
    }
}

extension String {
    /// Line breaks and characters that are invisible, blank or change the text
    /// direction as `\u{…}`. A backslash is doubled, so an escape cannot be faked.
    var showingInvisibleCharacters: String {
        var previous: Unicode.Scalar?
        return unicodeScalars.map { scalar in
            defer { previous = scalar }
            // U+FE0F turns a text symbol such as a heart into an emoji, which is visible.
            if scalar == "\u{FE0F}", let previous, !previous.isASCII, previous.properties.isEmoji, !previous.properties.isEmojiPresentation {
                return String(scalar)
            }
            // U+2800 and U+1D159 are symbols without a visible shape.
            if scalar.properties.isDefaultIgnorableCodePoint || scalar == "\u{2800}" || scalar == "\u{1D159}" {
                return "\\u{\(String(scalar.value, radix: 16, uppercase: true))}"
            }
            switch scalar.properties.generalCategory {
            case _ where scalar == "\\":
                return "\\\\"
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

    /// Whether there is nothing to ask about.
    func isRemembered(_ command: LinkCommand) -> Bool {
        prefs.allowedLinkCommands.contains(command)
    }

    func isAllowed(_ command: LinkCommand) -> Bool {
        dispatchPrecondition(condition: .onQueue(.main))
        guard !isRemembered(command) else { return true }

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

/// Values of a `swiftbar://refreshplugin` link the plugin uses but does not list.
struct LinkParameterRequest: Hashable {
    let pluginID: PluginID
    let pluginName: String
    let parameters: [String: String]

    /// Compares bytes like `LinkCommand`, so a lookalike is not taken for the same request.
    static func == (lhs: LinkParameterRequest, rhs: LinkParameterRequest) -> Bool {
        lhs.pluginID.utf8.elementsEqual(rhs.pluginID.utf8) && lhs.pluginName.utf8.elementsEqual(rhs.pluginName.utf8) &&
            lhs.parameters.count == rhs.parameters.count &&
            lhs.parameters.allSatisfy { name, value in rhs.parameters[name]?.utf8.elementsEqual(value.utf8) == true }
    }

    /// Different plugins can have the same name.
    var pluginDescription: String {
        (pluginName == pluginID ? pluginName : "\(pluginName) (\(pluginID))").showingInvisibleCharacters
    }

    /// The plugin, followed by one value per line.
    var displayText: String {
        ([pluginDescription, ""] + parameters.sorted { $0.key < $1.key }
            .map { "\($0.key)=\($0.value.showingInvisibleCharacters)" })
            .joined(separator: "\n")
    }
}

/// Decides whether values from a link may reach a plugin. Always Allow is
/// remembered for the plugin and the exact values: a harmless value says nothing
/// about the next one for the same name.
final class LinkParameterApproval {
    static let shared = LinkParameterApproval()
    private let prefs: PreferencesStore
    var prompt: (LinkParameterRequest) -> LinkCommandApproval.Decision

    init(prefs: PreferencesStore = .shared, prompt: @escaping (LinkParameterRequest) -> LinkCommandApproval.Decision = LinkConsentAlert.askToPass) {
        self.prefs = prefs
        self.prompt = prompt
    }

    /// Whether there is nothing to ask about.
    func isRemembered(_ request: LinkParameterRequest) -> Bool {
        let allowedValues = prefs.allowedLinkParameters[request.pluginID] ?? [:]
        return request.parameters.allSatisfy { name, value in
            // String equality treats some other characters as `;` or a backtick, so compare bytes.
            allowedValues[name]?.contains { $0.utf8.elementsEqual(value.utf8) } == true
        }
    }

    func isAllowed(_ request: LinkParameterRequest) -> Bool {
        dispatchPrecondition(condition: .onQueue(.main))
        guard !isRemembered(request) else { return true }

        switch prompt(request) {
        case .cancel:
            os_log("User declined values from a link", log: Log.plugin, type: .info)
            return false
        case .runOnce:
            return true
        case .alwaysAllow:
            var allowedValues = prefs.allowedLinkParameters[request.pluginID] ?? [:]
            for (name, value) in request.parameters {
                allowedValues[name, default: []].removeAll { $0.utf8.elementsEqual(value.utf8) }
                allowedValues[name, default: []].append(value)
            }
            prefs.allowedLinkParameters[request.pluginID] = allowedValues
            return true
        }
    }
}

/// Owns the consent alerts: at most one request from a link is handled at a time.
/// More links can arrive while an alert is open: they wait, and repeated ones are
/// dropped. Do not call this from a block on the main dispatch queue: the queue
/// would stand still, and with it every plugin, until the user answers.
final class LinkConsentQueue {
    static let shared = LinkConsentQueue()
    static let limit = 10

    private var current: AnyHashable?
    private var waiting: [(key: AnyHashable, action: () -> Void)] = []

    /// Runs `action` at once, or after the requests before it.
    func perform(key: [AnyHashable], _ action: @escaping () -> Void) {
        dispatchPrecondition(condition: .onQueue(.main))
        let key = AnyHashable(key)
        guard key != current, !waiting.contains(where: { $0.key == key }), waiting.count < Self.limit else {
            os_log("Dropped a link: the same request or too many others are waiting", log: Log.plugin, type: .info)
            return
        }
        waiting.append((key, action))
        runWaiting()
    }

    /// Asks at once, for callers that need the answer. They cannot wait for
    /// another alert, so the answer is no while one is open.
    func decide(key: [AnyHashable], _ decision: () -> Bool) -> Bool {
        dispatchPrecondition(condition: .onQueue(.main))
        guard current == nil else {
            os_log("Declined a request from link content, another one is open", log: Log.plugin, type: .info)
            return false
        }
        current = AnyHashable(key)
        defer {
            current = nil
            // The caller acts on the answer before the next alert opens.
            if !waiting.isEmpty {
                RunLoop.main.perform(inModes: [.common]) { [self] in runWaiting() }
            }
        }
        return decision()
    }

    private func runWaiting() {
        while current == nil, !waiting.isEmpty {
            let next = waiting.removeFirst()
            current = next.key
            next.action()
            current = nil
        }
    }
}

/// Details of a consent alert in a scrolling text area, so that long text cannot
/// push the buttons off the screen. Says how long the text is when it does not fit.
final class LinkConsentDetailsView: NSView {
    private static let width: CGFloat = 420
    static let maximumTextHeight: CGFloat = 260
    private static let minimumTextHeight: CGFloat = 60

    let scrollView = NSTextView.scrollableTextView()
    private(set) var lengthLabel: NSTextField?
    /// Return is the key equivalent of the cancel button, so Escape is handled here.
    weak var cancelButton: NSButton?

    init(details: String) {
        super.init(frame: .zero)
        scrollView.borderType = .bezelBorder
        scrollView.hasVerticalScroller = true
        scrollView.autohidesScrollers = false
        scrollView.scrollerStyle = .legacy
        scrollView.frame = NSRect(x: 0, y: 0, width: Self.width, height: Self.maximumTextHeight)

        var textHeight = Self.maximumTextHeight
        if let textView = scrollView.documentView as? NSTextView {
            textView.isEditable = false
            textView.font = .monospacedSystemFont(ofSize: NSFont.smallSystemFontSize, weight: .regular)
            textView.string = details
            scrollView.tile()
            if let layoutManager = textView.layoutManager, let textContainer = textView.textContainer {
                layoutManager.ensureLayout(for: textContainer)
                textHeight = layoutManager.usedRect(for: textContainer).height + 2 * textView.textContainerInset.height + 4
            }
        }

        let height = min(max(textHeight.rounded(.up), Self.minimumTextHeight), Self.maximumTextHeight)
        var labelHeight: CGFloat = 0
        if textHeight > Self.maximumTextHeight {
            let label = NSTextField(wrappingLabelWithString: String(format: Localizable.App.LinkDetailsLength.localized, details.count))
            label.font = .systemFont(ofSize: NSFont.smallSystemFontSize)
            label.isSelectable = false
            label.preferredMaxLayoutWidth = Self.width
            labelHeight = label.intrinsicContentSize.height
            label.frame = NSRect(x: 0, y: 0, width: Self.width, height: labelHeight)
            labelHeight += 6
            addSubview(label)
            lengthLabel = label
        }
        scrollView.frame = NSRect(x: 0, y: labelHeight, width: Self.width, height: height)
        addSubview(scrollView)
        setFrameSize(NSSize(width: Self.width, height: height + labelHeight))
    }

    @available(*, unavailable)
    required init?(coder _: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        guard event.type == .keyDown, event.charactersIgnoringModifiers == "\u{1B}", let cancelButton else {
            return super.performKeyEquivalent(with: event)
        }
        cancelButton.performClick(nil)
        return true
    }

    /// Escape arrives here when the text has the keyboard focus.
    override func cancelOperation(_: Any?) {
        cancelButton?.performClick(nil)
    }
}

/// Gives the first button the initial keyboard focus. AppKit picks the last one,
/// so with keyboard navigation the space bar would approve the request.
private final class FirstButtonFocusAlert: NSAlert {
    override func layout() {
        super.layout()
        window.initialFirstResponder = buttons.first
    }
}

/// Alerts for requests that come from links. Cancel is the default button. Text
/// from a link or a plugin belongs in the details: only they are bounded.
enum LinkConsentAlert {
    static func makeAlert(title: String, message: String, details: String, actions: [String]) -> NSAlert {
        let alert = FirstButtonFocusAlert()
        alert.alertStyle = .warning
        alert.messageText = title
        alert.informativeText = message
        let cancelButton = alert.addButton(withTitle: Localizable.App.CancelButton.localized)
        cancelButton.keyEquivalent = "\r"
        for action in actions {
            alert.addButton(withTitle: action).keyEquivalent = ""
        }
        let detailsView = LinkConsentDetailsView(details: details)
        detailsView.cancelButton = cancelButton
        alert.accessoryView = detailsView
        return alert
    }

    static func makeParameterAlert(for request: LinkParameterRequest) -> NSAlert {
        makeAlert(title: Localizable.App.LinkParametersTitle.localized,
                  message: Localizable.App.LinkParametersInfo.localized,
                  details: request.displayText,
                  actions: [Localizable.App.LinkAllowOnce.localized, Localizable.App.LinkCommandAlwaysAllow.localized])
    }

    static func makeRunAlert(for command: LinkCommand) -> NSAlert {
        makeAlert(title: Localizable.App.LinkCommandTitle.localized,
                  message: Localizable.App.LinkCommandInfo.localized,
                  details: command.displayText,
                  actions: [Localizable.App.LinkCommandRunOnce.localized, Localizable.App.LinkCommandAlwaysAllow.localized])
    }

    static func makeImportAlert(source: URL, fileName: String) -> NSAlert {
        makeAlert(title: Localizable.App.ImportFromLinkTitle.localized,
                  message: Localizable.App.ImportFromLinkInfo.localized,
                  // The URL comes first: the file name is up to the link and can look like another source.
                  details: "\(source.absoluteString.showingInvisibleCharacters)\n\n\(fileName.showingInvisibleCharacters)",
                  actions: [Localizable.App.ImportFromLinkAction.localized])
    }

    static func askToRun(_ command: LinkCommand) -> LinkCommandApproval.Decision {
        decision(for: run(makeRunAlert(for: command)))
    }

    static func askToPass(_ request: LinkParameterRequest) -> LinkCommandApproval.Decision {
        decision(for: run(makeParameterAlert(for: request)))
    }

    private static func decision(for response: NSApplication.ModalResponse) -> LinkCommandApproval.Decision {
        switch response {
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

    /// Declines in tests, where nobody can answer.
    private static func run(_ alert: @autoclosure () -> NSAlert) -> NSApplication.ModalResponse {
        guard !AppDelegate.isRunningTests else { return .cancel }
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
        delegate.pluginManager.pluginFolderChosen()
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
