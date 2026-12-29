import Foundation

/// Represents a single parsed item from plugin output, organized into a tree
/// that mirrors the NSMenu hierarchy. Children correspond to submenu items.
struct MenuItemNode: Equatable {
    let line: String
    let level: Int
    let isSeparator: Bool
    let workingLine: String
    /// Parameters parsed from `workingLine`. They can carry large base64
    /// images, so they are parsed once and reused for unchanged lines.
    let params: MenuLineParameters
    /// Stable part of the title, precomputed for `shapeFingerprint`.
    let titleKey: String
    var children: [MenuItemNode]

    init(line: String, level: Int, isSeparator: Bool, workingLine: String,
         params: MenuLineParameters? = nil, titleKey: String? = nil, children: [MenuItemNode])
    {
        self.line = line
        self.level = level
        self.isSeparator = isSeparator
        self.workingLine = workingLine
        let params = params ?? MenuLineParameters(line: workingLine)
        self.params = params
        self.titleKey = titleKey ?? Self.extractTitleKey(from: params.title)
        self.children = children
    }

    /// Everything else is derived from the line.
    static func == (lhs: MenuItemNode, rhs: MenuItemNode) -> Bool {
        lhs.contentEqual(to: rhs) && lhs.children == rhs.children
    }

    /// Compare only this node's own properties, ignoring children.
    /// Use this to decide whether an NSMenuItem needs its properties patched.
    func contentEqual(to other: MenuItemNode) -> Bool {
        line == other.line && level == other.level &&
            isSeparator == other.isSeparator && workingLine == other.workingLine
    }
}

// MARK: - Shape Fingerprint

/// A structural fingerprint that identifies the "role" of a menu item,
/// independent of volatile content like numbers, colors, or image data.
/// Used by the diff algorithm to match items across position shifts.
struct ShapeFingerprint: Hashable {
    let isSeparator: Bool
    let hasImage: Bool
    let fontName: String?
    let titleKey: String
    let hasChildren: Bool
}

extension MenuItemNode {
    /// Compute a shape fingerprint for diffing. Two nodes with the same fingerprint
    /// are considered the "same item" even if their content changed.
    var shapeFingerprint: ShapeFingerprint {
        if isSeparator {
            return ShapeFingerprint(isSeparator: true, hasImage: false, fontName: nil, titleKey: "", hasChildren: false)
        }
        return ShapeFingerprint(
            isSeparator: false,
            hasImage: params.params["image"] != nil || params.params["templateimage"] != nil,
            fontName: params.font,
            titleKey: titleKey,
            hasChildren: !children.isEmpty
        )
    }

    /// Extract the stable "key" portion of a title.
    /// "Battery: 78% ████████░░" → "Battery:"
    /// "Climate: On  Set: 72°F" → "Climate:"
    /// "Home" → "Home"
    /// "" (image-only) → ""
    static func extractTitleKey(from title: String) -> String {
        let trimmed = title.trimmingCharacters(in: .whitespaces)
        if trimmed.isEmpty { return "" }
        // If title contains a colon, take everything up to and including it
        if let colonIdx = trimmed.firstIndex(of: ":") {
            return String(trimmed[...colonIdx])
        }
        // Otherwise take the first word
        let firstWord = trimmed.prefix(while: { !$0.isWhitespace })
        return String(firstWord)
    }
}

// MARK: - Line Parsing

extension MenuItemNode {
    /// Parse a raw plugin output line into its level, separator status, and stripped content.
    /// This is the single source of truth for `--` prefix counting, used by both
    /// tree building and `MenuBarItem.addMenuItem(from:)`.
    static func parseLine(_ line: String) -> (level: Int, isSeparator: Bool, workingLine: String) {
        if line == "---" {
            return (level: 0, isSeparator: true, workingLine: "---")
        }

        var workingLine = line
        var level = 0

        while workingLine.hasPrefix("--") {
            workingLine = String(workingLine.dropFirst(2))
            level += 1
            if workingLine == "---" {
                break
            }
        }

        return (level: level, isSeparator: workingLine == "---", workingLine: workingLine)
    }
}

// MARK: - Tree Building

extension MenuItemNode {
    /// Build a tree of MenuItemNodes from the body lines of plugin output.
    /// The body lines are those returned by `splitScriptOutput().body`, which
    /// typically starts with a "---" separator.
    ///
    /// The tree structure mirrors how `addMenuItem(from:)` builds NSMenu items
    /// with submenus: items with `--` prefixes become children of the preceding
    /// item at a shallower depth. Separators never become parents: they have no
    /// submenu, so items nested right after one belong to the item before it.
    ///
    /// Lines that also occur in `previousTree` keep their parsed parameters.
    static func buildMenuTree(from bodyLines: [String], reusing previousTree: [MenuItemNode] = []) -> [MenuItemNode] {
        var parsedNodes: [String: MenuItemNode] = [:]
        collectNodes(of: previousTree, into: &parsedNodes)

        // Use a class-based builder for reference semantics during construction,
        // then freeze into value-type MenuItemNodes at the end.
        let root = NodeBuilder(node: MenuItemNode(line: "", level: -1, isSeparator: false, workingLine: "", children: []))
        var stack: [(level: Int, node: NodeBuilder)] = [(-1, root)]

        for line in bodyLines {
            let parsed: MenuItemNode
            if let previous = parsedNodes[line] {
                parsed = previous
            } else {
                let (level, isSeparator, workingLine) = parseLine(line)
                parsed = MenuItemNode(line: line, level: level, isSeparator: isSeparator, workingLine: workingLine, children: [])
            }
            let level = parsed.level
            if !parsed.isSeparator, !parsed.params.dropdown {
                continue
            }
            let node = NodeBuilder(node: parsed)

            if parsed.isSeparator {
                // The root's level is -1, so there is always a parent.
                stack.last { $0.level < level }?.node.children.append(node)
                continue
            }

            // Pop entries at or above current level to find the parent.
            // This mirrors the prevItems stack logic in addMenuItem(from:).
            while stack.count > 1 && stack.last!.level >= level {
                stack.removeLast()
            }

            stack.last!.node.children.append(node)
            stack.append((level, node))
        }

        return root.children.map { $0.freeze() }
    }

    private static func collectNodes(of tree: [MenuItemNode], into nodes: inout [String: MenuItemNode]) {
        for node in tree {
            nodes[node.line] = node
            collectNodes(of: node.children, into: &nodes)
        }
    }
}

// MARK: - Internal Builder

private final class NodeBuilder {
    let node: MenuItemNode
    var children: [NodeBuilder] = []

    init(node: MenuItemNode) {
        self.node = node
    }

    func freeze() -> MenuItemNode {
        MenuItemNode(
            line: node.line,
            level: node.level,
            isSeparator: node.isSeparator,
            workingLine: node.workingLine,
            params: node.params,
            titleKey: node.titleKey,
            children: children.map { $0.freeze() }
        )
    }
}
