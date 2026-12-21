import Foundation

public struct HTTPResponse: Sendable {
    public var data: Data
    public var status: Int
    public var retryAfter: String?
    public init(data: Data, status: Int = 200, retryAfter: String? = nil) {
        self.data = data; self.status = status; self.retryAfter = retryAfter
    }
}

public protocol HTTPTransport: Sendable {
    func send(_ request: URLRequest, limit: Int) async throws -> HTTPResponse
}

// Immutable delegate: no mutable state crosses URLSession's delegate queue.
private final class RejectRedirects: NSObject, URLSessionTaskDelegate, Sendable {
    func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                    newRequest request: URLRequest, completionHandler: @escaping @Sendable (URLRequest?) -> Void) {
        completionHandler(nil)
    }
}

public final class SystemHTTPTransport: HTTPTransport {
    private let session: URLSession
    public init() {
        let config = URLSessionConfiguration.ephemeral
        config.timeoutIntervalForRequest = 15
        config.timeoutIntervalForResource = 15
        config.urlCache = nil; config.httpCookieStorage = nil; config.urlCredentialStorage = nil
        config.requestCachePolicy = .reloadIgnoringLocalCacheData
        session = URLSession(configuration: config, delegate: RejectRedirects(), delegateQueue: nil)
    }
    deinit { session.invalidateAndCancel() }
    /// An answer longer than `limit` isn't one the engine asked for. An error's
    /// page can be longer than the answer would have been, though, and its status
    /// and `Retry-After` still count, so its body is cut off at `limit` instead.
    public func send(_ request: URLRequest, limit: Int) async throws -> HTTPResponse {
        let (bytes, response) = try await session.bytes(for: request)
        guard let response = response as? HTTPURLResponse else { throw DDNSError.invalidResponse }
        let succeeded = (200...299).contains(response.statusCode)
        guard !succeeded || response.expectedContentLength <= Int64(limit) else { throw DDNSError.invalidResponse }
        var data = Data()
        for try await byte in bytes {
            try Task.checkCancellation()
            guard data.count < limit else {
                if succeeded { throw DDNSError.invalidResponse }
                bytes.task.cancel(); break
            }
            data.append(byte)
        }
        return HTTPResponse(data: data, status: response.statusCode,
                            retryAfter: response.value(forHTTPHeaderField: "Retry-After"))
    }
}

public struct PassContext: Sendable {
    /// The longest a pass may run.
    static let timeLimit = Duration.seconds(120)
    public var deadline: ContinuousClock.Instant
    public var validate: @Sendable () async throws -> Void
    public init(validate: @escaping @Sendable () async throws -> Void = {}) {
        deadline = ContinuousClock.now.advanced(by: Self.timeLimit); self.validate = validate
    }
    public func check() async throws {
        try Task.checkCancellation()
        guard ContinuousClock.now < deadline else { throw DDNSError.timeout }
        try await validate()
    }
    func wait(attempt: Int) async throws {
        try await check()
        let delay = min(60, pow(2, Double(attempt)) + Double.random(in: 0...0.4))
        guard ContinuousClock.now.advanced(by: .seconds(delay)) < deadline else { throw DDNSError.timeout }
        try await Task.sleep(for: .seconds(delay), tolerance: .milliseconds(100))
        try await check()
    }
}

func validateHTTP(_ response: HTTPResponse) throws {
    if response.status == 429 || (response.retryAfter != nil && response.status >= 500) {
        let now = Date()
        var until = now.addingTimeInterval(300)
        if let value = response.retryAfter {
            if let seconds = Double(value), seconds.isFinite, seconds >= 0 { until = now.addingTimeInterval(seconds) }
            else {
                let formatter = DateFormatter(); formatter.locale = Locale(identifier: "en_US_POSIX")
                formatter.timeZone = TimeZone(secondsFromGMT: 0); formatter.dateFormat = "EEE, dd MMM yyyy HH:mm:ss z"
                if let date = formatter.date(from: value) { until = max(now.addingTimeInterval(1), date) }
            }
        }
        // No wait is longer than the longest update interval.
        throw DDNSError.rateLimited(min(until, now.addingTimeInterval(Configuration.longestInterval)))
    }
    guard (200...299).contains(response.status) else { throw DDNSError.http(response.status) }
}

func isTransient(_ error: any Error) -> Bool {
    // `cannotFindHost` is how URLSession reports a failed name lookup, which is
    // common for a moment after the network changes, just when a check runs.
    if let error = error as? URLError {
        return [.timedOut, .networkConnectionLost, .cannotConnectToHost, .cannotFindHost, .dnsLookupFailed,
                .notConnectedToInternet].contains(error.code)
    }
    if case .http(let code) = error as? DDNSError { return (500...599).contains(code) }
    return false
}

public struct IPDiscovery: Sendable {
    private let transport: any HTTPTransport
    public init(transport: any HTTPTransport = SystemHTTPTransport()) { self.transport = transport }
    public func address(for type: RecordType, context: PassContext) async throws -> IPAddress {
        let endpoint = type == .A ? "https://api.ipify.org/" : "https://api6.ipify.org/"
        for attempt in 0...2 {
            try await context.check()
            do {
                let response = try await transport.send(URLRequest(url: URL(string: endpoint)!), limit: 1024)
                try validateHTTP(response)
                guard let text = String(data: response.data, encoding: .utf8) else { throw DDNSError.invalidAddress }
                return try IPAddress(text.trimmingCharacters(in: .whitespacesAndNewlines), type: type)
            } catch {
                guard attempt < 2, isTransient(error) else { throw error }
                try await context.wait(attempt: attempt)
            }
        }
        throw DDNSError.timeout
    }
}
