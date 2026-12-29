import Cocoa
import Combine
import Foundation
import os
import SwiftUI
import UserNotifications

extension URL {
    /// Whether this URL represents a SwiftBar packaged plugin directory (`.swiftbar` bundle).
    var isSwiftBarPackage: Bool {
        pathExtension == "swiftbar"
    }
}

struct PluginFileState: Equatable {
    let size: UInt64
    let modificationDate: Date?
}

enum PluginFileSkipReason: String {
    case notRegularFile = "not a regular file"
    case emptyFile = "empty file"
    case notExecutable = "not executable while auto-make-executable is disabled"
}

/// Returns the packaged plugin directory for a file URL, if the URL is inside
/// (or is itself) a `.swiftbar` bundle. Handles both direct paths and symlinks,
/// so that packaged plugins are treated as a single atomic unit during sync.
func packagedPluginDirectory(for fileURL: URL) -> URL? {
    if fileURL.isSwiftBarPackage {
        return fileURL
    }

    let parentDirectory = fileURL.deletingLastPathComponent()
    if parentDirectory.isSwiftBarPackage {
        return parentDirectory
    }

    let resolvedFileURL = fileURL.resolvingSymlinksInPath()
    if resolvedFileURL.isSwiftBarPackage {
        return resolvedFileURL
    }

    let resolvedParentDirectory = resolvedFileURL.deletingLastPathComponent()
    return resolvedParentDirectory.isSwiftBarPackage ? resolvedParentDirectory : nil
}

/// Returns a canonical path used to identify a plugin across sync cycles.
/// For packaged plugins this is the bundle directory path; for regular plugins
/// it is the symlink-resolved file path.
func pluginSyncPath(for fileURL: URL) -> String {
    packagedPluginDirectory(for: fileURL)?.path ?? fileURL.resolvingSymlinksInPath().path
}

func pluginSyncPath(for plugin: Plugin) -> String {
    pluginSyncPath(for: URL(fileURLWithPath: plugin.file))
}

private func packagedPluginFileState(for packageURL: URL, fileManager: FileManager = .default) -> PluginFileState? {
    // `findMainExecutable` requires the `.swiftbar` extension, which only the
    // unresolved URL is guaranteed to have when the package is reached through
    // a symlink. The enumerator still needs the resolved path so we can read
    // file attributes off the real directory.
    let resolvedPackageURL = packageURL.resolvingSymlinksInPath()
    guard PackagedPlugin.findMainExecutable(in: packageURL) != nil,
          let enumerator = fileManager.enumerator(at: resolvedPackageURL, includingPropertiesForKeys: nil, options: [.skipsHiddenFiles])
    else {
        return nil
    }

    var totalSize: UInt64 = 0
    var latestModificationDate = (try? fileManager.attributesOfItem(atPath: resolvedPackageURL.path)[.modificationDate] as? Date) ?? nil
    var hasRegularFile = false

    for case let entryURL as URL in enumerator {
        let resolvedEntryURL = entryURL.resolvingSymlinksInPath()
        guard let attributes = try? fileManager.attributesOfItem(atPath: resolvedEntryURL.path),
              let fileType = attributes[.type] as? FileAttributeType
        else {
            continue
        }

        if fileType == .typeDirectory {
            continue
        }

        hasRegularFile = true

        if let fileSize = attributes[.size] as? NSNumber {
            totalSize += fileSize.uint64Value
        }

        if let modificationDate = attributes[.modificationDate] as? Date,
           latestModificationDate.map({ modificationDate > $0 }) ?? true
        {
            latestModificationDate = modificationDate
        }
    }

    guard hasRegularFile else {
        return nil
    }

    return PluginFileState(size: totalSize, modificationDate: latestModificationDate)
}

func pluginFileState(for fileURL: URL, fileManager: FileManager = .default) -> PluginFileState? {
    if let packageDirectory = packagedPluginDirectory(for: fileURL) {
        return packagedPluginFileState(for: packageDirectory, fileManager: fileManager)
    }

    let resolvedFileURL = fileURL.resolvingSymlinksInPath()

    guard let attributes = try? fileManager.attributesOfItem(atPath: resolvedFileURL.path),
          let fileType = attributes[.type] as? FileAttributeType,
          fileType == .typeRegular,
          let fileSize = attributes[.size] as? NSNumber
    else {
        return nil
    }

    return PluginFileState(
        size: fileSize.uint64Value,
        modificationDate: attributes[.modificationDate] as? Date
    )
}

func pluginFileSkipReason(for fileURL: URL, makePluginExecutable: Bool, fileManager: FileManager = .default) -> PluginFileSkipReason? {
    guard let state = pluginFileState(for: fileURL, fileManager: fileManager) else {
        return .notRegularFile
    }

    guard state.size > 0 else {
        return .emptyFile
    }

    if !makePluginExecutable, !fileManager.isExecutableFile(atPath: fileURL.path) {
        return .notExecutable
    }

    return nil
}

func shouldLoadPluginFile(at fileURL: URL, makePluginExecutable: Bool, fileManager: FileManager = .default) -> Bool {
    if let skipReason = pluginFileSkipReason(for: fileURL, makePluginExecutable: makePluginExecutable, fileManager: fileManager) {
        os_log("Skipping plugin candidate %{public}@ (%{public}@)", log: Log.plugin, type: .info, fileURL.path, skipReason.rawValue)
        return false
    }

    return true
}

func shouldShowDefaultBarItem(hasVisiblePlugins: Bool, stealthMode: Bool) -> Bool {
    !stealthMode && !hasVisiblePlugins
}

private let knownMenuBarManagerNames = [
    "Ice",
    "Bartender",
    "Hidden Bar",
    "Dozer",
    "Vanilla",
    "Barbee",
]

func knownMenuBarManagerMatches(in applicationNames: [String]) -> [String] {
    let normalizedNames = applicationNames.map { $0.lowercased() }

    return knownMenuBarManagerNames.filter { knownName in
        normalizedNames.contains { $0.contains(knownName.lowercased()) }
    }
}

func statusItemPersistenceEntries(in defaults: [String: Any]) -> [String] {
    defaults.keys
        .filter { $0.hasPrefix("NSStatusItem ") }
        .sorted()
        .map { key in
            "\(key) = \(String(describing: defaults[key] ?? ""))"
        }
}

func systemReportCandidateStatus(for fileURL: URL, makePluginExecutable: Bool, fileManager: FileManager = .default) -> String {
    if fileURL.isSwiftBarPackage {
        return PackagedPlugin.findMainExecutable(in: fileURL) != nil
            ? "loadable packaged plugin"
            : "skipped: packaged plugin missing plugin.* entry point"
    }

    if let skipReason = pluginFileSkipReason(for: fileURL, makePluginExecutable: makePluginExecutable, fileManager: fileManager) {
        return "skipped: \(skipReason.rawValue)"
    }

    return "loadable file plugin"
}

/// Compiled `.swiftbarignore` patterns. A pattern matches a file or folder by
/// its name or by its path relative to the plugin folder:
/// `*` and `?` stay inside one path component, `**` crosses folders, and a
/// trailing `/` matches folders only.
struct PluginIgnoreRules {
    private struct Rule {
        let expression: NSRegularExpression
        let matchesFoldersOnly: Bool
        var matchesPathOnly = false
    }

    private let rules: [Rule]

    init(content: String?) {
        rules = (content ?? "").components(separatedBy: .newlines).flatMap { line -> [Rule] in
            var pattern = line.trimmingCharacters(in: .whitespaces)
            guard !pattern.isEmpty, !pattern.hasPrefix("#") else { return [] }
            let matchesFoldersOnly = pattern.hasSuffix("/")
            while pattern.hasSuffix("/") { pattern.removeLast() }
            guard !pattern.isEmpty,
                  let expression = try? NSRegularExpression(pattern: Self.regularExpression(for: pattern))
            else { return [] }
            let rule = Rule(expression: expression, matchesFoldersOnly: matchesFoldersOnly)

            // With everything inside ignored, the folder itself need not be entered.
            guard !matchesFoldersOnly, pattern.hasSuffix("/**"), pattern != "/**",
                  let folderExpression = try? NSRegularExpression(pattern: Self.regularExpression(for: String(pattern.dropLast(3))))
            else { return [rule] }
            return [rule, Rule(expression: folderExpression, matchesFoldersOnly: true, matchesPathOnly: true)]
        }
    }

