//
// Created by Avently on 09.02.2023.
// Copyright (c) 2023 SimpleX Chat. All rights reserved.
//
// Spec: spec/services/calls.md

import WebRTC
import LZString
import SwiftUI
import XauXatCore

/// In-call network recovery for one peer connection.
///
/// Keep continual gathering for older peers. Since chat version 22 the
/// original offerer can also signal an ICE restart through call extra info.
struct XauXatIceRecovery {
    struct Actions: Equatable {
        var configureMedia = false
        var reportConnected = false
        var reconnecting = false
        var recoveredAfter: TimeInterval? = nil
        var end = false
    }

    private(set) var everConnected = false
    private var mediaConfigured = false
    private var reconnectingSince: TimeInterval?

    var isReconnecting: Bool { reconnectingSince != nil }

    mutating func handle(_ state: String, now: TimeInterval) -> Actions {
        var actions = Actions()
        switch state {
        case "checking", "connected", "completed":
            // ICE can re-enter checking while recovering. Configuring again
            // would reset the user's speaker choice mid-call. A first observed
            // connected/completed must also install the receiver and audio session.
            if !mediaConfigured {
                mediaConfigured = true
                actions.configureMedia = true
            }
            guard state != "checking" else { break }
            actions.reportConnected = state == "connected" || !everConnected
            everConnected = true
            if let since = reconnectingSince {
                reconnectingSince = nil
                actions.recoveredAfter = max(0, now - since)
                actions.reportConnected = true
            }
        case "disconnected":
            if everConnected, reconnectingSince == nil {
                reconnectingSince = now
                actions.reconnecting = true
            }
        case "failed":
            actions.end = true
        default:
            break
        }
        return actions
    }
}

// Even if the native framework includes related addresses in relay candidates,
// only publish the relay endpoint. SDP and trickle must apply the same policy.
enum XauXatIcePrivacy {
    static func relayCandidate(_ value: String) -> String? {
        guard !value.contains(where: { $0.isNewline }) else { return nil }
        var fields = value.split(separator: " ").map(String.init)
        guard fields.count >= 8, fields[0].hasPrefix("candidate:"), fields[6] == "typ", fields[7] == "relay" else { return nil }
        var i = 8
        while i < fields.count {
            guard i + 1 < fields.count else { return nil }
            switch fields[i] {
            case "raddr": fields[i + 1] = fields[i + 1].contains(":") ? "::" : "0.0.0.0"
            case "rport": fields[i + 1] = "0"
            default: break
            }
            i += 2
        }
        return fields.joined(separator: " ")
    }

    static func relaySDP(_ sdp: String) -> String {
        let lines: [String] = sdp.split(whereSeparator: { $0.isNewline }).compactMap { line in
            if line.hasPrefix("a=candidate:") {
                return relayCandidate(String(line.dropFirst(2))).map { "a=" + $0 }
            }
            if line.hasPrefix("a=remote-candidates:") { return nil }
            if line.hasPrefix("o=") || line.hasPrefix("c=") || line.hasPrefix("a=rtcp:") {
                var fields = line.split(separator: " ").map(String.init)
                // SDP connection lines start with "c=IN", whereas origin and
                // RTCP lines put "IN" in a separate field. Drop unknown layouts.
                if line.hasPrefix("a=rtcp:") {
                    fields[0] = "a=rtcp:9"
                    if fields.count == 1 { return fields[0] }
                }
                let expected = line.hasPrefix("c=") ? 3 : (line.hasPrefix("o=") ? 6 : 4)
                guard fields.count == expected,
                      fields[expected - 3] == (expected == 3 ? "c=IN" : "IN"),
                      ["IP4", "IP6"].contains(fields[expected - 2]) else { return nil }
                fields[expected - 1] = fields[expected - 2] == "IP6" ? "::" : "0.0.0.0"
                return fields.joined(separator: " ")
            }
            return String(line)
        }
        return lines.joined(separator: "\r\n") + "\r\n"
    }
}

// Spec: spec/services/calls.md#WebRTCClient
final class WebRTCClient: NSObject, RTCVideoViewDelegate, RTCFrameEncryptorDelegate, RTCFrameDecryptorDelegate {
    private static let factory: RTCPeerConnectionFactory = {
        RTCInitializeSSL()
        let videoEncoderFactory = RTCDefaultVideoEncoderFactory()
        let videoDecoderFactory = RTCDefaultVideoDecoderFactory()
        videoEncoderFactory.preferredCodec = RTCVideoCodecInfo(name: kRTCVp8CodecName)
        return RTCPeerConnectionFactory(
            encoderFactory: videoEncoderFactory,
            decoderFactory: videoDecoderFactory,
            audioDevice: XauXatRealtimeAudioDevice.shared
        )
    }()
    private static let ivTagBytes: Int = 28
    private static let enableEncryption: Bool = true
    private var chat_ctrl = getChatCtrl()
    #if DEBUG
    private var audioTimingTask: Task<Void, Never>?
    #endif
    // Delegate callbacks arrive on WebRTC's signalling thread.
    private let iceRecoveryLock = NSLock()
    private var iceRecovery = XauXatIceRecovery()
    private weak var iceRecoveryConnection: RTCPeerConnection?

    private func iceRecoveryActions(_ connection: RTCPeerConnection, _ state: String) -> XauXatIceRecovery.Actions {
        iceRecoveryLock.lock()
        defer { iceRecoveryLock.unlock() }
        if iceRecoveryConnection !== connection {
            iceRecovery = XauXatIceRecovery()
            iceRecoveryConnection = connection
        }
        return iceRecovery.handle(state, now: ProcessInfo.processInfo.systemUptime)
    }

    private func publishReconnecting(_ reconnecting: Bool) {
        Task { @MainActor in
            guard let call = ChatModel.shared.activeCall, call.webRTCClient === self,
                  call.reconnecting != reconnecting else { return }
            call.reconnecting = reconnecting
        }
    }

    struct Call {
        var connection: RTCPeerConnection
        var iceCandidates: IceCandidates

        func encodeSession(_ desc: RTCSessionDescription) -> String {
            let sdp = XauXatIcePrivacy.relaySDP(desc.sdp)
            return compressToBase64(input: encodeJSON(CustomRTCSessionDescription(type: desc.type.toSdpType(), sdp: sdp)))
        }

        var localCamera: RTCVideoCapturer?
        var localAudioTrack: RTCAudioTrack?
        var localVideoTrack: RTCVideoTrack?
        var remoteAudioTrack: RTCAudioTrack?
        var remoteVideoTrack: RTCVideoTrack?
        var remoteScreenAudioTrack: RTCAudioTrack?
        var remoteScreenVideoTrack: RTCVideoTrack?
        var device: AVCaptureDevice.Position
        var aesKey: String?
        var frameEncryptor: RTCFrameEncryptor?
        var frameDecryptor: RTCFrameDecryptor?
        var peerHasOldVersion: Bool
    }

    struct NotConnectedCall {
        var audioTrack: RTCAudioTrack?
        var localCameraAndTrack: (RTCVideoCapturer, RTCVideoTrack)?
        var device: AVCaptureDevice.Position = .front
    }

    final class IceCandidates {
        private let lock = NSLock()
        private var candidates: [RTCIceCandidate] = []
        private var holdingRestart = false

        // Keep a single consumer for the whole call. New candidates wait until
        // their restart SDP has been handed to the signalling transport.
        func beginRestart() -> Bool {
            lock.lock()
            defer { lock.unlock() }
            guard !holdingRestart else { return false }
            holdingRestart = true
            return true
        }

        func endRestart() {
            lock.lock()
            holdingRestart = false
            lock.unlock()
            signal()
        }

        private let updates = AsyncStream<Void>.makeStream(bufferingPolicy: .bufferingNewest(1))

        func append(_ candidate: RTCIceCandidate) {
            lock.lock()
            candidates.append(candidate)
            lock.unlock()
            signal()
        }

        func signal() { updates.continuation.yield(()) }
        func finish() { updates.continuation.finish() }

