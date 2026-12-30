import Darwin
import Foundation

/// One request, one connection, no retry.
///
/// `URLSession` silently retries idempotent GETs when a connection drops before
/// the response arrives. That is harmless for ordinary reads and catastrophic
/// for `GET /sessions/{id}/read`, whose first request already consumed the
/// shared buffer: a transparent retry would consume a second time before the
/// client ever learns the first reply was lost. This loopback-only transport
/// writes the request once and reports the connection loss as an unknown
/// outcome instead.
struct SingleShotHTTP: Sendable {
    static let maxHeaderBytes = 64 * 1024
    static let maxBodyBytes = 16 * 1024 * 1024

    struct Response: Sendable {
        let status: Int
        let headers: [String: String]
        let body: Data
    }

    static func get(baseURL: URL, path: String, token: String, traceId: String) throws -> Response {
        try send(baseURL: baseURL, path: path, method: "GET", token: token, traceId: traceId)
    }

    static func putJSON(baseURL: URL, path: String, token: String, traceId: String,
                        workflowInstance: UUID, body: Data) throws -> Response {
        let fields = "X-Agent2SSH-Workflow-Instance: \(workflowInstance.uuidString.lowercased())\r\n"
            + "Content-Type: application/json\r\n"
            + "Content-Length: \(body.count)\r\n"
        return try send(baseURL: baseURL, path: path, method: "PUT", token: token,
                        traceId: traceId, fields: fields, body: body)
    }

    private static func send(baseURL: URL, path: String, method: String, token: String, traceId: String,
                             fields: String = "", body: Data = Data()) throws -> Response {
        guard let host = baseURL.host, let port = baseURL.port else {
            throw unknown(L("本地服务地址无效，读取结果未知。"))
        }
        let hostName = (host.hasPrefix("[") && host.hasSuffix("]"))
            ? String(host.dropFirst().dropLast()) : host
        var hints = addrinfo()
        hints.ai_family = AF_UNSPEC
        hints.ai_socktype = SOCK_STREAM
        hints.ai_protocol = IPPROTO_TCP
        var resolved: UnsafeMutablePointer<addrinfo>?
        guard getaddrinfo(hostName, String(port), &hints, &resolved) == 0,
              let first = resolved else {
            throw unknown(L("无法解析本地服务地址，读取结果未知。"))
        }
        defer { freeaddrinfo(resolved) }

        var fd: Int32 = -1
        var cursor: UnsafeMutablePointer<addrinfo>? = first
        while let candidate = cursor {
            let socketFD = socket(candidate.pointee.ai_family,
                                  candidate.pointee.ai_socktype,
                                  candidate.pointee.ai_protocol)
            if socketFD >= 0 {
                var timeout = timeval(tv_sec: 15, tv_usec: 0)
                var noSIGPIPE: Int32 = 1
                setsockopt(socketFD, SOL_SOCKET, SO_NOSIGPIPE, &noSIGPIPE,
                           socklen_t(MemoryLayout<Int32>.size))
                setsockopt(socketFD, SOL_SOCKET, SO_RCVTIMEO, &timeout,
                           socklen_t(MemoryLayout<timeval>.size))
                setsockopt(socketFD, SOL_SOCKET, SO_SNDTIMEO, &timeout,
                           socklen_t(MemoryLayout<timeval>.size))
                if connect(socketFD, candidate.pointee.ai_addr,
                           candidate.pointee.ai_addrlen) == 0 {
                    fd = socketFD
                    break
                }
                close(socketFD)
            }
            cursor = candidate.pointee.ai_next
        }
        guard fd >= 0 else {
            throw unknown(L("无法连接本地服务，读取结果未知。"))
        }
        defer { close(fd) }

        let hostHeader = hostName.contains(":")
            ? "[\(hostName)]:\(port)" : "\(hostName):\(port)"
        let request = "\(method) \(path) HTTP/1.1\r\n"
            + "Host: \(hostHeader)\r\n"
            + "Authorization: Bearer \(token)\r\n"
            + "X-Agent2SSH-Trace-Id: \(traceId)\r\n"
            + "Accept: application/json\r\n"
            + "Connection: close\r\n"
            + fields + "\r\n"
        var bytes = Data(request.utf8)
        bytes.append(body)
        var sent = 0
        while sent < bytes.count {
            let count = bytes.withUnsafeBytes { raw -> Int in
                guard let base = raw.baseAddress else { return -1 }
                return Darwin.send(fd, base.advanced(by: sent), bytes.count - sent, 0)
            }
            if count > 0 {
                sent += count
                continue
            }
            if count < 0 && errno == EINTR { continue }
            // No reconnect and no resend: the request may have reached the
            // daemon. Surface the unknown outcome to the caller.
            throw unknown(L("发送读取请求时连接中断，结果未知。"))
        }

        var data = Data()
        var buffer = [UInt8](repeating: 0, count: 16_384)
        let maxResponseBytes = maxHeaderBytes + maxBodyBytes
        while true {
            let count = buffer.withUnsafeMutableBytes { raw -> Int in
                guard let base = raw.baseAddress else { return -1 }
                return Darwin.recv(fd, base, raw.count, 0)
            }
            if count > 0 {
                guard data.count + count <= maxResponseBytes else {
                    throw unknown(L("读取回复超过大小上限，结果未知。"))
                }
                data.append(contentsOf: buffer[0..<count])
                continue
            }
            if count == 0 { break }
            if errno == EINTR { continue }
            let reason = String(cString: strerror(errno))
            throw unknown(L("读取回复丢失（\(reason)），结果未知。"))
        }

        return try parseResponse(data, maxBodyBytes: maxBodyBytes)
    }