    private static func regularExpression(for pattern: String) -> String {
        var result = "^"
        var rest = Substring(pattern)
        while let character = rest.first {
            if rest.hasPrefix("**/") {
                result += "(?:.*/)?" // any folder depth, including none
                rest = rest.dropFirst(3)
            } else if rest.hasPrefix("**") {
                result += ".*"
                rest = rest.dropFirst(2)
            } else {
                switch character {
                case "*": result += "[^/]*"
                case "?": result += "[^/]"
                default: result += NSRegularExpression.escapedPattern(for: String(character))
                }
                rest = rest.dropFirst()
            }
        }
        return result + "$"
    }

    func ignores(relativePath: String, isDirectory: Bool) -> Bool {
        let name = (relativePath as NSString).lastPathComponent
        return rules.contains { rule in
            guard isDirectory || !rule.matchesFoldersOnly else { return false }
            return (rule.matchesPathOnly ? [relativePath] : [name, relativePath]).contains { candidate in
                rule.expression.firstMatch(in: candidate, range: NSRange(candidate.startIndex..., in: candidate)) != nil
            }
        }
    }
}

/// A plugin folder with this many files is taken for a wrong choice, such as the Documents folder.
let pluginFileLimit = 50

struct PluginDiscovery {
    let files: [URL]
    /// Folders outside the plugin folder that are reached through symlinks.
    let linkedDirectories: [URL]
    /// Folders inside the plugin folder that are reached through symlinks.
    var internalLinkedDirectories: [URL] = []
}

/// Finds plugin candidates with a single traversal of the plugin folder.
/// Ignored folders are not entered, and every real folder is visited once, so
/// symlink cycles end. Symlinked folders are visited last: a file that is also
/// reachable without a symlink keeps its direct path. A symlinked folder that
/// would exceed `pluginFileLimit`, or has more than `linkedEntryLimit` entries
/// to look at, is left out as a whole.
func discoverPluginFiles(in rootURL: URL, ignoreRules: PluginIgnoreRules, linkedEntryLimit: Int = 5000, fileManager: FileManager = .default) -> PluginDiscovery {
    let rootPath = rootURL.resolvingSymlinksInPath().path
    var visitedPaths = Set<String>()
    var symlinkedDirectories: [(url: URL, relativePath: String)] = []
    var linkedDirectories: [URL] = []
    var internalLinkedDirectories: [URL] = []
    var files: [URL] = []
    /// Entries left to look at in the current symlinked folder, nil outside of one.
    var remainingEntries: Int?

    /// Returns false once a limit for symlinked folders is exceeded.
    func visit(directory: URL, relativePath: String) -> Bool {
        // Contents of a symlinked folder are only listed for the resolved URL.
        let resolvedDirectory = directory.resolvingSymlinksInPath()
        guard visitedPaths.insert(resolvedDirectory.path).inserted,
              let entries = try? fileManager.contentsOfDirectory(at: resolvedDirectory, includingPropertiesForKeys: [.isSymbolicLinkKey], options: .skipsHiddenFiles)
        else { return true }

        for entry in entries {
            if let remaining = remainingEntries {
                guard remaining > 0, files.count < pluginFileLimit else { return false }
                remainingEntries = remaining - 1
            }
            let name = entry.lastPathComponent
            let entryRelativePath = relativePath.isEmpty ? name : "\(relativePath)/\(name)"
            var isDirectory: ObjCBool = false
            guard fileManager.fileExists(atPath: entry.path, isDirectory: &isDirectory),
                  !ignoreRules.ignores(relativePath: entryRelativePath, isDirectory: isDirectory.boolValue)
            else { continue }
            let url = directory.appendingPathComponent(name, isDirectory: isDirectory.boolValue)

            guard isDirectory.boolValue else {
                // Exclude .json files (used for plugin variable storage)
                if url.pathExtension.lowercased() != "json" {
                    files.append(url)
                }
                continue
            }
            // Treat .swiftbar directories as packaged plugin files and skip their contents
            if url.isSwiftBarPackage {
                files.append(url)
            } else if (try? entry.resourceValues(forKeys: [.isSymbolicLinkKey]).isSymbolicLink) == true {
                symlinkedDirectories.append((url, entryRelativePath))
            } else {
                guard visit(directory: url, relativePath: entryRelativePath) else { return false }
            }
        }
        return remainingEntries == nil || files.count < pluginFileLimit
    }

    _ = visit(directory: rootURL, relativePath: "")
    while !symlinkedDirectories.isEmpty {
        let link = symlinkedDirectories.removeFirst()
        let target = link.url.resolvingSymlinksInPath()
        // A folder that contains the plugin folder is a cycle, not a plugin source.
        guard target.path != "/", !"\(rootPath)/".hasPrefix("\(target.path)/") else { continue }
        guard !visitedPaths.contains(target.path) else { continue }
        let previous = (files: files, visitedPaths: visitedPaths, symlinkedDirectories: symlinkedDirectories)
        remainingEntries = linkedEntryLimit
        guard visit(directory: link.url, relativePath: link.relativePath) else {
            os_log("Skipping symlinked folder %{public}@, it has too many files", log: Log.plugin, type: .error, link.url.path)
            (files, visitedPaths, symlinkedDirectories) = previous
            continue
        }
        if !target.path.hasPrefix("\(rootPath)/") {
            linkedDirectories.append(target)
        } else {
            internalLinkedDirectories.append(target)
        }
    }

    // A `.swiftbar` symlink makes its resolved target an atomic package.
    // Do not also load files reached through an in-tree target directory as
    // standalone plugins, or the package entry point would execute twice.
    let resolvedPackagePaths = files
        .filter(\.isSwiftBarPackage)
        .map { $0.resolvingSymlinksInPath().standardizedFileURL.path + "/" }

    // Deduplicate files based on resolved paths.
    var uniqueFiles: [URL] = []
    var seenPaths = Set<String>()

    for file in files {
        let lexicalPath = file.standardizedFileURL.path
        let resolvedPath = file.resolvingSymlinksInPath().standardizedFileURL.path
        if resolvedPackagePaths.contains(where: { lexicalPath.hasPrefix($0) || resolvedPath.hasPrefix($0) }) {
            continue
        }
        if !seenPaths.contains(resolvedPath) {
            seenPaths.insert(resolvedPath)
            uniqueFiles.append(file)
        }
    }

    return PluginDiscovery(files: uniqueFiles, linkedDirectories: linkedDirectories, internalLinkedDirectories: internalLinkedDirectories)
}

/// File name an imported plugin gets, or nil when the URL does not name a plain file.
/// `lastPathComponent` is percent-decoded, so an encoded separator shows up here.
func importedPluginFileName(for url: URL) -> String? {
    let name = url.lastPathComponent
    guard !name.isEmpty, name != ".", name != "..",
          !name.contains("/"), !name.unicodeScalars.contains("\0")
    else { return nil }
    return name
}

/// Keeps a download that started over https from being redirected to an unencrypted URL.
final class PluginDownloadRedirectPolicy: NSObject, URLSessionTaskDelegate {
    func urlSession(_: URLSession, task: URLSessionTask, willPerformHTTPRedirection _: HTTPURLResponse, newRequest request: URLRequest, completionHandler: @escaping (URLRequest?) -> Void) {
        let startedSecure = task.originalRequest?.url?.scheme?.lowercased() == "https"
        let staysSecure = request.url?.scheme?.lowercased() == "https"
        completionHandler(startedSecure && !staysSecure ? nil : request)
    }
}

