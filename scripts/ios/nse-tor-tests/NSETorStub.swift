// Deterministic model of the pinned Tor.framework control channel for the
// notification extension manager. No Tor runtime and no network.
//
// Unlike tor-recovery-tests/TorStub.swift, this model keeps the framework's
// reply dispatch: every complete reply, including asynchronous 650 events, is
// offered to the registered blocks in order, command observers first. The
// framework helpers (getInfoForKeys, addObserver(forCircuitEstablished:)) are
// reproduced on top of that dispatch so their behaviour matches
// TORController.m at commit 9c5df82.
import Foundation

public enum NSETorTestState {
    private static let lock = NSRecursiveLock()
    private static func sync<T>(_ body: () -> T) -> T { lock.lock(); defer { lock.unlock() }; return body() }

    private static var _commands: [String] = []
    private static var _threadStarts = 0
    private static var _controllers = 0
    private static var _closedControllers = 0
    private static var _lastArguments: [String] = []
    private static var _lastAvoidDiskWrites: Bool?
    private static var _refuseConnections = 0
    private static var _statusBeforeInfoReply = false
    private static var _circuitEstablished = true
    private static var _cookieDelay: TimeInterval = 0
    private static var _partialCookieFirst = false
    private static var _stallNextInfo = false
    private static var _holdListenerReply = false
    private static var _heldReplies: [(UInt16) -> Void] = []
    private static var _socksPort: UInt16 = 19150
    private static var _cookie = Data()
    private static weak var _lastThread: TorThread?
    private static weak var _lastController: TorController?

    public static var commands: [String] { sync { _commands } }
    public static var threadStarts: Int { sync { _threadStarts } }
    public static var controllers: Int { sync { _controllers } }
    public static var closedControllers: Int { sync { _closedControllers } }
    public static var lastArguments: [String] { sync { _lastArguments } }
    public static var lastAvoidDiskWrites: Bool? { sync { _lastAvoidDiskWrites } }
    public static var lastThread: TorThread? { sync { _lastThread } }
    public static var lastController: TorController? { sync { _lastController } }
    public static var socksPort: UInt16 { get { sync { _socksPort } } set { sync { _socksPort = newValue } } }
    /// The next N control connections are refused, as before Tor accepts.
    public static var refuseConnections: Int { get { sync { _refuseConnections } } set { sync { _refuseConnections = newValue } } }
    /// Deliver a 650 status event just before every GETINFO reply.
    public static var statusBeforeInfoReply: Bool { get { sync { _statusBeforeInfoReply } } set { sync { _statusBeforeInfoReply = newValue } } }
    public static var circuitEstablished: Bool { get { sync { _circuitEstablished } } set { sync { _circuitEstablished = newValue } } }
    /// The runtime writes its control port first and its cookie this much later.
    public static var cookieDelay: TimeInterval { get { sync { _cookieDelay } } set { sync { _cookieDelay = newValue } } }
    /// With a delay, the cookie file first holds only half of the cookie.
    public static var partialCookieFirst: Bool { get { sync { _partialCookieFirst } } set { sync { _partialCookieFirst = newValue } } }
    /// The next GETINFO gets no reply and its controller never answers again.
    public static var stallNextInfo: Bool { get { sync { _stallNextInfo } } set { sync { _stallNextInfo = newValue } } }

    public static func reset() {
        sync {
            _commands = []; _threadStarts = 0; _controllers = 0; _holdListenerReply = false; _heldReplies = []; _closedControllers = 0
            _lastArguments = []; _lastAvoidDiskWrites = nil; _refuseConnections = 0; _statusBeforeInfoReply = false
            _circuitEstablished = true; _cookieDelay = 0; _partialCookieFirst = false; _stallNextInfo = false
            _socksPort = 19150; _cookie = Data(); _lastThread = nil; _lastController = nil
        }
    }

