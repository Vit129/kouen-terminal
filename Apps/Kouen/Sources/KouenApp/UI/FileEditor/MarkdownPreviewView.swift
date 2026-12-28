import AppKit
import WebKit
import KouenCore
import KouenSyntaxResources

/// Full-featured Markdown and Mermaid preview view backed by WKWebView.
/// Uses bundled offline Marked.js, Highlight.js, and Mermaid.js.
@MainActor
final class MarkdownPreviewView: NSView, WKNavigationDelegate, WKScriptMessageHandler {
    private static let commentHandlerName = "kouenMarkdownComment"
    private let imageHandler = MarkdownImageSchemeHandler()
    private var webView: WKWebView?
    private var isWebViewReady = false
    private var webViewWasReleased = false
    private var pendingMarkdown: String?
    private var currentFileURL: URL?
    private var currentMarkdown: String = ""

    /// Callback when user clicks a relative file link inside markdown
    var onOpenFile: ((String) -> Void)?
    /// ⌘F while the preview has focus: the host switches to text mode, which has a find bar.
    var onFind: (() -> Void)?
    /// Fired when the user triggers a comment from the rendered preview (selection pill or toolbar).
    var onRequestComment: ((DocumentReviewSelection) -> Void)?

    /// Test-only seam: evaluates arbitrary JS in the live webview so tests can assert the
    /// actual rendered state (e.g. that `window.renderMarkdown` is really defined) instead of
    /// only checking Swift-side view visibility flags, which stay green even when the inline
    /// `<script>` fails to parse — see the 2026-09-15 blank-preview regression this guards.
    func debugEvaluateJS(_ js: String, completion: @escaping @MainActor @Sendable (Any?, (any Error)?) -> Void) {
        ensureWebView().evaluateJavaScript(js, completionHandler: completion)
    }

    /// Injected before marked/highlight/mermaid so a load-time syntax or runtime error in any
    /// of those bundles — which would otherwise abort silently before our own inline `<script>`
    /// (at the end of the document) ever runs — is captured instead of leaving the preview pane
    /// permanently blank with no diagnostic.
    private static let bootstrapErrorScript = WKUserScript(
        source: """
        window.__kouenBootErrors = [];
        window.onerror = function(msg, src, line, col) {
          window.__kouenBootErrors.push(String(msg) + ' (' + (src || 'inline') + ':' + line + ')');
          return false;
        };
        """,
        injectionTime: .atDocumentStart,
        forMainFrameOnly: true
    )