/// Downloads a plugin file into a directory of its own, named after the URL.
/// On success the caller owns the file's parent directory and must remove it.
func downloadPluginFile(from url: URL, session: URLSession = .shared, temporaryDirectory: URL = FileManager.default.temporaryDirectory, completion: @escaping (Result<URL, PluginManager.ImportPluginError>) -> Void) {
    guard let fileName = importedPluginFileName(for: url) else {
        completion(.failure(.badURL))
        return
    }

    let downloadTask = session.downloadTask(with: url) { fileURL, response, error in
        guard let fileURL, let response = response as? HTTPURLResponse else {
            os_log("Failed to download plugin from %{public}@ \n%{public}@", log: Log.plugin, type: .error, url.absoluteString, error?.localizedDescription ?? "no response")
            completion(.failure(.badURL))
            return
        }
        // An error or login page is not a plugin.
        let isWebPage = ["text/html", "application/xhtml+xml"].contains(response.mimeType?.lowercased() ?? "")
        guard (200 ..< 300).contains(response.statusCode), !isWebPage else {
            os_log("Rejected plugin download from %{public}@ (status %{public}d, type %{public}@)", log: Log.plugin, type: .error, url.absoluteString, response.statusCode, response.mimeType ?? "unknown")
            completion(.failure(.badResponse))
            return
        }

        let directory = temporaryDirectory.appendingPathComponent("swiftbar-import-\(UUID().uuidString)", isDirectory: true)
        do {
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
            let renamedDownloadURL = directory.appendingPathComponent(fileName)
            try FileManager.default.moveItem(at: fileURL, to: renamedDownloadURL)
            completion(.success(renamedDownloadURL))
        } catch {
            try? FileManager.default.removeItem(at: directory)
            os_log("Failed to prepare imported plugin from %{public}@ \n%{public}@", log: Log.plugin, type: .error, url.absoluteString, error.localizedDescription)
            completion(.failure(.importFail))
        }
    }
    downloadTask.delegate = PluginDownloadRedirectPolicy()
    downloadTask.resume()
}

struct FilePluginSyncResult {
    let removedPluginIDs: Set<PluginID>
    let modifiedPluginIDs: Set<PluginID>
    let loadedPlugins: [Plugin]
    let freshFileStates: [String: PluginFileState]
}

func syncFilePlugins(existingFilePlugins: [Plugin], freshFilePlugins: [URL], previousFileStates: [String: PluginFileState], discoveredFilePlugins: [URL]? = nil, fileManager: FileManager = .default, loadPlugin: (URL) -> Plugin?) -> FilePluginSyncResult {
    let discoveredFilePlugins = discoveredFilePlugins ?? freshFilePlugins
    let discoveredPluginPaths = Set(discoveredFilePlugins.map { pluginSyncPath(for: $0) })
    let existingPluginPaths = Set(existingFilePlugins.map { pluginSyncPath(for: $0) })

    // 1. Build fresh file state map from current disk contents
    // Files reached through one `.swiftbar` path share a sync path; keep the first.
    let freshFileStates = Dictionary(freshFilePlugins.compactMap { fileURL in
        let syncPath = pluginSyncPath(for: fileURL)
        return pluginFileState(for: fileURL, fileManager: fileManager).map { (syncPath, $0) }
    }, uniquingKeysWith: { first, _ in first })

    // 2. Find removed plugins (present in existing but absent from fresh list)
    let removedPlugins = existingFilePlugins.filter { plugin in
        !discoveredPluginPaths.contains(pluginSyncPath(for: plugin))
    }

    // 3. Find modified plugins (state on disk differs from previously recorded state)
    let modifiedPlugins = existingFilePlugins.filter { plugin in
        let syncPath = pluginSyncPath(for: plugin)
        guard let freshState = freshFileStates[syncPath] else { return false }
        return previousFileStates[syncPath] != freshState
    }
    let modifiedPluginPaths = Set(modifiedPlugins.map { pluginSyncPath(for: $0) })

    // 4. Determine which files need (re)loading: new files + modified files
    let filesToLoad = Set(
        freshFilePlugins
            .filter { fileURL in
                let syncPath = pluginSyncPath(for: fileURL)
                return !existingPluginPaths.contains(syncPath) || modifiedPluginPaths.contains(syncPath)
            }
            .map { pluginSyncPath(for: $0) }
    )

    let loadedPlugins = freshFilePlugins
        .filter { filesToLoad.contains(pluginSyncPath(for: $0)) }
        .compactMap(loadPlugin)

    return FilePluginSyncResult(
        removedPluginIDs: Set(removedPlugins.map(\.id)),
        modifiedPluginIDs: Set(modifiedPlugins.map(\.id)),
        loadedPlugins: loadedPlugins,
        freshFileStates: freshFileStates
    )
}

/// macOS places each new status item to the left of the existing ones, so items
/// are created in reverse to read alphabetically from left to right. Items with
/// a position saved by macOS keep it regardless of creation order.
func menuBarCreationOrder(_ plugins: [Plugin]) -> [Plugin] {
    plugins.sorted { first, second in
        let nameOrder = first.name.localizedCaseInsensitiveCompare(second.name)
        return nameOrder == .orderedSame ? first.id > second.id : nameOrder == .orderedDescending
    }
}

/// Plugins as they appear in the menu bar from left to right. `position` is the
/// horizontal position of a visible status item, or nil when it is not known;
/// ties and unknown positions follow the alphabetical default order.
func menuBarDisplayOrder(_ plugins: [Plugin], position: (Plugin) -> CGFloat?) -> [Plugin] {
    let defaultOrder = Array(menuBarCreationOrder(plugins).reversed())
    return defaultOrder.enumerated().sorted { first, second in
        let firstPosition = position(first.element) ?? .greatestFiniteMagnitude
        let secondPosition = position(second.element) ?? .greatestFiniteMagnitude
        return firstPosition == secondPosition ? first.offset < second.offset : firstPosition < secondPosition
    }.map(\.element)
}

func mergePluginsPreservingOrder(existingPlugins: [Plugin], removedPluginIDs: Set<PluginID>, reloadedFilePlugins: [Plugin], newShortcutPlugins: [ShortcutPlugin]) -> [Plugin] {
    let reloadedPluginsBySyncPath = Dictionary(grouping: reloadedFilePlugins, by: { pluginSyncPath(for: $0) })
    var consumedReloadedPlugins = Set<ObjectIdentifier>()
    var mergedPlugins: [Plugin] = []

    // Only file-backed plugins (Executable/Streamable) are eligible for in-place replacement.
    for plugin in existingPlugins where !removedPluginIDs.contains(plugin.id) {
        guard (plugin.type == .Executable || plugin.type == .Streamable),
              let replacements = reloadedPluginsBySyncPath[pluginSyncPath(for: plugin)]
        else {
            mergedPlugins.append(plugin)
            continue
        }

        // Several plugins can share a sync path: each replacement is used once,
        // by the plugin with the same ID when there is one.
        let available = replacements.filter { !consumedReloadedPlugins.contains(ObjectIdentifier($0)) }
        guard let replacementPlugin = available.first(where: { $0.id == plugin.id }) ?? available.first else { continue }
        mergedPlugins.append(replacementPlugin)
        consumedReloadedPlugins.insert(ObjectIdentifier(replacementPlugin))
    }

    let appendedFilePlugins = reloadedFilePlugins.filter { !consumedReloadedPlugins.contains(ObjectIdentifier($0)) }
    mergedPlugins.append(contentsOf: appendedFilePlugins)
    mergedPlugins.append(contentsOf: newShortcutPlugins)

    return mergedPlugins
}

class PluginManager: ObservableObject {
    static let shared = PluginManager()
    let prefs = PreferencesStore.shared
    lazy var barItem: MenubarItem = .defaultBarItem()

    #if !MAC_APP_STORE
        var directoryObserver: DirectoryObserver?
    #endif

    @Published var plugins: [Plugin] = [] {
        didSet {
            shortcutPlugins = plugins.filter { $0.type == .Shortcut }.compactMap { $0 as? ShortcutPlugin }

            pluginsDidChange()
        }
    }

