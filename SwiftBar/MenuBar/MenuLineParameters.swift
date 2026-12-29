import Cocoa
import HotKey
import SwiftUI

extension Scanner {
    func peekChar() -> Character? {
        guard !isAtEnd else { return nil }

        let currentIndex = currentIndex
        guard let char = scanCharacter() else { return nil }

        self.currentIndex = currentIndex

        return char
    }
}

struct MenuLineParameters: Codable, Equatable {
    let title: String
    var params: [String: String]

    init(line: String) {
        guard let index = line.range(of: "|") else {
            title = line
            params = [:]
            return
        }
        title = String(line[...index.lowerBound].dropLast())
        params = MenuLineParameters.getParams(from: String(line[index.upperBound...]).trimmingCharacters(in: .whitespaces))
    }

    var json: String? {
        guard let jsonData = try? JSONEncoder().encode(self),
              let jsonString = String(data: jsonData, encoding: .utf8)
        else { return nil }
        return jsonString
    }

    init?(json: Data) {
        guard let item = try? JSONDecoder().decode(MenuLineParameters.self, from: json) else { return nil }
        title = item.title
        params = item.params
    }

    static func getParams(from line: String) -> [String: String] {
        // Manual parameter parser that properly handles quoted values with spaces.
        // It works on UTF-8 bytes: all delimiters are ASCII, and values can be
        // base64 images hundreds of kilobytes long.
        var params: [String: String] = [:]
        let bytes = Array(line.utf8)
        var currentPos = 0

        while currentPos < bytes.count {
            // Skip whitespace
            while currentPos < bytes.count, isBlank(bytes[currentPos]) {
                currentPos += 1
            }

            // End of string?
            if currentPos >= bytes.count {
                break
            }

            // Extract key
            let keyStart = currentPos
            while currentPos < bytes.count, bytes[currentPos] != equalsSign {
                currentPos += 1
            }

            // If we didn't find an equals sign, this isn't a valid parameter
            if currentPos >= bytes.count {
                break
            }

            let keyString = String(decoding: bytes[keyStart ..< currentPos], as: UTF8.self).trimmingCharacters(in: .whitespaces).lowercased()
            let blankBeforeEquals = currentPos > keyStart && isBlank(bytes[currentPos - 1])
            currentPos += 1 // Skip the equals sign

            // Skip whitespace after equals sign
            let valueSearchStart = currentPos
            while currentPos < bytes.count, isBlank(bytes[currentPos]) {
                currentPos += 1
            }

            // `key= other=value` leaves the value empty. With blanks on both
            // sides, `key = a=b`, the author spaces out the equals sign and
            // the next word is the value.
            if currentPos > valueSearchStart, !blankBeforeEquals,
               startsParameter(bytes, at: currentPos)
            {
                params[keyString] = ""
                continue
            }

            // Extract value
            let value: String

            // Check if value is quoted
            if currentPos < bytes.count, bytes[currentPos] == UInt8(ascii: "\"") || bytes[currentPos] == UInt8(ascii: "'") {
                let quoteChar = bytes[currentPos]
                currentPos += 1 // Skip opening quote
                let valueStart = currentPos

                // Parse until closing quote. An escaped character never closes
                // the quote; both the backslash and the character stay in the
                // value exactly as provided in the parameter.
                while currentPos < bytes.count, bytes[currentPos] != quoteChar {
                    currentPos += bytes[currentPos] == UInt8(ascii: "\\") ? 2 : 1
                }

                if currentPos < bytes.count {
                    value = String(decoding: bytes[valueStart ..< currentPos], as: UTF8.self)
                    currentPos += 1 // Skip closing quote
                } else {
                    // Without a closing quote a trailing lone backslash is dropped
                    let end = currentPos > bytes.count ? bytes.count - 1 : bytes.count
                    value = String(decoding: bytes[valueStart ..< end], as: UTF8.self)
                    currentPos = bytes.count
                }
            } else {
                // Unquoted value - read until next whitespace
                let valueStart = currentPos
                while currentPos < bytes.count, !isBlank(bytes[currentPos]) {
                    currentPos += 1
                }

                value = String(decoding: bytes[valueStart ..< currentPos], as: UTF8.self)
            }

            // Add the parameter to our dictionary
            params[keyString] = value
        }

        return params
    }

    private static let equalsSign = UInt8(ascii: "=")

    private static func isBlank(_ byte: UInt8) -> Bool {
        byte == UInt8(ascii: " ") || byte == UInt8(ascii: "\t")
    }

