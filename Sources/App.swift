import UIKit
import WebKit

@main
final class AppDelegate: UIResponder, UIApplicationDelegate {
    var window: UIWindow?
    private let remote = RemoteController()

    func application(_ app: UIApplication,
                     didFinishLaunchingWithOptions o: [UIApplication.LaunchOptionsKey: Any]?) -> Bool {
        let w = UIWindow(frame: UIScreen.main.bounds)
        w.rootViewController = remote
        w.makeKeyAndVisible()
        window = w
        return true
    }
    func applicationWillEnterForeground(_ a: UIApplication) { remote.resume() }
    func applicationDidEnterBackground(_ a: UIApplication) { remote.pause() }
}

/// WKUserContentController giữ chặt handler, nên đi qua lớp trung gian này.
final class Relay: NSObject, WKScriptMessageHandler {
    weak var to: RemoteController?
    func userContentController(_ c: WKUserContentController, didReceive m: WKScriptMessage) {
        if let a = m.body as? [Any], let n = a.first as? String { to?.call(n, Array(a.dropFirst())) }
    }
}

final class RemoteController: UIViewController, WKNavigationDelegate {
    private var web: WKWebView!
    private let store = UserDefaults.standard
    private var tvs: [[String: Any]] = []
    private var current = ""
    private var link: TvLink?
    private var scan: Scan?
    private let voice = Voice()
    private let tap = UIImpactFeedbackGenerator(style: .light)
    private var ready = false
    private let bg = UIColor(red: 0x23 / 255, green: 0x29 / 255, blue: 0x2c / 255, alpha: 1)

    override var preferredStatusBarStyle: UIStatusBarStyle { .lightContent }

    override func viewDidLoad() {
        super.viewDidLoad()
        view.backgroundColor = bg
        if let d = store.data(forKey: "tvs"),
           let a = (try? JSONSerialization.jsonObject(with: d)) as? [[String: Any]] { tvs = a }
        current = store.string(forKey: "current") ?? ""

        let c = WKWebViewConfiguration()
        let relay = Relay()
        relay.to = self
        c.userContentController.add(relay, name: "n")
        c.userContentController.addUserScript(WKUserScript(source: """
            window.IOS=true;
            window.N=new Proxy({},{get:function(t,k){return function(){
            webkit.messageHandlers.n.postMessage([String(k)].concat([].slice.call(arguments)))}}});
            document.addEventListener('touchstart',function(){},{passive:true});
            """, injectionTime: .atDocumentStart, forMainFrameOnly: true))
        web = WKWebView(frame: .zero, configuration: c)
        web.navigationDelegate = self
        web.isOpaque = false
        web.backgroundColor = bg
        web.scrollView.backgroundColor = bg
        web.scrollView.isScrollEnabled = false
        web.scrollView.contentInsetAdjustmentBehavior = .never
        web.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(web)
        // Dải dưới cùng (vạch Home) trùng màu với thanh chuyển màn
        let foot = UIView()
        foot.backgroundColor = UIColor(red: 0x0e / 255, green: 0x12 / 255, blue: 0x14 / 255, alpha: 1)
        foot.translatesAutoresizingMaskIntoConstraints = false
        view.insertSubview(foot, belowSubview: web)
        let bottom = web.bottomAnchor.constraint(equalTo: view.safeAreaLayoutGuide.bottomAnchor)
        bottom.priority = .defaultHigh
        NSLayoutConstraint.activate([
            web.topAnchor.constraint(equalTo: view.safeAreaLayoutGuide.topAnchor),
            web.leadingAnchor.constraint(equalTo: view.leadingAnchor),
            web.trailingAnchor.constraint(equalTo: view.trailingAnchor),
            web.bottomAnchor.constraint(lessThanOrEqualTo: view.keyboardLayoutGuide.topAnchor),
            bottom,
            foot.topAnchor.constraint(equalTo: view.safeAreaLayoutGuide.bottomAnchor),
            foot.bottomAnchor.constraint(equalTo: view.bottomAnchor),
            foot.leadingAnchor.constraint(equalTo: view.leadingAnchor),
            foot.trailingAnchor.constraint(equalTo: view.trailingAnchor)
        ])
        voice.onListen = { [weak self] in self?.emit("listen", true) }
        voice.onFail = { [weak self] in self?.emit("error", "novoice") }
        voice.onText = { [weak self] t in
            self?.emit("listen", false)
            if !t.isEmpty { self?.emit("voice", t) }
        }
        if let u = Bundle.main.url(forResource: "index", withExtension: "html") {
            web.loadFileURL(u, allowingReadAccessTo: u.deletingLastPathComponent())
        }
    }

    func webView(_ w: WKWebView, decidePolicyFor a: WKNavigationAction,
                 decisionHandler: @escaping (WKNavigationActionPolicy) -> Void) {
        decisionHandler(a.request.url?.isFileURL == true ? .allow : .cancel)
    }
    func webViewWebContentProcessDidTerminate(_ w: WKWebView) { w.reload() }

    func resume() { if ready { connect() } }
    func pause() { link?.stop(); link = nil }

    private func emit(_ type: String, _ data: Any) {
        guard let d = try? JSONSerialization.data(withJSONObject: [data]),
              let s = String(data: d, encoding: .utf8) else { return }
        web.evaluateJavaScript("window.onNative&&onNative('\(type)',\(s)[0]);0", completionHandler: nil)
    }

