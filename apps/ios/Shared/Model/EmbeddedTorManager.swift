//
//  EmbeddedTorManager.swift
//  XauXat (iOS)
//
//  Starts an app-local Tor client and publishes only its loopback SOCKS port.
//  The SimpleX core remains fail-closed until this manager marks Tor as ready.
//

import Foundation
import Darwin
import Combine
import Network
import OSLog
import XauXatCore
@preconcurrency import Tor

@MainActor
final class EmbeddedTorManager: ObservableObject {
    static let shared = EmbeddedTorManager()

    enum State: Equatable {
        case stopped
        case starting
        case bootstrapping(Int)
        case verifying
        case ready(UInt16)
        case failed(String)
    }

    @Published private(set) var state: State = .stopped
    @Published private(set) var hasVerifiedStartupRoute = false
    @Published private(set) var refreshingConnection = false

    @Published var presentsStartupAuthenticationRetry = false
    private var startupAuthenticationCancelled = false
    private var startupRetryID: UUID?
    private var startupCompletions: [(Result<UInt16, Error>) -> Void] = []
    private var authenticationRecovery: (id: UUID, task: Task<UInt16, Error>)?
    private var authenticationBackoff: Task<Void, Error>?
    private let authenticationSleep: @MainActor (UInt64) async throws -> Void

    private enum ProbeMode { case established, demand, earlyDemand }

    private enum DiagnosticStage: String {
        case start, joined, invalidated, superseded, waiterCancelled, startupRetry, controlReopened, authenticated, bootstrap
        case bootstrapStalled, runtimeActivated, circuitDemand, controlAuthBackoff
        case controlPortWait, controlCookieWait, controlSocketWait, controlRebuild, authenticating
        case circuitCheck, probe, probeFailed, repair, failed, ready, manualProbe, manualProbeFailed, manualVerified, manualRefresh
        case addressFamily
        case routeSilent, routeLive
        case bootstrapWarn, clockSkew
    }
    private let startedAt = ProcessInfo.processInfo.systemUptime
    private var diagnosticEvents: [String] = []
    private var lastFailureCode: String?
    private var lastBootstrapBucket: Int?
    // Tor's reported reasons within the current attempt, reset in begin().
    // Only fixed-list reasons and bounded numbers are kept, never host data.
    private var attemptClockSkewSeconds: Int?
    private var attemptBlockedWarning = false
    private var attemptClockWarning = false
    private var attemptWarningReasons: Set<String> = []

    /// A cause the user can fix, decided when an attempt fails. It changes
    /// only the text shown, never the error passed to callbacks.
    enum FailureHint: Equatable {
        case clockSkew, networkBlocksTor

        var message: String {
            switch self {
            case .clockSkew: "Your device's date and time look wrong, so the private connection can't start. Turn on Set Automatically in Settings, then try again."
            case .networkBlocksTor: "This network appears to block the private connection. Try another Wi-Fi network or mobile data."
            }
        }

        var diagnosticCode: String {
            switch self {
            case .clockSkew: "clock_skew"
            case .networkBlocksTor: "network_blocked"
            }
        }
    }
    @Published private(set) var failureHint: FailureHint?

    // Only enum stages, boolean state and aggregate numbers are exported.
    // Never export a port, configuration, raw error, control reply or cookie.
    var diagnosticText: String {
        let status: String
        switch state {
        case .stopped: status = "stopped"
        case .starting: status = "starting"
        case let .bootstrapping(progress): status = "bootstrapping_\(max(0, min(100, progress)))"
        case .verifying: status = "verifying"
        case .ready: status = "ready"
        case .failed: status = "failed"
        }
        return "Embedded Tor (current app process)\n"
            + "state=\(status) runtime_started=\(thread != nil) runtime_finished=\(thread?.isFinished == true) last_failure=\(lastFailureCode ?? "none") hint=\(failureHint?.diagnosticCode ?? "none")\n"
            + diagnosticEvents.joined(separator: "\n")
    }

    private func record(_ stage: DiagnosticStage, error: Error? = nil, count: Int? = nil, detail: String? = nil) {
        let elapsed = Int(max(0, ProcessInfo.processInfo.systemUptime - startedAt))
        let failure = error.map(Self.diagnosticFailure)
        if let failure { lastFailureCode = failure }
        diagnosticEvents.append("+\(elapsed)s tor \(stage.rawValue)" + (detail.map { " \($0)" } ?? "")
            + (failure.map { " failure=\($0)" } ?? "") + (count.map { " count=\($0)" } ?? ""))
        if diagnosticEvents.count > 80 { diagnosticEvents.removeFirst(diagnosticEvents.count - 80) }
    }

    private static func diagnosticFailure(_ error: Error) -> String {
        if error is CancellationError { return "cancelled" }
        if let error = error as? TorSOCKSProbeError {
            switch error {
            case let .failed(stage): return "socks_failed_" + stage.diagnosticCode
            case let .timedOut(stage): return "socks_timeout_" + stage.diagnosticCode
            case let .rejected(code): return "socks_rejected_\(code)"
            }
        }
        if let error = error as? EmbeddedTorError {
            switch error {
            case .backupProtection: return "backup_protection"
            case .timeout: return "startup_timeout"
            case .bootstrapStalled: return "bootstrap_stalled"
            case .processStopped: return "runtime_stopped"
            case .missingControlPort: return "control_port_missing"
            case .controlConnection: return "control_connection"
            case .controlTimeout: return "control_timeout"
            case .controlSocketTimeout: return "control_socket_timeout"
            case .controlSocketRefused: return "control_socket_refused"
            case .controlDescriptorLimit: return "control_descriptor_limit"
            case .controlCookieTimeout: return "control_cookie_timeout"
            case .controlCommandTimeout: return "control_command_timeout"
            case .controlInfoTimeout: return "control_info_timeout"
            case .controlAuthenticationTimeout: return "control_authentication_timeout"
            case .controlRejected: return "control_response_rejected"
            case .authentication: return "control_authentication"
            case .invalidSocksPort: return "socks_listener_invalid"
            case .routeNotReady: return "route_not_ready"
            case .checkFailed: return "route_check_failed"
            case .circuitReset: return "circuit_reset"
            case .routeSilent: return "route_silent"
            }
        }
        return "other"
    }

    private(set) var requiresRelaunch = false
    private var thread: TorThread?
    private var controller: TorController?
    private var configuration: TorConfiguration?
    private var authenticated = false
    private var hasAuthenticatedRuntime = false
    private var statusObserver: Any?
    private var attempt: UUID?
    private var callbacks: [UUID: (Result<UInt16, Error>) -> Void] = [:]
    private var deadline: Task<Void, Never>?
    private var bootstrapWatch: Task<Void, Never>?
    private var bootstrapProgress = 0
    private var bootstrapProgressAt: TimeInterval = 0
    private var routeTask: Task<Void, Never>?
    private var waitingForNetwork = false
    private var requestingPort = false
    private var recoveryAttempted = false
    private var refreshNetworkRequested = false
    // A replaced control listener means the SOCKS listener and the guard
    // connections went with it. Unlike the request above this outlives an
    // attempt that gave up before Tor acted on the reload.
    private var repairOwedAfterRebuild = false
    // Tor's client default is IPv4-only guard and directory connections. It
    // dials relay addresses as IPv4 literals, which iOS does not translate on
    // an IPv6-only (DNS64/NAT64) network, so bootstrap never completes there.
    // The applied value tracks the live runtime; nil means no runtime yet.
    private var ipv6OnlyPath = false
    private var appliedIPv6OnlyPath: Bool?
    // A configuration reload returns Tor to the options it was started with.
    private var startupIPv6OnlyPath = false
    // The live runtime reads its control listener from this app-owned file,
    // so a reload can replace a listener that iOS reclaimed. nil before start.
    private var controlTorrc: URL?
    private var readinessGeneration = UUID()
    // The listener can survive another route check or be rebuilt on the same port.
    private struct VerifiedListener: Equatable {
        let port: UInt16
        let generation: UUID
    }
    private var listenerGeneration = UUID()
    private var lastVerifiedListener: VerifiedListener?
    // A previous launch check survives suspension for bootstrap bookkeeping.
    // Entering chats needs a successful probe since the last invalidation.
    var hasCurrentRoute: Bool {
        guard case .ready = state, verifiedAt != nil, thread?.isFinished == false else { return false }
        return isXauXatManagedTorConfig(getNetCfg())
    }

    private var verifiedAt: TimeInterval?
    private var routeRevision = 0
    private var attemptRevision = 0
    private let routeProbe: @MainActor (UInt16, TimeInterval) async throws -> Bool
    private let retryDelay: UInt64
    private let startupTimeout: UInt64
    private let startupSleep: @MainActor (UInt64) async throws -> Void
    private let bootstrapStallTimeout: UInt64
    private let warmRouteCheckTimeout: TimeInterval
    private let routeCheckWindow: TimeInterval
    private let routeSilenceTimeout: TimeInterval
    private let trafficPollInterval: TimeInterval
    private let bootstrapNow: @MainActor () -> TimeInterval
    private let bootstrapSleep: @MainActor (UInt64) async throws -> Void
    private let controlReplyTimeout: TimeInterval
    private let initialAuthenticationTimeout: TimeInterval
    private let controlPollDelay: UInt64
    private let reloadTorConfiguration: @MainActor () -> Bool