    /// Whether the word at `start` is the `key=` of another parameter rather
    /// than a value that merely contains an equals sign, such as a URL, a
    /// `--flag=value` argument or padded base64.
    private static func startsParameter(_ bytes: [UInt8], at start: Int) -> Bool {
        guard start < bytes.count, isASCIILetter(bytes[start]) else { return false }
        var pos = start
        while pos < bytes.count, isParameterNameByte(bytes[pos]) {
            pos += 1
        }
        let nameEnd = pos
        while pos < bytes.count, isBlank(bytes[pos]) {
            pos += 1
        }
        guard pos < bytes.count, bytes[pos] == equalsSign else { return false }
        let next = pos + 1
        if next < bytes.count, bytes[next] == equalsSign {
            return false
        }
        if pos == nameEnd, next == bytes.count || isBlank(bytes[next]) {
            // `word=` is either base64 padding or one more empty parameter.
            // Only a documented name makes it the latter.
            let name = String(decoding: bytes[start ..< nameEnd], as: UTF8.self).lowercased()
            return parameterNames.contains(name.trimmingCharacters(in: .decimalDigits))
        }
        return true
    }

    /// Documented names, without the index of `param1` or `sfcolor2`.
    private static let parameterNames: Set<String> = [
        "alternate", "ansi", "badge", "bash", "checked", "color", "dropdown", "emojize", "fold", "font",
        "href", "image", "length", "md", "param", "refresh", "sfcolor", "sfconfig", "sfimage", "sfsize",
        "sfvalue", "shell", "shortcut", "size", "stdin", "symbolize", "templateimage", "terminal", "tooltip",
        "trim", "valign", "webview", "webviewh", "webvieww", "width", "height", "zoom",
    ]

    private static func isASCIILetter(_ byte: UInt8) -> Bool {
        switch byte {
        case UInt8(ascii: "a") ... UInt8(ascii: "z"), UInt8(ascii: "A") ... UInt8(ascii: "Z"):
            true
        default:
            false
        }
    }

    private static func isParameterNameByte(_ byte: UInt8) -> Bool {
        switch byte {
        case UInt8(ascii: "0") ... UInt8(ascii: "9"), UInt8(ascii: "_"), UInt8(ascii: "-"):
            true
        default:
            isASCIILetter(byte)
        }
    }

    struct SFConfig: Codable {
        enum RenderingMode: String, Codable {
            case Hierarchical
            case Palette
        }

        enum Scale: String, Codable {
            case small
            case medium
            case large
        }

        enum Weight: String, Codable {
            case ultralight
            case thin
            case light
            case regular
            case medium
            case semibold
            case bold
            case heavy
            case black
        }

        var renderingMode: RenderingMode?
        var colors: [String]?
        var scale: Scale?
        var weight: Weight?
        var variableValue: Double?

        func getColors() -> [NSColor] {
            (colors ?? []).compactMap { NSColor.webColor(from: $0) }
        }

        @available(macOS 11.0, *)
        func getScale() -> NSImage.SymbolScale {
            switch scale {
            case .small:
                .small
            case .medium:
                .medium
            case .large:
                .large
            case .none:
                .large
            }
        }

        @available(macOS 11.0, *)
        func getWeight() -> NSFont.Weight {
            switch weight {
            case .ultralight:
                .ultraLight
            case .thin:
                .thin
            case .light:
                .light
            case .regular:
                .regular
            case .medium:
                .medium
            case .semibold:
                .semibold
            case .bold:
                .bold
            case .heavy:
                .heavy
            case .black:
                .black
            case .none:
                .regular
            }
        }
    }

    var href: String? {
        params["href"]
    }

    var bash: String? {
        params["bash"] ?? params["shell"]
    }

    var stdin: String? {
        params["stdin"]
    }

    var bashParams: [String] {
        var out: [String] = []

        let sortedParams = params.keys
            .filter { $0.hasPrefix("param") }
            .sorted { s1, s2 -> Bool in s1.localizedStandardCompare(s2) == .orderedAscending }
        for key in sortedParams {
            guard let param = params[key] else { continue }
            out.append(param)
        }
        return out
    }

    var badge: String {
        params["badge"] ?? ""
    }

    var terminal: Bool {
        params["terminal"]?.lowercased() != "false"
    }

    var refresh: Bool {
        params["refresh"]?.lowercased() == "true"
    }

    var color: NSColor? {
        let colors = params["color"]?.components(separatedBy: ",")
        let lightColor = colors?.first
        let darkColor = colors?.last
        return NSColor.webColor(from: AppShared.isDarkTheme ? darkColor : lightColor)
    }

