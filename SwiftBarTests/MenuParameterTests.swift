import Cocoa
import Testing
import WebKit

@testable import SwiftBar

/// CPU time of the current thread, which other processes do not add to. The
/// fastest of several runs leaves out one-time costs.
func cpuTime(_ body: () -> Any) -> Double {
    (0 ..< 5).map { _ in
        let start = clock_gettime_nsec_np(CLOCK_THREAD_CPUTIME_ID)
        _ = body()
        return Double(clock_gettime_nsec_np(CLOCK_THREAD_CPUTIME_ID) - start)
    }.min() ?? 0
}

private func rgba(_ color: NSColor?) -> [Int]? {
    guard let color else { return nil }
    return [color.redComponent, color.greenComponent, color.blueComponent, color.alphaComponent].map { Int(($0 * 255).rounded()) }
}

struct MenuParameterParsingTests {
    @Test(arguments: [
        ("param1= param2=b", ["param1": "", "param2": "b"]),
        ("param1= param2= param3=c", ["param1": "", "param2": "", "param3": "c"]),
        ("param1=\tparam2=b", ["param1": "", "param2": "b"]),
        ("bash=/bin/echo param1=", ["bash": "/bin/echo", "param1": ""]),
        ("color = red size = 12", ["color": "red", "size": "12"]),
        ("color= red size= 12", ["color": "red", "size": "12"]),
        ("href= https://example.com/?a=b refresh=true", ["href": "https://example.com/?a=b", "refresh": "true"]),
        ("param1 = a=b", ["param1": "a=b"]),
        ("param1= 'a=b' param2=c", ["param1": "a=b", "param2": "c"]),
        ("image= abc= size=3", ["image": "abc=", "size": "3"]),
        ("param1= QUJD=", ["param1": "QUJD="]),
        ("param1= QUI= param2= QQ== param3=c", ["param1": "QUI=", "param2": "QQ==", "param3": "c"]),
        ("param1= --flag=value param2=b", ["param1": "--flag=value", "param2": "b"]),
        ("param1= -x=1", ["param1": "-x=1"]),
        ("bash=/usr/bin/env param1= FOO=bar param2= foo= param3=c", ["bash": "/usr/bin/env", "param1": "FOO=bar", "param2": "foo=", "param3": "c"]),
        ("param1= 9a=1 param2= _b=2", ["param1": "9a=1", "param2": "_b=2"]),
        ("tooltip= sfcolor2= color=red", ["tooltip": "", "sfcolor2": "", "color": "red"]),
        ("tooltip= size = 12", ["tooltip": "", "size": "12"]),
        ("param1=\"a \\\" b\" param2='é 🌍' param3=ü", ["param1": "a \\\" b", "param2": "é 🌍", "param3": "ü"]),
        ("param1='open", ["param1": "open"]),
    ])
    func parsesKeyValuePairs(line: String, expected: [String: String]) {
        #expect(MenuLineParameters.getParams(from: line) == expected)
    }

    @Test func parsingCostGrowsLinearlyWithImageSize() {
        func line(units: Int) -> String {
            "Image | image=" + String(repeating: "iVBORw0K", count: units)
        }
        let small = line(units: 25000), large = line(units: 200_000)
        #expect(MenuLineParameters(line: large).params["image"]?.utf8.count == 1_600_000)
        // 8 times the input: about 8 times the work, against 64 if quadratic.
        #expect(cpuTime { MenuLineParameters(line: large) } < 24 * cpuTime { MenuLineParameters(line: small) })
    }

    @Test(arguments: ["nan", "inf", "-inf", "-5", "0", "1e9", "99999999999999999999", "wide"])
    func invalidWebViewDimensionsUseTheDefaults(value: String) {
        let params = MenuLineParameters(line: "A | webvieww=\(value) webviewh=\(value)")
        #expect(params.webViewWidth == 500)
        #expect(params.webViewHeight == 400)
    }

    @Test func validDimensionsAndAlignmentAreKept() {
        let params = MenuLineParameters(line: "A | webvieww=640 webviewh=480 valign=-1.5")
        #expect(params.webViewWidth == 640)
        #expect(params.webViewHeight == 480)
        #expect(params.valign == -1.5)
        #expect(MenuLineParameters(line: "A | valign=0").valign == 0)
    }

    @Test(arguments: ["nan", "inf", "-inf", "1e9", "-5000", "up"])
    func invalidAlignmentIsIgnored(value: String) {
        #expect(MenuLineParameters(line: "A | valign=\(value)").valign == nil)
    }

    @Test func sizesAcceptDecimalsAndRejectInvalidValues() {
        #expect(MenuLineParameters(line: "A | size=12.5 sfsize=9.5").size == 12.5)
        #expect(MenuLineParameters(line: "A | size=12.5 sfsize=9.5").sfsize == 9.5)
        #expect(MenuLineParameters(line: "A | size=14").size == 14)
        for value in ["nan", "inf", "-4", "0", "big"] {
            #expect(MenuLineParameters(line: "A | size=\(value)").size == nil)
        }
    }

