import Foundation

/// RFC 8620 §6.1 response returned by the JMAP upload endpoint (`uploadUrl`).
public struct BlobUploadResponse: Sendable, Equatable, Codable {
    public let accountId: String
    public let blobId: String
    public let type: String
    public let size: Int64

    public init(accountId: String, blobId: String, type: String, size: Int64) {
        self.accountId = accountId
        self.blobId = blobId
        self.type = type
        self.size = size
    }
}

/// RFC 6570 Level 1 URI template expander for JMAP `downloadUrl`, `uploadUrl`, and `eventSourceUrl`.
public enum JMAPURITemplate: Sendable {
    /// RFC 3986 unreserved characters (`ALPHA / DIGIT / "-" / "." / "_" / "~"`).
    private static let unreservedAllowed: CharacterSet = {
        var set = CharacterSet()
        set.insert(charactersIn: "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-._~")
        return set
    }()

    /// Percent-encodes a single URI template variable value strictly per RFC 6570 §3.2.1.
    public static func percentEncode(_ value: String) -> String {
        value.addingPercentEncoding(withAllowedCharacters: unreservedAllowed) ?? value
    }

    /// Expands RFC 6570 Level 1 `{var}` and Level 3 form-style query `{?var1,var2}` / `{&var1,var2}` placeholders.
    /// Throws `JMAPError.invalidRequest` if any unexpanded `{` or `}` remains or the result is not a valid URL.
    public static func expand(_ template: String, variables: [String: String]) throws -> URL {
        var result = ""
        var index = template.startIndex

        while index < template.endIndex {
            let char = template[index]
            if char == "{" {
                guard let close = template[index...].firstIndex(of: "}") else {
                    throw JMAPError.invalidRequest("Malformed URI template with unclosed '{': \(template)")
                }
                let expr = String(template[template.index(after: index)..<close])
                if expr.hasPrefix("?") || expr.hasPrefix("&") {
                    let prefix = String(expr.prefix(1))
                    let names = expr.dropFirst().split(separator: ",").map(String.init)
                    var pairs: [String] = []
                    for name in names {
                        if let value = variables[name] {
                            pairs.append("\(name)=\(percentEncode(value))")
                        }
                    }
                    if !pairs.isEmpty {
                        result.append(prefix)
                        result.append(pairs.joined(separator: "&"))
                    }
                } else if let value = variables[expr] {
                    result.append(percentEncode(value))
                } else {
                    throw JMAPError.invalidRequest("Unexpanded URI template variable '{\(expr)}' in \(template)")
                }
                index = template.index(after: close)
            } else if char == "}" {
                throw JMAPError.invalidRequest("Malformed URI template with stray '}': \(template)")
            } else {
                result.append(char)
                index = template.index(after: index)
            }
        }

        guard let url = URL(string: result) else {
            throw JMAPError.invalidRequest("Expanded URI template is not a valid URL: \(result)")
        }
        return url
    }
}

/// Handles JMAP binary blob upload (`uploadUrl`) and streaming download (`downloadUrl`) per RFC 8620 §6.
public struct JMAPBlobTransfer: Sendable {
    public let downloadUrlTemplate: String
    public let uploadUrlTemplate: String
    public let maxSizeUpload: Int64
    public let authProvider: any JMAPAuthProvider
    public let urlSession: URLSession
    public let userAgent: String

    public init(
        downloadUrlTemplate: String,
        uploadUrlTemplate: String,
        maxSizeUpload: Int64 = 50_000_000,
        authProvider: any JMAPAuthProvider,
        urlSession: URLSession = .shared,
        userAgent: String = "Fastermail-JMAPClient/1.0"
    ) {
        self.downloadUrlTemplate = downloadUrlTemplate
        self.uploadUrlTemplate = uploadUrlTemplate
        self.maxSizeUpload = maxSizeUpload
        self.authProvider = authProvider
        self.urlSession = urlSession
        self.userAgent = userAgent
    }

