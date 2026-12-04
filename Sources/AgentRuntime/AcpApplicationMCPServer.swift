import AgentCore
import CryptoKit
import Darwin
import Foundation
import OSLog

/// Matches server-qualified MCP tool names emitted by ACP agents against AgentKit's
/// registered application tool names. Always requires AgentKit's server prefix so
/// built-in provider tools (for example `read` or `edit`) are never confused with host tools.
internal enum AcpApplicationToolNaming {
    static let serverName = "agentkit"

    private static let prefixes = [
        "mcp_\(serverName)_",
        "mcp__\(serverName)__",
        "\(serverName)__",
        "\(serverName)_",
        "\(serverName)/",
        "\(serverName).",
    ]

    static func match(tool: [String: Any], registeredNames: Set<String>) -> String? {
        guard !registeredNames.isEmpty else { return nil }
        if let name = tool["name"] as? String,
           let matched = matchQualified(name, registeredNames: registeredNames) {
            return matched
        }
        if let title = tool["title"] as? String {
            if let matched = matchQualified(title, registeredNames: registeredNames) {
                return matched
            }
            let trimmed = title.trimmingCharacters(in: .whitespacesAndNewlines)
            if trimmed.hasPrefix("Run "),
               let matched = matchQualified(String(trimmed.dropFirst(4)), registeredNames: registeredNames) {
                return matched
            }
        }
        return nil
    }

    static func matchQualified(_ raw: String, registeredNames: Set<String>) -> String? {
        let value = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        for prefix in prefixes where value.hasPrefix(prefix) {
            let candidate = String(value.dropFirst(prefix.count))
            if registeredNames.contains(candidate) { return candidate }
        }
        let colonPrefix = "\(serverName):"
        if value.hasPrefix(colonPrefix) {
            let candidate = String(value.dropFirst(colonPrefix.count)).trimmingCharacters(in: .whitespaces)
            if registeredNames.contains(candidate) { return candidate }
        }
        return nil
    }
}

/// An in-process local MCP JSON-RPC 2.0 server for ACP agents.
/// Uses loopback HTTP (`127.0.0.1`) with a per-instance Bearer token when the agent supports
/// HTTP MCP servers, and falls back to a private `0700` Unix domain socket bridged over stdio
/// via `/usr/bin/nc -U` for ACP agents that only implement the mandatory stdio MCP transport.
internal final class AcpApplicationMCPServer: @unchecked Sendable {
    enum Transport: Equatable, Sendable {
        case http
        case stdio
    }

    private static let maxHeaderBytes = 64 * 1024
    private static let maxBodyBytes = 16 * 1024 * 1024
    private static let maxLineBytes = 16 * 1024 * 1024

    let transport: Transport
    let httpURL: URL?
    let authToken: String?
    let unixSocketPath: String?

    private let queue = DispatchQueue(label: "agentkit.acp-mcp-server")
    private let onMessage: @Sendable (Data, @escaping @Sendable (Data?) -> Void) -> Void
    private var listenFD: Int32 = -1
    private var acceptSource: DispatchSourceRead?
    private var connections: [ObjectIdentifier: Connection] = [:]
    private var socketDirectory: URL?
    private var stopped = false

    init(transport: Transport,
         onMessage: @escaping @Sendable (Data, @escaping @Sendable (Data?) -> Void) -> Void) throws {
        self.transport = transport
        self.onMessage = onMessage
        switch transport {
        case .http:
            let (fd, port) = try Self.bindLoopbackTCP()
            let token = Self.randomToken()
            self.listenFD = fd
            self.authToken = token
            self.unixSocketPath = nil
            guard let url = URL(string: "http://127.0.0.1:\(port)/mcp") else {
                Darwin.close(fd)
                throw AgentRuntimeError("Couldn't construct local MCP server URL.")
            }
            self.httpURL = url
        case .stdio:
            let (fd, directory, path) = try Self.bindPrivateUnixSocket()
            self.listenFD = fd
            self.socketDirectory = directory
            self.unixSocketPath = path
            self.httpURL = nil
            self.authToken = nil
        }

        let source = DispatchSource.makeReadSource(fileDescriptor: listenFD, queue: queue)
        source.setEventHandler { [weak self] in
            self?.acceptPendingConnections()
        }
        let fdToClose = listenFD
        source.setCancelHandler {
            Darwin.close(fdToClose)
        }
        acceptSource = source
        source.resume()
    }

