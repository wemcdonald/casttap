import Foundation
import Network
import Darwin

public final class StreamHTTPServer {
    public var port: UInt16 {
        queue.sync { _port }
    }
    public var headerProvider: (() -> Data)? {
        get { queue.sync { _headerProvider } }
        set { queue.sync { _headerProvider = newValue } }
    }
    public var onClientCountChanged: ((Int) -> Void)?

    private let queue = DispatchQueue(label: "com.casttap.httpserver", qos: .userInitiated)
    private var _port: UInt16 = 0
    private var mimeType: String = "audio/mpeg"
    private var streamToken: String = ""
    private var streamExtension: String = "mp3"
    private var _headerProvider: (() -> Data)?
    private var listener: NWListener?
    private var clients: [ObjectIdentifier: StreamClient] = [:]

    private final class StreamClient {
        let connection: NWConnection
        var pendingSends: Int = 0
        var isClosed: Bool = false

        init(connection: NWConnection) {
            self.connection = connection
        }
    }

    public init() {}

    deinit {
        stop()
    }

    public func start(completion: @escaping (Result<UInt16, Error>) -> Void) {
        queue.async { [weak self] in
            guard let self else { return }
            self.stopLocked()

            let tcpOptions = NWProtocolTCP.Options()
            tcpOptions.noDelay = true
            let params = NWParameters(tls: nil, tcp: tcpOptions)
            params.allowLocalEndpointReuse = true

            do {
                let listener = try NWListener(using: params, on: .any)
                self.listener = listener

                var completed = false
                listener.stateUpdateHandler = { [weak self] state in
                    guard let self else { return }
                    switch state {
                    case .ready:
                        let assignedPort = listener.port?.rawValue ?? 0
                        self._port = assignedPort
                        if !completed {
                            completed = true
                            completion(.success(assignedPort))
                        }
                    case .failed(let error):
                        if !completed {
                            completed = true
                            completion(.failure(error))
                        }
                    default:
                        break
                    }
                }

                listener.newConnectionHandler = { [weak self] conn in
                    self?.handleNewConnection(conn)
                }

                listener.start(queue: self.queue)
            } catch {
                completion(.failure(error))
            }
        }
    }

    public func stop() {
        queue.async { [weak self] in
            self?.stopLocked()
        }
    }

    public func configureStream(token: String, format: AudioStreamFormat) {
        queue.sync {
            self.streamToken = token
            self.streamExtension = format.fileExtension
            self.mimeType = format.mimeType
            // Disconnect any previous session clients
            for client in self.clients.values {
                client.isClosed = true
                client.connection.cancel()
            }
            self.clients.removeAll()
            self.onClientCountChanged?(0)
        }
    }

    public func broadcast(_ data: Data) {
        guard !data.isEmpty else { return }
        queue.async { [weak self] in
            guard let self, !self.clients.isEmpty else { return }
            var deadIds: [ObjectIdentifier] = []

            for (id, client) in self.clients {
                if client.isClosed || client.pendingSends > 32 {
                    deadIds.append(id)
                    continue
                }
                client.pendingSends += 1
                client.connection.send(content: data, completion: .contentProcessed { [weak self, weak client] error in
                    guard let self, let client else { return }
                    client.pendingSends = max(0, client.pendingSends - 1)
                    if error != nil {
                        self.removeClient(id)
                    }
                })
            }

            for id in deadIds {
                self.removeClient(id)
            }
        }
    }

    public func streamURL(forTargetHost targetHost: String) -> String? {
        let (assignedPort, token, ext) = queue.sync { (_port, streamToken, streamExtension) }
        guard assignedPort > 0, !token.isEmpty else { return nil }
        guard let localIP = Self.localIPAddress(reaching: targetHost) else { return nil }
        return "http://\(localIP):\(assignedPort)/stream/\(token).\(ext)"
    }

