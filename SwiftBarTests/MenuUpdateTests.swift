import Cocoa
import SwiftUI
import Testing

@testable import SwiftBar

@MainActor
private func makeMenuBarItem(type: PluginType = .Executable, metadata: PluginMetadata? = nil, menu: NSMenu = NSMenu(title: "")) -> (item: MenubarItem, plugin: TestPlugin) {
    let plugin = TestPlugin(id: "menu-update-\(UUID().uuidString)", file: "/tmp/menu-update.5s.sh", type: type, content: nil, lastState: .Success)
    plugin.metadata = metadata
    let item = MenubarItem(title: "Test", statusBarMenu: menu)
    item.plugin = plugin
    item.statusBarMenu.delegate = item
    return (item, plugin)
}

@MainActor
private func pluginRows(_ item: MenubarItem) -> [String] {
    item.statusBarMenu.items.prefix(item.pluginItemCount).map(rowTitle)
}

private func rowTitle(_ item: NSMenuItem) -> String {
    item.isSeparatorItem ? "---" : (item.representedObject as? MenuLineParameters)?.title.trimmingCharacters(in: .whitespaces) ?? item.title
}

@MainActor
private func row(_ title: String, in item: MenubarItem) throws -> NSMenuItem {
    try #require(item.statusBarMenu.items.first { rowTitle($0) == title })
}

private func textColor(_ title: NSAttributedString?) -> NSColor? {
    guard let title, title.length > 0 else { return nil }
    return title.attribute(.foregroundColor, at: title.length - 1, effectiveRange: nil) as? NSColor
}

@MainActor
struct MenuRecoveryTests {
    @Test(arguments: ["Title\n---\nBody", "Changed\n---\nOther\nRows"])
    func recoversFromAFailedRun(recovered: String) {
        let (item, plugin) = makeMenuBarItem()
        item._updateMenu(content: "Title\n---\nBody")
        plugin.lastState = .Failed
        item._updateMenu(content: nil)
        #expect(item.titleLines == ["􀇾"])
        #expect(item.pluginItemCount == 0)
        #expect(item.currentMenuTree.isEmpty)

        plugin.lastState = .Success
        item._updateMenu(content: recovered)
        let lines = recovered.components(separatedBy: "\n")
        #expect(item.barItem.button?.attributedTitle.string == lines[0])
        #expect(pluginRows(item) == ["---"] + lines.dropFirst())
        #expect(item.statusBarMenu.items.filter { $0 === item.swiftBarItem }.count == 1)
    }

    @Test(arguments: [false, true])
    func alwaysVisibleItemRecoversFromEmptyOutput(failsFirst: Bool) {
        let (item, plugin) = makeMenuBarItem(metadata: PluginMetadata(alwaysVisible: true))
        item._updateMenu(content: "Title\n---\nBody")
        if failsFirst {
            plugin.lastState = .Failed
            item._updateMenu(content: nil)
            plugin.lastState = .Success
        }
        item._updateMenu(content: "")
        #expect(item.barItem.isVisible)
        #expect(item.pluginItemCount == 0)
        #expect(item.barItem.button?.attributedTitle.string == (failsFirst ? plugin.name : "Title"))

        item._updateMenu(content: "Title\n---\nBody")
        #expect(item.barItem.button?.attributedTitle.string == "Title")
        #expect(pluginRows(item) == ["---", "---", "Body"])
    }
}

@MainActor
struct AlwaysVisibleTitleTests {
    @Test func emptyFirstOutputShowsThePluginName() async throws {
        let plugin = TestPlugin(id: "always-visible-\(UUID().uuidString)", file: "/tmp/always-visible.5s.sh", name: "Always Visible",
                                content: "...")
        plugin.metadata = PluginMetadata(alwaysVisible: true)
        let item = MenubarItem(title: "Test", plugin: plugin)
        try await waitForPluginCondition { item.titleLines == ["..."] }
        plugin.lastState = .Success
        plugin.content = ""
        plugin.contentUpdatePublisher.send("")
        try await waitForPluginCondition { item.titleLines != ["..."] }
        #expect(item.barItem.button?.attributedTitle.string == "Always Visible")
        #expect(item.barItem.isVisible)
        item._updateMenu(content: "Title")
        item._updateMenu(content: "")
        #expect(item.barItem.button?.attributedTitle.string == "Title")
    }
}

