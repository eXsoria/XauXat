//
//  ActiveCallView.swift
//  SimpleX (iOS)
//
//  Created by Evgeny on 05/05/2022.
//  Copyright © 2022 SimpleX Chat. All rights reserved.
//
// Spec: spec/services/calls.md

import SwiftUI
import WebKit
import XauXatCore
import AVFoundation

// Spec: spec/services/calls.md#ActiveCallView
struct ActiveCallView: View {
    @EnvironmentObject var m: ChatModel
    @Environment(\.colorScheme) var colorScheme
    @ObservedObject var call: Call
    @Environment(\.scenePhase) var scenePhase
    private var client: WebRTCClient? { call.webRTCClient }
    private var localRendererAspectRatio: CGFloat? { call.localRendererAspectRatio }
    @State var remoteContentMode: UIView.ContentMode = .scaleAspectFill
    @Binding var canConnectCall: Bool
    @State var prevColorScheme: ColorScheme = .dark
    @State var pipShown = false

    var body: some View {
        ZStack(alignment: .topLeading) {
            ZStack(alignment: .bottom) {
                if let client = client, XauXatProductPolicy.videoCallsEnabled && call.hasVideo {
                    GeometryReader { g in
                        let width = g.size.width * 0.3
                        ZStack(alignment: .topTrailing) {
                            ZStack(alignment: .center) {
                                // For some reason, when the view in GeometryReader and ZStack is visible, it steals clicks on a back button, so showing something on top like this with background color helps (.clear color doesn't work)
                            }
                            .frame(maxWidth: .infinity, maxHeight: .infinity)
                            .background(Color.primary.opacity(0.000001))

                            CallViewRemote(client: client, call: call, activeCallViewIsCollapsed: $m.activeCallViewIsCollapsed, contentMode: $remoteContentMode, pipShown: $pipShown)
                                .onTapGesture {
                                    remoteContentMode = remoteContentMode == .scaleAspectFill ? .scaleAspectFit : .scaleAspectFill
                                }

                            Group {
                                let localVideoTrack = client.activeCall?.localVideoTrack ?? client.notConnectedCall?.localCameraAndTrack?.1
                                if localVideoTrack != nil {
                                    CallViewLocal(client: client, localRendererAspectRatio: $call.localRendererAspectRatio, pipShown: $pipShown)
                                        .onDisappear {
                                            call.localRendererAspectRatio = nil
                                        }
                                } else {
                                    Rectangle().fill(.black)
                                }
                            }
                            .cornerRadius(10)
                            .frame(width: width, height: localRendererAspectRatio == nil ? (g.size.width < g.size.height ? width * 1.33 : width / 1.33) : width / (localRendererAspectRatio ?? 1))
                            .padding([.top, .trailing], 17)
                        }
                    }
                }
                if let call = m.activeCall, let client = client, (!pipShown || !XauXatProductPolicy.videoCallsEnabled || !call.hasVideo) {
                    ActiveCallOverlay(call: call, client: client)
                }
            }
        }
        .allowsHitTesting(!m.activeCallViewIsCollapsed)
        .opacity(m.activeCallViewIsCollapsed ? 0 : 1)
        .onAppear {
            logger.debug("ActiveCallView: appear client is nil \(client == nil), scenePhase \(String(describing: scenePhase)), canConnectCall \(canConnectCall)")
            AppDelegate.keepScreenOn(true)
            Task {
                await askRequiredPermissions()
            }
            if canConnectCall { call.attachWebRTC() }
            dismissAllSheets()
            hideKeyboard()
            prevColorScheme = colorScheme
        }
        .onChange(of: canConnectCall) { _ in
            logger.debug("ActiveCallView: canConnectCall changed to \(canConnectCall)")
            if canConnectCall { call.attachWebRTC() }
        }
        .onChange(of: m.activeCallViewIsCollapsed) { _ in
            hideKeyboard()
        }
        .onDisappear {
            logger.debug("ActiveCallView: disappear")
            if !m.showCallView || m.activeCall == nil || m.activeCall === call {
                AppDelegate.keepScreenOn(false)
            }
        }
        .background(m.activeCallViewIsCollapsed ? .clear : .black)
        // Quite a big delay when opening/closing the view when a scheme changes (globally) this way. It's not needed when CallKit is used since status bar is green with white text on it
        .preferredColorScheme(m.activeCallViewIsCollapsed || call.usesCallKit ? prevColorScheme : .dark)
    }