    /// Uses kernel routing table (UDP connect + getsockname) to find the exact local IPv4
    /// interface address that routes to the target Chromecast speaker.
    public static func localIPAddress(reaching targetHost: String) -> String? {
        let fd = socket(AF_INET, SOCK_DGRAM, 0)
        if fd >= 0 {
            defer { close(fd) }
            var addr = sockaddr_in()
            addr.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
            addr.sin_family = sa_family_t(AF_INET)
            addr.sin_port = UInt16(8009).bigEndian
            if inet_pton(AF_INET, targetHost, &addr.sin_addr) == 1 {
                let connectRes = withUnsafePointer(to: &addr) { ptr -> Int32 in
                    ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sa in
                        Darwin.connect(fd, sa, socklen_t(MemoryLayout<sockaddr_in>.size))
                    }
                }
                if connectRes == 0 {
                    var localAddr = sockaddr_in()
                    var localLen = socklen_t(MemoryLayout<sockaddr_in>.size)
                    let nameRes = withUnsafeMutablePointer(to: &localAddr) { ptr -> Int32 in
                        ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sa in
                            getsockname(fd, sa, &localLen)
                        }
                    }
                    if nameRes == 0 {
                        var buf = [CChar](repeating: 0, count: Int(INET_ADDRSTRLEN))
                        if inet_ntop(AF_INET, &localAddr.sin_addr, &buf, socklen_t(INET_ADDRSTRLEN)) != nil {
                            let ip = String(cString: buf)
                            if ip != "0.0.0.0" && !ip.hasPrefix("127.") {
                                return ip
                            }
                        }
                    }
                }
            }
        }
        return fallbackLANIPv4()
    }

    private static func fallbackLANIPv4() -> String? {
        var ifaddr: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&ifaddr) == 0, let first = ifaddr else { return nil }
        defer { freeifaddrs(ifaddr) }

        var candidate: String?
        var ptr: UnsafeMutablePointer<ifaddrs>? = first
        while let current = ptr {
            let flags = Int32(current.pointee.ifa_flags)
            let isUp = (flags & IFF_UP) != 0
            let isLoopback = (flags & IFF_LOOPBACK) != 0
            if isUp && !isLoopback, let sa = current.pointee.ifa_addr, sa.pointee.sa_family == sa_family_t(AF_INET) {
                var hostname = [CChar](repeating: 0, count: Int(NI_MAXHOST))
                if getnameinfo(sa, socklen_t(sa.pointee.sa_len), &hostname, socklen_t(hostname.count), nil, 0, NI_NUMERICHOST) == 0 {
                    let ip = String(cString: hostname)
                    let name = String(cString: current.pointee.ifa_name)
                    if !ip.hasPrefix("169.254.") {
                        if name == "en0" { return ip }
                        if candidate == nil { candidate = ip }
                    }
                }
            }
            ptr = current.pointee.ifa_next
        }
        return candidate
    }

    // MARK: - HTTP Connection Handling

    private func handleNewConnection(_ conn: NWConnection) {
        conn.stateUpdateHandler = { [weak self] state in
            if case .failed = state {
                self?.removeClient(ObjectIdentifier(conn))
            } else if case .cancelled = state {
                self?.removeClient(ObjectIdentifier(conn))
            }
        }
        conn.start(queue: queue)

        conn.receive(minimumIncompleteLength: 1, maximumLength: 8192) { [weak self] data, _, _, error in
            guard let self else { return }
            guard error == nil, let data, let requestText = String(data: data, encoding: .utf8) else {
                conn.cancel()
                return
            }

            let firstLine = requestText.components(separatedBy: "\r\n").first ?? ""
            let parts = firstLine.split(separator: " ")
            guard parts.count >= 2 else {
                self.sendSimpleResponse(conn, status: "400 Bad Request")
                return
            }

            let method = String(parts[0]).uppercased()
            let path = String(parts[1])
            let expectedPath = "/stream/\(self.streamToken).\(self.streamExtension)"

            guard !self.streamToken.isEmpty, path == expectedPath else {
                self.sendSimpleResponse(conn, status: "404 Not Found")
                return
            }

            let headers = [
                "HTTP/1.1 200 OK",
                "Content-Type: \(self.mimeType)",
                "Cache-Control: no-cache, no-store",
                "Pragma: no-cache",
                "Accept-Ranges: none",
                "Access-Control-Allow-Origin: *",
                "icy-name: CastTap Mac Audio",
                "Connection: close",
                "",
                ""
            ].joined(separator: "\r\n")

            guard let headerData = headers.data(using: .utf8) else {
                conn.cancel()
                return
            }

            if method == "HEAD" {
                conn.send(content: headerData, completion: .contentProcessed { _ in
                    conn.cancel()
                })
                return
            }

            guard method == "GET" else {
                self.sendSimpleResponse(conn, status: "405 Method Not Allowed")
                return
            }

            var initialPayload = headerData
            if let containerHeader = self._headerProvider?(), !containerHeader.isEmpty {
                initialPayload.append(containerHeader)
            }

            let client = StreamClient(connection: conn)
            let clientId = ObjectIdentifier(conn)
            self.clients[clientId] = client
            self.onClientCountChanged?(self.clients.count)

            client.pendingSends += 1
            conn.send(content: initialPayload, completion: .contentProcessed { [weak self, weak client] err in
                guard let self, let client else { return }
                client.pendingSends = max(0, client.pendingSends - 1)
                if err != nil {
                    self.removeClient(clientId)
                }
            })
        }
    }

    private func sendSimpleResponse(_ conn: NWConnection, status: String) {
        let resp = "HTTP/1.1 \(status)\r\nContent-Length: 0\r\nConnection: close\r\n\r\n"
        conn.send(content: Data(resp.utf8), completion: .contentProcessed { _ in
            conn.cancel()
        })
    }

    private func removeClient(_ id: ObjectIdentifier) {
        guard let client = clients.removeValue(forKey: id) else { return }
        client.isClosed = true
        client.connection.cancel()
        onClientCountChanged?(clients.count)
    }

    private func stopLocked() {
        listener?.stateUpdateHandler = nil
        listener?.newConnectionHandler = nil
        listener?.cancel()
        listener = nil
        _port = 0
        for client in clients.values {
            client.isClosed = true
            client.connection.cancel()
        }
        clients.removeAll()
        onClientCountChanged?(0)
    }
}