    var sfcolor: NSColor? {
        let colors = params["sfcolor"]?.components(separatedBy: ",")
        let lightColor = colors?.first
        let darkColor = colors?.last
        return NSColor.webColor(from: AppShared.isDarkTheme ? darkColor : lightColor)
    }

    var sfcolors: [NSColor] {
        var out: [NSColor?] = []
        out.append(sfcolor)
        for i in 1 ... 10 {
            guard let colors = params["sfcolor\(i)"]?.components(separatedBy: ",") else { continue }
            let lightColor = colors.first
            let darkColor = colors.last
            out.append(NSColor.webColor(from: AppShared.isDarkTheme ? darkColor : lightColor))
        }
        return out.compactMap { $0 }
    }

    var font: String? {
        params["font"]
    }

    var md: Bool {
        params["md"]?.lowercased() == "true"
    }

    var size: CGFloat? {
        fontSize(for: "size")
    }

    var sfsize: CGFloat? {
        fontSize(for: "sfsize")
    }

    private func fontSize(for key: String) -> CGFloat? {
        guard let sizeStr = params[key], let pSize = Double(sizeStr), pSize.isFinite, pSize > 0 else { return nil }
        return CGFloat(pSize)
    }

    var dropdown: Bool {
        params["dropdown"]?.lowercased() != "false"
    }

    var trim: Bool {
        params["trim"]?.lowercased() != "false"
    }

    var checked: Bool {
        params["checked"]?.lowercased() == "true"
    }

    var length: Int? {
        guard let lengthStr = params["length"], let pLength = Int(lengthStr), pLength >= 0 else { return nil }
        return pLength
    }

    var alternate: Bool {
        params["alternate"]?.lowercased() == "true"
    }

    var fold: Bool {
        params["fold"]?.lowercased() == "true"
    }

    func getSFConfig() -> SFConfig? {
        guard let base64 = params["sfconfig"]?.data(using: .utf8),
              let decodedData = Data(base64Encoded: base64),
              case let sfmc = try? JSONDecoder().decode(SFConfig.self, from: decodedData)
        else { return nil }
        return sfmc
    }

    func getImage(isMenuBarItem: Bool = false, menuBarAppearance: NSAppearance? = nil) -> NSImage? {
        if #available(OSX 11.0, *) {
            if let sfString = params["sfimage"] {
                // Handle comma-separated SF symbols for light/dark themes
                let sfSymbols = sfString.components(separatedBy: ",")
                let lightSymbol = sfSymbols.first?.trimmingCharacters(in: .whitespaces)
                let darkSymbol = sfSymbols.count > 1 ? sfSymbols.last?.trimmingCharacters(in: .whitespaces) : lightSymbol

                // Choose symbol based on theme context
                let shouldUseDarkSymbol = isMenuBarItem ? AppShared.isDarkStatusBar(appearance: menuBarAppearance) : AppShared.isDarkTheme
                let symbolToUse = (shouldUseDarkSymbol && darkSymbol != lightSymbol) ? darkSymbol : lightSymbol

                guard let finalSymbol = symbolToUse else { return nil }

                let sfmc = getSFConfig()
                let configuredColors = sfmc?.getColors() ?? []
                var config = NSImage.SymbolConfiguration(scale: .large)
                if #available(OSX 12.0, *), let sfmc {
                    switch sfmc.renderingMode {
                    case .Hierarchical:
                        config = config.applying(NSImage.SymbolConfiguration(hierarchicalColor: configuredColors.first ?? NSColor(Color.primary)))
                    case .Palette:
                        if !configuredColors.isEmpty {
                            config = config.applying(NSImage.SymbolConfiguration(paletteColors: configuredColors))
                        }
                    case .none:
                        break
                    }
                    config = config.applying(NSImage.SymbolConfiguration(pointSize: 0, weight: sfmc.getWeight(), scale: sfmc.getScale()))
                }

                // Check for variable value from either sfconfig or sfvalue parameter
                let variableValue = sfmc?.variableValue ?? sfvalue

                let image: NSImage?
                if #available(macOS 13.0, *), let variableValue = variableValue {
                    // Create image with variable value for symbols that support it
                    image = NSImage(systemSymbolName: finalSymbol, variableValue: variableValue, accessibilityDescription: nil)?.withSymbolConfiguration(config)
                } else {
                    // Fallback to regular symbol creation
                    image = NSImage(systemSymbolName: finalSymbol, accessibilityDescription: nil)?.withSymbolConfiguration(config)
                }

