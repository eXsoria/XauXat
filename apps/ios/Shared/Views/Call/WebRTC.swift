//
//  WebRTC.swift
//  SimpleX (iOS)
//
//  Created by Evgeny on 03/05/2022.
//  Copyright © 2022 SimpleX Chat. All rights reserved.
//

import Foundation
import SwiftUI
import XauXatCore
import WebRTC
#if DEBUG
import CryptoKit
#endif

enum XauXatCallTiming {
    static let enabled: Bool = {
        #if DEBUG
        UserDefaults.standard.bool(forKey: "xauxatCallTiming")
        #else
        false
        #endif
    }()

    static func mark(_ stage: String) {
        guard enabled else { return }
        logger.notice("XauXatCallTiming \(stage, privacy: .public)")
    }

    #if DEBUG
    static func exportTransportSnapshot() {
        guard UserDefaults.standard.bool(forKey: "xauxatCallTransportExport") else { return }
        Task.detached(priority: .utility) {
            let query = """
                SELECT json_array(hex(m.shared_msg_id), m.chat_msg_event, m.msg_sent, m.created_at,
                    d.created_at, d.delivery_status, d.updated_at,
                    CASE WHEN m.msg_sent = 0 THEN coalesce(m.broker_ts, d.chat_ts) END,
                    CASE WHEN m.msg_sent = 0 AND json_valid(d.agent_msg_meta)
                         THEN json_extract(d.agent_msg_meta, '$.rcvTs') END)
                FROM messages m LEFT JOIN msg_deliveries d ON m.message_id = d.message_id
                WHERE m.shared_msg_id IS NOT NULL
                  AND m.chat_msg_event IN ('x.call.inv', 'x.call.offer', 'x.call.answer', 'x.call.end')
                  AND julianday(m.created_at) >= julianday('now', '-2 hours')
                ORDER BY m.message_id DESC LIMIT 160
                """
            guard let data = sendSimpleXCmdStr("/sql chat " + query.replacingOccurrences(of: "\n", with: " "), retryNum: 0),
                  let envelope = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
                  let result = envelope["result"] as? [String: Any],
                  let response = result["sQLResult"] as? [String: Any],
                  let rows = response["rows"] as? [String] else {
                mark("transport.snapshot.failed")
                return
            }
            let sanitized = rows.compactMap { row -> [Any]? in
                guard var fields = (try? JSONSerialization.jsonObject(with: Data(row.utf8))) as? [Any],
                      fields.count == 9, let id = fields[0] as? String, !id.isEmpty else { return nil }
                fields[0] = SHA256.hash(data: Data(id.utf8)).prefix(12).map { String(format: "%02x", $0) }.joined()
                return fields
            }
            do {
                let url = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0]
                    .appendingPathComponent("xauxat-call-transport.json")
                let output = try JSONSerialization.data(withJSONObject: sanitized)
                try output.write(to: url, options: .atomic)
                mark("transport.snapshot.rows=\(sanitized.count)")
            } catch {
                mark("transport.snapshot.failed")
            }
        }
    }
    #endif
}

class Call: ObservableObject, Equatable {
    static func == (lhs: Call, rhs: Call) -> Bool {
        lhs.contact.apiId == rhs.contact.apiId
    }

    let callCommand = WebRTCCommandProcessor()
    @Published var webRTCClient: WebRTCClient?
    @Published var localRendererAspectRatio: CGFloat?
    var didConnectWebRTC = false
    var microphoneRequested = true

    func updateMicrophonePermission(_ authorized: Bool) {
        localMediaSources.mic = microphoneRequested && authorized
    }
    var direction: CallDirection
    var contact: Contact
    var callUUID: String?
    var initialCallType: CallMediaType
    let startWithModifiedVoice: Bool
    @Published var localMediaSources: CallMediaSources
    @Published var callState: CallState {
        didSet {
            setupTimeline.record(callState)
            if callState != .waitCapabilities && callState != .invitationSent {
                invitationMonitor?.cancel()
                invitationMonitor = nil
            }
            // A repeated event for the same state is not progress.
            if callState != oldValue { armSetupDeadline() }
        }
    }
    private let setupDeadline = XauXatCallSetupDeadline()

