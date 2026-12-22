import Foundation
import Testing
@testable import KiteEngine

// Rules of single parts of the engine: what it refuses, what it sends again, and
// that an AAAA record is handled like an A record.

/// Which settings can be saved and used, and the reason a host gets for the rest.
@Suite struct SettingsLimitTests {
    @Test(arguments: [(59, false), (60, true), (86_400, true), (86_401, false)])
    func updateIntervalIsFromAMinuteToADay(seconds: Int, allowed: Bool) throws {
        var configuration = Configuration(); configuration.updateIntervalSeconds = seconds
        if allowed {
            #expect(try configuration.validated() == configuration)
        } else {
            #expect(throws: DDNSError.invalidConfiguration(.limits)) { try configuration.validated() }
        }
    }

    @Test func atMostAHundredRecords() throws {
        var configuration = Configuration()
        configuration.records = (1...100).map { record(name: "host\($0).example.com") }
        #expect(try configuration.validated().records.count == 100)
        configuration.records.append(record())
        #expect(throws: DDNSError.invalidConfiguration(.limits)) { try configuration.validated() }
    }

    /// Records are the same when Cloudflare would find one record for both, however
    /// their names are typed. Two with one ID would share an outcome.
    @Test func sameRecordTwiceIsRefused() throws {
        let first = record()
        var sameID = record(name: "vpn.example.com"); sameID.id = first.id
        var configuration = Configuration()
        for second in [record(name: "HOME.example.com."), sameID] {
            configuration.records = [first, second]
            #expect(throws: DDNSError.invalidConfiguration(.duplicateRecord)) { try configuration.validated() }
        }
        // A name's IPv4 and IPv6 records are two.
        var otherType = record(); otherType.type = .AAAA
        configuration.records = [first, otherType]
        #expect(try configuration.validated().records == [first, otherType])
    }

    /// The zone ID becomes part of the path of every request to Cloudflare, so
    /// only 32 plain hexadecimal digits may get through.
    @Test(arguments: ["", String(repeating: "a", count: 31), String(repeating: "a", count: 33),
                      String(repeating: "g", count: 32), String(repeating: "a", count: 29) + "/..",
                      String(repeating: "\u{FF11}", count: 32)])
    func zoneIDMustBeHexadecimal(zoneID: String) {
        var changed = record(); changed.zoneID = zoneID
        #expect(throws: DDNSError.invalidConfiguration(.zoneID)) { try changed.validated() }
    }

    @Test func typedRecordIsTidied() throws {
        var typed = record(name: " Home.Example.COM. "); typed.zoneID = " " + String(repeating: "A", count: 32) + "\n"
        var tidy = typed; tidy.zoneID = String(repeating: "a", count: 32); tidy.name = "home.example.com"
        #expect(try typed.validated() == tidy)
    }

    /// DNS allows 63 bytes in each part of a name and 253 in all.
    @Test func namesHaveDNSLimits() throws {
        let label = String(repeating: "a", count: 63)
        let longest = [label, label, label, String(repeating: "a", count: 61)].joined(separator: ".")
        #expect(longest.utf8.count == 253)
        #expect(try DNSName.normalize(longest) == longest)
        for name in [longest + "a", "a\(label).example.com", "localhost"] {
            #expect(throws: DDNSError.invalidConfiguration(.fullDNSName)) { try DNSName.normalize(name) }
        }
    }

    /// Only a typed reason is saved or shown, never a system's or server's own text.
    @Test func otherErrorsBecomeTypedReasons() {
        #expect(DDNSError(DDNSError.busy) == .busy)
        #expect(DDNSError(CancellationError()) == .cancelled)
        #expect(DDNSError(URLError(.secureConnectionFailed)) == .connection)
        #expect(DDNSError(CocoaError(.fileNoSuchFile)) == .unexpected)
    }
}

