import Foundation
import Darwin

/// Keeps settings and status as binary property lists in a folder the host
/// chooses. Reading needs no lock. Only the holder of the run lock can save,
/// through the `LockedStore` that `withLock` gives it.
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
    /// Runs `body` while holding the run lock, which keeps passes apart, even
    /// across processes. Read the settings, edit them and save them in one `body`,
    /// so no pass or other edit comes in between.
    /// - Parameters:
    ///   - limit: how long to wait for the lock while it's taken, as by a pass
    ///     that was just cancelled and is about to end.
    ///   - body: what to do with the lock held. Its argument is the only way to
    ///     save. Don't keep that argument: the lock is held for as long as it exists.
    /// - Throws: `DDNSError.busy` if the lock is still taken, `.storage` if its file
    ///   can't be opened, `CancellationError` if cancelled while waiting for it, or
    ///   what `body` throws.
    @discardableResult
    public func withLock<Value: Sendable>(waiting limit: Duration = .zero, isolation: isolated (any Actor)? = #isolation,
                                _ body: (LockedStore) async throws -> Value) async throws -> Value {
        let lock = try await takeLock(by: .now.advanced(by: limit))
        defer { withExtendedLifetime(lock) {} }
        return try await body(LockedStore(store: self, lock: lock))
    }
    private func takeLock(by deadline: ContinuousClock.Instant) async throws -> RunLock {
        while true {
            do { return try RunLock(url: directory.appending(path: "Run.lock")) }
            catch DDNSError.busy where ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(100)) }
        }
    }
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
    fileprivate func write<T: Encodable>(_ value: T, _ name: String) throws {
        let encoder = PropertyListEncoder(); encoder.outputFormat = .binary
        do {
            let data = try encoder.encode(value)
            try data.write(to: directory.appending(path: name), options: [.atomic, .completeFileProtectionUnlessOpen])
        } catch { throw DDNSError.storage }
    }
}

/// A store whose run lock is held, and the only way to save in it. Saving lives
/// here rather than on `SharedStore` so that no save can land in the middle of a
/// pass: whoever has one of these has the lock.
public struct LockedStore: Sendable {
    let store: SharedStore
    let lock: RunLock

    /// Saves edited settings under a new revision, so a block or due date saved
    /// for the old ones doesn't hold back these. It reads the saved settings and
    /// status first, and changes nothing if either can't be read: a host that
    /// couldn't load them, such as a newer version's, can't replace them with its
    /// own defaults (fahlman/Kite#27).
    /// - Returns: the settings as saved.
    @discardableResult
    public func save(_ configuration: Configuration) throws -> Configuration {
        _ = try store.configuration()
        _ = try store.status()
        var edited = try configuration.validated()
        edited.revision = UUID()
        try store.write(edited, "Configuration.plist")
        return edited
    }
    /// Not public: a status says what a pass did, so only the engine writes one.
    func save(_ status: UpdateStatus) throws { try store.write(status, "Status.plist") }
}

// A fresh file descriptor per acquisition is essential: flock ownership is tied to
// the open file description, not a Swift actor or a stored process identifier.
final class RunLock: Sendable {
    private let descriptor: Int32
    init(url: URL) throws {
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