    private func askRequiredPermissions() async {
        let mic = await WebRTCClient.isAuthorized(for: .audio)
        await MainActor.run {
            guard m.activeCall === call else { return }
            call.updateMicrophonePermission(mic)
            if !mic { WebRTCClient.showUnauthorizedAlert(for: .audio) }
        }
        guard XauXatProductPolicy.videoCallsEnabled else { return }
        let cameraAuthorized = AVCaptureDevice.authorizationStatus(for: .video) == .authorized
        var camera = call.initialCallType == .audio || cameraAuthorized
        if call.initialCallType == .video && !cameraAuthorized {
            camera = await WebRTCClient.isAuthorized(for: .video)
            await MainActor.run {
                if camera, let client {
                    client.setCameraEnabled(true)
                }
            }
        }
        if !camera {
            WebRTCClient.showUnauthorizedAlert(for: .video)
        }
    }


}

extension Call {
    @MainActor
    func confirmUnencryptedOffer(_ accept: @escaping () async -> Void) {
        guard ChatModel.shared.activeCall === self, callState == .offerReceived else { return }
        showAlert(
            NSLocalizedString("Call is not encrypted", comment: "alert title"),
            message: NSLocalizedString("The other device accepted without end-to-end encryption. Continue?", comment: "alert message"),
            actions: {[
                UIAlertAction(title: NSLocalizedString("End call", comment: "alert action"), style: .destructive) { _ in
                    guard ChatModel.shared.activeCall === self, self.callState == .offerReceived else { return }
                    if let uuid = self.callUUID {
                        CallController.shared.endCall(callUUID: uuid)
                    } else {
                        CallController.shared.endCall(call: self) {}
                    }
                },
                UIAlertAction(title: NSLocalizedString("Continue", comment: "alert action"), style: .default) { _ in
                    Task { @MainActor in
                        guard ChatModel.shared.activeCall === self, self.callState == .offerReceived else { return }
                        await accept()
                    }
                }
            ]}
        )
    }

    @MainActor
    func attachWebRTC() {
        guard ChatModel.shared.activeCall === self, webRTCClient == nil else { return }
        XauXatRealtimeVoiceMasking.shared.beginCall(self)
        let aspect = Binding<CGFloat?>(get: { [weak self] in self?.localRendererAspectRatio }, set: { [weak self] value in
            DispatchQueue.main.async { self?.localRendererAspectRatio = value }
        })
        let client = WebRTCClient({ [weak self] message in await self?.processRtcMessage(msg: message) }, aspect, usesCallKitAudio: usesCallKit)
        client.setCaptureAllowed(microphoneRequested)
        webRTCClient = client
        armSetupDeadline()
        Task { await callCommand.setClient(client) }
    }

    func finishWebRTC() {
        if let client = webRTCClient {
            client.stopSendingAudio()
            XauXatRealtimeAudioDevice.shared.suspendCapture()
            webRTCClient = nil
            DispatchQueue.main.async {
                XauXatRealtimeVoiceMasking.shared.endCall(self)
                guard ChatModel.shared.activeCall == nil else { return }
                CallSoundsPlayer.shared.stop()
                if self.didConnectWebRTC { CallSoundsPlayer.shared.vibrate(long: true) }
            }
        }
        Task { await callCommand.finish() }
    }