    // Production owns exactly one instance. Dependencies make lifecycle races
    // testable without starting a second C-Tor runtime in the test process.
    init(
        routeProbe: @escaping @MainActor (UInt16, TimeInterval) async throws -> Bool = TorSOCKSProbe.run,
        retryDelay: UInt64 = 500_000_000,
        startupTimeout: UInt64 = 240_000_000_000,
        bootstrapStallTimeout: UInt64 = 25_000_000_000,
        warmRouteCheckTimeout: TimeInterval = 12,
        routeCheckWindow: TimeInterval = 32,
        routeSilenceTimeout: TimeInterval = 5,
        trafficPollInterval: TimeInterval = 1,
        bootstrapNow: @escaping @MainActor () -> TimeInterval = { ProcessInfo.processInfo.systemUptime },
        bootstrapSleep: @escaping @MainActor (UInt64) async throws -> Void = { try await Task.sleep(nanoseconds: $0) },
        controlReplyTimeout: TimeInterval = 5,
        initialAuthenticationTimeout: TimeInterval = 22,
        controlPollDelay: UInt64 = 100_000_000,
        authenticationSleep: @escaping @MainActor (UInt64) async throws -> Void = { try await Task.sleep(nanoseconds: $0) },
        startupSleep: @escaping @MainActor (UInt64) async throws -> Void = { try await Task.sleep(nanoseconds: $0) },
        reloadTorConfiguration: @escaping @MainActor () -> Bool = EmbeddedTorManager.signalTorReload
    ) {
        self.routeProbe = routeProbe
        self.retryDelay = retryDelay
        self.startupTimeout = startupTimeout
        self.startupSleep = startupSleep
        self.bootstrapStallTimeout = max(1, bootstrapStallTimeout)
        self.warmRouteCheckTimeout = max(1, warmRouteCheckTimeout)
        self.routeCheckWindow = max(0.01, routeCheckWindow)
        self.routeSilenceTimeout = max(0.01, routeSilenceTimeout)
        self.trafficPollInterval = max(0.01, trafficPollInterval)
        self.bootstrapNow = bootstrapNow
        self.bootstrapSleep = bootstrapSleep
        self.controlReplyTimeout = controlReplyTimeout
        self.initialAuthenticationTimeout = initialAuthenticationTimeout
        self.controlPollDelay = controlPollDelay
        self.authenticationSleep = authenticationSleep
        self.reloadTorConfiguration = reloadTorConfiguration
        // The shared manager lives as long as the process, so the observer
        // is never removed.
        _ = NotificationCenter.default.addObserver(forName: .NSSystemClockDidChange, object: nil, queue: .main) { [weak self] _ in
            Task { @MainActor in self?.systemClockChanged() }
        }
    }

    func start(_ completion: @escaping (Result<UInt16, Error>) -> Void) {
        start(waiter: UUID(), completion)
    }

    /// Preserve the app's initialization callback across transient local or
    /// route failures, even before a chat profile/core exists. A full bootstrap
    /// timeout or a stopped runtime still reaches the existing Retry UI.
    func startRetrying(whileAvailable: @escaping @MainActor () -> Bool,
                       _ completion: @escaping (Result<UInt16, Error>) -> Void) {
        guard !startupAuthenticationCancelled || hasVerifiedStartupRoute else {
            completion(.failure(CancellationError()))
            return
        }
        startupCompletions.append(completion)
        guard startupRetryID == nil else { return }
        let id = UUID()
        startupRetryID = id
        Task {
            let expires = ProcessInfo.processInfo.systemUptime + Double(startupTimeout) / 1_000_000_000
            for retry in 0...2 {
                do {
                    // Another foreground caller may have recovered the same
                    // path during backoff. Reuse only its explicit short lease.
                    let port = try await readyBefore(expires, maxAge: 15)
                    finishStartup(.success(port), id: id)
                    return
                } catch {
                    if error as? EmbeddedTorError == .controlAuthenticationTimeout, !hasVerifiedStartupRoute {
                        guard !startupAuthenticationCancelled, whileAvailable() else {
                            finishStartup(.failure(CancellationError()), id: id)
                            return
                        }
                        if retry == 2 {
                            do { finishStartup(.success(try await recoverStartupAuthentication(whileAvailable)), id: id) }
                            catch { finishStartup(.failure(error), id: id) }
                            return
                        }
                    }
                    let terminal: Bool
                    if let failure = error as? EmbeddedTorError {
                        switch failure {
                        case .authentication, .backupProtection, .processStopped, .timeout: terminal = true
                        default: terminal = false
                        }
                    } else { terminal = error is CancellationError }
                    guard retry < 2, !terminal, whileAvailable() else {
                        finishStartup(.failure(error), id: id)
                        return
                    }
                    record(.startupRetry, count: retry + 1)
                    let remaining = max(0, expires - ProcessInfo.processInfo.systemUptime)
                    let delay = min(retryDelay * UInt64(retry + 1), UInt64(remaining * 1_000_000_000))
                    do { try await Task.sleep(nanoseconds: delay) }
                    catch { finishStartup(.failure(error), id: id); return }
                    guard whileAvailable() else { finishStartup(.failure(error), id: id); return }
                }
            }
        }
    }

    private func finishStartup(_ result: Result<UInt16, Error>, id: UUID) {
        guard startupRetryID == id else { return }
        startupRetryID = nil
        let pending = startupCompletions
        startupCompletions.removeAll()
        pending.forEach { $0(result) }
    }

    // All cold-start callers share one foreground recovery. Only a missing
    // AUTHENTICATE reply may schedule another socket; a rejection is terminal.
    private func recoverStartupAuthentication(_ whileAvailable: @escaping @MainActor () -> Bool) async throws -> UInt16 {
        let id = UUID()
        let task = Task<UInt16, Error> {
            defer {
                if authenticationRecovery?.id == id {
                    authenticationRecovery = nil
                    authenticationBackoff = nil
                    presentsStartupAuthenticationRetry = false
                }
            }
            let delays: [UInt64] = [5, 15, 30, 60, 90]
            var index = 0
            while true {
                try Task.checkCancellation()
                guard whileAvailable() else { throw CancellationError() }
                let delay = delays[index]
                record(.controlAuthBackoff, count: Int(delay))
                let sleep = Task { try await authenticationSleep(delay * 1_000_000_000) }
                authenticationBackoff = sleep
                if !presentsStartupAuthenticationRetry { presentsStartupAuthenticationRetry = true }
                // Retry on the alert interrupts only this delay.
                do { try await sleep.value } catch { try Task.checkCancellation() }
                try Task.checkCancellation()
                guard whileAvailable() else { throw CancellationError() }
                authenticationBackoff = nil
                do {
                    let port = try await ensureReady(maxAge: 15)
                    try Task.checkCancellation()
                    guard whileAvailable() else { throw CancellationError() }
                    return port
                }
                catch EmbeddedTorError.controlAuthenticationTimeout {
                    index = min(index + 1, delays.count - 1)
                }
            }
        }
        authenticationRecovery = (id, task)
        return try await task.value
    }

    func retryStartupAuthenticationNow() {
        presentsStartupAuthenticationRetry = false
        authenticationBackoff?.cancel()
    }

    func cancelStartupAuthentication() {
        guard authenticationRecovery != nil else { return }
        startupAuthenticationCancelled = true
        pauseStartupAuthenticationRecovery()
    }

    func allowStartupAuthentication() { startupAuthenticationCancelled = false }

    func pauseStartupAuthenticationRecovery() {
        guard let recovery = authenticationRecovery else { return }
        recovery.task.cancel()
        authenticationBackoff?.cancel()
        authenticationRecovery = nil
        authenticationBackoff = nil
        presentsStartupAuthenticationRetry = false
        if !hasVerifiedStartupRoute, let attempt {
            finish(.failure(CancellationError()), id: attempt, allowRecovery: false)
        }
        if let id = startupRetryID { finishStartup(.failure(CancellationError()), id: id) }
    }

    func readyBefore(_ expires: TimeInterval, maxAge: TimeInterval) async throws -> UInt16 {
        let remaining = expires - ProcessInfo.processInfo.systemUptime
        guard remaining > 0 else { throw EmbeddedTorError.timeout }
        return try await withThrowingTaskGroup(of: UInt16.self) { group in
            group.addTask { try await self.ensureReady(maxAge: maxAge) }
            group.addTask {
                try await Task.sleep(nanoseconds: UInt64(remaining * 1_000_000_000))
                throw EmbeddedTorError.timeout
            }
            defer { group.cancelAll() }
            guard let port = try await group.next() else { throw EmbeddedTorError.timeout }
            return port
        }
    }

    func refreshPendingStartup() {
        guard !waitingForNetwork, !callbacks.isEmpty else { return }
        if attempt == nil || (attemptRevision != routeRevision && routeTask != nil) {
            record(.superseded)
            begin()
        }
    }

    /// Called before the path change reaches recovery. The next route check
    /// applies it to the live runtime before re-enabling networking.
    func addressFamiliesChanged(ipv6Only: Bool) {
        guard ipv6OnlyPath != ipv6Only else { return }
        ipv6OnlyPath = ipv6Only
        record(.addressFamily, count: ipv6Only ? 6 : 46)
    }

    static func addressFamilyConfiguration(ipv6Only: Bool) -> [String] {
        // Dual-stack keeps Tor's IPv4 preference for entry connections;
        // ClientUseIPv6 only adds IPv6 relays as reachable. IPv6-only paths
        // must not try IPv4 guards at all.
        ["ClientUseIPv4=\(ipv6Only ? 0 : 1)", "ClientUseIPv6=1"]
    }

