import AppKit
import Combine
import Foundation
import os
import ScriptingBridge

public struct RunShortcutError: Swift.Error {
    public enum FailReason {
        case NoPermissions
        case ShortcutNotFound
        case NoShortcutOutput
        case CantParseShortcutOutput
    }

    public let errorReason: FailReason
    public var message: String
}

@objc protocol ShortcutsEvents {
    @objc optional var shortcuts: SBElementArray { get }
}

@objc protocol Shortcut {
    @objc optional var name: String { get }
    @objc optional func run(withInput: Any?) -> Any?
}

extension SBApplication: ShortcutsEvents {}
extension SBObject: Shortcut {}

public class ShortcutsManager: ObservableObject {
    static let shared = ShortcutsManager()
    let shortcutsURL: URL
    var shellURL = URL(fileURLWithPath: "/bin/zsh")
    var prefs = PreferencesStore.shared
    var cancellable: AnyCancellable?
    /// Listing can take seconds. Serial, so that the latest request also delivers last.
    private let listQueue = DispatchQueue(label: "com.ameba.SwiftBar.ShortcutsManager.list", qos: .userInitiated)

    @Published public var shortcuts: [String] = []
    @Published public var folders: [String] = []

    lazy var shortcutInputPath: URL = {
        let directory = NSTemporaryDirectory()
        return NSURL.fileURL(withPathComponents: [directory, "shortcutInput"])!
    }()

    public init(shortcutsURL: URL = URL(fileURLWithPath: "/usr/bin/shortcuts")) {
        self.shortcutsURL = shortcutsURL
        if #available(macOS 12, *) {
            getShortcutsFolders()
            // Delivers the current folder right away, and every later selection.
            cancellable = prefs.$shortcutsFolder.receive(on: RunLoop.main).sink { [weak self] folder in
                self?.getShortcuts(folder: folder)
            }
        }
    }

    public func getShortcuts(folder: String? = nil) {
        list(["-f", folder ?? prefs.shortcutsFolder]) { [weak self] in self?.shortcuts = $0 }
    }

    public func getShortcutsFolders() {
        list(["--folders"]) { [weak self] in self?.folders = $0 }
    }

    /// Runs `shortcuts list` in the background and hands the sorted lines over on the main queue.
    private func list(_ arguments: [String], completion: @escaping ([String]) -> Void) {
        listQueue.async { [shortcutsURL] in
            let task = Process()
            task.executableURL = shortcutsURL
            task.arguments = ["list"] + arguments
            let pipe = Pipe()
            task.standardOutput = pipe
            do {
                try task.run()
            } catch {
                os_log("Failed to list shortcuts: %{public}@", log: Log.plugin, type: .error, error.localizedDescription)
                return
            }
            // Read before waiting: a list larger than the pipe would block the task forever.
            let data = pipe.fileHandleForReading.readDataToEndOfFile()
            task.waitUntilExit()
            let lines = String(decoding: data, as: UTF8.self).components(separatedBy: .newlines).sorted()
            DispatchQueue.main.async { completion(lines) }
        }
    }

    public func runShortcut(shortcut: String, input: Any? = nil) throws -> String {
        guard let app: ShortcutsEvents? = SBApplication(bundleIdentifier: "com.apple.shortcuts.events") else {
            throw RunShortcutError(errorReason: .NoPermissions, message: "Can't access Shortcuts.app, please verify the permissions")
        }
        guard let shortcut = app?.shortcuts?.object(withName: shortcut) as? Shortcut else {
            throw RunShortcutError(errorReason: .ShortcutNotFound, message: "Can't find shortcut named \(shortcut).")
        }

        let res = shortcut.run?(withInput: input)
        guard let res else {
            throw RunShortcutError(errorReason: .NoShortcutOutput, message: "Shortcut \(shortcut) didn't produced output.")
        }
        guard let out = (res as? [String])?.first else {
            throw RunShortcutError(errorReason: .CantParseShortcutOutput, message: "Shortcut \(shortcut) produced unparsable result - \(res)")
        }

        return out
    }

    public func viewCurrentShortcut(shortcut: String) {
        var components = URLComponents()
        components.scheme = "shortcuts"
        components.host = "open-shortcut"
        components.queryItems = [
            URLQueryItem(name: "name", value: shortcut),
        ]
        if let url = components.url {
            NSWorkspace.shared.open(url)
        }
    }

    public func createShortcut() {
        NSWorkspace.shared.open(URL(string: "shortcuts://create-shortcut")!)
    }

    public func refresh() {
        getShortcutsFolders()
        getShortcuts()
    }
}
