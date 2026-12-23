import Darwin
import Foundation
import Network
import Testing
@testable import KiteEngine

/// `RouterIdentity` reads the kernel's neighbor table. These fixtures are laid out
/// as Darwin reports it: a routing message header, then each address padded to a
/// multiple of 4 bytes.
@Suite struct RouterIdentityTests {
    private let router = IPv4Address("192.168.1.1")!

    @Test func findsTheRoutersAddressOnItsInterface() {
        let table = neighbor([10, 0, 0, 5], interface: 4, hardware: [0xaa, 1, 2, 3, 4, 5])
            + neighbor([192, 168, 1, 1], interface: 7, hardware: [0xbb, 1, 2, 3, 4, 5])
            + neighbor([192, 168, 1, 1], interface: 4, hardware: [0xcc, 1, 2, 3, 4, 0x0f])
        #expect(RouterIdentity.hardwareAddress(in: table, gateway: router, interfaceIndex: 4) == "cc:01:02:03:04:0f")
        #expect(RouterIdentity.hardwareAddress(in: table, gateway: router, interfaceIndex: 9) == nil)
    }

    /// No address yet, or the one that macOS puts in every entry when it hides them.
    @Test func entryWithoutTheRealAddressIsNotAnIdentity() {
        for hardware: [UInt8] in [[], [0, 0, 0, 0, 0, 0], [2, 0, 0, 0, 0, 0]] {
            let table = neighbor([192, 168, 1, 1], interface: 4, hardware: hardware)
            #expect(RouterIdentity.hardwareAddress(in: table, gateway: router, interfaceIndex: 4) == nil)
        }
    }

    @Test func addressesAfterALinkAddressUse32BitAlignment() {
        // The 20-byte link address takes 20 bytes, not the 24 that 64-bit
        // alignment would give it, so the netmask starts right after it.
        let netmask: [UInt8] = [16, UInt8(AF_INET), 0, 0, 255, 255, 255, 0] + [UInt8](repeating: 0, count: 8)
        let table = neighbor([192, 168, 1, 1], interface: 4, hardware: [0xcc, 1, 2, 3, 4, 5], netmask: netmask)
        #expect(RouterIdentity.hardwareAddress(in: table, gateway: router, interfaceIndex: 4) == "cc:01:02:03:04:05")
    }

    @Test func truncatedTableIsRejected() {
        let table = neighbor([192, 168, 1, 1], interface: 4, hardware: [0xcc, 1, 2, 3, 4, 5])
        #expect(RouterIdentity.hardwareAddress(in: table.dropLast(4), gateway: router, interfaceIndex: 4) == nil)
    }
}

/// One neighbor entry: `destination`'s link-layer address on `interface`.
private func neighbor(_ destination: [UInt8], interface: UInt16, hardware: [UInt8], netmask: [UInt8]? = nil) -> Data {
    let inet: [UInt8] = [16, UInt8(AF_INET), 0, 0] + destination + [UInt8](repeating: 0, count: 8)
    // sockaddr_dl: length, family, interface index, type (Ethernet), name length,
    // address length, selector length, then the address; never under 20 bytes.
    var link: [UInt8] = [0, UInt8(AF_LINK), UInt8(interface & 0xff), UInt8(interface >> 8), 6, 0, UInt8(hardware.count), 0] + hardware
    link += [UInt8](repeating: 0, count: max(0, 20 - link.count))
    link[0] = UInt8(link.count)
    var addresses = [inet, link]
    var flags = RTA_DST | RTA_GATEWAY
    if let netmask { addresses.append(netmask); flags |= RTA_NETMASK }
    var body = Data()
    for address in addresses { body += address + [UInt8](repeating: 0, count: (4 - address.count % 4) % 4) }
    var header = rt_msghdr()
    header.rtm_msglen = UInt16(MemoryLayout<rt_msghdr>.size + body.count)
    header.rtm_version = UInt8(RTM_VERSION)
    header.rtm_type = UInt8(RTM_GET)
    header.rtm_index = interface
    header.rtm_addrs = flags
    return withUnsafeBytes(of: header) { Data($0) } + body
}