        private func takeBatch() -> [RTCIceCandidate] {
            lock.lock()
            defer { lock.unlock() }
            guard !holdingRestart else { return [] }
            let batch = candidates
            candidates.removeAll()
            return batch
        }

        func initial() async -> [RTCIceCandidate] {
            // Slow TURN gathering must not block SDP. Later candidates travel as call extras.
            let timeout = Task {
                try await Task.sleep(nanoseconds: 750_000_000)
                signal()
            }
            defer { timeout.cancel() }
            var iterator = updates.stream.makeAsyncIterator()
            _ = await iterator.next()
            return takeBatch()
        }

        func sendRemaining(_ send: ([RTCIceCandidate]) async -> Void) async {
            for await _ in updates.stream {
                do { try await Task.sleep(nanoseconds: 100_000_000) } catch { return }
                let batch = takeBatch()
                if !batch.isEmpty { await send(batch) }
            }
        }
    }

    private let rtcAudioSession =  RTCAudioSession.sharedInstance()
    private static let audioQueue = DispatchQueue(label: "pt.exsoria.xauxat.audio")
    private static var nativeAudioActive = false
    private static weak var audioSessionOwner: WebRTCClient?
    private let usesCallKitAudio: Bool
    // Serialized on audioQueue. Each app activation is balanced once, even across consecutive calls.
    private static var activatedAudioSession = false
    private let captureLock = NSLock()
    private weak var ownedAudioTrack: RTCAudioTrack?
    private var captureEnded = false
    private var captureAllowed = true
    private var sendCallResponse: (WVAPIMessage) async -> Void
    var activeCall: Call?
    var notConnectedCall: NotConnectedCall?
    private var localRendererAspectRatio: Binding<CGFloat?>

    var cameraRenderers: [RTCVideoRenderer] = []
    var screenRenderers: [RTCVideoRenderer] = []

    @available(*, unavailable)
    override init() {
        fatalError("Unimplemented")
    }

    required init(_ sendCallResponse: @escaping (WVAPIMessage) async -> Void, _ localRendererAspectRatio: Binding<CGFloat?>, usesCallKitAudio: Bool) {
        self.usesCallKitAudio = usesCallKitAudio
        self.sendCallResponse = sendCallResponse
        self.localRendererAspectRatio = localRendererAspectRatio
        super.init()
        claimAudioSession()
    }

    private func claimAudioSession() {
        Self.audioQueue.async {
            Self.audioSessionOwner = self
            self.rtcAudioSession.useManualAudio = self.usesCallKitAudio
            self.rtcAudioSession.isAudioEnabled = !self.usesCallKitAudio || Self.nativeAudioActive
            if self.usesCallKitAudio { self.releaseAppAudioActivation() }
        }
    }

    static var callKitAudioActive: Bool { audioQueue.sync { nativeAudioActive } }

    static func callKitAudioChanged(_ session: AVAudioSession, active: Bool) -> Bool {
        audioQueue.sync {
            let rtc = RTCAudioSession.sharedInstance()
            if nativeAudioActive != active {
                nativeAudioActive = active
                if active { rtc.audioSessionDidActivate(session) } else { rtc.audioSessionDidDeactivate(session) }
            }
            guard audioSessionOwner?.usesCallKitAudio != false else { return false }
            rtc.isAudioEnabled = active
            return true
        }
    }

    let defaultIceServers: [WebRTC.RTCIceServer] = [
        WebRTC.RTCIceServer(urlStrings: ["stuns:stun.simplex.im:443"]),
        //WebRTC.RTCIceServer(urlStrings: ["turns:turn.simplex.im:443?transport=udp"], username: "private2", credential: "Hxuq2QxUjnhj96Zq2r4HjqHRj"),
        WebRTC.RTCIceServer(urlStrings: ["turns:turn.simplex.im:443?transport=tcp"], username: "private2", credential: "Hxuq2QxUjnhj96Zq2r4HjqHRj"),
    ]

    // Spec: spec/services/calls.md#initializeCall
    func initializeCall(_ iceServers: [WebRTC.RTCIceServer]?, _ mediaType: CallMediaType, _ aesKey: String?, _ relay: Bool?) -> Call? {
        guard iceServers?.isEmpty != true, let connection = createPeerConnection(iceServers ?? defaultIceServers, relay) else { return nil }
        guard case .relay = connection.configuration.iceTransportPolicy else {
            connection.close()
            return nil
        }
        connection.delegate = self
        let device = notConnectedCall?.device ?? .front
        var localCamera: RTCVideoCapturer? = nil
        var localAudioTrack: RTCAudioTrack? = nil
        var localVideoTrack: RTCVideoTrack? = nil
        if let localCameraAndTrack = notConnectedCall?.localCameraAndTrack {
            (localCamera, localVideoTrack) = localCameraAndTrack
        } else if notConnectedCall == nil && mediaType == .video {
            (localCamera, localVideoTrack) = createVideoTrackAndStartCapture(device)
        }
        if let audioTrack = notConnectedCall?.audioTrack {
            localAudioTrack = audioTrack
        } else if notConnectedCall == nil {
            localAudioTrack = createAudioTrack()
        }
        notConnectedCall?.localCameraAndTrack = nil
        notConnectedCall?.audioTrack = nil

        var frameEncryptor: RTCFrameEncryptor? = nil
        var frameDecryptor: RTCFrameDecryptor? = nil
        if aesKey != nil {
            let encryptor = RTCFrameEncryptor.init(sizeChange: Int32(WebRTCClient.ivTagBytes))
            encryptor.delegate = self
            frameEncryptor = encryptor

            let decryptor = RTCFrameDecryptor.init(sizeChange: -Int32(WebRTCClient.ivTagBytes))
            decryptor.delegate = self
            frameDecryptor = decryptor
        }
        return Call(
            connection: connection,
            iceCandidates: IceCandidates(),
            localCamera: localCamera,
            localAudioTrack: localAudioTrack,
            localVideoTrack: localVideoTrack,
            device: device,
            aesKey: aesKey,
            frameEncryptor: frameEncryptor,
            frameDecryptor: frameDecryptor,
            peerHasOldVersion: false
        )
    }

    // Spec: spec/services/calls.md#createPeerConnection
    func createPeerConnection(_ iceServers: [WebRTC.RTCIceServer], _ relay: Bool?) -> RTCPeerConnection? {
        let constraints = RTCMediaConstraints(mandatoryConstraints: nil,
            optionalConstraints: ["DtlsSrtpKeyAgreement": kRTCMediaConstraintsValueTrue])

        guard let connection = WebRTCClient.factory.peerConnection(
            with: getCallConfig(iceServers, relay),
            constraints: constraints, delegate: nil
        )
        else {
            return nil
        }
        return connection
    }

    func getCallConfig(_ iceServers: [WebRTC.RTCIceServer], _ relay: Bool?) -> RTCConfiguration {
        let config = RTCConfiguration()
        config.iceServers = iceServers
        config.sdpSemantics = .unifiedPlan
        config.continualGatheringPolicy = .gatherContinually
        config.iceTransportPolicy = .relay
        // Allows to wait 30 sec before `failing` connection if the answer from remote side is not received in time
        config.iceInactiveTimeout = 30_000
        return config
    }

    // Spec: spec/services/calls.md#addIceCandidates
    func addIceCandidates(_ connection: RTCPeerConnection, _ remoteIceCandidates: [RTCIceCandidate]) {
        remoteIceCandidates.forEach { candidate in
            connection.add(candidate.toWebRTCCandidate()) { error in
                if error != nil {
                    logger.error("ICE candidate rejected")
                }
            }
        }
    }