    /// Keep the answer to the SOCKS listener query until the test releases it.
    public static var holdListenerReply: Bool { get { sync { _holdListenerReply } } set { sync { _holdListenerReply = newValue } } }
    public static var heldReplies: Int { sync { _heldReplies.count } }
    /// Deliver the oldest held listener answer on the channel that asked for it.
    public static func releaseHeldReply(port: UInt16) {
        let reply: ((UInt16) -> Void)? = sync { _heldReplies.isEmpty ? nil : _heldReplies.removeFirst() }
        reply?(port)
    }
    static func hold(_ reply: @escaping (UInt16) -> Void) -> Bool {
        sync {
            guard _holdListenerReply else { return false }
            _heldReplies.append(reply)
            return true
        }
    }

    public static func emit(_ event: String) {
        guard let controller = lastController else { return }
        controller.deliver([650], [Data(event.utf8)])
    }

    static func record(_ command: String) { sync { _commands.append(command) } }
    static func controllerOpened(_ controller: TorController) -> Bool {
        sync {
            _controllers += 1
            _lastController = controller
            if _refuseConnections > 0 { _refuseConnections -= 1; return false }
            return true
        }
    }
    static func controllerClosed() { sync { _closedControllers += 1 } }
    static func threadCreated(_ thread: TorThread, configuration: TorConfiguration) {
        sync {
            _lastThread = thread
            _lastArguments = configuration.arguments.compactMap { $0 as? String }
            _lastAvoidDiskWrites = configuration.avoidDiskWrites
        }
    }
    static func threadStarted() -> (cookie: Data, delay: TimeInterval, partial: Bool) {
        sync {
            _threadStarts += 1
            _cookie = Data(repeating: UInt8(truncatingIfNeeded: _threadStarts), count: 32)
            return (_cookie, _cookieDelay, _partialCookieFirst)
        }
    }
    static func accepts(cookieHex: String) -> Bool {
        sync { !_cookie.isEmpty && cookieHex == _cookie.map { String(format: "%02x", $0) }.joined() }
    }
    static func takeStall() -> Bool { sync { let stall = _stallNextInfo; _stallNextInfo = false; return stall } }
}

public final class TorConfiguration {
    public var ignoreMissingTorrc = false
    public var cookieAuthentication = false
    public var dataDirectory: URL?
    public var autoControlPort = false
    public var clientOnly = false
    public var avoidDiskWrites = false
    // The framework declares this property with an Objective-C copy setter and
    // a getter that starts as an empty mutable array. An assigned array is
    // therefore immutable, and appending to it raises NSInvalidArgumentException.
    // Swift's @NSCopying does not reproduce that: it stores a mutable array.
    private var storedArguments = NSMutableArray()
    public var arguments: NSMutableArray {
        get { storedArguments }
        set { storedArguments = unsafeBitCast(newValue.copy() as AnyObject, to: NSMutableArray.self) }
    }
    public var controlPortFile: URL? { dataDirectory?.appendingPathComponent("controlport") }
    public var cookie: Data? {
        guard let url = dataDirectory?.appendingPathComponent("control_auth_cookie") else { return nil }
        return try? Data(contentsOf: url)
    }
    public init() {}
}

public final class TorThread {
    private let lock = NSLock()
    private let directory: URL?
    private var finished = false
    public var isFinished: Bool {
        get { lock.lock(); defer { lock.unlock() }; return finished }
        set { lock.lock(); finished = newValue; lock.unlock() }
    }

    public init(configuration: TorConfiguration) {
        directory = configuration.dataDirectory
        NSETorTestState.threadCreated(self, configuration: configuration)
    }