    @Published var shortcutPlugins: [ShortcutPlugin] = []
    var filePluginStates: [String: PluginFileState] = [:]
    var directoryChangeWorkItem: DispatchWorkItem?
    private var firstPendingDirectoryChange: Date?
    /// Symlinked folders found by the latest load, observed together with the plugin folder.
    private var linkedPluginDirectories: [URL] = []
    /// Symlinked folders that lie in the plugin folder, maybe below an ignored one.
    private var internalLinkedPaths: [String] = []
    /// Polls for a plugin folder that is not available, for example on an unmounted disk.
    private var missingDirectoryTimer: Timer?
    var missingDirectoryCheckInterval: TimeInterval = 5
    /// Plugin folder the user was already told has too many files.
    var warnedDirectoryURL: URL?
    var diagnosticsDirectoryURL: URL? = PluginManager.defaultDiagnosticsDirectoryURL
    private let systemReportQueue = DispatchQueue(label: "com.ameba.SwiftBar.SystemReport", qos: .utility)
    private var pendingSystemReportReason: String?
    var systemReportDelay: TimeInterval = 1
    private var isUpdatingDefaultBarItemVisibility = false
    private static let directoryChangeDebounceInterval: TimeInterval = 0.5
    /// Longest time steady writes in the plugin folder can postpone a reload.
    private static let directoryChangeMaximumDelay: TimeInterval = 3

    var filePlugins: [Plugin] {
        plugins.filter { $0.type == .Streamable || $0.type == .Executable }
    }

    var ephemeralPlugins: [EphemeralPlugin] {
        plugins.filter { $0.type == .Ephemeral }.compactMap { $0 as? EphemeralPlugin }
    }

    var enabledPlugins: [Plugin] {
        plugins.filter(\.enabled)
    }

    var menuBarItems: [PluginID: MenubarItem] = [:]
    var pluginDirectoryURL: URL? {
        prefs.pluginDirectoryResolvedURL
    }

    var isPluginDirectoryAvailable: Bool {
        guard let path = pluginDirectoryURL?.path else { return false }
        var isDirectory: ObjCBool = false
        return FileManager.default.fileExists(atPath: path, isDirectory: &isDirectory) && isDirectory.boolValue
    }

    var ignoreFileContent: String? {
        guard let url = pluginDirectoryURL,
              case let ignoreFile = url.appendingPathComponent(".swiftbarignore"),
              FileManager.default.fileExists(atPath: ignoreFile.path),
              let content = try? String(contentsOfFile: ignoreFile.path)
        else { return nil }
        return content
    }

    var disablePluginCancellable: AnyCancellable?
    var osAppearanceChangeCancellable: AnyCancellable?

    let pluginInvokeQueue: OperationQueue = {
        let queue = OperationQueue()
        queue.qualityOfService = .userInitiated
        queue.maxConcurrentOperationCount = 20
        return queue
    }()

    let menuUpdateQueue: OperationQueue = {
        let queue = OperationQueue()
        queue.qualityOfService = .userInteractive
        queue.maxConcurrentOperationCount = 10
        return queue
    }()

    init() {
        disablePluginCancellable = prefs.disabledPluginsPublisher
            .receive(on: RunLoop.main)
            .sink(receiveValue: { [weak self] _ in
                os_log("Recieved plugin enable/disable notification", log: Log.plugin)
                self?.pluginsDidChange()
            })

        osAppearanceChangeCancellable = DistributedNotificationCenter.default().publisher(for: Notification.Name("AppleInterfaceThemeChangedNotification")).sink { [weak self] _ in
            DispatchQueue.main.async {
                self?.menuBarItems.values.forEach { $0.updateAppearance() }
            }
        }
    }

    func pluginsDidChange() {
        os_log("Plugins did change, updating menu bar...", log: Log.plugin)
        let enabledIDs = Set(enabledPlugins.map(\.id))

        for plugin in menuBarCreationOrder(enabledPlugins) {
            if let existingMenuBarItem = menuBarItems[plugin.id] {
                if existingMenuBarItem.plugin !== plugin {
                    existingMenuBarItem.replacePlugin(plugin)
                }
                continue
            }
            menuBarItems[plugin.id] = MenubarItem(title: plugin.name, plugin: plugin, visibilityDidChange: { [weak self] _ in
                self?.updateDefaultBarItemVisibility()
            })
        }
        for pluginID in menuBarItems.keys {
            guard !enabledIDs.contains(pluginID) else { continue }
            menuBarItems.removeValue(forKey: pluginID)
        }

        updateDefaultBarItemVisibility()
        scheduleSystemReport(reason: "plugins-did-change")
    }

    func updateDefaultBarItemVisibility() {
        guard Thread.isMainThread else {
            DispatchQueue.main.async { [weak self] in
                self?.updateDefaultBarItemVisibility()
            }
            return
        }

        guard !isUpdatingDefaultBarItemVisibility else { return }
        isUpdatingDefaultBarItemVisibility = true
        defer { isUpdatingDefaultBarItemVisibility = false }

        let hasVisiblePlugins = enabledPlugins.contains { plugin in
            menuBarItems[plugin.id]?.barItem.isVisible == true
        }

        // With no plugins at all the SwiftBar item stays, even in stealth mode, so
        // the user keeps a way to reach the app.
        shouldShowDefaultBarItem(hasVisiblePlugins: hasVisiblePlugins, stealthMode: prefs.stealthMode && !plugins.isEmpty) ? barItem.show() : barItem.hide()
        scheduleSystemReport(reason: "default-bar-item-visibility")
    }

    func getPluginByNameOrID(identifier: String) -> Plugin? {
        let normalizedIdentifier = identifier.lowercased()
        return plugins.first(where: { $0.id.lowercased() == normalizedIdentifier }) ??
            plugins.first(where: { $0.name.lowercased() == normalizedIdentifier }) ??
            plugins.first(where: { $0.urlSchemeFileName?.lowercased() == normalizedIdentifier })
    }

    func disablePlugin(plugin: Plugin) {
        os_log("Disabling plugin \n%{public}@", log: Log.plugin, plugin.description)
        plugin.disable()
    }

    func enablePlugin(plugin: Plugin) {
        os_log("Enabling plugin \n%{public}@", log: Log.plugin, plugin.description)
        plugin.enable()
    }

    func togglePlugin(plugin: Plugin) {
        plugin.enabled ? disablePlugin(plugin: plugin) : enablePlugin(plugin: plugin)
    }

    func disableAllPlugins() {
        os_log("Disabling all plugins.", log: Log.plugin)
        plugins.forEach { $0.disable() }
    }

    func enableAllPlugins() {
        os_log("Enabling all plugins.", log: Log.plugin)
        plugins.forEach { $0.enable() }
    }

    func getPluginList() -> [URL] {
        discoverPlugins().files
    }

    private func discoverPlugins() -> PluginDiscovery {
        guard let url = pluginDirectoryURL, isPluginDirectoryAvailable else {
            return PluginDiscovery(files: [], linkedDirectories: [])
        }
        return discoverPluginFiles(in: url, ignoreRules: PluginIgnoreRules(content: ignoreFileContent))
    }

    func getLoadablePluginList(from pluginCandidates: [URL]) -> [URL] {
        pluginCandidates.filter { url in
            if url.isSwiftBarPackage {
                guard PackagedPlugin.findMainExecutable(in: url) != nil else {
                    os_log("Skipping packaged plugin candidate %{public}@ (missing plugin.* entry point)", log: Log.plugin, type: .info, url.path)
                    return false
                }
                return true
            }
            return shouldLoadPluginFile(at: url, makePluginExecutable: prefs.makePluginExecutable)
        }
    }

    /// Creates the configured shortcut plugins that are not loaded yet.
    /// Creating one runs its shortcut, so loaded plugins must not be created again.
    func loadShortcutPlugins() -> [ShortcutPlugin] {
        let loadedIDs = Set(shortcutPlugins.map(\.id))
        return prefs.shortcutsPlugins.filter { !loadedIDs.contains($0.id) }.map { ShortcutPlugin($0) }
    }

