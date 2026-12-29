import Cocoa

class AppMenu: NSMenu {
    private lazy var applicationName = ProcessInfo.processInfo.processName
    let preferencesItem = NSMenuItem(title: Localizable.MenuBar.Preferences.localized, action: #selector(openPreferences), keyEquivalent: ",")
    let sendFeedbackItem = NSMenuItem(title: Localizable.MenuBar.SendFeedback.localized, action: #selector(sendFeedback), keyEquivalent: "")
    let aboutSwiftbarItem = NSMenuItem(title: Localizable.MenuBar.AboutSwiftBar.localized, action: #selector(aboutSwiftBar), keyEquivalent: "")
    let quitItem = NSMenuItem(title: Localizable.App.Quit.localized, action: #selector(quit), keyEquivalent: "q")
    let windowMenu = NSMenu(title: Localizable.MainMenu.Window.localized)
    override init(title: String) {
        super.init(title: title)
        let menuItemOne = NSMenuItem()
        menuItemOne.submenu = NSMenu(title: "menuItemOne")
        // The items below have no target: AppKit sends them to the focused view, the window or the app.
        let hideOthersItem = NSMenuItem(title: Localizable.MainMenu.HideOthers.localized, action: #selector(NSApplication.hideOtherApplications(_:)), keyEquivalent: "h")
        hideOthersItem.keyEquivalentModifierMask = [.command, .option]
        menuItemOne.submenu?.items = [
            aboutSwiftbarItem, NSMenuItem.separator(), sendFeedbackItem, preferencesItem, NSMenuItem.separator(),
            NSMenuItem(title: Localizable.MainMenu.Hide.localized, action: #selector(NSApplication.hide(_:)), keyEquivalent: "h"),
            hideOthersItem,
            NSMenuItem(title: Localizable.MainMenu.ShowAll.localized, action: #selector(NSApplication.unhideAllApplications(_:)), keyEquivalent: ""),
            NSMenuItem.separator(), quitItem,
        ]
        for item in [aboutSwiftbarItem, preferencesItem, sendFeedbackItem, quitItem] {
            item.target = self
        }
        items = [menuItemOne, editMenuItem(), windowMenuItem()]
    }

    private func editMenuItem() -> NSMenuItem {
        let redoItem = NSMenuItem(title: Localizable.MainMenu.Redo.localized, action: Selector(("redo:")), keyEquivalent: "z")
        redoItem.keyEquivalentModifierMask = [.command, .shift]
        let menu = NSMenu(title: Localizable.MainMenu.Edit.localized)
        menu.items = [
            NSMenuItem(title: Localizable.MainMenu.Undo.localized, action: Selector(("undo:")), keyEquivalent: "z"),
            redoItem,
            NSMenuItem.separator(),
            NSMenuItem(title: Localizable.MainMenu.Cut.localized, action: #selector(NSText.cut(_:)), keyEquivalent: "x"),
            NSMenuItem(title: Localizable.MainMenu.Copy.localized, action: #selector(NSText.copy(_:)), keyEquivalent: "c"),
            NSMenuItem(title: Localizable.MainMenu.Paste.localized, action: #selector(NSText.paste(_:)), keyEquivalent: "v"),
            NSMenuItem(title: Localizable.MainMenu.SelectAll.localized, action: #selector(NSText.selectAll(_:)), keyEquivalent: "a"),
        ]
        return menuItem(with: menu)
    }

    private func windowMenuItem() -> NSMenuItem {
        windowMenu.items = [
            NSMenuItem(title: Localizable.MainMenu.Minimize.localized, action: #selector(NSWindow.performMiniaturize(_:)), keyEquivalent: "m"),
            NSMenuItem(title: Localizable.MainMenu.Zoom.localized, action: #selector(NSWindow.performZoom(_:)), keyEquivalent: ""),
            NSMenuItem(title: Localizable.MainMenu.Close.localized, action: #selector(NSWindow.performClose(_:)), keyEquivalent: "w"),
            NSMenuItem.separator(),
            NSMenuItem(title: Localizable.MainMenu.BringAllToFront.localized, action: #selector(NSApplication.arrangeInFront(_:)), keyEquivalent: ""),
        ]
        return menuItem(with: windowMenu)
    }

    private func menuItem(with submenu: NSMenu) -> NSMenuItem {
        let item = NSMenuItem(title: submenu.title, action: nil, keyEquivalent: "")
        item.submenu = submenu
        return item
    }

    required init(coder: NSCoder) {
        super.init(coder: coder)
    }

    @objc func openPreferences() {
        AppShared.openPreferences()
    }

    @objc func sendFeedback() {
        NSWorkspace.shared.open(URL(string: "https://github.com/swiftbar/SwiftBar/issues")!)
    }

    @objc func aboutSwiftBar() {
        AppShared.showAbout()
    }

    @objc func quit() {
        // Ensure the app is in regular activation policy before quitting
        // This fixes an issue where CMD+Q would hide the dock instead of quitting
        NSApp.setActivationPolicy(.regular)
        NSApp.terminate(self)
    }
}