    public func start() {
        guard let directory else { return }
        let runtime = NSETorTestState.threadStarted()
        let cookieFile = directory.appendingPathComponent("control_auth_cookie")
        let portFile = directory.appendingPathComponent("controlport")
        if runtime.delay > 0 {
            if runtime.partial { try! runtime.cookie.prefix(16).write(to: cookieFile) }
            try! "PORT=127.0.0.1:19151\n".write(to: portFile, atomically: true, encoding: .utf8)
            DispatchQueue.global().asyncAfter(deadline: .now() + runtime.delay) {
                try! runtime.cookie.write(to: cookieFile)
            }
        } else {
            try! runtime.cookie.write(to: cookieFile)
            try! "PORT=127.0.0.1:19151\n".write(to: portFile, atomically: true, encoding: .utf8)
        }
    }
}

public final class TorController {
    public typealias Block = ([NSNumber], [Data], UnsafeMutablePointer<ObjCBool>) -> Bool
    private static let controlQueue = DispatchQueue(label: "nse-tor-stub.control")
    private let lock = NSLock()
    private var connected: Bool
    private var stalled = false
    // Owned by controlQueue, in the framework's order: command observers are
    // inserted at the front, event observers are appended.
    private var blocks: [(token: UUID, block: Block)] = []

    public var isConnected: Bool { lock.lock(); defer { lock.unlock() }; return connected }
    public var xauxatLastSocketError: Int { isConnected ? 0 : 61 } // Darwin ECONNREFUSED

    public init(socketHost: String, port: UInt16) {
        connected = false
        let accepted = NSETorTestState.controllerOpened(self)
        lock.lock(); connected = accepted; lock.unlock()
    }

    public func xauxatCloseControlSocket() {
        lock.lock()
        let wasConnected = connected
        connected = false
        lock.unlock()
        if wasConnected { NSETorTestState.controllerClosed() }
        Self.controlQueue.async { self.blocks.removeAll() }
    }

    public func disconnect() {
        fatalError("The pinned framework disconnect() shuts down Tor; never use it for socket recovery")
    }

    /// TORController's reader loop: offer one complete reply to each block.
    func deliver(_ codes: [NSNumber], _ lines: [Data]) {
        Self.controlQueue.async {
            guard self.isConnected else { return }
            for entry in self.blocks {
                var stop: ObjCBool = false
                let handled = entry.block(codes, lines, &stop)
                if stop.boolValue { self.blocks.removeAll { $0.token == entry.token } }
                if handled { break }
            }
        }
    }

    public func addObserver(_ block: @escaping Block) -> Any {
        let token = UUID()
        Self.controlQueue.async { self.blocks.append((token, block)) }
        return token
    }

    public func removeObserver(_ observer: Any?) {
        guard let token = observer as? UUID else { return }
        Self.controlQueue.async { self.blocks.removeAll { $0.token == token } }
    }

    public func addObserver(forStatusEvents observer: @escaping (String, String, String, [String: String]?) -> Bool) -> Any {
        addObserver { codes, lines, _ in
            guard codes.first?.intValue == 650, let line = lines.first.flatMap({ String(data: $0, encoding: .utf8) }),
                  line.hasPrefix("STATUS_") else { return false }
            let parts = line.split(separator: " ").map(String.init)
            guard parts.count >= 3 else { return false }
            var arguments: [String: String]?
            if parts.count > 3 {
                arguments = [:]
                for pair in parts.dropFirst(3) {
                    let keyValue = pair.split(separator: "=", maxSplits: 1).map(String.init)
                    if keyValue.count == 2 { arguments?[keyValue[0]] = keyValue[1] }
                }
            }
            return observer(parts[0], parts[1], parts[2], arguments)
        }
    }

