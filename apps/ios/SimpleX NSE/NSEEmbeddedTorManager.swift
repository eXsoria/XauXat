//
//  NSEEmbeddedTorManager.swift
//  SimpleX NSE
//
//  Notification service extensions run outside the main app process. This
//  manager therefore owns a separate Tor client and never reuses or publishes
//  the main app's short-lived SOCKS endpoint.
//

import Foundation
import Network
import OSLog
import SimpleXChat
@preconcurrency import Tor

final class NSEEmbeddedTorManager {
    static let shared = NSEEmbeddedTorManager()

    private enum State {
        case stopped
        case starting
        case ready(UInt16)
        case failed
    }

    // All state below is owned by this queue, including the path callbacks.
    private let queue = DispatchQueue(label: "chat.xauxat.nse.embedded-tor")
    private var state: State = .stopped
    private var thread: TorThread?
    private var controller: TorController?
    private var configuration: TorConfiguration?
    private var authenticated = false
    private var statusObserver: Any?
    private var attempt: UUID?
    private var callbacks: [(Result<UInt16, Error>) -> Void] = []
    private var deadline: DispatchWorkItem?
    private var requestingPort = false

    // Tor dials relay addresses as literals, which iOS does not translate on
    // an IPv6-only (DNS64/NAT64) network. The applied value tracks the live
    // runtime; nil means no runtime yet. Same policy as the main app.
    private let pathMonitor = NWPathMonitor()
    private var pathKnown = false
    private var ipv6OnlyPath = false
    private var appliedIPv6OnlyPath: Bool?

    private let bootstrapBudget: TimeInterval
    private let controlPollInterval: TimeInterval

    // The extension owns exactly one instance. The intervals are parameters so
    // the lifecycle can be tested without an 18-second wait.
    init(bootstrapBudget: TimeInterval = 18, controlPollInterval: TimeInterval = 0.2, firstPathWait: TimeInterval = 0.3) {
        self.bootstrapBudget = bootstrapBudget
        self.controlPollInterval = controlPollInterval
        pathMonitor.pathUpdateHandler = { [weak self] path in
            self?.pathChanged(ipv6Only: path.supportsIPv6 && !path.supportsIPv4)
        }
        pathMonitor.start(queue: queue)
        // The first callback normally arrives within milliseconds. Startup
        // must not depend on it.
        queue.asyncAfter(deadline: .now() + firstPathWait) { [weak self] in self?.pathResolved() }
    }

    /// Tor never starts dormant and never becomes dormant. The extension waits
    /// for a circuit before its first SOCKS request, and a dormant Tor builds
    /// no circuit until it sees a request, so dormancy would fail every push.
    static let dormancyArguments = ["--DormantCanceledByStartup", "1", "--DormantTimeoutEnabled", "0"]

    static func addressFamilyConfiguration(ipv6Only: Bool) -> [String] {
        ["ClientUseIPv4=\(ipv6Only ? 0 : 1)", "ClientUseIPv6=1"]
    }

    func start(_ completion: @escaping (Result<UInt16, Error>) -> Void) {
        queue.async {
            self.callbacks.append(completion)
            // Tor must start with the path's address families.
            guard self.pathKnown else { return }
            switch self.state {
            case .starting:
                return
            case .stopped, .ready, .failed:
                // A live thread is not enough to prove the route survived an
                // iOS suspension or network change. Re-check Tor's circuit and
                // current listener before every notification retrieval.
                self.begin()
            }
        }
    }

    private func pathChanged(ipv6Only: Bool) {
        ipv6OnlyPath = ipv6Only
        pathResolved()
        // An attempt may already be waiting for a circuit that Tor cannot
        // build with the other address families. Before authentication,
        // prepareRoute applies the change instead.
        if let id = attempt, authenticated, let controller, controller.isConnected,
           appliedIPv6OnlyPath != ipv6Only {
            command(controller, "SETCONF", Self.addressFamilyConfiguration(ipv6Only: ipv6Only), id: id) { [weak self] in
                self?.appliedIPv6OnlyPath = ipv6Only
            }
        }
    }

