import Combine
import Foundation
import Network

/// A tiny web server so other devices on the same Wi-Fi can watch the goggle feed in a browser.
/// It serves a small page at `/` with a live picture, and the picture itself at `/stream` as
/// motion JPEG (multipart/x-mixed-replace), which browsers show without any plug-in or app.
@MainActor
final class Cast: ObservableObject {
    @Published var running = false
    @Published var viewers = 0
    @Published var address: String?

    let port: UInt16 = 8080
    /// The HLS source for players, AirPlay and Chromecast (the browser page uses motion JPEG instead).
    weak var hls: HLSWriter?
    /// The same picture at 720p, for devices that cannot play 1080p.
    weak var small: HLSWriter?
    private var listener: NWListener?
    private var clients: [ObjectIdentifier: NWConnection] = [:]
    private let boundary = "fpvframe"
    private var asked = 0

    var url: String { "http://\(address ?? "this-phone"):\(port)/" }

    func start() {
        guard listener == nil else { return }
        address = Cast.wifiAddress()
        do {
            let params = NWParameters.tcp
            params.allowLocalEndpointReuse = true
            let listener = try NWListener(using: params, on: NWEndpoint.Port(rawValue: port)!)
            listener.stateUpdateHandler = { [weak self] state in
                Task { @MainActor in
                    switch state {
                    case .ready: self?.running = true
                    case .failed, .cancelled: self?.running = false
                    default: break
                    }
                }
            }
            listener.newConnectionHandler = { [weak self] conn in Task { @MainActor in self?.accept(conn) } }
            listener.start(queue: .main)
            self.listener = listener
        } catch {
            running = false
        }
    }

    func stop() {
        listener?.cancel(); listener = nil
        for c in clients.values { c.cancel() }
        clients.removeAll()
        running = false; viewers = 0
    }

    private func accept(_ conn: NWConnection) {
        conn.start(queue: .main)
        conn.receive(minimumIncompleteLength: 1, maximumLength: 2048) { [weak self] data, _, _, _ in
            Task { @MainActor in
                let request = data.flatMap { String(data: $0, encoding: .utf8) } ?? ""
                self?.route(request, conn)
            }
        }
    }

    private func route(_ request: String, _ conn: NWConnection) {
        // Note who asks for what (the first requests, then now and again), to see how far a TV gets.
        asked += 1
        if asked <= 60 || asked % 50 == 0 {
            let lines = request.split(separator: "\r\n")
            let agent = lines.first { $0.lowercased().hasPrefix("user-agent:") }.map { String($0.dropFirst(11).prefix(70)) } ?? ""
            Store.log("cast: #\(asked) \(lines.first.map(String.init) ?? "?") |\(agent)")
        }
        // The stream comes in two sizes, each under its own folder; /live.m3u8 lists both.
        let line = request.split(separator: "\r\n").first.map(String.init) ?? request
        let one = line.contains("/hd/") ? small : line.contains("/full/") ? hls : nil
        if let one, line.contains("/live.m3u8") {
            if let text = one.playlist() { serve(conn, Data(text.utf8), "application/vnd.apple.mpegurl") }
            else { serve(conn, Data("stream starting".utf8), "text/plain", status: "503 Service Unavailable") }
        } else if let one, line.contains("/init.mp4") {
            serve(conn, one.initData() ?? Data(), "video/mp4")
        } else if let one, let range = line.range(of: #"/seg(\d+)\.m4s"#, options: .regularExpression) {
            // Only the digits before the dot: ".m4s" has a digit of its own.
            let digits = line[range].dropLast(4).filter(\.isNumber)
            serve(conn, Int(digits).flatMap { one.segmentData($0) } ?? Data(), "video/mp4")
        } else if line.contains("/live.m3u8") {
            var text = "#EXTM3U\n#EXT-X-VERSION:7\n"
            if small?.isReady == true {
                text += "#EXT-X-STREAM-INF:BANDWIDTH=3500000,RESOLUTION=1280x720,CODECS=\"avc1.64001f\",FRAME-RATE=25.000\nhd/live.m3u8\n"
            }
            if hls?.isReady == true {
                text += "#EXT-X-STREAM-INF:BANDWIDTH=12000000,RESOLUTION=1920x1080,CODECS=\"avc1.640029\",FRAME-RATE=25.000\nfull/live.m3u8\n"
            }
            if text.contains("STREAM-INF") { serve(conn, Data(text.utf8), "application/vnd.apple.mpegurl") }
            else { serve(conn, Data("stream starting".utf8), "text/plain", status: "503 Service Unavailable") }
        } else if request.contains("/stream") {
            startStream(conn)
        } else {
            sendPage(conn)
        }
    }