    /// Start the limit of the current setup state. An accepted call waits for
    /// the app's unlock before WebRTC attaches, and that wait is the user's:
    /// nothing is timed until the client exists. Setup is over once audio
    /// connected, whatever a late event does to the state after that.
    func armSetupDeadline() {
        // The limit has no lock of its own. Every write to the call's state in
        // the app is on the main thread; nothing here enforces that.
        guard webRTCClient != nil, !didConnectWebRTC else {
            setupDeadline.cancel()
            return
        }
        setupDeadline.arm(callState) { [weak self] expiry in
            guard let self else { return }
            CallController.shared.endCallAfterSetupExpired(self, expiry)
        }
    }
    let setupTimeline: XauXatCallSetupTimeline
    @Published var invitationDelivery: XauXatInvitationDelivery?
    var invitationMonitor: Task<Void, Never>?
    @Published var localCapabilities: CallCapabilities?
    @Published var peerMediaSources: CallMediaSources = CallMediaSources()
    @Published var sharedKey: String?
    @Published var speakerEnabled = false
    @Published var connectionInfo: ConnectionInfo?
    @Published var connectedAt: Date? = nil
    /// ICE lost its pair after connecting and is waiting for a new relay path.
    @Published var reconnecting = false

    init(
        direction: CallDirection,
        contact: Contact,
        callUUID: String?,
        callState: CallState,
        initialCallType: CallMediaType,
        sharedKey: String? = nil,
        startWithModifiedVoice: Bool = false
    ) {
        self.direction = direction
        self.contact = contact
        self.callUUID = callUUID
        self.setupTimeline = XauXatCallSetupTimeline(direction: direction, state: callState)
        self.callState = callState
        self.initialCallType = initialCallType
        self.startWithModifiedVoice = startWithModifiedVoice
        self.sharedKey = sharedKey
        self.localMediaSources = CallMediaSources(
            mic: AVCaptureDevice.authorizationStatus(for: .audio) == .authorized,
            camera: initialCallType == .video && AVCaptureDevice.authorizationStatus(for: .video) == .authorized)
    }

    var usesCallKit: Bool {
        CallController.useCallKit() && callUUID.flatMap(UUID.init(uuidString:)) != nil
    }
    var encrypted: Bool { get { localEncrypted && sharedKey != nil } }
    private var localEncrypted: Bool { get { localCapabilities?.encryption ?? false } }
    var encryptionStatus: LocalizedStringKey {
        get {
            switch callState {
            case .waitCapabilities: return ""
            case .invitationSent: return localEncrypted ? "e2e encrypted" : "no e2e encryption"
            case .invitationAccepted: return sharedKey == nil ? "contact has no e2e encryption" : "contact has e2e encryption"
            default: return !localEncrypted ? "no e2e encryption" : sharedKey == nil ? "contact has no e2e encryption" : "e2e encrypted"
            }
        }
    }
    var hasVideo: Bool { get { localMediaSources.hasVideo || peerMediaSources.hasVideo } }
}

enum CallDirection: String {
    case incoming
    case outgoing
}

enum CallState: String {
    case waitCapabilities   // outgoing call started
    case invitationSent     // outgoing call - sent invitation
    case invitationAccepted // incoming call started
    case offerSent          // incoming - webrtc started and offer sent
    case offerReceived      // outgoing - webrtc offer received via API
    case answerReceived     // incoming - webrtc answer received via API
    case negotiated         // outgoing - webrtc offer processed and answer sent, incoming - webrtc answer processed
    case connected
    case ended

    var text: LocalizedStringKey {
        switch self {
        case .waitCapabilities: return "starting…"
        case .invitationSent: return "waiting for answer…"
        case .invitationAccepted: return "Preparing audio…"
        case .offerSent: return "Connecting to the other device…"
        case .offerReceived: return "Preparing audio…"
        case .answerReceived: return "Connecting audio…"
        case .negotiated: return "Connecting audio…"
        case .connected: return "connected"
        case .ended: return "ended"
        }
    }

