import Foundation
import CryptoKit
import Security

/// Giữ kết nối với một tivi LG webOS: ghép nối, gửi phím, tự nối lại, bật/tắt.
/// Mọi thứ chạy trên luồng chính.
final class TvLink: NSObject, URLSessionWebSocketDelegate {
    var onState: (String) -> Void = { _ in }
    var onSaved: ([String: Any]) -> Void = { _ in }
    var emit: (String, Any) -> Void = { _, _ in }

    private(set) var tv: [String: Any]
    private var session: URLSession!
    private var main: URLSessionWebSocketTask?
    private var pointer: URLSessionWebSocketTask?
    private var usedTls = true
    private var tryPlain = false
    private var seenPin: String?
    private var certBad = false
    private var stopped = false, connected = false, standby = false, halted = false
    private var prompted = false, wasConnected = false
    private var fails = 0, seq = 0, attempt = 0
    private var state = ""
    private var lastRx = Date()
    private var wakingUntil = Date.distantPast
    private var pinger: Timer?
    private var retryWork: DispatchWorkItem?

    private static let perms = ["LAUNCH", "LAUNCH_WEBAPP", "APP_TO_APP", "CLOSE", "TEST_OPEN", "TEST_PROTECTED",
        "CONTROL_AUDIO", "CONTROL_DISPLAY", "CONTROL_INPUT_JOYSTICK", "CONTROL_INPUT_MEDIA_RECORDING",
        "CONTROL_INPUT_MEDIA_PLAYBACK", "CONTROL_INPUT_TV", "CONTROL_POWER", "CONTROL_TV_SCREEN", "READ_APP_STATUS",
        "READ_CURRENT_CHANNEL", "READ_INPUT_DEVICE_LIST", "READ_NETWORK_STATE", "READ_RUNNING_APPS",
        "READ_TV_CHANNEL_LIST", "WRITE_NOTIFICATION_TOAST", "READ_POWER_STATE", "READ_COUNTRY_INFO",
        "CONTROL_INPUT_TEXT", "CONTROL_MOUSE_AND_KEYBOARD", "READ_INSTALLED_APPS", "READ_SETTINGS"]

    init(tv: [String: Any]) {
        self.tv = tv
        super.init()
        let c = URLSessionConfiguration.ephemeral
        c.waitsForConnectivity = false
        c.allowsCellularAccess = false
        session = URLSession(configuration: c, delegate: self, delegateQueue: .main)
    }

    private var ip: String { tv["ip"] as? String ?? "" }
    private var pin: String? { nonEmpty(tv["pin"]) }
    private var key: String? { nonEmpty(tv["key"]) }
    private var unsigned: Bool { tv["unsigned"] as? Bool ?? false }
    private var waking: Bool { Date() < wakingUntil }
    private func nonEmpty(_ v: Any?) -> String? {
        guard let s = v as? String, !s.isEmpty else { return nil }
        return s
    }
    private func put(_ k: String, _ v: Any) { tv[k] = v; if !stopped { onSaved(tv) } }
    private func set(_ s: String) {
        if stopped || s == state { return }
        state = s
        onState(s)
    }

    func start() {
        pinger = Timer.scheduledTimer(withTimeInterval: 4, repeats: true) { [weak self] _ in self?.tick() }
        connect()
    }

    func stop() {
        stopped = true
        pinger?.invalidate()
        retryWork?.cancel()
        main?.cancel(with: .goingAway, reason: nil)
        pointer?.cancel(with: .goingAway, reason: nil)
        main = nil
        pointer = nil
        session.invalidateAndCancel()
    }

    func retry() {
        halted = false
        if main == nil { schedule(0) }
    }

    private func tick() {
        guard connected, let m = main else { return }
        if standby && !waking { set("standby") }
        if Date().timeIntervalSince(lastRx) > 13 { drop(m); return }
        m.sendPing { [weak self, weak m] err in
            DispatchQueue.main.async {
                guard let self = self, let m = m, self.main === m else { return }
                if err == nil { self.lastRx = Date() } else { self.drop(m) }
            }
        }
        pointer?.sendPing { _ in }
    }

    private func schedule(_ s: Double) {
        retryWork?.cancel()
        let w = DispatchWorkItem { [weak self] in self?.connect() }
        retryWork = w
        DispatchQueue.main.asyncAfter(deadline: .now() + s, execute: w)
    }

    // MARK: Kết nối