    /// Send one whole response and close.
    private func serve(_ conn: NWConnection, _ body: Data, _ type: String, status: String = "200 OK") {
        var head = "HTTP/1.0 \(status)\r\nContent-Type: \(type)\r\nContent-Length: \(body.count)\r\n"
        head += "Access-Control-Allow-Origin: *\r\nConnection: close\r\n\r\n"
        var out = Data(head.utf8); out.append(body)
        conn.send(content: out, completion: .contentProcessed { _ in conn.cancel() })
    }

    private func sendPage(_ conn: NWConnection) {
        let body = """
        <!doctype html><html><head><meta name=viewport content="width=device-width,initial-scale=1">\
        <title>FPV goggles</title><style>body{margin:0;background:#000}img{width:100%;height:100vh;object-fit:contain}</style>\
        </head><body><img src="/stream"></body></html>
        """
        let head = "HTTP/1.0 200 OK\r\nContent-Type: text/html; charset=utf-8\r\nContent-Length: \(body.utf8.count)\r\nConnection: close\r\n\r\n"
        conn.send(content: Data((head + body).utf8), completion: .contentProcessed { _ in conn.cancel() })
    }

    private func startStream(_ conn: NWConnection) {
        let head = "HTTP/1.0 200 OK\r\nCache-Control: no-cache\r\nPragma: no-cache\r\nConnection: close\r\n" +
            "Content-Type: multipart/x-mixed-replace; boundary=\(boundary)\r\n\r\n"
        conn.send(content: Data(head.utf8), completion: .contentProcessed { [weak self] error in
            Task { @MainActor in
                guard error == nil else { conn.cancel(); return }
                self?.clients[ObjectIdentifier(conn)] = conn
                self?.viewers = self?.clients.count ?? 0
            }
        })
        conn.stateUpdateHandler = { [weak self] state in
            if case .failed = state { Task { @MainActor in self?.drop(conn) } }
            if case .cancelled = state { Task { @MainActor in self?.drop(conn) } }
        }
    }

    private func drop(_ conn: NWConnection) {
        if clients.removeValue(forKey: ObjectIdentifier(conn)) != nil { viewers = clients.count }
        conn.cancel()
    }

    /// Send one picture to every connected browser.
    func publish(_ jpeg: Data) {
        guard !clients.isEmpty else { return }
        var part = Data("\r\n--\(boundary)\r\nContent-Type: image/jpeg\r\nContent-Length: \(jpeg.count)\r\n\r\n".utf8)
        part.append(jpeg)
        for (id, conn) in clients {
            conn.send(content: part, completion: .contentProcessed { [weak self] error in
                if error != nil { Task { @MainActor in if let c = self?.clients[id] { self?.drop(c) } } }
            })
        }
    }

    /// This phone's Wi-Fi IPv4 address, for the watch-here URL.
    static func wifiAddress() -> String? {
        var address: String?
        var ifaddr: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&ifaddr) == 0, let first = ifaddr else { return nil }
        defer { freeifaddrs(ifaddr) }
        for ptr in sequence(first: first, next: { $0.pointee.ifa_next }) {
            let flags = Int32(ptr.pointee.ifa_flags)
            guard (flags & IFF_UP) == IFF_UP, (flags & IFF_LOOPBACK) == 0 else { continue }
            let family = ptr.pointee.ifa_addr.pointee.sa_family
            guard family == UInt8(AF_INET) else { continue }
            let name = String(cString: ptr.pointee.ifa_name)
            guard name == "en0" else { continue }
            var host = [CChar](repeating: 0, count: Int(NI_MAXHOST))
            getnameinfo(ptr.pointee.ifa_addr, socklen_t(ptr.pointee.ifa_addr.pointee.sa_len),
                        &host, socklen_t(host.count), nil, 0, NI_NUMERICHOST)
            address = String(cString: host)
        }
        return address
    }
}