    var isEstablishing: Bool {
        switch self {
        case .invitationAccepted, .offerSent, .offerReceived, .answerReceived, .negotiated: true
        default: false
        }
    }
}

/// Bounds the setup states that nothing else ends.
///
/// An invitation rings until the other device answers or declines, and that
/// signal can be lost: the other device may fail before it can send anything.
/// The states after an answer wait for a message or for WebRTC, which gives
/// up by itself only once ICE is checking. Each state therefore has a limit,
/// restarted on every change, after which the call ends on both devices.
final class XauXatCallSetupDeadline {
    enum Expiry: Equatable { case unanswered, stalled }

    /// The other device does not start presenting an invitation older than
    /// this (the 180 seconds checked wherever an incoming call is reported).
    /// One that is already ringing there stays up, so an answer in the last
    /// seconds can lose to this limit; both devices then end the call.
    static let invitationLifetime: TimeInterval = 180
    /// Three times the 30 seconds given to the slowest single step (starting
    /// the chat for an answer, ICE without a working pair), so each of them
    /// still decides its own phase first.
    static let stallLimit: TimeInterval = 90

    static func limit(for state: CallState) -> (seconds: TimeInterval, expiry: Expiry)? {
        switch state {
        case .invitationSent:
            return (invitationLifetime, .unanswered)
        case .waitCapabilities, .invitationAccepted, .offerSent, .offerReceived, .answerReceived, .negotiated:
            return (stallLimit, .stalled)
        case .connected, .ended:
            return nil
        }
    }

    private let sleep: (TimeInterval) async throws -> Void
    private var task: Task<Void, Never>?

    init(sleep: @escaping (TimeInterval) async throws -> Void = { try await Task.sleep(nanoseconds: UInt64($0 * 1_000_000_000)) }) {
        self.sleep = sleep
    }

    /// Replaces the running limit. `expired` runs on the main actor, and only
    /// if no later `arm` or `cancel` came first.
    func arm(_ state: CallState, expired: @escaping @MainActor (Expiry) -> Void) {
        task?.cancel()
        task = nil
        guard let limit = Self.limit(for: state) else { return }
        task = Task { @MainActor [sleep] in
            do { try await sleep(limit.seconds) } catch { return }
            guard !Task.isCancelled else { return }
            expired(limit.expiry)
        }
    }

    func cancel() {
        task?.cancel()
        task = nil
    }

    deinit { task?.cancel() }
}

// An accepted send command is not a delivery receipt. Observe the actual
// outbound call item, including events that precede the command response.
struct XauXatInvitationDelivery {
    enum Phase: String {
        case queued, relayed, delivered, failed
        var text: LocalizedStringKey {
            switch self {
            case .queued: "Sending call invitation…"
            case .relayed: "Invitation sent. Waiting for delivery confirmation…"
            case .delivered: "Invitation delivered. Waiting for an answer…"
            case .failed: "Call failed"
            }
        }
    }

    let userId: Int64
    let started: Date
    private(set) var itemId: Int64?
    private(set) var phase: Phase = .queued

    init(userId: Int64, started: Date = Date()) {
        self.userId = userId
        self.started = started
    }

    mutating func advance(userId: Int64, itemId: Int64, created: Date, to next: Phase) -> Bool {
        guard self.userId == userId, phase != .delivered, phase != .failed else { return false }
        if let current = self.itemId {
            guard current == itemId else { return false }
        } else {
            // Allow for millisecond precision in decoded item timestamps.
            guard created.timeIntervalSince(started) >= -0.001 else { return false }
            self.itemId = itemId
        }
        guard next != .queued, phase != next else { return false }
        phase = next
        return true
    }
}

enum XauXatMaskFailure: String {
    case graph, voiceProcessing, inputFormat, converter, pitchSetup, pitchRender
    case stealthFormat, stealthModel, stealthSamples, stealthOverrun, stealthProcessing
    case outputFormat, engineStart

