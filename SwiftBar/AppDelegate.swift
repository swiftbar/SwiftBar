import Cocoa
import os
import Preferences
import UserNotifications

#if MAC_APP_STORE
    protocol SPUStandardUserDriverDelegate {}
    protocol SPUUpdaterDelegate {}
#else
    import Sparkle
#endif

func parseUserShell(from output: String) -> String? {
    for line in output.split(separator: "\n") {
        let trimmed = line.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed.hasPrefix("UserShell:") else { continue }

        let shell = trimmed.replacingOccurrences(of: "UserShell:", with: "").trimmingCharacters(in: .whitespacesAndNewlines)
        return shell.isEmpty ? nil : shell
    }

    return nil
}

func statusItemVisibilityKeys(in defaults: [String: Any]) -> [String] {
    defaults.keys.filter { $0.hasPrefix("NSStatusItem Visible") }.sorted()
}

let menuBarSettingsURL = URL(string: "x-apple.systempreferences:com.apple.ControlCenter-Settings.extension")!

/// macOS 26 delivers reopen (`rapp`) Apple events to the running process for
/// several seconds after every wake from sleep, with no user interaction.
let menuBarRecoveryWakeSuppressionInterval: TimeInterval = 60

/// A reopen event trails the `GURL` event of every swiftbar:// URL open and
/// follows notification clicks; those activations are handled elsewhere.
let menuBarRecoveryHandledEventSuppressionInterval: TimeInterval = 10

/// macOS can queue several reopen events; without a debounce each dismissed
/// alert is immediately followed by the next one.
let menuBarRecoveryRepeatSuppressionInterval: TimeInterval = 60

func shouldShowMenuBarRecovery(
    hasVisibleAppWindows: Bool,
    at date: Date = Date(),
    lastWakeDate: Date? = nil,
    lastHandledEventDate: Date? = nil,
    lastRecoveryAlertDate: Date? = nil,
    operatingSystemVersion: OperatingSystemVersion = ProcessInfo.processInfo.operatingSystemVersion
) -> Bool {
    guard operatingSystemVersion.majorVersion >= 26, !hasVisibleAppWindows else {
        return false
    }

    // Ignore system-generated reopens that follow a wake from sleep.
    if let lastWakeDate, date.timeIntervalSince(lastWakeDate) < menuBarRecoveryWakeSuppressionInterval {
        return false
    }

    // Ignore reopens trailing a swiftbar:// URL open or a notification click.
    if let lastHandledEventDate, date.timeIntervalSince(lastHandledEventDate) < menuBarRecoveryHandledEventSuppressionInterval {
        return false
    }

    // Debounce repeats so queued reopen events do not stack alerts.
    if let lastRecoveryAlertDate, date.timeIntervalSince(lastRecoveryAlertDate) < menuBarRecoveryRepeatSuppressionInterval {
        return false
    }

    return true
}

func controlCenterVisibilityReportLine(
    operatingSystemVersion: OperatingSystemVersion = ProcessInfo.processInfo.operatingSystemVersion
) -> String? {
    guard operatingSystemVersion.majorVersion >= 26 else {
        return nil
    }

    return "Control Center Allow in the Menu Bar: unavailable to applications"
}

@discardableResult
func removeStatusItemVisibilityKeys(userDefaults: UserDefaults = .standard) -> [String] {
    let keysToRemove = statusItemVisibilityKeys(in: userDefaults.dictionaryRepresentation())

    for key in keysToRemove {
        userDefaults.removeObject(forKey: key)
    }

    if !keysToRemove.isEmpty {
        userDefaults.synchronize()
    }

    return keysToRemove
}

func shouldImportOpenedPluginFile(at url: URL, makePluginExecutable: Bool, fileManager: FileManager = .default) -> Bool {
    guard url.isFileURL else {
        return false
    }

    var isDirectory: ObjCBool = false
    guard fileManager.fileExists(atPath: url.path, isDirectory: &isDirectory) else {
        return false
    }

    if isDirectory.boolValue {
        return url.isSwiftBarPackage && PackagedPlugin.findMainExecutable(in: url) != nil
    }

    return shouldLoadPluginFile(at: url, makePluginExecutable: makePluginExecutable, fileManager: fileManager)
}