@MainActor
struct MenuHeaderTests {
    @Test func changedHeaderPatchesOnlyVisibleRows() {
        let (item, _) = makeMenuBarItem()
        item._updateMenu(content: "Hidden | dropdown=false\nShown\n---\nBody")
        #expect(pluginRows(item) == ["Shown", "---", "---", "Body"])
        item._updateMenu(content: "Hidden 2 | dropdown=false\nShown 2\n---\nBody")
        #expect(pluginRows(item) == ["Shown 2", "---", "---", "Body"])
        item._updateMenu(content: "Hidden 2\nShown 2 | dropdown=false\n---\nBody")
        #expect(pluginRows(item) == ["Hidden 2", "---", "---", "Body"])
        item._updateMenu(content: "Hidden 2\nShown 2\n---\nBody")
        #expect(pluginRows(item) == ["Hidden 2", "Shown 2", "---", "---", "Body"])
    }

    @Test(arguments: ["", "\n---\nBody "])
    func updatesKeepTheTitleCycleRunning(body: String) throws {
        let (item, _) = makeMenuBarItem()
        var update = 0
        func content(_ titles: String) -> String {
            update += 1
            return titles + (body.isEmpty ? "" : body + String(update))
        }
        func title() -> String? { item.barItem.button?.attributedTitle.string }

        item._updateMenu(content: content("One\nTwo\nThree"))
        let timer = try #require(item.titleCycleCancellable)
        #expect(title() == "One")
        item.cycleThroughTitles()
        #expect(title() == "Two")

        item._updateMenu(content: content("One\nTwo\nThree"))
        #expect(title() == "Two")
        item._updateMenu(content: content("Uno\nDos\nTres"))
        #expect(title() == "Dos")
        #expect(item.titleCycleCancellable === timer)
        item.cycleThroughTitles()
        #expect(title() == "Tres")
        item.cycleThroughTitles()
        #expect(title() == "Uno")

        item._updateMenu(content: content("Single"))
        #expect(item.titleCycleCancellable == nil)
        #expect(title() == "Single")
    }

    @Test func publishedContentKeepsTheTitleCycleRunning() async throws {
        let (item, plugin) = makeMenuBarItem()
        plugin.content = "One\nTwo\n---\nBody"
        item.replacePlugin(plugin)
        try await waitForPluginCondition { item.titleCycleCancellable != nil }
        let timer = item.titleCycleCancellable
        item.cycleThroughTitles()
        plugin.content = "One\nTwo\n---\nUpdated"
        plugin.contentUpdatePublisher.send(plugin.content)
        try await waitForPluginCondition { pluginRows(item).last == "Updated" }
        #expect(item.titleCycleCancellable === timer)
        #expect(item.barItem.button?.attributedTitle.string == "Two")
    }

    @Test func manualRefreshDoesNotDimEphemeralPlugins() {
        let prefs = delegate.prefs
        let original = prefs.dimOnManualRefresh
        defer { prefs.dimOnManualRefresh = original }
        prefs.dimOnManualRefresh = true
        let (ephemeral, _) = makeMenuBarItem(type: .Ephemeral)
        ephemeral.dimOnManualRefresh()
        #expect(ephemeral.barItem.button?.appearsDisabled == false)
        let (executable, _) = makeMenuBarItem()
        executable.dimOnManualRefresh()
        #expect(executable.barItem.button?.appearsDisabled == true)
    }