    /// The audio graph could not start and is built again by itself.
    var retriesStart: Bool {
        switch self {
        case .graph, .voiceProcessing, .inputFormat, .converter, .outputFormat, .engineStart: true
        default: false
        }
    }
}

/// Keep only the latest call's coarse stages in memory. No contact, call UUID,
/// address, SDP, ICE candidate, key or raw error enters the exported diagnostic.
final class XauXatCallSetupTimeline {
    private static let latestLock = NSLock()
    private static var latest: XauXatCallSetupTimeline?
    private let lock = NSLock()
    private let clock: () -> TimeInterval
    private let startedAt: TimeInterval
    private let direction: CallDirection
    private var setupStartedAt: TimeInterval?
    private var setupFinishedAt: TimeInterval?
    private var lastState: CallState?
    private var events: [String] = []

    init(direction: CallDirection, state: CallState,
         clock: @escaping () -> TimeInterval = { ProcessInfo.processInfo.systemUptime }) {
        self.direction = direction
        self.clock = clock
        self.startedAt = clock()
        record(state)
        Self.latestLock.lock()
        Self.latest = self
        Self.latestLock.unlock()
    }

    func record(_ state: CallState) {
        lock.lock()
        defer { lock.unlock() }
        guard state != lastState else { return }
        let now = clock()
        if state.isEstablishing, setupStartedAt == nil { setupStartedAt = now }
        if state == .connected || state == .ended, setupFinishedAt == nil { setupFinishedAt = now }
        events.append("+\(Int(max(0, now - startedAt)))s \(state.rawValue)")
        if events.count > 24 { events.removeFirst(events.count - 24) }
        lastState = state
    }

    func recordDelivery(_ phase: XauXatInvitationDelivery.Phase) {
        lock.lock()
        defer { lock.unlock() }
        events.append("+\(Int(max(0, clock() - startedAt)))s invitation_\(phase.rawValue)")
        if events.count > 24 { events.removeFirst(events.count - 24) }
    }

    // Cumulative evidence only. A missing WebRTC counter is different from zero.
    struct AudioSample {
        private(set) var sourceEnergy: Bool?
        private(set) var sent: Bool?
        private(set) var received: Bool?
        private(set) var inboundEnergy: Bool?

        mutating func observe(type: String, kind: String?, counter: (String) -> NSNumber?) {
            guard kind == "audio" else { return }
            func positive(_ key: String, _ previous: Bool?) -> Bool? {
                guard let value = counter(key) else { return previous }
                return previous == true || value.doubleValue > 0
            }
            switch type {
            case "media-source": sourceEnergy = positive("totalAudioEnergy", sourceEnergy)
            case "outbound-rtp": sent = positive("packetsSent", sent)
            case "inbound-rtp":
                received = positive("packetsReceived", received)
                inboundEnergy = positive("totalAudioEnergy", inboundEnergy)
            default: break
            }
        }
    }

    func recordAudio(_ sample: AudioSample, engine: Bool?, rendered: Bool?) {
        lock.lock()
        defer { lock.unlock() }
        guard lastState == .connected else { return }
        func flag(_ value: Bool?) -> String { value.map { $0 ? "yes" : "no" } ?? "unknown" }
        events.append("+\(Int(max(0, clock() - startedAt)))s audio"
            + " source_energy=\(flag(sample.sourceEnergy)) rtp_sent=\(flag(sample.sent))"
            + " rtp_received=\(flag(sample.received)) inbound_energy=\(flag(sample.inboundEnergy))"
            + " engine_running=\(flag(engine)) output_rendered=\(flag(rendered))")
        if events.count > 24 { events.removeFirst(events.count - 24) }
    }

    func recordMaskFailure(_ reason: XauXatMaskFailure) {
        lock.lock()
        defer { lock.unlock() }
        guard lastState != .ended else { return }
        events.append("+\(Int(max(0, clock() - startedAt)))s voice_mask_failed=\(reason.rawValue)")
        if events.count > 24 { events.removeFirst(events.count - 24) }
    }

    var elapsedSeconds: Int {
        lock.lock()
        defer { lock.unlock() }
        return elapsedSecondsLocked()
    }

