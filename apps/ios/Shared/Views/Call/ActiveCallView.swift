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
                        try await apiSendCallInvitation(call.contact, callType)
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
                        // The user hung up while the invitation was being
                        // sent. It went out after that end, so cancel it.
                        CallManager.endAbandonedCall(call.contact)
                        return
                    }
                    if call.callState == .waitCapabilities { call.callState = .invitationSent }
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
                        logger.error("apiSendCallOffer \(responseError(error))")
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
                        logger.error("apiSendCallAnswer \(responseError(error))")
                        showSignalingError(for: call)
                        return
                    }
                    guard m.activeCall === call, call.webRTCClient === client else { return }
                    if call.callState == .offerReceived { call.callState = .negotiated }
                    CallSoundsPlayer.shared.stop()
                    await client.sendRemainingIceCandidates(localCandidates)
                }
            case let .ice(iceCandidates):
                do {
                    try await apiSendCallExtraInfo(call.contact, iceCandidates)
                } catch {
                    logger.error("apiSendCallExtraInfo \(responseError(error))")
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

    var body: some View {
        VStack {
            switch XauXatProductPolicy.videoCallsEnabled && call.hasVideo {
            case true:
                videoCallInfoView(call)
                .foregroundColor(.white)
                .opacity(0.8)
                .padding(.horizontal)
                // Fixed vertical padding required for preserving position of buttons row when changing audio-to-video and back in landscape orientation.
                // Otherwise, bigger padding is added by SwiftUI when switching call types
                .padding(.vertical, 10)
            case false:
                ZStack(alignment: .topLeading) {
                    Button {
                        chatModel.activeCallViewIsCollapsed = true
                    } label: {
                        Label("Back", systemImage: "chevron.left")
                            .padding()
                            .foregroundColor(.white.opacity(0.8))
                    }
                    VStack {
                        ProfileImage(imageStr: call.contact.profile.image, size: 192)
                        audioCallInfoView(call)
                    }
                    .foregroundColor(.white)
                    .opacity(0.8)
                    .padding(.horizontal)
                    .padding(.vertical, 10)
                    .frame(maxHeight: .infinity)
                }
            }

            Spacer()

            HStack {
                toggleMicButton()
                Spacer()
                audioDeviceButton()
                Spacer()
                if !call.hasVideo {
                    realtimeVoiceMaskButton()
                    Spacer()
                }
                endCallButton()
                Spacer()
                if XauXatProductPolicy.videoCallsEnabled {
                    if call.localMediaSources.camera {
                        flipCameraButton()
                    } else {
                        Color.clear.frame(width: 60, height: 60)
                    }
                    Spacer()
                    toggleCameraButton()
                }
            }
            .padding(.horizontal, 20)
            .padding(.bottom, 16)
            .frame(maxWidth: 440, alignment: .center)
        }
        .frame(maxWidth: .infinity)
        .onAppear {
            deviceManager.start()
        }
        .onDisappear {
            deviceManager.stop()
        }
        .sheet(isPresented: $showVoiceMasking) {
            XauXatRealtimeVoiceMaskingView(allowsVoiceMasking: plusEntitlements.isAuthorized(for: .realTimeVoiceMasking))
        }
        .alert("Voice masking unavailable", isPresented: Binding(
            get: { voiceMasking.failureMessage != nil },
            set: { if !$0 { voiceMasking.failureMessage = nil } }
        )) {
            Button("Disable masking") { voiceMasking.setEnabled(false) }
            Button("Keep microphone muted", role: .cancel) { voiceMasking.failureMessage = nil }
        } message: {
            Text(voiceMasking.failureMessage ?? "")
        }
        .onChange(of: plusEntitlements.status) { _ in
            if !plusEntitlements.isAuthorized(for: .realTimeVoiceMasking), voiceMasking.enabled, !voiceMasking.llvcEnabled {
                voiceMasking.setEnabled(false)
            }
        }
    }

    // Spec: spec/services/calls.md#audioCallInfoView
    private func audioCallInfoView(_ call: Call) -> some View {
        VStack {
            Text(call.contact.chatViewName)
                .lineLimit(1)
                .font(.title)
                .frame(maxWidth: .infinity, alignment: .center)
            Group {
                XauXatCallSetupStatusView(call: call, alignment: .center)
                HStack {
                    Text(call.encryptionStatus)
                    if let connInfo = call.connectionInfo {
                        Text(verbatim: "(") + Text(connInfo.text) + Text(verbatim: ")")
                    }
                }
            }
            .font(.subheadline)
            .frame(maxWidth: .infinity, alignment: .center)
        }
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
        return callButton("phone.down.fill", .red, padding: 10) {
            if let uuid = call.callUUID {
                cc.endCall(callUUID: uuid)
            } else {
                cc.endCall(call: call) {}
            }
        }
    }

    private func toggleMicButton() -> some View {
        controlButton(call, call.localMediaSources.mic ? "mic.fill" : "mic.slash", padding: 14) {
            Task {
                if await WebRTCClient.isAuthorized(for: .audio) {
                    client.setAudioEnabled(!call.localMediaSources.mic)
                } else { WebRTCClient.showUnauthorizedAlert(for: .audio) }
            }
        }
    }

    private func realtimeVoiceMaskButton() -> some View {
        let isModified = voiceMasking.enabled || voiceMasking.llvcEnabled || voiceMasking.ambience != .off
        let background = XauXatProductPolicy.videoCallsEnabled && call.peerMediaSources.hasVideo
            ? Color.black.opacity(0.2) : Color.white.opacity(0.2)
        return callButton(Image("xauxat-mask"), background, padding: 13) {
            showVoiceMasking = true
        }
        .overlay {
            if isModified {
                Circle().strokeBorder(whiteColorWithAlpha, lineWidth: 2)
                    .allowsHitTesting(false)
                    .accessibilityHidden(true)
            }
        }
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
        controlButton(call, !call.peerMediaSources.mic ? "speaker.slash" : call.speakerEnabled ? "speaker.wave.2.fill" : "speaker.wave.1.fill", padding: !call.peerMediaSources.mic ? 16 : call.speakerEnabled ? 15 : 17) {
            let speakerEnabled = AVAudioSession.sharedInstance().currentRoute.outputs.first?.portType == .builtInSpeaker
            client.setSpeakerEnabledAndConfigureSession(!speakerEnabled)
            call.speakerEnabled = !speakerEnabled
        }
        .onAppear {
            deviceManager.call = call
            //call.speakerEnabled = AVAudioSession.sharedInstance().currentRoute.outputs.first?.portType == .builtInSpeaker
        }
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
            .opacity(0.8)
            .scaleEffect(2)
            .padding(10)
            .frame(width: 60, height: 60)
            .background(XauXatProductPolicy.videoCallsEnabled && call.peerMediaSources.hasVideo ? Color.black.opacity(0.2) : Color.white.opacity(0.2))
            .clipShape(.circle)
    }

    private func callButton(_ imageName: String, _ background: Color, padding: CGFloat, _ perform: @escaping () -> Void) -> some View {
        callButton(Image(systemName: imageName), background, padding: padding, perform)
    }

    private func callButton(_ image: Image, _ background: Color, padding: CGFloat, _ perform: @escaping () -> Void) -> some View {
        Button {
            perform()
        } label: {
            image
                .resizable()
                .scaledToFit()
                .padding(padding)
                .frame(width: 60, height: 60)
                .background(background)
        }
        .foregroundColor(whiteColorWithAlpha)
        .clipShape(.circle)
    }

    private var whiteColorWithAlpha: Color {
        get { Color(red: 204 / 255, green: 204 / 255, blue: 204 / 255) }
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
                    Toggle("Stealth", isOn: Binding(
                        get: { voiceMasking.llvcEnabled },
                        set: voiceMasking.setLLVCEnabled
                    ))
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