    @MainActor
    private func processRtcMessage(msg: WVAPIMessage) async {
        let m = ChatModel.shared
        if m.activeCall === self, let client = webRTCClient {
            let call = self
            logger.debug("Call: response \(msg.resp.respType)")
            switch msg.resp {
            case let .capabilities(capabilities):
                let callType = CallType(media: call.initialCallType, capabilities: capabilities)
                Task {
                    guard m.activeCall === call, call.webRTCClient === client else { return }
                    guard call.callState == .waitCapabilities, call.invitationDelivery == nil else { return }
                    guard let userId = m.currentUser?.userId else {
                        showSignalingError(for: call)
                        return
                    }
                    call.invitationDelivery = XauXatInvitationDelivery(userId: userId)
                    XauXatCallTiming.mark("invitation.sending")
                    let monitor = XauXatConnectionRecoveryManager.shared.monitorCallInvitation { [weak call] in
                        guard let call, m.activeCall === call else { return false }
                        return call.callState == .waitCapabilities || call.callState == .invitationSent
                    }
                    call.invitationMonitor = monitor
                    do {
                        try await apiSendCallInvitation(call.contact, callType, callUUID: call.callUUID)
                        XauXatCallTiming.mark("invitation.queued")
                    } catch {
                        monitor.cancel()
                        XauXatCallTiming.mark("invitation.failed")
                        logger.error("apiSendCallInvitation \(responseError(error))")
                        showSignalingError(for: call)
                        return
                    }
                    guard m.activeCall === call, call.webRTCClient === client else {
                        monitor.cancel()
                        // No session identity is available here. A late
                        // contact-only end could disconnect a replacement.
                        return
                    }
                    if call.callState == .waitCapabilities { call.callState = .invitationSent }
                    CallController.shared.ringClosedApp(call)
                    call.localCapabilities = capabilities
                    if call.hasVideo && !AVAudioSession.sharedInstance().hasExternalAudioDevice() {
                        try? AVAudioSession.sharedInstance().setCategory(.playback, options: [.allowBluetooth, .allowAirPlay, .allowBluetoothA2DP])
                    }
                    if call.callState == .invitationSent {
                        if call.invitationDelivery?.phase == .delivered {
                            CallSoundsPlayer.shared.startInCallSound()
                        } else {
                            CallSoundsPlayer.shared.startConnectingCallSound()
                        }
                    } else {
                        monitor.cancel()
                    }
                }
            case let .offer(offer, iceCandidates, capabilities):
                guard let localCandidates = client.activeCall?.iceCandidates else { return }
                Task {
                    guard m.activeCall === call, call.webRTCClient === client else { return }
                    XauXatCallTiming.mark("offer.sending")
                    do {
                        try await apiSendCallOffer(call.contact, offer, iceCandidates,
                                                   media: call.initialCallType, capabilities: capabilities)
                        XauXatCallTiming.mark("offer.queued")
                    } catch {
                        XauXatCallTiming.mark("offer.failed")
                        logger.error("apiSendCallOffer failed")
                        showSignalingError(for: call)
                        return
                    }
                    guard m.activeCall === call, call.webRTCClient === client else { return }
                    if call.callState == .invitationAccepted { call.callState = .offerSent }
                    call.localCapabilities = capabilities
                    await client.sendRemainingIceCandidates(localCandidates)
                }
            case let .answer(answer, iceCandidates):
                guard let localCandidates = client.activeCall?.iceCandidates else { return }
                Task {
                    guard m.activeCall === call, call.webRTCClient === client else { return }
                    XauXatCallTiming.mark("answer.sending")
                    do {
                        try await apiSendCallAnswer(call.contact, answer, iceCandidates)
                        XauXatCallTiming.mark("answer.queued")
                    } catch {
                        XauXatCallTiming.mark("answer.failed")
                        logger.error("apiSendCallAnswer failed")
                        showSignalingError(for: call)
                        return
                    }
                    guard m.activeCall === call, call.webRTCClient === client else { return }
                    if call.callState == .offerReceived { call.callState = .negotiated }
                    CallSoundsPlayer.shared.stop()
                    await client.sendRemainingIceCandidates(localCandidates)
                }
            case let .ice(iceCandidates, session):
                do {
                    try await apiSendCallExtraInfo(call.contact, iceCandidates, session: session)
                } catch {
                    logger.error("apiSendCallExtraInfo failed")
                }
            case let .connection(state):
                if let callStatus = WebRTCCallStatus.init(rawValue: state.connectionState),
                   case .connected = callStatus {
                    CallSoundsPlayer.shared.stop()
                    if call.connectedAt == nil {
                        call.connectedAt = .now
                        call.direction == .outgoing
                        ? CallController.shared.reportOutgoingCall(call: call, connectedAt: nil)
                        : CallController.shared.reportIncomingCall(call: call, connectedAt: nil)
                    }
                    call.callState = .connected
                    if !didConnectWebRTC {
                        client.observeCallAudio(setupTimeline)
                        CallSoundsPlayer.shared.vibrate(long: false)
                        didConnectWebRTC = true
                    }
                }
                if state.connectionState == "closed" {
                    CallController.shared.endCallAfterTransportClosed(call)
                }
                Task {
                    guard m.activeCall === call || (state.connectionState == "closed" && m.activeCall == nil) else { return }
                    do {
                        try await apiCallStatus(call.contact, state.connectionState)
                    } catch {
                        logger.error("apiCallStatus \(responseError(error))")
                    }
                }
            case let .connected(connectionInfo):
                CallSoundsPlayer.shared.stop()
                call.callState = .connected
                call.connectionInfo = connectionInfo
                if !didConnectWebRTC {
                    client.observeCallAudio(setupTimeline)
                    CallSoundsPlayer.shared.vibrate(long: false)
                    didConnectWebRTC = true
                }
            case let .peerMedia(source, enabled):
                switch source {
                    case .mic: call.peerMediaSources.mic = enabled
                    case .camera: call.peerMediaSources.camera = XauXatProductPolicy.videoCallsEnabled && enabled
                    case .screenAudio: call.peerMediaSources.screenAudio = enabled
                    case .screenVideo: call.peerMediaSources.screenVideo = XauXatProductPolicy.videoCallsEnabled && enabled
                    case .unknown: ()
                }
            case .ended:
                m.showCallView = false
                call.callState = .ended
                if call.usesCallKit, let uuid = call.callUUID {
                    CallController.shared.endCall(callUUID: uuid)
                } else {
                    CallController.shared.endCall(call: call) {}
                }
            case .ok:
                switch msg.command {
                case .answer:
                    if call.callState == .answerReceived { call.callState = .negotiated }
                case .end:
                    m.showCallView = false
                    CallManager.clearActiveCall(call)
                default: ()
                }
            case let .error(message):
                XauXatCallTiming.mark("webrtc.command_failed")
                logger.debug("ActiveCallView: command error: \(message)")
                if Call.endsSetup(failed: msg.command) {
                    // Neither device can continue without this step, and
                    // the other one is still ringing or connecting.
                    showSignalingError(for: call)
                } else {
                    AlertManager.shared.showAlert(Alert(title: Text("Error"), message: Text(message)))
                }
            case let .invalid(type):
                logger.debug("ActiveCallView: invalid response: \(type)")
                AlertManager.shared.showAlert(Alert(title: Text("Invalid response"), message: Text(type)))
            }
        }
    }