    @Test func hotKeysFollowTheVisibleContent() throws {
        let (item, _) = makeMenuBarItem()
        let shortcut = "shortcut=cmd+ctrl+option+shift+f17"
        item._updateMenu(content: "Title\n---\nBody | refresh=true \(shortcut)")
        let original = try #require(item.hotKeys.first)
        item._updateMenu(content: "Title\n---\nBody 2 | refresh=true \(shortcut)")
        #expect(item.hotKeys.first === original)
        item._updateMenu(content: "Title\nSecond\n---\nBody 2 | refresh=true \(shortcut)")
        #expect(item.hotKeys.first === original)
        item._updateMenu(content: "Title\nSecond\n---\nBody 2 | refresh=true shortcut=cmd+ctrl+option+shift+f16")
        #expect(item.hotKeys.count == 1)
        #expect(item.hotKeys.first !== original)
        item._updateMenu(content: "")
        #expect(!item.barItem.isVisible)
        #expect(item.hotKeys.isEmpty)
    }
}

@MainActor
struct MenuAppearanceTests {
    /// Runs without suspension on the main actor, so no other menu test sees the change.
    private func withTheme(dark: Bool, _ body: () throws -> Void) rethrows {
        let key = "AppleInterfaceStyle"
        let defaults = UserDefaults.standard
        let original = defaults.persistentDomain(forName: Bundle.main.bundleIdentifier ?? "")?[key]
        // A value that is not a string shadows the system setting and reads as light.
        defaults.set(dark ? "Dark" : [String](), forKey: key)
        defer { original.map { defaults.set($0, forKey: key) } ?? defaults.removeObject(forKey: key) }
        try body()
    }

    @Test(arguments: [false, true])
    func themeChangeRendersPairsAgainWithoutTouchingWebContent(persistent: Bool) throws {
        let (item, _) = makeMenuBarItem(metadata: PluginMetadata(persistentWebView: persistent))
        let red = NSColor.webColor(from: "red"), blue = NSColor.webColor(from: "blue")
        try withTheme(dark: false) {
            #expect(!AppShared.isDarkTheme)
            item._updateMenu(content: """
            Title | color=red,blue
            ---
            Row | color=red,blue
            Fold | fold=true color=red,blue
            --Child | color=red,blue
            Parent
            --Nested | color=red,blue
            Image | sfimage=star,moon
            """)
            item.showWebPopover(url: try #require(URL(string: "about:blank")), widht: 300, height: 200, zoom: 1)
        }
        defer { item.webPopover.close() }
        let page = try #require(item.webPopover.contentViewController)
        let items = item.statusBarMenu.items
        let nested = try #require(try row("Parent", in: item).submenu?.items.first)
        #expect(textColor(try row("Row", in: item).attributedTitle) == red)
        #expect(textColor(nested.attributedTitle) == red)

        func menuImage() throws -> Data? {
            let row = try row("Image", in: item)
            let cell = (row.attributedTitle?.attribute(.attachment, at: 0, effectiveRange: nil) as? NSTextAttachment)?.attachmentCell as? NSCell
            return (row.image ?? cell?.image)?.tiffRepresentation
        }
        let lightImage = try menuImage()

        try withTheme(dark: true) {
            item.updateAppearance()
            #expect(textColor(item.barItem.button?.attributedTitle) == blue)
            #expect(textColor(try row("Row", in: item).attributedTitle) == blue)
            #expect(textColor(try row("Child", in: item).attributedTitle) == blue)
            #expect(textColor(nested.attributedTitle) == blue)
            let foldView = try #require(try row("Fold", in: item).view)
            let label = try #require(foldView.subviews.compactMap { $0 as? NSTextField }.first)
            #expect(textColor(label.attributedStringValue) == blue)
            #expect(try menuImage() != lightImage)
        }
        #expect(item.statusBarMenu.items == items)
        #expect(item.webPopover.contentViewController === page)
    }
}

@MainActor
struct FoldStateTests {
    @Test func expandingRevealsOnlyDirectChildren() throws {
        let (item, _) = makeMenuBarItem()
        item._updateMenu(content: "Title\n---\nOuter | fold=true\n--Inner | fold=true\n----Deep\n--Child")
        let outer = try row("Outer", in: item), inner = try row("Inner", in: item), deep = try row("Deep", in: item)
        item.toggleFoldItem(outer)
        #expect(!inner.isHidden)
        #expect(!(try row("Child", in: item).isHidden))
        #expect(deep.isHidden)
        item.toggleFoldItem(inner)
        #expect(!deep.isHidden)
    }

