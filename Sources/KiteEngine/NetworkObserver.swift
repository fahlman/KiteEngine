import Foundation
import Network
import SystemConfiguration
import Darwin

public actor NetworkObserver: NetworkEligibility {
    /// Names the monitor's queue and the dynamic-store session, for debugging only.
    private static let label = "KiteEngine.NetworkObserver"
    private let monitor = NWPathMonitor()
    private var path: NWPath?
    private var generation = UUID()
    private var sleeping = false
    private var onChange: (@Sendable () async -> Void)?
    private var pathUpdates: Task<Void, Never>?

    public init() {}
    deinit { monitor.cancel(); pathUpdates?.cancel() }

    /// Starts watching the network. It returns before the first network path
    /// arrives; that path arrives as the first change.
    ///
    /// `onChange` runs after each network change and after `setSleeping(_:)`. While
    /// it runs for a network change, the observer takes in no newer one, so a check
    /// run inside it could still write the previous connection's address. Have it
    /// stop the running pass and schedule a check to run later, outside it. Pass
    /// `freshContext: true` until a check on the new network finishes. The
    /// observer keeps `onChange`, so capture your objects weakly.
    public func start(onChange: @escaping @Sendable () async -> Void) {
        self.onChange = onChange
        // A task per update could reach this actor out of order and leave a stale
        // path. The monitor's handler runs on one serial queue, so the stream keeps
        // the monitor's order and one task applies the paths in turn. Only the
        // newest path still waiting matters, so older waiting ones are dropped.
        let (paths, continuation) = AsyncStream.makeStream(of: NWPath.self, bufferingPolicy: .bufferingNewest(1))
        monitor.pathUpdateHandler = { continuation.yield($0) }
        pathUpdates = Task { [weak self] in
            for await path in paths { await self?.changed(path) }
        }
        monitor.start(queue: DispatchQueue(label: Self.label))
    }
    private func changed(_ path: NWPath) async {
        self.path = path; generation = UUID()
        await onChange?()
    }
    /// Call it with true when the Mac is about to sleep, and with false once it
    /// wakes. Either one stops the running pass, and checks in between send nothing.
    /// Make the calls in order: if the one for waking came first, checks would send
    /// nothing until the Mac had slept and woken again. A task for each call doesn't
    /// keep their order.
    public func setSleeping(_ value: Bool) async {
        sleeping = value; generation = UUID()
        await onChange?()
    }
    public func context(policy: NetworkPolicy, types: Set<RecordType>) throws -> UUID {
        try checkEligibility(policy: policy, types: types)
        return generation
    }
    public func validate(_ expected: UUID, policy: NetworkPolicy, types: Set<RecordType>) throws {
        guard generation == expected else { throw DDNSError.networkChanged }
        try checkEligibility(policy: policy, types: types)
    }
    private func checkEligibility(policy: NetworkPolicy, types: Set<RecordType>) throws {
        guard !sleeping else { throw DDNSError.paused(.sleeping) }
        guard path?.status == .satisfied else { throw DDNSError.paused(.offline) }
        try policy.check(currentBinding(types: types))
    }
    /// The network the Mac is on now, to save as `NetworkPolicy.designated`. Call it
    /// once `onChange` has reported the first path: before that, no network is known.
    ///
    /// macOS 27 hides the router's hardware address from a process without the
    /// `com.apple.developer.networking.topology-observation` entitlement. There this
    /// throws `.paused(.unidentifiedRouter)`, and a designated network never matches.
    /// - Parameter types: the kinds of records to update. With AAAA, IPv6 has to use
    ///   the same connection as IPv4.
    /// - Throws: `DDNSError.paused` with the reason if this network can't be told
    ///   from others, as when it has no IPv4 router, or isn't known yet.
    public func currentBinding(types: Set<RecordType> = [.A, .AAAA]) throws -> NetworkBinding {
        guard let path, path.status == .satisfied, !path.usesInterfaceType(.other),
              let store = SCDynamicStoreCreate(nil, Self.label as CFString, nil, nil) else {
            throw DDNSError.paused(.unidentifiableConnection)
        }
        func global(_ family: String) -> [String: Any] {
            SCDynamicStoreCopyValue(store, "State:/Network/Global/\(family)" as CFString) as? [String: Any] ?? [:]
        }
        let v4 = global("IPv4"), v6 = global("IPv6")
        guard let interface = v4[kSCDynamicStorePropNetPrimaryInterface as String] as? String,
              let gateway = v4[kSCPropNetIPv4Router as String] as? String else {
            throw DDNSError.paused(.noIPv4Router)
        }
        if types.contains(.AAAA), path.supportsIPv6 {
            guard (v6[kSCDynamicStorePropNetPrimaryInterface as String] as? String) == interface else {
                throw DDNSError.paused(.splitConnection)
            }
        }
        // macOS can list one interface more than once.
        guard let active = path.availableInterfaces.first(where: { $0.name == interface }),
              active.type == .wifi || active.type == .wiredEthernet else {
            throw DDNSError.paused(.ambiguousConnection)
        }
        guard let hardware = RouterIdentity.hardwareAddress(gateway: gateway, interfaceIndex: active.index) else {
            throw DDNSError.paused(.unidentifiedRouter)
        }
        return NetworkBinding(kind: active.type == .wifi ? .wifi : .ethernet, interface: interface, routerHardwareAddress: hardware)
    }
}