    // Spec: spec/services/calls.md#sendCallCommand
    func sendCallCommand(command: WCallCommand) async {
        var resp: WCallResponse? = nil
        let pc = activeCall?.connection
        switch command {
        case let .capabilities(media): // outgoing
            let localCameraAndTrack: (RTCVideoCapturer, RTCVideoTrack)? = media == .video
            ? createVideoTrackAndStartCapture(.front)
            : nil
            notConnectedCall = NotConnectedCall(audioTrack: createAudioTrack(), localCameraAndTrack: localCameraAndTrack, device: .front)
            resp = .capabilities(capabilities: CallCapabilities(encryption: WebRTCClient.enableEncryption))
        case let .start(media: media, aesKey, iceServers, relay): // incoming
            logger.debug("starting incoming call - create webrtc session")
            if activeCall != nil { endCall() }
            let encryption = WebRTCClient.enableEncryption
            guard let call = initializeCall((iceServers ?? getIceServers())?.toWebRTCIceServers(), media, encryption ? aesKey : nil, relay) else {
                resp = .error(message: String(localized: "Call unavailable. Check your TURN relay in Privacy & Security."))
                break
            }
            activeCall = call
            setupLocalTracks(true, call)
            let (offer, error) = await call.connection.offer()
            if let offer = offer {
                setupEncryptionForLocalTracks(call)
                resp = .offer(
                    offer: call.encodeSession(offer),
                    iceCandidates: compressToBase64(input: encodeJSON(await call.iceCandidates.initial())),
                    capabilities: CallCapabilities(encryption: encryption)
                )
            } else {
                resp = .error(message: "offer error: \(error?.localizedDescription ?? "unknown error")")
            }
        case let .offer(offer, iceCandidates, media, aesKey, iceServers, relay): // outgoing
            if activeCall != nil {
                // A repeated offer for the session in progress. Failing it
                // would end a call that is already being set up.
                logger.debug("accept: call already started, ignoring the repeated offer")
            } else if !WebRTCClient.enableEncryption && aesKey != nil {
                resp = .error(message: "accept: encryption is not supported")
            } else if let offer: CustomRTCSessionDescription = decodeJSON(decompressFromBase64(input: offer)),
                      let remoteIceCandidates: [RTCIceCandidate] = decodeJSON(decompressFromBase64(input: iceCandidates)) {
                guard let call = initializeCall((iceServers ?? getIceServers())?.toWebRTCIceServers(), media, WebRTCClient.enableEncryption ? aesKey : nil, relay) else {
                    resp = .error(message: String(localized: "Call unavailable. Check your TURN relay in Privacy & Security."))
                    break
                }
                activeCall = call
                let pc = call.connection
                if let type = offer.type, let sdp = offer.sdp {
                    if (try? await pc.setRemoteDescription(RTCSessionDescription(type: type.toWebRTCSdpType(), sdp: sdp))) != nil {
                        setupLocalTracks(false, call)
                        setupEncryptionForLocalTracks(call)
                        pc.transceivers.forEach { transceiver in
                            transceiver.setDirection(.sendRecv, error: nil)
                        }
                        await adaptToOldVersion(pc.transceivers.count <= 2)
                        let (answer, error) = await pc.answer()
                        if let answer = answer {
                            self.addIceCandidates(pc, remoteIceCandidates)
                            resp = .answer(
                                answer: call.encodeSession(answer),
                                iceCandidates: compressToBase64(input: encodeJSON(await call.iceCandidates.initial()))
                            )
                        } else {
                            resp = .error(message: "answer error: \(error?.localizedDescription ?? "unknown error")")
                        }
                    } else {
                        resp = .error(message: "accept: remote description is not set")
                    }
                } else {
                    resp = .error(message: "accept: incomplete offer")
                }
            } else {
                resp = .error(message: "accept: invalid offer")
            }
        case let .answer(answer, iceCandidates): // incoming
            if pc == nil {
                resp = .error(message: "answer: call not started")
            } else if pc?.localDescription == nil {
                resp = .error(message: "answer: local description is not set")
            } else if pc?.remoteDescription != nil {
                // A repeated answer for the session in progress.
                logger.debug("answer: remote description already set, ignoring the repeated answer")
            } else if let answer: CustomRTCSessionDescription = decodeJSON(decompressFromBase64(input: answer)),
                      let remoteIceCandidates: [RTCIceCandidate] = decodeJSON(decompressFromBase64(input: iceCandidates)),
                      let type = answer.type, let sdp = answer.sdp,
                      let pc = pc {
                if (try? await pc.setRemoteDescription(RTCSessionDescription(type: type.toWebRTCSdpType(), sdp: sdp))) != nil {
                    var currentDirection: RTCRtpTransceiverDirection = .sendOnly
                    pc.transceivers[2].currentDirection(&currentDirection)
                    await adaptToOldVersion(currentDirection == .sendOnly)
                    addIceCandidates(pc, remoteIceCandidates)
                    resp = .ok
                } else {
                    resp = .error(message: "answer: remote description is not set")
                }
            } else {
                resp = .error(message: "answer: invalid answer")
            }
        case let .ice(iceCandidates, session):
            if let pc = pc,
               let remoteIceCandidates: [RTCIceCandidate] = decodeJSON(decompressFromBase64(input: iceCandidates)) {
                if let session {
                    resp = await receiveRestart(pc, session: session, candidates: remoteIceCandidates)
                } else {
                    addIceCandidates(pc, remoteIceCandidates)
                    resp = .ok
                }
            } else {
                resp = .error(message: "ice: call not started")
            }
        case let .media(source, enable):
            if activeCall == nil {
                resp = .error(message: "media: call not started")
            } else {
                await enableMedia(source, enable)
                resp = .ok
            }
        case .end:
            // TODO possibly, endCall should be called before returning .ok
            await sendCallResponse(.init(corrId: nil, resp: .ok, command: command))
            endCall()
        }
        if let resp = resp {
            await sendCallResponse(.init(corrId: nil, resp: resp, command: command))
        }
    }

    func sendRemainingIceCandidates(_ localCandidates: IceCandidates) async {
        guard activeCall?.iceCandidates === localCandidates else { return }
        await localCandidates.sendRemaining { candidates in
            guard self.activeCall?.iceCandidates === localCandidates else { return }
            await self.sendCallResponse(.init(
                corrId: nil,
                resp: .ice(iceCandidates: compressToBase64(input: encodeJSON(candidates))),
                command: nil))
        }
    }

    private func recovering(_ pc: RTCPeerConnection) -> Bool {
        iceRecoveryLock.lock()
        defer { iceRecoveryLock.unlock() }
        return iceRecoveryConnection === pc && iceRecovery.isReconnecting
    }

    // The device which originated the initial SDP offer owns all restarts.
    // The initial caller in SimpleX is the SDP answerer.
    @MainActor
    private func restartIce(_ pc: RTCPeerConnection) async {
        guard let call = activeCall, call.connection === pc, recovering(pc),
              let owner = ChatModel.shared.activeCall, owner.webRTCClient === self,
              owner.contact.callReconnectSupported, pc.localDescription?.type == .offer,
              pc.signalingState == .stable, call.iceCandidates.beginRestart() else { return }
        defer { call.iceCandidates.endRestart() }
        let (offer, _) = await pc.offer(iceRestart: true)
        guard let offer, activeCall?.connection === pc else { return }
        await sendRestart(call, offer)
    }

    @MainActor
    private func receiveRestart(_ pc: RTCPeerConnection, session: String, candidates: [RTCIceCandidate]) async -> WCallResponse {
        guard let call = activeCall, call.connection === pc,
              let owner = ChatModel.shared.activeCall, owner.webRTCClient === self,
              owner.contact.callReconnectSupported,
              let desc: CustomRTCSessionDescription = decodeJSON(decompressFromBase64(input: session)),
              let type = desc.type, let sdp = desc.sdp else { return .error(message: "ice: invalid session") }
        let remote = RTCSessionDescription(type: type.toWebRTCSdpType(), sdp: sdp)
        if type == .offer && pc.localDescription?.type == .answer && pc.signalingState == .stable {
            guard call.iceCandidates.beginRestart() else { return .ok }
            defer { call.iceCandidates.endRestart() }
            guard (try? await pc.setRemoteDescription(remote)) != nil, activeCall?.connection === pc else {
                return .error(message: "ice: remote restart offer rejected")
            }
            let (answer, _) = await pc.answer()
            guard let answer, activeCall?.connection === pc else { return .error(message: "ice: restart answer failed") }
            addIceCandidates(pc, candidates)
            await sendRestart(call, answer)
        } else if type == .answer && pc.signalingState == .haveLocalOffer && pc.remoteDescription != nil {
            guard (try? await pc.setRemoteDescription(remote)) != nil, activeCall?.connection === pc else {
                return .error(message: "ice: remote restart answer rejected")
            }
            addIceCandidates(pc, candidates)
        }
        return .ok
    }

