//
//  XauXatCallWakeState.swift
//  SimpleXChat
//
//  What one profile keeps for call wake: its registration with the service, the
//  key it rings each contact with and the key each contact sent it. Storage is
//  in KeyChain.swift.
//

import Foundation

public struct XauXatCallWakeState: Codable, Equatable {
    /// The registration last confirmed by the service.
    public struct Registration: Codable, Equatable {
        public var token: String
        public var environment: String
        public var at: Date
    }

    /// The key that rings one contact.
    public struct Outgoing: Codable, Equatable {
        public var privateKey: Data
        public var announcedAt: Date?
        /// When the service last answered that it does not know this key.
        public var unknownAt: Date?
    }

    /// The key one contact rings this device with.
    public struct Incoming: Codable, Equatable {
        public var chatId: String
        public var ringKey: Data
        /// Whether the service has this key.
        public var registered: Bool
    }

    private static let ringKeySize = 32
    private static let announceInterval: TimeInterval = 24 * 60 * 60

    /// Private key that identifies this device to the service.
    public var registrationKey: Data?
    public var registration: Registration?
    /// Whether a register request may have reached the service without its answer
    /// being stored here. The service may then hold a new registration without caps.
    public var registrationOutcomeUnknown = false
    /// By chat ID.
    public var outgoing: [String: Outgoing] = [:]
    /// By cap, at most one per chat ID.
    public var incoming: [String: Incoming] = [:]
    /// Caps still to be removed from the service.
    public var pendingRemovals: [String] = []

    public init() {}

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        registrationKey = try container.decodeIfPresent(Data.self, forKey: .registrationKey)
        registration = try container.decodeIfPresent(Registration.self, forKey: .registration)
        registrationOutcomeUnknown = try container.decodeIfPresent(Bool.self, forKey: .registrationOutcomeUnknown) ?? false
        outgoing = try container.decodeIfPresent([String: Outgoing].self, forKey: .outgoing) ?? [:]
        incoming = try container.decodeIfPresent([String: Incoming].self, forKey: .incoming) ?? [:]
        pendingRemovals = try container.decodeIfPresent([String].self, forKey: .pendingRemovals) ?? []
    }

    public mutating func ensureRegistrationKey() -> Data {
        if let key = registrationKey { return key }
        let key = XauXatCallWake.newPrivateKey()
        registrationKey = key
        return key
    }

    /// Marks the outcome of a register request as unknown until `registered` stores
    /// it. To be saved before the request is sent. Returns the key to sign with and
    /// whether the outcome of an earlier request was still unknown.
    public mutating func beginRegistration() -> (privateKey: Data, afterUnknownOutcome: Bool) {
        let afterUnknownOutcome = registrationOutcomeUnknown
        registrationOutcomeUnknown = true
        return (ensureRegistrationKey(), afterUnknownOutcome)
    }

    /// The private key that rings this contact, created if missing.
    public mutating func outgoingKey(chatId: String) -> Data {
        if let existing = outgoing[chatId] { return existing.privateKey }
        let key = XauXatCallWake.newPrivateKey()
        outgoing[chatId] = Outgoing(privateKey: key)
        return key
    }

    /// Stores the key a contact sent, replacing its previous one. A key already
    /// held for another contact moves to this one. Returns false if nothing changed.
    public mutating func acceptPeerKey(chatId: String, ringKey: Data) -> Bool {
        guard ringKey.count == Self.ringKeySize else { return false }
        let cap = XauXatCallWake.id(publicKey: ringKey)
        guard incoming[cap]?.chatId != chatId else { return false }
        revokeIncoming(chatId: chatId)
        pendingRemovals.removeAll { $0 == cap }
        incoming[cap] = Incoming(chatId: chatId, ringKey: ringKey, registered: false)
        return true
    }

    public mutating func removeContact(chatId: String) {
        outgoing[chatId] = nil
        revokeIncoming(chatId: chatId)
    }

    /// Records what the service confirmed. A registration it has just `created`
    /// holds no caps: all have to be sent and none removed. After an unknown
    /// outcome an existing registration may be one that the earlier request created,
    /// so all caps are sent again, which is harmless if the service has them.
    public mutating func registered(token: String, environment: String, at: Date, created: Bool, afterUnknownOutcome: Bool) {
        registration = Registration(token: token, environment: environment, at: at)
        registrationOutcomeUnknown = false
        if created || afterUnknownOutcome { unregisterIncoming() }
        if created { pendingRemovals = [] }
    }

    public mutating func registrationLost() {
        registration = nil
        unregisterIncoming()
    }

    /// Whether this contact still has to be sent our key: it never was, or the
    /// service did not know it after the last time, more than 24 hours ago.
    public func shouldAnnounce(chatId: String, now: Date) -> Bool {
        guard let key = outgoing[chatId], let announcedAt = key.announcedAt else { return true }
        guard let unknownAt = key.unknownAt else { return false }
        return unknownAt > announcedAt && now.timeIntervalSince(announcedAt) > Self.announceInterval
    }

    private mutating func revokeIncoming(chatId: String) {
        for cap in incoming.filter({ $0.value.chatId == chatId }).keys {
            incoming[cap] = nil
            if !pendingRemovals.contains(cap) { pendingRemovals.append(cap) }
        }
    }

    private mutating func unregisterIncoming() {
        for cap in incoming.keys {
            incoming[cap]?.registered = false
        }
    }
}
