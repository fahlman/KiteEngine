import Foundation

public enum RecordType: String, Codable, CaseIterable, Sendable { case A, AAAA }

public struct RecordConfiguration: Codable, Identifiable, Equatable, Sendable {
    public var id = UUID()
    /// Cloudflare's ID for the record's zone: 32 hexadecimal digits.
    public var zoneID = ""
    /// The record's full name, such as `home.example.com`. The record must exist
    /// already, because the engine creates none.
    public var name = ""
    public var type: RecordType = .A
    /// Whether checks look at this record. A token test reads it either way.
    public var enabled = true
    public init() {}

    /// This record as it would be saved, with its name normalized, or the reason
    /// it can't be. Saving does this itself; call it to show a problem sooner.
    public func validated() throws -> Self {
        var result = self
        result.zoneID = zoneID.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard result.zoneID.count == 32, result.zoneID.allSatisfy({ $0.isHexDigit && $0.isASCII }) else {
            throw DDNSError.invalidConfiguration(.zoneID)
        }
        result.name = try DNSName.normalize(name)
        return result
    }
}

public enum DNSName {
    /// A full host name in the form the engine saves and compares: lowercase, with
    /// IDNA applied and no final dot.
    public static func normalize(_ input: String) throws -> String {
        var name = input.trimmingCharacters(in: .whitespacesAndNewlines)
        if name.hasSuffix(".") { name.removeLast() }
        // Foundation applies IDNA to the host; reject URL syntax before parsing.
        guard !name.isEmpty, !name.contains(where: { "/:@?#%\\".contains($0) || $0.isWhitespace }),
              let url = URL(string: "https://" + name),
              let host = URLComponents(url: url, resolvingAgainstBaseURL: false)?.encodedHost,
              !host.isEmpty else { throw DDNSError.invalidConfiguration(.dnsName) }
        let normalized = host.lowercased()
        let labels = normalized.split(separator: ".", omittingEmptySubsequences: false)
        guard normalized.utf8.count <= 253, labels.count >= 2,
              labels.allSatisfy({ label in
                  (1...63).contains(label.utf8.count) && label.first != "-" && label.last != "-"
                  && label.allSatisfy({ $0.isASCII && ($0.isLetter || $0.isNumber || $0 == "-" || $0 == "_") })
              }) else { throw DDNSError.invalidConfiguration(.fullDNSName) }
        return normalized
    }
}

/// The network that `NetworkPolicy.designated` allows. The interface and its
/// router's hardware address tell networks apart without the Wi-Fi name, which
/// macOS reveals only to a process with Location access; a background helper
/// can't get that permission, so a match must not depend on it.
public struct NetworkBinding: Codable, Equatable, Sendable {
    public enum Kind: String, Codable, Sendable { case wifi, ethernet }
    public var kind: Kind
    public var interface: String
    public var routerHardwareAddress: String
    public init(kind: Kind, interface: String, routerHardwareAddress: String) {
        self.kind = kind; self.interface = interface; self.routerHardwareAddress = routerHardwareAddress
    }
}

public enum NetworkPolicy: Codable, Equatable, Sendable {
    /// Checks run on any connection.
    case followCurrent
    /// Checks run only on this network. `NetworkObserver.currentBinding()` gives
    /// the one the Mac is on.
    case designated(NetworkBinding)

    /// Refuses every network but the designated one. `current` is read only when
    /// there's one to compare it with.
    func check(_ current: @autoclosure () throws -> NetworkBinding) throws {
        guard case .designated(let saved) = self else { return }
        guard try current() == saved else { throw DDNSError.paused(.awayFromDesignatedNetwork) }
    }
}

