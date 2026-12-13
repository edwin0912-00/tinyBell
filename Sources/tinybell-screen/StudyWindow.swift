#if canImport(AppKit)
import AppKit
import WebKit
import TinyBellCore

/// A dismissible child-facing reader and quiz. It only submits the child's
/// written response and selected option indexes; correctness stays in the store.
final class StudyWindow: NSObject, NSWindowDelegate, WKNavigationDelegate, WKScriptMessageHandler {
    var onSubmit: ((String, Int, String, [Int]) -> Void)?
    var onFamily: (() -> Void)?
    var onVisibilityChange: (() -> Void)?

    private var window: NSWindow?
    private var web: WKWebView?
    private var loaded = false
    private var snapshot: StudyChildView?
    private var connected = false
    private var error: String?
    private var covered = false
    private let assetRoot: URL
    override init() {
        assetRoot = URL(fileURLWithPath: "/Library/Application Support/tinybell/quest", isDirectory: true)
        super.init()
    }
#if STUDY_QA
    private var invisibleQA = false
    init(testAssetRoot: URL) { assetRoot = testAssetRoot; super.init(); invisibleQA = true }
    func qaEvaluate(_ code: String, completion: @escaping (Any?, Error?) -> Void) { web?.evaluateJavaScript(code, completionHandler: completion) }
    func qaSnapshot(completion: @escaping (NSImage?, Error?) -> Void) { web?.takeSnapshot(with: nil, completionHandler: completion) }
#endif

    private static let maximumWrittenBytes = 4_000
    private static let maximumQuestions = 12
    private static let maximumOptions = 6

    var isVisible: Bool { window?.isVisible == true }

    func update(_ snapshot: StudyChildView?, connected: Bool, covered: Bool,
                error: String? = nil, acknowledge: Bool = false) {
        // A successful nil snapshot means the parent cleared the task. Only
        // a genuine disconnect retains the existing reading/draft context.
        if connected { self.snapshot = snapshot }
        else if let snapshot = snapshot { self.snapshot = snapshot }
        self.connected = connected
        self.covered = covered
        self.error = error
        if let window = window {
            window.level = covered ? Self.coveredLevel : .normal
        }
        if isVisible { deliver(acknowledge: acknowledge) }
    }

    func show(activate: Bool = true) {
        if window == nil { build() }
        guard let window = window else { return }
        window.level = covered ? Self.coveredLevel : .normal
        if activate {
            NSApp.activate(ignoringOtherApps: true)
            window.makeKeyAndOrderFront(nil)
        } else {
            window.orderFrontRegardless()
        }
        deliver(acknowledge: false)
        onVisibilityChange?()
    }

    func hide() {
        window?.orderOut(nil)
        onVisibilityChange?()
    }

    func windowDidBecomeKey(_ notification: Notification) { onVisibilityChange?() }
    func windowDidResignKey(_ notification: Notification) { onVisibilityChange?() }
    func windowWillClose(_ notification: Notification) {
        DispatchQueue.main.async { [weak self] in self?.onVisibilityChange?() }
    }

    private static let coveredLevel = NSWindow.Level(rawValue: NSWindow.Level.screenSaver.rawValue + 1)

