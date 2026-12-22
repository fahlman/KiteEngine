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

/// A result as a coordinator returns it, for the scheduler's tests. Their hosts'
/// delays don't read the configuration a check read, so any one does.
func checked(_ ending: PassResult.Ending, _ status: UpdateStatus = UpdateStatus()) -> CheckScheduler.Outcome {
    .checked(PassResult(ending, status: status, configuration: Configuration()))
}

extension SharedStore {
    /// A store in a new folder of its own. The test removes it when it ends.
    static func temporary() throws -> Self {
        try Self(directory: .temporaryDirectory.appending(path: UUID().uuidString))
    }
    func remove() { try? FileManager.default.removeItem(at: directory) }
}
