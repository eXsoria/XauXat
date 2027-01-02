//
//  CIMetaView.swift
//  SimpleX
//
//  Created by Evgeny Poberezkin on 11/02/2022.
//  Copyright © 2022 SimpleX Chat. All rights reserved.
//
// Spec: spec/client/chat-view.md

import SwiftUI
import XauXatCore

// Spec: spec/client/chat-view.md#CIMetaView
struct CIMetaView: View {
    @ObservedObject var chat: Chat
    @ObservedObject private var chatModel = ChatModel.shared
    @ObservedObject private var tor = EmbeddedTorManager.shared
    @ObservedObject private var recovery = XauXatConnectionRecoveryManager.shared
    @EnvironmentObject var theme: AppTheme
    @Environment(\.showTimestamp) var showTimestamp: Bool
    @Environment(\.separateMessageMetadata) private var separateMessageMetadata
    var chatItem: ChatItem
    var metaColor: Color
    var paleMetaColor = Color(uiColor: .tertiaryLabel)
    var showStatus = true
    var showEdited = true
    var invertedMaterial = false

    @AppStorage(DEFAULT_SHOW_SENT_VIA_RPOXY) private var showSentViaProxy = false
    @AppStorage(DEFAULT_PRIVACY_SHOW_SIGNATURE) private var showSignature = true
    @AppStorage(DEFAULT_PRIVACY_SHOW_FILE_ENCRYPTION) private var showFileEncryption = true

    var body: some View {
        if chatItem.isDeletedContent {
            chatItem.timestampText.font(.caption).foregroundColor(metaColor)
        } else if let status = pendingTextStatus {
            HStack(spacing: 4) {
                Text(verbatim: status)
                    .font(.caption)
                    .foregroundColor(metaColor)
                    .multilineTextAlignment(.trailing)
                    .fixedSize(horizontal: false, vertical: true)
                DeliveryDots(color: metaColor)
                metadataText(separateStatus: true)
                    .layoutPriority(1)
            }
        } else {
            ZStack {
                metadataText().invertedForegroundStyle(enabled: invertedMaterial)
                if invertedMaterial {
                    metadataText(onlyOverrides: true)
                }
            }
        }
    }

    private var pendingTextStatus: String? {
        guard separateMessageMetadata, showStatus, chatItem.xauXatIsSending else { return nil }
        switch chatItem.content.msgContent {
        case .text, .link: break
        default: return nil
        }
        if case .sndNew = chatItem.meta.itemStatus, case .failed = tor.state { return nil }
        return deliveryStatusOverride ?? xauXatDeliveryStatusText(chatItem.meta.itemStatus)
    }

    private func metadataText(onlyOverrides: Bool = false, separateStatus: Bool = false) -> Text {
        ciMetaText(
            chatItem.meta,
            chatTTL: chat.chatInfo.timedMessagesTTL,
            encrypted: chatItem.encryptedFile,
            color: onlyOverrides ? .clear : metaColor,
            paleColor: onlyOverrides ? nil : paleMetaColor,
            colorMode: invertedMaterial && !onlyOverrides ? .invertedMaterial : .normal,
            onlyOverrides: onlyOverrides,
            showStatus: showStatus && chat.chatInfo.xauXatDeliversMessages,
            showEdited: showEdited,
            showViaProxy: showSentViaProxy,
            showTimesamp: showTimestamp,
            deliveryStatusOverride: separateStatus ? nil : deliveryStatusOverride,
            voiceUpload: chatItem.xauXatVoiceDeliveryOverride,
            separateStatus: separateStatus,
            signedFileVerified: chatItem.file?.loaded,
            showSignature: showSignature,
            showFileEncryption: showFileEncryption
        )
    }

