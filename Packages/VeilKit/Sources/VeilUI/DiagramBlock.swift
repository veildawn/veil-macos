import SwiftUI
import WebKit

/// Both documents and chat use local renderers. Never interpolate user text into JavaScript.
public struct DiagramBlock: View {
    let language: String
    let code: String
    @State private var source = false
    @State private var height: CGFloat = 100
    @Environment(\.colorScheme) private var scheme

    public init(language: String, code: String) {
        self.language = language
        self.code = code
    }

    public var body: some View {
        VStack(spacing: 6) {
            if source || code.utf8.count > 32_768 {
                CodeBlockView(language: language, code: code)
            } else if ["html", "svg"].contains(language.lowercased()) {
                RestrictedWebPreview(source: code, height: $height)
                    .id(code)
                    .frame(height: height)
            } else {
                RestrictedWebPreview(source: code, language: language, height: $height)
                    .id([language, code, String(describing: scheme)])
                    .frame(height: height)
            }
            if code.utf8.count <= 32_768 {
                Button { source.toggle() } label: {
                    Label {
                        if source { Text("media.preview", bundle: .module) } else { Text(verbatim: CodeLanguage.displayName(language) ?? language) }
                    } icon: { Image(systemName: source ? "eye" : "chevron.left.forwardslash.chevron.right") }
                }
                .font(.system(size: 12, weight: .medium))
                .buttonStyle(.plain)
                .foregroundStyle(VeilTheme.secondaryText)
                .frame(maxWidth: .infinity, alignment: .trailing)
            }
        }
    }
}

public struct RestrictedWebPreview: NSViewRepresentable {
    let source: String
    let language: String?
    let interactive: Bool
    @Binding var height: CGFloat
    @Environment(\.colorScheme) private var scheme

    public init(source: String, language: String? = nil, height: Binding<CGFloat> = .constant(0), interactive: Bool = false) {
        self.source = source
        self.interactive = interactive && language == nil
        self.language = language
        _height = height
    }

    public func makeCoordinator() -> Coordinator { Coordinator(self) }

    public func makeNSView(context: Context) -> WKWebView {
        let config = WKWebViewConfiguration()
        config.websiteDataStore = .nonPersistent()
        config.defaultWebpagePreferences.allowsContentJavaScript = interactive
        config.mediaTypesRequiringUserActionForPlayback = .all
        if let language {
            let name = language.lowercased() == "mermaid" ? "mermaid" : "katex"
            if let url = Bundle.module.url(forResource: name, withExtension: "min.js", subdirectory: "Renderers"),
               let library = try? String(contentsOf: url, encoding: .utf8) {
                config.userContentController.addUserScript(WKUserScript(
                    source: library, injectionTime: .atDocumentStart, forMainFrameOnly: true, in: .defaultClient
                ))
            }
        }
        let view = WKWebView(frame: .zero, configuration: config)
        view.navigationDelegate = context.coordinator
        view.setValue(false, forKey: "drawsBackground")
        if interactive {
            // Explicit local opt-in only. Opaque origin, no same-origin access,
            // external resources, forms, popups, downloads or native bridge.
            let escaped = source.replacingOccurrences(of: "&", with: "&amp;")
                .replacingOccurrences(of: "\"", with: "&quot;")
                .replacingOccurrences(of: "<", with: "&lt;")
            let html = """
            <!doctype html><meta charset="utf-8">
            <meta http-equiv="Content-Security-Policy" content="default-src 'none'; style-src 'unsafe-inline'; script-src 'unsafe-inline'; img-src data:; media-src data:; font-src data:; base-uri 'none'; form-action 'none'; frame-src 'self'; connect-src 'none'; worker-src 'none'">
            <iframe sandbox="allow-scripts" referrerpolicy="no-referrer" style="border:0;position:fixed;inset:0;width:100%;height:100%" srcdoc="\(escaped)"></iframe>
            """
            view.loadHTMLString(html, baseURL: nil)
            return view
        }
        let policy = "default-src 'none'; style-src 'unsafe-inline'; img-src data:; base-uri 'none'; form-action 'none'; frame-src 'none'"
        let prefix = """
        <!doctype html><meta charset="utf-8"><meta http-equiv="Content-Security-Policy" content="\(policy)">
        <style>html{color-scheme:light dark}body{font:14px system-ui;overflow-wrap:anywhere}img,svg{max-width:100%;height:auto}body>svg:only-child{display:block;margin-inline:auto}math{font-size:1.3em}</style>
        """
        view.loadHTMLString(prefix + (language == nil ? source : "<main></main>"), baseURL: nil)
        return view
    }

    public func updateNSView(_ view: WKWebView, context: Context) {}

    public final class Coordinator: NSObject, WKNavigationDelegate {
        let parent: RestrictedWebPreview
        private var started = false
        init(_ parent: RestrictedWebPreview) { self.parent = parent }

        public func webView(_ webView: WKWebView, decidePolicyFor action: WKNavigationAction,
                            decisionHandler: @escaping @MainActor @Sendable (WKNavigationActionPolicy) -> Void) {
            if parent.interactive, action.request.url?.absoluteString == "about:srcdoc", action.targetFrame?.isMainFrame == false {
                decisionHandler(.allow)
                return
            }
            let allow = !started && action.request.url?.absoluteString == "about:blank" && action.targetFrame?.isMainFrame == true
            started = true
            decisionHandler(allow ? .allow : .cancel)
        }

        public func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
            guard !parent.interactive else { return }
            guard let language = parent.language else {
                // Read geometry in WebKit's isolated client world. Page scripts stay disabled.
                webView.callAsyncJavaScript("return document.body.getBoundingClientRect().bottom",
                                            arguments: [:], in: nil, in: .defaultClient) { [weak self] result in
                    if case let .success(value) = result, let size = value as? NSNumber, size.doubleValue > 0 {
                        self?.parent.height = min(640, max(64, ceil(CGFloat(size.doubleValue)) + 8))
                    }
                }
                return
            }
            let diagram = language.lowercased() == "mermaid"
            let render = diagram ? """
                mermaid.initialize({startOnLoad:false,securityLevel:'strict',theme:dark?'dark':'neutral',maxEdges:300});
                const result = await mermaid.render('veilDiagram', input);
                root.innerHTML = result.svg;
                """ : """
                katex.render(input,root,{displayMode:true,output:'mathml',trust:false,maxSize:20,maxExpand:500});
                """
            let script = """
            const root=document.querySelector('main');
            try {
                \(render)
            } catch (_) { document.body.replaceChildren(root); root.textContent=input; }
            return root.offsetHeight;
            """
            webView.callAsyncJavaScript(script, arguments: ["input": parent.source, "dark": parent.scheme == .dark],
                                        in: nil, in: .defaultClient) { [weak self] result in
                if case let .success(value) = result, let size = value as? NSNumber {
                    self?.parent.height = min(640, max(64, CGFloat(size.doubleValue) + 24))
                } else {
                    webView.callAsyncJavaScript("document.body.textContent = input", arguments: ["input": self?.parent.source ?? ""], in: nil, in: .defaultClient, completionHandler: nil)
                }
            }
        }
    }
}