    private func build() {
        let area = NSScreen.main?.visibleFrame ?? NSRect(x: 0, y: 0, width: 1024, height: 700)
        let width = min(1120, max(360, area.width - 24))
        let height = min(820, max(340, area.height - 24))
        let window = NSWindow(
            contentRect: NSRect(x: area.midX - width / 2, y: area.midY - height / 2, width: width, height: height),
            styleMask: [.titled, .closable, .resizable, .miniaturizable],
            backing: .buffered,
            defer: false
        )
        window.title = "Навчання · Дім турботи"
#if STUDY_QA
        if invisibleQA { window.alphaValue = 0; window.ignoresMouseEvents = true }
#endif
        window.isReleasedWhenClosed = false
        window.minSize = NSSize(width: 360, height: 320)
        window.delegate = self
        window.collectionBehavior = [.fullScreenAuxiliary]

        let configuration = WKWebViewConfiguration()
        configuration.websiteDataStore = .nonPersistent()
        configuration.userContentController.add(self, name: "study")
        let view = WKWebView(frame: NSRect(origin: .zero, size: NSSize(width: width, height: height)),
                             configuration: configuration)
        view.navigationDelegate = self
        view.autoresizingMask = [.width, .height]
        window.contentView = view
        self.window = window
        web = view

        let url = assetRoot.appendingPathComponent("study.html")
        if FileManager.default.fileExists(atPath: url.path) {
            view.loadFileURL(url, allowingReadAccessTo: assetRoot)
        } else {
            view.loadHTMLString("""
                <!doctype html><html lang="uk"><meta charset="utf-8">
                <meta name="viewport" content="width=device-width,initial-scale=1">
                <body style="font:18px -apple-system,sans-serif;background:#f4f0e5;color:#25382f;padding:32px">
                <h1>Навчальний текст поки недоступний</h1>
                <p>Попроси Опікуна 1 або Опікуна 2 допомогти перевірити tinyBell.</p>
                <button id="family" style="font:inherit;padding:12px 18px">Потрібна допомога?</button>
                <script>
                document.getElementById('family').addEventListener('click',function(){
                  window.webkit.messageHandlers.study.postMessage({action:'family'});
                });
                </script></body></html>
                """, baseURL: nil)
        }
    }

    func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
        loaded = true
        deliver(acknowledge: false)
    }

    func webView(_ webView: WKWebView, decidePolicyFor navigationAction: WKNavigationAction,
                 decisionHandler: @escaping (WKNavigationActionPolicy) -> Void) {
        guard let url = navigationAction.request.url else {
            decisionHandler(.cancel)
            return
        }
        let studyPage = assetRoot.appendingPathComponent("study.html").standardizedFileURL
        let isAllowedLocalPage = url.isFileURL && url.standardizedFileURL == studyPage
        decisionHandler(isAllowedLocalPage || url.absoluteString == "about:blank" ? .allow : .cancel)
    }

    func userContentController(_ userContentController: WKUserContentController, didReceive message: WKScriptMessage) {
        guard message.name == "study", message.frameInfo.isMainFrame,
              let body = message.body as? [String: Any],
              let action = body["action"] as? String else { return }

        if action == "family" {
            onFamily?()
            return
        }
        guard action == "submit", connected, let snapshot = snapshot,
              snapshot.questions.count <= Self.maximumQuestions,
              snapshot.questions.allSatisfy({ (2...Self.maximumOptions).contains($0.options.count) }),
              snapshot.phase == .reading || snapshot.phase == .retry,
              let id = body["id"] as? String, id.utf8.count <= 80, id == snapshot.id,
              let revision = body["revision"] as? Int, revision == snapshot.revision,
              let written = body["written"] as? String,
              written.utf8.count <= Self.maximumWrittenBytes,
              let rawSelections = body["selections"] as? [Int],
              rawSelections.count == snapshot.questions.count else { return }

        for (index, selected) in rawSelections.enumerated() {
            let options = snapshot.questions[index].options
            guard options.count <= Self.maximumOptions,
                  options.indices.contains(selected) else { return }
        }
        onSubmit?(id, revision, written, rawSelections)
    }

    private func deliver(acknowledge: Bool) {
        guard loaded, let web = web else { return }
        let object: Any
        if let snapshot = snapshot,
           let bytes = try? JSONEncoder().encode(snapshot),
           let value = try? JSONSerialization.jsonObject(with: bytes) {
            object = value
        } else {
            object = NSNull()
        }
        let args: [Any] = [object, connected, error ?? "", acknowledge]
        guard let data = try? JSONSerialization.data(withJSONObject: args),
              let json = String(data: data, encoding: .utf8) else { return }
        web.evaluateJavaScript("window.Study && window.Study.receive.apply(null, \(json))", completionHandler: nil)
    }
}
#endif