    private var deliveryStatusOverride: String? {
        guard case .sndNew = chatItem.meta.itemStatus else { return nil }
        guard chatModel.networkInfo.online else {
            return NSLocalizedString("Waiting for network", comment: "outbound message delivery status")
        }
        switch tor.state {
        case .stopped, .starting, .bootstrapping:
            return NSLocalizedString("Connecting to Tor", comment: "outbound message delivery status")
        case .verifying:
            return NSLocalizedString("Verifying Tor", comment: "outbound message delivery status")
        case .failed:
            return NSLocalizedString("Tor unavailable", comment: "outbound message delivery status")
        case .ready:
            return recovery.outboundStatus
        }
    }
}

private struct DeliveryDots: View {
    let color: Color
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.scenePhase) private var scenePhase
    @ScaledMetric(relativeTo: .caption) private var diameter: CGFloat = 4
    @State private var start = Date()

    var body: some View {
        Group {
            if reduceMotion || scenePhase != .active {
                dots(elapsed: 0)
            } else {
                TimelineView(.animation(minimumInterval: 1.0 / 30)) { context in
                    dots(elapsed: context.date.timeIntervalSince(start))
                }
            }
        }
        .fixedSize()
        .allowsHitTesting(false)
        .accessibilityHidden(true)
    }

    private func dots(elapsed: TimeInterval) -> some View {
        let size = min(diameter, 6)
        return HStack(spacing: size * 0.6) {
            ForEach(0..<3) { index in
                Circle()
                    .fill(color.opacity(DeliveryDotTiming.fill(index, elapsed: elapsed)))
                    .overlay(Circle().strokeBorder(color, lineWidth: size * 0.16))
                    .frame(width: size, height: size)
            }
        }
    }
}

private enum DeliveryDotTiming {
    static func fill(_ index: Int, elapsed: TimeInterval) -> Double {
        // Both waves travel left to right, then the three outlines rest briefly.
        let phase = elapsed.truncatingRemainder(dividingBy: 2) - Double(index) * 0.175
        let progress = min(1, max(0, min(phase, 0.9 - phase) / 0.15))
        return progress * progress * (3 - 2 * progress)
    }
}

// A relay can acknowledge the message while its recording is still uploading.
// CIFile.loaded is already true for a stored or transferring outgoing file.
enum VoiceUploadState {
    case ready, sending, retrying, failed, cancelled, unavailable

    var statusText: String? {
        switch self {
        case .ready: nil
        case .sending: NSLocalizedString("Sending…", comment: "Voice message upload")
        case .retrying: NSLocalizedString("Retrying delivery", comment: "Voice message upload")
        case .failed: NSLocalizedString("Delivery failed", comment: "Voice message upload")
        case .cancelled: NSLocalizedString("Sender cancelled file transfer.", comment: "Voice message upload")
        case .unavailable: NSLocalizedString("Unavailable", comment: "Voice message upload")
        }
    }
}

extension CIFile {
    var xauXatVoiceUploadState: VoiceUploadState {
        switch fileStatus {
        case .sndStored where fileProtocol == .local, .sndComplete:
            fileSource == nil ? .unavailable : .ready
        case .sndStored, .sndTransfer: .sending
        case .sndWarning: .retrying
        case .sndError: .failed
        case .sndCancelled: .cancelled
        default: .unavailable
        }
    }
}

extension ChatItem {
    var xauXatOutboundStatus: CIStatus? {
        guard chatDir.sent, !localNote, content.msgContent != nil, meta.itemDeleted == nil,
              !meta.isLive, !isLiveDummy else { return nil }
        return meta.itemStatus
    }

    var xauXatVoiceDeliveryOverride: VoiceUploadState? {
        guard content.msgContent?.isVoice == true, let status = xauXatOutboundStatus else { return nil }
        switch status {
        case .sndNew, .sndWarning, .sndSent, .sndRcvd(.ok, _): break
        default: return nil // Keep message errors and receipt mismatches visible.
        }
        let upload = file?.xauXatVoiceUploadState ?? .unavailable
        switch upload {
        case .ready: return nil
        case .sending:
            // Keep the existing connection and retry details until a relay acknowledges.
            switch status {
            case .sndSent, .sndRcvd: return .sending
            default: return nil
            }
        default: return upload
        }
    }