    /// ACP `McpServer` configuration entry for `session/new`, `session/resume`, and `session/load`.
    var mcpServerConfiguration: [String: Any] {
        switch transport {
        case .http:
            var entry: [String: Any] = [
                "type": "http",
                "name": AcpApplicationToolNaming.serverName,
                "url": httpURL?.absoluteString ?? "",
            ]
            if let authToken {
                entry["headers"] = [
                    ["name": "Authorization", "value": "Bearer \(authToken)"],
                ]
            }
            return entry
        case .stdio:
            return [
                "name": AcpApplicationToolNaming.serverName,
                "command": "/usr/bin/nc",
                "args": ["-U", unixSocketPath ?? ""],
                "env": [Any](),
            ]
        }
    }

    func stop() {
        queue.sync {
            guard !stopped else { return }
            stopped = true
            acceptSource?.cancel()
            acceptSource = nil
            listenFD = -1
            let active = Array(connections.values)
            connections.removeAll()
            for connection in active {
                connection.close()
            }
            if let socketDirectory {
                try? FileManager.default.removeItem(at: socketDirectory)
                self.socketDirectory = nil
            }
        }
    }

    deinit {
        stop()
    }

    // MARK: Socket setup

    private static func randomToken() -> String {
        SymmetricKey(size: .bits256).withUnsafeBytes { bytes in
            bytes.map { String(format: "%02x", $0) }.joined()
        }
    }

