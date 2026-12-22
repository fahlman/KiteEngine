import Foundation

public struct HTTPResponse: Sendable {
    public var data: Data
    public var status: Int
    public var retryAfter: String?
    public init(data: Data, status: Int = 200, retryAfter: String? = nil) {
        self.data = data; self.status = status; self.retryAfter = retryAfter
    }
}

/// Sends the engine's web requests. `SystemHTTPTransport` does it unless the host
/// gives `UpdateCoordinator.Dependencies` another, as the tests do.
public protocol HTTPTransport: Sendable {
    /// Sends one request, once, and returns the answer whatever its status: the
    /// engine reads error statuses and `Retry-After` itself. Return a redirect as it
    /// is, and never follow it, because the request can carry the API token.
    /// - Parameter limit: the most bytes a good answer may have.
    /// - Throws: `URLError` if the connection fails, since the engine tries again
    ///   only after some of its codes, or `DDNSError.invalidResponse` if a good
    ///   answer is longer than `limit`.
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

/// What must still hold before each request: time is left, and `validate` passes.
struct PassContext: Sendable {
    let deadline: ContinuousClock.Instant
    let validate: @Sendable () async throws -> Void
    func check() async throws {
        try Task.checkCancellation()
        guard ContinuousClock.now < deadline else { throw DDNSError.timeout }
        try await validate()
    }
    /// The pause before trying again, a little over a second and then twice that.
    /// Whoever sends the next request checks the context again first.
    func wait(beforeRetry retry: Int) async throws {
        try await check()
        let delay = pow(2, Double(retry - 1)) + Double.random(in: 0...0.4)
        guard ContinuousClock.now.advanced(by: .seconds(delay)) < deadline else { throw DDNSError.timeout }
        try await Task.sleep(for: .seconds(delay), tolerance: .milliseconds(100))
    }
}

extension HTTPTransport {
    /// Sends a pass's request and returns the answer, if it's a good one. It checks
    /// the context before each try, and tries again after a failure that may pass.
    /// - Parameters:
    ///   - retries: how many more times to try. A write must say 0: one that failed
    ///     may still have reached the server.
    ///   - validate: what else the answer must pass, before the rules for any service.
    func send(_ request: URLRequest, limit: Int, retries: Int, context: PassContext,
              validate: (HTTPResponse) throws -> Void = { _ in }) async throws -> HTTPResponse {
        var retry = 0
        while true {
            try await context.check()
            do {
                let response = try await send(request, limit: limit)
                try validate(response)
                try validateHTTP(response)
                return response
            } catch {
                guard retry < retries, isTransient(error) else { throw error }
                retry += 1
                try await context.wait(beforeRetry: retry)
            }
        }
    }
}

func validateHTTP(_ response: HTTPResponse) throws {
    if response.status == 429 || (response.retryAfter != nil && response.status >= 500) {
        let now = Date()
        var until = now.addingTimeInterval(300)
        if let value = response.retryAfter {
            if let seconds = Double(value), seconds.isFinite, seconds >= 0 { until = now.addingTimeInterval(seconds) }
            else if let date = try? Date.HTTPFormatStyle().parse(value) { until = max(now.addingTimeInterval(1), date) }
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

struct IPDiscovery: Sendable {
    let transport: any HTTPTransport
    func address(for type: RecordType, context: PassContext) async throws -> IPAddress {
        let endpoint = type == .A ? "https://api.ipify.org/" : "https://api6.ipify.org/"
        let response = try await transport.send(URLRequest(url: URL(string: endpoint)!), limit: 1024, retries: 2, context: context)
        guard let text = String(data: response.data, encoding: .utf8) else { throw DDNSError.invalidAddress }
        return try IPAddress(text.trimmingCharacters(in: .whitespacesAndNewlines), type: type)
    }
}