    var xauXatIsSending: Bool {
        if let upload = xauXatVoiceDeliveryOverride {
            return upload == .sending || upload == .retrying
        }
        return switch xauXatOutboundStatus {
        case .sndNew, .sndWarning, .sndSent(.partial), .sndRcvd(.ok, .partial): true
        default: false
        }
    }

    var xauXatWasSent: Bool {
        guard xauXatVoiceDeliveryOverride == nil else { return false }
        return switch xauXatOutboundStatus {
        case .sndSent(.complete), .sndRcvd(.ok, .complete): true
        default: false
        }
    }
}

func xauXatDeliveryStatusText(_ status: CIStatus) -> String? {
    switch status {
    case .sndNew:
        NSLocalizedString("Queued for relay", comment: "outbound message delivery status")
    case let .sndSent(sndProgress):
        sndProgress == .complete
            ? NSLocalizedString("Sent", comment: "outbound message delivery status")
            : NSLocalizedString("Sending to relays", comment: "outbound message delivery status")
    case let .sndRcvd(msgRcptStatus, sndProgress):
        if msgRcptStatus == .badMsgHash {
            NSLocalizedString("Receipt mismatch", comment: "outbound message delivery status")
        } else if sndProgress == .complete {
            NSLocalizedString("Sent", comment: "outbound message delivery status")
        } else {
            NSLocalizedString("Sending to relays", comment: "outbound message delivery status")
        }
    case .sndWarning:
        NSLocalizedString("Retrying delivery", comment: "outbound message delivery status")
    case .sndErrorAuth, .sndError:
        NSLocalizedString("Delivery failed", comment: "outbound message delivery status")
    case .rcvNew, .rcvRead, .invalid:
        nil
    }
}

extension ChatInfo {
    /// Vault notes never leave the device, but the core keeps them as new outgoing messages.
    var xauXatDeliversMessages: Bool {
        if case .local = self { false } else { true }
    }
}

enum MetaColorMode {
    // Renders provided colours
    case normal
    // Fully transparent meta - used for reserving space
    case transparent
    // Renders white on dark backgrounds and black on light ones
    case invertedMaterial

    func resolve(_ c: Color?) -> Color? {
        switch self {
        case .normal: c
        case .transparent: .clear
        case .invertedMaterial: nil
        }
    }

    func statusSpacer(_ sent: Bool) -> Text {
        switch self {
        case .normal, .transparent:
            Text(
                sent
                ? Image(systemName: "checkmark")
                : Image(systemName: "circlebadge.fill")
            ).foregroundColor(.clear)
        case .invertedMaterial: textSpace.kerning(13)
        }
    }
}