    private func sendRestart(_ call: Call, _ description: RTCSessionDescription) async {
        guard activeCall?.connection === call.connection else { return }
        // Trickle follows through the existing stream as soon as the SDP is queued.
        await sendCallResponse(.init(corrId: nil, resp: .ice(
            iceCandidates: compressToBase64(input: "[]"), session: call.encodeSession(description)
        ), command: nil))
    }

    func setupMuteUnmuteListener(_ transceiver: RTCRtpTransceiver, _ track: RTCMediaStreamTrack) {
        // logger.log("Setting up mute/unmute listener in the call without encryption for mid = \(transceiver.mid)")
        Task {
            var lastBytesReceived: Int64 = 0
            // muted initially
            var mutedSeconds = 4
            while let call = self.activeCall, transceiver.receiver.track?.readyState == .live {
                let stats: RTCStatisticsReport = await call.connection.statistics(for: transceiver.receiver)
                let stat = stats.statistics.values.first(where: { stat in stat.type == "inbound-rtp"})
                if let stat {
                    //logger.debug("Stat \(stat.debugDescription)")
                    let bytes = stat.values["bytesReceived"] as! Int64
                    if bytes <= lastBytesReceived {
                        mutedSeconds += 1
                        if mutedSeconds == 3 {
                            await MainActor.run {
                                self.onMediaMuteUnmute(transceiver.mid, true)
                            }
                        }
                    } else {
                        if mutedSeconds >= 3 {
                            await MainActor.run {
                                self.onMediaMuteUnmute(transceiver.mid, false)
                            }
                        }
                        lastBytesReceived = bytes
                        mutedSeconds = 0
                    }
                }
                try? await Task.sleep(nanoseconds: 1000_000000)
            }
        }
    }

    @MainActor
    func onMediaMuteUnmute(_ transceiverMid: String?, _ mute: Bool) {
        guard let activeCall = ChatModel.shared.activeCall, activeCall.webRTCClient === self else { return }
        let source = mediaSourceFromTransceiverMid(transceiverMid)
        logger.log("Mute/unmute \(source.rawValue) track = \(mute) with mid = \(transceiverMid ?? "nil")")
        if source == .mic && activeCall.peerMediaSources.mic == mute {
            activeCall.peerMediaSources.mic = !mute
        } else if (source == .camera && activeCall.peerMediaSources.camera == mute) {
            activeCall.peerMediaSources.camera = !mute
        } else if (source == .screenAudio && activeCall.peerMediaSources.screenAudio == mute) {
            activeCall.peerMediaSources.screenAudio = !mute
        } else if (source == .screenVideo && activeCall.peerMediaSources.screenVideo == mute) {
            activeCall.peerMediaSources.screenVideo = !mute
        }
    }

    // Spec: spec/services/calls.md#enableMedia
    @MainActor
    func enableMedia(_ source: CallMediaSource, _ enable: Bool) {
        logger.debug("WebRTCClient: enabling media \(source.rawValue) \(enable)")
        if source == .camera {
            setCameraEnabled(enable)
        } else if ChatModel.shared.activeCall?.microphoneRequested == enable {
            setAudioEnabled(enable)
        }
    }

    @MainActor
    func adaptToOldVersion(_ peerHasOldVersion: Bool) {
        guard ChatModel.shared.activeCall?.webRTCClient === self else { return }
        activeCall?.peerHasOldVersion = peerHasOldVersion
        if peerHasOldVersion {
            logger.debug("The peer has an old version. Remote audio track is nil = \(self.activeCall?.remoteAudioTrack == nil), video = \(self.activeCall?.remoteVideoTrack == nil)")
            onMediaMuteUnmute("0", false)
            if activeCall?.remoteVideoTrack != nil {
                onMediaMuteUnmute("1", false)
            }
            if ChatModel.shared.activeCall?.localMediaSources.camera == true && ChatModel.shared.activeCall?.peerMediaSources.camera == false {
                logger.debug("Stopping video track for the old version")
                activeCall?.connection.senders[1].track = nil
                ChatModel.shared.activeCall?.localMediaSources.camera = false
                (activeCall?.localCamera as? RTCCameraVideoCapturer)?.stopCapture()
                activeCall?.localCamera = nil
                activeCall?.localVideoTrack = nil
            }
        }
    }

    func addLocalRenderer(_ renderer: RTCEAGLVideoView) {
        if let activeCall {
            if let track = activeCall.localVideoTrack {
                track.add(renderer)
            }
        } else if let notConnectedCall {
            if let track = notConnectedCall.localCameraAndTrack?.1 {
                track.add(renderer)
            }
        }
        // To get width and height of a frame, see videoView(videoView:, didChangeVideoSize)
        renderer.delegate = self
    }

    func removeLocalRenderer(_ renderer: RTCEAGLVideoView) {
        if let activeCall {
            if let track = activeCall.localVideoTrack {
                track.remove(renderer)
            }
        } else if let notConnectedCall {
            if let track = notConnectedCall.localCameraAndTrack?.1 {
                track.remove(renderer)
            }
        }
        renderer.delegate = nil
    }

    func videoView(_ videoView: RTCVideoRenderer, didChangeVideoSize size: CGSize) {
        guard size.height > 0 else { return }
        localRendererAspectRatio.wrappedValue = size.width / size.height
    }

    // Spec: spec/services/calls.md#setupLocalTracks
    func setupLocalTracks(_ incomingCall: Bool, _ call: Call) {
        let pc = call.connection
        let transceivers = call.connection.transceivers
        let audioTrack = call.localAudioTrack
        let videoTrack = call.localVideoTrack

        if incomingCall {
            let micCameraInit = RTCRtpTransceiverInit()
            // streamIds required for old versions which adds tracks from stream, not from track property
            micCameraInit.streamIds = ["micCamera"]

            let screenAudioVideoInit = RTCRtpTransceiverInit()
            screenAudioVideoInit.streamIds = ["screenAudioVideo"]

            // incoming call, no transceivers yet. But they should be added in order: mic, camera, screen audio, screen video
            // mid = 0, mic
            if let audioTrack {
                pc.addTransceiver(with: audioTrack, init: micCameraInit)
            } else {
                pc.addTransceiver(of: .audio, init: micCameraInit)
            }
            // mid = 1, camera
            if let videoTrack {
                pc.addTransceiver(with: videoTrack, init: micCameraInit)
            } else {
                pc.addTransceiver(of: .video, init: micCameraInit)
            }
            // mid = 2, screenAudio
            pc.addTransceiver(of: .audio, init: screenAudioVideoInit)
            // mid = 3, screenVideo
            pc.addTransceiver(of: .video, init: screenAudioVideoInit)
        } else {
            // new version
            if transceivers.count > 2 {
                // Outgoing call. All transceivers are ready. Don't addTrack() because it will create new transceivers, replace existing (nil) tracks
                transceivers
                    .first(where: { elem in mediaSourceFromTransceiverMid(elem.mid) == .mic })?
                    .sender.track = audioTrack
                transceivers
                    .first(where: { elem in mediaSourceFromTransceiverMid(elem.mid) == .camera })?
                    .sender.track = videoTrack
            } else {
                // old version, only two transceivers
                if let audioTrack {
                    pc.add(audioTrack, streamIds: ["micCamera"])
                } else {
                    // it's important to have any track in order to be able to turn it on again (currently it's off)
                    let sender = pc.add(createAudioTrack(), streamIds: ["micCamera"])
                    sender?.track = nil
                }
                if let videoTrack {
                    pc.add(videoTrack, streamIds: ["micCamera"])
                } else {
                    // it's important to have any track in order to be able to turn it on again (currently it's off)
                    let localVideoSource = WebRTCClient.factory.videoSource()
                    let localVideoTrack = WebRTCClient.factory.videoTrack(with: localVideoSource, trackId: "video0")
                    let sender = pc.add(localVideoTrack, streamIds: ["micCamera"])
                    sender?.track = nil
                }
            }
        }
    }

