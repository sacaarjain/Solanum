import Foundation
import WinSDK

/// A tiny web server on 127.0.0.1 for the window test's Web Pages steps: each path a fixed reply, on a port Windows
/// picks. Nothing leaves this computer.
final class WebPagesTestServer {
    struct Reply {
        var type: String
        var body: String
        /// Sent as a download, under this name.
        var attachment: String?
    }

    private(set) var port = 0
    private var listener: SOCKET = SOCKET.max
    private let replies: [String: Reply]
    private(set) var requests: [String] = []
    private let lock = NSLock()

    init?(replies: [String: Reply]) {
        self.replies = replies
        var data = WSADATA()
        guard WSAStartup(0x0202, &data) == 0 else { return nil }
        let s = socket(Int32(AF_INET), Int32(SOCK_STREAM), 6)
        guard s != SOCKET.max else { return nil }
        var address = sockaddr_in()
        address.sin_family = ADDRESS_FAMILY(AF_INET)
        address.sin_port = 0
        address.sin_addr.S_un.S_addr = UInt32(0x0100_007F)  // 127.0.0.1, in network order
        let size = Int32(MemoryLayout<sockaddr_in>.size)
        let bound = withUnsafePointer(to: &address) { $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { bind(s, $0, size) } }
        var length = size
        let named = withUnsafeMutablePointer(to: &address) { $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { getsockname(s, $0, &length) } }
        guard bound == 0, named == 0, listen(s, 16) == 0 else {
            closesocket(s)
            return nil
        }
        listener = s
        port = Int(UInt16(bigEndian: address.sin_port))
        let thread = Thread { [weak self] in self?.serve(s) }
        thread.start()
    }

    deinit { stop() }

    func stop() {
        if listener != SOCKET.max { closesocket(listener) }
        listener = SOCKET.max
    }

    var url: String { "http://127.0.0.1:\(port)/" }

    /// The paths asked for so far.
    var asked: [String] {
        lock.lock()
        defer { lock.unlock() }
        return requests
    }

    private func serve(_ s: SOCKET) {
        while true {
            let client = accept(s, nil, nil)
            if client == SOCKET.max { return }
            // Each on its own: a browser opens connections ahead of need and may leave one idle, which mustn't hold up
            // the next request.
            let thread = Thread { [weak self] in
                self?.answer(client)
                closesocket(client)
            }
            thread.start()
        }
    }

    private func answer(_ client: SOCKET) {
        var request = [UInt8]()
        var buffer = [CChar](repeating: 0, count: 4096)
        while request.count < 65536 {
            let n = recv(client, &buffer, Int32(buffer.count), 0)
            if n <= 0 { break }
            request += buffer.prefix(Int(n)).map { UInt8(bitPattern: $0) }
            if String(decoding: request, as: UTF8.self).contains("\r\n\r\n") { break }
        }
        let head = String(decoding: request, as: UTF8.self)
        let parts = head.split(separator: " ", maxSplits: 2)
        let path = parts.count > 1 ? String(parts[1]) : "/"
        lock.lock()
        requests.append(path)
        lock.unlock()
        let reply = replies[path]
        let body = Array((reply?.body ?? "Not found").utf8)
        var headers = "HTTP/1.1 \(reply == nil ? "404 Not Found" : "200 OK")\r\nContent-Type: \(reply?.type ?? "text/plain")\r\n"
        headers += "Content-Length: \(body.count)\r\nConnection: close\r\nCache-Control: no-store\r\n"
        if let name = reply?.attachment { headers += "Content-Disposition: attachment; filename=\"\(name)\"\r\n" }
        headers += "\r\n"
        let all = Array(headers.utf8) + body
        var sent = 0
        all.withUnsafeBufferPointer { bytes in
            bytes.baseAddress!.withMemoryRebound(to: CChar.self, capacity: all.count) { p in
                while sent < all.count {
                    let n = send(client, p + sent, Int32(all.count - sent), 0)
                    if n <= 0 { break }
                    sent += Int(n)
                }
            }
        }
        shutdown(client, Int32(SD_SEND))
    }
}