    @Test(arguments: [("0", 1), ("-1", 1), ("nan", 1), ("inf", 1), ("-50%", 1), ("0%", 1), ("150%", 1.5), ("2", 2)] as [(String, CGFloat)])
    func zoomIsAlwaysPositiveAndFinite(value: String, expected: CGFloat) {
        #expect(MenuLineParameters(line: "A | zoom=\(value)").webViewZoom == expected)
    }

    @MainActor @Test func negativeLengthIsIgnored() {
        let item = MenubarItem(title: "Test")
        #expect(item.atributedTitle(with: MenuLineParameters(line: "Hello | length=-1")).title.string == "Hello")
        #expect(item.atributedTitle(with: MenuLineParameters(line: "Hello | length=0")).title.string == "...")
        #expect(item.buildMenuItem(params: MenuLineParameters(line: "Hello | length=-1"))?.toolTip == nil)
    }

    @MainActor @Test(arguments: ["0", "-5", "nan", "inf", "0.0001", "1e30", "100000"])
    func invalidImageDimensionsKeepTheOriginalSize(value: String) throws {
        let original = try #require(MenuLineParameters(line: "A | sfimage=star").image)
        for dimensions in ["width=\(value) height=\(value)", "width=10 height=\(value)", "width=\(value) height=10"] {
            #expect(MenuLineParameters(line: "A | sfimage=star \(dimensions)").image?.size == original.size)
        }
        let number = CGFloat(Double(value) ?? 0)
        #expect(original.resizedCopy(w: number, h: number).size == original.size)
        #expect(MenuLineParameters(line: "A | sfimage=star width=10 height=12").image?.size == NSSize(width: 10, height: 12))
    }
}

struct WebColorTests {
    @Test(arguments: [
        ("#f00", [255, 0, 0, 255]), ("#F008", [255, 0, 0, 136]), ("#0a0a14", [10, 10, 20, 255]),
        ("#11223344", [17, 34, 51, 68]), (" #0A0a14 ", [10, 10, 20, 255]),
        ("cyan", [0, 255, 255, 255]), ("Magenta", [255, 0, 255, 255]), ("grey", [128, 128, 128, 255]),
        ("DarkBlue", [0, 0, 139, 255]), ("orangered", [255, 69, 0, 255]), ("orange red", [255, 69, 0, 255]),
        ("greenyellow", [173, 255, 47, 255]), ("yellowgreen", [154, 205, 50, 255]),
        ("lightslategrey", [119, 136, 153, 255]), ("rebeccapurple", [102, 51, 153, 255]), (" red ", [255, 0, 0, 255]),
    ])
    func parsesColor(value: String, expected: [Int]) {
        #expect(rgba(NSColor.webColor(from: value)) == expected)
    }

    @Test(arguments: ["#", "#12", "#12345", "#1234567", "#123456789", "#ggg", "#+12345", "notacolor", ""])
    func rejectsInvalidColor(value: String) {
        #expect(NSColor.webColor(from: value) == nil)
    }

    @Test func symbolColorsIgnoreCase() {
        #expect(rgba(MenuLineParameters(line: "A | sfcolor=Red").sfcolor) == [255, 0, 0, 255])
    }

    @Test func ansiCubeUsesTheStandardLevels() {
        let levels = [0, 95, 135, 175, 215, 255]
        for index in 16 ..< 232 {
            let i = index - 16
            #expect(rgba(NSColor.colorForAnsi256ColorIndex(index: index)) == [levels[i / 36], levels[(i % 36) / 6], levels[i % 6], 255])
        }
        #expect(rgba(NSColor.colorForAnsi256ColorIndex(index: 244)) == [128, 128, 128, 255])
        #expect(NSColor.colorForAnsi256ColorIndex(index: 256) == nil)
    }
}

struct ANSISequenceTests {
    private func color(_ key: NSAttributedString.Key = .foregroundColor, of word: String, in title: NSAttributedString) -> NSColor? {
        let range = (title.string as NSString).range(of: word)
        guard range.location != NSNotFound else { return nil }
        return title.attribute(key, at: range.location, effectiveRange: nil) as? NSColor
    }

    @Test func emptyCodeResets() {
        for reset in ["\u{1B}[m", "\u{1B}[0m", "\u{1B}[;m"] {
            let title = "\u{1B}[31;44mred\(reset)plain mm".colorizedWithANSIColor()
            #expect(title.string == "redplain mm")
            #expect(color(of: "red", in: title) == .systemRed)
            #expect(color(of: "plain", in: title) == nil)
            #expect(color(.backgroundColor, of: "plain", in: title) == nil)
        }
    }

    @Test func otherControlSequencesAreDropped() {
        let title = "\u{1B}[2J\u{1B}[31mred\u{1B}[K more\u{1B}[?25h\u{1B}[>4;1m \u{1B}[10;20Htime\u{1B}[".colorizedWithANSIColor()
        #expect(title.string == "red more time")
        #expect(color(of: "time", in: title) == .systemRed)
    }

