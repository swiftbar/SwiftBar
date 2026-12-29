import SwiftUI
import WebKit

struct WebView: NSViewRepresentable {
    let request: URLRequest
    let zoomFactor: CGFloat

    init(request: URLRequest, zoomFactor: CGFloat = 1.0) {
        self.request = request
        self.zoomFactor = zoomFactor.isFinite && zoomFactor > 0 ? zoomFactor : 1.0
    }

    func makeNSView(context: Context) -> WKWebView {
        let webView = Self.makeWebView()
        webView.navigationDelegate = context.coordinator
        return webView
    }

    /// A WKWebView paints opaque white until the page's first paint, which flashes
    /// in dark mode every time the popover opens. Without its own background the
    /// popover's material shows through until the page draws.
    static func makeWebView() -> WKWebView {
        let webView = WKWebView()
        setDrawsBackground(false, on: webView)
        return webView
    }

    /// WebKit has no public macOS API for this setting.
    private static func setDrawsBackground(_ drawsBackground: Bool, on webView: WKWebView) {
        webView.setValue(drawsBackground, forKey: "drawsBackground")
    }

    func updateNSView(_ webView: WKWebView, context: Context) {
        context.coordinator.update(webView, for: self)
    }

    func makeCoordinator() -> Coordinator {
        Coordinator(self)
    }

    class Coordinator: NSObject, WKNavigationDelegate {
        var parent: WebView
        private var loadedRequest: URLRequest?

        init(_ parent: WebView) {
            self.parent = parent
        }

        /// SwiftUI updates the view for reasons unrelated to the request, and
        /// loading it again would discard the state of the page.
        func update(_ webView: WKWebView, for view: WebView) {
            parent = view
            guard loadedRequest != view.request else { return }
            loadedRequest = view.request
            webView.load(view.request)
        }

        func webView(_ webView: WKWebView, didFinish _: WKNavigation!) {
            // Pages without their own background expect an opaque one: default
            // black text would be unreadable on the popover's dark material.
            WebView.setDrawsBackground(true, on: webView)
            if parent.zoomFactor != 1.0 {
                applyZoom(to: webView, scale: parent.zoomFactor)
            }
        }

        private func applyZoom(to webView: WKWebView, scale: CGFloat) {
            let zoomScript = """
            (function() {
                document.body.style.transformOrigin = 'top left';
                document.body.style.transform = 'scale(\(scale))';
                document.body.style.width = '\(100 / scale)%';
                document.documentElement.style.overflow = 'auto';
            })();
            """
            webView.evaluateJavaScript(zoomScript, completionHandler: nil)
        }
    }
}

struct WebPanelView: View {
    let request: URLRequest
    let name: String
    let zoomFactor: CGFloat

    init(request: URLRequest, name: String, zoomFactor: CGFloat = 1.0) {
        self.request = request
        self.name = name
        self.zoomFactor = zoomFactor
    }

    // This property lets us detect if we're in a detached window
    @State private var isDetachedWindow: Bool = false

    var body: some View {
        VStack(spacing: 0) {
            if !isDetachedWindow {
                ZStack {
                    if #available(macOS 12.0, *) {
                        Rectangle().fill(.bar)
                    } else {
                        Rectangle().fill(.background)
                    }
                    HStack {
                        Spacer()
                        Text("SwiftBar: \(name)")
                            .font(.headline)
                            .lineLimit(1)

                        Spacer()
                    }
                    .padding(.horizontal, 12)
                }
                .frame(height: 28)
                .padding(.top, 4)
            }

            WebView(request: request, zoomFactor: zoomFactor)
        }
    }
}