                image?.isTemplate = configuredColors.isEmpty
                return resizedImageIfRequested(image)
            }
        }

        if params["image"] != nil {
            let images = params["image"]?.components(separatedBy: ",")
            let lightImage = images?.first
            let darkImage = images?.last

            // Use isDarkStatusBar for menu bar items, isDarkTheme for dropdown items
            let shouldUseDarkImage = isMenuBarItem ? AppShared.isDarkStatusBar(appearance: menuBarAppearance) : AppShared.isDarkTheme
            return resizedImageIfRequested(NSImage.createImage(from: shouldUseDarkImage && darkImage != nil ? darkImage : lightImage, isTemplate: false))
        }

        if params["templateimage"] != nil {
            return resizedImageIfRequested(NSImage.createImage(from: params["templateimage"], isTemplate: true))
        }

        return nil
    }

    var image: NSImage? {
        // Default behavior for backward compatibility - assumes dropdown item
        getImage(isMenuBarItem: false)
    }

    private func resizedImageIfRequested(_ image: NSImage?) -> NSImage? {
        guard let widthStr = params["width"], let width = Float(widthStr),
              let heightStr = params["height"], let height = Float(heightStr),
              NSImage.canResize(toWidth: CGFloat(width), height: CGFloat(height))
        else {
            return image
        }
        return image?.resizedCopy(w: CGFloat(width), h: CGFloat(height))
    }

    var emojize: Bool {
        params["emojize"]?.lowercased() != "false"
    }

    var symbolize: Bool {
        if #available(OSX 11.0, *) {
            return params["symbolize"]?.lowercased() != "false"
        }
        return false
    }

    var ansi: Bool {
        params["ansi"]?.lowercased() == "true"
    }

    var tooltip: String? {
        params["tooltip"]
    }

    var webView: Bool {
        params["webview"]?.lowercased() == "true"
    }

    var webViewHeight: CGFloat {
        number(for: "webviewh", in: Self.webViewDimensions) ?? 400
    }

    var webViewWidth: CGFloat {
        number(for: "webvieww", in: Self.webViewDimensions) ?? 500
    }

    private static let webViewDimensions: ClosedRange<Double> = 1 ... 10000

    /// A range check also rejects `nan` and `inf`.
    private func number(for key: String, in range: ClosedRange<Double>) -> CGFloat? {
        guard let value = params[key].flatMap(Double.init), range.contains(value) else { return nil }
        return CGFloat(value)
    }

    var webViewZoom: CGFloat {
        guard let zoomStr = params["zoom"] else { return 1.0 }
        var zoom: Float?
        if zoomStr.hasSuffix("%") {
            zoom = Float(zoomStr.dropLast(1)).map { $0 / 100.0 }
        } else {
            zoom = Float(zoomStr)
        }
        guard let zoom, zoom.isFinite, zoom > 0 else { return 1.0 }
        return CGFloat(zoom)
    }

    var shortcut: KeyCombo? {
        guard let shortcut = params["shortcut"] else { return nil }
        var modifiers: NSEvent.ModifierFlags = []
        var maybeKeyStr: String?
        shortcut.split(separator: "+").map { $0.trimmingCharacters(in: .whitespaces).lowercased() }.forEach { modifier in
            switch modifier {
            case "shift":
                modifiers.insert(.shift)
            case "command", "cmd":
                modifiers.insert(.command)
            case "control", "ctrl":
                modifiers.insert(.control)
            case "option", "opt":
                modifiers.insert(.option)
            case "capslock":
                modifiers.insert(.capsLock)
            case "function", "fn":
                modifiers.insert(.function)
            default:
                maybeKeyStr = modifier
            }
        }
        guard let keyStr = maybeKeyStr,
              let key = Key(string: keyStr) else { return nil }

        return KeyCombo(key: key, modifiers: modifiers)
    }

    var hasAction: Bool {
        href != nil || bash != nil || stdin != nil || refresh
    }

    var valign: CGFloat? {
        // Parse vertical alignment offset parameter
        // Positive values move text down, negative values move text up
        number(for: "valign", in: -100 ... 100)
    }

    var sfvalue: Double? {
        // Parse SF Symbol variable value parameter (0.0 to 1.0)
        guard let sfvalueStr = params["sfvalue"], let value = Double(sfvalueStr) else { return nil }
        return max(0.0, min(1.0, value)) // Clamp to 0.0-1.0 range
    }
}