    func mediaSourceFromTransceiverMid(_ mid: String?) -> CallMediaSource {
        switch mid {
        case "0":
            return .mic
        case "1":
            return .camera
        case "2":
            return .screenAudio
        case "3":
            return .screenVideo
        default:
            return .unknown
        }
    }

    // Should be called after local description set
    // Spec: spec/services/calls.md#setupEncryptionForLocalTracks
    func setupEncryptionForLocalTracks(_ call: Call) {
        if let encryptor = call.frameEncryptor {
            call.connection.senders.forEach { $0.setRtcFrameEncryptor(encryptor) }
        }
    }

    func frameDecryptor(_ decryptor: RTCFrameDecryptor, mediaType: RTCRtpMediaType, withFrame encrypted: Data) -> Data? {
        guard encrypted.count > 0 else { return nil }
        if var key: [CChar] = activeCall?.aesKey?.cString(using: .utf8),
           let pointer: UnsafeMutableRawPointer = malloc(encrypted.count) {
            memcpy(pointer, (encrypted as NSData).bytes, encrypted.count)
            let isKeyFrame = encrypted[0] & 1 == 0
            let clearTextBytesSize = mediaType.rawValue == 0 ? 1 : isKeyFrame ? 10 : 3
            logCrypto("decrypt", chat_decrypt_media(&key, pointer.advanced(by: clearTextBytesSize), Int32(encrypted.count - clearTextBytesSize)))
            return Data(bytes: pointer, count: encrypted.count - WebRTCClient.ivTagBytes)
        } else {
            return nil
        }
    }

    func frameEncryptor(_ encryptor: RTCFrameEncryptor, mediaType: RTCRtpMediaType, withFrame unencrypted: Data) -> Data? {
        guard unencrypted.count > 0 else { return nil }
        if var key: [CChar] = activeCall?.aesKey?.cString(using: .utf8),
           let pointer: UnsafeMutableRawPointer = malloc(unencrypted.count + WebRTCClient.ivTagBytes) {
            memcpy(pointer, (unencrypted as NSData).bytes, unencrypted.count)
            let isKeyFrame = unencrypted[0] & 1 == 0
            let clearTextBytesSize = mediaType.rawValue == 0 ? 1 : isKeyFrame ? 10 : 3
            logCrypto("encrypt", chat_encrypt_media(chat_ctrl, &key, pointer.advanced(by: clearTextBytesSize), Int32(unencrypted.count + WebRTCClient.ivTagBytes - clearTextBytesSize)))
            return Data(bytes: pointer, count: unencrypted.count + WebRTCClient.ivTagBytes)
        } else {
            return nil
        }
    }

    private func logCrypto(_ op: String, _ r: UnsafeMutablePointer<CChar>?) {
        if let r = r {
            let err = fromCString(r)
            if err != "" {
                logger.error("\(op) error: \(err)")
//            } else {
//                logger.debug("\(op) ok")
            }
        }
    }

    func addRemoteCameraRenderer(_ renderer: RTCVideoRenderer) {
        if activeCall?.remoteVideoTrack != nil {
            activeCall?.remoteVideoTrack?.add(renderer)
        } else {
            cameraRenderers.append(renderer)
        }
    }

    func removeRemoteCameraRenderer(_ renderer: RTCVideoRenderer) {
        if activeCall?.remoteVideoTrack != nil {
            activeCall?.remoteVideoTrack?.remove(renderer)
        } else {
            cameraRenderers.removeAll(where: { $0.isEqual(renderer) })
        }
    }

    func addRemoteScreenRenderer(_ renderer: RTCVideoRenderer) {
        if activeCall?.remoteScreenVideoTrack != nil {
            activeCall?.remoteScreenVideoTrack?.add(renderer)
        } else {
            screenRenderers.append(renderer)
        }
    }

    func removeRemoteScreenRenderer(_ renderer: RTCVideoRenderer) {
        if activeCall?.remoteScreenVideoTrack != nil {
            activeCall?.remoteScreenVideoTrack?.remove(renderer)
        } else {
            screenRenderers.removeAll(where: { $0.isEqual(renderer) })
        }
    }

    // Spec: spec/services/calls.md#startCaptureLocalVideo
    func startCaptureLocalVideo(_ device: AVCaptureDevice.Position?, _ capturer: RTCVideoCapturer?) {
#if targetEnvironment(simulator)
        guard
            let capturer = (activeCall?.localCamera ?? notConnectedCall?.localCameraAndTrack?.0) as? RTCFileVideoCapturer
        else {
            logger.error("Unable to work with a file capturer")
            return
        }
        capturer.stopCapture()
        // Drag video file named `video.mp4` to `sounds` directory in the project from any other path in filesystem
        capturer.startCapturing(fromFileNamed: "sounds/video.mp4")
#else
        guard
            let capturer = capturer as? RTCCameraVideoCapturer,
            let camera = (RTCCameraVideoCapturer.captureDevices().first { $0.position == device })
        else {
            logger.error("Unable to find a camera or local track")
            return
        }

        let supported = RTCCameraVideoCapturer.supportedFormats(for: camera)
        let height: (AVCaptureDevice.Format) -> Int32 = { (format: AVCaptureDevice.Format) in CMVideoFormatDescriptionGetDimensions(format.formatDescription).height }
        let format = supported.first(where: { height($0) == 1280 })
                    ?? supported.first(where: { height($0) >= 480 && height($0) < 1280 })
                    ?? supported.first(where: { height($0) > 1280 })
        guard
            let format = format,
            let fps = format.videoSupportedFrameRateRanges.max(by: { $0.maxFrameRate < $1.maxFrameRate })
        else {
            logger.error("Unable to find any format for camera or to choose FPS")
            return
        }

        logger.debug("Format for camera is \(format.description)")

        capturer.stopCapture()
        capturer.startCapture(with: camera,
            format: format,
            fps: Int(min(24, fps.maxFrameRate)))
#endif
    }

    private func createAudioTrack() -> RTCAudioTrack {
        let audioConstrains = RTCMediaConstraints(mandatoryConstraints: nil, optionalConstraints: nil)
        let audioSource = WebRTCClient.factory.audioSource(with: audioConstrains)
        let audioTrack = WebRTCClient.factory.audioTrack(with: audioSource, trackId: "audio0")
        captureLock.lock()
        defer { captureLock.unlock() }
        ownedAudioTrack?.isEnabled = false
        audioTrack.isEnabled = !captureEnded && captureAllowed
        ownedAudioTrack = audioTrack
        return audioTrack
    }

    func setCaptureAllowed(_ allowed: Bool) {
        captureLock.lock()
        defer { captureLock.unlock() }
        captureAllowed = allowed
        ownedAudioTrack?.isEnabled = !captureEnded && allowed
    }

    func stopSendingAudio() {
        captureLock.lock()
        defer { captureLock.unlock() }
        captureEnded = true
        ownedAudioTrack?.isEnabled = false
    }

    private func createVideoTrackAndStartCapture(_ device: AVCaptureDevice.Position) -> (RTCVideoCapturer, RTCVideoTrack) {
        let localVideoSource = WebRTCClient.factory.videoSource()

        #if targetEnvironment(simulator)
        let localCamera = RTCFileVideoCapturer(delegate: localVideoSource)
        #else
        let localCamera = RTCCameraVideoCapturer(delegate: localVideoSource)
        #endif

        let localVideoTrack = WebRTCClient.factory.videoTrack(with: localVideoSource, trackId: "video0")
        startCaptureLocalVideo(device, localCamera)
        return (localCamera, localVideoTrack)
    }