    /// Separate raw-literal WKUserScript keeps JS escaping completely isolated from
    /// `generateHTML()`'s non-raw template (CASE-070).
    private static let commentSelectionScript = WKUserScript(
        source: #"""
        (function() {
          if (window.__kouenCommentInstalled) return;
          window.__kouenCommentInstalled = true;

          var pill = null;

          function ensurePill() {
            if (pill) return pill;
            var btn = document.createElement('button');
            btn.type = 'button';
            btn.className = 'kouen-comment-pill';
            btn.textContent = 'Comment';
            btn.setAttribute('aria-label', 'Add comment on selected text');
            btn.style.position = 'fixed';
            btn.style.zIndex = '9999';
            btn.style.display = 'none';
            btn.style.padding = '3px 9px';
            btn.style.fontSize = '11px';
            btn.style.fontWeight = '600';
            btn.style.fontFamily = '-apple-system, BlinkMacSystemFont, sans-serif';
            btn.style.borderRadius = '6px';
            btn.style.border = '1px solid var(--border-color, rgba(128,128,128,0.4))';
            btn.style.background = 'var(--bg-elevated, #252526)';
            btn.style.color = 'var(--text-primary, #f0f0f0)';
            btn.style.boxShadow = '0 2px 8px rgba(0,0,0,0.3)';
            btn.style.cursor = 'pointer';
            btn.addEventListener('mousedown', function(e) {
              // Keep the text selection alive until click reads it.
              e.preventDefault();
              e.stopPropagation();
            });
            btn.addEventListener('click', function(e) {
              e.preventDefault();
              e.stopPropagation();
              window.__kouenTriggerMarkdownComment(false);
              hidePill();
            });
            document.body.appendChild(btn);
            pill = btn;
            return btn;
          }

          function hidePill() {
            if (pill) pill.style.display = 'none';
          }

          function nearestHeading(node) {
            var el = node && node.nodeType === 1 ? node : (node ? node.parentElement : null);
            var content = document.getElementById('content');
            while (el && el !== content && el !== document.body) {
              var prev = el.previousElementSibling;
              while (prev) {
                if (/^H[1-6]$/.test(prev.tagName)) {
                  return (prev.textContent || '').trim().slice(0, 200);
                }
                var nested = prev.querySelectorAll ? prev.querySelectorAll('h1,h2,h3,h4,h5,h6') : [];
                if (nested.length > 0) {
                  return (nested[nested.length - 1].textContent || '').trim().slice(0, 200);
                }
                prev = prev.previousElementSibling;
              }
              if (/^H[1-6]$/.test(el.tagName)) {
                return (el.textContent || '').trim().slice(0, 200);
              }
              el = el.parentElement;
            }
            return '';
          }

          function currentSelectionPayload(includeHeading) {
            var sel = window.getSelection();
            if (!sel || sel.isCollapsed || sel.rangeCount === 0) return null;
            var content = document.getElementById('content');
            if (!content) return null;
            var range = sel.getRangeAt(0);
            if (!content.contains(range.commonAncestorContainer)) return null;
            var quote = (sel.toString() || '').trim().slice(0, 1000);
            if (!quote) return null;
            var heading = includeHeading ? nearestHeading(range.startContainer) : '';
            return { quote: quote, heading: heading || null, rect: range.getBoundingClientRect() };
          }

          function updatePill() {
            var sel = window.getSelection();
            if (!sel || sel.isCollapsed) { hidePill(); return; }
            var payload = currentSelectionPayload(false);
            if (!payload || !payload.rect || (payload.rect.width === 0 && payload.rect.height === 0)) {
              hidePill();
              return;
            }
            var btn = ensurePill();
            var top = Math.max(8, payload.rect.top - 30);
            var left = Math.min(Math.max(8, payload.rect.right - 68), Math.max(8, window.innerWidth - 90));
            btn.style.top = top + 'px';
            btn.style.left = left + 'px';
            btn.style.display = 'inline-block';
          }

          window.__kouenTriggerMarkdownComment = function(allowEmpty) {
            var handler = window.webkit && window.webkit.messageHandlers && window.webkit.messageHandlers.kouenMarkdownComment;
            if (!handler) return false;
            var payload = currentSelectionPayload(true);
            if (payload) {
              handler.postMessage({ quote: payload.quote, heading: payload.heading });
              return true;
            }
            if (allowEmpty) {
              handler.postMessage({ quote: '', heading: null });
              return true;
            }
            return false;
          };

          function schedulePillUpdate() {
            var sel = window.getSelection();
            if (!sel || sel.isCollapsed) { hidePill(); return; }
            setTimeout(updatePill, 0);
          }

          document.addEventListener('mouseup', schedulePillUpdate);
          document.addEventListener('keyup', schedulePillUpdate);
          document.addEventListener('selectionchange', function() {
            var sel = window.getSelection();
            if (!sel || sel.isCollapsed) hidePill();
          });
          window.addEventListener('scroll', hidePill, true);
        })();
        """#,
        injectionTime: .atDocumentEnd,
        forMainFrameOnly: true
    )

    private static let cachedUserScripts: [WKUserScript] = {
        var scripts: [WKUserScript] = [bootstrapErrorScript]
        for name in ["purify.min.js", "marked.min.js", "highlight.min.js", "mermaid.min.js"] {
            if let code = MarkdownBundle.scriptString(filename: name) {
                scripts.append(WKUserScript(source: code, injectionTime: .atDocumentStart, forMainFrameOnly: true))
            }
        }
        scripts.append(commentSelectionScript)
        return scripts
    }()

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
        layer?.backgroundColor = .clear
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    @discardableResult
    private func ensureWebView() -> WKWebView {
        if let existing = webView { return existing }
        let config = WKWebViewConfiguration()
        config.disableExtensibleSSO()
        config.setURLSchemeHandler(imageHandler, forURLScheme: MarkdownImageSchemeHandler.scheme)
        let userController = WKUserContentController()
        for script in Self.cachedUserScripts {
            userController.addUserScript(script)
        }
        userController.add(MarkdownWeakScriptMessageHandler(self), name: Self.commentHandlerName)
        config.userContentController = userController

        let wv = KouenWebView(frame: bounds, configuration: config)
        wv.translatesAutoresizingMaskIntoConstraints = false
        wv.navigationDelegate = self
        wv.setValue(false, forKey: "drawsBackground")
        if #available(macOS 12.0, *) {
            wv.underPageBackgroundColor = .clear
        }

        addSubview(wv)
        NSLayoutConstraint.activate([
            wv.topAnchor.constraint(equalTo: topAnchor),
            wv.leadingAnchor.constraint(equalTo: leadingAnchor),
            wv.trailingAnchor.constraint(equalTo: trailingAnchor),
            wv.bottomAnchor.constraint(equalTo: bottomAnchor),
        ])
        self.webView = wv
        return wv
    }

    public static let codeExtensionToLanguage: [String: String] = [
        // Swift / Apple
        "swift": "swift", "m": "objectivec", "mm": "objectivec",
        // Web & Script
        "js": "javascript", "gs": "javascript", "mjs": "javascript", "cjs": "javascript", "jsx": "javascript",
        "ts": "typescript", "mts": "typescript", "cts": "typescript", "tsx": "typescript",
        "html": "xml", "htm": "xml", "xml": "xml", "svg": "xml", "plist": "xml",
        "css": "css", "scss": "scss", "sass": "scss", "less": "less",
        // Systems & Compiled
        "c": "c", "h": "c", "cpp": "cpp", "hpp": "cpp", "cc": "cpp", "cxx": "cpp",
        "rs": "rust", "go": "go", "cs": "csharp", "java": "java", "kt": "kotlin", "kts": "kotlin",
        "wasm": "wasm",
        // Scripting & Data
        "py": "python", "pyw": "python", "rb": "ruby", "php": "php", "lua": "lua",
        "pl": "perl", "r": "r", "sh": "bash", "bash": "bash", "zsh": "bash", "fish": "bash",
        // Config & Query
        "json": "json", "jsonc": "json", "json5": "json",
        "yaml": "yaml", "yml": "yaml", "toml": "ini", "ini": "ini", "conf": "ini", "env": "ini",
        "sql": "sql", "pgsql": "sql", "psql": "sql", "mysql": "sql", "plsql": "sql", "pls": "sql",
        "graphql": "graphql", "gql": "graphql",
        "makefile": "makefile", "make": "makefile", "mk": "makefile",
        "diff": "diff", "patch": "diff",
        // Mobile & containers
        "dart": "dart", "dockerfile": "dockerfile"
    ]

    public static func isSupportedCodeExtension(_ ext: String) -> Bool {
        codeExtensionToLanguage[ext.lowercased()] != nil
    }

    public static func isRichPreviewExtension(_ ext: String) -> Bool {
        let lower = ext.lowercased()
        return ["md", "markdown", "mermaid", "mmd"].contains(lower)
    }

    /// `Dockerfile`, `Dockerfile.dev`, `Dockerfile.prod`, etc. carry the language in the bare
    /// filename, not a `.dockerfile` extension — `pathExtension` alone misses them.
    private static func filenameLanguage(_ fileName: String) -> String? {
        let lower = fileName.lowercased()
        return (lower == "dockerfile" || lower.hasPrefix("dockerfile.")) ? "dockerfile" : nil
    }

    /// The highlight.js language for `url`, checking filename-based conventions (Dockerfile)
    /// before falling back to `codeExtensionToLanguage`. Public API for callers that only have
    /// a file URL — `isSupportedCodeExtension`/`codeExtensionToLanguage` stay extension-only.
    public static func language(forFile url: URL) -> String? {
        filenameLanguage(url.lastPathComponent) ?? codeExtensionToLanguage[url.pathExtension.lowercased()]
    }

    public static func isSupportedCodeFile(_ url: URL) -> Bool {
        language(forFile: url) != nil
    }

    // MARK: - API

    static func wrapContentIfNeeded(_ raw: String, fileURL: URL?) -> String {
        guard let fileURL else { return raw }
        let ext = fileURL.pathExtension.lowercased()
        if ext == "mermaid" || ext == "mmd" {
            let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            if !trimmed.hasPrefix("```") {
                return "```mermaid\n\(raw)\n```"
            }
        }
        if let lang = Self.language(forFile: fileURL) {
            let fence = String(repeating: "`", count: Self.fenceLength(for: raw))
            return "\(fence)\(lang)\n\(raw)\n\(fence)"
        }
        return raw
    }

    /// A fenced code block only closes at a run of backticks >= the opener's length (CommonMark).
    /// A hardcoded ``` breaks on any source file containing its own ``` run (docstrings,
    /// markdown-in-comments, heredocs) — use one longer than the longest run already in `raw`.
    private static func fenceLength(for raw: String) -> Int {
        var longestRun = 0
        var currentRun = 0
        for char in raw {
            if char == "`" {
                currentRun += 1
                longestRun = max(longestRun, currentRun)
            } else {
                currentRun = 0
            }
        }
        return max(3, longestRun + 1)
    }

    func load(markdown: String, fileURL: URL?) {
        let effectiveMarkdown = Self.wrapContentIfNeeded(markdown, fileURL: fileURL)
        currentMarkdown = effectiveMarkdown
        currentFileURL = fileURL
        webViewWasReleased = false
        isWebViewReady = false
        pendingMarkdown = nil

        let wv = ensureWebView()
        let isDark = isAppearanceDark
        let html = generateHTML(markdown: effectiveMarkdown, isDark: isDark)
        imageHandler.directory = fileURL?.deletingLastPathComponent()
        var base = URLComponents()
        base.scheme = MarkdownImageSchemeHandler.scheme
        base.host = "local"
        base.path = (imageHandler.directory?.path ?? "") + "/"
        wv.loadHTMLString(html, baseURL: base.url)
    }

    /// Drops the WKWebView (its web-content process) while a non-markdown file or a message is
    /// showing; the next `update`/`load` recreates it.
    func releaseWebView() {
        guard let wv = webView else { return }
        wv.stopLoading()
        wv.navigationDelegate = nil
        wv.configuration.userContentController.removeScriptMessageHandler(forName: Self.commentHandlerName)
        wv.removeFromSuperview()
        webView = nil
        isWebViewReady = false
        pendingMarkdown = nil
        webViewWasReleased = true
    }

    /// Triggers commenting on the current rendered selection, or falls back to a general
    /// file comment when nothing is selected or the preview is not ready yet.
    func requestSelectionComment() {
        guard isWebViewReady, let webView else {
            onRequestComment?(.general)
            return
        }
        webView.evaluateJavaScript("window.__kouenTriggerMarkdownComment && window.__kouenTriggerMarkdownComment(true)") { [weak self] result, _ in
            if result as? Bool != true {
                self?.onRequestComment?(.general)
            }
        }
    }

    // MARK: - WKScriptMessageHandler

    func userContentController(_ userContentController: WKUserContentController, didReceive message: WKScriptMessage) {
        guard message.name == Self.commentHandlerName,
              let body = message.body as? [String: Any],
              let quote = body["quote"] as? String else { return }
        let heading = body["heading"] as? String
        onRequestComment?(DocumentReviewSelection(quote: quote, heading: heading))
    }

    func update(markdown: String) {
        if webViewWasReleased {
            load(markdown: markdown, fileURL: currentFileURL)
            return
        }
        let effectiveMarkdown = Self.wrapContentIfNeeded(markdown, fileURL: currentFileURL)
        currentMarkdown = effectiveMarkdown
        guard isWebViewReady, let webView else {
            pendingMarkdown = effectiveMarkdown
            return
        }

        guard let encoded = try? JSONEncoder().encode(effectiveMarkdown),
              let jsonString = String(data: encoded, encoding: .utf8) else { return }

        let js = "window.renderMarkdown && window.renderMarkdown(\(jsonString));"
        webView.evaluateJavaScript(js, completionHandler: nil)
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        guard let webView else { return }
        let isDark = isAppearanceDark
        let js = "window.setDarkMode && window.setDarkMode(\(isDark));"
        webView.evaluateJavaScript(js, completionHandler: nil)
    }

    @objc func copy(_ sender: Any?) {
        guard let webView else { return }
        NSApp.sendAction(#selector(NSText.copy(_:)), to: webView, from: sender)
    }

    override var acceptsFirstResponder: Bool { true }

    private var isAppearanceDark: Bool {
        if #available(macOS 11.0, *) {
            return effectiveAppearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
        }
        return true
    }

    // MARK: - WKNavigationDelegate

    func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
        isWebViewReady = true
        // `generateHTML` already runs `window.renderMarkdown(initial)` on DOMContentLoaded;
        // only re-render here when an `update()` arrived before the webview finished loading.
        guard let textToRender = pendingMarkdown else { return }
        pendingMarkdown = nil
        if !textToRender.isEmpty {
            guard let encoded = try? JSONEncoder().encode(textToRender),
                  let jsonString = String(data: encoded, encoding: .utf8) else { return }
            let js = "if (window.renderMarkdown) { window.renderMarkdown(\(jsonString)); }"
            webView.evaluateJavaScript(js, completionHandler: nil)
        }
    }

    func webView(_ webView: WKWebView, decidePolicyFor navigationAction: WKNavigationAction, decisionHandler: @escaping @MainActor (WKNavigationActionPolicy) -> Void) {
        guard navigationAction.navigationType == .linkActivated,
              let url = navigationAction.request.url else {
            decisionHandler(.allow)
            return
        }

        // Intra-document anchor link (#section)
        if let fragment = url.fragment, !fragment.isEmpty,
           url.path == currentFileURL?.path || url.path.isEmpty || url.absoluteString.hasPrefix("about:") {
            decisionHandler(.allow)
            return
        }

        // Web links
        if url.scheme == "http" || url.scheme == "https" {
            NSWorkspace.shared.open(url)
            decisionHandler(.cancel)
            return
        }

        // Local file link
        if url.scheme == "file" || url.scheme == MarkdownImageSchemeHandler.scheme {
            if let onOpenFile {
                onOpenFile(url.path)
                decisionHandler(.cancel)
                return
            }
        }

        decisionHandler(.cancel)
    }

    // MARK: - HTML Template

    private func generateHTML(markdown: String, isDark: Bool) -> String {
        let encodedMarkdown: String
        if let data = try? JSONEncoder().encode(markdown),
           let json = String(data: data, encoding: .utf8) {
            encodedMarkdown = json
        } else {
            encodedMarkdown = "\"\""
        }

        let nonce = UUID().uuidString
        return """
        <!DOCTYPE html>
        <html lang="en">
        <head>
          <meta charset="utf-8">
          <meta name="viewport" content="width=device-width, initial-scale=1.0">
          <meta http-equiv="Content-Security-Policy" content="default-src 'none'; script-src 'nonce-\(nonce)'; style-src 'unsafe-inline'; img-src kouen-markdown: data:; font-src data:; connect-src 'none'; object-src 'none'; base-uri 'none'; form-action 'none'">
          <style>
            :root {
              --font-body: -apple-system, BlinkMacSystemFont, "SF Pro Text", "Segoe UI", Helvetica, Arial, sans-serif;
              --font-mono: ui-monospace, "SF Mono", Menlo, Monaco, Consolas, monospace;
              --bg-color: \(isDark ? "#161618" : "#ffffff");
              --text-primary: \(isDark ? "#e6edf3" : "#1f2328");
              --text-secondary: \(isDark ? "#8b949e" : "#656d76");
              --text-muted: \(isDark ? "#6e7681" : "#8c959f");
              --border-color: \(isDark ? "rgba(255, 255, 255, 0.12)" : "#d0d7de");
              --code-bg: \(isDark ? "rgba(255, 255, 255, 0.05)" : "#f6f8fa");
              --code-header-bg: \(isDark ? "rgba(255, 255, 255, 0.08)" : "#eaecf0");
              --blockquote-border: \(isDark ? "#e06c75" : "#0969da");
              --blockquote-bg: \(isDark ? "rgba(224, 108, 117, 0.06)" : "#f6f8fa");
              --table-zebra: \(isDark ? "rgba(255, 255, 255, 0.02)" : "#f6f8fa");
              --table-border: \(isDark ? "rgba(255, 255, 255, 0.1)" : "#d0d7de");
              --link-color: \(isDark ? "#58a6ff" : "#0969da");
              --accent-color: \(isDark ? "#e06c75" : "#0969da");
            }

            body.light {
              --bg-color: #ffffff;
              --text-primary: #1f2328;
              --text-secondary: #656d76;
              --text-muted: #8c959f;
              --border-color: #d0d7de;
              --code-bg: #f6f8fa;
              --code-header-bg: #eaecf0;
              --blockquote-border: #0969da;
              --blockquote-bg: #f6f8fa;
              --table-zebra: #f6f8fa;
              --table-border: #d0d7de;
              --link-color: #0969da;
              --accent-color: #0969da;
            }

            body.dark {
              --bg-color: #161618;
              --text-primary: #e6edf3;
              --text-secondary: #8b949e;
              --text-muted: #6e7681;
              --border-color: rgba(255, 255, 255, 0.12);
              --code-bg: rgba(255, 255, 255, 0.05);
              --code-header-bg: rgba(255, 255, 255, 0.08);
              --blockquote-border: #e06c75;
              --blockquote-bg: rgba(224, 108, 117, 0.06);
              --table-zebra: rgba(255, 255, 255, 0.02);
              --table-border: rgba(255, 255, 255, 0.1);
              --link-color: #58a6ff;
              --accent-color: #e06c75;
            }

            * { box-sizing: border-box; }
            html, body {
              margin: 0;
              padding: 0;
              background-color: var(--bg-color);
              color: var(--text-primary);
              font-family: var(--font-body);
              font-size: 14px;
              line-height: 1.6;
              -webkit-font-smoothing: antialiased;
            }

            .markdown-body {
              max-width: 900px;
              margin: 0 auto;
              padding: 24px 28px;
            }

            h1, h2, h3, h4, h5, h6 {
              margin-top: 24px;
              margin-bottom: 12px;
              font-weight: 600;
              line-height: 1.25;
              color: var(--text-primary);
            }
            h1 { font-size: 26px; padding-bottom: 8px; border-bottom: 1px solid var(--border-color); margin-top: 8px; }
            h2 { font-size: 20px; padding-bottom: 6px; border-bottom: 1px solid var(--border-color); }
            h3 { font-size: 16px; }
            h4 { font-size: 14px; }
            h5 { font-size: 13px; }
            h6 { font-size: 12px; color: var(--text-muted); }

            p { margin: 0 0 14px 0; }
            a { color: var(--link-color); text-decoration: none; }
            a:hover { text-decoration: underline; }

            strong { font-weight: 600; }
            em { font-style: italic; }
            del { text-decoration: line-through; opacity: 0.8; }
            hr { border: 0; height: 1px; background-color: var(--border-color); margin: 24px 0; }

            ul, ol { padding-left: 24px; margin: 0 0 14px 0; }
            li { margin: 4px 0; }
            li.task-list-item { list-style-type: none; margin-left: -20px; }
            input[type="checkbox"] {
              vertical-align: middle;
              margin-right: 6px;
              accent-color: var(--accent-color);
            }

            blockquote {
              margin: 14px 0;
              padding: 8px 16px;
              border-left: 4px solid var(--blockquote-border);
              background: var(--blockquote-bg);
              color: var(--text-secondary);
              border-radius: 0 6px 6px 0;
            }
            blockquote p:last-child { margin-bottom: 0; }

            /* GitHub Alert Callouts */
            .markdown-alert {
              margin: 16px 0;
              padding: 10px 14px;
              border-left: 4px solid #58a6ff;
              border-radius: 0 6px 6px 0;
              background: var(--code-bg);
            }
            .markdown-alert-title {
              font-weight: 600;
              font-size: 13px;
              margin-bottom: 4px;
              display: flex;
              align-items: center;
              gap: 6px;
            }
            .markdown-alert-note { border-color: #58a6ff; }
            .markdown-alert-note .markdown-alert-title { color: #58a6ff; }
            .markdown-alert-tip { border-color: #3fb950; }
            .markdown-alert-tip .markdown-alert-title { color: #3fb950; }
            .markdown-alert-important { border-color: #a371f7; }
            .markdown-alert-important .markdown-alert-title { color: #a371f7; }
            .markdown-alert-warning { border-color: #d29922; }
            .markdown-alert-warning .markdown-alert-title { color: #d29922; }
            .markdown-alert-caution { border-color: #f85149; }
            .markdown-alert-caution .markdown-alert-title { color: #f85149; }

            /* Inline code */
            code {
              font-family: var(--font-mono);
              font-size: 0.88em;
              padding: 2px 5px;
              border-radius: 4px;
              background-color: var(--code-bg);
              border: 1px solid var(--border-color);
            }

            /* Code containers */
            .code-container {
              margin: 16px 0;
              border: 1px solid var(--border-color);
              border-radius: 8px;
              background-color: var(--code-bg);
              overflow: hidden;
            }
            .code-header {
              display: flex;
              justify-content: space-between;
              align-items: center;
              padding: 6px 14px;
              background-color: var(--code-header-bg);
              border-bottom: 1px solid var(--border-color);
              font-family: var(--font-mono);
              font-size: 11px;
              color: var(--text-secondary);
            }
            .copy-btn {
              background: transparent;
              border: 1px solid var(--border-color);
              border-radius: 4px;
              color: var(--text-secondary);
              font-family: var(--font-mono);
              font-size: 11px;
              padding: 2px 8px;
              cursor: pointer;
              transition: all 0.15s ease;
            }
            .copy-btn:hover {
              background: var(--border-color);
              color: var(--text-primary);
            }
            .code-with-lines {
              display: flex;
              align-items: stretch;
              background-color: var(--code-bg);
            }
            .line-numbers-pre {
              margin: 0;
              padding: 12px 10px 12px 14px;
              font-family: var(--font-mono);
              font-size: 12.5px;
              line-height: 1.5;
              color: var(--text-muted);
              user-select: none;
              -webkit-user-select: none;
              text-align: right;
              border-right: 1px solid var(--border-color);
              background-color: var(--code-header-bg);
              opacity: 0.55;
              white-space: pre;
              flex-shrink: 0;
            }
            .code-with-lines pre.code-pre {
              flex: 1;
              margin: 0;
              padding: 12px 14px;
              overflow-x: auto;
              font-family: var(--font-mono);
              font-size: 12.5px;
              line-height: 1.5;
              white-space: pre;
            }
            .code-with-lines pre.code-pre code {
              background: transparent;
              border: none;
              padding: 0;
              font-size: inherit;
              white-space: pre;
            }
            pre {
              margin: 0;
              padding: 12px 14px;
              overflow-x: auto;
              font-family: var(--font-mono);
              font-size: 12.5px;
              line-height: 1.5;
            }
            pre code {
              background: transparent;
              border: none;
              padding: 0;
              font-size: inherit;
            }

            /* Tables */
            table {
              border-collapse: collapse;
              width: 100%;
              margin: 16px 0;
              display: block;
              overflow-x: auto;
            }
            th, td {
              border: 1px solid var(--table-border);
              padding: 8px 14px;
              font-size: 13.5px;
            }
            th {
              background-color: var(--code-header-bg);
              font-weight: 600;
              text-align: left;
            }
            tr:nth-child(even) {
              background-color: var(--table-zebra);
            }

            /* Images */
            img {
              max-width: 100%;
              height: auto;
              border-radius: 6px;
              margin: 8px 0;
            }

            /* Mermaid */
            .mermaid-wrap {
              margin: 20px 0;
              padding: 18px;
              border: 1px solid var(--border-color);
              border-radius: 8px;
              background-color: var(--code-bg);
              overflow-x: auto;
              display: flex;
              justify-content: center;
              align-items: center;
            }
            .mermaid {
              display: flex;
              justify-content: center;
              width: 100%;
            }
            .mermaid svg {
              max-width: 100%;
              height: auto;
            }
            .mermaid-error {
              padding: 12px;
              background: rgba(224, 108, 117, 0.1);
              border: 1px solid #e06c75;
              border-radius: 6px;
              color: #e06c75;
              font-family: var(--font-mono);
              font-size: 12px;
              width: 100%;
            }
            .mermaid-error-title {
              font-weight: 600;
              margin-bottom: 6px;
            }
          </style>
        </head>
        <body class="\(isDark ? "dark" : "light")">
          <div id="content" class="markdown-body"></div>

          <script nonce="\(nonce)">
            window.isDarkMode = \(isDark ? "true" : "false");

            function escapeHtml(str) {
              return String(str).replace(/&/g, "&amp;").replace(/</g, "&lt;").replace(/>/g, "&gt;");
            }

            let librariesConfigured = false;
            function setupLibraries() {
              if (librariesConfigured) return;
              if (typeof mermaid !== 'undefined') {
                mermaid.initialize({
                  startOnLoad: false,
                  theme: window.isDarkMode ? 'dark' : 'default',
                  securityLevel: 'strict',
                  flowchart: { htmlLabels: false },
                  fontFamily: '-apple-system, BlinkMacSystemFont, "Segoe UI", sans-serif'
                });
              }

              if (typeof marked !== 'undefined') {
                marked.use({
                  gfm: true,
                  breaks: true,
                  renderer: {
                    code({ text, lang }) {
                      if (lang === 'mermaid') {
                        return `<div class="mermaid-wrap"><div class="mermaid">${escapeHtml(text)}</div></div>`;
                      }
                      let highlighted = text;
                      if (typeof hljs !== 'undefined') {
                        if (lang && hljs.getLanguage(lang)) {
                          try {
                            highlighted = hljs.highlight(text, { language: lang, ignoreIllegals: true }).value;
                          } catch (e) {
                            highlighted = escapeHtml(text);
                          }
                        } else {
                          try {
                            highlighted = hljs.highlightAuto(text).value;
                          } catch (e) {
                            highlighted = escapeHtml(text);
                          }
                        }
                      } else {
                        highlighted = escapeHtml(text);
                      }
                      const langLabel = lang || 'text';
                      const rawLines = text.split('\\n');
                      if (rawLines.length > 1 && rawLines[rawLines.length - 1] === '') rawLines.pop();
                      let codeBodyHtml = '';
                      if (rawLines.length > 1) {
                        const lineNums = rawLines.map((_, i) => i + 1).join('\\n');
                        codeBodyHtml = `<div class="code-with-lines"><pre class="line-numbers-pre">${lineNums}</pre><pre class="code-pre"><code class="hljs ${lang ? 'language-' + escapeHtml(lang) : ''}">${highlighted}</code></pre></div>`;
                      } else {
                        codeBodyHtml = `<div class="code-with-lines"><pre class="code-pre"><code class="hljs ${lang ? 'language-' + escapeHtml(lang) : ''}">${highlighted}</code></pre></div>`;
                      }
                      return `<div class="code-container"><div class="code-header"><span class="code-lang">${escapeHtml(langLabel)}</span><button class="copy-btn">Copy</button></div>${codeBodyHtml}</div>`;
                    }
                  }
                });
                librariesConfigured = true;
              }
            }

            function processAlerts(html) {
              return html.replace(/<blockquote>\\s*<p>\\s*\\[!(NOTE|TIP|IMPORTANT|WARNING|CAUTION)\\]\\s*<br>([\\s\\S]*?)<\\/blockquote>/gi, (match, type, content) => {
                const t = type.toUpperCase();
                const icons = { NOTE: 'ℹ️', TIP: '💡', IMPORTANT: '❗', WARNING: '⚠️', CAUTION: '🛑' };
                return `<div class="markdown-alert markdown-alert-${t.toLowerCase()}"><div class="markdown-alert-title"><span>${icons[t] || 'ℹ️'}</span> ${t}</div><div class="markdown-alert-body"><p>${content}</div></div>`;
              });
            }

            let diagramCounter = 0;
            async function renderMermaidDiagrams() {
              if (typeof mermaid === 'undefined') return;
              const nodes = document.querySelectorAll('.mermaid:not([data-processed="true"])');
              for (const node of nodes) {
                node.setAttribute('data-processed', 'true');
                const code = node.textContent;
                const id = 'mermaid-diag-' + (++diagramCounter);
                try {
                  const { svg } = await mermaid.render(id, code);
                  node.innerHTML = DOMPurify.sanitize(svg);
                } catch (err) {
                  node.innerHTML = `<div class="mermaid-error"><div class="mermaid-error-title">⚠️ Mermaid Syntax Error</div><pre>${escapeHtml(err.message || String(err))}</pre></div>`;
                  const tempEl = document.getElementById('d' + id);
                  if (tempEl) tempEl.remove();
                }
              }
            }

            window.copyCode = function(button) {
              const container = button.closest('.code-container');
              const codeEl = container.querySelector('pre.code-pre code') || container.querySelector('code');
              if (codeEl) {
                const text = codeEl.innerText || codeEl.textContent;
                navigator.clipboard.writeText(text).then(() => {
                  button.textContent = 'Copied!';
                  setTimeout(() => { button.textContent = 'Copy'; }, 2000);
                });
              }
            };

            document.getElementById('content').addEventListener('click', function(event) {
              const button = event.target.closest('.copy-btn');
              if (button) window.copyCode(button);
            });

            window.setDarkMode = function(isDark) {
              window.isDarkMode = isDark;
              document.body.className = isDark ? 'dark' : 'light';
              if (typeof mermaid !== 'undefined') {
                mermaid.initialize({
                  startOnLoad: false,
                  theme: isDark ? 'dark' : 'default',
                  securityLevel: 'strict',
                  flowchart: { htmlLabels: false }
                });
              }
            };

            function renderPlainFallback(contentEl, rawMarkdown, errorMessage) {
              const bootErrors = (window.__kouenBootErrors || []);
              const allErrors = errorMessage ? bootErrors.concat([errorMessage]) : bootErrors;
              const banner = allErrors.length
                ? '<div style="padding:10px 16px;background:rgba(224,108,117,0.12);border-bottom:1px solid #e06c75;color:#e06c75;font-family:var(--font-mono);font-size:11px;white-space:pre-wrap;">⚠️ Preview renderer error — showing raw text.\\n' + escapeHtml(allErrors.join('\\n')) + '</div>'
                : '';
              contentEl.innerHTML = banner + '<pre style="padding:16px;white-space:pre-wrap;font-family:var(--font-mono);font-size:13px;color:var(--text-primary);">' + escapeHtml(rawMarkdown) + '</pre>';
            }

            window.renderMarkdown = async function(rawMarkdown) {
              const contentEl = document.getElementById('content');
              if (!contentEl) return;
              if (!rawMarkdown) {
                contentEl.innerHTML = '';
                return;
              }
              try {
                setupLibraries();
                if (typeof marked === 'undefined') {
                  renderPlainFallback(contentEl, rawMarkdown, 'marked.js did not load');
                  return;
                }
                let html = marked.parse(rawMarkdown);
                html = processAlerts(html);
                contentEl.innerHTML = DOMPurify.sanitize(html, { USE_PROFILES: { html: true } });
                await renderMermaidDiagrams();
              } catch (e) {
                console.error('renderMarkdown error:', e);
                renderPlainFallback(contentEl, rawMarkdown, String((e && e.message) || e));
              }
            };

            function init() {
              const initial = \(encodedMarkdown);
              if (initial !== undefined && initial !== null) {
                window.renderMarkdown(initial);
              }
            }

            if (document.readyState === 'loading') {
              document.addEventListener('DOMContentLoaded', init);
            } else {
              init();
            }
          </script>
        </body>
        </html>
        """
    }
}

@MainActor
private final class MarkdownWeakScriptMessageHandler: NSObject, WKScriptMessageHandler {
    private weak var handler: WKScriptMessageHandler?

    init(_ handler: WKScriptMessageHandler) {
        self.handler = handler
    }

    func userContentController(_ userContentController: WKUserContentController, didReceive message: WKScriptMessage) {
        handler?.userContentController(userContentController, didReceive: message)
    }
}
