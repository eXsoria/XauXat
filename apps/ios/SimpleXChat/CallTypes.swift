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
        lock.lock()
        defer { lock.unlock() }
        let entries = groupDefaults.dictionary(forKey: key) as? [String: Double] ?? [:]
        let live = entries.filter { $0.value > now.timeIntervalSince1970 }
        if entries.count != live.count { groupDefaults.set(live, forKey: key) }
        return live[uuid.uuidString] != nil
    }

    @discardableResult
    public static func record(_ error: Error?, id: String?, now: Date = Date()) -> Bool {
        guard let code = (error as? CXErrorCodeIncomingCallError)?.code,
              code == .filteredByDoNotDisturb || code == .filteredByBlockList else { return false }
        guard let id, let uuid = UUID(uuidString: id) else { return true }
        lock.lock()
        defer { lock.unlock() }
        let entries = groupDefaults.dictionary(forKey: key) as? [String: Double] ?? [:]
        var live = entries.filter { $0.value > now.timeIntervalSince1970 }
        live[uuid.uuidString] = now.addingTimeInterval(180).timeIntervalSince1970
        groupDefaults.set(live, forKey: key)
        return true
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
    public init(rtcIceCandidates: String) {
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
    public var callUUID: String?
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
        case user, contact, callType, sharedKey, callUUID, callTs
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