    func unloadPlugins(_ pluginsToUnload: [Plugin], clearDisabledState: Bool) {
        let pluginIDs = Set(pluginsToUnload.map(\.id))

        for plugin in pluginsToUnload {
            plugin.terminate()
            menuBarItems.removeValue(forKey: plugin.id)

            if clearDisabledState {
                prefs.disabledPlugins.removeAll(where: { $0 == plugin.id })
            }
        }

        plugins.removeAll(where: { pluginIDs.contains($0.id) })
    }

    func loadPlugins() {
        let discovery = discoverPlugins()
        internalLinkedPaths = discovery.internalLinkedDirectories.map(\.path)
        #if !MAC_APP_STORE
            let linkedDirectories = discovery.linkedDirectories.sorted { $0.path < $1.path }
            if directoryObserver?.url != pluginDirectoryURL || linkedPluginDirectories != linkedDirectories {
                linkedPluginDirectories = linkedDirectories
                configureDirectoryObserver()
            }
        #endif
        watchForMissingPluginDirectory()
        let discoveredFilePlugins = discovery.files
        let freshFilePlugins = getLoadablePluginList(from: discoveredFilePlugins)
        guard discoveredFilePlugins.count < pluginFileLimit else {
            // Every change below the folder leads here, so ask once per folder.
            guard warnedDirectoryURL != pluginDirectoryURL else { return }
            warnedDirectoryURL = pluginDirectoryURL
            let alert = NSAlert()
            alert.messageText = Localizable.App.FolderHasToManyFilesMessage.localized
            alert.runModal()

            AppShared.changePluginFolder()
            return
        }
        let configuredShortcutIDs = Set(prefs.shortcutsPlugins.map(\.id))
        guard !freshFilePlugins.isEmpty || !configuredShortcutIDs.isEmpty else {
            // Ephemeral plugins do not come from the plugin folder and stay.
            let unloadedPlugins = plugins.filter { $0.type != .Ephemeral }
            if !unloadedPlugins.isEmpty {
                unloadPlugins(unloadedPlugins, clearDisabledState: false)
            }
            filePluginStates.removeAll()
            // Preserve the original escape hatch: if everything is gone, show SwiftBar
            // even in stealth mode so the user can recover.
            if plugins.isEmpty {
                barItem.show()
            }
            scheduleSystemReport(reason: "no-loadable-plugins")
            return
        }

        let newShortcutPlugins = loadShortcutPlugins()

        let removedShortcutPlugins = shortcutPlugins.filter { plugin in
            !configuredShortcutIDs.contains(plugin.id)
        }

        let fileSyncResult = syncFilePlugins(
            existingFilePlugins: filePlugins,
            freshFilePlugins: freshFilePlugins,
            previousFileStates: filePluginStates,
            discoveredFilePlugins: discoveredFilePlugins,
            loadPlugin: loadPlugin(fileURL:)
        )

        let removedFilePlugins = filePlugins.filter { fileSyncResult.removedPluginIDs.contains($0.id) }
        let modifiedFilePlugins = filePlugins.filter { fileSyncResult.modifiedPluginIDs.contains($0.id) }
        filePluginStates = fileSyncResult.freshFileStates

        guard !removedFilePlugins.isEmpty || !modifiedFilePlugins.isEmpty || !fileSyncResult.loadedPlugins.isEmpty ||
            !newShortcutPlugins.isEmpty || !removedShortcutPlugins.isEmpty
        else { return }

        for plugin in modifiedFilePlugins {
            plugin.terminate()
        }

        for plugin in removedFilePlugins + removedShortcutPlugins {
            plugin.terminate()
            menuBarItems.removeValue(forKey: plugin.id)
            // Files of an unavailable folder are not deleted plugins.
            if plugin.type == .Shortcut || isPluginDirectoryAvailable {
                prefs.disabledPlugins.removeAll(where: { $0 == plugin.id })
            }
        }

        let removedPluginIDs = fileSyncResult.removedPluginIDs.union(removedShortcutPlugins.map(\.id))
        plugins = mergePluginsPreservingOrder(
            existingPlugins: plugins,
            removedPluginIDs: removedPluginIDs,
            reloadedFilePlugins: fileSyncResult.loadedPlugins,
            newShortcutPlugins: newShortcutPlugins
        )
        scheduleSystemReport(reason: "load-plugins")
    }

    func loadPlugin(fileURL: URL) -> Plugin? {
        // Check if this is a packaged plugin (.swiftbar directory)
        var isDir: ObjCBool = false
        if FileManager.default.fileExists(atPath: fileURL.path, isDirectory: &isDir),
           isDir.boolValue,
           fileURL.isSwiftBarPackage
        {
            if let packagedPlugin = PackagedPlugin(packageDirectory: fileURL) {
                return packagedPlugin
            }
            os_log("Failed to load packaged plugin at %{public}@", log: Log.plugin, type: .error, fileURL.path)
            return nil
        }
        return StreamablePlugin(fileURL: fileURL) ?? ExecutablePlugin(fileURL: fileURL)
    }

    func refreshAllPlugins(reason: PluginRefreshReason) {
        #if MAC_APP_STORE
            loadPlugins()
        #endif
        os_log("Refreshing all enabled plugins.", log: Log.plugin)
        menuBarItems.values.forEach { $0.dimOnManualRefresh() }
        pluginInvokeQueue.cancelAllOperations() // clean up the update queue to avoid duplication
        enabledPlugins.forEach { $0.refresh(reason: reason) }
    }

    func startAllPlugins() {
        os_log("Starting all enabled plugins.", log: Log.plugin)
        pluginInvokeQueue.cancelAllOperations() // clean up the update queue to avoid duplication
        enabledPlugins.forEach { $0.start() }
    }

    func terminateAllPlugins() {
        os_log("Stoping all enabled plugins.", log: Log.plugin)
        enabledPlugins.forEach { $0.terminate() }
        pluginInvokeQueue.cancelAllOperations()
    }

    func rebuildAllMenus() {
        menuBarItems.values.forEach { $0.updateMenu(content: $0.plugin?.content) }
    }

    /// Plugin at a zero-based position among the plugins visible in the menu bar, from the left.
    func getPlugin(atMenuBarIndex index: Int) -> Plugin? {
        let visiblePlugins = enabledPlugins.filter { menuBarItems[$0.id]?.barItem.isVisible == true }
        let orderedPlugins = menuBarDisplayOrder(visiblePlugins) { plugin in
            self.menuBarItems[plugin.id]?.barItem.button?.window?.frame.minX
        }
        return orderedPlugins.indices.contains(index) ? orderedPlugins[index] : nil
    }

    func addShortcutPlugin(plugin: PersistentShortcutPlugin) {
        prefs.shortcutsPlugins.append(plugin)
        loadPlugins()
    }

    func removeShortcutPlugin(plugin: PersistentShortcutPlugin) {
        prefs.shortcutsPlugins.removeAll(where: { $0.id == plugin.id })
        loadPlugins()
    }

    /// - Parameter isFromLink: The content came through a swiftbar:// link, so
    ///   its commands need the user's consent and it gets no global hotkeys.
    func setEphemeralPlugin(pluginId: PluginID, content: String, exitAfter: Double = 0, isFromLink: Bool = false) {
        if let plugin = ephemeralPlugins.first(where: { $0.id == pluginId }) {
            guard !content.isEmpty else {
                plugins.removeAll(where: { $0.id == pluginId && $0.type == .Ephemeral })
                return
            }
            plugin.isFromLink = isFromLink
            plugin.content = content
            plugin.updateInterval = exitAfter
            return
        }

        // Empty content removes a plugin; there is nothing to remove.
        guard !content.isEmpty else { return }
        // Plugins with the same ID share a menu bar item, so a link could take over an installed plugin's.
        guard !isFromLink || !plugins.contains(where: { $0.id == pluginId }) else {
            os_log("Ignoring ephemeral plugin from a link, its name is the ID of another plugin: %{public}@", log: Log.plugin, type: .error, pluginId)
            return
        }
        let plugin = EphemeralPlugin(id: pluginId, content: content, exitAfter: exitAfter)
        plugin.isFromLink = isFromLink
        plugins.append(plugin)
    }

    enum ImportPluginError: Error {
        case badURL
        case badResponse
        case importFail
    }