    static func parseResponse(_ data: Data, maxBodyBytes: Int = maxBodyBytes) throws -> Response {
        let separator = Data("\r\n\r\n".utf8)
        guard let split = data.range(of: separator) else {
            throw unknown(L("读取回复不完整，结果未知。"))
        }
        guard split.lowerBound <= maxHeaderBytes else {
            throw unknown(L("读取回复头部超过大小上限，结果未知。"))
        }
        let headerText = String(decoding: data[..<split.lowerBound], as: UTF8.self)
        let lines = headerText.components(separatedBy: "\r\n")
        guard let statusLine = lines.first else {
            throw unknown(L("读取回复格式无效，结果未知。"))
        }
        let parts = statusLine.split(separator: " ", maxSplits: 2)
        guard parts.count >= 2, let status = Int(parts[1]) else {
            throw unknown(L("读取回复状态无效，结果未知。"))
        }
        var headers: [String: String] = [:]
        for line in lines.dropFirst() {
            guard let colon = line.firstIndex(of: ":") else { continue }
            let name = line[..<colon].trimmingCharacters(in: .whitespaces).lowercased()
            let value = line[line.index(after: colon)...]
                .trimmingCharacters(in: .whitespaces)
            headers[name] = value
        }
        var body = Data(data[split.upperBound...])
        if headers["transfer-encoding"]?.lowercased().contains("chunked") == true {
            body = try decodeChunked(body, maxBodyBytes: maxBodyBytes)
        } else if let rawLength = headers["content-length"] {
            guard let length = Int(rawLength), length >= 0, length <= maxBodyBytes else {
                throw unknown(L("读取回复长度无效或超过上限，结果未知。"))
            }
            if body.count < length {
                throw unknown(L("读取回复被截断，结果未知。"))
            }
            if body.count > length {
                body = Data(body.prefix(length))
            }
        } else if body.count > maxBodyBytes {
            throw unknown(L("读取回复超过大小上限，结果未知。"))
        }
        return Response(status: status, headers: headers, body: body)
    }

    private static func unknown(_ message: String) -> DaemonError {
        DaemonError(message: message, kind: .resultUnknown)
    }

    private static func decodeChunked(_ data: Data, maxBodyBytes: Int) throws -> Data {
        var output = Data()
        var index = data.startIndex
        let crlf = Data("\r\n".utf8)
        while index < data.endIndex {
            guard let lineRange = data.range(of: crlf, options: [], in: index..<data.endIndex) else {
                throw unknown(L("读取回复分块不完整，结果未知。"))
            }
            let sizeText = String(decoding: data[index..<lineRange.lowerBound], as: UTF8.self)
                .split(separator: ";").first.map(String.init)?
                .trimmingCharacters(in: .whitespaces) ?? ""
            guard let size = Int(sizeText, radix: 16), size >= 0 else {
                throw unknown(L("读取回复分块大小无效，结果未知。"))
            }
            index = lineRange.upperBound
            if size == 0 { return output }
            guard size <= maxBodyBytes - output.count else {
                throw unknown(L("读取回复超过大小上限，结果未知。"))
            }
            guard let chunkEnd = data.index(index, offsetBy: size, limitedBy: data.endIndex) else {
                throw unknown(L("读取回复分块被截断，结果未知。"))
            }
            output.append(data[index..<chunkEnd])
            index = chunkEnd
            guard data.range(of: crlf, options: [], in: index..<data.endIndex)?.lowerBound == index else {
                throw unknown(L("读取回复分块分隔无效，结果未知。"))
            }
            index = data.index(index, offsetBy: 2)
        }
        throw unknown(L("读取回复分块不完整，结果未知。"))
    }
}