    private func elapsedSecondsLocked() -> Int {
        guard let setupStartedAt else { return 0 }
        return Int(min(86_400, max(0, (setupFinishedAt ?? clock()) - setupStartedAt)))
    }

    var diagnosticText: String {
        lock.lock()
        defer { lock.unlock() }
        return "Call setup (latest call, current app process)\n"
            + "direction=\(direction.rawValue) state=\(lastState?.rawValue ?? "none") setup_elapsed_seconds=\(elapsedSecondsLocked())\n"
            + events.joined(separator: "\n")
    }

    static var latestDiagnosticText: String {
        latestLock.lock()
        let timeline = latest
        latestLock.unlock()
        return timeline?.diagnosticText ?? "Call setup: no calls in this app process"
    }
}

struct WVAPICall: Encodable {
    var corrId: Int? = nil
    var command: WCallCommand
}

struct WVAPIMessage: Equatable, Decodable, Encodable {
    var corrId: Int?
    var resp: WCallResponse
    var command: WCallCommand?
}

struct CallMediaSources: Equatable, Codable {
  var mic: Bool = false
  var camera: Bool = false
  var screenAudio: Bool = false
  var screenVideo: Bool = false

  var hasVideo: Bool { get { camera || screenVideo } }
}

enum WCallCommand: Equatable, Encodable, Decodable {
    case capabilities(media: CallMediaType)
    case start(media: CallMediaType, aesKey: String? = nil, iceServers: [RTCIceServer]? = nil, relay: Bool? = nil)
    case offer(offer: String, iceCandidates: String, media: CallMediaType, aesKey: String? = nil, iceServers: [RTCIceServer]? = nil, relay: Bool? = nil)
    case answer(answer: String, iceCandidates: String)
    case ice(iceCandidates: String, session: String? = nil)
    case media(source: CallMediaSource, enable: Bool)
    case end

    enum CodingKeys: String, CodingKey {
        case type
        case media
        case source
        case aesKey
        case offer
        case answer
        case iceCandidates
        case session
        case enable
        case iceServers
        case relay
    }

    var cmdType: String {
        get {
            switch self {
            case .capabilities: return "capabilities"
            case .start: return "start"
            case .offer: return "offer"
            case .answer: return "answer"
            case .ice: return "ice"
            case .media: return "media"
            case .end: return "end"
            }
        }
    }

