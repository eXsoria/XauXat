//
//  CallTypes.swift
//  SimpleX (iOS)
//
//  Created by Evgeny on 05/05/2022.
//  Copyright © 2022 SimpleX Chat. All rights reserved.
//
// Spec: spec/services/calls.md

import Foundation
import SwiftUI
import CallKit

/// A snapshot, an app event and a VoIP push can all describe one call.
/// Share only the local random UUID and expiry, never a contact or Focus
/// status. A real second call has a new UUID and is decided by iOS again.
public enum XauXatIncomingCallPolicy {
    private static let key = "xauxat.filteredCallExpiries"
    private static let lock = NSLock()

    public static func filtered(_ id: String?, now: Date = Date()) -> Bool {
        guard let id, let uuid = UUID(uuidString: id) else { return false }
        return contains(uuid.uuidString, now: now)
    }

    /// Whether the user declined this call of the contact before its invitation arrived.
    public static func declined(chatId: String, wire: UUID, now: Date = Date()) -> Bool {
        contains(declineKey(chatId, wire), now: now)
    }

    public static func decline(chatId: String, wire: UUID, now: Date = Date()) {
        insert(declineKey(chatId, wire), now: now)
    }

    // The caller chose the identifier, so it only counts together with the contact.
    private static func declineKey(_ chatId: String, _ wire: UUID) -> String {
        chatId + "/" + wire.uuidString
    }

    private static func contains(_ call: String, now: Date) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        let entries = groupDefaults.dictionary(forKey: key) as? [String: Double] ?? [:]
        let live = entries.filter { $0.value > now.timeIntervalSince1970 }
        if entries.count != live.count { groupDefaults.set(live, forKey: key) }
        return live[call] != nil
    }

    @discardableResult
    public static func record(_ error: Error?, id: String?, now: Date = Date()) -> Bool {
        guard let code = (error as? CXErrorCodeIncomingCallError)?.code,
              code == .filteredByDoNotDisturb || code == .filteredByBlockList else { return false }
        guard let id, let uuid = UUID(uuidString: id) else { return true }
        insert(uuid.uuidString, now: now)
        return true
    }

    private static func insert(_ call: String, now: Date) {
        lock.lock()
        defer { lock.unlock() }
        let entries = groupDefaults.dictionary(forKey: key) as? [String: Double] ?? [:]
        var live = entries.filter { $0.value > now.timeIntervalSince1970 }
        live[call] = now.addingTimeInterval(180).timeIntervalSince1970
        groupDefaults.set(live, forKey: key)
    }
}

// Spec: spec/services/calls.md#WebRTCCallOffer
public struct WebRTCCallOffer: Encodable {
    public init(callType: CallType, rtcSession: WebRTCSession) {
        self.callType = callType
        self.rtcSession = rtcSession
    }

    public var callType: CallType
    public var rtcSession: WebRTCSession
}

// Spec: spec/services/calls.md#WebRTCSession
public struct WebRTCSession: Codable {
    public init(rtcSession: String, rtcIceCandidates: String) {
        self.rtcSession = rtcSession
        self.rtcIceCandidates = rtcIceCandidates
    }

    public var rtcSession: String
    public var rtcIceCandidates: String
}

// Spec: spec/services/calls.md#WebRTCExtraInfo
public struct WebRTCExtraInfo: Codable {
    public var rtcSession: String?

    public init(rtcSession: String? = nil, rtcIceCandidates: String) {
        self.rtcSession = rtcSession
        self.rtcIceCandidates = rtcIceCandidates
    }

    public var rtcIceCandidates: String
}

// Spec: spec/services/calls.md#RcvCallInvitation
public struct RcvCallInvitation: Decodable {
    public var user: User
    public var contact: Contact
    public var callType: CallType
    public var sharedKey: String?
    /// Made on this device. It identifies the call to iOS.
    public var callUUID: String?
    /// Retained when CallKit displays a different UUID or falls back to in-app UI.
    /// This is assigned locally and never decoded from the peer.
    public var coreCallUUID: String? = nil
    /// The call's identifier on both phones. The contact chose it, so it is only
    /// compared for calls of the same contact.
    public var wireCallUUID: String?
    public var callTs: Date
    public var callTypeText: LocalizedStringKey {
        get {
            switch callType.media {
            case .video: return sharedKey == nil ? "video call (not e2e encrypted)" : "**e2e encrypted** video call"
            case .audio: return sharedKey == nil ? "audio call (not e2e encrypted)" : "**e2e encrypted** audio call"
            }
        }
    }

    private enum CodingKeys: String, CodingKey {
        case user, contact, callType, sharedKey, callUUID, wireCallUUID, callTs
    }

    public static let sampleData = RcvCallInvitation(
        user: User.sampleData,
        contact: Contact.sampleData,
        callType: CallType(media: .audio, capabilities: CallCapabilities(encryption: false)),
        callTs: .now
    )
}

// Spec: spec/services/calls.md#CallType
public struct CallType: Codable {
    public init(media: CallMediaType, capabilities: CallCapabilities) {
        self.media = media
        self.capabilities = capabilities
    }

    public var media: CallMediaType
    public var capabilities: CallCapabilities
}

public enum CallMediaType: String, Codable, Equatable {
    case video = "video"
    case audio = "audio"
}

public enum CallMediaSource: String, Codable, Equatable {
  case mic = "mic"
  case camera = "camera"
  case screenAudio = "screenAudio"
  case screenVideo = "screenVideo"
  case unknown = "unknown"
}

public enum VideoCamera: String, Codable, Equatable {
    case user = "user"
    case environment = "environment"
}

public struct CallCapabilities: Codable, Equatable {
    public var encryption: Bool

    public init(encryption: Bool) {
        self.encryption = encryption
    }
}

public enum WebRTCCallStatus: String, Encodable {
    case connected = "connected"
    case connecting = "connecting"
    case disconnected = "disconnected"
    case failed = "failed"
}