    public init(
        session: JMAPSession,
        authProvider: any JMAPAuthProvider,
        urlSession: URLSession = .shared,
        userAgent: String = "Fastermail-JMAPClient/1.0"
    ) {
        self.init(
            downloadUrlTemplate: session.downloadUrl,
            uploadUrlTemplate: session.uploadUrl,
            maxSizeUpload: session.maxSizeUpload,
            authProvider: authProvider,
            urlSession: urlSession,
            userAgent: userAgent
        )
    }

    // MARK: - URL Template Expansion

    /// Expands `downloadUrl` replacing `{accountId}`, `{blobId}`, `{type}`, and `{name}`.
    public func downloadURL(
        accountId: String,
        blobId: String,
        type: String = "application/octet-stream",
        name: String = "download"
    ) throws -> URL {
        try JMAPURITemplate.expand(
            downloadUrlTemplate,
            variables: [
                "accountId": accountId,
                "blobId": blobId,
                "type": type,
                "name": name,
            ]
        )
    }

    /// Expands `uploadUrl` replacing `{accountId}`.
    public func uploadURL(accountId: String) throws -> URL {
        try JMAPURITemplate.expand(
            uploadUrlTemplate,
            variables: ["accountId": accountId]
        )
    }

    // MARK: - Upload

    /// Uploads in-memory binary data to the JMAP `uploadUrl`.
    public func upload(
        accountId: String,
        data: Data,
        contentType: String = "application/octet-stream"
    ) async throws -> BlobUploadResponse {
        if maxSizeUpload > 0, Int64(data.count) > maxSizeUpload {
            throw JMAPError.methodError(
                JMAPMethodError(
                    type: .requestTooLarge,
                    description: "Blob size \(data.count) bytes exceeds maxSizeUpload \(maxSizeUpload)"
                )
            )
        }

        let url = try uploadURL(accountId: accountId)
        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.setValue(contentType, forHTTPHeaderField: "Content-Type")
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        request.setValue(userAgent, forHTTPHeaderField: "User-Agent")
        request.setValue(try await authProvider.authorizationHeaderValue(), forHTTPHeaderField: "Authorization")

        let (responseData, response): (Data, URLResponse)
        do {
            (responseData, response) = try await urlSession.upload(for: request, from: data)
        } catch {
            throw JMAPError.transportError(error.localizedDescription)
        }

        try validateResponse(response, data: responseData)
        return try decodeUploadResponse(responseData)
    }

    /// Streams a file directly from disk to the JMAP `uploadUrl` without buffering the whole file in memory.
    public func upload(
        accountId: String,
        fileURL: URL,
        contentType: String = "application/octet-stream"
    ) async throws -> BlobUploadResponse {
        if maxSizeUpload > 0,
           let values = try? fileURL.resourceValues(forKeys: [.fileSizeKey]),
           let fileSize = values.fileSize,
           Int64(fileSize) > maxSizeUpload {
            throw JMAPError.methodError(
                JMAPMethodError(
                    type: .requestTooLarge,
                    description: "File size \(fileSize) bytes exceeds maxSizeUpload \(maxSizeUpload)"
                )
            )
        }

        let url = try uploadURL(accountId: accountId)
        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.setValue(contentType, forHTTPHeaderField: "Content-Type")
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        request.setValue(userAgent, forHTTPHeaderField: "User-Agent")
        request.setValue(try await authProvider.authorizationHeaderValue(), forHTTPHeaderField: "Authorization")

        let (responseData, response): (Data, URLResponse)
        do {
            (responseData, response) = try await urlSession.upload(for: request, fromFile: fileURL)
        } catch {
            throw JMAPError.transportError(error.localizedDescription)
        }

        try validateResponse(response, data: responseData)
        return try decodeUploadResponse(responseData)
    }

    // MARK: - Download

    /// Downloads a blob into memory, with optional HTTP `Range` byte slice (e.g., `0...1023`).
    public func downloadData(
        accountId: String,
        blobId: String,
        type: String = "application/octet-stream",
        name: String = "download",
        byteRange: ClosedRange<Int64>? = nil
    ) async throws -> (Data, HTTPURLResponse) {
        let request = try await makeDownloadRequest(
            accountId: accountId,
            blobId: blobId,
            type: type,
            name: name,
            byteRange: byteRange
        )
        let (data, response): (Data, URLResponse)
        do {
            (data, response) = try await urlSession.data(for: request)
        } catch {
            throw JMAPError.transportError(error.localizedDescription)
        }
        let http = try validateResponse(response, data: data)
        return (data, http)
    }