    @Test func expandingRevealsChildrenOfFoldsThatAreExpanded() throws {
        let (item, _) = makeMenuBarItem()
        // The title keys of expanded folds survive a rebuild, so a nested fold
        // can be expanded inside one that is not.
        item._updateMenu(content: "Title\n---\nInner | fold=true\n--Deep")
        item.toggleFoldItem(try row("Inner", in: item))
        item._updateMenu(content: "Title\nSecond\n---\nOuter | fold=true\n--Inner | fold=true\n----Deep")
        let deep = try row("Deep", in: item)
        #expect(deep.isHidden)
        item.toggleFoldItem(try row("Outer", in: item))
        #expect(!deep.isHidden)
    }

    @Test func removedFoldItemsAreReleased() throws {
        let (item, _) = makeMenuBarItem()
        weak var fold: NSMenuItem?
        try autoreleasepool {
            item._updateMenu(content: "Title\n---\nFold | fold=true\n--Child\nRow")
            fold = try row("Fold", in: item)
            #expect(fold?.view is FoldableMenuItemView)
            item._updateMenu(content: "Title\n---\nRow")
        }
        #expect(fold == nil)
        #expect(pluginRows(item) == ["---", "---", "Row"])
    }

    @Test func discardedSubmenusLeaveNoFoldStateBehind() throws {
        let (item, _) = makeMenuBarItem()
        for _ in 0 ..< 50 {
            try autoreleasepool {
                item._updateMenu(content: "Title\n---\nParent\n--Fold | fold=true\n----Child")
                let submenu = try #require(try row("Parent", in: item).submenu)
                #expect(submenu.items.last?.isHidden == true)
                item.toggleFoldItem(try #require(submenu.items.first))
                item._updateMenu(content: "Title\n---\nParent")
                // Items created at the addresses of released ones start out collapsed.
                item._updateMenu(content: "Title\n---\nParent\nOther | fold=true\n--A\n--B")
                #expect(try row("A", in: item).isHidden)
                #expect(pluginRows(item) == ["---", "---", "Parent", "Other", "A", "B"])
            }
        }
    }

    @Test func hidingTheSwiftBarIconAppliesToOpenMenusAtOnce() throws {
        let (item, plugin) = makeMenuBarItem()
        let prefs = PreferencesStore.shared
        let manager = try #require(delegate.pluginManager)
        let wasHidden = prefs.swiftBarIconIsHidden
        manager.menuBarItems[plugin.id] = item
        defer {
            manager.menuBarItems[plugin.id] = nil
            prefs.swiftBarIconIsHidden = wasHidden
        }
        plugin.content = "Title\n---\nRow"
        prefs.swiftBarIconIsHidden = false
        item._updateMenu(content: plugin.content)
        #expect(item.swiftBarItem.image != nil)
        prefs.swiftBarIconIsHidden = true
        #expect(item.swiftBarItem.image == nil)
    }

    @Test func rowsNestedRightAfterASeparatorStayVisible() throws {
        let (item, _) = makeMenuBarItem()
        item._updateMenu(content: "Title\n---\n--Orphan\nParent\n--A\n---\n--B\nLast")
        #expect(pluginRows(item) == ["---", "---", "Orphan", "Parent", "---", "Last"])
        #expect(try row("Parent", in: item).submenu?.items.map(rowTitle) == ["A", "B"])
        let nested = MenuItemNode.buildMenuTree(from: ["Parent", "--A", "-----", "----Deep", "--B"])
        #expect(nested[0].children.map(\.workingLine) == ["A", "---", "B"])
        #expect(nested[0].children[0].children.map(\.workingLine) == ["Deep"])
    }
}

@MainActor
struct MenuPopoverTests {
    private func page(of item: MenubarItem) -> URL? {
        (item.webPopover.contentViewController as? NSHostingController<WebPanelView>)?.rootView.request.url
    }