enum MissingPluginFolderChoice {
    case retry
    case chooseAnother
    case continueWithoutPlugins
}

class AppDelegate: NSObject, NSApplicationDelegate, SPUStandardUserDriverDelegate, SPUUpdaterDelegate, UNUserNotificationCenterDelegate, NSWindowDelegate {
    var repositoryWindowController: NSWindowController? {
        didSet {
            repositoryWindowController?.window?.delegate = self
        }
    }

    lazy var preferencesWindowController: PreferencesWindowController = {
        let controller = PreferencesWindowController(
            panes: preferencePanes,
            style: .toolbarItems,
            animated: false
        )
        // The Preferences library creates a fixed-size window; allow resizing
        // so panes with overflowing content (e.g. plugin variables) can be revealed.
        controller.window?.styleMask.insert(.resizable)
        return controller
    }()

    var repositoryToolbarSearchItem: NSToolbarItem?

    var pluginManager: PluginManager!
    private var pendingOpenURLs: [URL] = []
    private var isReadyForOpenEvents = false
    let prefs = PreferencesStore.shared
    let sharedEnv = Environment.shared

    /// When SwiftBar last handled a swiftbar:// URL or a notification
    /// response. macOS 26 delivers a trailing reopen event for both, which
    /// must not trigger the menu bar recovery alert.
    private var lastHandledEventDate: Date?

    /// When the menu bar recovery alert was last shown, used to debounce
    /// queued reopen events.
    private var lastRecoveryAlertDate: Date?
    #if !MAC_APP_STORE
        var softwareUpdater: SPUUpdater!
    #endif

    /// Asks before a plugin is installed from a link.
    var confirmPluginImport: (URL, String) -> Bool = LinkConsentAlert.askToImport(source:fileName:)

    /// True when SwiftBar is hosting an XCTest / Swift Testing bundle.
    /// Set by the test runner via the `XCTestConfigurationFilePath` env var.
    static var isRunningTests: Bool {
        ProcessInfo.processInfo.environment["XCTestConfigurationFilePath"] != nil ||
            NSClassFromString("XCTestCase") != nil
    }

    func applicationDidFinishLaunching(_: Notification) {
        // Wire up the plugin manager so tests that reference
        // `delegate.pluginManager` have a usable instance, then bail out before
        // touching anything that keeps the runloop alive (Sparkle, the
        // missing-folder modal, file-system observers). Without this the test
        // host never reaches application termination and the test process hangs
        // indefinitely after the last @Test finishes.
        pluginManager = PluginManager.shared
        if Self.isRunningTests {
            finishLaunchingOpenEvents()
            return
        }

        // Set before launching finishes, or macOS drops the click on a
        // notification that started SwiftBar.
        UNUserNotificationCenter.current().delegate = self

        let mainMenu = AppMenu(title: "")
        NSApp.mainMenu = mainMenu
        NSApp.windowsMenu = mainMenu.windowMenu

        preferencesWindowController.window?.delegate = self
        setupToolbar()

        // Clean up any corrupted NSStatusItem visibility states from UserDefaults
        // This fixes issues where menubar items disappear after initial setup
        cleanupStatusItemVisibility()

        // Replace a launch-at-login registration left behind by SwiftBar 2.0.x
        // and earlier with a main app registration the toggle can manage (#571).
        // Runs on a queue that keeps the SMAppService XPC calls off the main
        // thread and serializes the migration with the Preferences toggle.
        ModernLaunchAtLogin.migrateLegacyLoginItem()

        let hostBundle = Bundle.main
        #if !MAC_APP_STORE
            let updateDriver = SPUStandardUserDriver(hostBundle: hostBundle, delegate: self)
            softwareUpdater = SPUUpdater(hostBundle: hostBundle, applicationBundle: hostBundle, userDriver: updateDriver, delegate: self)

            do {
                try softwareUpdater.start()
            } catch {
                NSLog("Failed to start software updater with error: \(error)")
            }
        #endif

        setDefaultShelf()
        resolveMissingPluginFolder()

        pluginManager.loadPlugins()
        pluginManager.scheduleSystemReport(reason: "application-did-finish-launching")

        while PreferencesStore.shared.pluginDirectoryPath == nil {
            let alert = NSAlert()
            alert.messageText = Localizable.App.ChoosePluginFolderMessage.localized
            alert.informativeText = Localizable.App.ChoosePluginFolderInfo.localized
            alert.addButton(withTitle: Localizable.App.OKButton.localized)
            alert.addButton(withTitle: Localizable.App.Quit.localized)
            let modalResult = alert.runModal()

            switch modalResult {
            case .alertFirstButtonReturn:
                AppShared.changePluginFolder()
            default:
                NSApplication.shared.terminate(self)
            }
        }

        observeWorkspaceSleepAndWake()
        finishLaunchingOpenEvents()
    }