    private static func configureFD(_ fd: Int32) throws {
        var flags = fcntl(fd, F_GETFL, 0)
        guard flags != -1, fcntl(fd, F_SETFL, flags | O_NONBLOCK) != -1 else {
            throw AgentRuntimeError("Couldn't configure non-blocking MCP socket (\(errno)).")
        }
        flags = fcntl(fd, F_GETFD, 0)
        guard flags != -1, fcntl(fd, F_SETFD, flags | FD_CLOEXEC) != -1 else {
            throw AgentRuntimeError("Couldn't configure close-on-exec on MCP socket (\(errno)).")
        }
        var one: Int32 = 1
        _ = setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &one, socklen_t(MemoryLayout<Int32>.size))
    }

    private static func bindLoopbackTCP() throws -> (Int32, UInt16) {
        let fd = Darwin.socket(AF_INET, SOCK_STREAM, 0)
        guard fd >= 0 else { throw AgentRuntimeError("Couldn't create local MCP socket (\(errno)).") }
        do {
            try configureFD(fd)
            var addr = sockaddr_in()
            addr.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
            addr.sin_family = sa_family_t(AF_INET)
            addr.sin_port = 0
            addr.sin_addr = in_addr(s_addr: UInt32(0x7F00_0001).bigEndian)
            let bindResult = withUnsafePointer(to: &addr) { ptr in
                ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sockPtr in
                    Darwin.bind(fd, sockPtr, socklen_t(MemoryLayout<sockaddr_in>.size))
                }
            }
            guard bindResult == 0 else {
                throw AgentRuntimeError("Couldn't bind local MCP socket (\(errno)).")
            }
            guard Darwin.listen(fd, 64) == 0 else {
                throw AgentRuntimeError("Couldn't listen on local MCP socket (\(errno)).")
            }
            var bound = sockaddr_in()
            var length = socklen_t(MemoryLayout<sockaddr_in>.size)
            let nameResult = withUnsafeMutablePointer(to: &bound) { ptr in
                ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sockPtr in
                    Darwin.getsockname(fd, sockPtr, &length)
                }
            }
            guard nameResult == 0 else {
                throw AgentRuntimeError("Couldn't read local MCP socket port (\(errno)).")
            }
            return (fd, UInt16(bigEndian: bound.sin_port))
        } catch {
            Darwin.close(fd)
            throw error
        }
    }

    private static func bindPrivateUnixSocket() throws -> (Int32, URL, String) {
        let id = String(UUID().uuidString.prefix(12).lowercased())
        // Unix domain socket paths on macOS are bounded to 104 bytes (`sun_path`).
        let tempBase = FileManager.default.temporaryDirectory
        let preferred = tempBase.appendingPathComponent("ak-\(id)", isDirectory: true)
        let directory = preferred.appendingPathComponent("m.sock").path.utf8.count < 100
            ? preferred
            : URL(fileURLWithPath: "/tmp", isDirectory: true).appendingPathComponent("ak-\(id)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true,
                                                attributes: [.posixPermissions: 0o700])
        let socketURL = directory.appendingPathComponent("m.sock")
        let socketPath = socketURL.path
        let fd = Darwin.socket(AF_UNIX, SOCK_STREAM, 0)
        guard fd >= 0 else {
            try? FileManager.default.removeItem(at: directory)
            throw AgentRuntimeError("Couldn't create local MCP Unix socket (\(errno)).")
        }
        do {
            try configureFD(fd)
            var addr = sockaddr_un()
            addr.sun_family = sa_family_t(AF_UNIX)
            let pathBytes = Array(socketPath.utf8)
            let maxLen = MemoryLayout.size(ofValue: addr.sun_path)
            guard pathBytes.count < maxLen else {
                throw AgentRuntimeError("Local MCP Unix socket path is too long.")
            }
            withUnsafeMutableBytes(of: &addr.sun_path) { raw in
                raw.initializeMemory(as: UInt8.self, repeating: 0)
                for (index, byte) in pathBytes.enumerated() {
                    raw[index] = byte
                }
            }
            let bindResult = withUnsafePointer(to: &addr) { ptr in
                ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sockPtr in
                    Darwin.bind(fd, sockPtr, socklen_t(MemoryLayout<sockaddr_un>.size))
                }
            }
            guard bindResult == 0 else {
                throw AgentRuntimeError("Couldn't bind local MCP Unix socket (\(errno)).")
            }
            guard Darwin.listen(fd, 64) == 0 else {
                throw AgentRuntimeError("Couldn't listen on local MCP Unix socket (\(errno)).")
            }
            return (fd, directory, socketPath)
        } catch {
            Darwin.close(fd)
            try? FileManager.default.removeItem(at: directory)
            throw error
        }
    }

    // MARK: Accepting & Connections

    private func acceptPendingConnections() {
        guard !stopped, listenFD >= 0 else { return }
        while true {
            var storage = sockaddr_storage()
            var length = socklen_t(MemoryLayout<sockaddr_storage>.size)
            let clientFD = withUnsafeMutablePointer(to: &storage) { ptr in
                ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sockPtr in
                    Darwin.accept(listenFD, sockPtr, &length)
                }
            }
            if clientFD < 0 {
                if errno == EAGAIN || errno == EWOULDBLOCK || errno == EINTR { break }
                break
            }
            do {
                try Self.configureFD(clientFD)
            } catch {
                Darwin.close(clientFD)
                continue
            }
            let connection = Connection(fd: clientFD, server: self)
            connections[ObjectIdentifier(connection)] = connection
            connection.start()
        }
    }

    private func remove(_ connection: Connection) {
        connections.removeValue(forKey: ObjectIdentifier(connection))
    }

    private func constantTimeEquals(_ a: String, _ b: String) -> Bool {
        let lhs = Array(a.utf8), rhs = Array(b.utf8)
        guard lhs.count == rhs.count else { return false }
        var diff: UInt8 = 0
        for index in 0 ..< lhs.count { diff |= lhs[index] ^ rhs[index] }
        return diff == 0
    }

    // MARK: Connection

    private final class Connection: @unchecked Sendable {
        private let fd: Int32
        private weak var server: AcpApplicationMCPServer?
        private var readSource: DispatchSourceRead?
        private var writeSource: DispatchSourceWrite?
        private var pendingCancels = 0
        private var fdClosed = false
        private var readBuffer = Data()
        private var writeBuffer = Data()
        private var inFlightHTTP = false
        private var inFlightRequests = 0
        private var eofReached = false
        private var closeAfterWrite = false
        private(set) var closed = false

        init(fd: Int32, server: AcpApplicationMCPServer) {
            self.fd = fd
            self.server = server
        }

        func start() {
            guard let server else { closeFDIfNeeded(); closed = true; return }
            let source = DispatchSource.makeReadSource(fileDescriptor: fd, queue: server.queue)
            source.setEventHandler { [weak self] in self?.readAvailable() }
            pendingCancels += 1
            source.setCancelHandler { [self] in
                self.pendingCancels -= 1
                self.closeFDIfNeeded()
            }
            readSource = source
            source.resume()
        }

        func close() {
            guard !closed else { return }
            closed = true
            writeSource?.cancel()
            writeSource = nil
            readSource?.cancel()
            readSource = nil
            closeFDIfNeeded()
            server?.remove(self)
        }

        private func closeFDIfNeeded() {
            guard closed, pendingCancels == 0, !fdClosed else { return }
            fdClosed = true
            Darwin.close(fd)
        }

        private func readAvailable() {
            guard !closed else { return }
            var chunk = [UInt8](repeating: 0, count: 16_384)
            while true {
                let count = Darwin.read(fd, &chunk, chunk.count)
                if count > 0 {
                    readBuffer.append(contentsOf: chunk[0 ..< count])
                    if readBuffer.count > AcpApplicationMCPServer.maxBodyBytes + AcpApplicationMCPServer.maxHeaderBytes {
                        if server?.transport == .http {
                            sendHTTPStatus(413, reason: "Payload Too Large", close: true)
                        } else {
                            close()
                        }
                        return
                    }
                } else if count == 0 {
                    eofReached = true
                    readSource?.cancel()
                    readSource = nil
                    if server?.transport == .stdio {
                        processStdioLines(eof: true)
                    } else {
                        processHTTP()
                    }
                    if inFlightRequests == 0 && writeBuffer.isEmpty {
                        close()
                    } else {
                        closeAfterWrite = true
                    }
                    return
                } else {
                    if errno == EAGAIN || errno == EWOULDBLOCK { break }
                    if errno == EINTR { continue }
                    close()
                    return
                }
            }
            processBuffer()
        }

        private func processBuffer() {
            guard let server, !closed else { return }
            switch server.transport {
            case .http:
                processHTTP()
            case .stdio:
                processStdioLines(eof: false)
            }
        }

        // MARK: HTTP/1.1 framing

        private func processHTTP() {
            guard let server, !closed, !inFlightHTTP else { return }
            guard let separator = findHeaderEnd(in: readBuffer) else {
                if readBuffer.count > AcpApplicationMCPServer.maxHeaderBytes {
                    sendHTTPStatus(431, reason: "Request Header Fields Too Large", close: true)
                }
                return
            }
            let headerData = readBuffer.subdata(in: 0 ..< separator.lowerBound)
            guard let headerString = String(data: headerData, encoding: .utf8) else {
                sendHTTPStatus(400, reason: "Bad Request", close: true)
                return
            }
            let lines = headerString.components(separatedBy: "\r\n").flatMap { $0.components(separatedBy: "\n") }
            guard let requestLine = lines.first, !requestLine.isEmpty else {
                sendHTTPStatus(400, reason: "Bad Request", close: true)
                return
            }
            let parts = requestLine.split(separator: " ", omittingEmptySubsequences: true)
            guard parts.count >= 3 else {
                sendHTTPStatus(400, reason: "Bad Request", close: true)
                return
            }
            let method = String(parts[0]).uppercased()
            let rawTarget = String(parts[1])
            let path = rawTarget.split(separator: "?", maxSplits: 1).first.map(String.init) ?? rawTarget
            let version = String(parts[2]).uppercased()
            var headers: [String: String] = [:]
            for line in lines.dropFirst() where !line.isEmpty {
                guard let colon = line.firstIndex(of: ":") else { continue }
                let key = line[..<colon].trimmingCharacters(in: .whitespaces).lowercased()
                let value = line[line.index(after: colon)...].trimmingCharacters(in: .whitespaces)
                headers[key] = value
            }

            let bodyStart = separator.upperBound
            let body: Data
            let consumedEnd: Int
            if let te = headers["transfer-encoding"], te.lowercased().contains("chunked") {
                switch Self.decodeChunked(readBuffer, from: bodyStart, maxBytes: AcpApplicationMCPServer.maxBodyBytes) {
                case .incomplete:
                    return
                case .tooLarge:
                    sendHTTPStatus(413, reason: "Payload Too Large", close: true)
                    return
                case .malformed:
                    sendHTTPStatus(400, reason: "Bad Request", close: true)
                    return
                case .complete(let decoded, let nextIndex):
                    body = decoded
                    consumedEnd = nextIndex
                }
            } else if let lengthHeader = headers["content-length"] {
                guard let contentLength = Int(lengthHeader), contentLength >= 0 else {
                    sendHTTPStatus(400, reason: "Bad Request", close: true)
                    return
                }
                guard contentLength <= AcpApplicationMCPServer.maxBodyBytes else {
                    sendHTTPStatus(413, reason: "Payload Too Large", close: true)
                    return
                }
                guard readBuffer.count >= bodyStart + contentLength else { return }
                body = readBuffer.subdata(in: bodyStart ..< (bodyStart + contentLength))
                consumedEnd = bodyStart + contentLength
            } else {
                body = Data()
                consumedEnd = bodyStart
            }
            readBuffer.removeSubrange(0 ..< consumedEnd)

            let connectionHeader = headers["connection"]?.lowercased()
            let keepAlive: Bool
            if let connectionHeader {
                keepAlive = connectionHeader != "close"
            } else {
                keepAlive = version != "HTTP/1.0"
            }

            guard path == "/mcp" else {
                sendHTTPStatus(404, reason: "Not Found", close: !keepAlive)
                if keepAlive { processHTTP() }
                return
            }

            if method == "GET" {
                sendHTTPStatus(405, reason: "Method Not Allowed", extraHeaders: ["Allow: POST, DELETE"], close: !keepAlive)
                if keepAlive { processHTTP() }
                return
            }

            if let token = server.authToken {
                let supplied = headers["authorization"] ?? ""
                guard server.constantTimeEquals(supplied, "Bearer \(token)") else {
                    sendHTTPStatus(401, reason: "Unauthorized", close: true)
                    return
                }
            }

            if method == "DELETE" {
                sendHTTPStatus(200, reason: "OK", close: !keepAlive)
                if keepAlive { processHTTP() }
                return
            }

            guard method == "POST" else {
                sendHTTPStatus(405, reason: "Method Not Allowed", extraHeaders: ["Allow: POST, DELETE"], close: !keepAlive)
                if keepAlive { processHTTP() }
                return
            }

            inFlightHTTP = true
            inFlightRequests += 1
            let serverQueue = server.queue
            server.onMessage(body) { [weak self, weak server] replyData in
                serverQueue.async {
                    guard let self, let server, !server.stopped, !self.closed else { return }
                    self.inFlightHTTP = false
                    self.inFlightRequests -= 1
                    let shouldClose = !keepAlive || self.eofReached || self.closeAfterWrite
                    if let replyData {
                        self.sendHTTPJSON(replyData, close: shouldClose)
                    } else {
                        self.sendHTTPStatus(202, reason: "Accepted", close: shouldClose)
                    }
                    if !shouldClose {
                        self.processHTTP()
                    }
                }
            }
        }

        private func findHeaderEnd(in data: Data) -> Range<Int>? {
            let crlfcrlf = Data([0x0D, 0x0A, 0x0D, 0x0A])
            if let range = data.range(of: crlfcrlf) { return range }
            let lflf = Data([0x0A, 0x0A])
            if let range = data.range(of: lflf) { return range }
            return nil
        }

        private enum ChunkedDecode {
            case incomplete
            case malformed
            case tooLarge
            case complete(Data, Int)
        }

        private static func decodeChunked(_ data: Data, from start: Int, maxBytes: Int) -> ChunkedDecode {
            let crlf = Data([0x0D, 0x0A])
            var cursor = start
            var output = Data()
            while true {
                guard let lineEnd = data.range(of: crlf, in: cursor ..< data.count) else { return .incomplete }
                let sizeLine = String(decoding: data[cursor ..< lineEnd.lowerBound], as: UTF8.self)
                let hexPart = sizeLine.split(separator: ";", maxSplits: 1).first.map {
                    $0.trimmingCharacters(in: .whitespaces)
                } ?? ""
                guard let size = Int(hexPart, radix: 16), size >= 0 else { return .malformed }
                cursor = lineEnd.upperBound
                if size == 0 {
                    // Consume optional trailer lines ending with CRLF.
                    while true {
                        guard let trailerEnd = data.range(of: crlf, in: cursor ..< data.count) else { return .incomplete }
                        if trailerEnd.lowerBound == cursor {
                            return .complete(output, trailerEnd.upperBound)
                        }
                        cursor = trailerEnd.upperBound
                    }
                }
                guard output.count + size <= maxBytes else { return .tooLarge }
                guard cursor + size + 2 <= data.count else { return .incomplete }
                output.append(data[cursor ..< (cursor + size)])
                guard data[cursor + size] == 0x0D, data[cursor + size + 1] == 0x0A else { return .malformed }
                cursor += size + 2
            }
        }

        private func sendHTTPJSON(_ body: Data, close: Bool) {
            var header = "HTTP/1.1 200 OK\r\nContent-Type: application/json\r\nContent-Length: \(body.count)\r\n"
            header += close ? "Connection: close\r\n\r\n" : "Connection: keep-alive\r\n\r\n"
            var payload = Data(header.utf8)
            payload.append(body)
            enqueueWrite(payload, closeAfter: close)
        }

        private func sendHTTPStatus(_ code: Int, reason: String, extraHeaders: [String] = [], close: Bool) {
            var header = "HTTP/1.1 \(code) \(reason)\r\nContent-Length: 0\r\n"
            for extra in extraHeaders { header += "\(extra)\r\n" }
            header += close ? "Connection: close\r\n\r\n" : "Connection: keep-alive\r\n\r\n"
            enqueueWrite(Data(header.utf8), closeAfter: close)
        }

        // MARK: Stdio (newline-delimited JSON-RPC over Unix socket)

        private func processStdioLines(eof: Bool) {
            guard let server, !closed else { return }
            while let newline = readBuffer.firstIndex(of: 0x0A) {
                let line = readBuffer.subdata(in: 0 ..< newline)
                readBuffer.removeSubrange(0 ... newline)
                dispatchStdioLine(line, server: server)
            }
            if eof, !readBuffer.isEmpty {
                let line = readBuffer
                readBuffer.removeAll()
                dispatchStdioLine(line, server: server)
            } else if readBuffer.count > AcpApplicationMCPServer.maxLineBytes {
                close()
            }
        }

        private func dispatchStdioLine(_ raw: Data, server: AcpApplicationMCPServer) {
            let trimmed = raw.drop(while: { $0 == 0x20 || $0 == 0x09 || $0 == 0x0D })
            guard !trimmed.isEmpty else { return }
            inFlightRequests += 1
            let serverQueue = server.queue
            server.onMessage(Data(trimmed)) { [weak self, weak server] replyData in
                serverQueue.async {
                    guard let self, let server, !server.stopped, !self.closed else { return }
                    self.inFlightRequests -= 1
                    if let replyData {
                        var line = replyData
                        line.append(0x0A)
                        self.enqueueWrite(line, closeAfter: self.eofReached && self.inFlightRequests == 0)
                    } else if self.eofReached && self.inFlightRequests == 0 && self.writeBuffer.isEmpty {
                        self.close()
                    }
                }
            }
        }

        // MARK: Non-blocking buffered writes

        private func enqueueWrite(_ data: Data, closeAfter: Bool) {
            guard !closed else { return }
            writeBuffer.append(data)
            if closeAfter { closeAfterWrite = true }
            flushWrites()
        }

        private func flushWrites() {
            guard !closed else { return }
            while !writeBuffer.isEmpty {
                let written = writeBuffer.withUnsafeBytes { raw -> Int in
                    guard let base = raw.baseAddress else { return 0 }
                    return Darwin.write(fd, base, writeBuffer.count)
                }
                if written > 0 {
                    writeBuffer.removeFirst(written)
                } else if written < 0 {
                    if errno == EINTR { continue }
                    if errno == EAGAIN || errno == EWOULDBLOCK {
                        ensureWriteSource()
                        return
                    }
                    close()
                    return
                } else {
                    break
                }
            }
            writeSource?.cancel()
            writeSource = nil
            if closeAfterWrite && inFlightRequests == 0 {
                close()
            }
        }

        private func ensureWriteSource() {
            guard writeSource == nil, let server, !closed else { return }
            let source = DispatchSource.makeWriteSource(fileDescriptor: fd, queue: server.queue)
            source.setEventHandler { [weak self] in self?.flushWrites() }
            pendingCancels += 1
            source.setCancelHandler { [self] in
                self.pendingCancels -= 1
                self.closeFDIfNeeded()
            }
            writeSource = source
            source.resume()
        }
    }
}