    /// The commands that create the local session, accept the offer and
    /// apply the answer. A call whose step failed can never connect.
    static func endsSetup(failed command: WCallCommand?) -> Bool {
        switch command {
        case .start, .offer, .answer: return true
        default: return false
        }
    }

    @MainActor
    private func showSignalingError(for call: Call) {
        guard CallController.shared.endCallAfterSignalingFailure(call) else { return }
        AlertManager.shared.showAlertMsg(title: "Call failed", message: "The call could not be established. Please try again.")
    }

    @MainActor
    func observeInvitationStatus(userId: Int64, chatId: ChatId, item: ChatItem) {
        guard contact.id == chatId, item.content.isSndCall,
              callState == .waitCapabilities || callState == .invitationSent else { return }
        let next: XauXatInvitationDelivery.Phase
        switch item.meta.itemStatus {
        case .sndNew, .sndWarning: next = .queued
        case .sndSent(.complete): next = .relayed
        case .sndRcvd(.ok, .complete): next = .delivered
        case .sndError, .sndErrorAuth: next = .failed
        default: return
        }
        let unsent = invitationDelivery?.phase == .queued
        guard invitationDelivery?.advance(userId: userId, itemId: item.meta.itemId,
                                          created: item.meta.createdAt, to: next) == true else { return }
        setupTimeline.recordDelivery(next)
        // The other device counts the invitation's lifetime from the relay,
        // which a slow connection reaches later than the send.
        if unsent, next == .relayed || next == .delivered { armSetupDeadline() }
        switch next {
        case .delivered:
            invitationMonitor?.cancel()
            if callState == .invitationSent { CallSoundsPlayer.shared.startInCallSound() }
        case .failed:
            showSignalingError(for: self)
        case .queued, .relayed: break
        }
    }

}

// Spec: spec/services/calls.md#ActiveCallOverlay
struct ActiveCallOverlay: View {
    @EnvironmentObject var chatModel: ChatModel
    @EnvironmentObject private var plusEntitlements: XauXatPlusEntitlements
    @ObservedObject var call: Call
    var client: WebRTCClient
    @ObservedObject private var deviceManager = CallAudioDeviceManager.shared
    @StateObject private var voiceMasking = XauXatRealtimeVoiceMasking.shared
    @State private var showVoiceMasking = false

    @Environment(\.sizeCategory) private var sizeCategory