    private func connect() {
        if stopped || halted || main != nil { return }
        if !waking && fails < 2 { set("connecting") }
        usedTls = !tryPlain
        prompted = false
        wasConnected = false
        certBad = false
        guard let url = URL(string: usedTls ? "wss://\(ip):3001/" : "ws://\(ip):3000/") else { return }
        let t = session.webSocketTask(with: url)
        t.maximumMessageSize = 16 * 1024 * 1024
        main = t
        attempt += 1
        let a = attempt
        t.resume()
        // Lần đầu iPhone còn hỏi quyền mạng nội bộ nên chờ lâu hơn một chút
        DispatchQueue.main.asyncAfter(deadline: .now() + 4) { [weak self] in
            guard let self = self, self.attempt == a, self.main === t, t.closeCode == .invalid,
                  !self.opened else { return }
            self.drop(t)
        }
        opened = false
    }
    private var opened = false

    private func drop(_ t: URLSessionWebSocketTask) {
        guard main === t else {
            if pointer === t { pointerLost() }
            return
        }
        main = nil
        t.cancel()
        let p = pointer
        pointer = nil
        p?.cancel()
        connected = false
        standby = false
        if stopped || halted { return }
        if certBad {
            halted = true
            set("certchanged")
            return
        }
        if wasConnected { fails = 0; schedule(0.25); return }
        // Tivi đời cũ chỉ mở cổng 3000. Đã từng nối mã hoá thì không hạ cấp.
        if pin == nil && !opened {
            tryPlain.toggle()
            if tryPlain { schedule(0); return }
        }
        fails += 1
        if waking { set("waking") } else if fails >= 2 { set("offline") }
        schedule(waking ? 0.7 : min(5, 0.6 * Double(fails)))
    }

    func urlSession(_ s: URLSession, webSocketTask t: URLSessionWebSocketTask, didOpenWithProtocol p: String?) {
        if t === main { opened = true; register(t) }
        receive(t)
    }
    func urlSession(_ s: URLSession, webSocketTask t: URLSessionWebSocketTask,
                    didCloseWith c: URLSessionWebSocketTask.CloseCode, reason: Data?) { drop(t) }
    func urlSession(_ s: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        if let t = task as? URLSessionWebSocketTask { drop(t) }
    }

    /// Tivi dùng chứng chỉ tự ký: ghi nhớ ở lần ghép nối đầu, lần sau khác đi thì từ chối.
    func urlSession(_ s: URLSession, task: URLSessionTask, didReceive ch: URLAuthenticationChallenge,
                    completionHandler done: @escaping (URLSession.AuthChallengeDisposition, URLCredential?) -> Void) {
        guard ch.protectionSpace.authenticationMethod == NSURLAuthenticationMethodServerTrust,
              let trust = ch.protectionSpace.serverTrust,
              let chain = SecTrustCopyCertificateChain(trust) as? [SecCertificate], let leaf = chain.first else {
            done(.performDefaultHandling, nil)
            return
        }
        let d = SHA256.hash(data: SecCertificateCopyData(leaf) as Data).map { String(format: "%02x", $0) }.joined()
        if let p = pin ?? (task === pointer ? seenPin : nil), p != d {
            if task === main { certBad = true }
            done(.cancelAuthenticationChallenge, nil)
            return
        }
        seenPin = d
        done(.useCredential, URLCredential(trust: trust))
    }

    private func receive(_ t: URLSessionWebSocketTask) {
        t.receive { [weak self, weak t] r in
            DispatchQueue.main.async {
                guard let self = self, let t = t, t === self.main || t === self.pointer else { return }
                switch r {
                case .failure:
                    self.drop(t)
                case .success(let m):
                    if t === self.main {
                        self.lastRx = Date()
                        if case .string(let s) = m { self.message(s, t) }
                    }
                    self.receive(t)
                }
            }
        }
    }

    // MARK: Giao thức

    private func send(_ t: URLSessionWebSocketTask?, _ o: [String: Any]) {
        guard let t = t, let d = try? JSONSerialization.data(withJSONObject: o),
              let s = String(data: d, encoding: .utf8) else { return }
        t.send(.string(s)) { [weak self, weak t] e in
            if e != nil { DispatchQueue.main.async { if let t = t { self?.drop(t) } } }
        }
    }

    private func raw(_ type: String, _ id: String, _ uri: String, _ payload: [String: Any] = [:]) {
        send(main, ["type": type, "id": id, "uri": "ssap://" + uri, "payload": payload])
    }