    /// Tor never starts dormant and never becomes dormant. Dormancy persists
    /// in Tor's state file across restarts, and a dormant Tor builds no
    /// circuit until it sees a request. The SIGNAL ACTIVE path in
    /// observeCircuit stays as a guard for a runtime that reports it anyway.
    static let dormancyArguments = ["--DormantCanceledByStartup", "1", "--DormantTimeoutEnabled", "0"]

    private func applyAddressFamilies(_ control: TorController) async throws {
        guard appliedIPv6OnlyPath != ipv6OnlyPath else { return }
        let ipv6Only = ipv6OnlyPath
        try await command(control, "SETCONF", Self.addressFamilyConfiguration(ipv6Only: ipv6Only))
        appliedIPv6OnlyPath = ipv6Only
    }

    func networkAvailabilityChanged(online: Bool) {
        waitingForNetwork = !online
        invalidateReadiness()
        // A hint about the last network says nothing about this one.
        if failureHint != nil, !online || failureHint == .networkBlocksTor { failureHint = nil }
        guard !online else { return }
        pauseStartupAuthenticationRecovery()
        setXauXatTorSocksPort(nil)
        attempt = nil
        deadline?.cancel()
        bootstrapWatch?.cancel()
        routeTask?.cancel()
        routeTask = nil
        removeObservers()
        controller?.xauxatCloseControlSocket()
        controller = nil
        authenticated = false
        state = .stopped
    }

    /// Keep startup waiters alive when the manual retry times out. The
    /// foreground coordinator can still join the repair or try again.
    func refreshConnection(resumeTimeout: TimeInterval = 30) async throws -> UInt16 {
        guard XauXatNetworkAgreement.canConnect else { throw CancellationError() }
        try Task.checkCancellation()
        allowStartupAuthentication()
        let budget = hasVerifiedStartupRoute ? resumeTimeout : Double(startupTimeout) / 1_000_000_000
        let expires = ProcessInfo.processInfo.systemUptime + budget
        if refreshingConnection { return try await readyBefore(expires, maxAge: 15) }
        refreshingConnection = true
        defer { refreshingConnection = false }
        record(.manualRefresh)
        invalidateReadiness()
        refreshNetworkRequested = true
        removeObservers()
        // A slow relay probe does not imply a broken control connection.
        // While probing, the authenticated socket may be the only working
        // one after suspension. startTor checks it before resetting the
        // listener and reopens it if the command fails. Never reuse a
        // controller in the middle of authentication or a mutable repair.
        if !hasVerifiedStartupRoute || routeTask == nil || recoveryAttempted || !authenticated {
            controller?.xauxatCloseControlSocket()
            controller = nil
            authenticated = false
        }
        begin()
        return try await readyBefore(expires, maxAge: 15)
    }

    private func start(waiter: UUID, _ completion: @escaping (Result<UInt16, Error>) -> Void) {
        guard XauXatNetworkAgreement.canConnect else { completion(.failure(CancellationError())); return }
        callbacks[waiter] = completion
        guard !waitingForNetwork else { return }
        switch state {
        case .starting, .bootstrapping, .verifying:
            // A settled new path must not wait for up to three old-path SOCKS
            // timeouts. Keep all callers, but replace only the stale check.
            if attemptRevision != routeRevision, routeTask != nil {
                record(.superseded)
                begin()
                return
            }
            record(.joined)
            return
        case .stopped, .ready, .failed:
            begin()
        }
    }