    @Test func blinkDoesNotTurnTheNextCodeIntoAPaletteIndex() {
        let title = "\u{1B}[5;31mblink\u{1B}[38;5;208morange\u{1B}[48;5;17mblue".colorizedWithANSIColor()
        #expect(color(of: "blink", in: title) == .systemRed)
        #expect(rgba(color(of: "orange", in: title)) == [255, 135, 0, 255])
        #expect(rgba(color(.backgroundColor, of: "blue", in: title)) == [0, 0, 95, 255])
    }

    @MainActor @Test func literalEscapesAndBoldReachTheMenuTitle() throws {
        let item = MenubarItem(title: "Test")
        let line = #"\e[31mred\e[0m \e[1mbold\e[22m thin \e[1mstrong\e[m rest\tend | ansi=true size=17"#
        let title = item.atributedTitle(with: MenuLineParameters(line: line)).title
        #expect(title.string == "red bold thin strong rest\tend")
        #expect(color(of: "red", in: title) == .systemRed)
        func font(of word: String) throws -> NSFont {
            let location = (title.string as NSString).range(of: word).location
            return try #require(title.attribute(.font, at: location, effectiveRange: nil) as? NSFont)
        }
        for word in ["bold", "strong"] {
            #expect(try font(of: word).fontDescriptor.symbolicTraits.contains(.bold))
            #expect(try font(of: word).pointSize == 17)
        }
        for word in ["red", "thin", "rest"] {
            #expect(try !font(of: word).fontDescriptor.symbolicTraits.contains(.bold))
        }
        #expect(item.atributedTitle(with: MenuLineParameters(line: #"\e[31mred"#)).title.string == "e[31mred")
    }
}

struct TitleTokenTests {
    @Test func emojifyReplacesKnownTokensOnly() {
        #expect("12:30:05 :smile: a:b :nope:x::zero:".emojify() == "12:30:05 😄 a:b :nope❌0⃣")
        #expect(":smile::x:".emojify() == "😄❌")
        #expect("CPU: 12%".emojify() == "CPU: 12%")
        #expect(":".emojify() == ":")
        #expect("no tokens".emojify() == "no tokens")
        for (token, symbol) in emoji {
            #expect("a \(token) b".emojify() == "a \(symbol) b")
        }
    }

    @Test func emojifyDoesNotScanTheTextOncePerEmoji() {
        let text = String(repeating: "12:30 :smile: ", count: 5000)
        #expect(text.emojify() == String(repeating: "12:30 😄 ", count: 5000))
        // Measured against scanning for a tenth of the known tokens.
        let tokens = emoji.keys.prefix(emoji.count / 10)
        let scans = cpuTime { tokens.map { text.replacingOccurrences(of: $0, with: "") } }
        #expect(cpuTime { text.emojify() } < scans)
    }

    @Test func symbolColorsSkipTextThatIsNotASymbol() throws {
        let font = NSFont.menuFont(ofSize: 0)
        let colors = [NSColor.systemRed, .systemBlue]
        let plain = NSMutableAttributedString(string: ":sun.max: :star:")
        plain.symbolize(font: font, colors: colors, sfsize: nil)
        let timed = NSMutableAttributedString(string: "12:30:45 :sun.max: :star:")
        timed.symbolize(font: font, colors: colors, sfsize: nil)

        func images(_ title: NSAttributedString) -> [Data] {
            var out: [Data] = []
            title.enumerateAttribute(.attachment, in: NSRange(0 ..< title.length)) { value, _, _ in
                if let cell = (value as? NSTextAttachment)?.attachmentCell as? NSCell, let data = cell.image?.tiffRepresentation {
                    out.append(data)
                }
            }
            return out
        }
        #expect(images(plain).count == 2)
        #expect(timed.string.hasPrefix("12:30:45 "))
        #expect(images(timed) == images(plain))
    }
}

@MainActor
struct WebViewUpdateTests {
    private final class LoadCountingWebView: WKWebView {
        var loadCount = 0
        override func load(_ request: URLRequest) -> WKNavigation? {
            loadCount += 1
            return super.load(request)
        }
    }

    @Test func updatesLoadOnlyChangedRequests() throws {
        let first = WebView(request: URLRequest(url: try #require(URL(string: "about:blank"))))
        let second = WebView(request: URLRequest(url: try #require(URL(string: "about:blank#second"))))
        let webView = LoadCountingWebView()
        let coordinator = first.makeCoordinator()
        coordinator.update(webView, for: first)
        coordinator.update(webView, for: first)
        #expect(webView.loadCount == 1)
        coordinator.update(webView, for: second)
        #expect(webView.loadCount == 2)
    }

    @Test(arguments: [0, -1, .infinity, .nan] as [CGFloat])
    func invalidZoomFallsBackToActualSize(zoom: CGFloat) throws {
        #expect(WebView(request: URLRequest(url: try #require(URL(string: "about:blank"))), zoomFactor: zoom).zoomFactor == 1)
    }
}