    var body: some View {
        Group {
            if XauXatProductPolicy.videoCallsEnabled && call.hasVideo {
                VStack {
                    videoCallInfoView(call).padding()
                    Spacer()
                    HStack {
                        toggleMicButton()
                        audioDeviceButton()
                        endCallButton()
                        if call.localMediaSources.camera { flipCameraButton() }
                        toggleCameraButton()
                    }
                    .padding(.bottom)
                }
                .foregroundColor(.white)
            } else {
                GeometryReader { proxy in
                    let landscape = proxy.size.width > proxy.size.height && proxy.size.width >= 540
                    let compact = proxy.size.height < 630 || sizeCategory.isAccessibilityCategory
                    VStack(spacing: 0) {
                        Button {
                            chatModel.activeCallViewIsCollapsed = true
                        } label: {
                            Image(systemName: "chevron.down")
                                .font(.system(size: 17, weight: .semibold))
                                .frame(width: 44, height: 44)
                                .background(.white.opacity(0.14), in: Circle())
                        }
                        .buttonStyle(.plain)
                        .accessibilityLabel("Minimize call")
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(.leading, 18)
                        .padding(.top, 6)
                        if landscape {
                            HStack(spacing: 8) {
                                callerDetails(compact: true)
                                audioControls(compact: true)
                                    .frame(width: min(proxy.size.width * 0.53, 360))
                            }
                            .padding(.horizontal, 12)
                        } else {
                            callerDetails(compact: compact)
                            audioControls(compact: compact)
                                .padding(.bottom, compact ? 12 : 32)
                        }
                    }
                    .frame(width: proxy.size.width, height: proxy.size.height)
                }
                .foregroundColor(.white)
                .background {
                    ZStack {
                        LinearGradient(colors: [Color(red: 0.22, green: 0.30, blue: 0.39),
                                                Color(red: 0.07, green: 0.09, blue: 0.13)],
                                       startPoint: .topLeading, endPoint: .bottomTrailing)
                        if let portrait = imageFromBase64(call.contact.profile.image) {
                            GeometryReader { proxy in
                                Image(uiImage: portrait).resizable().scaledToFill()
                                    .frame(width: proxy.size.width, height: proxy.size.height)
                                    .clipped().blur(radius: 56).opacity(0.28)
                            }
                        }
                        LinearGradient(colors: [.black.opacity(0.12), .black.opacity(0.5)],
                                       startPoint: .top, endPoint: .bottom)
                    }
                    .ignoresSafeArea()
                    .accessibilityHidden(true)
                }
                .privacySensitive()
            }
        }
        .onAppear {
            deviceManager.call = call
            deviceManager.start()
            deviceManager.reloadDevices()
        }
        .onDisappear {
            deviceManager.stop()
            if deviceManager.call === call { deviceManager.call = nil }
        }
        .sheet(isPresented: $showVoiceMasking) {
            XauXatRealtimeVoiceMaskingView(allowsVoiceMasking: plusEntitlements.isAuthorized(for: .realTimeVoiceMasking))
        }
        .alert("Voice masking unavailable", isPresented: Binding(
            get: { voiceMasking.failureMessage != nil },
            set: { if !$0 { voiceMasking.failureMessage = nil } }
        )) {
            Button("Disable masking") {
                guard chatModel.activeCall === call, call.webRTCClient === client else { return }
                voiceMasking.setEnabled(false)
            }
            Button("Keep microphone muted", role: .cancel) {
                guard chatModel.activeCall === call, call.webRTCClient === client else { return }
                client.setAudioEnabled(false)
                voiceMasking.failureMessage = nil
            }
        } message: {
            Text(voiceMasking.failureMessage ?? "")
        }
        .onChange(of: plusEntitlements.status) { _ in
            if chatModel.activeCall === call, call.webRTCClient === client,
               !plusEntitlements.isAuthorized(for: .realTimeVoiceMasking), voiceMasking.enabled, !voiceMasking.llvcEnabled {
                // Losing the effect must not start transmitting the original voice.
                client.setAudioEnabled(false)
                voiceMasking.setEnabled(false)
            }
        }
    }

    private func callerDetails(compact: Bool) -> some View {
        GeometryReader { space in
            ScrollView(.vertical, showsIndicators: false) {
                VStack(spacing: compact ? 8 : 14) {
                    if space.size.height > 200 && !sizeCategory.isAccessibilityCategory {
                        ProfileImage(imageStr: call.contact.profile.image,
                                     size: compact ? 76 : min(148, space.size.height * 0.32),
                                     color: .white.opacity(0.85), backgroundColor: .white.opacity(0.14),
                                     radiusOverride: 1)
                            .clipShape(Circle())
                            .overlay(Circle().strokeBorder(.white.opacity(0.16), lineWidth: 1))
                            .shadow(color: .black.opacity(0.18), radius: 16, y: 6)
                            .accessibilityHidden(true)
                    }
                    audioCallInfoView(call)
                }
                .padding(.horizontal, 18)
                .padding(.vertical, 8)
                .frame(maxWidth: .infinity, minHeight: space.size.height)
            }
        }
    }

    // Spec: spec/services/calls.md#audioCallInfoView
    private func audioCallInfoView(_ call: Call) -> some View {
        VStack(spacing: 8) {
            Text(call.contact.chatViewName)
                .font(.largeTitle.weight(.semibold))
                .lineLimit(2)
                .minimumScaleFactor(0.7)
            Group {
                if let since = call.connectedAt, call.callState == .connected, !call.reconnecting {
                    TimelineView(.periodic(from: .now, by: 1)) { context in
                        Text(verbatim: durationText(max(0, Int(context.date.timeIntervalSince(since)))))
                            .monospacedDigit()
                    }
                } else {
                    XauXatCallSetupStatusView(call: call, alignment: .center)
                }
            }
            .font(.title3)
            .foregroundColor(.white.opacity(0.92))
            if call.callState != .waitCapabilities {
                HStack(spacing: 5) {
                    if call.encrypted {
                        Image(systemName: "lock.fill").accessibilityHidden(true)
                    }
                    Text(call.encryptionStatus)
                    if let connInfo = call.connectionInfo {
                        Text(verbatim: "·")
                        Text(connInfo.text)
                    }
                }
                .font(.footnote.weight(.medium))
                .foregroundColor(.white.opacity(0.78))
            }
        }
        .multilineTextAlignment(.center)
    }