    func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        switch self {
        case let .capabilities(media):
            try container.encode("capabilities", forKey: .type)
            try container.encode(media, forKey: .media)
        case let .start(media, aesKey, iceServers, relay):
            try container.encode("start", forKey: .type)
            try container.encode(media, forKey: .media)
            try container.encode(aesKey, forKey: .aesKey)
            try container.encode(iceServers, forKey: .iceServers)
            try container.encode(relay, forKey: .relay)
        case let .offer(offer, iceCandidates, media, aesKey, iceServers, relay):
            try container.encode("offer", forKey: .type)
            try container.encode(offer, forKey: .offer)
            try container.encode(iceCandidates, forKey: .iceCandidates)
            try container.encode(media, forKey: .media)
            try container.encode(aesKey, forKey: .aesKey)
            try container.encode(iceServers, forKey: .iceServers)
            try container.encode(relay, forKey: .relay)
        case let .answer(answer, iceCandidates):
            try container.encode("answer", forKey: .type)
            try container.encode(answer, forKey: .answer)
            try container.encode(iceCandidates, forKey: .iceCandidates)
        case let .ice(iceCandidates, session):
            try container.encode("ice", forKey: .type)
            try container.encode(iceCandidates, forKey: .iceCandidates)
            try container.encodeIfPresent(session, forKey: .session)
        case let .media(source, enable):
            try container.encode("media", forKey: .type)
            try container.encode(source, forKey: .media)
            try container.encode(enable, forKey: .enable)
        case .end:
            try container.encode("end", forKey: .type)
        }
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        let type = try container.decode(String.self, forKey: CodingKeys.type)
        switch type {
        case "capabilities":
            let media = try container.decode(CallMediaType.self, forKey: CodingKeys.media)
            self = .capabilities(media: media)
        case "start":
            let media = try container.decode(CallMediaType.self, forKey: CodingKeys.media)
            let aesKey = try? container.decode(String.self, forKey: CodingKeys.aesKey)
            let iceServers = try container.decode(([RTCIceServer]?).self, forKey: .iceServers)
            let relay = try container.decode((Bool?).self, forKey: .relay)
            self = .start(media: media, aesKey: aesKey, iceServers: iceServers, relay: relay)
        case "offer":
            let offer = try container.decode(String.self, forKey: CodingKeys.offer)
            let iceCandidates = try container.decode(String.self, forKey: CodingKeys.iceCandidates)
            let media = try container.decode(CallMediaType.self, forKey: CodingKeys.media)
            let aesKey = try? container.decode(String.self, forKey: CodingKeys.aesKey)
            let iceServers = try container.decode(([RTCIceServer]?).self, forKey: .iceServers)
            let relay = try container.decode((Bool?).self, forKey: .relay)
            self = .offer(offer: offer, iceCandidates: iceCandidates, media: media, aesKey: aesKey, iceServers: iceServers, relay: relay)
        case "answer":
            let answer = try container.decode(String.self, forKey: CodingKeys.answer)
            let iceCandidates = try container.decode(String.self, forKey: CodingKeys.iceCandidates)
            self = .answer(answer: answer, iceCandidates: iceCandidates)
        case "ice":
            let iceCandidates = try container.decode(String.self, forKey: CodingKeys.iceCandidates)
            self = .ice(iceCandidates: iceCandidates, session: try container.decodeIfPresent(String.self, forKey: .session))
        case "media":
            let source = try container.decode(CallMediaSource.self, forKey: CodingKeys.source)
            let enable = try container.decode(Bool.self, forKey: CodingKeys.enable)
            self = .media(source: source, enable: enable)
        case "end":
            self = .end
        default:
            throw DecodingError.typeMismatch(WCallCommand.self, DecodingError.Context(codingPath: [CodingKeys.type], debugDescription: "cannot decode WCallCommand, unknown type \(type)"))
        }
    }
}


enum WCallResponse: Equatable, Decodable {
    case capabilities(capabilities: CallCapabilities)
    case offer(offer: String, iceCandidates: String, capabilities: CallCapabilities)
    case answer(answer: String, iceCandidates: String)
    case ice(iceCandidates: String, session: String? = nil)
    case connection(state: ConnectionState)
    case connected(connectionInfo: ConnectionInfo)
    case peerMedia(source: CallMediaSource, enabled: Bool)
    case ended
    case ok
    case error(message: String)
    case invalid(type: String)

    enum CodingKeys: String, CodingKey {
        case type
        case capabilities
        case offer
        case answer
        case iceCandidates
        case session
        case state
        case connectionInfo
        case message
        case source
        case enabled
    }

    var respType: String {
        get {
            switch self {
            case .capabilities: return "capabilities"
            case .offer: return "offer"
            case .answer: return "answer"
            case .ice: return "ice"
            case .connection: return "connection"
            case .connected: return "connected"
            case .peerMedia: return "peerMedia"
            case .ended: return "ended"
            case .ok: return "ok"
            case .error: return "error"
            case .invalid: return "invalid"
            }
        }
    }

