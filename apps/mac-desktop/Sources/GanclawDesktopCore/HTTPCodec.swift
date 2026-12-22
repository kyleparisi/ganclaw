import Foundation

/// Minimal HTTP/1.1 (and HTTP/1.0) request parser and response serializer supporting keep-alive.
public struct HTTPRequest: Equatable, Sendable {
    public var method: String
    public var path: String
    public var version: String
    public var headers: [String: String] // lowercased header names
    public var body: Data

    public init(method: String, path: String, version: String = "HTTP/1.1", headers: [String: String], body: Data) {
        self.method = method
        self.path = path
        self.version = version
        self.headers = headers
        self.body = body
    }

    public var wantsClose: Bool {
        let conn = headers["connection"]?.lowercased() ?? ""
        if version == "HTTP/1.0" {
            return !conn.contains("keep-alive")
        }
        return conn.contains("close")
    }

    public var bearerToken: String? {
        guard let auth = headers["authorization"] else { return nil }
        let prefix = "Bearer "
        guard auth.hasPrefix(prefix) else { return nil }
        return String(auth.dropFirst(prefix.count))
    }

    public var hasOriginHeader: Bool {
        headers["origin"] != nil
    }

    /// Accepts loopback hostnames (`127.0.0.1` or `localhost`) with any valid port
    /// (or no port) so SSH reverse tunnels forwarding a different remote port work
    /// while still blocking DNS rebinding from external hostnames.
    public var isValidLoopbackHost: Bool {
        guard let rawHost = headers["host"]?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased(),
              !rawHost.isEmpty else {
            return false
        }
        let host: String
        if let colon = rawHost.lastIndex(of: ":") {
            host = String(rawHost[..<colon])
            let portStr = String(rawHost[rawHost.index(after: colon)...])
            guard !portStr.isEmpty,
                  portStr.allSatisfy({ $0 >= "0" && $0 <= "9" }),
                  let portNum = UInt16(portStr),
                  portNum > 0 else {
                return false
            }
        } else {
            host = rawHost
        }
        return host == "127.0.0.1" || host == "localhost"
    }

    public var isJSONContentType: Bool {
        guard let ct = headers["content-type"]?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() else {
            return false
        }
        let mediaType = ct.split(separator: ";", maxSplits: 1).first?.trimmingCharacters(in: .whitespaces) ?? ""
        return mediaType == "application/json"
    }
}

public enum HTTPParseResult: Equatable, Sendable {
    case incomplete
    case request(HTTPRequest, consumedBytes: Int)
    case invalid(String)
}

public enum HTTPCodec {
    public static let maxHeaderBytes = 64 * 1024
    public static let maxBodyBytes = 4 * 1024 * 1024

    private static let headerTerminator = Data([0x0D, 0x0A, 0x0D, 0x0A]) // \r\n\r\n

    public static func parseRequest(from buffer: Data) -> HTTPParseResult {
        guard let headerEnd = buffer.range(of: headerTerminator) else {
            if buffer.count > maxHeaderBytes {
                return .invalid("HTTP headers exceed maximum size")
            }
            return .incomplete
        }

        let headerData = buffer[buffer.startIndex..<headerEnd.lowerBound]
        guard let headerText = String(data: headerData, encoding: .utf8) else {
            return .invalid("HTTP headers are not valid UTF-8")
        }

        let lines = headerText.components(separatedBy: "\r\n")
        guard let requestLine = lines.first, !requestLine.isEmpty else {
            return .invalid("missing HTTP request line")
        }

        let parts = requestLine.split(separator: " ", omittingEmptySubsequences: true)
        guard parts.count == 3 else {
            return .invalid("malformed HTTP request line")
        }
        let method = String(parts[0])
        let fullTarget = String(parts[1])
        let version = String(parts[2])
        guard version == "HTTP/1.1" || version == "HTTP/1.0" else {
            return .invalid("unsupported HTTP version")
        }
        let path = fullTarget.split(separator: "?", maxSplits: 1).first.map(String.init) ?? fullTarget

        var headers: [String: String] = [:]
        var sawContentLength = false
        for line in lines.dropFirst() {
            guard !line.isEmpty else { continue }
            guard let colon = line.firstIndex(of: ":") else {
                return .invalid("malformed HTTP header line")
            }
            let key = line[..<colon].trimmingCharacters(in: .whitespaces).lowercased()
            let val = line[line.index(after: colon)...].trimmingCharacters(in: .whitespaces)
            if key == "content-length" {
                if sawContentLength {
                    return .invalid("duplicate Content-Length header")
                }
                sawContentLength = true
            }
            headers[key] = val
        }

        if headers["transfer-encoding"]?.lowercased().contains("chunked") == true {
            return .invalid("chunked transfer-encoding is not supported")
        }

        var contentLength = 0
        if let rawLen = headers["content-length"] {
            guard !rawLen.isEmpty,
                  rawLen.allSatisfy({ $0 >= "0" && $0 <= "9" }),
                  let parsed = Int(rawLen) else {
                return .invalid("invalid Content-Length header")
            }
            if parsed > maxBodyBytes {
                return .invalid("request body exceeds maximum size")
            }
            contentLength = parsed
        }

        let bodyStart = headerEnd.upperBound
        let totalNeeded = buffer.distance(from: buffer.startIndex, to: bodyStart) + contentLength
        if buffer.count < totalNeeded {
            return .incomplete
        }

        let bodyEnd = buffer.index(bodyStart, offsetBy: contentLength)
        let body = Data(buffer[bodyStart..<bodyEnd])
        return .request(
            HTTPRequest(method: method, path: path, version: version, headers: headers, body: body),
            consumedBytes: totalNeeded
        )
    }

    public static func encodeResponse(
        status: Int,
        reason: String,
        body: Data,
        contentType: String = "application/json",
        keepAlive: Bool = true
    ) -> Data {
        let conn = keepAlive ? "keep-alive" : "close"
        let header = "HTTP/1.1 \(status) \(reason)\r\n" +
            "Content-Type: \(contentType)\r\n" +
            "Content-Length: \(body.count)\r\n" +
            "Connection: \(conn)\r\n" +
            "\r\n"
        var out = Data(header.utf8)
        out.append(body)
        return out
    }
}