    private func audioControls(compact: Bool) -> some View {
        VStack(spacing: compact ? 14 : 34) {
            HStack(alignment: .top, spacing: 0) {
                labeledControl("Mute") { toggleMicButton() }
                labeledControl("Effects") { realtimeVoiceMaskButton() }
                labeledControl(deviceManager.availableInputs.allSatisfy { $0.portType == .builtInMic }
                               ? "Speaker" : "Audio") { audioDeviceButton() }
            }
            .frame(maxWidth: 362)
            endCallButton()
        }
        .padding(.horizontal, 12)
        .fixedSize(horizontal: false, vertical: true)
    }

    private func labeledControl<Control: View>(_ label: LocalizedStringKey,
                                              @ViewBuilder control: () -> Control) -> some View {
        VStack(spacing: 8) {
            control()
            Text(label)
                .font(.subheadline.weight(.medium))
                .lineLimit(2)
                .minimumScaleFactor(0.75)
                .multilineTextAlignment(.center)
                .accessibilityHidden(true)
        }
        .frame(maxWidth: .infinity)
    }

    private func videoCallInfoView(_ call: Call) -> some View {
        VStack {
            Button {
                chatModel.activeCallViewIsCollapsed = true
            } label: {
                HStack(alignment: .center, spacing: 16) {
                    Image(systemName: "chevron.left")
                        .resizable()
                        .frame(width: 10, height: 18)
                    Text(call.contact.chatViewName)
                        .lineLimit(1)
                        .font(.title)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
            }
            Group {
                XauXatCallSetupStatusView(call: call, alignment: .leading)
                HStack {
                    Text(call.encryptionStatus)
                    if let connInfo = call.connectionInfo {
                        Text(verbatim: "(") + Text(connInfo.text) + Text(verbatim: ")")
                    }
                }
            }
            .font(.subheadline)
            .frame(maxWidth: .infinity, alignment: .leading)
        }
    }

    // Spec: spec/services/calls.md#endCallButton
    private func endCallButton() -> some View {
        let cc = CallController.shared
        return callButton(Image(systemName: "phone.down.fill"), Color(uiColor: .systemRed), padding: 18, diameter: 76) {
            if let uuid = call.callUUID {
                cc.endCall(callUUID: uuid)
            } else {
                cc.endCall(call: call) {}
            }
        }
        .accessibilityLabel("End call")
    }

    private func toggleMicButton() -> some View {
        let muted = !call.localMediaSources.mic
        return callButton(Image(systemName: "mic.slash.fill"), controlFill(muted), padding: 19, selected: muted) {
            Task {
                if await WebRTCClient.isAuthorized(for: .audio) {
                    client.setAudioEnabled(!call.localMediaSources.mic)
                } else { WebRTCClient.showUnauthorizedAlert(for: .audio) }
            }
        }
        .accessibilityLabel(muted ? Text("Unmute") : Text("Mute"))
        .accessibilityAddTraits(muted ? .isSelected : [])
    }

    private func realtimeVoiceMaskButton() -> some View {
        let isModified = voiceMasking.enabled || voiceMasking.llvcEnabled || voiceMasking.ambience != .off
        return callButton(Image("xauxat-mask"), controlFill(isModified), padding: 16, selected: isModified) {
            showVoiceMasking = true
        }
        .accessibilityAddTraits(isModified ? .isSelected : [])
        .accessibilityLabel("Call audio effects")
        .accessibilityValue(isModified ? Text("Effects active") : Text("Off"))
    }

    func audioDeviceButton() -> some View {
        // Check if the only input is microphone. And in this case show toggle button,
        // If there are more inputs, it probably means something like bluetooth headphones are available
        // and in this case show iOS button for choosing different output.
        // There is no way to get available outputs, only inputs
        Group {
            if deviceManager.availableInputs.allSatisfy({ $0.portType == .builtInMic }) {
                toggleSpeakerButton()
            } else {
                audioDevicePickerButton()
            }
        }
        .onChange(of: call.localMediaSources.hasVideo) { hasVideo in
            let current = AVAudioSession.sharedInstance().currentRoute.outputs.first?.portType
            let speakerEnabled = current == .builtInSpeaker
            let receiverEnabled = current == .builtInReceiver
            // react automatically only when receiver were selected, otherwise keep an external device selected
            if XauXatProductPolicy.videoCallsEnabled && !speakerEnabled && hasVideo && receiverEnabled {
                client.setSpeakerEnabledAndConfigureSession(!speakerEnabled, skipExternalDevice: true)
                call.speakerEnabled = !speakerEnabled
            }
        }
    }

    private func toggleSpeakerButton() -> some View {
        callButton(Image(systemName: "speaker.wave.2.fill"), controlFill(call.speakerEnabled),
                   padding: 17, selected: call.speakerEnabled) {
            let speakerEnabled = AVAudioSession.sharedInstance().currentRoute.outputs.first?.portType == .builtInSpeaker
            client.setSpeakerEnabledAndConfigureSession(!speakerEnabled)
            call.speakerEnabled = !speakerEnabled
        }
        .accessibilityLabel("Speaker")
        .accessibilityAddTraits(call.speakerEnabled ? .isSelected : [])
    }

    private func toggleCameraButton() -> some View {
        controlButton(call, call.localMediaSources.camera ? "video.fill" : "video.slash", padding: call.localMediaSources.camera ? 16 : 14) {
            Task {
                if await WebRTCClient.isAuthorized(for: .video) {
                    client.setCameraEnabled(!call.localMediaSources.camera)
                } else { WebRTCClient.showUnauthorizedAlert(for: .video) }
            }
        }
        .disabled(call.initialCallType == .audio && client.activeCall?.peerHasOldVersion == true)
    }

    private func flipCameraButton() -> some View {
        controlButton(call, "arrow.triangle.2.circlepath", padding: 12) {
                Task {
                    if await WebRTCClient.isAuthorized(for: .video) {
                        client.flipCamera()
                    }
                }
        }
    }

    private func controlButton(_ call: Call, _ imageName: String, padding: CGFloat, _ perform: @escaping () -> Void) -> some View {
        callButton(imageName, XauXatProductPolicy.videoCallsEnabled && call.peerMediaSources.hasVideo ? Color.black.opacity(0.2) : Color.white.opacity(0.2), padding: padding, perform)
    }

    private func audioDevicePickerButton() -> some View {
        AudioDevicePicker()
            .frame(width: 44, height: 44)
            .scaleEffect(1.35)
            .frame(width: 68, height: 68)
            .background(controlFill(false), in: Circle())
            .accessibilityLabel("Audio")
    }

    private func callButton(_ imageName: String, _ background: Color, padding: CGFloat, _ perform: @escaping () -> Void) -> some View {
        callButton(Image(systemName: imageName), background, padding: padding, perform)
    }

    private func controlFill(_ selected: Bool) -> Color {
        selected ? .white : .white.opacity(0.18)
    }

    private func callButton(_ image: Image, _ background: Color, padding: CGFloat,
                            diameter: CGFloat = 68, selected: Bool = false,
                            _ perform: @escaping () -> Void) -> some View {
        Button(action: perform) {
            image.renderingMode(.template).resizable().scaledToFit()
                .padding(padding)
                .frame(width: diameter, height: diameter)
                .foregroundColor(selected ? .black : .white)
                .background(background, in: Circle())
                .overlay(Circle().strokeBorder(.white.opacity(0.12), lineWidth: 1))
                .contentShape(Circle())
        }
        .buttonStyle(.plain)
    }
}

struct XauXatCallSetupStatusView: View {
    @ObservedObject var call: Call
    var alignment: HorizontalAlignment = .center