/// Executes registered host application tools for `AcpAgentRuntime`, matching the semantics
/// of Claude SDK MCP and Codex dynamic tools: serial mutations by default, concurrent bypass
/// for `concurrentTools`, `executionTimeout` with lease revocation, duplicate call ID reuse,
/// image attachment validation, and 1 MB transport payload bounding.
/// All mutable state is confined to `queue`.
internal final class AcpApplicationToolRunner: @unchecked Sendable {
    private struct PendingCall {
        var call: AgentToolCall
        var item: AgentChatItem
        var context: AgentToolExecutionContext
        var result: AgentToolResult?
        var replies: [(AgentToolResult) -> Void]
    }

    private let queue: DispatchQueue
    private let tools: AgentToolConfiguration
    private let processToken: String
    private let onEvent: @Sendable (AgentRuntimeEvent) -> Void
    private let isActive: () -> Bool
    private let currentTurnID: () -> String
    private let onToolActivity: () -> Void

    private var calls: [String: PendingCall] = [:]
    private var callOrder: [String] = []
    private var tasks: [String: Task<Void, Never>] = [:]
    private var serialQueue: [String] = []
    private var activeSerialID: String?
    private var leases: [UUID: AgentToolExecutionContext] = [:]
    private var cancelling = false
    private var stopped = false