    // Spec: spec/services/calls.md#endCall
    func endCall() {
        if #available(iOS 16.0, *) {
            _endCall()
        } else {
            // Fixes `connection.close()` getting locked up in iOS15
            DispatchQueue.global(qos: .utility).async { self._endCall() }
        }
    }

    private func _endCall() {
        #if DEBUG
        audioTimingTask?.cancel()
        audioTimingTask = nil
        #endif
        (notConnectedCall?.localCameraAndTrack?.0 as? RTCCameraVideoCapturer)?.stopCapture()
        guard let call = activeCall else {
            audioSessionToDefaults()
            return
        }
        logger.debug("WebRTCClient: ending the call")
        activeCall = nil
        call.iceCandidates.finish()
        call.connection.close()
        call.connection.delegate = nil
        call.frameEncryptor?.delegate = nil
        call.frameDecryptor?.delegate = nil
        (call.localCamera as? RTCCameraVideoCapturer)?.stopCapture()
        audioSessionToDefaults()
    }

}


extension WebRTC.RTCPeerConnection {
    func mediaConstraints(iceRestart: Bool = false) -> RTCMediaConstraints {
        var constraints = [kRTCMediaConstraintsOfferToReceiveAudio: kRTCMediaConstraintsValueTrue,
                           kRTCMediaConstraintsOfferToReceiveVideo: kRTCMediaConstraintsValueTrue]
        if iceRestart {
            constraints[kRTCMediaConstraintsIceRestart] = kRTCMediaConstraintsValueTrue
        }
        return RTCMediaConstraints(mandatoryConstraints: constraints, optionalConstraints: nil)
    }

    func offer(iceRestart: Bool = false) async -> (RTCSessionDescription?, Error?) {
        await withCheckedContinuation { cont in
            offer(for: mediaConstraints(iceRestart: iceRestart)) { (sdp, error) in
                self.processSDP(cont, sdp, error)
            }
        }
    }

    func answer() async -> (RTCSessionDescription?, Error?)  {
        await withCheckedContinuation { cont in
            answer(for: mediaConstraints()) { (sdp, error) in
                self.processSDP(cont, sdp, error)
            }
        }
    }

    private func processSDP(_ cont: CheckedContinuation<(RTCSessionDescription?, Error?), Never>, _ sdp: RTCSessionDescription?, _ error: Error?) {
        if let sdp = sdp {
            self.setLocalDescription(sdp, completionHandler: { (error) in
                if let error = error {
                    cont.resume(returning: (nil, error))
                } else {
                    cont.resume(returning: (sdp, nil))
                }
            })
        } else {
            cont.resume(returning: (nil, error))
        }
    }
}

extension WebRTCClient: RTCPeerConnectionDelegate {
    func peerConnection(_ connection: RTCPeerConnection, didChange stateChanged: RTCSignalingState) {
        logger.debug("Connection new signaling state: \(stateChanged.rawValue)")
    }

    func peerConnection(_ connection: RTCPeerConnection, didAdd stream: RTCMediaStream) {
        logger.debug("Connection did add stream")
    }

    func peerConnection(_ connection: RTCPeerConnection, didRemove stream: RTCMediaStream) {
        logger.debug("Connection did remove stream")
    }

    func peerConnectionShouldNegotiate(_ connection: RTCPeerConnection) {
        logger.debug("Connection should negotiate")
    }

    func peerConnection(_ peerConnection: RTCPeerConnection, didStartReceivingOn transceiver: RTCRtpTransceiver) {
        if let track = transceiver.receiver.track {
            DispatchQueue.main.async {
                // Doesn't work for outgoing video call (audio in video call works ok still, same as incoming call)
//                if let decryptor = self.activeCall?.frameDecryptor {
//                    transceiver.receiver.setRtcFrameDecryptor(decryptor)
//                }
                let source = self.mediaSourceFromTransceiverMid(transceiver.mid)
                switch source {
                case .mic: self.activeCall?.remoteAudioTrack = track as? RTCAudioTrack
                case .camera:
                    self.activeCall?.remoteVideoTrack = track as? RTCVideoTrack
                    self.cameraRenderers.forEach({ renderer in
                        self.activeCall?.remoteVideoTrack?.add(renderer)
                    })
                    self.cameraRenderers.removeAll()
                case .screenAudio: self.activeCall?.remoteScreenAudioTrack = track as? RTCAudioTrack
                case .screenVideo:
                    self.activeCall?.remoteScreenVideoTrack = track as? RTCVideoTrack
                    self.screenRenderers.forEach({ renderer in
                        self.activeCall?.remoteScreenVideoTrack?.add(renderer)
                    })
                    self.screenRenderers.removeAll()
                case .unknown: ()
                }
            }
            self.setupMuteUnmuteListener(transceiver, track)
        }
    }

    func peerConnection(_ connection: RTCPeerConnection, didChange newState: RTCIceConnectionState) {
        logger.debug("ICE state changed")

        guard let connectionStateString = newState.toString(),
              let iceConnectionStateString = connection.iceConnectionState.toString(),
              let iceGatheringStateString = connection.iceGatheringState.toString(),
              let signalingStateString = connection.signalingState.toString()
        else {
            return
        }
        if XauXatCallTiming.enabled {
            XauXatCallTiming.mark("ice.\(connectionStateString)")
        }
        // A closing connection is no longer active but its `closed` state must
        // still reach the call view, so only recovery decisions are skipped.
        let actions = activeCall?.connection === connection
            ? iceRecoveryActions(connection, connectionStateString)
            : XauXatIceRecovery.Actions()
        if actions.reconnecting {
            logger.notice("XauXat call: ICE disconnected, waiting for network recovery")
            publishReconnecting(true)
            Task { @MainActor [weak self, weak connection] in
                guard let self, let connection else { return }
                await self.restartIce(connection)
            }
        }
        if let recoveredAfter = actions.recoveredAfter {
            let ms = Int(recoveredAfter * 1000)
            logger.notice("XauXat call: ICE recovered after \(ms, privacy: .public) ms")
            XauXatCallTiming.mark("ice.recovered.ms=\(ms)")
            publishReconnecting(false)
        }
        // WebRTC can recover from disconnected. The chat core treats that status as a final hangup.
        guard newState != .disconnected else { return }
        Task {
            await sendCallResponse(.init(
                corrId: nil,
                resp: .connection(state: ConnectionState(
                    connectionState: connectionStateString,
                    iceConnectionState: iceConnectionStateString,
                    iceGatheringState: iceGatheringStateString,
                    signalingState: signalingStateString)
                ),
                command: nil)
            )

            if actions.configureMedia {
                #if DEBUG
                if XauXatCallTiming.enabled, audioTimingTask == nil {
                    audioTimingTask = Task { await Self.measureFirstAudio(connection) }
                }
                #endif
                if let frameDecryptor = activeCall?.frameDecryptor {
                    connection.receivers.forEach { $0.setRtcFrameDecryptor(frameDecryptor) }
                }
                let enableSpeaker: Bool = ChatModel.shared.activeCall?.localMediaSources.hasVideo == true
                setSpeakerEnabledAndConfigureSession(enableSpeaker)
            }
            // After recovery this refreshes the relay shown in the call view.
            if actions.reportConnected { sendConnectedEvent(connection) }
            if actions.end { endCall() }
        }
    }

    // Three snapshots at roughly 2, 6 and 14 seconds. Keep only the coarse
    // flags on this call, never the RTC report, identifiers or audio samples.
    @MainActor
    func observeCallAudio(_ timeline: XauXatCallSetupTimeline) {
        guard let connection = activeCall?.connection else { return }
        Task { @MainActor [weak self, weak connection, weak timeline] in
            for delay: UInt64 in [2, 4, 8] {
                do { try await Task.sleep(nanoseconds: delay * 1_000_000_000) } catch { return }
                guard let self, let connection, let timeline,
                      self.activeCall?.connection === connection,
                      ChatModel.shared.activeCall?.webRTCClient === self else { return }
                let report: RTCStatisticsReport = await withCheckedContinuation { continuation in
                    connection.statistics { continuation.resume(returning: $0) }
                }
                guard self.activeCall?.connection === connection,
                      ChatModel.shared.activeCall?.webRTCClient === self else { return }
                var sample = XauXatCallSetupTimeline.AudioSample()
                for stat in report.statistics.values {
                    let kind = (stat.values["kind"] ?? stat.values["mediaType"]) as? String
                    sample.observe(type: stat.type, kind: kind) { stat.values[$0] as? NSNumber }
                }
                XauXatRealtimeAudioDevice.shared.inspectPlayout { [sample] running, rendered in
                    timeline.recordAudio(sample, engine: running, rendered: rendered)
                }
            }
        }
    }