public struct Configuration: Codable, Equatable, Sendable {
    /// The longest update interval, in seconds, and so the longest wait.
    static let longestInterval: TimeInterval = 86_400
    public var schemaVersion = 1
    /// Names these settings as they were saved. Each save gives them a new one.
    public internal(set) var revision = UUID()
    /// How long after a check the next one is due, from a minute to a day.
    public var updateIntervalSeconds = 300
    /// Whether a coordinator with the `helper` role may check. The `app` role
    /// ignores it.
    public var backgroundUpdatesRequested = false
    public var networkPolicy: NetworkPolicy = .followCurrent
    /// Whether checks only report what they would change, as `.preview`.
    public var dryRun = false
    /// At most 100, and no record twice.
    public var records: [RecordConfiguration] = []
    public init() {}

    /// These settings as they would be saved, or the reason they can't be. Saving
    /// does this itself; call it to show a problem sooner.
    public func validated() throws -> Self {
        guard schemaVersion == 1 else { throw DDNSError.unsupportedSchema }
        guard (60...Int(Self.longestInterval)).contains(updateIntervalSeconds), records.count <= 100 else {
            throw DDNSError.invalidConfiguration(.limits)
        }
        var result = self
        result.records = try records.map { try $0.validated() }
        let keys = result.records.map { "\($0.zoneID)/\($0.name)/\($0.type.rawValue)" }
        guard Set(keys).count == keys.count, Set(records.map(\.id)).count == records.count else {
            throw DDNSError.invalidConfiguration(.duplicateRecord)
        }
        if case .designated(let binding) = networkPolicy {
            guard !binding.interface.isEmpty, !binding.routerHardwareAddress.isEmpty else {
                throw DDNSError.invalidConfiguration(.noNetworkChosen)
            }
        }
        return result
    }
}

// The engine saves and returns these typed reasons, never sentences. Its host
// turns them into words in the user's language; Kite does so from its String
// Catalog, and Kite's background helper has no text at all.

public enum DDNSError: Error, Codable, Equatable, Sendable {
    case invalidConfiguration(ConfigurationProblem)
    /// A newer version saved the settings or the status, so this one leaves them alone.
    case unsupportedSchema
    /// The store's folder, or a file in it, couldn't be read or written, or the
    /// settings file is damaged.
    case storage
    /// A check, a token test or a save holds the run lock.
    case busy
    /// The host's `token` closure throws these two: no token is saved, or the
    /// Keychain couldn't be read and gave this status.
    case missingToken, keychain(Int32)
    case invalidAddress, invalidResponse, tooManyRecords, recordMissing
    /// Cloudflare answered with a record other than the configured one.
    case identityChanged
    /// Cloudflare refused the token, or its access to the record's zone.
    case authentication
    case http(Int)
    /// The server limits requests until this time.
    case rateLimited(Date)
    /// The network, or which process owns the checks, changed during a pass.
    case networkChanged
    case paused(PauseReason), timeout
    /// For a host whose helper doesn't answer. The engine never throws it.
    case helperUnavailable
    /// The check was cancelled; a change already sent may still have completed.
    case cancelled
    /// A secure connection could not be completed.
    case connection
    /// Any other failure. Its details are never saved or shown.
    case unexpected

    /// The reason to save or show for any error. Never keeps HTTP bodies,
    /// arbitrary NSError text or Keychain data.
    public init(_ error: any Error) {
        switch error {
        case let error as DDNSError: self = error
        case is CancellationError: self = .cancelled
        case is URLError: self = .connection
        default: self = .unexpected
        }
    }
}

/// Why settings can't be saved or used.
public enum ConfigurationProblem: String, Codable, Sendable {
    case zoneID, dnsName, fullDNSName, limits, duplicateRecord, noNetworkChosen
    /// For a host that checks a token's form before it saves it. The engine never uses it.
    case tokenFormat
}

/// Why updates are paused on the current connection.
public enum PauseReason: String, Codable, Sendable {
    case sleeping, offline, awayFromDesignatedNetwork, unidentifiableConnection
    case noIPv4Router, splitConnection, ambiguousConnection, unidentifiedRouter
}
