import Foundation
import Network

public struct IPAddress: Equatable, Sendable {
    public let type: RecordType
    public let bytes: Data
    public let text: String

    public init(_ text: String, type: RecordType, requirePublic: Bool = true) throws {
        self.type = type
        guard !text.contains("%") else { throw DDNSError.invalidAddress }
        switch type {
        case .A:
            guard let address = IPv4Address(text) else { throw DDNSError.invalidAddress }
            bytes = address.rawValue; self.text = address.debugDescription
        case .AAAA:
            guard let address = IPv6Address(text) else { throw DDNSError.invalidAddress }
            bytes = address.rawValue; self.text = address.debugDescription
        }
        if requirePublic && !isPublic { throw DDNSError.invalidAddress }
    }
    public static func == (lhs: Self, rhs: Self) -> Bool { lhs.type == rhs.type && lhs.bytes == rhs.bytes }
    private var isPublic: Bool {
        let b = Array(bytes)
        if type == .A {
            if b[0] == 0 || b[0] == 10 || b[0] == 127 || b[0] >= 224 { return false }
            if b[0] == 100 && (64...127).contains(b[1]) { return false }
            if b[0] == 169 && b[1] == 254 { return false }
            if b[0] == 172 && (16...31).contains(b[1]) { return false }
            if b[0] == 192 && (b[1] == 168 || (b[1] == 0 && b[2] == 2) || (b[1] == 88 && b[2] == 99)) { return false }
            if b[0] == 192 && b[1] == 0 && b[2] == 0 && b[3] != 9 && b[3] != 10 { return false }
            if b[0] == 198 && (b[1] == 18 || b[1] == 19 || (b[1] == 51 && b[2] == 100)) { return false }
            return !(b[0] == 203 && b[1] == 0 && b[2] == 113)
        }
        guard b[0] & 0xe0 == 0x20 else { return false }
        if b[0] == 0x20 && b[1] == 0x01 {
            if b[2] < 2 || (b[2] == 0x0d && b[3] == 0xb8) { return false }
        }
        if b[0] == 0x20 && b[1] == 0x02 { return false }
        if b[0] == 0x3f && b[1] == 0xff && b[2] < 0x10 { return false }
        return true
    }
}
