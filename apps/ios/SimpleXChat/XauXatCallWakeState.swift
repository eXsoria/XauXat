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
        /// When this key first rang the contact. A used key is replaced in time, so
        /// that the service cannot follow one contact's calls by it.
        public var usedAt: Date?
        /// The key this one replaced, until this one has rung the contact.
        public var previousKey: Data?
    }

    /// The key one contact rings this device with.
    public struct Incoming: Codable, Equatable {
        public var chatId: String
        public var ringKey: Data
        /// When the contact last sent this key. Nil in states stored without it.
        public var acceptedAt: Date?

        /// Whether it is too early to accept another change to this entry. A time in
        /// the future means that the clock was set back, and limits nothing.
        fileprivate func isRecent(_ now: Date) -> Bool {
            guard let acceptedAt else { return false }
            return (0...XauXatCallWakeState.peerKeyInterval).contains(now.timeIntervalSince(acceptedAt))
        }
    }

    /// Room kept for contacts that are still to send their key.
    private static let spareRingKeys = 16
    private static let announceInterval: TimeInterval = 24 * 60 * 60
    private static let peerKeyInterval: TimeInterval = 60 * 60

    /// Private key that identifies this device to the service.
    public var registrationKey: Data?
    /// Private key that opens the pushes sealed for this device.
    public var pushKey: Data?
    public var registration: Registration?
    /// Whether a register request may have reached the service without its answer
    /// being stored here. The service may then hold a new registration without keys.
    public var registrationOutcomeUnknown = false
    /// By chat ID.
    public var outgoing: [String: Outgoing] = [:]
    /// By cap, at most one per chat ID.
    public var incoming: [String: Incoming] = [:]
    /// Keys that contacts replaced, by cap. The service may ring with them until it
    /// confirms the new set, which only happens while the app runs.
    public var replaced: [String: Incoming] = [:]
    /// Public keys whose private half nobody has. They keep the service from
    /// counting contacts.
    public var decoys: [Data] = []
    /// Counts the changes to `incoming`.
    public var revision = 0
    /// The revision the service holds, nil if it may hold no keys at all.
    public var syncedRevision: Int?
    /// The revision `decoys` were last arranged for.
    public var decoysRevision: Int?

    public init() {}

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        registrationKey = try container.decodeIfPresent(Data.self, forKey: .registrationKey)
        registration = try container.decodeIfPresent(Registration.self, forKey: .registration)
        registrationOutcomeUnknown = try container.decodeIfPresent(Bool.self, forKey: .registrationOutcomeUnknown) ?? false
        outgoing = try container.decodeIfPresent([String: Outgoing].self, forKey: .outgoing) ?? [:]
        incoming = try container.decodeIfPresent([String: Incoming].self, forKey: .incoming) ?? [:]
        pushKey = try container.decodeIfPresent(Data.self, forKey: .pushKey)
        replaced = try container.decodeIfPresent([String: Incoming].self, forKey: .replaced) ?? [:]
        decoys = try container.decodeIfPresent([Data].self, forKey: .decoys) ?? []
        revision = try container.decodeIfPresent(Int.self, forKey: .revision) ?? 0
        syncedRevision = try container.decodeIfPresent(Int.self, forKey: .syncedRevision)
        decoysRevision = try container.decodeIfPresent(Int.self, forKey: .decoysRevision)
    }

    public mutating func ensureRegistrationKey() -> Data {
        if let key = registrationKey { return key }
        let key = XauXatCallWake.newPrivateKey()
        registrationKey = key
        return key
    }

    /// Marks the outcome of a register request as unknown until `registered` stores
    /// it. To be saved before the request is sent. Returns the key to sign with, the
    /// one that opens pushes and whether the outcome of an earlier request was still
    /// unknown.
    public mutating func beginRegistration() -> (privateKey: Data, pushKey: Data, afterUnknownOutcome: Bool) {
        let afterUnknownOutcome = registrationOutcomeUnknown
        registrationOutcomeUnknown = true
        let pushKey = pushKey ?? XauXatCallWake.newPushKey()
        self.pushKey = pushKey
        return (ensureRegistrationKey(), pushKey, afterUnknownOutcome)
    }

    /// The private key that rings this contact, created if missing.
    public mutating func outgoingKey(chatId: String) -> Data {
        if let existing = outgoing[chatId] { return existing.privateKey }
        let key = XauXatCallWake.newPrivateKey()
        outgoing[chatId] = Outgoing(privateKey: key)
        return key
    }

    /// Stores the key a contact sent, replacing its previous one. A key already
    /// held for another contact moves to this one. A contact repeats its key only
    /// when the service does not know it, so the same key is sent there again.
    /// Returns false if nothing changed.
    ///
    /// Every change costs a request from a budget the service shares between all
    /// devices. An entry therefore changes at most once an hour, also when another
    /// contact sends its key: contacts passing keys around would free each other.
    public mutating func acceptPeerKey(chatId: String, ringKey: Data, now: Date = Date()) -> Bool {
        guard ringKey.count == XauXatCallWake.keySize else { return false }
        let cap = XauXatCallWake.id(publicKey: ringKey)
        guard !incoming.contains(where: { ($0.key == cap || $0.value.chatId == chatId) && $0.value.isRecent(now) })
        else { return false }
        for (oldCap, entry) in incoming where entry.chatId == chatId && oldCap != cap {
            incoming[oldCap] = nil
            // The service can only have the oldest of several replaced keys.
            if !replaced.values.contains(where: { $0.chatId == chatId }) { replaced[oldCap] = entry }
        }
        replaced[cap] = nil
        incoming[cap] = Incoming(chatId: chatId, ringKey: ringKey, acceptedAt: now)
        revision += 1
        return true
    }

    /// Who rings with this cap, also if the service has yet to learn their new key.
    public func peer(cap: String) -> Incoming? {
        incoming[cap] ?? replaced[cap]
    }

    public mutating func removeContact(chatId: String) {
        outgoing[chatId] = nil
        let count = incoming.count + replaced.count
        incoming = incoming.filter { $0.value.chatId != chatId }
        replaced = replaced.filter { $0.value.chatId != chatId }
        if incoming.count + replaced.count != count { revision += 1 }
    }

    /// Records what the service confirmed. A registration it has just `created`
    /// holds no keys. After an unknown outcome an existing registration may be one
    /// that the earlier request created, so the keys are sent again as well.
    public mutating func registered(token: String, environment: String, at: Date, created: Bool, afterUnknownOutcome: Bool) {
        registration = Registration(token: token, environment: environment, at: at)
        registrationOutcomeUnknown = false
        if created || afterUnknownOutcome { syncedRevision = nil }
    }

    public mutating func registrationLost() {
        registration = nil
        syncedRevision = nil
    }

    public var needsSync: Bool { syncedRevision != revision }

    /// The complete set of keys to send to the service: those of contacts, hidden
    /// among decoys. To be saved before it is sent. Its size is the smallest allowed
    /// one with room to spare. Beyond the largest, the contacts who sent their key
    /// last are included.
    ///
    /// The service can compare a set with the one before. Each change therefore
    /// also replaces several decoys, so that it does not tell which keys are real.
    public mutating func ringKeysToSend() -> [Data] {
        let sizes = XauXatCallWake.ringKeyCounts
        let largest = sizes[sizes.count - 1]
        let keys = incoming.values
            .sorted { ($0.acceptedAt ?? .distantPast, $0.chatId) > ($1.acceptedAt ?? .distantPast, $1.chatId) }
            .prefix(largest).map(\.ringKey)
        let size = sizes.first { $0 >= keys.count + Self.spareRingKeys } ?? largest
        if decoysRevision != revision {
            decoys.shuffle()
            decoys.removeFirst(min(decoys.count, Int.random(in: 8...16)))
            decoysRevision = revision
        }
        decoys.removeFirst(max(0, decoys.count - (size - keys.count)))
        while decoys.count < size - keys.count {
            guard let decoy = XauXatCallWake.publicKey(privateKey: XauXatCallWake.newPrivateKey()) else { break }
            decoys.append(decoy)
        }
        return keys + decoys
    }

    /// The service confirmed the set made at `revision`. It no longer rings with
    /// keys that were replaced before then.
    public mutating func synced(revision: Int) {
        syncedRevision = revision
        if !needsSync { replaced = [:] }
    }

    /// The private keys to ring this contact with, in the order to try them. The
    /// contact's device passes a new key on only when it runs, so the one before is
    /// a second attempt.
    public func ringKeys(chatId: String) -> [Data] {
        guard let key = outgoing[chatId] else { return [] }
        return (key.announcedAt == nil ? [] : [key.privateKey]) + (key.previousKey.map { [$0] } ?? [])
    }

    /// The service accepted a ring made with this key.
    public mutating func rang(chatId: String, privateKey: Data, now: Date) {
        guard outgoing[chatId]?.privateKey == privateKey else { return }
        outgoing[chatId]?.previousKey = nil
        if outgoing[chatId]?.usedAt == nil { outgoing[chatId]?.usedAt = now }
    }

    /// Whether a key that has rung its contact is old enough to be replaced.
    public func shouldRotate(chatId: String, now: Date) -> Bool {
        guard let key = outgoing[chatId], key.usedAt != nil, let announcedAt = key.announcedAt else { return false }
        return now.timeIntervalSince(announcedAt) > Self.announceInterval
    }

    /// Replaces the key. The new one still has to be announced.
    public mutating func rotate(chatId: String) {
        guard let key = outgoing[chatId] else { return }
        outgoing[chatId] = Outgoing(privateKey: XauXatCallWake.newPrivateKey(), previousKey: key.privateKey)
    }

    /// Whether this contact still has to be sent our key: it never was, or the
    /// service did not know it after the last time, more than 24 hours ago.
    public func shouldAnnounce(chatId: String, now: Date) -> Bool {
        guard let key = outgoing[chatId], let announcedAt = key.announcedAt else { return true }
        guard let unknownAt = key.unknownAt else { return false }
        return unknownAt > announcedAt && now.timeIntervalSince(announcedAt) > Self.announceInterval
    }
}