func ciMetaText(
    _ meta: CIMeta,
    chatTTL: Int?,
    encrypted: Bool?,
    color: Color = .clear, // we use this function to reserve space without rendering meta
    paleColor: Color? = nil,
    primaryColor: Color = .accentColor,
    colorMode: MetaColorMode = .normal,
    onlyOverrides: Bool = false, // only render colors that differ from base
    showStatus: Bool = true,
    showEdited: Bool = true,
    showViaProxy: Bool,
    showTimesamp: Bool,
    deliveryStatusOverride: String? = nil,
    voiceUpload: VoiceUploadState? = nil,
    separateStatus: Bool = false,
    signedFileVerified: Bool? = nil,
    showSignature: Bool = true,
    showFileEncryption: Bool = true
) -> Text {
    var r = Text("")
    var space: Text? = nil
    let appendSpace = {
        if let sp = space {
            r = r + sp
            space = nil
        }
    }
    let resolved = colorMode.resolve(color)
    if showStatus, !separateStatus,
       let deliveryStatusText = voiceUpload?.statusText ?? deliveryStatusOverride ?? xauXatDeliveryStatusText(meta.itemStatus) {
        let statusColor = onlyOverrides ? Color.clear : resolved
        r = r + colored(Text(deliveryStatusText), statusColor)
        space = textSpace
    }
    if showEdited, meta.itemEdited {
        appendSpace()
        r = r + statusIconText("pencil", resolved)
    }
    if meta.disappearing {
        r = r + statusIconText("timer", resolved).font(.caption2)
        let ttl = meta.itemTimed?.ttl
        if ttl != chatTTL {
            r = r + colored(Text(shortTimeText(ttl)), resolved)
        }
        space = textSpace
    }
    if showViaProxy, meta.sentViaProxy == true {
        appendSpace()
        r = r + statusIconText("arrow.forward", resolved?.opacity(0.67)).font(.caption2)
    }
    // The dots take the place of the empty checkmark slot, never a real status icon.
    if showStatus, voiceUpload == nil, !separateStatus || meta.itemStatus != .sndNew {
        appendSpace()
        if let (image, statusColor) = meta.itemStatus.statusIcon(color, paleColor ?? color, primaryColor) {
            let metaColor = if onlyOverrides && statusColor == color {
                Color.clear
            } else {
                colorMode.resolve(statusColor)
            }
            r = r + colored(Text(image), metaColor)
        } else if !meta.disappearing {
            r = r + colorMode.statusSpacer(meta.itemStatus.sent)
        }
        space = textSpace
    }
    if let enc = encrypted, showFileEncryption {
        appendSpace()
        r = r + statusIconText(enc ? "lock" : "lock.open", resolved)
        space = textSpace
    }
    if showSignature, meta.msgVerified?.verified == true && signedFileVerified != false {
        appendSpace()
        r = r + colored(Text(Image(systemName: "checkmark.seal")), resolved)
        space = textSpace
    } else if meta.msgVerified == .sigMissing {
        appendSpace()
        r = r + colored(Text(Image(systemName: "xmark.seal")), colorMode.resolve(.red))
        space = textSpace
    }
    if showTimesamp {
        appendSpace()
        r = r + colored(meta.timestampText, resolved)
    }
    return r.font(.caption)
}

@inline(__always)
private func statusIconText(_ icon: String, _ color: Color?) -> Text {
    colored(Text(Image(systemName: icon)), color)
}

// Applying `foregroundColor(nil)` breaks `.invertedForegroundStyle` modifier
@inline(__always)
private func colored(_ t: Text, _ color: Color?) -> Text {
    if let color {
        t.foregroundColor(color)
    } else {
        t
    }
}

struct CIMetaView_Previews: PreviewProvider {
    static let metaColor = Color.secondary
    static var previews: some View {
        Group {
            CIMetaView(chat: Chat.sampleData, chatItem: ChatItem.getSample(2, .directSnd, .now, "https://simplex.chat", .sndSent(sndProgress: .complete)), metaColor: metaColor)
            CIMetaView(chat: Chat.sampleData, chatItem: ChatItem.getSample(2, .directSnd, .now, "https://simplex.chat", .sndSent(sndProgress: .partial)), metaColor: metaColor)
            CIMetaView(chat: Chat.sampleData, chatItem: ChatItem.getSample(2, .directSnd, .now, "https://simplex.chat", .sndRcvd(msgRcptStatus: .ok, sndProgress: .complete)), metaColor: metaColor)
            CIMetaView(chat: Chat.sampleData, chatItem: ChatItem.getSample(2, .directSnd, .now, "https://simplex.chat", .sndRcvd(msgRcptStatus: .ok, sndProgress: .partial)), metaColor: metaColor)
            CIMetaView(chat: Chat.sampleData, chatItem: ChatItem.getSample(2, .directSnd, .now, "https://simplex.chat", .sndRcvd(msgRcptStatus: .badMsgHash, sndProgress: .complete)), metaColor: metaColor)
            CIMetaView(chat: Chat.sampleData, chatItem: ChatItem.getSample(2, .directSnd, .now, "https://simplex.chat", .sndSent(sndProgress: .complete), itemEdited: true), metaColor: metaColor)
            CIMetaView(chat: Chat.sampleData, chatItem: ChatItem.getDeletedContentSample(), metaColor: metaColor)
        }
        .previewLayout(.fixed(width: 360, height: 100))
    }
}
