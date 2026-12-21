import Foundation
import Network
import Testing
import KiteEngine

/// `SystemHTTPTransport` over a real connection, to a server on this Mac.
@Suite struct SystemHTTPTransportTests {
    /// ipify's answer is limited to 1,024 bytes, and an error page from it or
    /// from a server in front of it is often longer. The status decides whether
    /// the engine retries, and `Retry-After` how long it waits.
    @Test(arguments: [429, 503]) func longErrorPageKeepsItsStatus(status: Int) async throws {
        let server = try await LoopbackServer(status: status, headers: ["Retry-After": "600"], body: 5_000)
        defer { server.stop() }
        let response = try await SystemHTTPTransport().send(URLRequest(url: server.url), limit: 1_024)
        #expect(response.status == status)
        #expect(response.retryAfter == "600")
        #expect(response.data.count == 1_024)
    }

    @Test func answerOverTheLimitIsRefused() async throws {
        let server = try await LoopbackServer(status: 200, body: 1_025)
        defer { server.stop() }
        await #expect(throws: DDNSError.invalidResponse) {
            try await SystemHTTPTransport().send(URLRequest(url: server.url), limit: 1_024)
        }
        let allowed = try await SystemHTTPTransport().send(URLRequest(url: server.url), limit: 1_025)
        #expect(allowed.status == 200 && allowed.data.count == 1_025)
    }

    /// A redirect could carry the token to another server.
    @Test func redirectIsNotFollowed() async throws {
        let target = try await LoopbackServer(status: 200, body: 1); defer { target.stop() }
        let server = try await LoopbackServer(status: 302, headers: ["Location": target.url.absoluteString], body: 0)
        defer { server.stop() }
        let response = try await SystemHTTPTransport().send(URLRequest(url: server.url), limit: 1_024)
        #expect(response.status == 302)
    }
}

/// Gives every connection the same answer. It listens only on this Mac's
/// loopback address, at a port the system picks.
private final class LoopbackServer: Sendable {
    let url: URL
    private let listener: NWListener

    init(status: Int, headers: [String: String] = [:], body: Int) async throws {
        let parameters = NWParameters.tcp
        parameters.requiredLocalEndpoint = .hostPort(host: .ipv4(.loopback), port: .any)
        let listener = try NWListener(using: parameters)
        var head = "HTTP/1.1 \(status) Fixture\r\nContent-Length: \(body)\r\nConnection: close\r\n"
        for (name, value) in headers { head += "\(name): \(value)\r\n" }
        let answer = Data((head + "\r\n").utf8) + Data(repeating: UInt8(ascii: "x"), count: body)
        listener.newConnectionHandler = { connection in
            connection.start(queue: .global())
            // One read holds the whole request: it's short and has no body.
            connection.receive(minimumIncompleteLength: 1, maximumLength: 65_536) { _, _, _, _ in
                connection.send(content: answer, contentContext: .finalMessage, completion: .contentProcessed { _ in })
            }
        }
        let (states, continuation) = AsyncStream.makeStream(of: NWListener.State.self)
        listener.stateUpdateHandler = { continuation.yield($0) }
        listener.start(queue: .global())
        for await state in states {
            if case .failed(let error) = state { throw error }
            if case .ready = state { break }
        }
        let port = try #require(listener.port)
        url = try #require(URL(string: "http://127.0.0.1:\(port.rawValue)/"))
        self.listener = listener
    }
    func stop() { listener.cancel() }
}