    #if DEBUG
    private static func measureFirstAudio(_ connection: RTCPeerConnection) async {
        var pending: Set<String> = ["audio.source.energy", "audio.rtp.sent", "audio.rtp.received", "audio.inbound.energy"]
        let deadline = ProcessInfo.processInfo.systemUptime + 45
        while !Task.isCancelled, !pending.isEmpty, ProcessInfo.processInfo.systemUptime < deadline {
            let report: RTCStatisticsReport = await withCheckedContinuation { continuation in
                connection.statistics { continuation.resume(returning: $0) }
            }
            guard !Task.isCancelled else { return }
            for stat in report.statistics.values {
                let kind = (stat.values["kind"] ?? stat.values["mediaType"]) as? String
                guard kind == "audio" else { continue }
                func markWhenPositive(_ field: String, _ stage: String) {
                    if let value = stat.values[field] as? NSNumber, value.doubleValue > 0,
                       pending.remove(stage) != nil {
                        XauXatCallTiming.mark(stage)
                    }
                }
                switch stat.type {
                case "media-source":
                    markWhenPositive("totalAudioEnergy", "audio.source.energy")
                case "outbound-rtp":
                    markWhenPositive("packetsSent", "audio.rtp.sent")
                case "inbound-rtp":
                    markWhenPositive("packetsReceived", "audio.rtp.received")
                    markWhenPositive("totalAudioEnergy", "audio.inbound.energy")
                default: break
                }
            }
            try? await Task.sleep(nanoseconds: 250_000_000)
        }
        if !Task.isCancelled, !pending.isEmpty {
            XauXatCallTiming.mark("audio.probe.timeout.missing=\(pending.sorted().joined(separator: ","))")
        }
    }
    #endif

    func peerConnection(_ connection: RTCPeerConnection, didChange newState: RTCIceGatheringState) {
        if newState == .complete, let call = activeCall, call.connection === connection {
            call.iceCandidates.signal()
        }
        logger.debug("connection new gathering state: \(newState.toString() ?? "" + newState.rawValue.description)")
    }

    func peerConnection(_ connection: RTCPeerConnection, didGenerate candidate: WebRTC.RTCIceCandidate) {
        if let call = activeCall, call.connection === connection {
            var outgoing = candidate.toCandidate(nil, nil)
            guard let relay = XauXatIcePrivacy.relayCandidate(outgoing.candidate) else { return }
            outgoing.candidate = relay
            call.iceCandidates.append(outgoing)
        }
    }

    func peerConnection(_ connection: RTCPeerConnection, didRemove candidates: [WebRTC.RTCIceCandidate]) {
        logger.debug("Connection did remove candidates")
    }

    func peerConnection(_ connection: RTCPeerConnection, didOpen dataChannel: RTCDataChannel) {}

    func peerConnection(_ connection: RTCPeerConnection,
                        didChangeLocalCandidate local: WebRTC.RTCIceCandidate,
                        remoteCandidate remote: WebRTC.RTCIceCandidate,
                        lastReceivedMs lastDataReceivedMs: Int32,
                        changeReason reason: String) {
//        logger.debug("Connection changed candidate \(reason) \(remote.debugDescription) \(remote.description)")
    }

    func sendConnectedEvent(_ connection: WebRTC.RTCPeerConnection) {
        connection.statistics { (stats: RTCStatisticsReport) in
            stats.statistics.values.forEach { stat in
//                logger.debug("Stat \(stat.debugDescription)")
                if stat.type == "candidate-pair", stat.values["state"] as? String == "succeeded",
                   let localId = stat.values["localCandidateId"] as? String,
                   let remoteId = stat.values["remoteCandidateId"] as? String,
                   let localStats = stats.statistics[localId],
                   let remoteStats = stats.statistics[remoteId]
                {
                    Task {
                        await self.sendCallResponse(.init(
                            corrId: nil,
                            resp: .connected(connectionInfo: ConnectionInfo(
                                localCandidate: RTCIceCandidate(
                                    candidateType: RTCIceCandidateType.init(rawValue: localStats.values["candidateType"] as! String),
                                    protocol: localStats.values["protocol"] as? String,
                                    sdpMid: nil,
                                    sdpMLineIndex: nil,
                                    candidate: ""
                                ),
                                remoteCandidate: RTCIceCandidate(
                                    candidateType: RTCIceCandidateType.init(rawValue: remoteStats.values["candidateType"] as! String),
                                    protocol: remoteStats.values["protocol"] as? String,
                                    sdpMid: nil,
                                    sdpMLineIndex: nil,
                                    candidate: ""))),
                            command: nil)
                        )
                    }
                }
            }
        }
    }
}

extension WebRTCClient {
    static func isAuthorized(for type: AVMediaType) async -> Bool {
        let status = AVCaptureDevice.authorizationStatus(for: type)
        var isAuthorized = status == .authorized
        if status == .notDetermined {
            isAuthorized = await AVCaptureDevice.requestAccess(for: type)
        }
        return isAuthorized
    }

    static func showUnauthorizedAlert(for type: AVMediaType) {
        if type == .audio {
            AlertManager.shared.showAlert(Alert(
                title: Text("No permission to record speech"),
                message: Text("To record speech please grant permission to use Microphone."),
                primaryButton: .default(Text("Open Settings")) {
                    DispatchQueue.main.async {
                        UIApplication.shared.open(URL(string: UIApplication.openSettingsURLString)!, options: [:], completionHandler: nil)
                    }
                },
                secondaryButton: .cancel()
            ))
        } else if type == .video {
            AlertManager.shared.showAlert(Alert(
                title: Text("No permission to record video"),
                message: Text("To record video please grant permission to use Camera."),
                primaryButton: .default(Text("Open Settings")) {
                    DispatchQueue.main.async {
                        UIApplication.shared.open(URL(string: UIApplication.openSettingsURLString)!, options: [:], completionHandler: nil)
                    }
                },
                secondaryButton: .cancel()
            ))
        }
    }

    func setSpeakerEnabledAndConfigureSession( _ enabled: Bool, skipExternalDevice: Bool = false) {
        logger.debug("WebRTCClient: configuring session with speaker enabled \(enabled)")
        Self.audioQueue.async { [weak self] in
            guard let self, Self.audioSessionOwner === self else { return }
            self.rtcAudioSession.lockForConfiguration()
            defer {
                self.rtcAudioSession.unlockForConfiguration()
            }
            do {
                let hasExternalAudioDevice = self.rtcAudioSession.session.hasExternalAudioDevice()
                if enabled {
                    try self.rtcAudioSession.setCategory(AVAudioSession.Category.playAndRecord.rawValue, with: [.defaultToSpeaker, .allowBluetooth, .allowAirPlay, .allowBluetoothA2DP])
                    try self.rtcAudioSession.setMode(AVAudioSession.Mode.videoChat.rawValue)
                    if hasExternalAudioDevice && !skipExternalDevice, let preferred = self.rtcAudioSession.session.preferredInputDevice() {
                        try self.rtcAudioSession.setPreferredInput(preferred)
                    } else {
                        try self.rtcAudioSession.overrideOutputAudioPort(.speaker)
                    }
                } else {
                    try self.rtcAudioSession.setCategory(AVAudioSession.Category.playAndRecord.rawValue, with: [.allowBluetooth, .allowAirPlay, .allowBluetoothA2DP])
                    try self.rtcAudioSession.setMode(AVAudioSession.Mode.voiceChat.rawValue)
                    try self.rtcAudioSession.overrideOutputAudioPort(.none)
                }
                if hasExternalAudioDevice && !skipExternalDevice {
                    logger.debug("WebRTCClient: configuring session with external device available, skip configuring speaker")
                }
                if !self.usesCallKitAudio, !Self.activatedAudioSession {
                    try self.rtcAudioSession.setActive(true)
                    Self.activatedAudioSession = true
                }
                XauXatRealtimeAudioDevice.shared.sessionConfigured()
                logger.debug("WebRTCClient: configuring session with speaker enabled \(enabled) success")
            } catch let error {
                logger.debug("Error configuring AVAudioSession: \(error)")
            }
        }
    }

