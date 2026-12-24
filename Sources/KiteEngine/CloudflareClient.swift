import Foundation

struct CloudflareRecord: Codable, Sendable {
    var id: String
    var name: String
    var type: String
    var content: String
}

// JSON exists only at this external API boundary. Nothing encoded here is persisted.
public struct CloudflareClient: Sendable {
    private let transport: any HTTPTransport
    private let token: String
    public init(token: String, transport: any HTTPTransport = SystemHTTPTransport()) {
        self.token = token; self.transport = transport
    }
    private struct Envelope<T: Decodable>: Decodable {
        var success: Bool
        var result: T?
        var result_info: PageInfo?
    }
    private struct PageInfo: Decodable { var page: Int; var total_pages: Int; var count: Int; var total_count: Int }
    private struct ContentPatch: Encodable { var content: String }

    func uniqueRecord(_ config: RecordConfiguration, context: PassContext) async throws -> CloudflareRecord {
        var match: CloudflareRecord?
        var page = 1
        var expectedPages: Int?
        var expectedTotal: Int?
        var seen = 0
        repeat {
            let envelope: Envelope<[CloudflareRecord]> = try await request(
                path: "zones/\(config.zoneID)/dns_records", query: [
                    URLQueryItem(name: "name", value: config.name), URLQueryItem(name: "type", value: config.type.rawValue),
                    URLQueryItem(name: "page", value: String(page)), URLQueryItem(name: "per_page", value: "100")], context: context)
            guard let records = envelope.result, let info = envelope.result_info,
                  info.page == page, (0...100).contains(info.total_pages), info.count == records.count,
                  info.total_count >= 0, expectedPages == nil || expectedPages == info.total_pages,
                  expectedTotal == nil || expectedTotal == info.total_count else { throw DDNSError.invalidResponse }
            if info.total_count == 0 {
                guard page == 1, records.isEmpty, info.total_pages <= 1 else { throw DDNSError.invalidResponse }
                throw DDNSError.recordMissing
            }
            guard info.total_pages > 0 else { throw DDNSError.invalidResponse }
            expectedPages = info.total_pages; expectedTotal = info.total_count
            for record in records {
                try validateIdentity(record, config: config)
                guard match == nil else { throw DDNSError.tooManyRecords }
                match = record; seen += 1
            }
            page += 1
        } while page <= (expectedPages ?? 0)
        guard seen == expectedTotal else { throw DDNSError.invalidResponse }
        guard let match else { throw DDNSError.recordMissing }
        return match
    }

    /// Reads a record as an update does, without changing it. Reading each saved
    /// record is how a host tests its token. It works with user and account API
    /// tokens alike; Cloudflare's own verify endpoints each answer for only one
    /// kind, and the account one needs an account ID (fahlman/Kite#9). It doesn't
    /// show whether the token may edit the record.
    /// - Throws: `DDNSError.authentication` if Cloudflare rejects the token or its
    ///   access to the record's zone.
    public func checkRecordAccess(_ config: RecordConfiguration, context: PassContext) async throws {
        _ = try await uniqueRecord(config, context: context)
    }

    /// Not public: only a coordinator's pass writes DNS, so no host can skip its
    /// lock, its ownership and network checks, or a server's limit.
    func update(_ config: RecordConfiguration, address: IPAddress, dryRun: Bool,
                context: PassContext) async throws -> RecordOutcome {
        let record = try await uniqueRecord(config, context: context)
        if try IPAddress(record.content, type: config.type, requirePublic: false) == address {
            return RecordOutcome(id: config.id, result: .unchanged, address: address.text)
        }
        if dryRun { return RecordOutcome(id: config.id, result: .preview, address: address.text) }
        let path = "zones/\(config.zoneID)/dns_records/\(record.id)"
        for attempt in 0...2 {
            try await context.check()
            do {
                let envelope: Envelope<CloudflareRecord> = try await request(path: path, method: "PATCH",
                    body: JSONEncoder().encode(ContentPatch(content: address.text)), context: context)
                guard let updated = envelope.result else { throw DDNSError.invalidResponse }
                try validateIdentity(updated, config: config, recordID: record.id)
                guard try IPAddress(updated.content, type: config.type, requirePublic: false) == address else {
                    throw DDNSError.invalidResponse
                }
                return RecordOutcome(id: config.id, result: .updated, address: address.text)
            } catch {
                // A failed mutation may have reached Cloudflare. Read this exact ID
                // before any retry; never select a replacement record mid-pass.
                guard isTransient(error) else { throw error }
                try await context.check()
                let readback: Envelope<CloudflareRecord> = try await request(path: path, context: context)
                guard let current = readback.result else { throw DDNSError.invalidResponse }
                try validateIdentity(current, config: config, recordID: record.id)
                if try IPAddress(current.content, type: config.type, requirePublic: false) == address {
                    return RecordOutcome(id: config.id, result: .confirmedAfterReconnecting, address: address.text)
                }
                guard attempt < 2 else { throw error }
                try await context.wait(attempt: attempt)
            }
        }
        throw DDNSError.timeout
    }

    private func validateIdentity(_ record: CloudflareRecord, config: RecordConfiguration, recordID: String? = nil) throws {
        guard record.id.count == 32, record.id.allSatisfy({ $0.isHexDigit && $0.isASCII }),
              try DNSName.normalize(record.name) == config.name, record.type == config.type.rawValue,
              recordID == nil || recordID == record.id else { throw DDNSError.identityChanged }
    }
    /// Only Cloudflare's own answer says that it rejected the token, so this
    /// rule lives here and not with the answers any service can give. It answers
    /// 401 or 403, or 400 for a token it can't read, such as one cut short:
    /// "Invalid request headers" (6003) or "Authentication failed" (9106).
    private func validateToken(_ response: HTTPResponse) throws {
        struct Failure: Decodable {
            struct Problem: Decodable { var code: Int }
            var errors: [Problem]
        }
        switch response.status {
        case 401, 403: throw DDNSError.authentication
        case 400:
            let failure = try? JSONDecoder().decode(Failure.self, from: response.data)
            if failure?.errors.contains(where: { [6003, 9106].contains($0.code) }) == true { throw DDNSError.authentication }
        default: break
        }
    }
    private func request<T: Decodable>(path: String, method: String = "GET", body: Data? = nil,
                                       query: [URLQueryItem] = [], context: PassContext) async throws -> Envelope<T> {
        var url = URLComponents(string: "https://api.cloudflare.com/client/v4/\(path)")!
        if !query.isEmpty { url.queryItems = query }
        var request = URLRequest(url: url.url!); request.httpMethod = method; request.httpBody = body
        request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        for attempt in 0...(method == "GET" ? 2 : 0) {
            try await context.check()
            do {
                let response = try await transport.send(request, limit: 1_048_576)
                try validateToken(response)
                try validateHTTP(response)
                let envelope: Envelope<T>
                do { envelope = try JSONDecoder().decode(Envelope<T>.self, from: response.data) }
                catch { throw DDNSError.invalidResponse }
                guard envelope.success, envelope.result != nil else { throw DDNSError.invalidResponse }
                return envelope
            } catch {
                guard method == "GET", attempt < 2, isTransient(error) else { throw error }
                try await context.wait(attempt: attempt)
            }
        }
        throw DDNSError.timeout
    }
}