    private func installImportedPlugin(from sourceURL: URL, moveItem: Bool, completionHandler: ((Result<Any, ImportPluginError>) -> Void)? = nil) {
        guard let pluginDirectoryURL = pluginDirectoryURL else {
            completionHandler?(.failure(.badURL))
            return
        }

        guard let fileName = importedPluginFileName(for: sourceURL) else {
            completionHandler?(.failure(.badURL))
            return
        }

        let targetURL = pluginDirectoryURL.appendingPathComponent(fileName)
        if sourceURL.resolvingSymlinksInPath().path == targetURL.resolvingSymlinksInPath().path {
            completionHandler?(.success(true))
            return
        }

        var isDirectory: ObjCBool = false
        guard FileManager.default.fileExists(atPath: sourceURL.path, isDirectory: &isDirectory) else {
            completionHandler?(.failure(.badURL))
            return
        }

        do {
            if moveItem {
                try FileManager.default.moveItem(at: sourceURL, to: targetURL)
            } else {
                try FileManager.default.copyItem(at: sourceURL, to: targetURL)
            }

            if !isDirectory.boolValue {
                let attributes = try FileManager.default.attributesOfItem(atPath: targetURL.path)
                let permissions = (attributes[.posixPermissions] as? NSNumber)?.intValue ?? 0o644
                try FileManager.default.setAttributes([.posixPermissions: permissions | 0o111], ofItemAtPath: targetURL.path)
            }

            completionHandler?(.success(true))
        } catch {
            completionHandler?(.failure(.importFail))
            os_log("Failed to import plugin from %{public}@ \n%{public}@", log: Log.plugin, type: .error, sourceURL.absoluteString, error.localizedDescription)
        }
    }

    /// The completion handler is called on the main thread for downloads.
    func importPlugin(from url: URL, completionHandler: ((Result<Any, ImportPluginError>) -> Void)? = nil) {
        os_log("Starting plugin import from %{public}@", log: Log.plugin, url.absoluteString)
        if url.isFileURL {
            let accessedSecurityScopedResource = url.startAccessingSecurityScopedResource()
            defer {
                if accessedSecurityScopedResource {
                    url.stopAccessingSecurityScopedResource()
                }
            }

            installImportedPlugin(from: url, moveItem: false, completionHandler: completionHandler)
            return
        }

        downloadPluginFile(from: url) { result in
            DispatchQueue.main.async {
                switch result {
                case let .success(downloadedFileURL):
                    self.installImportedPlugin(from: downloadedFileURL, moveItem: true, completionHandler: completionHandler)
                    try? FileManager.default.removeItem(at: downloadedFileURL.deletingLastPathComponent())
                case let .failure(error):
                    completionHandler?(.failure(error))
                }
            }
        }
    }

    #if !MAC_APP_STORE
        func configureDirectoryObserver() {
            guard let url = pluginDirectoryURL else {
                directoryObserver = nil
                return
            }

            do {
                directoryObserver = try DirectoryObserver(url: url, linkedURLs: linkedPluginDirectories) { [weak self] changedPaths in
                    DispatchQueue.main.async {
                        guard let self, self.needsReload(forChangesIn: changedPaths) else { return }
                        self.directoryChanged()
                    }
                }
            } catch {
                directoryObserver = nil
                os_log("Failed to configure plugin directory observer: %{public}@",
                       log: Log.plugin, type: .error, error.localizedDescription)
            }
        }
    #endif

    /// Whether a change is outside of ignored folders and loaded packages.
    func needsReload(forChangesIn paths: [String]) -> Bool {
        guard !paths.isEmpty, let rootPath = pluginDirectoryURL?.resolvingSymlinksInPath().path else { return true }
        let ignoreRules = PluginIgnoreRules(content: ignoreFileContent)
        let pluginFolders = Set(filePlugins.map { URL(fileURLWithPath: $0.file).resolvingSymlinksInPath().deletingLastPathComponent().path })
        return paths.contains { path in
            let resolvedPath = URL(fileURLWithPath: path).resolvingSymlinksInPath().path
            // Symlinks can lead to plugins below an ignored folder.
            let isUsed = pluginFolders.contains(resolvedPath) || internalLinkedPaths.contains { "\(resolvedPath)/".hasPrefix("\($0)/") }
            if !isUsed, resolvedPath.hasPrefix("\(rootPath)/") {
                var folder = ""
                for component in resolvedPath.dropFirst(rootPath.count + 1).split(separator: "/") {
                    folder += folder.isEmpty ? component : "/\(component)"
                    if ignoreRules.ignores(relativePath: folder, isDirectory: true) { return false }
                }
            }
            return !isWithinLoadedPackages([path])
        }
    }

    /// A packaged plugin may keep its own files inside its bundle. Reloading it
    /// for those writes would run it again, and so never end.
    func isWithinLoadedPackages(_ paths: [String]) -> Bool {
        let packagePaths = plugins.compactMap { ($0 as? PackagedPlugin)?.id }
        guard !paths.isEmpty, !packagePaths.isEmpty else { return false }
        return paths.allSatisfy { path in
            let resolvedPath = URL(fileURLWithPath: path).resolvingSymlinksInPath().path
            return packagePaths.contains { resolvedPath == $0 || resolvedPath.hasPrefix("\($0)/") }
        }
    }

    func directoryChanged() {
        directoryChangeWorkItem?.cancel()

        let workItem = DispatchWorkItem { [weak self] in
            self?.firstPendingDirectoryChange = nil
            self?.loadPlugins()
        }

        directoryChangeWorkItem = workItem
        let firstChange = firstPendingDirectoryChange ?? Date()
        firstPendingDirectoryChange = firstChange
        let remainingDelay = Self.directoryChangeMaximumDelay - Date().timeIntervalSince(firstChange)
        DispatchQueue.main.asyncAfter(deadline: .now() + max(0, min(Self.directoryChangeDebounceInterval, remainingDelay)), execute: workItem)
    }

    /// Loads the plugins once an unavailable plugin folder is back.
    private func watchForMissingPluginDirectory() {
        guard pluginDirectoryURL != nil, !isPluginDirectoryAvailable else {
            missingDirectoryTimer?.invalidate()
            missingDirectoryTimer = nil
            return
        }
        #if !MAC_APP_STORE
            // Observe the folder anew when it is back: it may be on another volume.
            directoryObserver = nil
        #endif
        guard missingDirectoryTimer == nil else { return }
        let timer = Timer(timeInterval: missingDirectoryCheckInterval, repeats: true) { [weak self] timer in
            guard let self else {
                timer.invalidate()
                return
            }
            guard self.isPluginDirectoryAvailable || self.pluginDirectoryURL == nil else { return }
            self.loadPlugins()
        }
        missingDirectoryTimer = timer
        RunLoop.main.add(timer, forMode: .common)
    }

    func showNotification(plugin: Plugin, title: String?, subtitle: String?, body: String?, href: String?, commandParams: String?, silent: Bool = false) {
        let content = Self.notificationContent(plugin: plugin, title: title, subtitle: subtitle, body: body,
                                               href: href, commandParams: commandParams, silent: silent)

        let uuidString = UUID().uuidString
        let request = UNNotificationRequest(identifier: uuidString,
                                            content: content, trigger: nil)

        let notificationCenter = UNUserNotificationCenter.current()
        // A request added before the user answers the first permission prompt is lost.
        notificationCenter.requestAuthorization(options: [.alert, .sound]) { granted, error in
            guard granted else {
                os_log("Notification not shown, permission is missing: %{public}@", log: Log.plugin, type: .info, error?.localizedDescription ?? "denied")
                return
            }
            notificationCenter.add(request)
        }
    }
}

// Report formatting used from any thread, so it is independent of the manager.

private func boolString(_ value: Bool) -> String {
    value ? "yes" : "no"
}

private func stringValue(_ value: String?) -> String {
    guard let value,
          !value.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    else {
        return "none"
    }

    return value
}

private func dateString(_ date: Date?) -> String {
    guard let date else {
        return "never"
    }

    let formatter = ISO8601DateFormatter()
    formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
    return formatter.string(from: date)
}