/// The addresses a DNS record may be pointed at. Both ends of each reserved range
/// are refused, and the addresses just outside it aren't. IANA lists a few small
/// blocks inside `2001::/23`, and `64:ff9b::/96`, as globally reachable. No home
/// connection gets an address in them, so the engine refuses them on purpose.
@Suite struct PublicAddressTests {
    @Test(arguments: [
        ("0.0.0.0", "0.255.255.255", nil, "1.0.0.0"),
        ("10.0.0.0", "10.255.255.255", "9.255.255.255", "11.0.0.0"),
        ("100.64.0.0", "100.127.255.255", "100.63.255.255", "100.128.0.0"),
        ("127.0.0.0", "127.255.255.255", "126.255.255.255", "128.0.0.0"),
        ("169.254.0.0", "169.254.255.255", "169.253.255.255", "169.255.0.0"),
        ("172.16.0.0", "172.31.255.255", "172.15.255.255", "172.32.0.0"),
        ("192.0.0.0", "192.0.0.8", "191.255.255.255", "192.0.0.9"),
        ("192.0.0.11", "192.0.0.255", "192.0.0.10", "192.0.1.0"),
        ("192.0.2.0", "192.0.2.255", "192.0.1.255", "192.0.3.0"),
        ("192.88.99.0", "192.88.99.255", "192.88.98.255", "192.88.100.0"),
        ("192.168.0.0", "192.168.255.255", "192.167.255.255", "192.169.0.0"),
        ("198.18.0.0", "198.19.255.255", "198.17.255.255", "198.20.0.0"),
        ("198.51.100.0", "198.51.100.255", "198.51.99.255", "198.51.101.0"),
        ("203.0.113.0", "203.0.113.255", "203.0.112.255", "203.0.114.0"),
        ("224.0.0.0", "255.255.255.255", "223.255.255.255", nil),
    ] as [(String, String, String?, String?)])
    func reservedIPv4(first: String, last: String, before: String?, after: String?) {
        expectReserved(first, last, before, after, .A)
    }

    @Test(arguments: [
        ("::", "1fff:ffff:ffff:ffff:ffff:ffff:ffff:ffff", nil, "2000::"),
        ("2001::", "2001:1ff:ffff:ffff:ffff:ffff:ffff:ffff", "2000:ffff:ffff:ffff:ffff:ffff:ffff:ffff", "2001:200::"),
        ("2001:db8::", "2001:db8:ffff:ffff:ffff:ffff:ffff:ffff", "2001:db7:ffff:ffff:ffff:ffff:ffff:ffff", "2001:db9::"),
        ("2002::", "2002:ffff:ffff:ffff:ffff:ffff:ffff:ffff", "2001:ffff:ffff:ffff:ffff:ffff:ffff:ffff", "2003::"),
        ("3fff::", "3fff:fff:ffff:ffff:ffff:ffff:ffff:ffff", "3ffe:ffff:ffff:ffff:ffff:ffff:ffff:ffff", "3fff:1000::"),
        ("4000::", "ffff:ffff:ffff:ffff:ffff:ffff:ffff:ffff", "3fff:ffff:ffff:ffff:ffff:ffff:ffff:ffff", nil),
    ] as [(String, String, String?, String?)])
    func reservedIPv6(first: String, last: String, before: String?, after: String?) {
        expectReserved(first, last, before, after, .AAAA)
    }

    private func expectReserved(_ first: String, _ last: String, _ before: String?, _ after: String?, _ type: RecordType) {
        for address in [first, last] {
            #expect(throws: DDNSError.invalidAddress, "\(address)") { try IPAddress(address, type: type) }
            // A record can hold one already, and the engine has to read it.
            #expect(throws: Never.self, "\(address)") { try IPAddress(address, type: type, requirePublic: false) }
        }
        for address in [before, after].compactMap({ $0 }) {
            #expect(throws: Never.self, "\(address)") { try IPAddress(address, type: type) }
        }
    }
}

