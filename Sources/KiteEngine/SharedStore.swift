import Foundation
import Darwin

/// Keeps settings and status as binary property lists in a folder the host
/// chooses. Its `lock()` keeps passes apart, even across processes.
public struct SharedStore: Sendable {
    public let directory: URL
    public init(directory: URL) throws {
        self.directory = directory
        do {
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true,
                                                    attributes: [.posixPermissions: 0o700])
        } catch { throw DDNSError.storage }
    }
    /// The settings before any are saved. Every read gives this one value, in the
    /// app and the helper alike, so a new revision always means an edit.
    private static let unsaved: Configuration = {
        var configuration = Configuration()
        configuration.revision = UUID(uuid: (0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0))
        return configuration
    }()
    public func configuration() throws -> Configuration {
        guard let data = try read("Configuration.plist") else { return Self.unsaved }
        // A newer version's settings may not decode, so ask for their version first.
        guard try decode(SchemaVersion.self, from: data).schemaVersion == Self.unsaved.schemaVersion else {
            throw DDNSError.unsupportedSchema
        }
        return try decode(Configuration.self, from: data).validated()
    }
    public func status() throws -> UpdateStatus {
        guard let data = try read("Status.plist") else { return UpdateStatus() }
        // A newer version's file is kept and not read. One with no version in it
        // is damaged, not newer.
        let version = (try? decode(SchemaVersion.self, from: data))?.schemaVersion ?? 0
        guard version <= UpdateStatus.currentSchema else { throw DDNSError.unsupportedSchema }
        if version == UpdateStatus.currentSchema, let status = try? decode(UpdateStatus.self, from: data) { return status }
        return guardsOnly(data)
    }
    /// A file from an older version saved its summary and outcomes as English sentences,
    /// which aren't read, and a damaged one can't be read whole. A status holds no settings,
    /// so neither stops the checks; the next one replaces it. Its times are kept, because
    /// every check must honor them: a server cooldown, and the due date of the settings it
    /// last checked (Codex-F1, fahlman/Kite#5). A credential or settings block isn't kept.
    /// The reason for it is lost, so checks would stop and nothing could say why. The next
    /// due check finds the reason again, or that it's gone.
    /// If even the times can't be read, the file reads as no status.
    private func guardsOnly(_ data: Data) -> UpdateStatus {
        var status = UpdateStatus()
        guard let guards = try? decode(SchedulingGuards.self, from: data) else { return status }
        status.configurationRevision = guards.configurationRevision
        status.nextDue = guards.nextDue
        status.cooldownUntil = guards.cooldownUntil
        return status
    }
    /// The fields that every status version so far saves with the same names and types.
    private struct SchedulingGuards: Decodable {
        var configurationRevision: UUID?
        var nextDue: Date?
        var cooldownUntil: Date?
    }
    /// Saves edited settings. It reads the saved settings and status first, and
    /// changes nothing if either can't be read: a host that couldn't load them,
    /// such as a newer version's, can't replace them with its own defaults
    /// (fahlman/Kite#27). Hold `lock()` from reading the settings to saving them.
    public func save(_ configuration: Configuration) throws {
        _ = try self.configuration()
        _ = try status()
        try write(configuration.validated(), "Configuration.plist")
    }
    public func save(_ status: UpdateStatus) throws { try write(status, "Status.plist") }
    private struct SchemaVersion: Decodable { var schemaVersion: Int }
    private func read(_ name: String) throws -> Data? {
        do {
            let data = try Data(contentsOf: directory.appending(path: name))
            guard data.count <= 1_048_576 else { throw DDNSError.storage }
            return data
        } catch let error as CocoaError where error.code == .fileReadNoSuchFile { return nil }
        catch { throw DDNSError.storage }
    }
    private func decode<T: Decodable>(_ type: T.Type, from data: Data) throws -> T {
        do { return try PropertyListDecoder().decode(type, from: data) } catch { throw DDNSError.storage }
    }
    private func write<T: Encodable>(_ value: T, _ name: String) throws {
        let encoder = PropertyListEncoder(); encoder.outputFormat = .binary
        do {
            let data = try encoder.encode(value)
            // Nothing stricter: macOS can't open such a file while the screen is locked,
            // and checks go on then. Neither file holds the token.
            try data.write(to: directory.appending(path: name),
                           options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
        } catch { throw DDNSError.storage }
    }
    public func lock() throws -> RunLock { try RunLock(url: directory.appending(path: "Run.lock")) }
}

// A fresh file descriptor per acquisition is essential: flock ownership is tied to
// the open file description, not a Swift actor or a stored process identifier.
public final class RunLock: Sendable {
    private let descriptor: Int32
    public init(url: URL) throws {
        let fd = open(url.path, O_RDWR | O_CREAT | O_CLOEXEC | O_NOFOLLOW, 0o600)
        guard fd >= 0 else { throw DDNSError.storage }
        guard flock(fd, LOCK_EX | LOCK_NB) == 0 else {
            let error = errno; close(fd)
            throw error == EWOULDBLOCK ? DDNSError.busy : DDNSError.storage
        }
        descriptor = fd
    }
    deinit { flock(descriptor, LOCK_UN); close(descriptor) }
}
