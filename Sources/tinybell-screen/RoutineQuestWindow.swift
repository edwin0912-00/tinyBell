#if canImport(AppKit)
import AppKit
import WebKit
import TinyBellCore

/// The routine is a normal, dismissible child-facing window. Only the native
/// daemon can confirm that time elapsed or that a step was self-reported.
/// No arbitrary navigation, network loads, or generic native command bridge.
final class RoutineQuestWindow: NSObject, NSWindowDelegate, WKNavigationDelegate, WKScriptMessageHandler {
    var onStep: ((String, String) -> Void)?
    var onFamily: (() -> Void)?
    var onVisibilityChange: (() -> Void)?
    private var window: NSWindow?
    private var web: WKWebView?
    private var loaded = false
    private var snapshot: RoutineSnapshot?
    private var connected = false
    private var error: String?
    private var covered = false
    private var lastAuto: String?
    private let assetRoot: URL
    override init() {
        assetRoot = URL(fileURLWithPath: "/Library/Application Support/tinybell/quest", isDirectory: true)
        super.init()
    }
#if ROUTINE_QA
    private var invisibleQA = false
    init(testAssetRoot: URL) { assetRoot = testAssetRoot; super.init(); invisibleQA = true }
    func qaEvaluate(_ code: String, completion: @escaping (Any?, Error?) -> Void) { web?.evaluateJavaScript(code, completionHandler: completion) }
    func qaSnapshot(completion: @escaping (NSImage?, Error?) -> Void) { web?.takeSnapshot(with: nil, completionHandler: completion) }
#endif
    var visible: Bool { window?.isVisible == true }
    var hasFocus: Bool { window?.isKeyWindow == true }

    func update(_ snapshot: RoutineSnapshot?, connected: Bool, covered: Bool, error: String? = nil, acknowledge: Bool = false) {
        self.snapshot = snapshot ?? self.snapshot
        self.connected = connected && snapshot != nil
        self.covered = covered
        if acknowledge || !connected || error != nil { self.error = error }
        if let w = window { w.level = covered ? NSWindow.Level(rawValue: NSWindow.Level.screenSaver.rawValue + 1) : .normal }
        if visible { deliver(acknowledge: acknowledge) }
        if connected, !covered, let value = snapshot, value.plan.enabled, value.current != nil, value.requiredPending > 0, !value.released {
            let key = value.day + ":" + (value.currentSection ?? "")
            if key != lastAuto {
                lastAuto = key
                if !visible { show(activate: false) }
            }
        }
    }

    func show(activate: Bool = true) {
        if window == nil { build() }
        guard let w = window else { return }
        w.level = covered ? NSWindow.Level(rawValue: NSWindow.Level.screenSaver.rawValue + 1) : .normal
        if let snapshot = snapshot, let section = snapshot.currentSection { lastAuto = snapshot.day + ":" + section }
        if activate { NSApp.activate(ignoringOtherApps: true); w.makeKeyAndOrderFront(nil) }
        else { w.orderFrontRegardless() }
        deliver(acknowledge: false)
        onVisibilityChange?()
    }
    func hide() { window?.orderOut(nil); onVisibilityChange?() }
    func windowDidBecomeKey(_ notification: Notification) { onVisibilityChange?() }
    func windowDidResignKey(_ notification: Notification) { onVisibilityChange?() }
    func windowWillClose(_ notification: Notification) { DispatchQueue.main.async { [weak self] in self?.onVisibilityChange?() } }

    private func build() {
        let area = NSScreen.main?.visibleFrame ?? NSRect(x: 0, y: 0, width: 1024, height: 700)
        let width = min(1180, area.width - 28), height = min(850, area.height - 28)
        let w = NSWindow(contentRect: NSRect(x: area.midX - width/2, y: area.midY - height/2, width: width, height: height),
                         styleMask: [.titled, .closable, .resizable, .miniaturizable], backing: .buffered, defer: false)
        w.title = "Дім турботи · tinyBell"
#if ROUTINE_QA
        if invisibleQA { w.alphaValue = 0; w.ignoresMouseEvents = true }
#endif
        w.isReleasedWhenClosed = false
        w.minSize = NSSize(width: 580, height: 500)
        w.delegate = self
        w.collectionBehavior = [.fullScreenAuxiliary]
        let configuration = WKWebViewConfiguration()
        configuration.websiteDataStore = .nonPersistent()
        configuration.userContentController.add(self, name: "routine")
        let view = WKWebView(frame: NSRect(origin: .zero, size: NSSize(width: width, height: height)), configuration: configuration)
        view.navigationDelegate = self
        view.autoresizingMask = [.width, .height]
        w.contentView = view; window = w; web = view
        let url = assetRoot.appendingPathComponent("index.html")
        if FileManager.default.fileExists(atPath: url.path) {
            view.loadFileURL(url, allowingReadAccessTo: assetRoot)
        } else {
            view.loadHTMLString("<html lang='uk'><meta charset='utf-8'><body style='font:18px -apple-system,sans-serif;padding:32px'><h2>Розпорядок недоступний</h2><p>Повідом батьків: файли квесту не встановлено.</p></body></html>", baseURL: nil)
        }
    }

    func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) { loaded = true; deliver(acknowledge: false) }
    func webView(_ webView: WKWebView, decidePolicyFor navigationAction: WKNavigationAction,
                 decisionHandler: @escaping (WKNavigationActionPolicy) -> Void) {
        guard let url = navigationAction.request.url else { decisionHandler(.cancel); return }
        let local = url.isFileURL && url.standardizedFileURL == assetRoot.appendingPathComponent("index.html").standardizedFileURL
        decisionHandler(local || url.absoluteString == "about:blank" ? .allow : .cancel)
    }
    func userContentController(_ userContentController: WKUserContentController, didReceive message: WKScriptMessage) {
        guard message.name == "routine", message.frameInfo.isMainFrame,
              let body = message.body as? [String: Any], let action = body["action"] as? String else { return }
        if action == "family" { onFamily?(); return }
        if action == "later" { hide(); return }
        guard connected, ["start", "finish"].contains(action), let key = body["key"] as? String,
              key.utf8.count <= 81, key == snapshot?.current?.key else { return }
        onStep?(action, key)
    }
    private func deliver(acknowledge: Bool) {
        guard loaded, let web = web else { return }
        let object: Any
        if let s = snapshot, let bytes = try? JSONEncoder().encode(s), let value = try? JSONSerialization.jsonObject(with: bytes) { object = value }
        else { object = NSNull() }
        let args: [Any] = [object, connected, error ?? "", acknowledge]
        guard let data = try? JSONSerialization.data(withJSONObject: args), let json = String(data: data, encoding: .utf8) else { return }
        web.evaluateJavaScript("window.Quest && window.Quest.receive.apply(null, \(json))", completionHandler: nil)
    }
}
#endif