    private func index(_ k: String, _ v: String) -> Int? {
        v.isEmpty ? nil : tvs.firstIndex { $0[k] as? String == v }
    }

    private func save() {
        if let d = try? JSONSerialization.data(withJSONObject: tvs) { store.set(d, forKey: "tvs") }
        store.set(current, forKey: "current")
        pushTvs()
    }

    private func pushTvs() {
        let l = tvs.map { t -> [String: String] in
            ["id": t["id"] as? String ?? "", "ip": t["ip"] as? String ?? "", "name": t["name"] as? String ?? "",
             "mac": (t["macs"] as? [String])?.first ?? ""]
        }
        emit("tvs", ["list": l, "current": current] as [String: Any])
    }

    private func connect() {
        pause()
        guard let i = index("id", current) else { emit("state", "none"); return }
        let id = current, l = TvLink(tv: tvs[i])
        link = l
        l.onState = { [weak self, weak l] s in if let l = l, self?.link === l { self?.emit("state", s) } }
        l.emit = { [weak self, weak l] t, d in if let l = l, self?.link === l { self?.emit(t, d) } }
        l.onSaved = { [weak self] n in
            guard let self = self, let i = self.index("id", id) else { return }
            for k in ["key", "pin", "macs", "ip", "unsigned"] where n[k] != nil { self.tvs[i][k] = n[k] }
            self.save()
        }
        l.start()
    }

    private func startScan() {
        if scan != nil { return }
        guard let my = Scan.myIp() else {
            emit("found", ["list": [Any](), "wifi": false] as [String: Any])
            return
        }
        let s = Scan { [weak self] ips in
            self?.scan = nil
            let l = ips.map { ["ip": $0, "name": "Tivi LG", "uuid": ""] }
            self?.emit("found", ["list": l, "wifi": true] as [String: Any])
        }
        scan = s
        s.start(my)
    }

    private func isIp(_ s: String) -> Bool {
        s.range(of: #"^\d{1,3}(\.\d{1,3}){3}$"#, options: .regularExpression) != nil
    }

    func call(_ name: String, _ a: [Any]) {
        func s(_ i: Int) -> String { i < a.count ? (a[i] as? String ?? "") : "" }
        func n(_ i: Int) -> Int { i < a.count ? (a[i] as? NSNumber)?.intValue ?? 0 : 0 }
        switch name {
        case "ready":
            ready = true
            if let d = store.string(forKey: "order") { emit("order", d) }
            pushTvs()
            connect()
        case "saveOrder": store.set(s(0), forKey: "order")
        case "scan": startScan()
        case "add":
            guard isIp(s(0)) else { return }
            if let i = index("ip", s(0)) {
                current = tvs[i]["id"] as? String ?? ""
            } else {
                current = UUID().uuidString
                tvs.append(["id": current, "ip": s(0), "name": s(1)])
            }
            save()
            connect()
        case "select":
            current = s(0)
            save()
            connect()
        case "edit":
            guard let i = index("id", s(0)) else { return }
            tvs[i]["name"] = s(1)
            if isIp(s(2)) { tvs[i]["ip"] = s(2) }
            if Wake.parse(s(3)) != nil, (tvs[i]["macs"] as? [String])?.first != s(3) { tvs[i]["macs"] = [s(3)] }
            save()
            if s(0) == current { connect() }
        case "remove":
            tvs.removeAll { $0["id"] as? String == s(0) }
            let was = s(0) == current
            if was { current = tvs.first?["id"] as? String ?? "" }
            save()
            if was { connect() }
        case "repair":
            guard let i = index("id", current) else { return }
            for k in ["key", "pin", "unsigned"] { tvs[i][k] = nil }
            save()
            connect()
        case "retry": link?.retry()
        case "power": link?.power()
        case "press": if s(0).range(of: "^[A-Z0-9_]+$", options: .regularExpression) != nil { link?.press(s(0)) }
        case "move": link?.mouse("type:move\ndx:\(n(0))\ndy:\(n(1))\ndown:0\n\n")
        case "scroll": link?.mouse("type:scroll\ndx:0\ndy:\(n(0))\n\n")
        case "click": link?.mouse("type:click\n\n")
        case "launch": link?.request("launch", "system.launcher/launch", ["id": s(0)])
        case "input": link?.request("input", "tv/switchInput", ["inputId": s(0)])
        case "text": link?.request("text", "com.webos.service.ime/insertText", ["text": s(0), "replace": false])
        case "erase": link?.request("text", "com.webos.service.ime/deleteCharacters", ["count": 1])
        case "enter": link?.request("text", "com.webos.service.ime/sendEnterKey")
        case "youtube":
            var ok = CharacterSet.alphanumerics
            ok.formIntersection(CharacterSet(charactersIn: Unicode.Scalar(0)...Unicode.Scalar(127)))
            let q = s(0).addingPercentEncoding(withAllowedCharacters: ok) ?? ""
            link?.request("launch", "system.launcher/launch", ["id": "youtube.leanback.v4",
                "params": ["contentTarget": "https://www.youtube.com/tv?launch=search&q=" + q]])
        case "voice": voice.toggle()
        case "haptic": tap.impactOccurred()
        default: break
        }
    }
}