    /// A popover opens only once the status item has a place in the menu bar.
    private func waitForPlacement(of item: MenubarItem) async throws {
        try await waitForPluginCondition { (item.barItem.button?.window?.frame.height ?? 0) > 0 }
    }

    @Test(arguments: [nil, false, true] as [Bool?])
    func showsTheRequestedPage(persistent: Bool?) throws {
        let (item, _) = makeMenuBarItem(metadata: persistent.map { PluginMetadata(persistentWebView: $0) })
        defer { item.webPopover.close() }
        let first = try #require(URL(string: "about:blank#1")), second = try #require(URL(string: "about:blank#2"))
        item.showWebPopover(url: first, widht: 300, height: 200, zoom: 1)
        #expect(page(of: item) == first)
        let controller = item.webPopover.contentViewController
        item.showWebPopover(url: first, widht: 300, height: 200, zoom: 1)
        #expect((item.webPopover.contentViewController === controller) == (persistent == true))
        item.showWebPopover(url: second, widht: 300, height: 200, zoom: 1)
        #expect(page(of: item) == second)
    }

    @Test(arguments: [false, true])
    func rebuildKeepsAShownPage(persistent: Bool) async throws {
        let (item, _) = makeMenuBarItem(metadata: PluginMetadata(persistentWebView: persistent))
        defer { item.webPopover.close() }
        item._updateMenu(content: "Title")
        try await waitForPlacement(of: item)
        item.showWebPopover(url: try #require(URL(string: "about:blank")), widht: 300, height: 200, zoom: 1)
        let controller = try #require(item.webPopover.contentViewController)
        try #require(item.webPopover.isShown)
        item._updateMenu(content: "Title 2")
        #expect(item.webPopover.contentViewController === controller)
    }

    @Test(arguments: [false, true])
    func closedPageSurvivesARebuildOnlyWhenPersistent(persistent: Bool) async throws {
        let (item, _) = makeMenuBarItem(metadata: PluginMetadata(persistentWebView: persistent))
        item._updateMenu(content: "Title")
        try await waitForPlacement(of: item)
        item.webPopover.animates = false
        item.showWebPopover(url: try #require(URL(string: "about:blank")), widht: 300, height: 200, zoom: 1)
        try #require(item.webPopover.isShown)
        item.webPopover.close()
        try await waitForPluginCondition { !item.webPopover.isShown && item.popoverDismissMonitor == nil }
        item._updateMenu(content: "Title 2")
        #expect((item.webPopover.contentViewController != nil) == persistent)
    }

    @Test func closingByAnyRouteStopsTheEventMonitor() async throws {
        let (item, _) = makeMenuBarItem()
        item._updateMenu(content: "Title")
        try await waitForPlacement(of: item)
        item.webPopover.animates = false
        item.showWebPopover(url: try #require(URL(string: "about:blank")), widht: 300, height: 200, zoom: 1)
        try #require(item.webPopover.isShown)
        #expect(item.popoverDismissMonitor != nil)
        // Escape ends in the same close call without going through the monitor.
        item.webPopover.close()
        try await waitForPluginCondition { item.popoverDismissMonitor == nil }
    }

    @Test func eventMonitorIsReplacedAndDoesNotRetainTheItem() {
        weak var released: MenubarItem?
        weak var firstMonitor: AnyObject?
        autoreleasepool {
            let (item, _) = makeMenuBarItem()
            released = item
            autoreleasepool {
                item.startPopupMonitor()
                firstMonitor = item.popoverDismissMonitor as AnyObject?
                #expect(firstMonitor != nil)
            }
            autoreleasepool { item.startPopupMonitor() }
            #expect(firstMonitor == nil)
            #expect(item.popoverDismissMonitor != nil)
        }
        #expect(released == nil)
    }
}

/// Counts the items a menu hands out, the work that index lookups repeat.
private final class LookupCountingMenu: NSMenu {
    var lookupCount = 0

    override var items: [NSMenuItem] {
        get {
            let items = super.items
            lookupCount += items.count
            return items
        }
        set { super.items = newValue }
    }

    override func item(at index: Int) -> NSMenuItem? {
        lookupCount += 1
        return super.item(at: index)
    }
}

@MainActor
struct MenuUpdatePerformanceTests {
    private func content(_ version: Int, rows: Int = 1000) -> String {
        "Title\n---\n" + (0 ..< rows).map { "Row\($0): \(version)" }.joined(separator: "\n")
    }

    @Test func changedRowsAreLocatedInLinearTime() {
        let menu = LookupCountingMenu(title: "")
        let (item, _) = makeMenuBarItem(menu: menu)
        item._updateMenu(content: content(1))
        menu.lookupCount = 0
        item._updateMenu(content: content(2))
        // A few passes over 1,000 rows; searching from the top for every row takes 500 or more.
        #expect(menu.lookupCount > 0)
        #expect(menu.lookupCount < 20 * 1000)
        #expect(pluginRows(item) == ["---", "---"] + (0 ..< 1000).map { "Row\($0): 2" })
    }

    @Test func foldsKeepLaterRowsAlignedAcrossMixedChanges() {
        let (item, _) = makeMenuBarItem()
        item._updateMenu(content: "Title\n---\nGone: 1\nFold: 1 | fold=true\n--A\n--Inner | fold=true\n----Deep\nMid: 1\nDrop: 1 | fold=true\n--X\nTail: 1")
        item._updateMenu(content: "Title\n---\nFold: 2 | fold=true\n--A\n--Inner | fold=true\n----Deep\n--B\nNew: 1 | fold=true\n--Y\nMid: 2\nTail: 2")
        #expect(pluginRows(item) == ["---", "---", "Fold: 2", "A", "Inner", "Deep", "B", "New: 1", "Y", "Mid: 2", "Tail: 2"])
        #expect(item.statusBarMenu.items[item.pluginItemCount].isSeparatorItem)
    }

    @Test func unchangedLargeRowsAreNotParsedAgain() {
        let image = String(repeating: "iVBORw0K", count: 20000)
        let lines = ["---"] + (0 ..< 200).map { "Row\($0) | tooltip=\(image)" }
        let tree = MenuItemNode.buildMenuTree(from: lines)
        let copies = lines.map { String(decoding: Array($0.utf8), as: UTF8.self) }
        let updated = MenuItemNode.buildMenuTree(from: copies, reusing: tree)
        #expect(updated == tree)
        #expect(updated.map(\.params) == tree.map(\.params))
        // Reused parameters share the storage of the previous parse.
        func address(_ node: MenuItemNode) -> UnsafeRawPointer? {
            var value = node.params.params["tooltip"] ?? ""
            return value.withUTF8 { UnsafeRawPointer($0.baseAddress) }
        }
        #expect(updated.dropFirst().map(address) == tree.dropFirst().map(address))
    }

    @Test func parsedValuesFollowChangedLines() {
        let tree = MenuItemNode.buildMenuTree(from: ["A | color=red", "--B"])
        let updated = MenuItemNode.buildMenuTree(from: ["A | color=blue", "B", "--B"], reusing: tree)
        #expect(updated.map { $0.params.params["color"] } == ["blue", nil])
        #expect(updated[1].level == 0)
        #expect(updated[1].children.map(\.level) == [1])
        #expect(updated != tree)
    }
}
