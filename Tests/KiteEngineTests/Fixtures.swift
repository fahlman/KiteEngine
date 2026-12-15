import Foundation
import KiteEngine

// Records and Cloudflare API replies shared by the test suites.

func record(name: String = "home.example.com") -> RecordConfiguration {
    var record = RecordConfiguration(); record.zoneID = String(repeating: "a", count: 32); record.name = name
    return record
}
func wireRecord(_ content: String, name: String = "home.example.com", id: String = String(repeating: "b", count: 32)) -> String {
    "{\"id\":\"\(id)\",\"name\":\"\(name)\",\"type\":\"A\",\"content\":\"\(content)\",\"ttl\":300,\"proxied\":true,\"comment\":\"keep\",\"tags\":[\"owner:test\"]}"
}
func list(content: String, name: String = "home.example.com", id: String = String(repeating: "b", count: 32),
          page: Int = 1, pages: Int = 1, total: Int = 1) -> HTTPResponse {
    HTTPResponse(data: Data("{\"success\":true,\"result\":[\(wireRecord(content, name: name, id: id))],\"result_info\":{\"page\":\(page),\"total_pages\":\(pages),\"count\":1,\"total_count\":\(total)}}".utf8))
}
func emptyList() -> HTTPResponse {
    HTTPResponse(data: Data("{\"success\":true,\"result\":[],\"result_info\":{\"page\":1,\"total_pages\":0,\"count\":0,\"total_count\":0}}".utf8))
}
func single(content: String, name: String = "home.example.com", id: String = String(repeating: "b", count: 32)) -> HTTPResponse {
    HTTPResponse(data: Data("{\"success\":true,\"result\":\(wireRecord(content, name: name, id: id))}".utf8))
}

// Shared by the coordinator's tests and `PassResultTests` in `CoreTests.swift`.
extension PassResult {
    enum Kind: Equatable { case completed, skipped, coolingDown, rateLimited, interrupted }
    /// The result without its status, for comparing.
    var kind: Kind {
        switch self {
        case .completed: .completed
        case .skipped: .skipped
        case .coolingDown: .coolingDown
        case .rateLimited: .rateLimited
        case .interrupted: .interrupted
        }
    }
}