    /// Streams a blob progressively as `URLSession.AsyncBytes`.
    public func downloadStream(
        accountId: String,
        blobId: String,
        type: String = "application/octet-stream",
        name: String = "download",
        byteRange: ClosedRange<Int64>? = nil
    ) async throws -> (URLSession.AsyncBytes, HTTPURLResponse) {
        let request = try await makeDownloadRequest(
            accountId: accountId,
            blobId: blobId,
            type: type,
            name: name,
            byteRange: byteRange
        )
        let (bytes, response): (URLSession.AsyncBytes, URLResponse)
        do {
            (bytes, response) = try await urlSession.bytes(for: request)
        } catch {
            throw JMAPError.transportError(error.localizedDescription)
        }
        let http = try validateResponse(response, data: Data())
        return (bytes, http)
    }

    /// Streams a blob directly to a temporary local file URL on disk (caller moves/removes the file).
    public func downloadToFile(
        accountId: String,
        blobId: String,
        type: String = "application/octet-stream",
        name: String = "download"
    ) async throws -> (URL, HTTPURLResponse) {
        let request = try await makeDownloadRequest(
            accountId: accountId,
            blobId: blobId,
            type: type,
            name: name,
            byteRange: nil
        )
        let (localURL, response): (URL, URLResponse)
        do {
            (localURL, response) = try await urlSession.download(for: request)
        } catch {
            throw JMAPError.transportError(error.localizedDescription)
        }
        do {
            let http = try validateResponse(response, data: Data())
            return (localURL, http)
        } catch {
            try? FileManager.default.removeItem(at: localURL)
            throw error
        }
    }

    // MARK: - Helpers

    private func makeDownloadRequest(
        accountId: String,
        blobId: String,
        type: String,
        name: String,
        byteRange: ClosedRange<Int64>?
    ) async throws -> URLRequest {
        let url = try downloadURL(accountId: accountId, blobId: blobId, type: type, name: name)
        var request = URLRequest(url: url)
        request.httpMethod = "GET"
        request.setValue(userAgent, forHTTPHeaderField: "User-Agent")
        request.setValue(try await authProvider.authorizationHeaderValue(), forHTTPHeaderField: "Authorization")
        if let byteRange {
            request.setValue("bytes=\(byteRange.lowerBound)-\(byteRange.upperBound)", forHTTPHeaderField: "Range")
        }
        return request
    }

    @discardableResult
    private func validateResponse(_ response: URLResponse, data: Data) throws -> HTTPURLResponse {
        guard let http = response as? HTTPURLResponse else {
            throw JMAPError.transportError("Non-HTTP response received")
        }
        guard (200..<300).contains(http.statusCode) else {
            if http.statusCode == 401 {
                let body = String(data: data, encoding: .utf8)
                throw JMAPError.unauthorized(message: body?.isEmpty == false ? body : nil)
            }
            if http.statusCode == 429 {
                let retryAfter = RetryAfterParser.parse(http.value(forHTTPHeaderField: "Retry-After"))
                throw JMAPError.rateLimited(retryAfter: retryAfter)
            }
            if http.statusCode == 413 {
                throw JMAPError.methodError(JMAPMethodError(type: .requestTooLarge, description: "HTTP 413 Payload Too Large"))
            }
            let body = String(data: data, encoding: .utf8)
            throw JMAPError.httpStatus(code: http.statusCode, body: body?.isEmpty == false ? body : nil)
        }
        return http
    }

    private func decodeUploadResponse(_ data: Data) throws -> BlobUploadResponse {
        do {
            return try JMAPCoding.makeDecoder().decode(BlobUploadResponse.self, from: data)
        } catch {
            throw JMAPError.codingError("Failed to decode BlobUploadResponse: \(error)")
        }
    }
}