    init(queue: DispatchQueue,
         tools: AgentToolConfiguration,
         processToken: String,
         onEvent: @escaping @Sendable (AgentRuntimeEvent) -> Void,
         isActive: @escaping () -> Bool,
         currentTurnID: @escaping () -> String,
         onToolActivity: @escaping () -> Void) {
        self.queue = queue
        self.tools = tools
        self.processToken = processToken
        self.onEvent = onEvent
        self.isActive = isActive
        self.currentTurnID = currentTurnID
        self.onToolActivity = onToolActivity
    }

    /// Whether a host tool call runs or waits its turn, so a quiet agent is busy, not stalled.
    var runsCalls: Bool { !tasks.isEmpty || !serialQueue.isEmpty }

    /// Handles one incoming MCP JSON-RPC 2.0 message on `queue`.
    func receive(data: Data, reply: @escaping @Sendable (Data?) -> Void) {
        guard !stopped else {
            reply(nil)
            return
        }
        guard let message = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] else {
            reply(Self.encodeJSON(["jsonrpc": "2.0", "id": NSNull(),
                                   "error": ["code": -32700, "message": "Parse error"]]))
            return
        }
        guard let wireID = message["id"], !(wireID is NSNull) else {
            // JSON-RPC notifications (e.g. `notifications/initialized`, `notifications/roots/list_changed`) get no JSON body.
            reply(nil)
            return
        }
        let params = message["params"] as? [String: Any] ?? [:]
        let respondResult: ([String: Any]) -> Void = { result in
            reply(Self.encodeJSON(["jsonrpc": "2.0", "id": wireID, "result": result]))
        }
        let respondError: (Int, String) -> Void = { code, text in
            reply(Self.encodeJSON(["jsonrpc": "2.0", "id": wireID, "error": ["code": code, "message": text]]))
        }
        switch message["method"] as? String {
        case "initialize":
            respondResult([
                "protocolVersion": params["protocolVersion"] ?? "2025-06-18",
                "capabilities": ["tools": [String: Any]()],
                "serverInfo": ["name": AcpApplicationToolNaming.serverName, "version": AgentKitVersion.current],
            ])
        case "ping":
            respondResult([:])
        case "tools/list":
            let definitions = tools.definitions.map {
                ["name": $0.name, "description": $0.description, "inputSchema": $0.inputSchema.foundationValue] as [String: Any]
            }
            respondResult(["tools": definitions])
        case "tools/call":
            let arguments: AgentJSONValue
            do {
                arguments = try AgentJSONValue(foundation: params["arguments"] ?? [String: Any]())
            } catch {
                respondResult(Self.mcpResult(.failure("Tool arguments are invalid.")))
                return
            }
            let call = AgentToolCall(id: Self.callID(params: params, wireID: wireID, processToken: processToken),
                                     name: params["name"] as? String ?? "",
                                     arguments: arguments)
            enqueue(call) { result in
                respondResult(Self.mcpResult(result))
            }
        default:
            respondError(-32601, "Method not found")
        }
    }

    func cancelAll(stop: Bool = false) {
        if stop { stopped = true }
        cancelling = true
        let activeLeases = Array(leases.values)
        leases.removeAll()
        for lease in activeLeases { lease.revoke() }
        let ids = Set(tasks.keys).union(serialQueue)
        serialQueue.removeAll()
        activeSerialID = nil
        for id in ids {
            tasks[id]?.cancel()
            finish(id, result: .failure("Tool call cancelled; no further work is authorized."), interrupted: true)
        }
        cancelling = false
    }

    // MARK: Execution

    private func enqueue(_ call: AgentToolCall, reply: @escaping (AgentToolResult) -> Void) {
        guard tools.definitions.contains(where: { $0.name == call.name }) else {
            reply(.failure("Unknown application tool: \(call.name)"))
            return
        }
        guard isActive(), call.arguments.object != nil, !call.id.isEmpty, call.id.utf8.count <= 1024 else {
            reply(.failure("The tool call was cancelled or its arguments are invalid."))
            return
        }
        if var existing = calls[call.id] {
            guard existing.call == call else {
                reply(.failure("A tool call ID was reused with different arguments."))
                return
            }
            if let result = existing.result {
                reply(result)
            } else {
                existing.replies.append(reply)
                calls[call.id] = existing
            }
            return
        }
        guard tasks.count + serialQueue.count < 64 else {
            reply(.failure("Too many pending application tool calls."))
            return
        }
        onToolActivity()
        var item = AgentChatItem(id: call.id, kind: .tool, text: call.name, isComplete: false,
                                 tool: .init(name: call.name, category: .other, input: call.arguments.text,
                                             status: .queued, presentation: .dynamicTool),
                                 workContext: .init(providerTurnID: currentTurnID(), sourceStatus: "running"))
        item.tool?.isApplicationTool = true
        let context = AgentToolExecutionContext(callID: call.id, tool: call.name)
        leases[context.id] = context
        calls[call.id] = PendingCall(call: call, item: item, context: context, replies: [reply])
        callOrder.append(call.id)
        onEvent(.item(item))
        if tools.concurrentTools.contains(call.name) {
            start(call.id)
        } else {
            serialQueue.append(call.id)
            drainSerialQueue()
        }
    }

    private func drainSerialQueue() {
        guard !cancelling, !stopped, isActive(), activeSerialID == nil, !serialQueue.isEmpty else { return }
        let id = serialQueue.removeFirst()
        activeSerialID = id
        start(id)
    }

    private func start(_ id: String) {
        guard var pending = calls[id], pending.result == nil else { return }
        let context = pending.context, call = pending.call, tools = tools
        pending.item.tool?.status = .running
        pending.item.tool?.startedAt = Date()
        AgentLog.logger.info("application_tool_start call=\(id, privacy: .public) tool=\(call.name, privacy: .public) lease=\(context.id.uuidString, privacy: .public)")
        calls[id] = pending
        onEvent(.item(pending.item))
        tasks[id] = Task { [weak self] in
            let result = await AgentToolExecutionContext.$current.withValue(context) {
                guard !context.isCancelled, !Task.isCancelled else { return AgentToolResult.failure("Tool call cancelled.") }
                return await tools.handle(call)
            }
            self?.queue.async { [weak self] in
                guard let self, !self.stopped,
                      self.tasks[id] != nil, self.calls[id]?.context.id == context.id else { return }
                self.finish(id, result: result)
            }
        }
        // Retire uncooperative workers directly without blocking in a task group.
        queue.asyncAfter(deadline: .now() + tools.executionTimeout) { [weak self] in
            guard let self, !self.stopped,
                  self.tasks[id] != nil, self.calls[id]?.context.id == context.id else { return }
            context.revoke()
            self.tasks[id]?.cancel()
            self.finish(id, result: .failure("Tool timed out. Execution authority was revoked; inspect the application state before retrying."), timedOut: true)
        }
    }

    private func finish(_ id: String, result supplied: AgentToolResult, interrupted: Bool = false, timedOut: Bool = false) {
        guard var pending = calls[id], pending.result == nil else { return }
        var result = supplied
        do {
            try AgentChatAttachment.validate(result.images)
            guard result.images.allSatisfy({ ["image/jpeg", "image/png", "image/gif", "image/webp"].contains($0.mimeType) }) else {
                throw AgentRuntimeError("Unsupported tool image format.")
            }
        } catch {
            result.images = []
            result.text += "\nPresentation warning: " + error.localizedDescription
        }
        let fullText = result.text
        if result.text.utf8.count > 1024 * 1024 {
            var summary: [String: Any] = [
                "presentation_warning": "Result exceeds transport limit. Execution outcome is unchanged; full output is retained in the tool inspector.",
                "is_error": result.isError,
            ]
            if let original = try? JSONSerialization.jsonObject(with: Data(result.text.utf8)) as? [String: Any] {
                for key in ["revision", "draft_id", "operation_id", "mutation", "error"] {
                    if let value = original[key] as? String, value.utf8.count < 4096 { summary[key] = value }
                }
            }
            result.text = agentRuntimeJSON(summary) ?? "Execution finished; full output is retained in the tool inspector."
        }
        pending.result = result
        pending.item.isComplete = true
        pending.item.detail = result.text
        pending.item.tool?.output = fullText
        let status: AgentToolActivity.Status = interrupted ? .interrupted : timedOut ? .timedOut : result.isError ? .failed : .completed
        pending.item.tool?.status = status
        pending.item.tool?.completedAt = Date()
        pending.item.workContext?.sourceStatus = status == .completed ? "completed" : status == .interrupted ? "interrupted" : "failed"
        AgentLog.logger.info("application_tool_finish call=\(id, privacy: .public) tool=\(pending.call.name, privacy: .public) status=\(status.rawValue, privacy: .public)")
        pending.item.attachments = result.images.isEmpty ? nil : result.images.map(\.descriptor)
        let replies = pending.replies
        pending.replies.removeAll()
        calls[id] = pending
        leases.removeValue(forKey: pending.context.id)
        tasks.removeValue(forKey: id)
        if activeSerialID == id { activeSerialID = nil }
        onEvent(result.images.isEmpty ? .item(pending.item) : .toolItem(pending.item, images: result.images))
        onToolActivity()
        if !stopped {
            for reply in replies { reply(result) }
        }
        drainSerialQueue()
        while callOrder.count > 512, let first = callOrder.first, calls[first]?.result != nil {
            callOrder.removeFirst()
            calls.removeValue(forKey: first)
        }
    }

    // MARK: Formatting

    private static func callID(params: [String: Any], wireID: Any, processToken: String) -> String {
        if let meta = params["_meta"] as? [String: Any] {
            for key in ["claudecode/toolUseId", "toolUseId", "toolCallId", "callId"] {
                if let explicit = meta[key] as? String, !explicit.isEmpty { return explicit }
            }
        }
        return "acp-app:\(processToken):\(agentRuntimeID(wireID))"
    }

    private static func mcpResult(_ result: AgentToolResult) -> [String: Any] {
        var content: [[String: Any]] = [["type": "text", "text": result.text]]
        content += result.images.map {
            ["type": "image", "data": $0.data.base64EncodedString(), "mimeType": $0.mimeType]
        }
        return ["content": content, "isError": result.isError]
    }

    private static func encodeJSON(_ object: [String: Any]) -> Data? {
        try? JSONSerialization.data(withJSONObject: object, options: [.sortedKeys])
    }
}