    /// Lets the user decide while the configured plugin folder is missing. The
    /// setting is kept: the folder may be on a disk that is not connected yet.
    func resolveMissingPluginFolder(ask: (String) -> MissingPluginFolderChoice = AppDelegate.askAboutMissingPluginFolder(path:),
                                    chooseFolder: () -> Void = { AppShared.changePluginFolder() })
    {
        while let path = pluginManager.pluginDirectoryURL?.path, !pluginManager.isPluginDirectoryAvailable {
            switch ask(path) {
            case .retry:
                continue
            case .chooseAnother:
                chooseFolder()
            case .continueWithoutPlugins:
                return
            }
        }
    }

    private static func askAboutMissingPluginFolder(path: String) -> MissingPluginFolderChoice {
        let alert = NSAlert()
        alert.messageText = Localizable.App.PluginFolderMissingTitle.localized
        alert.informativeText = String(format: Localizable.App.PluginFolderMissingInfo.localized, path)
        alert.addButton(withTitle: Localizable.App.RetryButton.localized)
        alert.addButton(withTitle: Localizable.App.ChooseAnotherFolder.localized)
        alert.addButton(withTitle: Localizable.App.ContinueButton.localized)

        switch alert.runModal() {
        case .alertFirstButtonReturn:
            return .retry
        case .alertSecondButtonReturn:
            return .chooseAnother
        default:
            return .continueWithoutPlugins
        }
    }

    @discardableResult
    func observeWorkspaceSleepAndWake(on center: NotificationCenter = NSWorkspace.shared.notificationCenter) -> [NSObjectProtocol] {
        let sleepObserver = center.addObserver(forName: NSWorkspace.willSleepNotification,
                                                          object: nil,
                                                          queue: OperationQueue.main)
        { [weak self] _ in
            os_log("Mac is going to sleep", log: Log.plugin, type: .info)
            self?.sharedEnv.updateSleepTime(date: NSDate.now)
            self?.pluginManager.terminateAllPlugins()
        }

        let wakeObserver = center.addObserver(forName: NSWorkspace.didWakeNotification,
                                                          object: nil,
                                                          queue: OperationQueue.main)
        { [weak self] _ in
            os_log("Mac waked up", log: Log.plugin, type: .info)
            self?.sharedEnv.updateWakeTime(date: NSDate.now)
            // A staleness timer may already have drawn a warning before the
            // wake notification was delivered. Clear it even if output is unchanged.
            self?.pluginManager.menuBarItems.values.forEach { $0.refreshStalenessIndicator() }
            // Start plugins with respect to their schedules
            self?.pluginManager.startAllPlugins()
        }
        return [sleepObserver, wakeObserver]
    }

    /// AppKit can deliver file and URL events before didFinishLaunching.
    /// Drain only after plugins (and the first-run folder selection) are ready.
    func finishLaunchingOpenEvents() {
        guard !isReadyForOpenEvents, pluginManager != nil else { return }
        isReadyForOpenEvents = true
        let urls = pendingOpenURLs
        pendingOpenURLs.removeAll()
        application(NSApplication.shared, open: urls)
    }