    /// Only coordinated follow-up work may reuse a short-lived verification.
    /// Foreground/manual callers retain the default fresh check. Network and
    /// lifecycle changes invalidate this lease even while a check is running.
    func ensureReady(maxAge: TimeInterval = 0) async throws -> UInt16 {
        guard XauXatNetworkAgreement.canConnect else { throw CancellationError() }
        try Task.checkCancellation()
        if maxAge > 0, case let .ready(port) = state,
           thread?.isFinished == false, isXauXatManagedTorConfig(getNetCfg()),
           let verifiedAt, ProcessInfo.processInfo.systemUptime - verifiedAt < maxAge {
            return port
        }
        let waiter = UUID()
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                guard !Task.isCancelled else {
                    continuation.resume(throwing: CancellationError())
                    return
                }
                start(waiter: waiter) { continuation.resume(with: $0) }
            }
        } onCancel: {
            Task { @MainActor [weak self] in
                guard let self, let callback = self.callbacks.removeValue(forKey: waiter) else { return }
                self.record(.waiterCancelled)
                // Detach this caller only. Foreground startup and other callers
                // may still need the shared Tor attempt and its completion.
                callback(.failure(CancellationError()))
            }
        }
    }

    func verifiedRecoveryRoute(force: Bool) async throws -> XauXatConnectionRecoveryManager.Route {
        let previous = lastVerifiedListener
        let port = try await ensureReady(maxAge: force ? 0 : 15)
        guard case .ready(port) = state, let listener = lastVerifiedListener,
              listener.port == port else { throw EmbeddedTorError.routeNotReady }
        return .init(port: port, replaced: previous != listener)
    }

    func invalidateReadiness() {
        record(.invalidated)
        routeRevision += 1
        verifiedAt = nil
    }

    /// Opens a fresh SOCKS5 tunnel through the exact loopback endpoint used by
    /// the SimpleX core, then reaches a preset SMP relay through that tunnel. iOS does
    /// not expose URLSession's SOCKS proxy keys, so the probe speaks SOCKS5
    /// directly instead of relying on unavailable CFNetwork configuration.
    func verifyTorRoute(timeout: TimeInterval = 30) async throws -> Bool {
        guard case let .ready(port) = state,
              isXauXatManagedTorConfig(getNetCfg()) else {
            record(.manualProbeFailed, error: EmbeddedTorError.routeNotReady)
            throw EmbeddedTorError.routeNotReady
        }
        let generation = readinessGeneration
        let revision = routeRevision
        record(.manualProbe)
        do {
            guard try await routeProbe(port, timeout) else { throw EmbeddedTorError.checkFailed }
            guard readinessGeneration == generation, routeRevision == revision, case let .ready(currentPort) = state,
                  currentPort == port else { throw EmbeddedTorError.routeNotReady }
            lastFailureCode = nil
            record(.manualVerified)
            return true
        } catch {
            record(.manualProbeFailed, error: error)
            // A failed manual check must not leave a green Ready indicator.
            // Do not invalidate an unrelated, newer startup attempt.
            if case let .ready(currentPort) = state, currentPort == port,
               attempt == nil, readinessGeneration == generation, routeRevision == revision {
                invalidateReadiness()
                setXauXatTorSocksPort(nil)
                state = .failed(failureMessage(for: error))
            }
            throw error
        }
    }

    private func begin() {
        guard XauXatNetworkAgreement.canConnect, !waitingForNetwork else { return }
        let id = UUID()
        attempt = id
        readinessGeneration = id
        attemptRevision = routeRevision
        verifiedAt = nil
        state = .starting
        lastBootstrapBucket = nil
        attemptClockSkewSeconds = nil
        attemptBlockedWarning = false
        attemptClockWarning = false
        attemptWarningReasons = []
        bootstrapProgress = 0
        record(.start)
        routeTask?.cancel()
        routeTask = nil
        requestingPort = false
        recoveryAttempted = false
        setXauXatTorSocksPort(nil)
        logger.notice("XauXat Tor: starting embedded client")

        deadline?.cancel()
        deadline = Task { [weak self, startupSleep, startupTimeout] in
            do {
                try await startupSleep(startupTimeout)
            } catch {
                return
            }
            self?.finish(.failure(EmbeddedTorError.timeout), id: id, allowRecovery: false)
        }

        bootstrapWatch?.cancel()
        Task { await startTor(id: id) }
    }

    private func startTor(id: UUID) async {
        do {
            guard attempt == id else { return }
            // C-Tor cannot safely be run twice concurrently, and re-entering a
            // stopped C runtime is not reliable. Recover a live runtime through
            // its control protocol; a terminated runtime needs a fresh app process.
            if let thread, thread.isFinished { throw EmbeddedTorError.processStopped }
            if thread == nil {
                authenticated = false
                controller = nil

                let directory = try FileManager.default.url(
                    for: .applicationSupportDirectory,
                    in: .userDomainMask,
                    appropriateFor: nil,
                    create: true
                ).appendingPathComponent("Tor", isDirectory: true)
                try FileManager.default.createDirectory(
                    at: directory,
                    withIntermediateDirectories: true,
                    attributes: [.posixPermissions: 0o700]
                )
                guard excludeFromSystemBackup(directory) else {
                    throw EmbeddedTorError.backupProtection
                }

                let config = TorConfiguration()
                config.ignoreMissingTorrc = true
                config.cookieAuthentication = true
                config.dataDirectory = directory
                config.clientOnly = true
                // Keep Tor's directory and guard state in the existing
                // backup-excluded data directory across force quits.
                config.avoidDiskWrites = false
                // iOS can reclaim Tor's loopback listeners while the app is
                // suspended. Tor keeps tracking the dead sockets, so only a
                // reload that names another port replaces the control
                // listener. A ControlPort given on the command line would
                // override the file on every reload, so it is declared here.
                guard let portFile = config.controlPortFile else {
                    throw EmbeddedTorError.missingControlPort
                }
                let torrc = directory.appendingPathComponent("xauxat-torrc")
                try Self.writeControlTorrc(torrc, port: nil)
                // The framework's copy setter turns an assigned array into
                // an immutable NSArray. Append to its fresh mutable getter.
                config.arguments.addObjects(from: [
                    "-f", torrc.path,
                    "--ControlPortWriteToFile", portFile.path,
                    "--SocksPort", "127.0.0.1:auto",
                    "--Log", "notice stdout"
                ])
                for option in Self.addressFamilyConfiguration(ipv6Only: ipv6OnlyPath) {
                    let pair = option.split(separator: "=", maxSplits: 1).map(String.init)
                    config.arguments.addObjects(from: ["--" + pair[0], pair[1]])
                }
                config.arguments.addObjects(from: Self.dormancyArguments)
                appliedIPv6OnlyPath = ipv6OnlyPath
                startupIPv6OnlyPath = ipv6OnlyPath

                // Both files belong to the old process. A new port can be
                // written before the new cookie and must never use the old one.
                let cookieFile = directory.appendingPathComponent("control_auth_cookie")
                for file in [config.controlPortFile, cookieFile].compactMap({ $0 }) {
                    if FileManager.default.fileExists(atPath: file.path) {
                        try FileManager.default.removeItem(at: file)
                    }
                }

                configuration = config
                controlTorrc = torrc
                let torThread = TorThread(configuration: config)
                thread = torThread
                repairOwedAfterRebuild = false
                Self.ignoreReloadSignalByDefault()
                torThread.start()
            }

            guard let thread, !thread.isFinished, let config = configuration else {
                throw EmbeddedTorError.processStopped
            }
            if authenticated, let controller, controller.isConnected {
                // Also repairs a previous recovery interrupted after disabling
                // networking. This cannot enable a direct SimpleX connection.
                do {
                    try await applyAddressFamilies(controller)
                    guard attempt == id else { return }
                    try await command(controller, "SETCONF", ["DisableNetwork=0"])
                    guard attempt == id else { return }
                    await checkOrRefreshNetwork(controller, id: id)
                    return
                } catch {
                    guard attempt == id else { return }
                    record(.controlReopened, error: error)
                    removeObservers()
                    controller.xauxatCloseControlSocket()
                    self.controller = nil
                    authenticated = false
                    // Reopen the control socket below rather than trusting a
                    // non-nil channel left behind after iOS suspended the app.
                }
            }
            guard let portFile = config.controlPortFile else {
                throw EmbeddedTorError.missingControlPort
            }
            // Also dispose a channel whose reader has already observed EOF.
            removeObservers()
            controller?.xauxatCloseControlSocket()
            controller = nil
            authenticated = false

            // The framework asserts when its file initializer sees a partial file,
            // so wait for a complete loopback endpoint and authentication cookie.
            var waitingFor: EmbeddedTorError = .controlTimeout
            var waitStage: DiagnosticStage?
            // After a successful authentication the listener already existed.
            // A refusal then means iOS reclaimed it: ask Tor once to replace
            // it. If that cannot help, let foreground recovery back off
            // instead of polling a dead socket for 20s.
            var refusals = 0
            var rebuiltPort: UInt16?
            for _ in 0..<200 {
                guard attempt == id else { return }
                guard !thread.isFinished else { throw EmbeddedTorError.processStopped }

                if let contents = try? String(contentsOf: portFile, encoding: .utf8),
                   let port = Self.loopbackPort(contents.replacingOccurrences(of: "PORT=", with: "")) {
                    if let cookie = config.cookie, cookie.count == 32 {
                        if waitStage != .controlSocketWait { record(.controlSocketWait); waitStage = .controlSocketWait }
                        if let rebuiltPort, port != rebuiltPort {
                            // Tor has not acted on the reload yet. The file
                            // still names the listener that refused.
                            waitingFor = .controlSocketRefused
                        } else {
                            let control = TorController(socketHost: "127.0.0.1", port: port)
                            if control.isConnected {
                                controller = control
                                try await authenticate(control, cookie: cookie, id: id)
                                return
                            }
                            switch control.xauxatLastSocketError {
                            case Int(ECONNREFUSED): waitingFor = .controlSocketRefused
                            case Int(EMFILE), Int(ENFILE): waitingFor = .controlDescriptorLimit
                            default: waitingFor = .controlSocketTimeout
                            }
                            control.xauxatCloseControlSocket()
                        }
                        if waitingFor == .controlSocketRefused {
                            refusals += 1
                            if refusals == Self.controlRebuildRefusals, rebuiltPort == nil,
                               let port = rebuildControlListener(thread) {
                                rebuiltPort = port
                                refusals = 0
                            } else if refusals >= 20, hasAuthenticatedRuntime || rebuiltPort != nil {
                                throw waitingFor
                            }
                        }
                    } else {
                        waitingFor = .controlCookieTimeout
                        if waitStage != .controlCookieWait { record(.controlCookieWait); waitStage = .controlCookieWait }
                    }
                } else {
                    waitingFor = .controlTimeout
                    if waitStage != .controlPortWait { record(.controlPortWait); waitStage = .controlPortWait }
                }
                try await Task.sleep(nanoseconds: controlPollDelay)
            }
            throw waitingFor
        } catch {
            finish(.failure(error), id: id)
        }
    }

    /// A port file only exists once its listener accepts connections, so a
    /// refusal means the listener is gone. Three polls rule out a single
    /// spurious result before the runtime is asked to reload.
    private static let controlRebuildRefusals = 3

    /// Replace a control listener that iOS reclaimed while the app was
    /// suspended. Tor still tracks the dead socket, so neither its periodic
    /// listener retry nor a reload of an unchanged configuration reopens it.
    /// A reload that names another loopback port does. Returns that port
    /// once the reload was requested; Tor then rewrites the port file.
    private func rebuildControlListener(_ thread: TorThread) -> UInt16? {
        guard !thread.isFinished, let controlTorrc, let port = Self.freeLoopbackPort() else { return nil }
        do {
            try Self.writeControlTorrc(controlTorrc, port: port)
        } catch {
            record(.controlRebuild, detail: "unwritable")
            return nil
        }
        guard reloadTorConfiguration() else {
            record(.controlRebuild, detail: "unavailable")
            return nil
        }
        record(.controlRebuild)
        logger.notice("XauXat Tor: asked the runtime to replace its control listener")
        // The reload restores the options Tor was started with. The reclaim
        // that took the control listener also took the SOCKS listener and
        // the guard connections, so rebuild networking once authenticated.
        appliedIPv6OnlyPath = startupIPv6OnlyPath
        repairOwedAfterRebuild = true
        return port
    }

    /// The only setting in the app-owned torrc. Everything else stays on
    /// the command line, which Tor applies again on every reload.
    static func controlTorrc(port: UInt16?) -> String {
        "ControlPort " + (port.map { "127.0.0.1:\($0)" } ?? "auto") + "\n"
    }

    private static func writeControlTorrc(_ file: URL, port: UInt16?) throws {
        try Data(controlTorrc(port: port).utf8).write(to: file, options: .atomic)
    }

    /// A loopback port nothing listens on right now. Tor binds it within
    /// the same reload, and a lost race fails that reload instead of
    /// exposing the control port: cookie authentication is unchanged.
    static func freeLoopbackPort() -> UInt16? {
        let descriptor = socket(AF_INET, SOCK_STREAM, 0)
        guard descriptor >= 0 else { return nil }
        defer { close(descriptor) }
        var address = sockaddr_in()
        address.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        address.sin_family = sa_family_t(AF_INET)
        address.sin_addr.s_addr = inet_addr("127.0.0.1")
        var length = socklen_t(MemoryLayout<sockaddr_in>.size)
        let bound = withUnsafeMutablePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                bind(descriptor, $0, length) == 0 && getsockname(descriptor, $0, &length) == 0
            }
        }
        let port = UInt16(bigEndian: address.sin_port)
        return bound && port != 0 ? port : nil
    }

    /// 0 is SIG_DFL and 1 is SIG_IGN; nil if the disposition cannot be read.
    private nonisolated static func reloadSignalHandler() -> Int? {
        var current = sigaction()
        guard sigaction(SIGHUP, nil, &current) == 0 else { return nil }
        return unsafeBitCast(current.__sigaction_u.__sa_handler, to: Int.self)
    }

    /// Tor's event loop puts back the disposition it found when it stops
    /// handling SIGHUP, which happens when it tears down. If that lands
    /// between the check in signalTorReload and its kill, the default action
    /// would terminate the app; ignored, the signal does nothing. A handler
    /// someone else installed is left in place.
    nonisolated static func ignoreReloadSignalByDefault() {
        if reloadSignalHandler() == 0 { signal(SIGHUP, SIG_IGN) }
    }

    /// Tor reloads its configuration on SIGHUP and handles the signal for as
    /// long as its runtime is alive. Never raise it otherwise: nothing would
    /// act on it, and under the default action it terminates the app.
    nonisolated static func signalTorReload() -> Bool {
        guard let handler = reloadSignalHandler(), handler != 0, handler != 1 else { return false }
        return kill(getpid(), SIGHUP) == 0
    }

    private func authenticate(_ control: TorController, cookie: Data, id: UUID) async throws {
        record(.authenticating)
        let accepted: Bool? = await withCheckedContinuation { continuation in
            let completion = ControlCompletion<Bool?>(continuation)
            let timeout = DispatchWorkItem { completion.resume(nil) }
            // The listener files can exist before Tor starts servicing the
            // control socket. Give only the first authentication the bootstrap
            // budget. Subsequent commands and reconnects keep their short limit.
            let budget = hasAuthenticatedRuntime ? controlReplyTimeout : max(controlReplyTimeout, initialAuthenticationTimeout)
            DispatchQueue.global(qos: .userInitiated).asyncAfter(deadline: .now() + budget, execute: timeout)
            let hex = cookie.map { String(format: "%02x", $0) }.joined()
            control.sendCommand("AUTHENTICATE", arguments: [hex], data: nil) { codes, lines, stop in
                guard let code = codes.first?.intValue, code < 600 else { return false }
                stop.pointee = true
                timeout.cancel()
                completion.resume(code == 250 && lines.first.flatMap { String(data: $0, encoding: .utf8) } == "OK")
                return true
            }
        }
        guard attempt == id, controller === control else { return }
        guard accepted == true else {
            control.xauxatCloseControlSocket()
            throw accepted == nil ? EmbeddedTorError.controlAuthenticationTimeout : EmbeddedTorError.authentication
        }
        authenticated = true
        hasAuthenticatedRuntime = true
        record(.authenticated)
        try await applyAddressFamilies(control)
        guard attempt == id else { return }
        // Restore networking after an interrupted repair before awaiting a circuit.
        try await command(control, "SETCONF", ["DisableNetwork=0"])
        await checkOrRefreshNetwork(control, id: id)
    }

    private func checkOrRefreshNetwork(_ control: TorController, id: UUID) async {
        guard attempt == id else { return }
        if refreshNetworkRequested || repairOwedAfterRebuild {
            refreshNetworkRequested = false
            recoveryAttempted = true
            bootstrapWatch?.cancel()
            bootstrapWatch = nil
            requestingPort = true
            await recover(control, id: id)
        } else {
            observeCircuit(control, id: id)
        }
    }

    private func watchBootstrap(id: UUID) {
        guard !recoveryAttempted else { return }
        bootstrapProgressAt = bootstrapNow()
        bootstrapWatch = Task { [weak self] in
            guard let self else { return }
            // On a slow link the percentage can stand still while Tor downloads
            // directory information. Received data counts as progress then;
            // the baseline is the total when progress was last accepted.
            let stall = Double(self.bootstrapStallTimeout) / 1_000_000_000
            var baselineAt = self.bootstrapProgressAt
            var baseline = await self.bootstrapTraffic()
            while self.attempt == id {
                guard !Task.isCancelled, !self.requestingPort, !self.recoveryAttempted else { return }
                if self.bootstrapProgressAt != baselineAt {
                    // The percentage advanced: measure traffic from here on.
                    baselineAt = self.bootstrapProgressAt
                    baseline = await self.bootstrapTraffic()
                    continue
                }
                let elapsed = self.bootstrapNow() - self.bootstrapProgressAt
                let remaining = max(0, stall - elapsed)
                do { try await self.bootstrapSleep(max(1, UInt64(remaining * 1_000_000_000))) }
                catch { return }
                guard self.attempt == id, !Task.isCancelled,
                      !self.requestingPort, !self.recoveryAttempted else { return }
                if self.bootstrapNow() - self.bootstrapProgressAt >= stall {
                    let total = await self.bootstrapTraffic()
                    guard self.attempt == id, !Task.isCancelled,
                          !self.requestingPort, !self.recoveryAttempted else { return }
                    // The percentage may have advanced during the query.
                    guard self.bootstrapNow() - self.bootstrapProgressAt >= stall else { continue }
                    if let start = baseline, let total, total >= start, total - start >= Self.liveTrafficThreshold {
                        self.bootstrapProgressAt = self.bootstrapNow()
                        baselineAt = self.bootstrapProgressAt
                        baseline = total
                        continue
                    }
                    self.record(.bootstrapStalled)
                    self.finish(.failure(EmbeddedTorError.bootstrapStalled), id: id)
                    return
                }
            }
        }
    }

    private func observeCircuit(_ control: TorController, id: UUID) {
        // Local authentication and control commands do not verify a network path.
        // Bind the circuit check and subsequent relay probe to the current path.
        attemptRevision = routeRevision
        record(.circuitCheck)
        watchBootstrap(id: id)
        removeObservers()
        statusObserver = control.addObserver(forStatusEvents: { [weak self] type, _, action, arguments in
            guard type == "STATUS_CLIENT" || type == "STATUS_GENERAL" else { return false }
            Task { @MainActor in
                guard let self, self.attempt == id else { return }
                // A clock event can arrive while the route is being verified.
                self.observeReportedCause(type: type, action: action, arguments: arguments)
                guard type == "STATUS_CLIENT", !self.requestingPort else { return }
                if action == "BOOTSTRAP", let value = arguments?["PROGRESS"], let progress = Int(value) {
                    self.state = .bootstrapping(progress)
                    let bounded = max(0, min(100, progress))
                    if bounded > self.bootstrapProgress {
                        self.bootstrapProgress = bounded
                        self.bootstrapProgressAt = self.bootstrapNow()
                    }
                    if self.lastBootstrapBucket != bounded / 10 {
                        self.lastBootstrapBucket = bounded / 10
                        self.record(.bootstrap, count: bounded)
                    }
                    if bounded == 100 {
                        self.requestingPort = true
                        self.requestSocksPort(control, id: id)
                    }
                } else if action == "CIRCUIT_ESTABLISHED" {
                    self.requestingPort = true
                    self.requestSocksPort(control, id: id)
                }
            }
            return false
        })
        Task {
            do {
                try await command(control, "SETEVENTS", ["STATUS_CLIENT", "STATUS_GENERAL"])
                guard attempt == id else { return }
                let established = try await info(control, "status/circuit-established")
                guard attempt == id, !requestingPort else { return }
                if established == "1" {
                    requestingPort = true
                    requestSocksPort(control, id: id)
                } else if established == "0" {
                    // Dormancy can survive a process restart. After a repair, a
                    // circuit may also need demand even if Tor reports active.
                    var mode = ProbeMode.demand
                    if !recoveryAttempted {
                        let dormant = try await info(control, "dormant")
                        guard attempt == id, !requestingPort else { return }
                        if dormant != "1" {
                            // A recently used Tor can report dormant=0 even with no
                            // circuits. Keep its listener if one private stream works.
                            guard dormant == "0", hasVerifiedStartupRoute,
                                  try await info(control, "status/enough-dir-info") == "1" else { return }
                            guard attempt == id, !requestingPort else { return }
                            mode = .earlyDemand
                        }
                    }
                    try await command(control, "SIGNAL", ["ACTIVE"])
                    guard attempt == id, !requestingPort else { return }
                    record(.runtimeActivated)
                    // ACTIVE can be acknowledged without producing a circuit
                    // event. Request a real private relay stream, then confirm
                    // the circuit on this controller before publishing its port.
                    requestingPort = true
                    record(.circuitDemand)
                    requestSocksPort(control, id: id, mode: mode)
                }
            } catch {
                // An established-circuit event may already have advanced this
                // attempt; an obsolete snapshot must not reset that progress.
                guard attempt == id, !requestingPort else { return }
                finish(.failure(error), id: id)
            }
        }
    }

    private func requestSocksPort(_ control: TorController, id: UUID, mode: ProbeMode = .established) {
        Task {
            do {
                let value = try await info(control, "net/listeners/socks")
                guard attempt == id else { return }
                bootstrapWatch?.cancel()
                bootstrapWatch = nil
                // Let outstanding mutable control commands finish in order;
                // once they are done, never probe on their old path revision.
                guard attemptRevision == routeRevision else { begin(); return }
                guard let port = Self.loopbackPort(value) else { throw EmbeddedTorError.invalidSocksPort }
                state = .verifying
                routeTask = Task { await self.verifyStartupRoute(port: port, id: id, control: control, mode: mode) }
            } catch {
                finish(.failure(error), id: id)
            }
        }
    }

    private func verifyStartupRoute(port: UInt16, id: UUID, control: TorController, mode: ProbeMode) async {
        var lastError: Error = EmbeddedTorError.checkFailed

        // A Tor circuit event only proves that the embedded process built a
        // circuit. Verify that it can reach a messaging relay before allowing
        // the core to negotiate its authenticated SMP sessions.
        // Keep a slow onion connection alive while retrying explicit failures within one deadline.
        // Before a repair, spend at most the existing stall window on one
        // stream. Failure immediately hands off to the normal repair.
        // A runtime that already verified a route in this process re-checks it
        // after resume or a path change. Its circuits and onion descriptors are
        // warm, so a healthy path answers in about a second. A silent stream
        // usually means its guard connection died while iOS suspended Tor or
        // the interface changed; Tor would only notice after minutes. Received
        // bytes tell a dead guard from a slow path; see verifyWarmRoute.
        if mode == .established && hasVerifiedStartupRoute && !recoveryAttempted {
            await verifyWarmRoute(port: port, id: id, control: control)
            return
        }
        let attempts = mode == .earlyDemand ? 1 : 3
        let seconds = mode == .earlyDemand ? min(routeCheckWindow, Double(bootstrapStallTimeout) / 1_000_000_000)
            : routeCheckWindow
        let expires = ProcessInfo.processInfo.systemUptime + seconds
        for attemptNumber in 1...attempts {
            guard attempt == id else { return }
            guard attemptRevision == routeRevision else { begin(); return }
            let budget = expires - ProcessInfo.processInfo.systemUptime
            guard budget > 0 else { break }
            record(.probe, count: attemptNumber)
            do {
                guard try await routeProbe(port, budget) else {
                    throw EmbeddedTorError.checkFailed
                }
                if mode != .established {
                    guard attempt == id else { return }
                    guard try await info(control, "status/circuit-established") == "1" else {
                        throw EmbeddedTorError.circuitReset
                    }
                }
                finish(.success(port), id: id)
                return
            } catch {
                guard attempt == id else { return }
                guard attemptRevision == routeRevision else { begin(); return }
                lastError = error
                record(.probeFailed, error: error)
                logger.error("XauXat Tor: startup route probe \(attemptNumber, privacy: .public) failed: \(Self.diagnosticFailure(error), privacy: .public)")
            }

            if attemptNumber < attempts {
                do {
                    try await Task.sleep(nanoseconds: retryDelay)
                } catch {
                    return
                }
            }
        }

        finish(.failure(lastError), id: id)
    }

    private func finish(_ result: Result<UInt16, Error>, id: UUID, allowRecovery: Bool = true) {
        guard attempt == id else { return }
        if case .success = result, thread?.isFinished != false {
            finish(.failure(EmbeddedTorError.processStopped), id: id, allowRecovery: false)
            return
        }
        if case .success = result, attemptRevision != routeRevision {
            // A path/background change happened while this probe was in flight.
            // Keep every waiter, but do not publish old-path readiness. This
            // also covers foreground startup, which precedes core recovery.
            begin()
            return
        }
        if case .failure = result, allowRecovery, !recoveryAttempted,
           let thread, !thread.isFinished, authenticated,
           let controller, controller.isConnected {
            recoveryAttempted = true
            bootstrapWatch?.cancel()
            bootstrapWatch = nil
            requestingPort = true
            setXauXatTorSocksPort(nil)
            state = .verifying
            routeTask?.cancel()
            routeTask = nil
            removeObservers()
            Task { await recover(controller, id: id) }
            return
        }
        attempt = nil
        refreshNetworkRequested = false
        deadline?.cancel()
        deadline = nil
        bootstrapWatch?.cancel()
        bootstrapWatch = nil
        routeTask?.cancel()
        routeTask = nil
        removeObservers()

        switch result {
        case let .success(port):
            lastFailureCode = nil
            record(.ready)
            if attemptRevision == routeRevision { verifiedAt = ProcessInfo.processInfo.systemUptime }
            setXauXatTorSocksPort(port)
            lastVerifiedListener = VerifiedListener(port: port, generation: listenerGeneration)
            state = .ready(port)
            hasVerifiedStartupRoute = true
            if failureHint != nil { failureHint = nil }
            authenticationBackoff?.cancel()
            logger.notice("XauXat Tor: embedded client is ready")
        case let .failure(error):
            lastVerifiedListener = nil
            if let failure = error as? EmbeddedTorError, failure == .processStopped { requiresRelaunch = true }
            record(.failed, error: error)
            setXauXatTorSocksPort(nil)
            controller?.xauxatCloseControlSocket()
            controller = nil
            authenticated = false
            decideFailureHint(for: error)
            state = .failed(failureMessage(for: error))
            logger.error("XauXat Tor: startup failed: \(Self.diagnosticFailure(error), privacy: .public)")
        }

        let pending = Array(callbacks.values)
        callbacks.removeAll()
        pending.forEach { $0(result) }
    }

    private func recover(_ control: TorController, id: UUID) async {
        guard attempt == id else { return }
        listenerGeneration = UUID()
        record(.repair)
        do {
            logger.notice("XauXat Tor: rebuilding private connection after failed route check")
            // Reset only the live client's networking and loopback listener.
            // Never construct another concurrent TorThread. Only a reclaimed
            // control listener is replaced by a reload, before this runs.
            for arguments in [["DisableNetwork=1"], ["SocksPort=0"], ["SocksPort=\"127.0.0.1:auto\"", "DisableNetwork=0"]] {
                guard attempt == id else { return }
                try await command(control, "SETCONF", arguments)
            }
            guard attempt == id else { return }
            repairOwedAfterRebuild = false
            requestingPort = false
            observeCircuit(control, id: id)
        } catch {
            finish(.failure(error), id: id)
        }
    }

    /// Growth of Tor's received-bytes total that proves first contact with the
    /// guard. One cell is 514 bytes; the margin also covers loopback control
    /// and SOCKS bytes in case Tor counts them.
    private static let liveTrafficThreshold: UInt64 = 512

    private enum WarmRouteOutcome {
        case answered(Bool), failed(Error), silent, expired, abandoned
    }

    /// The first outcome wins. Later ones, such as an abandoned probe that
    /// answers after a repair started, are dropped.
    @MainActor private final class WarmRouteGate {
        private(set) var outcome: WarmRouteOutcome?
        private var continuation: CheckedContinuation<WarmRouteOutcome, Never>?

        func resolve(_ value: WarmRouteOutcome) {
            guard outcome == nil else { return }
            outcome = value
            continuation?.resume(returning: value)
            continuation = nil
        }

        func wait() async -> WarmRouteOutcome {
            await withCheckedContinuation { continuation in
                if let outcome { continuation.resume(returning: outcome) } else { self.continuation = continuation }
            }
        }
    }

    /// One probe on a warm route, raced against the received-bytes total.
    /// Under one cell within routeSilenceTimeout means a dead guard: repair
    /// now. First contact means a slow path: wait up to routeCheckWindow.
    /// Unknown traffic keeps the timed limit, warmRouteCheckTimeout.
    private func verifyWarmRoute(port: UInt16, id: UUID, control: TorController) async {
        record(.probe, count: 1)
        let outcome = await warmRouteOutcome(port: port, id: id, control: control)
        if case .abandoned = outcome { return }
        guard attempt == id else { return }
        guard attemptRevision == routeRevision else { begin(); return }
        let failure: Error
        switch outcome {
        case .answered(true):
            finish(.success(port), id: id)
            return
        case .silent:
            record(.routeSilent, error: EmbeddedTorError.routeSilent)
            logger.error("XauXat Tor: warm route received nothing; repairing")
            finish(.failure(EmbeddedTorError.routeSilent), id: id)
            return
        case .abandoned: return
        case .answered(false): failure = EmbeddedTorError.checkFailed
        case let .failed(error): failure = error
        case .expired: failure = TorSOCKSProbeError.timedOut(.destination)
        }
        record(.probeFailed, error: failure)
        logger.error("XauXat Tor: startup route probe 1 failed: \(Self.diagnosticFailure(failure), privacy: .public)")
        finish(.failure(failure), id: id)
    }

    /// Never awaits an abandoned probe: test probes and stuck sockets may
    /// ignore cancellation. The caller decides as soon as one outcome exists.
    private func warmRouteOutcome(port: UInt16, id: UUID, control: TorController) async -> WarmRouteOutcome {
        let started = ProcessInfo.processInfo.systemUptime
        guard attempt == id, !Task.isCancelled else { return .abandoned }
        let gate = WarmRouteGate()
        let window = routeCheckWindow
        // A slow GETINFO is not a prerequisite for the SOCKS probe. Start
        // sampling first, but let a successful relay answer win immediately.
        let monitor = Task {
            guard self.attempt == id, !Task.isCancelled else { return }
            let baseline = await self.trafficRead(control)
            guard self.attempt == id, !Task.isCancelled, gate.outcome == nil else { return }
            await self.watchWarmTraffic(baseline: baseline, started: started, id: id, control: control, gate: gate)
        }
        let probe = Task { [routeProbe] in
            guard !Task.isCancelled else { return }
            do { gate.resolve(.answered(try await routeProbe(port, window))) }
            catch { gate.resolve(.failed(error)) }
        }
        let outcome = await withTaskCancellationHandler {
            await gate.wait()
        } onCancel: {
            Task { @MainActor in gate.resolve(.abandoned) }
        }
        probe.cancel()
        monitor.cancel()
        return outcome
    }

    private func watchWarmTraffic(baseline: UInt64?, started: TimeInterval, id: UUID,
                                  control: TorController, gate: WarmRouteGate) async {
        func current() -> Bool { attempt == id && gate.outcome == nil && !Task.isCancelled }
        func sleep(until deadline: TimeInterval) async -> Bool {
            let delay = deadline - ProcessInfo.processInfo.systemUptime
            if delay > 0 {
                do { try await Task.sleep(nanoseconds: UInt64(delay * 1_000_000_000)) } catch { return false }
            }
            return current()
        }
        var limit = min(routeCheckWindow, warmRouteCheckTimeout)
        if let baseline {
            let silentAt = started + min(routeSilenceTimeout, routeCheckWindow)
            while true {
                let next = min(ProcessInfo.processInfo.systemUptime + trafficPollInterval, silentAt)
                guard await sleep(until: next) else { return }
                let total = await trafficRead(control)
                guard current() else { return }
                // A missing or shrinking total is unknown, not silence.
                guard let total, total >= baseline else { break }
                if total - baseline >= Self.liveTrafficThreshold {
                    record(.routeLive)
                    limit = routeCheckWindow
                    break
                }
                if ProcessInfo.processInfo.systemUptime >= silentAt {
                    gate.resolve(.silent)
                    return
                }
            }
        }
        guard await sleep(until: started + limit) else { return }
        gate.resolve(.expired)
    }

    private func bootstrapTraffic() async -> UInt64? {
        guard authenticated, let controller else { return nil }
        return await trafficRead(controller)
    }

    /// Tor's running total of bytes read, or nil when it is unknown. A failed
    /// query never closes the control channel or fails the attempt.
    private func trafficRead(_ control: TorController) async -> UInt64? {
        guard control.isConnected,
              let value = try? await info(control, "traffic/read", closeOnFailure: false) else { return nil }
        return UInt64(value.trimmingCharacters(in: .whitespaces))
    }

    private func command(_ control: TorController, _ name: String, _ arguments: [String]) async throws {
        let accepted: Bool? = await withCheckedContinuation { continuation in
            let completion = ControlCompletion<Bool?>(continuation)
            let timeout = DispatchWorkItem { completion.resume(nil) }
            DispatchQueue.global(qos: .userInitiated).asyncAfter(deadline: .now() + controlReplyTimeout, execute: timeout)
            control.sendCommand(name, arguments: arguments, data: nil) { codes, lines, stop in
                guard let code = codes.first?.intValue, code < 600 else { return false }
                // GETINFO replies belonging to another outstanding request
                // are not an acknowledgement for this command.
                if code == 250, !(codes.count == 1 && lines.count == 1 && String(data: lines[0], encoding: .utf8) == "OK") { return false }
                stop.pointee = true
                timeout.cancel()
                completion.resume(codes.last?.intValue == 250)
                return true
            }
        }
        guard accepted == true else {
            control.xauxatCloseControlSocket()
            throw accepted == nil ? EmbeddedTorError.controlCommandTimeout : EmbeddedTorError.controlRejected
        }
    }

    private func info(_ control: TorController, _ key: String, closeOnFailure: Bool = true) async throws -> String {
        let value: Result<String, EmbeddedTorError> = await withCheckedContinuation { continuation in
            let completion = ControlCompletion<Result<String, EmbeddedTorError>>(continuation)
            let timeout = DispatchWorkItem { completion.resume(.failure(.controlInfoTimeout)) }
            DispatchQueue.global(qos: .userInitiated).asyncAfter(deadline: .now() + controlReplyTimeout, execute: timeout)
            control.sendCommand("GETINFO", arguments: [key], data: nil) { codes, lines, stop in
                // Tor sends 650 status events between command replies. The
                // framework GETINFO helper consumes these as invalid replies.
                guard let code = codes.first?.intValue, code < 600 else { return false }
                let prefix = key + "="
                let result = lines.compactMap { String(data: $0, encoding: .utf8) }.first { $0.hasPrefix(prefix) }
                if code == 250 && result == nil { return false }
                // A query allowed to fail quietly claims only a rejection that
                // names its key, so it cannot take another command's reply.
                if !closeOnFailure, result == nil,
                   !lines.contains(where: { String(data: $0, encoding: .utf8)?.contains(key) == true }) { return false }
                stop.pointee = true
                timeout.cancel()
                if codes.allSatisfy({ $0.intValue == 250 }), let result {
                    completion.resume(.success(String(result.dropFirst(prefix.count))))
                } else {
                    completion.resume(.failure(.controlRejected))
                }
                return true
            }
        }
        do { return try value.get() }
        catch {
            if closeOnFailure { control.xauxatCloseControlSocket() }
            throw error
        }
    }

    private static let reportedReasons: Set<String> = [
        "CONNECTREFUSED", "CONNECTRESET", "TIMEOUT", "NOROUTE", "IOERROR", "RESOURCELIMIT",
        "TLS_ERROR", "IDENTITY", "PT_MISSING", "MISC", "DONE", "CLOCK_SKEW"
    ]
    private static let blockedReasons: Set<String> = ["CONNECTREFUSED", "CONNECTRESET", "TIMEOUT", "NOROUTE"]
    private static let clockSkewHintSeconds: UInt = 1800

    /// Reads only SKEW, REASON, RECOMMENDATION, PROGRESS and COUNT. HOSTID,
    /// HOSTADDR, WARNING, SOURCE, SUMMARY and TAG carry host details or free
    /// text and are never read.
    private func observeReportedCause(type: String, action: String, arguments: [String: String]?) {
        if type == "STATUS_GENERAL", action == "CLOCK_SKEW" {
            guard let skew = arguments?["SKEW"].flatMap({ Int($0) }) else { return }
            let previous = attemptClockSkewSeconds
            if skew.magnitude > previous?.magnitude ?? 0 || previous == nil { attemptClockSkewSeconds = skew }
            // Record the first skew of an attempt, and once more if a later
            // one is the first to reach the hint threshold.
            let crossed = skew.magnitude >= Self.clockSkewHintSeconds
                && (previous?.magnitude ?? 0) < Self.clockSkewHintSeconds
            guard previous == nil || crossed else { return }
            record(.clockSkew, count: max(-100_000, min(100_000, skew / 60)))
        } else if type == "STATUS_CLIENT", action == "BOOTSTRAP", let raw = arguments?["REASON"] {
            let upper = raw.uppercased()
            let reason = Self.reportedReasons.contains(upper) ? upper.lowercased() : "other"
            let warns = arguments?["RECOMMENDATION"]?.uppercased() == "WARN"
            let progress = arguments?["PROGRESS"].flatMap { Int($0) }
            if warns, let progress, progress < 15, Self.blockedReasons.contains(upper) {
                attemptBlockedWarning = true
            }
            // Tor raises this for a skew of about an hour or more seen on a
            // relay connection, where no general CLOCK_SKEW event follows.
            if warns, upper == "CLOCK_SKEW" { attemptClockWarning = true }
            let warnKey = reason + "/warn"
            guard !attemptWarningReasons.contains(reason) || (warns && !attemptWarningReasons.contains(warnKey)) else { return }
            attemptWarningReasons.insert(reason)
            if warns { attemptWarningReasons.insert(warnKey) }
            let count = arguments?["COUNT"].flatMap { Int($0) } ?? 0
            record(.bootstrapWarn, count: max(0, min(100_000, count)),
                   detail: "reason=\(reason) progress=\(max(0, min(100, progress ?? 0)))")
        }
    }

    private func decideFailureHint(for error: Error) {
        guard !Self.keepsOwnMessage(error) else { return }
        // Tor reports a cause when it meets it, not once per attempt, so an
        // attempt without new evidence keeps the hint. A success, going
        // offline, a new network or a clock change withdraws it.
        if attemptClockWarning || (attemptClockSkewSeconds?.magnitude ?? 0) >= Self.clockSkewHintSeconds {
            if failureHint != .clockSkew { failureHint = .clockSkew }
        } else if attemptBlockedWarning, failureHint == nil {
            failureHint = .networkBlocksTor
        }
    }

    /// The user set the clock. Tor reports the skew again if it is still wrong.
    func systemClockChanged() {
        if failureHint == .clockSkew { failureHint = nil }
    }

    /// The text shown for a Tor startup or route failure.
    func failureMessage(for error: Error) -> String {
        guard let failureHint, !Self.keepsOwnMessage(error) else { return error.localizedDescription }
        return failureHint.message
    }

    /// The text for an error raised by the Tor layer, with any hint applied;
    /// nil for any other error, which keeps the caller's own wording.
    func torFailureMessage(for error: Error) -> String? {
        guard error is EmbeddedTorError || error is TorSOCKSProbeError else { return nil }
        return NSLocalizedString(failureMessage(for: error), comment: "Tor connection failure")
    }

    // A cancellation, a stopped runtime and backup protection have their own,
    // more specific outcome that a hint must never replace.
    private static func keepsOwnMessage(_ error: Error) -> Bool {
        if error is CancellationError { return true }
        guard let error = error as? EmbeddedTorError else { return false }
        return error == .processStopped || error == .backupProtection
    }

    private func removeObservers() {
        controller?.removeObserver(statusObserver)
        statusObserver = nil
    }

    private final class ControlCompletion<Value>: @unchecked Sendable {
        private let lock = NSLock()
        private var finished = false
        private let continuation: CheckedContinuation<Value, Never>

        init(_ continuation: CheckedContinuation<Value, Never>) {
            self.continuation = continuation
        }

        func resume(_ value: Value) {
            lock.lock()
            guard !finished else {
                lock.unlock()
                return
            }
            finished = true
            lock.unlock()
            continuation.resume(returning: value)
        }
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

private enum EmbeddedTorError: LocalizedError {
    case backupProtection
    case timeout
    case bootstrapStalled
    case processStopped
    case missingControlPort
    case controlConnection
    case controlTimeout
    case controlSocketTimeout, controlSocketRefused, controlDescriptorLimit, controlCookieTimeout
    case controlCommandTimeout, controlInfoTimeout, controlAuthenticationTimeout
    case controlRejected
    case authentication
    case invalidSocksPort
    case routeNotReady
    case checkFailed
    case circuitReset
    case routeSilent

    var errorDescription: String? {
        switch self {
        case .backupProtection: "XauXat could not protect Tor data from system backup."
        case .timeout: "Tor took too long to start."
        case .bootstrapStalled: "Tor stopped making progress while starting the private connection."
        case .processStopped: "The embedded Tor process stopped. Close XauXat completely and reopen it."
        case .missingControlPort: "Tor did not create its control port."
        case .controlConnection: "XauXat could not connect to Tor locally."
        case .controlTimeout: "Tor did not open its control port in time."
        case .controlSocketTimeout: "The local Tor control socket could not be opened in time."
        case .controlSocketRefused: "Tor refused the local control connection. If refreshing does not help, close XauXat completely and reopen it."
        case .controlDescriptorLimit: "The app could not open another local socket."
        case .controlCookieTimeout: "The local Tor authentication cookie was not available in time."
        case .controlCommandTimeout: "Tor did not answer a local control command in time."
        case .controlInfoTimeout: "Tor did not answer a local status request in time."
        case .controlAuthenticationTimeout: "Tor did not answer local authentication in time."
        case .controlRejected: "Tor rejected a local control request."
        case .authentication: "XauXat could not authenticate with Tor locally."
        case .invalidSocksPort: "Tor did not return a valid local SOCKS port."
        case .routeNotReady: "The managed Tor route is not ready."
        case .checkFailed: "The Tor SOCKS route could not reach a messaging relay."
        case .circuitReset: "Tor could not create a fresh circuit."
        case .routeSilent: "The private connection stopped responding."
        }
    }
}

enum TorSOCKSProbeError: LocalizedError, Equatable {
    enum Stage: String {
        case localSocket = "opening the local Tor SOCKS socket"
        case handshake = "negotiating with the local Tor SOCKS proxy"
        case destination = "connecting through Tor to a messaging relay"

        var diagnosticCode: String {
            switch self {
            case .localSocket: "local_socket"
            case .handshake: "handshake"
            case .destination: "destination"
            }
        }
    }
    case failed(Stage)
    case timedOut(Stage)
    case rejected(UInt8)

    var errorDescription: String? {
        switch self {
        // Fixed sentences, so the opening screen can translate them. The stage
        // and the SOCKS reply are in the diagnostic code.
        case .failed, .timedOut: "The Tor SOCKS route could not reach a messaging relay."
        case .rejected: "Tor could not reach the messaging relay. The network or Tor route may be unavailable."
        }
    }
}

enum TorSOCKSProbe {
    private static let queue = DispatchQueue(label: "chat.xauxat.tor-probe", qos: .userInitiated)

    @MainActor
    static func run(port: UInt16, timeout timeoutInterval: TimeInterval) async throws -> Bool {
        // Enabled SimpleX presets from Operators/Presets.hs. Match the core's
        // preferred onion transport and configured port for preset servers.
        let relays = [
            "beccx4yfxxbvyhqypaavemqurytl6hozr47wfc7uuecacjqdvwpw2xid.onion",
            "jssqzccmrcws6bhmn77vgmhfjmhwlyr3u7puw4erkyoosywgl67slqqd.onion"
        ]
        // Flux preset relays (allPresetServers), a second operator and
        // infrastructure. Race one relay per operator immediately, keeping
        // two initial circuits and two delayed alternatives on slow paths.
        let otherOperatorRelays = [
            "qb4yoanyl4p7o33yrknv4rs6qo7ugeb2tu2zo66sbebezs4cpyosarid.onion",
            "yiqtuh3q4x7hgovkomafsod52wvfjucdljqbbipg5sdssnklgongxbqd.onion"
        ]
        let relayPort: UInt16 = networkSMPWebPortServersDefault.get() == .off ? 5223 : 443
        return try await firstReachable([relays[0], otherOperatorRelays[0]], port: relayPort, through: port,
                                        timeout: timeoutInterval, then: [relays[1], otherOperatorRelays[1]], after: 3)
    }

    static func firstReachable(_ hosts: [String], port: UInt16, through socksPort: UInt16, timeout: TimeInterval,
                               then laterHosts: [String] = [], after delay: TimeInterval = 0) async throws -> Bool {
        try await withThrowingTaskGroup(of: Result<Bool, Error>.self) { group in
            let staged = hosts.map { ($0, 0.0) } + (delay < timeout ? laterHosts.map { ($0, delay) } : [])
            for (host, start) in staged {
                group.addTask {
                    do {
                        if start > 0 { try await Task.sleep(nanoseconds: UInt64(start * 1_000_000_000)) }
                        return .success(try await run(port: socksPort, timeout: timeout - start, host: host, relayPort: port))
                    } catch {
                        return .failure(error)
                    }
                }
            }
            defer { group.cancelAll() }
            var lastError: Error = EmbeddedTorError.checkFailed
            for try await result in group {
                try Task.checkCancellation()
                switch result {
                case .success(true): return true
                case .success(false): break
                case let .failure(error): lastError = error
                }
            }
            throw lastError
        }
    }

    static func run(port: UInt16, timeout timeoutInterval: TimeInterval, host: String, relayPort: UInt16) async throws -> Bool {
        try await open(port: port, timeout: timeoutInterval, host: host, relayPort: relayPort).cancel()
        return true
    }

    /// Opens a tunnel to `host` through Tor's SOCKS port. The caller owns the
    /// returned connection and must cancel it; a failed opening leaves none.
    static func open(port: UInt16, timeout timeoutInterval: TimeInterval, host: String, relayPort: UInt16) async throws -> NWConnection {
        guard let endpointPort = NWEndpoint.Port(rawValue: port) else {
            throw EmbeddedTorError.invalidSocksPort
        }
        let connection = NWConnection(host: "127.0.0.1", port: endpointPort, using: .tcp)
        let expires = DispatchTime.now() + timeoutInterval
        let timeout = DispatchWorkItem { connection.cancel() }
        queue.asyncAfter(deadline: .now() + timeoutInterval, execute: timeout)
        defer { timeout.cancel() }
        var stage = TorSOCKSProbeError.Stage.localSocket
        do {
            return try await withTaskCancellationHandler {
                try Task.checkCancellation()
                try await connect(connection)

                stage = .handshake
                try await send(Data([0x05, 0x01, 0x00]), on: connection)
                guard try await receiveExactly(2, from: connection) == Data([0x05, 0x00]) else {
                    throw TorSOCKSProbeError.failed(.handshake)
                }

                let hostname = Array(host.utf8)
                guard !hostname.isEmpty, hostname.count <= UInt8.max else { throw EmbeddedTorError.checkFailed }
                var request = Data([0x05, 0x01, 0x00, 0x03, UInt8(hostname.count)])
                request.append(contentsOf: hostname)
                request.append(contentsOf: [UInt8(relayPort >> 8), UInt8(truncatingIfNeeded: relayPort)])
                stage = .destination
                try await send(request, on: connection)

                let reply = try await receiveExactly(4, from: connection)
                guard reply[0] == 0x05, reply[2] == 0 else { throw TorSOCKSProbeError.failed(.destination) }
                guard reply[1] == 0x00 else { throw TorSOCKSProbeError.rejected(reply[1]) }
                switch reply[3] {
                case 0x01:
                    _ = try await receiveExactly(6, from: connection)
                case 0x03:
                    let length = Int(try await receiveExactly(1, from: connection)[0])
                    _ = try await receiveExactly(length + 2, from: connection)
                case 0x04:
                    _ = try await receiveExactly(18, from: connection)
                default:
                    throw TorSOCKSProbeError.failed(.destination)
                }

                return connection
            } onCancel: {
                connection.cancel()
            }
        } catch {
            connection.cancel()
            if Task.isCancelled { throw CancellationError() }
            if DispatchTime.now() >= expires { throw TorSOCKSProbeError.timedOut(stage) }
            if let error = error as? TorSOCKSProbeError { throw error }
            throw TorSOCKSProbeError.failed(stage)
        }
    }

    private static func connect(_ connection: NWConnection) async throws {
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            let completion = ConnectionCompletion(continuation)
            connection.stateUpdateHandler = { state in
                switch state {
                case .ready:
                    completion.resume()
                case let .failed(error):
                    completion.resume(throwing: error)
                case .cancelled:
                    completion.resume(throwing: EmbeddedTorError.checkFailed)
                default:
                    break
                }
            }
            connection.start(queue: queue)
        }
    }

    static func send(_ data: Data, on connection: NWConnection) async throws {
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            connection.send(content: data, completion: .contentProcessed { error in
                if let error {
                    continuation.resume(throwing: error)
                } else {
                    continuation.resume()
                }
            })
        }
    }

    /// Reads until the peer closes the stream or `limit` bytes have arrived.
    /// Has no timeout of its own: `forceCancel()` on the connection makes it
    /// throw. A plain `cancel()` ends a pending read like a peer that closed.
    static func receiveAll(from connection: NWConnection, limit: Int) async throws -> Data {
        var data = Data()
        while data.count < limit {
            let (next, ended) = try await receiveChunk(maximum: limit - data.count, from: connection)
            data.append(next)
            if ended { break }
        }
        return data
    }

    private static func receiveChunk(maximum: Int, from connection: NWConnection) async throws -> (data: Data, ended: Bool) {
        try await withCheckedThrowingContinuation { continuation in
            connection.receive(minimumIncompleteLength: 1, maximumLength: maximum) { data, _, isComplete, error in
                if let error {
                    continuation.resume(throwing: error)
                } else if data != nil || isComplete {
                    continuation.resume(returning: (data ?? Data(), isComplete))
                } else {
                    continuation.resume(throwing: EmbeddedTorError.checkFailed)
                }
            }
        }
    }

    private static func receiveExactly(_ count: Int, from connection: NWConnection) async throws -> Data {
        var data = Data()
        while data.count < count {
            let next = try await receive(maximum: count - data.count, from: connection)
            guard !next.isEmpty else { throw EmbeddedTorError.checkFailed }
            data.append(next)
        }
        return data
    }

    private static func receive(maximum: Int, from connection: NWConnection) async throws -> Data {
        try await withCheckedThrowingContinuation { continuation in
            connection.receive(minimumIncompleteLength: 1, maximumLength: maximum) { data, _, _, error in
                if let error {
                    continuation.resume(throwing: error)
                } else if let data {
                    continuation.resume(returning: data)
                } else {
                    continuation.resume(throwing: EmbeddedTorError.checkFailed)
                }
            }
        }
    }

    /// `NWConnection` state callbacks are `@Sendable`. This one-shot box keeps
    /// the checked continuation safe if Network.framework emits several
    /// terminal states, and remains valid when the project moves to Swift 6.
    private final class ConnectionCompletion: @unchecked Sendable {
        private let lock = NSLock()
        private var finished = false
        private let continuation: CheckedContinuation<Void, Error>

        init(_ continuation: CheckedContinuation<Void, Error>) {
            self.continuation = continuation
        }

        func resume(throwing error: Error? = nil) {
            lock.lock()
            guard !finished else {
                lock.unlock()
                return
            }
            finished = true
            lock.unlock()

            if let error {
                continuation.resume(throwing: error)
            } else {
                continuation.resume()
            }
        }
    }
}
