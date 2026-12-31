import Foundation

// Controlled monitor snapshots for the unmodified production NetworkObserver.
public struct NWInterface: Equatable {
    public enum InterfaceType { case wiredEthernet, wifi, cellular, other }
    public let type: InterfaceType
    public let index: Int
}
public struct NWPath: Equatable {
    public enum Status { case satisfied, unsatisfied }
    public let status: Status
    public let interface: NWInterface.InterfaceType
    public let route: Int
    public let supportsIPv4: Bool
    public let supportsIPv6: Bool
    public let availableInterfaces: [NWInterface]
    public let gateways: [Int]
    public let revision: Int
    public init(_ status: Status, _ interface: NWInterface.InterfaceType, route: Int, ipv4: Bool = true, ipv6: Bool = true,
                revision: Int = 0, index: Int = 1, gateways: [Int]? = nil) {
        self.status = status; self.interface = interface; self.route = route
        self.supportsIPv4 = ipv4; self.supportsIPv6 = ipv6
        self.availableInterfaces = [NWInterface(type: interface, index: index)]
        self.gateways = gateways ?? [route]
        self.revision = revision
    }
    public func usesInterfaceType(_ type: NWInterface.InterfaceType) -> Bool { interface == type }
}
public final class NWPathMonitor {
    private static let lock = NSLock()
    private static var currentMonitor: NWPathMonitor?
    private static var startCount = 0
    public static var current: NWPathMonitor? {
        lock.lock(); defer { lock.unlock() }; return currentMonitor
    }
    public static var starts: Int {
        lock.lock(); defer { lock.unlock() }; return startCount
    }
    public var pathUpdateHandler: ((NWPath) -> Void)?
    private var queue: DispatchQueue?
    public init() {}
    public func start(queue: DispatchQueue) {
        self.queue = queue
        Self.lock.lock(); defer { Self.lock.unlock() }
        Self.startCount += 1
        Self.currentMonitor = self
    }
    public func emit(_ path: NWPath) { queue!.async { self.pathUpdateHandler?(path) } }

    // Keep the restoration ahead of the timer in the serial queue, but
    // deliver it after the grace period. This models a busy observer.
    public func emit(_ path: NWPath, thenAfterBlocking delay: TimeInterval, restore: NWPath) {
        queue!.async {
            self.pathUpdateHandler?(path)
            Thread.sleep(forTimeInterval: delay)
            self.pathUpdateHandler?(restore)
        }
    }
}