    func setDefaultShelf() {
        if let shell = ProcessInfo.processInfo.environment["SHELL"],
           shell.hasPrefix("/"),
           FileManager.default.isExecutableFile(atPath: shell)
        {
            sharedEnv.userLoginShell = shell
            return
        }

        let out = try? runScript(to: "/usr/bin/dscl", args: [".", "-read", "/Users/\(NSUserName())", "UserShell"], runInBash: false)
        if let output = out?.out,
           let shell = parseUserShell(from: output),
           shell.hasPrefix("/")
        {
            sharedEnv.userLoginShell = shell
            return
        }

        os_log("Failed to determine user login shell, using default: %{public}@", log: Log.plugin, type: .error, sharedEnv.userLoginShell)
    }

    func changePresentationType() {
        if preferencesWindowController.window?.isVisible != true && repositoryWindowController?.window?.isVisible != true {
            NSApp.setActivationPolicy(.accessory)
            return
        }

        if preferencesWindowController.window != nil || repositoryWindowController?.window != nil {
            NSApp.setActivationPolicy(.regular)
            return
        }
    }

    func applicationWillTerminate(_: Notification) {
        pluginManager.terminateAllPlugins()
    }

    func applicationShouldHandleReopen(_: NSApplication, hasVisibleWindows _: Bool) -> Bool {
        // AppKit counts NSStatusBarWindow instances as visible windows, even when
        // Control Center does not place their status items onscreen. Only actual
        // SwiftBar windows should prevent the recovery alert.
        let hasVisibleAppWindows =
            preferencesWindowController.window?.isVisible == true ||
            repositoryWindowController?.window?.isVisible == true

        guard shouldShowMenuBarRecovery(
            hasVisibleAppWindows: hasVisibleAppWindows,
            lastWakeDate: sharedEnv.lastWakeDate,
            lastHandledEventDate: lastHandledEventDate,
            lastRecoveryAlertDate: lastRecoveryAlertDate
        ) else {
            return true
        }

        showMenuBarRecoveryAlert()
        return false
    }

    private func showMenuBarRecoveryAlert() {
        lastRecoveryAlertDate = Date()
        NSApp.setActivationPolicy(.regular)
        NSApp.activate(ignoringOtherApps: true)
        defer {
            // Restart the debounce window on dismissal so reopen events queued
            // behind a long-lived modal do not immediately re-alert.
            lastRecoveryAlertDate = Date()
            changePresentationType()
        }

        let alert = NSAlert()
        alert.messageText = Localizable.App.MenuBarRecoveryTitle.localized
        alert.informativeText = Localizable.App.MenuBarRecoveryInfo.localized
        alert.addButton(withTitle: Localizable.App.OpenMenuBarSettings.localized)
        alert.addButton(withTitle: Localizable.App.DismissButton.localized)

        guard alert.runModal() == .alertFirstButtonReturn else {
            return
        }

        openMenuBarSettings()
    }

    private func openMenuBarSettings() {
        if NSWorkspace.shared.open(menuBarSettingsURL) {
            return
        }

        guard let systemSettingsURL = NSWorkspace.shared.urlForApplication(withBundleIdentifier: "com.apple.systempreferences") else {
            return
        }

        NSWorkspace.shared.open(systemSettingsURL)
    }

    func getPluginFromURL(url: URL) -> Plugin? {
        guard let identifier = url.queryParameters?["plugin"] ?? url.queryParameters?["name"] else { return nil }
        return pluginManager?.getPluginByNameOrID(identifier: identifier)
    }

    func feedURLString(for _: SPUUpdater) -> String? {
        if prefs.includeBetaUpdates {
            return "https://swiftbar.github.io/SwiftBar/appcast-beta.xml"
        }
        return "https://swiftbar.github.io/SwiftBar/appcast.xml"
    }

