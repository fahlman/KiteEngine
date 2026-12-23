import Foundation
import Testing
import KiteEngine

/// When `NetworkObserver` lets a pass run, apart from what the Mac's own
/// connection decides.
@Suite(.timeLimit(.minutes(1))) struct NetworkObserverTests {
    /// A check before the first network path arrives, such as one after a save
    /// at launch, finds no connection.
    @Test func pausesUntilTheFirstPathArrives() async {
        let observer = NetworkObserver()
        await #expect(throws: DDNSError.paused(.offline)) {
            try await observer.context(policy: .followCurrent, types: [.A])
        }
    }

    /// On Wi-Fi or Ethernet, the connection isn't ambiguous, however often macOS
    /// lists its interface. Whether the router can be identified depends on what
    /// macOS shows this process, and without a connection there's nothing to test.
    @Test func currentInterfaceIsNotAmbiguous() async throws {
        let observer = NetworkObserver()
        let (changes, change) = AsyncStream.makeStream(of: Void.self)
        var heard = changes.makeAsyncIterator()
        await observer.start { change.yield() }
        await heard.next()
        do { _ = try await observer.currentBinding(types: [.A]) } catch {
            #expect(error as? DDNSError != .paused(.ambiguousConnection))
        }
    }

    /// With a designated network, a pass needs to know the current one. The reason
    /// it's refused depends on what macOS shows this process, so the comparison
    /// itself is tested apart, in `onlyTheDesignatedNetworkIsAllowed`.
    @Test func anotherNetworkThanTheDesignatedOneIsRefused() async {
        let observer = NetworkObserver()
        let (changes, change) = AsyncStream.makeStream(of: Void.self)
        var heard = changes.makeAsyncIterator()
        await observer.start { change.yield() }
        await heard.next()
        let elsewhere = NetworkBinding(kind: .ethernet, interface: "none0", routerHardwareAddress: "02:00:00:00:00:01")
        await #expect(throws: DDNSError.self) {
            try await observer.context(policy: .designated(elsewhere), types: [.A])
        }
    }

    /// Sleep stops the running pass and holds back new ones, and the host hears
    /// of it like a network change. Waking changes the network again, so a pass
    /// from before the sleep can't go on after it.
    @Test func sleepPausesPassesAndWakingStartsAnew() async throws {
        let observer = NetworkObserver()
        let (changes, change) = AsyncStream.makeStream(of: Void.self)
        var heard = changes.makeAsyncIterator()
        await observer.start { change.yield() }
        await heard.next()
        // Without a connection, this Mac has no pass to stop.
        let running = try? await observer.context(policy: .followCurrent, types: [.A])

        await observer.setSleeping(true)
        await heard.next()
        await #expect(throws: DDNSError.paused(.sleeping)) {
            try await observer.context(policy: .followCurrent, types: [.A])
        }
        await observer.setSleeping(false)
        await heard.next()
        if let running {
            await #expect(throws: DDNSError.networkChanged) {
                try await observer.validate(running, policy: .followCurrent, types: [.A])
            }
        }
    }
}