private func byteCountString(for url: URL) -> String {
    guard let state = pluginFileState(for: url) else {
        return "unknown"
    }

    return ByteCountFormatter.string(fromByteCount: Int64(state.size), countStyle: .file)
}

private func fileExistsDescription(for url: URL) -> String {
    var isDirectory: ObjCBool = false
    let exists = FileManager.default.fileExists(atPath: url.path, isDirectory: &isDirectory)
    guard exists else {
        return "missing"
    }

    return isDirectory.boolValue ? "directory" : "file"
}

private func contentStateDescription(lastState: PluginState, content: String?) -> String {
    if lastState == .Loading {
        return "loading"
    }

    guard let content else {
        return "nil"
    }

    let trimmed = content.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !trimmed.isEmpty else {
        return "empty"
    }

    return "non-empty (\(trimmed.count) chars)"
}

extension PluginManager {
    private static var defaultDiagnosticsDirectoryURL: URL? {
        guard let appName = Bundle.main.infoDictionary?[kCFBundleNameKey as String] as? String,
              let applicationSupportURL = try? FileManager.default.url(for: .applicationSupportDirectory,
                                                                       in: .userDomainMask,
                                                                       appropriateFor: nil,
                                                                       create: true)
        else {
            return nil
        }

        return applicationSupportURL
            .appendingPathComponent(appName)
            .appendingPathComponent("Diagnostics")
    }

    func latestSystemReportURL(createDirectory: Bool = false) -> URL? {
        guard let diagnosticsDirectoryURL else {
            return nil
        }

        if createDirectory {
            do {
                try FileManager.default.createDirectory(at: diagnosticsDirectoryURL, withIntermediateDirectories: true)
            } catch {
                os_log("Failed to create diagnostics directory %{public}@: %{public}@",
                       log: Log.diagnostics, type: .error, diagnosticsDirectoryURL.path, error.localizedDescription)
                return nil
            }
        }

        return diagnosticsDirectoryURL.appendingPathComponent("latest-system-report.txt")
    }

    private func activationPolicyString() -> String {
        switch NSApp.activationPolicy() {
        case .regular:
            return "regular"
        case .accessory:
            return "accessory"
        case .prohibited:
            return "prohibited"
        @unknown default:
            return "unknown"
        }
    }

    private func isSymbolicLink(_ url: URL) -> Bool {
        (try? url.resourceValues(forKeys: [.isSymbolicLinkKey]).isSymbolicLink) ?? false
    }

    func quarantineAttribute(for url: URL) -> String? {
        guard let data = try? url.extendedAttribute(forName: "com.apple.quarantine") else {
            return nil
        }

        let trimmed = String(decoding: data, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? nil : trimmed
    }

    private func errorPreview(_ error: Error?) -> String {
        guard let error else {
            return "none"
        }

        let preview = error.localizedDescription.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !preview.isEmpty else {
            return String(describing: error)
        }

        if preview.count <= 500 {
            return preview
        }

        return String(preview.prefix(500)) + "…"
    }

    func currentSystemReport(reason: String = "manual") -> String {
        onPluginMain { prepareSystemReport(reason: reason) }()
    }

    /// Main-thread state of one plugin, captured for a report built elsewhere.
    private struct PluginReportEntry {
        let name: String
        let id: PluginID
        let type: PluginType
        let enabled: Bool
        let file: String
        let isMenuItemVisible: Bool
        let autosaveName: String?
        let lastState: PluginState
        let lastRefreshReason: PluginRefreshReason
        let lastUpdated: Date?
        let updateInterval: Double
        let content: String?
        let error: String
        let metadataLines: [String]
    }

    private func reportEntry(for plugin: Plugin) -> PluginReportEntry {
        let menuBarItem = menuBarItems[plugin.id]
        let metadata = plugin.metadata
        return PluginReportEntry(
            name: plugin.name,
            id: plugin.id,
            type: plugin.type,
            enabled: plugin.enabled,
            file: plugin.file,
            isMenuItemVisible: menuBarItem?.barItem.isVisible == true,
            autosaveName: menuBarItem?.barItem.autosaveName,
            lastState: plugin.lastState,
            lastRefreshReason: plugin.lastRefreshReason,
            lastUpdated: plugin.lastUpdated,
            updateInterval: plugin.updateInterval,
            content: plugin.content,
            error: errorPreview(plugin.error),
            metadataLines: [
                "  metadata type: \(metadata?.type.rawValue ?? "none")",
                "  metadata alwaysVisible: \(boolString(metadata?.alwaysVisible == true))",
                "  metadata refreshOnOpen: \(boolString(metadata?.refreshOnOpen == true))",
                "  metadata collapseOnClose: \(boolString(metadata?.collapseOnClose == true))",
                "  metadata runInBash: \(boolString(metadata?.shouldRunInBash ?? true))",
                "  metadata persistentWebView: \(boolString(metadata?.persistentWebView == true))",
                "  metadata schedule: \(stringValue(metadata?.schedule))",
                "  metadata variables: \(metadata?.variables.count ?? 0)",
            ]
        )
    }

    /// Captures the state owned by the main thread and returns the rest of the
    /// work, which reads the disk and can run on any thread.
    private func prepareSystemReport(reason: String) -> () -> String {
        dispatchPrecondition(condition: .onQueue(.main))
        let bundleURL = Bundle.main.bundleURL
        let resolvedBundleURL = bundleURL.resolvingSymlinksInPath()
        let pluginDirectoryURL = self.pluginDirectoryURL
        let runningMenuBarManagers = knownMenuBarManagerMatches(in: NSWorkspace.shared.runningApplications.compactMap(\.localizedName))
        let reportPath = latestSystemReportURL()?.path ?? "unavailable"
        let makePluginExecutable = prefs.makePluginExecutable
        let entries = plugins.map(reportEntry(for:)).sorted { $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending }
        let isBarItemVisible = barItem.barItem.isVisible

        let headerLines: [String] = [
            "SwiftBar System Report",
            "Generated: \(dateString(Date()))",
            "Reason: \(reason)",
            "Privacy note: local paths and configuration are included; secret environment values are intentionally omitted.",
            "Latest report path: \(reportPath)",
            "",
            "== App ==",
            "Bundle ID: \(Bundle.main.bundleIdentifier ?? "unknown")",
            "Version: \(Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "unknown") (\(Bundle.main.infoDictionary?["CFBundleVersion"] as? String ?? "unknown"))",
            "macOS: \(ProcessInfo.processInfo.operatingSystemVersionString)",
            "PID: \(ProcessInfo.processInfo.processIdentifier)",
            "User: \(NSUserName())",
            "Time Zone: \(TimeZone.current.identifier)",
            "Activation Policy: \(activationPolicyString())",
            "Bundle Path: \(bundleURL.path)",
            "Resolved Bundle Path: \(resolvedBundleURL.path)",
            "Running Translocated: \(boolString(bundleURL.path.contains("/AppTranslocation/") || resolvedBundleURL.path.contains("/AppTranslocation/")))",
            "Quarantine Attribute: \(stringValue(quarantineAttribute(for: bundleURL)))",
            "Known Menu Bar Managers: \(runningMenuBarManagers.isEmpty ? "none" : runningMenuBarManagers.joined(separator: ", "))",
            "",
            "== Preferences ==",
            "Plugin Directory: \(stringValue(prefs.pluginDirectoryPath))",
            "Resolved Plugin Directory: \(stringValue(pluginDirectoryURL?.path))",
            "Plugin Directory Exists: \(pluginDirectoryURL.map { boolString(FileManager.default.fileExists(atPath: $0.path)) } ?? "no")",
            "Plugin Directory Is Symlink: \(pluginDirectoryURL.map { boolString(isSymbolicLink($0)) } ?? "no")",
            "Detected Login Shell: \(sharedEnv.userLoginShell)",
            "Environment SHELL: \(stringValue(ProcessInfo.processInfo.environment["SHELL"]))",
            "Configured Shell: \(prefs.shell.rawValue)",
            "Configured Terminal: \(prefs.terminal.rawValue)",
            "Make Plugin Executable: \(boolString(prefs.makePluginExecutable))",
            "Hide SwiftBar Icon: \(boolString(prefs.swiftBarIconIsHidden))",
            "Stealth Mode: \(boolString(prefs.stealthMode))",
            "Include Beta Updates: \(boolString(prefs.includeBetaUpdates))",
            "Plugin Debug Mode: \(boolString(prefs.pluginDebugMode))",
            "Debug Logging Enabled: \(boolString(prefs.debugLoggingEnabled))",
            "Disabled Plugins: \(prefs.disabledPlugins.isEmpty ? "none" : prefs.disabledPlugins.joined(separator: ", "))",
            "",
            "== Status Item Persistence ==",
        ]

        return {
            var lines = headerLines
            let ignoreContent = pluginDirectoryURL.flatMap { try? String(contentsOf: $0.appendingPathComponent(".swiftbarignore")) }
            let discoveredPluginCandidates = pluginDirectoryURL.map {
                discoverPluginFiles(in: $0, ignoreRules: PluginIgnoreRules(content: ignoreContent)).files
            } ?? []
            let statusItemEntries = statusItemPersistenceEntries(in: UserDefaults.standard.dictionaryRepresentation())

            if statusItemEntries.isEmpty {
                lines.append("No NSStatusItem persistence keys found.")
            } else {
                lines.append(contentsOf: statusItemEntries.map { "- \($0)" })
            }
            if let controlCenterVisibilityLine = controlCenterVisibilityReportLine() {
                lines.append(controlCenterVisibilityLine)
            }

            lines.append("")
            lines.append("== Plugin Directory Candidates ==")

            if discoveredPluginCandidates.isEmpty {
                lines.append("No plugin candidates discovered.")
            } else {
                for candidate in discoveredPluginCandidates.sorted(by: { $0.path < $1.path }) {
                    let resolvedPath = candidate.resolvingSymlinksInPath().path
                    let status = systemReportCandidateStatus(for: candidate, makePluginExecutable: makePluginExecutable)
                    let executable = candidate.isSwiftBarPackage ? "n/a" : boolString(FileManager.default.isExecutableFile(atPath: candidate.path))
                    lines.append("- \(candidate.path)")
                    lines.append("  resolved: \(resolvedPath)")
                    lines.append("  status: \(status)")
                    lines.append("  exists: \(fileExistsDescription(for: candidate))")
                    lines.append("  executable: \(executable)")
                    lines.append("  size: \(byteCountString(for: candidate))")
                }
            }

            lines.append("")
            lines.append("== Runtime Plugins ==")
            lines.append("Loaded Plugins: \(entries.count)")
            lines.append("Enabled Plugins: \(entries.filter(\.enabled).count)")
            lines.append("Fallback SwiftBar Item Requested Visible: \(boolString(isBarItemVisible))")

            if entries.isEmpty {
                lines.append("No runtime plugins loaded.")
            } else {
                for entry in entries {
                    let pluginFileURL = URL(fileURLWithPath: entry.file)
                    lines.append("- \(entry.name)")
                    lines.append("  id: \(entry.id)")
                    lines.append("  type: \(entry.type.rawValue)")
                    lines.append("  enabled: \(boolString(entry.enabled))")
                    lines.append("  file: \(entry.file)")
                    lines.append("  resolved file: \(pluginFileURL.resolvingSymlinksInPath().path)")
                    lines.append("  file exists: \(fileExistsDescription(for: pluginFileURL))")
                    lines.append("  menu item requested visible: \(boolString(entry.isMenuItemVisible))")
                    lines.append("  autosave name: \(stringValue(entry.autosaveName))")
                    lines.append("  last state: \(String(describing: entry.lastState))")
                    lines.append("  last refresh reason: \(entry.lastRefreshReason.rawValue)")
                    lines.append("  last updated: \(dateString(entry.lastUpdated))")
                    lines.append("  update interval: \(entry.updateInterval)")
                    lines.append("  content state: \(contentStateDescription(lastState: entry.lastState, content: entry.content))")
                    lines.append("  error: \(entry.error)")
                    lines.append(contentsOf: entry.metadataLines)
                }
            }

            if let ignoreContent, !ignoreContent.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                lines.append("")
                lines.append("== .swiftbarignore ==")
                lines.append(ignoreContent)
            }

            return lines.joined(separator: "\n")
        }
    }