/// An AAAA record from end to end: the other tests' records are A records.
@Suite struct IPv6RecordTests {
    @Test func recordGetsTheIPv6Address() async throws {
        let services = IPv6Services(address: "2606:4700::1111", content: "2606:4700::2222")
        let outcome = try await update(using: services)
        #expect(outcome.kind == .updated && outcome.address == "2606:4700::1111")
        let requests = await services.requests
        #expect(requests.map(\.httpMethod) == ["GET", "GET", "PATCH"])
        #expect(requests[1].url?.query()?.contains("type=AAAA") == true)
        let body = try #require(requests[2].httpBody)
        #expect(try JSONDecoder().decode([String: String].self, from: body) == ["content": "2606:4700::1111"])
    }

    /// One IPv6 address can be written in several ways. Another spelling isn't
    /// another address, so it's no reason to write.
    @Test func anotherSpellingIsNotAChange() async throws {
        let services = IPv6Services(address: "2606:4700::1111", content: "2606:4700:0:0:0:0:0:1111")
        #expect(try await update(using: services).kind == .unchanged)
        #expect(await services.requests.map(\.httpMethod) == ["GET", "GET"])
    }

    /// Finds the address and updates the record, as a pass does.
    private func update(using services: IPv6Services) async throws -> RecordOutcome {
        var configured = record(); configured.type = .AAAA
        let address = try await IPDiscovery(transport: services).address(for: .AAAA, context: PassContext())
        return try await CloudflareClient(token: "fixture", transport: services)
            .update(configured, address: address, dryRun: false, context: PassContext())
    }
}

/// Which failed requests are sent again, and how often.
@Suite struct RetryTests {
    /// Trying again helps only if the failure may pass by itself.
    @Test func onlyFailuresThatMayPassAreTriedAgain() {
        for code: URLError.Code in [.timedOut, .networkConnectionLost, .cannotConnectToHost, .dnsLookupFailed, .notConnectedToInternet] {
            #expect(isTransient(URLError(code)), "\(code)")
        }
        #expect(isTransient(DDNSError.http(500)) && isTransient(DDNSError.http(599)))
        let lasting: [any Error] = [URLError(.cancelled), URLError(.secureConnectionFailed), DDNSError.http(304), DDNSError.http(404),
                                    DDNSError.http(499), DDNSError.authentication, DDNSError.invalidResponse, CancellationError()]
        for error in lasting { #expect(!isTransient(error), "\(error)") }
    }

    /// This takes about three seconds, the engine's own waits between the tries.
    @Test func readThatKeepsFailingIsSentThreeTimes() async throws {
        let services = FailingServices()
        await #expect(throws: DDNSError.http(500)) {
            try await CloudflareClient(token: "fixture", transport: services).checkRecordAccess(record(), context: PassContext())
        }
        #expect(await services.requests == 3)
    }
}

/// ipify's IPv6 service, which reports `address`, and Cloudflare with one AAAA
/// record that holds `content`.
private actor IPv6Services: HTTPTransport {
    private(set) var requests: [URLRequest] = []
    private let address: String
    private let content: String
    init(address: String, content: String) { self.address = address; self.content = content }

    func send(_ request: URLRequest, limit: Int) -> HTTPResponse {
        requests.append(request)
        if request.url?.host() == "api6.ipify.org" { return HTTPResponse(data: Data("\(address)\n".utf8)) }
        let reply = request.httpMethod == "PATCH" ? single(content: address) : list(content: content)
        // The shared fixtures describe an A record.
        let text = String(decoding: reply.data, as: UTF8.self).replacingOccurrences(of: "\"type\":\"A\"", with: "\"type\":\"AAAA\"")
        return HTTPResponse(data: Data(text.utf8))
    }
}

/// A server that answers every request with an error.
private actor FailingServices: HTTPTransport {
    private(set) var requests = 0
    func send(_ request: URLRequest, limit: Int) -> HTTPResponse {
        requests += 1
        return HTTPResponse(data: Data(), status: 500)
    }
}