    private func pathResolved() {
        guard !pathKnown else { return }
        pathKnown = true
        if !callbacks.isEmpty, attempt == nil { begin() }
    }

    private func begin() {
        let id = UUID()
        attempt = id
        state = .starting
        requestingPort = false
        logger.notice("XauXat NSE Tor: starting isolated embedded client")

        deadline?.cancel()
        let timeout = DispatchWorkItem { [weak self] in
            self?.queue.async {
                self?.finish(.failure(NSEEmbeddedTorError.bootstrapTimeout), id: id)
            }
        }
        deadline = timeout
        // Leave enough of the extension's approximately 30 second lifetime to
        // open the database, retrieve the message and deliver a notification.
        DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + bootstrapBudget, execute: timeout)

        do {
            try startThreadIfNeeded()
            if authenticated, let controller, controller.isConnected {
                prepareRoute(controller, id: id)
                return
            }
            // Also dispose a channel whose reader has already observed EOF.
            releaseControl()
            pollForControlPort(id: id, attemptsRemaining: max(1, Int(bootstrapBudget / controlPollInterval)))
        } catch {
            finish(.failure(error), id: id)
        }
    }

    private func startThreadIfNeeded() throws {
        // C-Tor can start once in this extension process, even if its thread has since exited.
        if thread == nil {
            let directory = getGroupContainerDirectory()
                .appendingPathComponent("TorNSE", isDirectory: true)
            try FileManager.default.createDirectory(
                at: directory,
                withIntermediateDirectories: true,
                attributes: [.posixPermissions: 0o700]
            )
            guard excludeFromSystemBackup(directory) else {
                throw NSEEmbeddedTorError.backupProtection
            }

            let config = TorConfiguration()
            config.ignoreMissingTorrc = true
            config.cookieAuthentication = true
            config.dataDirectory = directory
            config.autoControlPort = true
            config.clientOnly = true
            // The extension lives for seconds. Keep Tor's directory cache and
            // guard state in this backup-excluded directory, so the next
            // launch does not bootstrap from nothing inside its budget.
            config.avoidDiskWrites = false
            // The framework's copy setter turns an assigned array into an
            // immutable NSArray. Append to its fresh mutable getter.
            config.arguments.addObjects(from: ["--SocksPort", "127.0.0.1:auto", "--Log", "notice stdout"])
            config.arguments.addObjects(from: Self.dormancyArguments)
            for option in Self.addressFamilyConfiguration(ipv6Only: ipv6OnlyPath) {
                let pair = option.split(separator: "=", maxSplits: 1).map(String.init)
                config.arguments.addObjects(from: ["--" + pair[0], pair[1]])
            }
            appliedIPv6OnlyPath = ipv6OnlyPath

            // Both files belong to the old process. A new port can be
            // written before the new cookie and must never use the old one.
            let cookieFile = directory.appendingPathComponent("control_auth_cookie")
            for file in [config.controlPortFile, cookieFile].compactMap({ $0 }) {
                if FileManager.default.fileExists(atPath: file.path) {
                    try FileManager.default.removeItem(at: file)
                }
            }

            configuration = config
            let torThread = TorThread(configuration: config)
            thread = torThread
            torThread.start()
        }

        guard let thread, !thread.isFinished, configuration != nil else {
            throw NSEEmbeddedTorError.processStopped
        }
    }

    private func pollForControlPort(id: UUID, attemptsRemaining: Int) {
        guard attempt == id else { return }
        guard let thread, !thread.isFinished else {
            finish(.failure(NSEEmbeddedTorError.processStopped), id: id)
            return
        }
        guard let config = configuration, let portFile = config.controlPortFile else {
            finish(.failure(NSEEmbeddedTorError.missingControlPort), id: id)
            return
        }

        var waitingFor = NSEEmbeddedTorError.controlTimeout
        if let contents = try? String(contentsOf: portFile, encoding: .utf8),
           let port = Self.loopbackPort(contents.replacingOccurrences(of: "PORT=", with: "")) {
            // Tor's cookie is 32 bytes. A shorter file is still being written.
            if let cookie = config.cookie, cookie.count == 32 {
                let control = TorController(socketHost: "127.0.0.1", port: port)
                if control.isConnected {
                    controller = control
                    authenticate(control, cookie: cookie, id: id)
                    return
                }
                // The listener files can exist before Tor accepts control
                // connections. Release this socket and try again.
                control.xauxatCloseControlSocket()
                waitingFor = .controlConnection
            } else {
                waitingFor = .controlCookie
            }
        }

        guard attemptsRemaining > 1 else {
            finish(.failure(waitingFor), id: id)
            return
        }
        queue.asyncAfter(deadline: .now() + controlPollInterval) { [weak self] in
            self?.pollForControlPort(id: id, attemptsRemaining: attemptsRemaining - 1)
        }
    }

    private func authenticate(_ control: TorController, cookie: Data, id: UUID) {
        control.authenticate(with: cookie) { [weak self] success, _ in
            self?.queue.async {
                guard let self, self.attempt == id, self.controller === control else { return }
                guard success else {
                    self.finish(.failure(NSEEmbeddedTorError.authentication), id: id)
                    return
                }
                self.authenticated = true
                self.prepareRoute(control, id: id)
            }
        }
    }

    /// A reused runtime may have been started on another kind of path.
    private func prepareRoute(_ control: TorController, id: UUID) {
        guard appliedIPv6OnlyPath != ipv6OnlyPath else {
            observeCircuit(control, id: id)
            return
        }
        let ipv6Only = ipv6OnlyPath
        command(control, "SETCONF", Self.addressFamilyConfiguration(ipv6Only: ipv6Only), id: id) { [weak self] in
            self?.appliedIPv6OnlyPath = ipv6Only
            self?.observeCircuit(control, id: id)
        }
    }

    private func observeCircuit(_ control: TorController, id: UUID) {
        removeObservers()
        statusObserver = control.addObserver(forStatusEvents: { [weak self] type, _, action, arguments in
            guard type == "STATUS_CLIENT" else { return false }
            if action == "BOOTSTRAP", let progress = arguments?["PROGRESS"] {
                logger.debug("XauXat NSE Tor: bootstrap \(progress, privacy: .public)%")
            } else if action == "CIRCUIT_ESTABLISHED" {
                self?.queue.async { self?.circuitEstablished(control, id: id) }
            }
            return false
        })
        command(control, "SETEVENTS", ["STATUS_CLIENT"], id: id) { [weak self] in
            self?.info(control, "status/circuit-established", id: id) { established in
                if established == "1" { self?.circuitEstablished(control, id: id) }
            }
        }
    }

    private func circuitEstablished(_ control: TorController, id: UUID) {
        guard attempt == id, !requestingPort else { return }
        requestingPort = true
        info(control, "net/listeners/socks", id: id) { [weak self] value in
            guard let self else { return }
            guard self.thread?.isFinished == false else {
                self.finish(.failure(NSEEmbeddedTorError.processStopped), id: id)
                return
            }
            guard let port = Self.loopbackPort(value) else {
                self.finish(.failure(NSEEmbeddedTorError.invalidSocksPort), id: id)
                return
            }
            self.finish(.success(port), id: id)
        }
    }

    /// The framework's own SETEVENTS/SETCONF helpers are not used: this
    /// manager matches its replies itself, as the main app does.
    private func command(_ control: TorController, _ name: String, _ arguments: [String], id: UUID,
                         _ completion: @escaping () -> Void) {
        control.sendCommand(name, arguments: arguments, data: nil) { [weak self] codes, lines, stop in
            // Tor sends 650 status events between command replies.
            guard let code = codes.first?.intValue, code < 600 else { return false }
            // A GETINFO answer belongs to another outstanding request.
            if code == 250, !(codes.count == 1 && lines.count == 1 && String(data: lines[0], encoding: .utf8) == "OK") {
                return false
            }
            stop.pointee = true
            self?.queue.async {
                guard let self, self.attempt == id else { return }
                if code == 250 {
                    completion()
                } else {
                    self.finish(.failure(NSEEmbeddedTorError.controlRejected), id: id)
                }
            }
            return true
        }
    }

    /// The framework's getInfoForKeys stops at the first reply it is offered.
    /// When that is a 650 status event, it reports no value and its circuit
    /// helper then stops observing, so the request can only time out.
    private func info(_ control: TorController, _ key: String, id: UUID, _ completion: @escaping (String) -> Void) {
        let prefix = key + "="
        control.sendCommand("GETINFO", arguments: [key], data: nil) { [weak self] codes, lines, stop in
            guard let code = codes.first?.intValue, code < 600 else { return false }
            let line = lines.compactMap { String(data: $0, encoding: .utf8) }.first { $0.hasPrefix(prefix) }
            // A 250 reply without this key acknowledges another command.
            if code == 250 && line == nil { return false }
            stop.pointee = true
            let accepted = codes.allSatisfy { $0.intValue == 250 }
            self?.queue.async {
                guard let self, self.attempt == id else { return }
                if accepted, let line {
                    completion(String(line.dropFirst(prefix.count)))
                } else {
                    self.finish(.failure(NSEEmbeddedTorError.controlRejected), id: id)
                }
            }
            return true
        }
    }

    private func finish(_ result: Result<UInt16, Error>, id: UUID) {
        guard attempt == id else { return }
        attempt = nil
        deadline?.cancel()
        deadline = nil
        removeObservers()

        switch result {
        case let .success(port):
            state = .ready(port)
            logger.notice("XauXat NSE Tor: isolated SOCKS route is ready")
        case let .failure(error):
            state = .failed
            // A reply may be missing rather than late. The next notification
            // opens a new control channel to the same runtime.
            releaseControl()
            logger.error("XauXat NSE Tor: startup failed: \(error.localizedDescription, privacy: .public)")
        }

        let pending = callbacks
        callbacks.removeAll()
        pending.forEach { callback in
            DispatchQueue.global(qos: .userInitiated).async {
                callback(result)
            }
        }
    }

    private func removeObservers() {
        controller?.removeObserver(statusObserver)
        statusObserver = nil
    }

    /// Closes only the local control socket. The framework's disconnect()
    /// sends SHUTDOWN to Tor and must not be used here.
    private func releaseControl() {
        removeObservers()
        controller?.xauxatCloseControlSocket()
        controller = nil
        authenticated = false
    }

    private static func loopbackPort(_ address: String) -> UInt16? {
        let clean = address
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .trimmingCharacters(in: CharacterSet(charactersIn: "\""))
        let parts = clean.split(separator: ":")
        guard parts.count == 2,
              parts[0] == "127.0.0.1",
              let port = UInt16(parts[1]),
              port > 0 else {
            return nil
        }
        return port
    }
}

enum NSEEmbeddedTorError: LocalizedError {
    case backupProtection
    case bootstrapTimeout
    case processStopped
    case missingControlPort
    case controlConnection
    case controlTimeout
    case controlCookie
    case controlRejected
    case authentication
    case invalidSocksPort

    var errorDescription: String? {
        switch self {
        case .backupProtection: "Could not protect the notification Tor data from backup."
        case .bootstrapTimeout: "Tor did not bootstrap within the notification extension budget."
        case .processStopped: "The notification Tor process stopped."
        case .missingControlPort: "Tor did not provide a notification control port."
        case .controlConnection: "Could not connect to the notification Tor control port."
        case .controlTimeout: "Tor did not open its notification control port in time."
        case .controlCookie: "Tor did not write its notification authentication cookie in time."
        case .controlRejected: "Tor rejected a notification control request."
        case .authentication: "Could not authenticate with the notification Tor process."
        case .invalidSocksPort: "Tor returned an invalid notification SOCKS port."
        }
    }
}