    public func sendCommand(_ command: String, arguments: [String]?, data: Data?, observer: @escaping Block) {
        let text = command == "AUTHENTICATE" ? command : ([command] + (arguments ?? [])).joined(separator: " ")
        Self.controlQueue.async {
            guard self.isConnected else { return }
            NSETorTestState.record(text)
            self.blocks.insert((UUID(), observer), at: 0)
            if self.stalled { return }
            switch command {
            case "AUTHENTICATE":
                if NSETorTestState.accepts(cookieHex: arguments?.first ?? "") {
                    self.deliver([250], [Data("OK".utf8)])
                } else {
                    self.deliver([515], [Data("Authentication failed: Authentication cookie did not match expected value.".utf8)])
                }
            case "GETINFO":
                if NSETorTestState.takeStall() { self.stalled = true; return }
                guard let key = arguments?.first else { return }
                if NSETorTestState.statusBeforeInfoReply {
                    self.deliver([650], [Data("STATUS_CLIENT NOTICE BOOTSTRAP PROGRESS=90 TAG=ap_handshake SUMMARY=x".utf8)])
                }
                let value: String
                switch key {
                case "status/circuit-established": value = NSETorTestState.circuitEstablished ? "1" : "0"
                case "net/listeners/socks":
                    let held = NSETorTestState.hold { port in
                        self.deliver([250, 250], [Data((key + "=\"127.0.0.1:\(port)\"").utf8), Data("OK".utf8)])
                    }
                    if held { return }
                    value = "\"127.0.0.1:\(NSETorTestState.socksPort)\""
                default: value = "0"
                }
                self.deliver([250, 250], [Data((key + "=" + value).utf8), Data("OK".utf8)])
            default:
                self.deliver([250], [Data("OK".utf8)])
            }
        }
    }

    // MARK: Framework helpers, reproduced from TORController.m

    public func authenticate(with data: Data, completion: ((Bool, Error?) -> Void)?) {
        let hex = data.map { String(format: "%02x", $0) }.joined()
        sendCommand("AUTHENTICATE", arguments: hex.isEmpty ? nil : [hex], data: nil) { codes, lines, stop in
            let code = codes.first?.intValue ?? 0
            guard code == 250 || code == 515 else { return false }
            let message = lines.first.flatMap { String(data: $0, encoding: .utf8) } ?? ""
            let success = code == 250 && message == "OK"
            completion?(success, success ? nil : NSError(domain: "TORControllerErrorDomain", code: code))
            stop.pointee = true
            return true
        }
    }

    public func listen(forEvents events: [String], completion: ((Bool, Error?) -> Void)?) {
        sendCommand("SETEVENTS", arguments: events, data: nil) { codes, _, stop in
            guard let code = codes.first?.intValue, code != 650 else { return false }
            completion?(code == 250, nil)
            stop.pointee = true
            return true
        }
    }

    /// The framework stops this observer on the first reply it is offered,
    /// whatever that reply is, and reports no values unless it is a
    /// well-formed GETINFO answer.
    public func getInfoForKeys(_ keys: [String], completion: @escaping ([String]) -> Void) {
        sendCommand("GETINFO", arguments: keys, data: nil) { codes, lines, stop in
            stop.pointee = true
            guard lines.count - 1 == keys.count, codes.count == lines.count,
                  codes.last?.intValue == 250, lines.last == Data("OK".utf8) else {
                completion([])
                return false
            }
            var values: [String] = []
            for (index, key) in keys.enumerated() {
                guard codes[index].intValue == 250, let line = String(data: lines[index], encoding: .utf8),
                      line.hasPrefix(key + "=") else { completion([]); return false }
                values.append(String(line.dropFirst(key.count + 1)))
            }
            completion(values)
            return true
        }
    }

    public func addObserver(forCircuitEstablished block: @escaping (Bool) -> Void) -> Any {
        let observer = addObserver(forStatusEvents: { type, _, action, _ in
            guard type == "STATUS_CLIENT" else { return false }
            if action == "CIRCUIT_ESTABLISHED" { block(true); return true }
            if action == "CIRCUIT_NOT_ESTABLISHED" { block(false); return true }
            return false
        })
        listen(forEvents: ["STATUS_CLIENT"]) { success, _ in
            if !success { self.removeObserver(observer) }
            self.getInfoForKeys(["status/circuit-established"]) { values in
                guard values.count == 1 else { self.removeObserver(observer); return }
                block(values[0] == "1")
            }
        }
        return observer
    }
}