    private func register(_ t: URLSessionWebSocketTask) {
        var payload: [String: Any] = ["forcePairing": false, "pairingType": "PROMPT"]
        if !unsigned, let u = Bundle.main.url(forResource: "pairing", withExtension: "json"),
           let d = try? Data(contentsOf: u), let o = try? JSONSerialization.jsonObject(with: d) as? [String: Any] {
            payload = o
        } else {
            payload["manifest"] = ["manifestVersion": 1, "appVersion": "1.1", "permissions": TvLink.perms] as [String: Any]
        }
        if let k = key { payload["client-key"] = k }
        send(t, ["type": "register", "id": "reg", "payload": payload])
    }

    private func message(_ s: String, _ t: URLSessionWebSocketTask) {
        guard let o = (try? JSONSerialization.jsonObject(with: Data(s.utf8))) as? [String: Any] else { return }
        let id = o["id"] as? String ?? "", type = o["type"] as? String ?? ""
        let p = o["payload"] as? [String: Any] ?? [:]
        if id == "reg" {
            if type == "registered" {
                if let k = p["client-key"] as? String { tv["key"] = k }
                if usedTls, let d = seenPin { tv["pin"] = d }
                put("ip", ip)
                wasConnected = true
                connected = true
                fails = 0
                wakingUntil = waking ? min(wakingUntil, Date().addingTimeInterval(12)) : .distantPast
                set("connected")
                raw("request", "ptr", "com.webos.service.networkinput/getPointerInputSocket")
                raw("subscribe", "vol", "audio/getVolume")
                raw("subscribe", "pow", "com.webos.service.tvpower/power/getPowerState")
                raw("subscribe", "kb", "com.webos.service.ime/registerRemoteKeyboard")
                raw("subscribe", "app", "com.webos.applicationManager/getForegroundAppInfo")
                raw("request", "net", "com.webos.service.connectionmanager/getinfo")
                raw("request", "apps", "com.webos.applicationManager/listLaunchPoints")
                raw("request", "inp", "tv/getExternalInputList")
            } else if type == "error" {
                if !prompted && !unsigned { put("unsigned", true); again(t); return }
                if !prompted && key != nil { put("key", ""); again(t); return }
                halted = true
                emit("why", o["error"] as? String ?? "?")
                drop(t)
                set("rejected")
            } else {
                prompted = true
                set("pairing")
                let a = attempt
                DispatchQueue.main.asyncAfter(deadline: .now() + 90) { [weak self] in
                    guard let self = self, self.attempt == a, !self.connected, self.main === t else { return }
                    self.drop(t)
                }
            }
            return
        }
        let err = type == "error" || (p["returnValue"] as? Bool) == false
        switch id {
        case "ptr":
            if !err { openPointer(p["socketPath"] as? String ?? "") }
            else if !unsigned { put("unsigned", true); drop(t) }
        case "vol":
            if err { return }
            let v = p["volumeStatus"] as? [String: Any] ?? p
            let muted = (v["muteStatus"] ?? v["muted"] ?? v["mute"]) as? Bool ?? false
            emit("volume", ["v": v["volume"] as? Int ?? -1, "m": muted] as [String: Any])
        case "pow":
            if err { return }
            let off = ["Active Standby", "Suspend", "Power Off"].contains(p["state"] as? String ?? "")
            standby = off
            if !off { wakingUntil = .distantPast }
            set(off ? (waking ? "waking" : "standby") : "connected")
        case "kb":
            if !err { emit("kb", (p["currentWidget"] as? [String: Any])?["focus"] as? Bool ?? false) }
        case "app":
            if !err { emit("front", p["appId"] as? String ?? "") }
        case "net":
            let m = ["wiredInfo", "wifiInfo"].compactMap { (p[$0] as? [String: Any])?["macAddress"] as? String }
                .filter { Wake.parse($0) != nil }
            if !m.isEmpty { put("macs", m) }
        case "apps":
            if let a = p["launchPoints"] as? [[String: Any]] { emit("apps", slim(a, "title")) }
        case "inp":
            if let a = p["devices"] as? [[String: Any]] { emit("inputs", slim(a, "label")) }
        default:
            if err && id.hasPrefix("u:") { emit("error", String(id.dropFirst(2))) }
        }
    }

