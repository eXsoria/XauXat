
let logger = Logger(subsystem: "test", category: "nse-tor")
func getGroupContainerDirectory() -> URL { URL(fileURLWithPath: CommandLine.arguments[1]) }
func excludeFromSystemBackup(_ url: URL) -> Bool { true }

final class TorConfiguration {
    var ignoreMissingTorrc = false, cookieAuthentication = false, autoControlPort = false
    var clientOnly = false, avoidDiskWrites = false
    var dataDirectory: URL?
    var arguments: [String] = []
    var controlPortFile: URL? { dataDirectory?.appendingPathComponent("fixture.port") }
    var cookie: Data? { Data([1]) }
}

final class TorThread {
    static var started = 0
    static var current: TorThread?
    var isFinished = false
    let configuration: TorConfiguration
    init(configuration: TorConfiguration) { self.configuration = configuration }
    func start() {
        Self.started += 1
        Self.current = self
        try! Data("PORT=127.0.0.1:101".utf8).write(to: configuration.controlPortFile!)
    }
}

final class TorController {
    static var reply: (([String]) -> Void)?
    static let requested = DispatchSemaphore(value: 0)
    static var immediate = false
    let isConnected = true
    init(socketHost: String, port: UInt16) {}
    func authenticate(with cookie: Data, completion: (Bool, Error?) -> Void) { completion(true, nil) }
    func addObserver(forStatusEvents: @escaping (String, String, String, [String: String]?) -> Bool) -> Any { 1 }
    func addObserver(forCircuitEstablished callback: (Bool) -> Void) -> Any { callback(true); return 2 }
    func removeObserver(_ observer: Any?) {}
    func getInfoForKeys(_ keys: [String], completion: @escaping ([String]) -> Void) {
        if Self.immediate { completion(["127.0.0.1:102"]) }
        else {
            Self.reply = completion
            Self.requested.signal()
        }
    }
    static func takeReply() -> ([String]) -> Void {
        precondition(requested.wait(timeout: .now() + 3) == .success, "controller was not queried")
        let callback = reply!
        reply = nil
        return callback
    }
}

// One result slot per consumer also verifies coalesced requests all complete.
final class Request {
    let done = DispatchSemaphore(value: 0)
    var result: Result<UInt16, Error>?
    init() {
        NSEEmbeddedTorManager.shared.start { result in
            self.result = result
            self.done.signal()
        }
    }
    func value(after seconds: Double = 3) -> Result<UInt16, Error> {
        precondition(done.wait(timeout: .now() + seconds) == .success, "missing completion")
        return result!
    }
}
func stopped(_ result: Result<UInt16, Error>) -> Bool {
    if case .failure(NSEEmbeddedTorError.processStopped) = result { return true }
    return false
}
switch CommandLine.arguments[2] {
case "timeout":
    let first = Request(), second = Request()
    let stale = TorController.takeReply()
    for request in [first, second] {
        guard case .failure(NSEEmbeddedTorError.bootstrapTimeout) = request.value(after: 21) else {
            fatalError("expected timeout")
        }
    }
    let retry = Request(), current = TorController.takeReply()
    stale(["127.0.0.1:103"])
    current(["127.0.0.1:102"])
    precondition((try? retry.value().get()) == 102 && TorThread.started == 1)
    print("Coalesced timeout, stale callback and retry with the same live thread passed.")
case "finished":
    let pending = Request(), reply = TorController.takeReply()
    TorThread.current!.isFinished = true
    reply(["127.0.0.1:103"])
    let rejectedLatePort = stopped(pending.value())
    TorController.immediate = true
    let next = Request(), concurrent = Request()
    let rejectedNext = stopped(next.value()), rejectedConcurrent = stopped(concurrent.value())
    guard rejectedLatePort && rejectedNext && rejectedConcurrent && TorThread.started == 1 else {
        print("FAILED stopped thread: latePortRejected=\(rejectedLatePort), nextRejected=\(rejectedNext), concurrentRejected=\(rejectedConcurrent), starts=\(TorThread.started)")
        exit(1)
    }
    print("Late port and repeated requests after termination rejected, one thread started.")
case "new-process":
    TorController.immediate = true
    let concurrent = [Request(), Request(), Request()]
    for request in concurrent { precondition((try? request.value().get()) == 102) }
    precondition(TorThread.started == 1)
    print("New extension process starts once and all requests receive the loopback endpoint.")
default: fatalError("unknown scenario")
}