    init(from decoder: Decoder) throws {
        do {
            let container = try decoder.container(keyedBy: CodingKeys.self)
            let type = try container.decode(String.self, forKey: CodingKeys.type)
            switch type {
            case "capabilities":
                let capabilities = try container.decode(CallCapabilities.self, forKey: CodingKeys.capabilities)
                self = .capabilities(capabilities: capabilities)
            case "offer":
                let offer = try container.decode(String.self, forKey: CodingKeys.offer)
                let iceCandidates = try container.decode(String.self, forKey: CodingKeys.iceCandidates)
                let capabilities = try container.decode(CallCapabilities.self, forKey: CodingKeys.capabilities)
                self = .offer(offer: offer, iceCandidates: iceCandidates, capabilities: capabilities)
            case "answer":
                let answer = try container.decode(String.self, forKey: CodingKeys.answer)
                let iceCandidates = try container.decode(String.self, forKey: CodingKeys.iceCandidates)
                self = .answer(answer: answer, iceCandidates: iceCandidates)
            case "ice":
                let iceCandidates = try container.decode(String.self, forKey: CodingKeys.iceCandidates)
                self = .ice(iceCandidates: iceCandidates, session: try container.decodeIfPresent(String.self, forKey: .session))
            case "connection":
                let state = try container.decode(ConnectionState.self, forKey: CodingKeys.state)
                self = .connection(state: state)
            case "connected":
                let connectionInfo = try container.decode(ConnectionInfo.self, forKey: CodingKeys.connectionInfo)
                self = .connected(connectionInfo: connectionInfo)
            case "peerMedia":
                let source = try container.decode(CallMediaSource.self, forKey: CodingKeys.source)
                let enabled = try container.decode(Bool.self, forKey: CodingKeys.enabled)
                self = .peerMedia(source: source, enabled: enabled)
            case "ended":
                self = .ended
            case "ok":
                self = .ok
            case "error":
                let message = try container.decode(String.self, forKey: CodingKeys.message)
                self = .error(message: message)
            default:
                self = .invalid(type: type)
            }
        } catch {
            self = .invalid(type: "unknown")
        }
    }
}

// This protocol is for debugging
extension WCallResponse: Encodable {
    func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        switch self {
        case .capabilities:
            try container.encode("capabilities", forKey: .type)
        case let .offer(offer, iceCandidates, capabilities):
            try container.encode("offer", forKey: .type)
            try container.encode(offer, forKey: .offer)
            try container.encode(iceCandidates, forKey: .iceCandidates)
            try container.encode(capabilities, forKey: .capabilities)
        case let .answer(answer, iceCandidates):
            try container.encode("answer", forKey: .type)
            try container.encode(answer, forKey: .answer)
            try container.encode(iceCandidates, forKey: .iceCandidates)
        case let .ice(iceCandidates, session):
            try container.encode("ice", forKey: .type)
            try container.encode(iceCandidates, forKey: .iceCandidates)
            try container.encodeIfPresent(session, forKey: .session)
        case let .connection(state):
            try container.encode("connection", forKey: .type)
            try container.encode(state, forKey: .state)
        case let .connected(connectionInfo):
            try container.encode("connected", forKey: .type)
            try container.encode(connectionInfo, forKey: .connectionInfo)
        case let .peerMedia(source, enabled):
            try container.encode("peerMedia", forKey: .type)
            try container.encode(source, forKey: .source)
            try container.encode(enabled, forKey: .enabled)
        case .ended:
            try container.encode("ended", forKey: .type)
        case .ok:
            try container.encode("ok", forKey: .type)
        case let .error(message):
            try container.encode("error", forKey: .type)
            try container.encode(message, forKey: .message)
        case let .invalid(type):
            try container.encode(type, forKey: .type)
        }
    }
}

actor WebRTCCommandProcessor {
    private var client: WebRTCClient? = nil
    private var commands: [WCallCommand] = []
    private var running: Bool = false

    private var finished = false

    func setClient(_ client: WebRTCClient) async {
        guard !finished else { client.endCall(); return }
        guard self.client == nil else { return }
        self.client = client
        await processAllCommands()
    }

    func processCommand(_ command: WCallCommand) async {
        guard !finished else { return }
        commands.append(command)
        await processAllCommands()
    }

    func finish() {
        finished = true
        commands.removeAll()
        if !running {
            client?.endCall()
            client = nil
        }
    }

    private func processAllCommands() async {
        guard !running, let client else { return }
        running = true
        while !finished, let next = commands.firstIndex(where: { shouldRunCommand(client, $0) }) {
            let command = commands.remove(at: next)
            await client.sendCallCommand(command: command)
        }
        running = false
        if finished {
            client.endCall()
            self.client = nil
        }
    }

    func shouldRunCommand(_ client: WebRTCClient, _ c: WCallCommand) -> Bool {
        switch c {
        case .capabilities, .start, .offer, .end: true
        default: client.activeCall != nil
        }
    }
}