// Public BSD routing-table API. A router's link-layer address survives changing
// public IPs. Missing neighbor data fails closed; an interface name or private
// gateway address alone cannot distinguish two unrelated networks.
enum RouterIdentity {
    /// What macOS shows instead of another device's hardware address when it hides
    /// one. It's the same for every router, so it identifies none.
    private static let hidden: [UInt8] = [2, 0, 0, 0, 0, 0]

    static func hardwareAddress(gateway: String, interfaceIndex: Int) -> String? {
        guard let ip = IPv4Address(gateway) else { return nil }
        var mib: [Int32] = [CTL_NET, PF_ROUTE, 0, AF_INET, NET_RT_FLAGS, RTF_LLINFO]
        var length = 0
        guard sysctl(&mib, UInt32(mib.count), nil, &length, nil, 0) == 0, length > 0, length < 4_194_304 else { return nil }
        var data = Data(count: length)
        let result = data.withUnsafeMutableBytes { sysctl(&mib, UInt32(mib.count), $0.baseAddress, &length, nil, 0) }
        guard result == 0 else { return nil }
        return hardwareAddress(in: data.prefix(length), gateway: ip, interfaceIndex: interfaceIndex)
    }

    /// Finds the gateway's link-layer address on the given interface in a dump of
    /// neighbor entries (`NET_RT_FLAGS` with `RTF_LLINFO`). Malformed data gives nil.
    static func hardwareAddress(in table: Data, gateway ip: IPv4Address, interfaceIndex: Int) -> String? {
        table.withUnsafeBytes { bytes -> String? in
            let length = bytes.count
            var offset = 0
            while offset + MemoryLayout<rt_msghdr>.size <= length {
                let header = bytes.loadUnaligned(fromByteOffset: offset, as: rt_msghdr.self)
                let end = offset + Int(header.rtm_msglen)
                guard end > offset, end <= length else { return nil }
                var cursor = offset + MemoryLayout<rt_msghdr>.size
                var destination: Data?
                var hardware: String?
                for index in 0..<Int(RTAX_MAX) where header.rtm_addrs & (1 << index) != 0 {
                    guard cursor + 2 <= end else { return nil }
                    let size = Int(bytes[cursor]); let family = Int32(bytes[cursor + 1])
                    guard size >= 2, cursor + size <= end else { return nil }
                    if index == Int(RTAX_DST), family == AF_INET, size >= MemoryLayout<sockaddr_in>.size {
                        destination = Data(bytes[(cursor + 4)..<(cursor + 8)])
                    }
                    if index == Int(RTAX_GATEWAY), family == AF_LINK, size >= 8 {
                        let nameLength = Int(bytes[cursor + 5]); let addressLength = Int(bytes[cursor + 6])
                        let begin = cursor + 8 + nameLength
                        if addressLength == 6, begin + addressLength <= cursor + size {
                            let address = bytes[begin..<(begin + addressLength)]
                            if address.contains(where: { $0 != 0 }), !address.elementsEqual(hidden) { hardware = address.map { String(format: "%02x", $0) }.joined(separator: ":") }
                        }
                    }
                    // Darwin routing messages align sockaddrs to 32 bits, even
                    // in a 64-bit process (network_cmds/rtsol.tproj/if.c).
                    let alignment = MemoryLayout<UInt32>.size
                    cursor += (size + alignment - 1) & ~(alignment - 1)
                }
                if Int(header.rtm_index) == interfaceIndex, destination == ip.rawValue { return hardware }
                offset = end
            }
            return nil
        }
    }
}