    /// Rebuilds the saved report soon, once for a burst of events. The disk work
    /// stays off the main thread.
    func scheduleSystemReport(reason: String) {
        guard Thread.isMainThread else {
            DispatchQueue.main.async { [weak self] in
                self?.scheduleSystemReport(reason: reason)
            }
            return
        }

        let isScheduled = pendingSystemReportReason != nil
        pendingSystemReportReason = reason
        guard !isScheduled else { return }
        DispatchQueue.main.asyncAfter(deadline: .now() + systemReportDelay) { [weak self] in
            // An explicit request may have saved a newer report in the meantime.
            guard let self, let reason = self.pendingSystemReportReason else { return }
            self.pendingSystemReportReason = nil
            let buildReport = self.prepareSystemReport(reason: reason)
            let reportURL = self.latestSystemReportURL(createDirectory: true)
            // Captures no manager: its status items must be released on main.
            self.systemReportQueue.async {
                Self.writeSystemReport(buildReport(), to: reportURL)
            }
        }
    }

    /// Builds and saves the report before returning. Only for an explicit user
    /// request; everything else uses `scheduleSystemReport`.
    @discardableResult
    func persistLatestSystemReport(reason: String = "manual") -> URL? {
        let buildReport: () -> String = onPluginMain {
            pendingSystemReportReason = nil
            return prepareSystemReport(reason: reason)
        }
        let reportURL = latestSystemReportURL(createDirectory: true)
        return systemReportQueue.sync { Self.writeSystemReport(buildReport(), to: reportURL) }
    }

    @discardableResult
    private static func writeSystemReport(_ report: String, to reportURL: URL?) -> URL? {
        guard let reportURL else {
            return nil
        }

        do {
            try report.write(to: reportURL, atomically: true, encoding: .utf8)
            os_log("Persisted system report to %{public}@", log: Log.diagnostics, type: .info, reportURL.path)
            return reportURL
        } catch {
            os_log("Failed to persist system report to %{public}@: %{public}@",
                   log: Log.diagnostics, type: .error, reportURL.path, error.localizedDescription)
            return nil
        }
    }

    @discardableResult
    func copyLatestSystemReportToPasteboard() -> String? {
        if !Thread.isMainThread {
            return DispatchQueue.main.sync {
                copyLatestSystemReportToPasteboard()
            }
        }

        let report = currentSystemReport(reason: "manual-copy")
        let pasteboard = NSPasteboard.general
        pasteboard.clearContents()
        let success = pasteboard.setString(report, forType: .string)
        _ = persistLatestSystemReport(reason: "manual-copy")
        os_log("Copied system report to pasteboard (success=%{public}@)", log: Log.diagnostics, type: .info, boolString(success))
        return success ? report : nil
    }

    func openLatestSystemReport() {
        if !Thread.isMainThread {
            DispatchQueue.main.async { [weak self] in
                self?.openLatestSystemReport()
            }
            return
        }

        guard let reportURL = persistLatestSystemReport(reason: "manual-open") else {
            return
        }

        NSWorkspace.shared.open(reportURL)
    }

    static func notificationContent(plugin: Plugin, title: String?, subtitle: String?, body: String?, href: String?, commandParams: String?, silent: Bool) -> UNMutableNotificationContent {
        let content = UNMutableNotificationContent()
        content.title = title ?? ""
        content.subtitle = subtitle ?? ""
        content.body = body ?? ""
        content.sound = silent ? nil : .default
        content.threadIdentifier = plugin.id

        content.userInfo[SystemNotificationName.pluginID] = plugin.id

        if let href, let url = linkTargetURL(href) {
            content.userInfo[SystemNotificationName.url] = url.absoluteString
        }

        if let commandParams {
            content.userInfo[SystemNotificationName.command] = commandParams
        }
        return content
    }
}