    var body: some View {
        if call.reconnecting {
            Text("reconnecting…")
        } else if call.callState == .invitationSent, let delivery = call.invitationDelivery {
            Text(delivery.phase.text)
                .fixedSize(horizontal: false, vertical: true)
                .multilineTextAlignment(alignment == .center ? .center : .leading)
                .frame(maxWidth: 300)
        } else if call.callState.isEstablishing {
            VStack(alignment: alignment, spacing: 8) {
                HStack(spacing: 8) {
                    ProgressView().progressViewStyle(.circular).tint(.white)
                        .frame(width: 16, height: 16).accessibilityHidden(true)
                    Text(call.callState.text)
                        .fixedSize(horizontal: false, vertical: true)
                }
                TimelineView(.periodic(from: .now, by: 1)) { _ in
                    let seconds = call.setupTimeline.elapsedSeconds
                    VStack(alignment: alignment, spacing: 8) {
                        Text(String(format: NSLocalizedString("Connecting for %lld seconds", comment: "call setup elapsed time"), Int64(seconds)))
                            .monospacedDigit()
                            .font(.caption)
                            .foregroundColor(.white.opacity(0.8))
                        Text(seconds >= 10
                             ? LocalizedStringKey("Still connecting. You can wait or end the call.")
                             : LocalizedStringKey("The call has been answered. Connecting both devices."))
                            .font(.caption)
                            .foregroundColor(.white.opacity(0.8))
                            .multilineTextAlignment(alignment == .center ? .center : .leading)
                            .fixedSize(horizontal: false, vertical: true)
                            .frame(maxWidth: 300)
                    }
                }
            }
        } else {
            Text(call.callState.text)
        }
    }
}

private struct XauXatRealtimeVoiceMaskingView: View {
    let allowsVoiceMasking: Bool
    @Environment(\.dismiss) private var dismiss
    @StateObject private var voiceMasking = XauXatRealtimeVoiceMasking.shared