    func application(_: NSApplication, open urls: [URL]) {
        lastHandledEventDate = Date()
        guard isReadyForOpenEvents else {
            pendingOpenURLs.append(contentsOf: urls)
            return
        }
        for url in urls {
            if shouldImportOpenedPluginFile(at: url, makePluginExecutable: prefs.makePluginExecutable) {
                pluginManager.importPlugin(from: url)
                continue
            }

            switch url.host?.lowercased() {
            case "refreshallplugins":
                pluginManager.refreshAllPlugins(reason: .RefreshAllURLScheme)
            case "refreshplugin":
                let indexedPlugin = url.queryParameters?["index"].flatMap { Int($0) }.flatMap { pluginManager.getPlugin(atMenuBarIndex: $0) }
                if let plugin = getPluginFromURL(url: url) ?? indexedPlugin {
                    refreshFromLink(plugin, queryParameters: url.queryParameters ?? [:])
                    continue
                }
            case "disableplugin":
                if let plugin = getPluginFromURL(url: url) {
                    pluginManager.disablePlugin(plugin: plugin)
                }
            case "enableplugin":
                if let plugin = getPluginFromURL(url: url) {
                    pluginManager.enablePlugin(plugin: plugin)
                }
            case "toggleplugin":
                if let plugin = getPluginFromURL(url: url) {
                    pluginManager.togglePlugin(plugin: plugin)
                }
            case "addplugin":
                guard let source = pluginSourceFromLink(url) else {
                    os_log("Rejected addplugin link, src must be an https URL of a file \n %{public}@", log: Log.plugin, type: .error, url.absoluteString)
                    continue
                }
                LinkConsentQueue.shared.perform(key: ["addplugin", source.url.absoluteString]) { [self] in
                    if confirmPluginImport(source.url, source.fileName) {
                        pluginManager.importPlugin(from: source.url)
                    }
                }
            case "setephemeralplugin":
                if let name = url.queryParameters?["name"],
                   case let pluginContent = url.queryParameters?["content"] ?? "",
                   let exitAfter = Double(url.queryParameters?["exitafter"] ?? "0")
                {
                    pluginManager.setEphemeralPlugin(pluginId: name, content: pluginContent, exitAfter: exitAfter, isFromLink: true)
                }
            case "notify":
                guard let plugin = getPluginFromURL(url: url) else { continue }
                pluginManager.showNotification(plugin: plugin,
                                               title: url.plusDecodedQueryParameter("title"),
                                               subtitle: url.plusDecodedQueryParameter("subtitle"),
                                               body: url.plusDecodedQueryParameter("body"),
                                               href: url.queryParameters?["href"],
                                               commandParams: notificationCommandParameters(from: url.queryParameters ?? [:])?.json,
                                               silent: url.queryParameters?["silent"] == "true")
            case "copysystemreport":
                pluginManager.copyLatestSystemReportToPasteboard()
            case "opensystemreport":
                pluginManager.openLatestSystemReport()
            default:
                os_log("Unsupported URL scheme \n %{public}@", log: Log.plugin, type: .error, url.absoluteString)
            }
        }
    }

    /// Asks before passing values the plugin does not list. Without consent the
    /// plugin still refreshes, but without those values.
    private func refreshFromLink(_ plugin: Plugin, queryParameters: [String: String]) {
        guard plugin.enabled else {
            os_log("Skipping refresh from a link for disabled plugin\n%{public}@", log: Log.plugin, plugin.description)
            return
        }
        let parameters = RefreshLinkEnvironment.parameters(from: queryParameters, for: plugin)
        let request = LinkParameterRequest(pluginID: plugin.id, pluginName: plugin.name, parameters: parameters.needingConsent)
        let refresh = { [weak self] (approvedParameters: [String: String]) in
            // The plugin may have been reloaded or disabled while the user decided.
            guard let self, let plugin = pluginManager.plugins.first(where: { $0.id == request.pluginID }), plugin.enabled else { return }
            pluginManager.menuBarItems[plugin.id]?.dimOnManualRefresh()
            plugin.refreshEnv = parameters.accepted.merging(approvedParameters) { current, _ in current }
            plugin.refresh(reason: .URLScheme)
        }
        guard !LinkParameterApproval.shared.isRemembered(request) else {
            refresh(request.parameters)
            return
        }
        let acceptedParameters = LinkParameterRequest(pluginID: plugin.id, pluginName: plugin.name, parameters: parameters.accepted)
        LinkConsentQueue.shared.perform(key: ["refreshplugin", request, acceptedParameters]) {
            refresh(LinkParameterApproval.shared.isAllowed(request) ? request.parameters : [:])
        }
    }

