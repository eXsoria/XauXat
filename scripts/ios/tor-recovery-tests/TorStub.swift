// Deterministic adapter for the pinned framework's control protocol. No Tor runtime.
import Foundation

public enum TorTestState {
    public static var commands: [String] = []
    public static var completedCommands: [String] = []
    public static var reusePortOnRepair = false
    public static var threadStarts = 0
    public static var lastArguments: [String] = []
    public static var controllers = 0
    public static var port: UInt16 = 19050
    public static var failNextCommand = false
    public static var failCommandContaining: String?
    public static var networkDisabled = false
    public static var enoughDirectory = true
    public static var dormant = false
    public static var circuitEstablished = true
    public static var establishAfterRepair = false
    public static var statusObservers: [UUID: (String, String, String, [String: String]?) -> Bool] = [:]
    public static var injectStatusBeforeReply = false
    public static var lastThread: TorThread?
    public static var lastController: TorController?
    public static var closedControllers = 0
    public static var refuseConnections = false
    public static var holdAuthentication = false
    public static var pendingAuthentication: (() -> Void)?
    public static var dropCommandContaining: String?
    // GETINFO traffic/read: Tor's running total of bytes read from the network.
    public static var bytesRead: UInt64 = 0
    public static var trafficReply: String?
    public static var failTrafficQuery = false
    // Control listeners that iOS reclaimed: a connection to them is refused.
    public static var reclaimedControlPorts: Set<UInt16> = []
    public static var controlPort: UInt16 = 19051
    public static var controlPortFile: URL?
    public static var lastAutoControlPort = false
    public static func reset() {
        reusePortOnRepair = false
        commands = []; completedCommands = []; threadStarts = 0; lastArguments = []; controllers = 0; port = 19050
        failNextCommand = false; failCommandContaining = nil; networkDisabled = false; injectStatusBeforeReply = false; lastThread = nil
        dormant = false; enoughDirectory = true
        circuitEstablished = true; establishAfterRepair = false; statusObservers = [:]
        lastController = nil; closedControllers = 0; refuseConnections = false
        holdAuthentication = false; pendingAuthentication = nil; dropCommandContaining = nil
        bytesRead = 0; trafficReply = nil; failTrafficQuery = false
        reclaimedControlPorts = []; controlPort = 19051; controlPortFile = nil; lastAutoControlPort = false
    }
    /// What the pinned Tor does on a reload that names another control port:
    /// open it, close the old listener and rewrite the port file.
    public static func moveControlListener(to port: UInt16) {
        controlPort = port
        try! "PORT=127.0.0.1:\(port)".write(to: controlPortFile!, atomically: true, encoding: .utf8)
    }
    public static func emitProgress(_ progress: Int) {
        for observer in Array(statusObservers.values) { _ = observer("STATUS_CLIENT", "NOTICE", "BOOTSTRAP", ["PROGRESS": String(progress)]) }
    }
    /// Same shape as TORController's addObserverForStatusEvents: quotes are
    /// stripped, a value containing "=" is dropped, and no arguments is nil.
    public static func emitStatus(_ type: String, _ severity: String, _ action: String, _ arguments: [String: String]) {
        var parsed: [String: String] = [:]
        for (key, value) in arguments where !key.contains("=") && !value.contains("=") {
            parsed[key] = value.replacingOccurrences(of: "\"", with: "")
        }
        for observer in Array(statusObservers.values) { _ = observer(type, severity, action, parsed.isEmpty ? nil : parsed) }
    }
    public static func emitCircuit() {
        for observer in Array(statusObservers.values) { _ = observer("STATUS_CLIENT", "NOTICE", "CIRCUIT_ESTABLISHED", [:]) }
    }
}
public final class TorConfiguration {
    public var ignoreMissingTorrc = false
    public var cookieAuthentication = false
    public var dataDirectory: URL?
    public var autoControlPort = false
    public var clientOnly = false
    public var avoidDiskWrites = false
    // Match the framework's Objective-C copy setter as well as its type.
    // Assigning an array must not silently preserve mutability in tests.
    @NSCopying public var arguments: NSMutableArray = []
    public var cookie: Data? { Data(repeating: 1, count: 32) }
    public let controlPortFile: URL? = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    public init() {}
    deinit { if let controlPortFile { try? FileManager.default.removeItem(at: controlPortFile) } }
}
public final class TorThread {
    public var isFinished = false
    public init(configuration: TorConfiguration) {
        TorTestState.lastArguments = configuration.arguments.compactMap { $0 as? String }
        TorTestState.lastAutoControlPort = configuration.autoControlPort
        TorTestState.controlPortFile = configuration.controlPortFile
        try! "PORT=127.0.0.1:19051".write(to: configuration.controlPortFile!, atomically: true, encoding: .utf8)
    }
    public func start() { TorTestState.threadStarts += 1; TorTestState.lastThread = self }
}
public final class TorController {
    public var isConnected = true
    public var xauxatLastSocketError: Int { isConnected ? 0 : 61 } // Darwin ECONNREFUSED
    public init(socketHost: String, port: UInt16) {
        TorTestState.controllers += 1
        isConnected = !TorTestState.refuseConnections && port == TorTestState.controlPort
            && !TorTestState.reclaimedControlPorts.contains(port)
        TorTestState.lastController = self
    }
    private var closed = false
    public func xauxatCloseControlSocket() {
        if !closed { TorTestState.closedControllers += 1; closed = true }
        isConnected = false
    }
    public func disconnect() { fatalError("The pinned framework disconnect() shuts down Tor; never use it for socket recovery") }
    public func addObserver(forStatusEvents observer: @escaping (String, String, String, [String: String]?) -> Bool) -> Any {
        let token = UUID()
        TorTestState.statusObservers[token] = observer
        return token
    }
    public func addObserver(forCircuitEstablished observer: @escaping (Bool) -> Void) -> Any {
        DispatchQueue.main.async { observer(!TorTestState.networkDisabled) }
        return UUID()
    }
    public func getInfoForKeys(_ keys: [String], completion: @escaping ([String]) -> Void) {
        DispatchQueue.main.async { completion(["\"127.0.0.1:\(TorTestState.port)\""]) }
    }
    public func removeObserver(_ observer: Any?) {
        if let token = observer as? UUID { TorTestState.statusObservers.removeValue(forKey: token) }
    }
    public func sendCommand(_ command: String, arguments: [String]?, data: Data?, observer: @escaping ([NSNumber], [Data], UnsafeMutablePointer<ObjCBool>) -> Bool) {
        let text = command == "AUTHENTICATE" ? command : ([command] + (arguments ?? [])).joined(separator: " ")
        TorTestState.commands.append(text)
        if command == "AUTHENTICATE", TorTestState.holdAuthentication {
            TorTestState.pendingAuthentication = {
                var stop: ObjCBool = false
                _ = observer([250], [Data("OK".utf8)], &stop)
            }
            return
        }
        if let drop = TorTestState.dropCommandContaining, text.contains(drop) {
            TorTestState.dropCommandContaining = nil
            return
        }
        let matchesFailure = TorTestState.failCommandContaining.map { text.contains($0) } ?? false
        let fail = TorTestState.failNextCommand || matchesFailure
        TorTestState.failNextCommand = false
        if matchesFailure { TorTestState.failCommandContaining = nil }
        if !fail, arguments?.contains("DisableNetwork=1") == true { TorTestState.networkDisabled = true }
        if !fail, arguments?.contains("DisableNetwork=0") == true { TorTestState.networkDisabled = false }
        if !fail, arguments?.contains("SocksPort=\"127.0.0.1:auto\"") == true {
            if !TorTestState.reusePortOnRepair { TorTestState.port += 1 }
            if TorTestState.establishAfterRepair { TorTestState.circuitEstablished = true }
        }
        DispatchQueue.main.async {
            var stop: ObjCBool = false
            if TorTestState.injectStatusBeforeReply {
                let handled = observer([650], [Data("STATUS_CLIENT NOTICE BOOTSTRAP PROGRESS=90".utf8)], &stop)
                if handled || stop.boolValue { return }
            }
            let codes: [NSNumber]
            let lines: [Data]
            if !fail, command == "GETINFO", arguments?.first == "traffic/read", TorTestState.failTrafficQuery {
                // Tor's reply for a key it does not know; it names the key.
                codes = [552]; lines = [Data("Unrecognized key \"traffic/read\"".utf8)]
            } else if !fail, command == "GETINFO", let key = arguments?.first {
                let value: String
                switch key {
                case "status/circuit-established": value = TorTestState.networkDisabled || !TorTestState.circuitEstablished ? "0" : "1"
                case "status/enough-dir-info": value = TorTestState.enoughDirectory ? "1" : "0"
                case "dormant": value = TorTestState.dormant ? "1" : "0"
                case "traffic/read": value = TorTestState.trafficReply ?? String(TorTestState.bytesRead)
                default: value = "\"127.0.0.1:\(TorTestState.port)\""
                }
                codes = [250, 250]; lines = [Data((key + "=" + value).utf8), Data("OK".utf8)]
            } else {
                codes = [NSNumber(value: fail ? 551 : 250)]
                lines = [Data((fail ? "Failure" : "OK").utf8)]
            }
            _ = observer(codes, lines, &stop)
            TorTestState.completedCommands.append(text)
        }
    }
}