    // Called on audioQueue. CallKit owns its system activation separately.
    private func releaseAppAudioActivation() {
        guard Self.activatedAudioSession else { return }
        rtcAudioSession.lockForConfiguration()
        defer { rtcAudioSession.unlockForConfiguration() }
        do {
            try rtcAudioSession.setActive(false)
            Self.activatedAudioSession = false
        } catch {
            logger.error("Error deactivating call audio: \(error)")
        }
    }

    func audioSessionToDefaults() {
        logger.debug("WebRTCClient: audioSession to defaults")
        Self.audioQueue.async {
            guard Self.audioSessionOwner === self else { return }
            self.releaseAppAudioActivation()
            Self.audioSessionOwner = nil
            self.rtcAudioSession.lockForConfiguration()
            defer { self.rtcAudioSession.unlockForConfiguration() }
            do {
                try self.rtcAudioSession.setCategory(AVAudioSession.Category.ambient.rawValue)
                try self.rtcAudioSession.setMode(AVAudioSession.Mode.default.rawValue)
                logger.debug("WebRTCClient: audioSession to defaults success")
            } catch let error {
                logger.debug("Error configuring AVAudioSession with defaults: \(error)")
            }
        }
    }

    @MainActor
    func setAudioEnabled(_ enabled: Bool) {
        guard let owner = ChatModel.shared.activeCall, owner.webRTCClient === self else { return }
        owner.microphoneRequested = enabled
        setCaptureAllowed(enabled)
        if activeCall != nil {
            activeCall?.localAudioTrack = enabled ? createAudioTrack() : nil
            activeCall?.connection.transceivers.first(where: { t in mediaSourceFromTransceiverMid(t.mid) == .mic })?.sender.track = activeCall?.localAudioTrack
        } else if notConnectedCall != nil {
            notConnectedCall?.audioTrack = enabled ? createAudioTrack() : nil
        }
        owner.updateMicrophonePermission(AVCaptureDevice.authorizationStatus(for: .audio) == .authorized)
    }

    @MainActor
    func setCameraEnabled(_ enabled: Bool) {
        guard ChatModel.shared.activeCall?.webRTCClient === self else { return }
        if let call = activeCall {
            if enabled {
                if call.localVideoTrack == nil {
                    let device = activeCall?.device ?? notConnectedCall?.device ?? .front
                    let (camera, track) = createVideoTrackAndStartCapture(device)
                    activeCall?.localCamera = camera
                    activeCall?.localVideoTrack = track
                }
            } else {
                (call.localCamera as? RTCCameraVideoCapturer)?.stopCapture()
                activeCall?.localCamera = nil
                activeCall?.localVideoTrack = nil
            }
            call.connection.transceivers
                .first(where: { t in mediaSourceFromTransceiverMid(t.mid) == .camera })?
                .sender.track = activeCall?.localVideoTrack
            ChatModel.shared.activeCall?.localMediaSources.camera = activeCall?.localVideoTrack != nil
        } else if let call = notConnectedCall {
            if enabled {
                let device = activeCall?.device ?? notConnectedCall?.device ?? .front
                notConnectedCall?.localCameraAndTrack = createVideoTrackAndStartCapture(device)
            } else {
                (call.localCameraAndTrack?.0 as? RTCCameraVideoCapturer)?.stopCapture()
                notConnectedCall?.localCameraAndTrack = nil
            }
            ChatModel.shared.activeCall?.localMediaSources.camera = notConnectedCall?.localCameraAndTrack != nil
        }
    }

    func flipCamera() {
        let device = activeCall?.device ?? notConnectedCall?.device
        if activeCall != nil {
            activeCall?.device = device == .front ? .back : .front
        } else {
            notConnectedCall?.device = device == .front ? .back : .front
        }
        startCaptureLocalVideo(
            activeCall?.device ?? notConnectedCall?.device,
            (activeCall?.localCamera ?? notConnectedCall?.localCameraAndTrack?.0) as? RTCCameraVideoCapturer
        )
    }
}

extension AVAudioSession {
    func hasExternalAudioDevice() -> Bool {
        availableInputs?.allSatisfy({ $0.portType == .builtInMic }) != true
    }

    func preferredInputDevice() -> AVAudioSessionPortDescription? {
//        logger.debug("Preferred input device: \(String(describing: self.availableInputs?.filter({ $0.portType != .builtInMic })))")
        return availableInputs?.filter({ $0.portType != .builtInMic }).last
    }
}

struct CustomRTCSessionDescription: Codable {
    public var type: RTCSdpType?
    public var sdp: String?
}

enum RTCSdpType: String, Codable {
    case answer
    case offer
    case pranswer
    case rollback
}

extension RTCIceCandidate {
    func toWebRTCCandidate() -> WebRTC.RTCIceCandidate {
        WebRTC.RTCIceCandidate(
            sdp: candidate,
            sdpMLineIndex: Int32(sdpMLineIndex ?? 0),
            sdpMid: sdpMid
        )
    }
}

extension WebRTC.RTCIceCandidate {
    func toCandidate(_ candidateType: RTCIceCandidateType?, _ protocol: String?) -> RTCIceCandidate {
        RTCIceCandidate(
            candidateType: candidateType,
            protocol: `protocol`,
            sdpMid: sdpMid,
            sdpMLineIndex: Int(sdpMLineIndex),
            candidate: sdp
        )
    }
}


extension [RTCIceServer] {
    func toWebRTCIceServers() -> [WebRTC.RTCIceServer] {
        self.map {
            WebRTC.RTCIceServer(
                urlStrings: $0.urls,
                username: $0.username,
                credential: $0.credential
            ) }
    }
}

extension RTCSdpType {
    func toWebRTCSdpType() -> WebRTC.RTCSdpType {
        switch self {
        case .answer: return WebRTC.RTCSdpType.answer
        case .offer: return WebRTC.RTCSdpType.offer
        case .pranswer: return WebRTC.RTCSdpType.prAnswer
        case .rollback: return WebRTC.RTCSdpType.rollback
        }
    }
}

extension WebRTC.RTCSdpType {
    func toSdpType() -> RTCSdpType {
        switch self {
        case .answer: return RTCSdpType.answer
        case .offer: return RTCSdpType.offer
        case .prAnswer: return RTCSdpType.pranswer
        case .rollback: return RTCSdpType.rollback
        default: return RTCSdpType.answer // should never be here
        }
    }
}

extension RTCPeerConnectionState {
    func toString() -> String? {
        switch self {
        case .new: return "new"
        case .connecting: return "connecting"
        case .connected: return "connected"
        case .failed: return"failed"
        case .disconnected: return "disconnected"
        case .closed: return "closed"
        default: return nil // unknown
        }
    }
}

extension RTCIceConnectionState {
    func toString() -> String? {
        switch self {
        case .new: return "new"
        case .checking: return "checking"
        case .connected: return "connected"
        case .completed: return "completed"
        case .failed: return "failed"
        case .disconnected: return "disconnected"
        case .closed: return "closed"
        default: return nil // unknown or unused on the other side
        }
    }
}

extension RTCIceGatheringState {
    func toString() -> String? {
        switch self {
        case .new: return "new"
        case .gathering: return "gathering"
        case .complete: return "complete"
        default: return nil // unknown
        }
    }
}

extension RTCSignalingState {
    func toString() -> String? {
        switch self {
        case .stable: return "stable"
        case .haveLocalOffer: return "have-local-offer"
        case .haveLocalPrAnswer: return "have-local-pranswer"
        case .haveRemoteOffer: return "have-remote-offer"
        case .haveRemotePrAnswer: return "have-remote-pranswer"
        case .closed: return "closed"
        default: return nil // unknown
        }
    }
}