    func userNotificationCenter(_: UNUserNotificationCenter, didReceive response: UNNotificationResponse, withCompletionHandler completionHandler: @escaping () -> Void) {
        handleNotificationResponse(userInfo: response.notification.request.content.userInfo, completion: completionHandler)
    }

    func handleNotificationResponse(userInfo payload: [AnyHashable: Any], completion: @escaping () -> Void) {
        // UserNotifications invokes its delegate off-main. Lookup and env
        // consumption share ownership with URL refresh and invocation snapshots.
        DispatchQueue.main.async { [self] in
            defer { completion() }
            lastHandledEventDate = Date()

            guard let pluginID = payload[SystemNotificationName.pluginID] as? String,
                  // Notifications of older versions hold the file name of a streamable plugin.
                  let plugin = pluginManager?.plugins.first(where: { $0.id == pluginID }) ?? pluginManager?.getPluginByNameOrID(identifier: pluginID),
                  plugin.enabled else { return }

            if let urlString = payload[SystemNotificationName.url] as? String,
               // Only swiftbar://notify links put URLs into notifications.
               let url = linkTargetURL(urlString)
            {
                NSWorkspace.shared.open(url)
            }

            if let commandString = payload[SystemNotificationName.command] as? String,
               let json = commandString.data(using: .utf8), let params = MenuLineParameters(json: json),
               let bash = params.bash
            {
                // Only swiftbar://notify links put commands into notifications.
                let command = LinkCommand(kind: .bash, command: bash, arguments: params.bashParams)
                guard !params.terminal || command.isAllowedInTerminal else { return }
                if LinkCommandApproval.shared.isRemembered(command) {
                    runNotificationCommand(command, params: params, plugin: plugin)
                    return
                }
                // The alert has to open outside of this block, see LinkConsentQueue.
                RunLoop.main.perform(inModes: [.common]) {
                    LinkConsentQueue.shared.perform(key: ["notify", plugin.id, command]) { [self] in
                        guard LinkCommandApproval.shared.isAllowed(command),
                              // The plugin may have been reloaded or disabled while the user decided.
                              let plugin = pluginManager?.plugins.first(where: { $0.id == plugin.id }), plugin.enabled else { return }
                        runNotificationCommand(command, params: params, plugin: plugin)
                    }
                }
            }
        }
    }

    private func runNotificationCommand(_ command: LinkCommand, params: MenuLineParameters, plugin: Plugin) {
        AppShared.runInTerminal(script: command.command, args: command.arguments, runInBackground: !params.terminal,
                                env: plugin.env, runInBash: plugin.metadata?.shouldRunInBash ?? true,
                                literalArguments: true)
        {
            if params.refresh {
                // The runInTerminal completion arrives on a background
                // queue; refresh is serialized on main.
                DispatchQueue.main.async { [weak self, weak plugin] in
                    guard let self, let plugin, plugin.enabled,
                          self.pluginManager?.plugins.contains(where: { $0 === plugin }) == true else { return }
                    plugin.refresh(reason: .NotificationAction)
                }
            }
        }
    }

    func windowWillClose(_: Notification) {
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) {
            self.changePresentationType()
        }
    }
    
    /// Removes `NSStatusItem Visible` keys from UserDefaults on launch.
    ///
    /// MenubarItem sets `autosaveName` so macOS persists Preferred Position keys
    /// (preserving the user's menu bar ordering). As a side effect, macOS also
    /// creates `NSStatusItem Visible` keys which can incorrectly hide items
    /// when plugins have no output or fail to load. We clear those keys at launch
    /// while keeping Preferred Position keys intact.
    private func cleanupStatusItemVisibility() {
        // Clear visibility persistence while keeping Preferred Position keys so user ordering survives restarts.
        let keysToRemove = removeStatusItemVisibilityKeys()
        
        for key in keysToRemove {
            os_log("Removed NSStatusItem persistence key: %{public}@", log: Log.plugin, type: .info, key)
        }
    }
}
