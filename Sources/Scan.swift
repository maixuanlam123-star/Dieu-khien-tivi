import Foundation
import Network

/// Quét 254 địa chỉ trong mạng Wi-Fi, tìm máy mở cổng webOS.
final class Scan {
    private let queue = DispatchQueue(label: "scan")
    private var todo: [String] = []
    private var found = Set<String>()
    private var active = 0
    private let done: ([String]) -> Void

    init(done: @escaping ([String]) -> Void) { self.done = done }

    static func myIp() -> String? {
        var list: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&list) == 0 else { return nil }
        defer { freeifaddrs(list) }
        var p = list
        while let i = p {
            p = i.pointee.ifa_next
            guard let a = i.pointee.ifa_addr, a.pointee.sa_family == UInt8(AF_INET),
                  String(cString: i.pointee.ifa_name) == "en0" else { continue }
            var h = [CChar](repeating: 0, count: Int(NI_MAXHOST))
            if getnameinfo(a, socklen_t(a.pointee.sa_len), &h, socklen_t(h.count), nil, 0, NI_NUMERICHOST) == 0 {
                return String(cString: h)
            }
        }
        return nil
    }

    func start(_ my: String) {
        let base = my.split(separator: ".").dropLast().joined(separator: ".")
        queue.async {
            self.todo = (1..<255).map { "\(base).\($0)" }.filter { $0 != my }.reversed()
            for _ in 0..<40 { self.next() }
        }
    }

    private func next() {
        guard let ip = todo.popLast() else {
            if active == 0 {
                let r = found.sorted { $0.compare($1, options: .numeric) == .orderedAscending }
                DispatchQueue.main.async { self.done(r) }
                active = -1
            }
            return
        }
        active += 1
        probe(ip, 3001) { ok in
            if ok { self.found.insert(ip); self.finish(); return }
            self.probe(ip, 3000) { ok in
                if ok { self.found.insert(ip) }
                self.finish()
            }
        }
    }

    private func finish() { active -= 1; next() }

    private func probe(_ ip: String, _ port: UInt16, _ cb: @escaping (Bool) -> Void) {
        let c = NWConnection(host: NWEndpoint.Host(ip), port: NWEndpoint.Port(rawValue: port)!, using: .tcp)
        var over = false
        func end(_ ok: Bool) {
            if over { return }
            over = true
            c.stateUpdateHandler = nil
            c.cancel()
            cb(ok)
        }
        c.stateUpdateHandler = { s in
            switch s {
            case .ready: end(true)
            case .failed, .cancelled: end(false)
            default: break
            }
        }
        c.start(queue: queue)
        queue.asyncAfter(deadline: .now() + 0.8) { end(false) }
    }
}