struct ConnectionState: Codable, Equatable {
    var connectionState: String
    var iceConnectionState: String
    var iceGatheringState: String
    var signalingState: String
}

struct ConnectionInfo: Codable, Equatable {
    var localCandidate: RTCIceCandidate?
    var remoteCandidate: RTCIceCandidate?

    var text: LocalizedStringKey {
        let local = localCandidate?.candidateType
        let remote = remoteCandidate?.candidateType
        if local == .host && remote == .host {
            return "peer-to-peer"
        } else if local == .relay && remote == .relay {
            return "via relay"
        } else {
            let unknown = NSLocalizedString("unknown", comment: "connection info")
            return "\(local?.rawValue ?? unknown) / \(remote?.rawValue ?? unknown)"
        }
    }
}

// https://developer.mozilla.org/en-US/docs/Web/API/RTCIceCandidate
struct RTCIceCandidate: Codable, Equatable {
    var candidateType: RTCIceCandidateType?
    var `protocol`: String?
    var sdpMid: String?
    var sdpMLineIndex: Int?
    var candidate: String
}

// https://developer.mozilla.org/en-US/docs/Web/API/RTCIceCandidate/type
enum RTCIceCandidateType: String, Codable {
    case host = "host"
    case serverReflexive = "srflx"
    case peerReflexive = "prflx"
    case relay = "relay"
}

// https://developer.mozilla.org/en-US/docs/Web/API/RTCIceServer
struct RTCIceServer: Codable, Equatable {
    var urls: [String]
    var username: String? = nil
    var credential: String? = nil
}

// the servers are expected in this format:
// stuns:stun.simplex.im:443?transport=tcp
func parseRTCIceServer(_ str: String) -> RTCIceServer? {
    var s = replaceScheme(str, "stun:")
    s = replaceScheme(s, "stuns:")
    s = replaceScheme(s, "turn:")
    s = replaceScheme(s, "turns:")
    if let u: URL = URL(string: s),
       let scheme = u.scheme,
       let host = u.host,
       let port = u.port,
       !host.isEmpty, (1...65535).contains(port), u.fragment == nil,
       u.query == nil || u.query == "transport=tcp" || u.query == "transport=udp",
       u.path == "" && (scheme == "stun" || scheme == "stuns" || scheme == "turn" || scheme == "turns")  {
        let query = u.query == nil || u.query == "" ? "" : "?" + (u.query ?? "")
        return RTCIceServer(
            urls: ["\(scheme):\(host):\(port)\(query)"],
            username: u.user,
            credential: u.password
        )
    }
    return nil
}

private func replaceScheme(_ s: String, _ scheme: String) -> String {
    s.starts(with: scheme)
    ? s.replacingOccurrences(of: scheme, with: scheme + "//", options: .anchored, range: nil)
    : s
}

func parseRTCIceServers(_ servers: [String]) -> [RTCIceServer]? {
    var iceServers: [RTCIceServer] = []
    for s in servers {
        if let server = parseRTCIceServer(s) {
            iceServers.append(server)
        } else {
            return nil
        }
    }
    return iceServers.isEmpty ? nil : iceServers
}

func parseCallRelays(_ lines: [String]) -> [RTCIceServer]? {
    guard !lines.isEmpty, Set(lines).count == lines.count,
          let servers = parseRTCIceServers(lines),
          servers.contains(where: { $0.urls.contains { $0.hasPrefix("turn:") || $0.hasPrefix("turns:") } })
    else { return nil }
    return servers
}

func getIceServers() -> [RTCIceServer]? {
    // nil means presets were chosen. An explicitly configured but unusable
    // list must remain distinct, including after a settings import.
    guard let stored = UserDefaults.standard.object(forKey: DEFAULT_WEBRTC_ICE_SERVERS) else { return nil }
    guard let lines = stored as? [String], let relays = parseCallRelays(lines) else { return [] }
    return relays
}