    var body: some View {
        NavigationView {
            XauXatSettingsList(isForm: true) {
                Section {
                    Toggle(isOn: Binding(
                        get: { voiceMasking.llvcEnabled },
                        set: voiceMasking.setLLVCEnabled
                    )) {
                        XauXatVoicePresetName(.stealth)
                    }
                    .accessibilityIdentifier("call.stealth.enabled")
                } footer: {
                    Text("Processed locally on your iPhone.")
                }
                if allowsVoiceMasking {
                    Section {
                        Toggle("Mask my voice", isOn: Binding(
                            get: { voiceMasking.enabled && !voiceMasking.llvcEnabled },
                            set: { enabled in
                                if enabled && voiceMasking.preset == .stealth { voiceMasking.setPreset(.veil) }
                                voiceMasking.setEnabled(enabled)
                            }
                        ))
                        .accessibilityIdentifier("call.voiceMask.enabled")
                    } footer: {
                        Text("Your microphone is transformed locally before WebRTC receives it. Preset changes keep the call connected.")
                    }

                    Section("Voice preset") {
                        ForEach(XauXatVoiceMaskPreset.allCases.filter { $0 != .stealth }) { preset in
                            Button { voiceMasking.setPreset(preset) } label: {
                                HStack(spacing: 12) {
                                    VStack(alignment: .leading, spacing: 3) {
                                        Text(preset.name)
                                            .foregroundColor(.primary)
                                        Text(preset.detail)
                                            .font(.caption)
                                            .foregroundColor(.secondary)
                                    }
                                    Spacer()
                                    Image(systemName: voiceMasking.preset == preset ? "checkmark.circle.fill" : "circle")
                                        .foregroundColor(voiceMasking.preset == preset ? .accentColor : .secondary)
                                }
                                .frame(minHeight: 44)
                                .contentShape(Rectangle())
                            }
                            .buttonStyle(.plain)
                            .accessibilityIdentifier("call.voicePreset.\(preset.rawValue)")
                        }
                    }
                } else {
                    NavigationLink {
                        XauXatPlusView()
                            .navigationTitle("XauXat Plus")
                            .navigationBarTitleDisplayMode(.inline)
                    } label: {
                        Label("Voice masking · XauXat Plus", systemImage: "lock")
                    }
                }
                Section {
                    Picker("Background sound", selection: Binding(
                        get: { voiceMasking.ambience },
                        set: voiceMasking.setAmbience
                    )) {
                        Text("Off").tag(XauXatCallAmbience.off)
                        Text("Rain").tag(XauXatCallAmbience.rain)
                        Text("Outside").tag(XauXatCallAmbience.traffic)
                    }
                    .pickerStyle(.menu)
                    .accessibilityIdentifier("call.ambience")
                } footer: {
                    Text("The other person hears this sound during the call.")
                }

                if let failureMessage = voiceMasking.failureMessage {
                    Section {
                        Text(failureMessage)
                            .foregroundColor(.red)
                    }
                }
            }
            .navigationTitle("Call audio effects")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("Done") { dismiss() }
                }
            }
        }
        .privacySensitive()
    }
}

struct ActiveCallOverlay_Previews: PreviewProvider {
    static var previews: some View {
        Group{
            ActiveCallOverlay(call: Call(direction: .incoming, contact: Contact.sampleData, callUUID: UUID().uuidString.lowercased(), callState: .offerSent, initialCallType: .video), client: WebRTCClient({ _ in }, Binding.constant(nil), usesCallKitAudio: false))
                .background(.black)
            ActiveCallOverlay(call: Call(direction: .incoming, contact: Contact.sampleData, callUUID: UUID().uuidString.lowercased(), callState: .offerSent, initialCallType: .audio), client: WebRTCClient({ _ in }, Binding.constant(nil), usesCallKitAudio: false))
                .background(.black)
        }
    }
}