    private func again(_ t: URLSessionWebSocketTask) {
        wasConnected = true // nối lại ngay, không tính là lỗi
        drop(t)
    }

    private func slim(_ a: [[String: Any]], _ title: String) -> [[String: String]] {
        a.compactMap { o in
            guard let id = o["id"] as? String, !id.isEmpty else { return nil }
            return ["id": id, "title": o[title] as? String ?? id]
        }
    }

    private func openPointer(_ path: String) {
        // Luôn dùng IP của chính tivi, không theo địa chỉ lạ
        guard var c = URLComponents(string: path) else { return }
        c.host = ip
        guard let u = c.url else { return }
        let t = session.webSocketTask(with: u)
        pointer = t
        t.resume()
    }

    private func pointerLost() {
        pointer = nil
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.4) { [weak self] in
            guard let self = self, self.connected, self.pointer == nil else { return }
            self.raw("request", "ptr", "com.webos.service.networkinput/getPointerInputSocket")
        }
    }

    // MARK: Lệnh

    func request(_ what: String?, _ uri: String, _ payload: [String: Any] = [:]) {
        guard connected else { retry(); return }
        seq += 1
        raw("request", what.map { "u:" + $0 } ?? "r\(seq)", uri, payload)
    }

    func press(_ name: String) {
        guard connected else { retry(); return }
        if let p = pointer {
            p.send(.string("type:button\nname:\(name)\n\n")) { _ in }
            return
        }
        let alt = ["VOLUMEUP": "audio/volumeUp", "VOLUMEDOWN": "audio/volumeDown", "CHANNELUP": "tv/channelUp",
                   "CHANNELDOWN": "tv/channelDown", "PLAY": "media.controls/play", "PAUSE": "media.controls/pause",
                   "ENTER": "com.webos.service.ime/sendEnterKey"]
        if let u = alt[name] { request(nil, u) }
    }

    func mouse(_ msg: String) { pointer?.send(.string(msg)) { _ in } }

    func power() {
        if connected && !standby && !waking { request("power", "system/turnOff"); return }
        let macs = (tv["macs"] as? [String] ?? []).compactMap { Wake.parse($0) }
        if macs.isEmpty { emit("error", "nomac"); retry(); return }
        wakingUntil = Date().addingTimeInterval(40)
        halted = false
        set("waking")
        if connected { request(nil, "system/turnOn") }
        retry()
        wake(macs, 0)
    }

    private func wake(_ macs: [[UInt8]], _ i: Int) {
        if stopped || !waking || i >= 20 || (connected && !standby && i > 4) { return }
        let host = ip
        DispatchQueue.global().async { Wake.send(macs, ip: host) }
        DispatchQueue.main.asyncAfter(deadline: .now() + (i < 5 ? 0.3 : 1.2)) { [weak self] in self?.wake(macs, i + 1) }
    }
}

enum Wake {
    static func parse(_ s: String) -> [UInt8]? {
        let h = Array(s.filter { $0.isHexDigit })
        guard h.count == 12 else { return nil }
        let b = stride(from: 0, to: 12, by: 2).compactMap { UInt8(String(h[$0...$0 + 1]), radix: 16) }
        return b.allSatisfy { $0 == 0 } ? nil : b
    }

    /// Gửi cả tới riêng IP của tivi: iOS chặn gửi ra toàn mạng nếu app chưa được Apple cấp quyền.
    static func send(_ macs: [[UInt8]], ip: String) {
        let fd = socket(AF_INET, SOCK_DGRAM, 0)
        if fd < 0 { return }
        defer { close(fd) }
        var yes: Int32 = 1
        setsockopt(fd, SOL_SOCKET, SO_BROADCAST, &yes, socklen_t(MemoryLayout<Int32>.size))
        let net = ip.split(separator: ".").dropLast().joined(separator: ".") + ".255"
        for m in macs {
            let d = [UInt8](repeating: 255, count: 6) + (0..<16).flatMap { _ in m }
            for host in [ip, net, "255.255.255.255"] {
                for port in [UInt16(9), 7] {
                    var a = sockaddr_in()
                    a.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
                    a.sin_family = sa_family_t(AF_INET)
                    a.sin_port = port.bigEndian
                    inet_pton(AF_INET, host, &a.sin_addr)
                    withUnsafePointer(to: &a) { p in
                        p.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                            _ = sendto(fd, d, d.count, 0, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
                        }
                    }
                }
            }
        }
    }
}
