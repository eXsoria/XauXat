//
//  KeyChain.swift
//  SimpleXChat
//
//  Created by Evgeny on 04/09/2022.
//  Copyright © 2022 SimpleX Chat. All rights reserved.
//

import Foundation
import Security
import LocalAuthentication
import CryptoKit
import CommonCrypto

private let ACCESS_POLICY: CFString = kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
private let ACCESS_GROUP_INFO_KEY = "XauXatKeychainAccessGroup"
private let DATABASE_PASSWORD_ITEM: String = "databasePassword"
private let DECOY_DATABASE_PASSWORD_ITEM: String = "databasePassword.localProfile"
private let APP_PASSWORD_ITEM: String = "appPassword"
private let APP_PIN_ATTEMPT_STATE_ITEM: String = "appPINAttemptState"
private let SELF_DESTRUCT_PASSWORD_ITEM: String = "selfDestructPassword"
private let DECOY_PASSWORD_ITEM: String = "localProfilePassword"
private let PRIMARY_VAULT_PINS_ITEM = "vaultPINs.v1"
private let PRIMARY_CONVERSATION_LOCKS_ITEM: String = "conversationLocks"
private let DECOY_CONVERSATION_LOCKS_ITEM: String = "conversationLocks.localProfile"
private let PRIMARY_HIDDEN_CHATS_ITEM: String = "hiddenChats"
private let DECOY_HIDDEN_CHATS_ITEM: String = "hiddenChats.localProfile"
private let PRIMARY_PROTECTED_PROFILES_ITEM: String = "protectedProfiles"
private let DECOY_PROTECTED_PROFILES_ITEM: String = "protectedProfiles.localProfile"
private let PRIMARY_PROTECTED_PROFILE_PASSWORDS_ITEM: String = "protectedProfilePasswords"
private let DECOY_PROTECTED_PROFILE_PASSWORDS_ITEM: String = "protectedProfilePasswords.localProfile"
private let CODE_LOCKED_ATTEMPTS_PREFIX: String = "codeLockedAttempts"
private let PRIMARY_CONTACT_INVITE_POLICIES_ITEM: String = "contactInvitePolicies"
private let DECOY_CONTACT_INVITE_POLICIES_ITEM: String = "contactInvitePolicies.localProfile"
private let CONTACT_INVITE_ENVELOPE_QUERY_ITEM: String = "xau_invite"
private let PRIMARY_EXPIRED_CONTACT_INVITE_ENVELOPES_ITEM: String = "expiredContactInviteEnvelopes"
private let DECOY_EXPIRED_CONTACT_INVITE_ENVELOPES_ITEM: String = "expiredContactInviteEnvelopes.localProfile"
private let PRIMARY_GROUP_ACCESS_POLICIES_ITEM: String = "groupAccessPolicies"
private let DECOY_GROUP_ACCESS_POLICIES_ITEM: String = "groupAccessPolicies.localProfile"
private let PRIMARY_ONE_TIME_GROUP_INVITES_ITEM: String = "oneTimeGroupInvites"
private let DECOY_ONE_TIME_GROUP_INVITES_ITEM: String = "oneTimeGroupInvites.localProfile"
private let GROUP_ACCESS_ATTEMPTS_PREFIX: String = "groupAccessAttempts"
private let GROUP_ACCESS_EXPIRED_PREFIX: String = "groupAccessExpired"
private let PRIMARY_CALL_WAKE_ITEM: String = "callWake"
private let DECOY_CALL_WAKE_ITEM: String = "callWake.localProfile"

public enum XauXatStorageScope: Sendable {
    case primary
    case decoy
}

private let xauXatStorageScopeLock = NSLock()
private var activeXauXatStorageScope: XauXatStorageScope = .primary

public func xauXatStorageScope() -> XauXatStorageScope {
    xauXatStorageScopeLock.lock()
    defer { xauXatStorageScopeLock.unlock() }
    return activeXauXatStorageScope
}

public func setXauXatStorageScope(_ scope: XauXatStorageScope) {
    xauXatStorageScopeLock.lock()
    activeXauXatStorageScope = scope
    xauXatStorageScopeLock.unlock()
}

// Storage roles are independent of their physical directory and Keychain
// namespace. Promotion changes one Keychain record, keeping the decoy's
// databases, attachments and all profile-specific secrets together.
private let XAUXAT_STORAGE_ROLES = "localProfileStorageRoles"
private let XAUXAT_STORAGE_PROMOTION = "localProfileStoragePromotion"
private let xauXatStorageRolesLock = NSRecursiveLock()
private let xauXatStoragePromotionLock = NSRecursiveLock()

private struct XauXatStorageRoles: Codable, Equatable {
    var primary = "primary"
    var decoy = "localProfile"
    var pinGeneration: String? = nil

    var valid: Bool {
        func validSlot(_ slot: String) -> Bool {
            slot == "primary" || slot == "localProfile" || UUID(uuidString: slot) != nil
        }
        return primary != decoy && validSlot(primary) && validSlot(decoy)
            && (pinGeneration == nil || UUID(uuidString: pinGeneration!) != nil)
    }
}

private struct XauXatStoragePromotion: Codable {
    let source: XauXatStorageRoles
    let target: XauXatStorageRoles
}

private func xauXatReadStorageRoles() -> XauXatStorageRoles? {
    let data: Data
    do {
        guard let stored = try readItemData(forKey: XAUXAT_STORAGE_ROLES) else { return XauXatStorageRoles() }
        data = stored
    } catch { return nil }
    guard let roles = try? JSONDecoder().decode(XauXatStorageRoles.self, from: data),
          roles.valid else { return nil }
    return roles
}

func xauXatStorageSlot(_ scope: XauXatStorageScope) -> String {
    xauXatStorageRolesLock.lock()
    defer { xauXatStorageRolesLock.unlock() }
    guard let roles = xauXatReadStorageRoles() else { return "unavailable" }
    return scope == .primary ? roles.primary : roles.decoy
}

private func xauXatResolvedKeychainName(_ key: String) -> String? {
    guard let roles = xauXatReadStorageRoles() else { return nil }
    if [APP_PASSWORD_ITEM, DECOY_PASSWORD_ITEM, SELF_DESTRUCT_PASSWORD_ITEM].contains(key) {
        return roles.pinGeneration.map { "\(key).roles.\($0)" } ?? key
    }
    let scopedItems = [
        DATABASE_PASSWORD_ITEM, PRIMARY_VAULT_PINS_ITEM, PRIMARY_CONVERSATION_LOCKS_ITEM, PRIMARY_HIDDEN_CHATS_ITEM,
        PRIMARY_PROTECTED_PROFILES_ITEM, PRIMARY_PROTECTED_PROFILE_PASSWORDS_ITEM,
        PRIMARY_CONTACT_INVITE_POLICIES_ITEM, PRIMARY_EXPIRED_CONTACT_INVITE_ENVELOPES_ITEM,
        PRIMARY_GROUP_ACCESS_POLICIES_ITEM, PRIMARY_ONE_TIME_GROUP_INVITES_ITEM, PRIMARY_CALL_WAKE_ITEM
    ]
    func scopedName(_ base: String, _ slot: String) -> String {
        switch slot {
        case "primary": return base
        case "localProfile": return base + ".localProfile"
        default: return base + ".profile." + slot
        }
    }
    for base in scopedItems {
        if key == base { return scopedName(base, roles.primary) }
        if key == base + ".localProfile" { return scopedName(base, roles.decoy) }
    }
    for prefix in ["expressionLibrary", CODE_LOCKED_ATTEMPTS_PREFIX, GROUP_ACCESS_ATTEMPTS_PREFIX, GROUP_ACCESS_EXPIRED_PREFIX] {
        for (name, slot) in [("primary", roles.primary), ("localProfile", roles.decoy)] {
            let start = prefix + "." + name + "."
            if key.hasPrefix(start) {
                return prefix + "." + slot + "." + key.dropFirst(start.count)
            }
        }
    }
    return key
}

public func xauXatStoragePromotionPending() -> Bool {
    getItemString(forKey: XAUXAT_STORAGE_PROMOTION) != nil
}

/// The caller must stop/close its controller before starting or resuming a
/// promotion. The journal is persisted before erasure, so an interrupted
/// Keychain commit can finish on the next launch without erasing the decoy.
@discardableResult
public func xauXatPromoteDecoyStorage(appPIN: String, decoyPIN: String) -> Bool {
    xauXatStoragePromotionLock.lock()
    defer { xauXatStoragePromotionLock.unlock() }
    if xauXatStoragePromotionPending() { return xauXatResumeStoragePromotion() }
    guard !appPIN.isEmpty, !decoyPIN.isEmpty, appPIN != decoyPIN,
          hasDecoyDatabase(), kcDecoyDatabasePassword.get() != nil,
          let source = xauXatReadStorageRoles() else { return false }
    let generation = UUID().uuidString
    let target = XauXatStorageRoles(primary: source.decoy, decoy: generation, pinGeneration: generation)
    guard setItemString(appPIN, forKey: APP_PASSWORD_ITEM + ".roles." + generation),
          setItemString(decoyPIN, forKey: DECOY_PASSWORD_ITEM + ".roles." + generation),
          let data = try? JSONEncoder().encode(XauXatStoragePromotion(source: source, target: target)),
          let value = String(data: data, encoding: .utf8),
          setItemString(value, forKey: XAUXAT_STORAGE_PROMOTION) else { return false }
    return xauXatResumeStoragePromotion()
}

@discardableResult
public func xauXatResumeStoragePromotion() -> Bool {
    xauXatStoragePromotionLock.lock()
    defer { xauXatStoragePromotionLock.unlock() }
    guard let value = getItemString(forKey: XAUXAT_STORAGE_PROMOTION) else { return true }
    guard let data = value.data(using: .utf8),
          let plan = try? JSONDecoder().decode(XauXatStoragePromotion.self, from: data),
          plan.source.valid, plan.target.valid,
          plan.target.primary == plan.source.decoy,
          plan.target.decoy != plan.source.primary,
          let current = xauXatReadStorageRoles() else { return false }
    if current != plan.target {
        guard current == plan.source, hasDecoyDatabase(), kcDecoyDatabasePassword.get() != nil,
              destroyXauXatStorage(.primary),
              let rolesData = try? JSONEncoder().encode(plan.target),
              let rolesValue = String(data: rolesData, encoding: .utf8),
              setItemString(rolesValue, forKey: XAUXAT_STORAGE_ROLES) else { return false }
    }
    // A fresh PIN namespace has no duress PIN. Old PINs cannot select the
    // erased identity, even if interrupted before preference cleanup.
    return deleteItem(forKey: XAUXAT_STORAGE_PROMOTION)
}

public let kcPrimaryDatabasePassword = KeyChainItem(forKey: DATABASE_PASSWORD_ITEM)

public let kcDecoyDatabasePassword = KeyChainItem(forKey: DECOY_DATABASE_PASSWORD_ITEM)

public var kcDatabasePassword: KeyChainItem {
    xauXatStorageScope() == .decoy ? kcDecoyDatabasePassword : kcPrimaryDatabasePassword
}

public let kcAppPassword = KeyChainItem(forKey: APP_PASSWORD_ITEM)

public let kcAppPINAttemptState = KeyChainItem(forKey: APP_PIN_ATTEMPT_STATE_ITEM)
public let kcDeletionPINAttemptState = KeyChainItem(forKey: "deletionPINAttemptState")

public let kcSelfDestructPassword = KeyChainItem(forKey: SELF_DESTRUCT_PASSWORD_ITEM)

public let kcDecoyPassword = KeyChainItem(forKey: DECOY_PASSWORD_ITEM)

/// Only a confirmed missing item permits system authentication at app unlock.
public func xauXatDecoyPINConfigured() throws -> Bool {
    xauXatStorageRolesLock.lock()
    defer { xauXatStorageRolesLock.unlock() }
    guard let key = xauXatResolvedKeychainName(DECOY_PASSWORD_ITEM) else { throw VaultStorageError.unavailable }
    return try readItemData(forKey: key) != nil
}


private let kcPrimaryConversationLocks = KeyChainItem(forKey: PRIMARY_CONVERSATION_LOCKS_ITEM)
private let kcDecoyConversationLocks = KeyChainItem(forKey: DECOY_CONVERSATION_LOCKS_ITEM)
private let kcPrimaryHiddenChats = KeyChainItem(forKey: PRIMARY_HIDDEN_CHATS_ITEM)
private let kcDecoyHiddenChats = KeyChainItem(forKey: DECOY_HIDDEN_CHATS_ITEM)
private let kcPrimaryProtectedProfiles = KeyChainItem(forKey: PRIMARY_PROTECTED_PROFILES_ITEM)
private let kcDecoyProtectedProfiles = KeyChainItem(forKey: DECOY_PROTECTED_PROFILES_ITEM)
private let kcPrimaryProtectedProfilePasswords = KeyChainItem(forKey: PRIMARY_PROTECTED_PROFILE_PASSWORDS_ITEM)
private let kcDecoyProtectedProfilePasswords = KeyChainItem(forKey: DECOY_PROTECTED_PROFILE_PASSWORDS_ITEM)
private let kcPrimaryContactInvitePolicies = KeyChainItem(forKey: PRIMARY_CONTACT_INVITE_POLICIES_ITEM)
private let kcDecoyContactInvitePolicies = KeyChainItem(forKey: DECOY_CONTACT_INVITE_POLICIES_ITEM)
private let kcPrimaryGroupAccessPolicies = KeyChainItem(forKey: PRIMARY_GROUP_ACCESS_POLICIES_ITEM)
private let kcDecoyGroupAccessPolicies = KeyChainItem(forKey: DECOY_GROUP_ACCESS_POLICIES_ITEM)
private let kcPrimaryOneTimeGroupInvites = KeyChainItem(forKey: PRIMARY_ONE_TIME_GROUP_INVITES_ITEM)
private let kcDecoyOneTimeGroupInvites = KeyChainItem(forKey: DECOY_ONE_TIME_GROUP_INVITES_ITEM)
private let kcPrimaryCallWake = KeyChainItem(forKey: PRIMARY_CALL_WAKE_ITEM)
private let kcDecoyCallWake = KeyChainItem(forKey: DECOY_CALL_WAKE_ITEM)
private let xauXatCallWakeLock = NSLock()
private let xauXatContactInvitePoliciesLock = NSLock()
private let xauXatExpiredContactInviteEnvelopesLock = NSLock()
private let xauXatGroupAccessPoliciesLock = NSLock()
private let xauXatOneTimeGroupInvitesLock = NSLock()
private let kcPrimaryExpiredContactInviteEnvelopes = KeyChainItem(forKey: PRIMARY_EXPIRED_CONTACT_INVITE_ENVELOPES_ITEM)
private let kcDecoyExpiredContactInviteEnvelopes = KeyChainItem(forKey: DECOY_EXPIRED_CONTACT_INVITE_ENVELOPES_ITEM)

private var kcConversationLocks: KeyChainItem {
    xauXatStorageScope() == .decoy ? kcDecoyConversationLocks : kcPrimaryConversationLocks
}

// One atomic Keychain item per physical store. Empty records retain the
// previous app-authentication policy for IDs saved before per-chat methods.
public func xauXatConversationLocks() throws -> [String: Data] {
    xauXatStorageRolesLock.lock()
    defer { xauXatStorageRolesLock.unlock() }
    guard let key = xauXatResolvedKeychainName(kcConversationLocks.forKey) else { throw VaultStorageError.unavailable }
    guard let data = try readItemData(forKey: key) else { return [:] }
    if let ids = try? JSONDecoder().decode(Set<String>.self, from: data) {
        return Dictionary(uniqueKeysWithValues: ids.map { ($0, Data()) })
    }
    return try JSONDecoder().decode([String: Data].self, from: data)
}

public func xauXatIsChatLocked(_ chatID: String) -> Bool {
    do { return try xauXatConversationLocks()[chatID] != nil }
    catch { return true }
}

public func xauXatReplaceConversationLock(_ chatID: String, scope: XauXatStorageScope,
                                          previous: Data?, with next: Data?) throws {
    xauXatStorageRolesLock.lock()
    defer { xauXatStorageRolesLock.unlock() }
    guard scope == xauXatStorageScope(),
          let key = xauXatResolvedKeychainName(kcConversationLocks.forKey) else { throw VaultStorageError.unavailable }
    var records = try xauXatConversationLocks()
    guard records[chatID] == previous, scope == xauXatStorageScope(),
          key == xauXatResolvedKeychainName(kcConversationLocks.forKey) else { throw VaultStorageError.unavailable }
    records[chatID] = next
    let ok = records.isEmpty ? deleteItem(forKey: key) : setItemData(try JSONEncoder().encode(records), forKey: key)
    guard ok else { throw VaultStorageError.unavailable }
}

@discardableResult
public func xauXatRemoveConversationLocks(_ scope: XauXatStorageScope) -> Bool {
    switch scope {
    case .primary: kcPrimaryConversationLocks.remove()
    case .decoy: kcDecoyConversationLocks.remove()
    }
}

private var kcHiddenChats: KeyChainItem {
    xauXatStorageScope() == .decoy ? kcDecoyHiddenChats : kcPrimaryHiddenChats
}

// Pickers must distinguish an empty exclusion list from an unavailable Keychain.
public func xauXatPickerExclusions() -> Set<String>? {
    xauXatStorageRolesLock.lock()
    defer { xauXatStorageRolesLock.unlock() }
    let scope = xauXatStorageScope()
    func read(_ item: KeyChainItem) throws -> Set<String> {
        guard let key = xauXatResolvedKeychainName(item.forKey) else { throw VaultStorageError.unavailable }
        guard let data = try readItemData(forKey: key) else { return [] }
        if item.forKey == kcHiddenChats.forKey { return try HiddenChatStore.decode(data).all }
        if item.forKey == kcConversationLocks.forKey,
           let locks = try? JSONDecoder().decode([String: Data].self, from: data) {
            return Set(locks.keys)
        }
        return try JSONDecoder().decode(Set<String>.self, from: data)
    }
    do {
        let excluded = try read(kcConversationLocks).union(read(kcHiddenChats))
        return scope == xauXatStorageScope() ? excluded : nil
    } catch { return nil }
}

public struct XauXatHiddenGroups: Codable, Equatable {
    public var ids: Set<String>
    public var pin: Data

    public init(ids: Set<String>, pin: Data) {
        self.ids = ids
        self.pin = pin
    }
}

// Save the PIN and group membership together. Older hidden chats stay
// accessible via the existing settings screen until explicitly shown.
private struct HiddenChatStore: Codable {
    var legacy: Set<String> = []
    var groups: [Int64: XauXatHiddenGroups] = [:]

    var all: Set<String> { groups.values.reduce(into: legacy) { $0.formUnion($1.ids) } }

    static func decode(_ data: Data) throws -> Self {
        if let ids = try? JSONDecoder().decode(Set<String>.self, from: data) {
            return Self(legacy: ids)
        }
        return try JSONDecoder().decode(Self.self, from: data)
    }

    static func read() throws -> Self {
        guard let key = xauXatResolvedKeychainName(kcHiddenChats.forKey) else { throw VaultStorageError.unavailable }
        guard let data = try readItemData(forKey: key) else { return Self() }
        return try decode(data)
    }

    func save(scope: XauXatStorageScope) throws {
        guard scope == xauXatStorageScope(),
              let key = xauXatResolvedKeychainName(kcHiddenChats.forKey) else { throw VaultStorageError.unavailable }
        let ok: Bool
        if groups.isEmpty {
            ok = legacy.isEmpty ? deleteItem(forKey: key) : setItemData(try JSONEncoder().encode(legacy.sorted()), forKey: key)
        } else {
            ok = setItemData(try JSONEncoder().encode(self), forKey: key)
        }
        guard ok else { throw VaultStorageError.unavailable }
    }
}

public func xauXatHiddenGroups(userID: Int64) throws -> XauXatHiddenGroups? {
    xauXatStorageRolesLock.lock()
    defer { xauXatStorageRolesLock.unlock() }
    return try HiddenChatStore.read().groups[userID]
}

public func xauXatArchivePINsContain(where matches: (Data) throws -> Bool) throws -> Bool {
    xauXatStorageRolesLock.lock()
    defer { xauXatStorageRolesLock.unlock() }
    return try HiddenChatStore.read().groups.values.contains { try matches($0.pin) }
}

public func xauXatReplaceHiddenGroups(userID: Int64, scope: XauXatStorageScope,
                                     previous: XauXatHiddenGroups?, with next: XauXatHiddenGroups?) throws {
    xauXatStorageRolesLock.lock()
    defer { xauXatStorageRolesLock.unlock() }
    var store = try HiddenChatStore.read()
    guard userID > 0, scope == xauXatStorageScope(), store.groups[userID] == previous else {
        throw VaultStorageError.unavailable
    }
    store.groups[userID] = nil
    if let next {
        // A profile can configure its PIN before archiving the first group.
        guard !next.pin.isEmpty, next.ids.allSatisfy({ $0.hasPrefix("#") }),
              store.all.isDisjoint(with: next.ids) else { throw VaultStorageError.unavailable }
        store.groups[userID] = next
    }
    try store.save(scope: scope)
}

public func xauXatReadHiddenChats() throws -> Set<String> {
    xauXatStorageRolesLock.lock()
    defer { xauXatStorageRolesLock.unlock() }
    return try HiddenChatStore.read().all
}

public func xauXatSettingsHiddenChatIDs() -> Set<String> {
    xauXatStorageRolesLock.lock()
    defer { xauXatStorageRolesLock.unlock() }
    return (try? HiddenChatStore.read().legacy) ?? []
}

public func xauXatIsChatHidden(_ chatID: String) -> Bool {
    (try? xauXatReadHiddenChats().contains(chatID)) ?? true
}

@discardableResult
public func xauXatSetChatHidden(_ chatID: String, hidden: Bool) -> Bool {
    xauXatStorageRolesLock.lock()
    defer { xauXatStorageRolesLock.unlock() }
    let scope = xauXatStorageScope()
    guard var store = try? HiddenChatStore.read(),
          !store.groups.values.contains(where: { $0.ids.contains(chatID) }) else { return false }
    if hidden { store.legacy.insert(chatID) } else { store.legacy.remove(chatID) }
    do { try store.save(scope: scope); return true } catch { return false }
}

public func xauXatForgetDeletedHiddenChat(_ id: String, scope: XauXatStorageScope) throws {
    xauXatStorageRolesLock.lock()
    defer { xauXatStorageRolesLock.unlock() }
    var store = try HiddenChatStore.read()
    guard store.all.contains(id) else { return }
    store.legacy.remove(id)
    if let owner = store.groups.first(where: { $0.value.ids.contains(id) })?.key {
        store.groups[owner]?.ids.remove(id)
    }
    try store.save(scope: scope)
}

@discardableResult
public func xauXatRemoveHiddenChats(_ scope: XauXatStorageScope) -> Bool {
    switch scope {
    case .primary: kcPrimaryHiddenChats.remove()
    case .decoy: kcDecoyHiddenChats.remove()
    }
}

private var kcProtectedProfiles: KeyChainItem {
    xauXatStorageScope() == .decoy ? kcDecoyProtectedProfiles : kcPrimaryProtectedProfiles
}

public func xauXatProtectedProfileIDs() -> Set<Int64> {
    guard let value = kcProtectedProfiles.get(),
          let data = value.data(using: .utf8),
          let ids = try? JSONDecoder().decode([Int64].self, from: data) else { return [] }
    return Set(ids)
}

public func xauXatIsProfileProtected(_ userID: Int64) -> Bool {
    xauXatProtectedProfileIDs().contains(userID)
}

@discardableResult
public func xauXatSyncProtectedProfileIDs(_ userIDs: Set<Int64>) -> Bool {
    guard !userIDs.isEmpty else { return kcProtectedProfiles.remove() }
    guard let data = try? JSONEncoder().encode(userIDs.sorted()),
          let value = String(data: data, encoding: .utf8) else { return false }
    return kcProtectedProfiles.set(value)
}

@discardableResult
public func xauXatRemoveProtectedProfiles(_ scope: XauXatStorageScope) -> Bool {
    switch scope {
    case .primary: kcPrimaryProtectedProfiles.remove()
    case .decoy: kcDecoyProtectedProfiles.remove()
    }
}

private var kcProtectedProfilePasswords: KeyChainItem {
    xauXatStorageScope() == .decoy ? kcDecoyProtectedProfilePasswords : kcPrimaryProtectedProfilePasswords
}

private func xauXatProtectedProfilePasswords() -> [String: String] {
    guard let value = kcProtectedProfilePasswords.get(),
          let data = value.data(using: .utf8),
          let passwords = try? JSONDecoder().decode([String: String].self, from: data) else { return [:] }
    return passwords
}

// Only older builds cached a password to undo hiding on downgrade.
// Clean up that legacy entry when the user explicitly unhides or deletes the profile.
@discardableResult
public func xauXatRemoveProtectedProfilePassword(_ userID: Int64) -> Bool {
    var passwords = xauXatProtectedProfilePasswords()
    guard passwords.removeValue(forKey: String(userID)) != nil else { return true }
    guard !passwords.isEmpty else { return kcProtectedProfilePasswords.remove() }
    guard let data = try? JSONEncoder().encode(passwords),
          let value = String(data: data, encoding: .utf8) else { return false }
    return kcProtectedProfilePasswords.set(value)
}

@discardableResult
public func xauXatRemoveProtectedProfilePasswords(_ scope: XauXatStorageScope) -> Bool {
    switch scope {
    case .primary: kcPrimaryProtectedProfilePasswords.remove()
    case .decoy: kcDecoyProtectedProfilePasswords.remove()
    }
}

public enum XauXatContactInviteState: String, Codable, Sendable {
    case active
    case used
    case expired
    case revoked
}

public struct XauXatContactInvitePermissions: Codable, Hashable, Sendable {
    public var messages: Bool
    public var calls: Bool

    public init(messages: Bool = true, calls: Bool = true) {
        self.messages = messages
        self.calls = calls
    }

    public var isRestricted: Bool { !messages || !calls }
}

// Only the encrypted QR payload is persisted. The sender sees the code
// during creation and must send it separately.
public enum XauXatContactInviteLock: Codable, Hashable, Sendable {
    case preparing(UUID)
    case protectedLink(String)
}

public struct XauXatContactInvitePolicy: Codable, Hashable, Sendable {
    public var connectionId: Int64
    public var createdAt: Date
    public var expiresAt: Date?
    public var maxObservedAt: Date
    public var state: XauXatContactInviteState
    public var permissions: XauXatContactInvitePermissions?
    public var bundleId: String?
    public var maxUses: Int?
    public var inviteLock: XauXatContactInviteLock?
    public var preparingUserID: Int64?

    public init(
        connectionId: Int64,
        createdAt: Date,
        expiresAt: Date? = nil,
        permissions: XauXatContactInvitePermissions? = nil,
        bundleId: String? = nil,
        maxUses: Int? = nil,
        inviteLock: XauXatContactInviteLock? = nil,
        preparingUserID: Int64? = nil
    ) {
        self.connectionId = connectionId
        self.createdAt = createdAt
        self.expiresAt = expiresAt
        self.maxObservedAt = createdAt
        self.state = .active
        self.permissions = permissions
        self.bundleId = bundleId
        self.maxUses = maxUses
        self.inviteLock = inviteLock
        self.preparingUserID = preparingUserID
    }

    public var isExpired: Bool { state == .expired }
}

/// For a pending native invitation, no advanced policy means an active invite.
/// Do not classify the empty policy list using vacuous allSatisfy truth.
public func xauXatPendingContactInviteStatus(_ policies: [XauXatContactInvitePolicy]) -> String {
    if policies.isEmpty || policies.contains(where: { $0.state == .active }) { return "Active" }
    if policies.allSatisfy({ $0.state == .used }) { return "Fully used" }
    if policies.contains(where: { $0.state == .expired }) { return "Expired" }
    return "Revoked"
}

private var kcContactInvitePolicies: KeyChainItem {
    xauXatStorageScope() == .decoy ? kcDecoyContactInvitePolicies : kcPrimaryContactInvitePolicies
}

// A native join can succeed while Keychain writes are temporarily unavailable.
// Keep an atomic, protected recovery copy so a reused connection ID cannot be
// deleted by the previous invitation's tombstone after the next foreground.
private func contactInvitePolicyRecoveryURL(_ scope: XauXatStorageScope) -> URL {
    getAppDirectory(scope).appendingPathComponent("contact-invite-policies.recovery")
}

@discardableResult
public func xauXatRemoveContactInvitePolicies(_ scope: XauXatStorageScope) -> Bool {
    xauXatContactInvitePoliciesLock.lock()
    defer { xauXatContactInvitePoliciesLock.unlock() }
    let removed = switch scope {
    case .primary: kcPrimaryContactInvitePolicies.remove()
    case .decoy: kcDecoyContactInvitePolicies.remove()
    }
    guard removed else { return false }
    let recovery = contactInvitePolicyRecoveryURL(scope)
    do {
        if FileManager.default.fileExists(atPath: recovery.path) {
            try FileManager.default.removeItem(at: recovery)
        }
        return true
    } catch { return false }
}

private func readXauXatContactInvitePolicies() -> [Int64: XauXatContactInvitePolicy] {
    let recovery = contactInvitePolicyRecoveryURL(xauXatStorageScope())
    let data: Data?
    if FileManager.default.fileExists(atPath: recovery.path) {
        data = try? Data(contentsOf: recovery)
    } else {
        data = kcContactInvitePolicies.get()?.data(using: .utf8)
    }
    guard let data,
          let policies = try? JSONDecoder().decode([String: XauXatContactInvitePolicy].self, from: data) else { return [:] }
    return Dictionary(uniqueKeysWithValues: policies.compactMap { key, value in
        Int64(key).map { ($0, value) }
    })
}

private func writeContactInvitePolicyRecovery(_ data: Data, to url: URL) -> Bool {
    do {
        var options: Data.WritingOptions = [.atomic]
        #if os(iOS)
        // Match the Keychain policy's AfterFirstUnlock availability so
        // background processing still sees restrictions while the phone locks.
        options.insert(.completeFileProtectionUntilFirstUserAuthentication)
        #endif
        try data.write(to: url, options: options)
        return excludeFromSystemBackup(url)
    } catch { return false }
}

@discardableResult
private func writeXauXatContactInvitePolicies(_ policies: [Int64: XauXatContactInvitePolicy]) -> Bool {
    let encoded = Dictionary(uniqueKeysWithValues: policies.map { (String($0.key), $0.value) })
    guard let data = try? JSONEncoder().encode(encoded),
          let value = String(data: data, encoding: .utf8) else { return false }
    let recovery = contactInvitePolicyRecoveryURL(xauXatStorageScope())
    // When a recovery copy exists it is authoritative. Advance it first, so a
    // failed removal after Keychain recovers can never resurrect older state.
    let hadRecovery = FileManager.default.fileExists(atPath: recovery.path)
    if hadRecovery && !writeContactInvitePolicyRecovery(data, to: recovery) { return false }
    let saved = policies.isEmpty ? kcContactInvitePolicies.remove() : kcContactInvitePolicies.set(value)
    if saved {
        if hadRecovery { try? FileManager.default.removeItem(at: recovery) }
        return true
    }
    return hadRecovery || writeContactInvitePolicyRecovery(data, to: recovery)
}

@discardableResult
public func xauXatSaveContactInvitePolicy(_ policy: XauXatContactInvitePolicy) -> Bool {
    xauXatContactInvitePoliciesLock.lock()
    defer { xauXatContactInvitePoliciesLock.unlock() }
    var policies = readXauXatContactInvitePolicies()
    policies[policy.connectionId] = policy
    return writeXauXatContactInvitePolicies(policies)
}

// Do not revoke a replacement that reused the same numeric connection ID.
public func xauXatAbandonInvitePreparation(connectionId: Int64, token: UUID, userID: Int64) -> Bool {
    xauXatContactInvitePoliciesLock.lock()
    defer { xauXatContactInvitePoliciesLock.unlock() }
    var policies = readXauXatContactInvitePolicies()
    guard var current = policies[connectionId], current.inviteLock == .preparing(token),
          current.preparingUserID == nil || current.preparingUserID == userID,
          current.state == .active || current.state == .revoked else { return false }
    current.state = .revoked
    policies[connectionId] = current
    return writeXauXatContactInvitePolicies(policies)
}

// A late key derivation must not resurrect a revoked invitation or overwrite
// a different allocation which reused its numeric connection ID.
public func xauXatFinishContactInviteLock(_ policy: XauXatContactInvitePolicy, token: UUID, at now: Date = .now) -> Bool {
    xauXatContactInvitePoliciesLock.lock()
    defer { xauXatContactInvitePoliciesLock.unlock() }
    var policies = readXauXatContactInvitePolicies()
    guard let old = policies[policy.connectionId], old.state == .active,
          old.inviteLock == .preparing(token),
          case let .protectedLink(link)? = policy.inviteLock, !link.isEmpty,
          policy.state == .active, policy.maxUses == 1, policy.bundleId == nil,
          policy.expiresAt.map({ $0 > now }) ?? true else { return false }
    policies[policy.connectionId] = policy
    return writeXauXatContactInvitePolicies(policies)
}

/// Observing a policy advances its trusted local clock. Once the expiry instant
/// has ever been observed, the stored tombstone prevents a manual clock rollback
/// from reactivating the invite.
public func xauXatObserveContactInvitePolicy(
    connectionId: Int64,
    at observedAt: Date = .now
) -> XauXatContactInvitePolicy? {
    xauXatContactInvitePoliciesLock.lock()
    defer { xauXatContactInvitePoliciesLock.unlock() }
    var policies = readXauXatContactInvitePolicies()
    guard var policy = policies[connectionId] else { return nil }
    guard policy.state == .active else { return policy }
    guard let expiresAt = policy.expiresAt else { return policy }
    let trustedObservedAt = max(observedAt, policy.maxObservedAt)
    if trustedObservedAt >= expiresAt {
        policy.maxObservedAt = trustedObservedAt
    } else if observedAt.timeIntervalSince(policy.maxObservedAt) >= 60 {
        policy.maxObservedAt = observedAt
    }
    if policy.maxObservedAt >= expiresAt {
        policy.state = .expired
    }
    policies[connectionId] = policy
    _ = writeXauXatContactInvitePolicies(policies)
    return policy
}

@discardableResult
public func xauXatSetContactInviteState(
    connectionId: Int64,
    state: XauXatContactInviteState,
    at observedAt: Date = .now
) -> XauXatContactInvitePolicy? {
    xauXatContactInvitePoliciesLock.lock()
    defer { xauXatContactInvitePoliciesLock.unlock() }
    var policies = readXauXatContactInvitePolicies()
    guard var policy = policies[connectionId] else { return nil }
    policy.maxObservedAt = max(policy.maxObservedAt, observedAt)
    // Expiry is irreversible. Used and revoked invites are terminal as well.
    if policy.state == .active || policy.state == state {
        policy.state = state
    }
    policies[connectionId] = policy
    _ = writeXauXatContactInvitePolicies(policies)
    return policy
}

public func xauXatContactInvitePolicies(at observedAt: Date = .now) -> [XauXatContactInvitePolicy] {
    xauXatContactInvitePoliciesLock.lock()
    defer { xauXatContactInvitePoliciesLock.unlock() }
    var policies = readXauXatContactInvitePolicies()
    var changed = false
    for (connectionId, var policy) in policies {
        guard policy.state == .active else { continue }
        guard let expiresAt = policy.expiresAt else { continue }
        let trustedObservedAt = max(observedAt, policy.maxObservedAt)
        if trustedObservedAt >= expiresAt {
            policy.maxObservedAt = trustedObservedAt
            changed = true
        } else if observedAt.timeIntervalSince(policy.maxObservedAt) >= 60 {
            policy.maxObservedAt = observedAt
            changed = true
        }
        if policy.maxObservedAt >= expiresAt {
            policy.state = .expired
            changed = true
        }
        policies[connectionId] = policy
    }
    if changed { _ = writeXauXatContactInvitePolicies(policies) }
    return Array(policies.values)
}

private var kcCallWake: KeyChainItem {
    xauXatStorageScope() == .decoy ? kcDecoyCallWake : kcPrimaryCallWake
}

// Returns nil when the Keychain cannot be read, so that an update never
// overwrites a state it has not seen.
private func readXauXatCallWakeState(_ item: KeyChainItem) -> XauXatCallWakeState? {
    xauXatStorageRolesLock.lock()
    defer { xauXatStorageRolesLock.unlock() }
    guard let key = xauXatResolvedKeychainName(item.forKey) else { return nil }
    do {
        guard let data = try readItemData(forKey: key) else { return XauXatCallWakeState() }
        return (try? JSONDecoder().decode(XauXatCallWakeState.self, from: data)) ?? XauXatCallWakeState()
    } catch { return nil }
}

private func writeXauXatCallWakeState(_ state: XauXatCallWakeState, to item: KeyChainItem) {
    if state == XauXatCallWakeState() {
        _ = item.remove()
    } else if let data = try? JSONEncoder().encode(state),
              let value = String(data: data, encoding: .utf8) {
        _ = item.set(value)
    }
}

/// The call wake state of the active profile, empty if none can be read.
public func xauXatCallWakeState() -> XauXatCallWakeState {
    xauXatCallWakeLock.lock()
    defer { xauXatCallWakeLock.unlock() }
    return readXauXatCallWakeState(kcCallWake) ?? XauXatCallWakeState()
}

/// Reads the state, applies `body` and saves any change under one lock. The lock
/// is not reentrant: `body` must not call the call wake accessors.
///
/// A change is lost, without error, if the Keychain cannot be read or written.
/// Known limitation: the lock is per process, so when the app and the
/// notification extension update at the same time the last write wins.
public func xauXatCallWakeUpdate<T>(_ body: (inout XauXatCallWakeState) -> T) -> T {
    xauXatCallWakeLock.lock()
    defer { xauXatCallWakeLock.unlock() }
    // The profile may change while `body` runs: save to the one that was read.
    let item = kcCallWake
    let stored = readXauXatCallWakeState(item)
    var state = stored ?? XauXatCallWakeState()
    let result = body(&state)
    if let stored, state != stored { writeXauXatCallWakeState(state, to: item) }
    return result
}

public func xauXatCallWakeIncoming(cap: String) -> XauXatCallWakeState.Incoming? {
    xauXatCallWakeState().peer(cap: cap)
}

@discardableResult
public func xauXatRemoveCallWakeState(_ scope: XauXatStorageScope) -> Bool {
    xauXatCallWakeLock.lock()
    defer { xauXatCallWakeLock.unlock() }
    return switch scope {
    case .primary: kcPrimaryCallWake.remove()
    case .decoy: kcDecoyCallWake.remove()
    }
}

public enum XauXatContactInviteEnvelopeResult: Sendable {
    case notEnvelope
    case valid(links: [String], expiresAt: Date?, permissions: XauXatContactInvitePermissions)
    case expired(links: [String], expiresAt: Date)
    case invalid
}

private struct XauXatContactInviteEnvelope: Codable {
    var version: Int
    var link: String
    var expiresAt: Int64?
    var publicKey: String
    var signature: String
    var messages: Bool?
    var calls: Bool?
    var links: [String]?
}

private func xauXatBase64URL(_ data: Data) -> String {
    data.base64EncodedString()
        .replacingOccurrences(of: "+", with: "-")
        .replacingOccurrences(of: "/", with: "_")
        .replacingOccurrences(of: "=", with: "")
}

private func xauXatBase64URLData(_ value: String) -> Data? {
    var base64 = value.replacingOccurrences(of: "-", with: "+").replacingOccurrences(of: "_", with: "/")
    base64.append(String(repeating: "=", count: (4 - base64.count % 4) % 4))
    return Data(base64Encoded: base64)
}

private func xauXatContactInviteCanonicalData(
    links: [String],
    expiresAt: Int64?,
    permissions: XauXatContactInvitePermissions,
    version: Int
) -> Data {
    let firstLink = links.first ?? ""
    if version == 1, let expiresAt {
        return Data("xauxat-contact-invite-v1\n\(expiresAt)\n\(firstLink)".utf8)
    }
    let prefix = "xauxat-contact-invite-v\(version)\n\(expiresAt.map { String($0) } ?? "never")\n\(permissions.messages ? 1 : 0)\n\(permissions.calls ? 1 : 0)\n"
    return Data((prefix + links.joined(separator: "\n")).utf8)
}

private var kcExpiredContactInviteEnvelopes: KeyChainItem {
    xauXatStorageScope() == .decoy ? kcDecoyExpiredContactInviteEnvelopes : kcPrimaryExpiredContactInviteEnvelopes
}

private func xauXatContactInviteEnvelopeFingerprint(_ encodedEnvelope: String) -> String {
    xauXatBase64URL(Data(SHA256.hash(data: Data(encodedEnvelope.utf8))))
}

private func xauXatExpiredContactInviteEnvelopeFingerprints() -> Set<String> {
    guard let value = kcExpiredContactInviteEnvelopes.get(),
          let data = value.data(using: .utf8),
          let fingerprints = try? JSONDecoder().decode([String].self, from: data) else { return [] }
    return Set(fingerprints)
}

private func xauXatMarkContactInviteEnvelopeExpired(_ encodedEnvelope: String) {
    var fingerprints = xauXatExpiredContactInviteEnvelopeFingerprints()
    fingerprints.insert(xauXatContactInviteEnvelopeFingerprint(encodedEnvelope))
    guard let data = try? JSONEncoder().encode(fingerprints.sorted()),
          let value = String(data: data, encoding: .utf8) else { return }
    _ = kcExpiredContactInviteEnvelopes.set(value)
}

public func xauXatSignedContactInviteLink(
    link: String,
    expiresAt: Date?,
    permissions: XauXatContactInvitePermissions = .init()
) -> String? {
    xauXatSignedContactInviteLink(links: [link], expiresAt: expiresAt, permissions: permissions)
}

public func xauXatSignedContactInviteLink(
    links: [String],
    expiresAt: Date?,
    permissions: XauXatContactInvitePermissions = .init()
) -> String? {
    guard let firstLink = links.first, !links.contains(where: { $0.isEmpty }),
          var components = URLComponents(string: firstLink) else { return nil }
    // A fresh signing key per rendered invite avoids introducing a reusable,
    // globally correlatable identifier across otherwise anonymous links.
    let key = P256.Signing.PrivateKey()
    let expiry = expiresAt.map { Int64($0.timeIntervalSince1970) }
    guard let signature = try? key.signature(for: xauXatContactInviteCanonicalData(
        links: links,
        expiresAt: expiry,
        permissions: permissions,
        version: 3
    )) else { return nil }
    let envelope = XauXatContactInviteEnvelope(
        version: 3,
        link: firstLink,
        expiresAt: expiry,
        publicKey: xauXatBase64URL(key.publicKey.x963Representation),
        signature: xauXatBase64URL(signature.rawRepresentation),
        messages: permissions.messages,
        calls: permissions.calls,
        links: links
    )
    guard let envelopeData = try? JSONEncoder().encode(envelope) else { return nil }
    components.fragment = nil
    components.queryItems = [URLQueryItem(name: CONTACT_INVITE_ENVELOPE_QUERY_ITEM, value: xauXatBase64URL(envelopeData))]
    return components.string
}

public func xauXatValidateContactInviteLink(
    _ value: String,
    at observedAt: Date = .now
) -> XauXatContactInviteEnvelopeResult {
    guard let components = URLComponents(string: value),
          let encodedEnvelope = components.queryItems?.first(where: { $0.name == CONTACT_INVITE_ENVELOPE_QUERY_ITEM })?.value else {
        return .notEnvelope
    }
    guard let envelopeData = xauXatBase64URLData(encodedEnvelope),
          let envelope = try? JSONDecoder().decode(XauXatContactInviteEnvelope.self, from: envelopeData),
          (1...3).contains(envelope.version),
          let publicKeyData = xauXatBase64URLData(envelope.publicKey),
          let signatureData = xauXatBase64URLData(envelope.signature),
          let publicKey = try? P256.Signing.PublicKey(x963Representation: publicKeyData),
          let signature = try? P256.Signing.ECDSASignature(rawRepresentation: signatureData),
          publicKey.isValidSignature(
              signature,
              for: xauXatContactInviteCanonicalData(
                  links: envelope.version >= 3 ? (envelope.links ?? [envelope.link]) : [envelope.link],
                  expiresAt: envelope.expiresAt,
                  permissions: XauXatContactInvitePermissions(
                      messages: envelope.messages ?? true,
                      calls: envelope.calls ?? true
                  ),
                  version: envelope.version
              )
          ) else {
        return .invalid
    }
    let permissions = XauXatContactInvitePermissions(
        messages: envelope.messages ?? true,
        calls: envelope.calls ?? true
    )
    let links = envelope.version >= 3 ? (envelope.links ?? [envelope.link]) : [envelope.link]
    guard !links.isEmpty, !links.contains(where: { $0.isEmpty }) else { return .invalid }
    guard let expiry = envelope.expiresAt else {
        return .valid(links: links, expiresAt: nil, permissions: permissions)
    }
    let expiresAt = Date(timeIntervalSince1970: TimeInterval(expiry))
    let fingerprint = xauXatContactInviteEnvelopeFingerprint(encodedEnvelope)
    if observedAt >= expiresAt || xauXatExpiredContactInviteEnvelopeFingerprints().contains(fingerprint) {
        xauXatExpiredContactInviteEnvelopesLock.lock()
        xauXatMarkContactInviteEnvelopeExpired(encodedEnvelope)
        xauXatExpiredContactInviteEnvelopesLock.unlock()
        return .expired(links: links, expiresAt: expiresAt)
    }
    return .valid(links: links, expiresAt: expiresAt, permissions: permissions)
}

public func xauXatContactInviteBundlePolicies(bundleId: String) -> [XauXatContactInvitePolicy] {
    xauXatContactInvitePolicies().filter { $0.bundleId == bundleId }
}

public func xauXatContactInvitePermissions(connectionId: Int64) -> XauXatContactInvitePermissions {
    xauXatObserveContactInvitePolicy(connectionId: connectionId)?.permissions ?? .init()
}

public func xauXatContactInvitePermissions(_ contact: Contact) -> XauXatContactInvitePermissions {
    guard let connectionId = contact.activeConn?.connId else { return .init() }
    return xauXatContactInvitePermissions(connectionId: connectionId)
}

public enum XauXatOneTimeGroupInviteState: String, Codable, Hashable {
    case active
    case processing
    case consumed
    case failed
    case revoked
    case expired
}

public struct XauXatOneTimeGroupInvite: Codable, Hashable, Identifiable {
    public let connectionId: Int64
    public let groupId: Int64
    public let groupDisplayName: String
    public let memberRole: GroupMemberRole
    public var shareLink: String?
    public var accessCode: String?
    public let accessCodeIsOneTime: Bool?
    public let createdAt: Date
    public let expiresAt: Date?
    public let bundleId: String?
    public let maxUses: Int?
    public let batchId: String?
    public let accessId: String?
    public var state: XauXatOneTimeGroupInviteState
    public var contactId: Int64?
    public var consumedAt: Date?
    public var groupInvitationSentAt: Date?
    public var coreAccessDeletedAt: Date?
    public var lastError: String?

    public var id: Int64 { connectionId }
    public var isProtected: Bool { accessCode != nil || accessCodeIsOneTime == true }
    public var usesOneTimeAccessCode: Bool { accessCodeIsOneTime == true }

    public init(
        connectionId: Int64,
        groupId: Int64,
        groupDisplayName: String,
        memberRole: GroupMemberRole,
        shareLink: String,
        accessCode: String?,
        accessCodeIsOneTime: Bool = false,
        createdAt: Date = .now,
        expiresAt: Date? = nil,
        bundleId: String? = nil,
        maxUses: Int? = nil,
        batchId: String? = nil,
        accessId: String? = nil,
        state: XauXatOneTimeGroupInviteState = .active,
        contactId: Int64? = nil,
        consumedAt: Date? = nil,
        groupInvitationSentAt: Date? = nil,
        coreAccessDeletedAt: Date? = nil,
        lastError: String? = nil
    ) {
        self.connectionId = connectionId
        self.groupId = groupId
        self.groupDisplayName = groupDisplayName
        self.memberRole = memberRole
        self.shareLink = shareLink
        self.accessCode = accessCode
        self.accessCodeIsOneTime = accessCodeIsOneTime
        self.createdAt = createdAt
        self.expiresAt = expiresAt
        self.bundleId = bundleId
        self.maxUses = maxUses
        self.batchId = batchId
        self.accessId = accessId
        self.state = state
        self.contactId = contactId
        self.consumedAt = consumedAt
        self.groupInvitationSentAt = groupInvitationSentAt
        self.coreAccessDeletedAt = coreAccessDeletedAt
        self.lastError = lastError
    }
}

public extension Notification.Name {
    static let xauXatOneTimeGroupInvitesChanged = Notification.Name("xauXatOneTimeGroupInvitesChanged")
}

private var kcOneTimeGroupInvites: KeyChainItem {
    xauXatStorageScope() == .decoy ? kcDecoyOneTimeGroupInvites : kcPrimaryOneTimeGroupInvites
}

private func xauXatReadOneTimeGroupInvites() -> [Int64: XauXatOneTimeGroupInvite] {
    guard let value = kcOneTimeGroupInvites.get(),
          let data = value.data(using: .utf8),
          let invites = try? JSONDecoder().decode([String: XauXatOneTimeGroupInvite].self, from: data) else { return [:] }
    return Dictionary(uniqueKeysWithValues: invites.compactMap { key, value in
        Int64(key).map { ($0, value) }
    })
}

@discardableResult
private func xauXatWriteOneTimeGroupInvites(_ invites: [Int64: XauXatOneTimeGroupInvite]) -> Bool {
    let saved: Bool
    if invites.isEmpty {
        saved = kcOneTimeGroupInvites.remove()
    } else {
        let encoded = Dictionary(uniqueKeysWithValues: invites.map { (String($0.key), $0.value) })
        guard let data = try? JSONEncoder().encode(encoded),
              let value = String(data: data, encoding: .utf8) else { return false }
        saved = kcOneTimeGroupInvites.set(value)
    }
    if saved {
        DispatchQueue.main.async {
            NotificationCenter.default.post(name: .xauXatOneTimeGroupInvitesChanged, object: nil)
        }
    }
    return saved
}

public func xauXatOneTimeGroupInvites(groupId: Int64? = nil, at now: Date = .now) -> [XauXatOneTimeGroupInvite] {
    xauXatOneTimeGroupInvitesLock.lock()
    defer { xauXatOneTimeGroupInvitesLock.unlock() }
    var invites = xauXatReadOneTimeGroupInvites()
    var changed = false
    for (connectionId, var invite) in invites {
        if invite.state == .active, let expiresAt = invite.expiresAt, expiresAt <= now {
            invite.state = .expired
            invite.shareLink = nil
            if invite.usesOneTimeAccessCode { invite.accessCode = nil }
            invites[connectionId] = invite
            changed = true
        } else if invite.state == .processing,
                  let consumedAt = invite.consumedAt,
                  now.timeIntervalSince(consumedAt) >= 120 {
            invite.state = .failed
            invite.lastError = NSLocalizedString(
                "Group invitation delivery was interrupted. Retry is safe and does not reactivate the public link.",
                comment: "one-time group invite interrupted delivery"
            )
            invites[connectionId] = invite
            changed = true
        }
    }
    if changed { _ = xauXatWriteOneTimeGroupInvites(invites) }
    return invites.values
        .filter { groupId == nil || $0.groupId == groupId }
        .sorted { $0.createdAt > $1.createdAt }
}

public func xauXatOneTimeGroupInvite(connectionId: Int64) -> XauXatOneTimeGroupInvite? {
    xauXatOneTimeGroupInvites(groupId: nil).first { $0.connectionId == connectionId }
}

@discardableResult
public func xauXatSaveOneTimeGroupInvite(_ invite: XauXatOneTimeGroupInvite) -> Bool {
    xauXatOneTimeGroupInvitesLock.lock()
    defer { xauXatOneTimeGroupInvitesLock.unlock() }
    var invites = xauXatReadOneTimeGroupInvites()
    invites[invite.connectionId] = invite
    return xauXatWriteOneTimeGroupInvites(invites)
}

@discardableResult
public func xauXatSaveOneTimeGroupInvites(_ newInvites: [XauXatOneTimeGroupInvite]) -> Bool {
    guard !newInvites.isEmpty else { return false }
    xauXatOneTimeGroupInvitesLock.lock()
    defer { xauXatOneTimeGroupInvitesLock.unlock() }
    var invites = xauXatReadOneTimeGroupInvites()
    for invite in newInvites {
        invites[invite.connectionId] = invite
    }
    return xauXatWriteOneTimeGroupInvites(invites)
}

public func xauXatOneTimeGroupInviteBundle(connectionId: Int64) -> [XauXatOneTimeGroupInvite] {
    let invites = xauXatOneTimeGroupInvites()
    guard let invite = invites.first(where: { $0.connectionId == connectionId }),
          let bundleId = invite.bundleId else { return invites.filter { $0.connectionId == connectionId } }
    return invites.filter { $0.bundleId == bundleId && $0.groupId == invite.groupId }
}

public func xauXatClaimOneTimeGroupInvite(connectionId: Int64, contactId: Int64, at now: Date = .now) -> XauXatOneTimeGroupInvite? {
    xauXatOneTimeGroupInvitesLock.lock()
    defer { xauXatOneTimeGroupInvitesLock.unlock() }
    var invites = xauXatReadOneTimeGroupInvites()
    guard var invite = invites[connectionId] else { return nil }
    if invite.state == .active, let expiresAt = invite.expiresAt, expiresAt <= now {
        invite.state = .expired
        invites[connectionId] = invite
        _ = xauXatWriteOneTimeGroupInvites(invites)
        return nil
    }
    guard invite.state == .active || (invite.state == .failed && invite.contactId == contactId) else { return nil }
    invite.state = .processing
    invite.contactId = contactId
    invite.consumedAt = invite.consumedAt ?? now
    invite.lastError = nil
    invite.shareLink = nil
    if invite.usesOneTimeAccessCode { invite.accessCode = nil }
    invites[connectionId] = invite
    guard xauXatWriteOneTimeGroupInvites(invites) else { return nil }
    return invite
}

@discardableResult
public func xauXatCompleteOneTimeGroupInvite(connectionId: Int64, at now: Date = .now) -> Bool {
    xauXatOneTimeGroupInvitesLock.lock()
    defer { xauXatOneTimeGroupInvitesLock.unlock() }
    var invites = xauXatReadOneTimeGroupInvites()
    guard var invite = invites[connectionId], invite.state == .processing else { return false }
    invite.state = .consumed
    invite.groupInvitationSentAt = now
    invite.lastError = nil
    invites[connectionId] = invite
    return xauXatWriteOneTimeGroupInvites(invites)
}

@discardableResult
public func xauXatFailOneTimeGroupInvite(connectionId: Int64, error: String) -> Bool {
    xauXatOneTimeGroupInvitesLock.lock()
    defer { xauXatOneTimeGroupInvitesLock.unlock() }
    var invites = xauXatReadOneTimeGroupInvites()
    guard var invite = invites[connectionId], invite.state == .processing else { return false }
    invite.state = .failed
    invite.lastError = error
    invites[connectionId] = invite
    return xauXatWriteOneTimeGroupInvites(invites)
}

@discardableResult
public func xauXatRevokeOneTimeGroupInvite(connectionId: Int64) -> Bool {
    xauXatOneTimeGroupInvitesLock.lock()
    defer { xauXatOneTimeGroupInvitesLock.unlock() }
    var invites = xauXatReadOneTimeGroupInvites()
    guard var invite = invites[connectionId], invite.state == .active || invite.state == .failed else { return false }
    invite.state = .revoked
    invite.coreAccessDeletedAt = .now
    invite.shareLink = nil
    if invite.usesOneTimeAccessCode { invite.accessCode = nil }
    invites[connectionId] = invite
    return xauXatWriteOneTimeGroupInvites(invites)
}

@discardableResult
public func xauXatRevokeOneTimeGroupInviteBundle(connectionId: Int64, at now: Date = .now) -> [Int64] {
    xauXatOneTimeGroupInvitesLock.lock()
    defer { xauXatOneTimeGroupInvitesLock.unlock() }
    var invites = xauXatReadOneTimeGroupInvites()
    guard let selected = invites[connectionId] else { return [] }
    let targets = invites.values.filter {
        if let bundleId = selected.bundleId { return $0.bundleId == bundleId && $0.groupId == selected.groupId }
        return $0.connectionId == connectionId
    }
    var revoked: [Int64] = []
    for target in targets where target.state == .active || target.state == .failed {
        var invite = target
        invite.state = .revoked
        invite.coreAccessDeletedAt = now
        invite.shareLink = nil
        if invite.usesOneTimeAccessCode { invite.accessCode = nil }
        invites[invite.connectionId] = invite
        revoked.append(invite.connectionId)
    }
    guard !revoked.isEmpty, xauXatWriteOneTimeGroupInvites(invites) else { return [] }
    return revoked
}

@discardableResult
public func xauXatMarkOneTimeGroupInviteCoreDeleted(connectionId: Int64, at now: Date = .now) -> Bool {
    xauXatOneTimeGroupInvitesLock.lock()
    defer { xauXatOneTimeGroupInvitesLock.unlock() }
    var invites = xauXatReadOneTimeGroupInvites()
    guard var invite = invites[connectionId] else { return false }
    invite.coreAccessDeletedAt = now
    invites[connectionId] = invite
    return xauXatWriteOneTimeGroupInvites(invites)
}

@discardableResult
public func xauXatRemoveOneTimeGroupInvites(_ scope: XauXatStorageScope) -> Bool {
    xauXatOneTimeGroupInvitesLock.lock()
    defer { xauXatOneTimeGroupInvitesLock.unlock() }
    switch scope {
    case .primary: return kcPrimaryOneTimeGroupInvites.remove()
    case .decoy: return kcDecoyOneTimeGroupInvites.remove()
    }
}

public struct XauXatGroupAccessPolicy: Codable, Hashable, Sendable {
    public let groupId: Int64
    public let accessCode: String
    public let protectedLink: String
    public let rawLinkFingerprint: String
    public let createdAt: Date
    public let expiresAt: Date?

    // A durable reservation must precede any native link mutation. An
    // interrupted reservation never stores a raw link or the requested PIN.
    public private(set) var pendingOwner: Int64?

    public static func pending(groupId: Int64, owner: Int64) -> Self {
        var policy = Self(groupId: groupId, accessCode: "", protectedLink: "",
                          rawLinkFingerprint: UUID().uuidString, createdAt: .now)
        policy.pendingOwner = owner
        return policy
    }

    public init(groupId: Int64, accessCode: String, protectedLink: String, rawLinkFingerprint: String, createdAt: Date, expiresAt: Date? = nil) {
        self.groupId = groupId
        self.accessCode = accessCode
        self.protectedLink = protectedLink
        self.rawLinkFingerprint = rawLinkFingerprint
        self.createdAt = createdAt
        self.expiresAt = expiresAt
    }

    public func isExpired(at date: Date = .now) -> Bool {
        expiresAt.map { $0 <= date } ?? false
    }
}

public enum XauXatGroupAccessUnlockResult: Sendable {
    case notProtected
    case unlocked(link: String)
    case incorrectCode(retryAfter: Int)
    case rateLimited(retryAfter: Int)
    case expired
    case invalid
}

private struct XauXatGroupAccessEnvelope: Codable {
    let version: Int
    let kdf: String
    let iterations: Int
    let salt: Data
    let sealedLink: Data
}

private struct XauXatGroupAccessPayload: Codable {
    let link: String
    let expiresAt: Int64?
}

private struct XauXatGroupAccessAttemptState: Codable {
    var failures: Int
    var blockedUntil: Date
}

private let XAUXAT_GROUP_ACCESS_VERSION = 2
private let XAUXAT_GROUP_ACCESS_KDF = "pbkdf2-sha256"
private let XAUXAT_GROUP_ACCESS_ITERATIONS = 310_000
private let XAUXAT_GROUP_ACCESS_SALT_BYTES = 16
private let XAUXAT_DERIVED_KEY_BYTES = 32
private let XAUXAT_GROUP_ACCESS_QUERY_ITEM = "xau_group"
private let XAUXAT_GROUP_ACCESS_HOST = "xauxat.app"
private let XAUXAT_GROUP_ACCESS_PATH = "/group-access"
private let XAUXAT_GROUP_ACCESS_CODE_ALPHABET = Array("23456789ABCDEFGHJKLMNPQRSTUVWXYZ")

private func xauXatGroupAccessRawLinkFingerprint(_ link: String) -> String {
    xauXatBase64URL(Data(SHA256.hash(data: Data(link.utf8))))
}

private func xauXatGroupAccessAttemptKey(_ link: String) -> String {
    let scope = xauXatStorageScope() == .decoy ? "localProfile" : "primary"
    let fingerprint = xauXatBase64URL(Data(SHA256.hash(data: Data(link.utf8))))
    return "\(GROUP_ACCESS_ATTEMPTS_PREFIX).\(scope).\(fingerprint)"
}

private func xauXatGroupAccessExpiredKey(_ link: String) -> String {
    let scope = xauXatStorageScope() == .decoy ? "localProfile" : "primary"
    let fingerprint = xauXatBase64URL(Data(SHA256.hash(data: Data(link.utf8))))
    return "\(GROUP_ACCESS_EXPIRED_PREFIX).\(scope).\(fingerprint)"
}

// Keep the physical Keychain slot stable for the whole read/modify/write.
// A read or decoding error must never look like an unprotected group.
private func withGroupPolicies<T>(
    _ scope: XauXatStorageScope,
    _ body: (String, [String: XauXatGroupAccessPolicy]) throws -> T
) throws -> T {
    xauXatGroupAccessPoliciesLock.lock()
    defer { xauXatGroupAccessPoliciesLock.unlock() }
    xauXatStorageRolesLock.lock()
    defer { xauXatStorageRolesLock.unlock() }
    let item = scope == .decoy ? kcDecoyGroupAccessPolicies : kcPrimaryGroupAccessPolicies
    guard let key = xauXatResolvedKeychainName(item.forKey) else { throw VaultStorageError.unavailable }
    guard let data = try readItemData(forKey: key) else { return try body(key, [:]) }
    let entries = try JSONDecoder().decode([String: XauXatGroupAccessPolicy].self, from: data)
    guard entries.allSatisfy({ $0.key == String($0.value.groupId) }) else { throw VaultStorageError.unavailable }
    return try body(key, entries)
}

public func xauXatGroupAccessPolicy(groupId: Int64) throws -> XauXatGroupAccessPolicy? {
    try withGroupPolicies(xauXatStorageScope()) { _, entries in entries[String(groupId)] }
}

public func xauXatGroupAccessPolicies() -> [XauXatGroupAccessPolicy] {
    (try? withGroupPolicies(xauXatStorageScope()) { _, entries in Array(entries.values) }) ?? []
}

// Reject completions from a previous rotation, expiry task or stale view.
public func xauXatReplaceGroupAccessPolicy(
    _ expected: XauXatGroupAccessPolicy?, with replacement: XauXatGroupAccessPolicy?,
    scope: XauXatStorageScope
) -> Bool {
    guard let id = (expected ?? replacement)?.groupId,
          replacement == nil || replacement?.groupId == id else { return false }
    do {
        return try withGroupPolicies(scope) { key, entries in
            guard scope == xauXatStorageScope(), entries[String(id)] == expected else { return false }
            var updated = entries
            updated[String(id)] = replacement
            if updated.isEmpty { return deleteItem(forKey: key) }
            return setItemData(try JSONEncoder().encode(updated), forKey: key)
        }
    } catch { return false }
}

@discardableResult
public func xauXatRemoveGroupAccessPolicies(_ scope: XauXatStorageScope) -> Bool {
    xauXatGroupAccessPoliciesLock.lock()
    defer { xauXatGroupAccessPoliciesLock.unlock() }
    switch scope {
    case .primary: return kcPrimaryGroupAccessPolicies.remove()
    case .decoy: return kcDecoyGroupAccessPolicies.remove()
    }
}

public func xauXatGenerateGroupAccessCode() -> String? {
    var characters: [Character] = []
    while characters.count < 12 {
        var byte: UInt8 = 0
        guard SecRandomCopyBytes(kSecRandomDefault, 1, &byte) == errSecSuccess else { return nil }
        // Rejection sampling avoids modulo bias for the 32-character alphabet.
        guard Int(byte) < 224 else { continue }
        characters.append(XAUXAT_GROUP_ACCESS_CODE_ALPHABET[Int(byte) % XAUXAT_GROUP_ACCESS_CODE_ALPHABET.count])
    }
    let raw = String(characters)
    return stride(from: 0, to: raw.count, by: 4).map { offset in
        let start = raw.index(raw.startIndex, offsetBy: offset)
        let end = raw.index(start, offsetBy: min(4, raw.distance(from: start, to: raw.endIndex)))
        return String(raw[start..<end])
    }.joined(separator: "-")
}

// Keep the existing 12-character encrypted envelope and receiver. Never
// silently truncate or strip punctuation from a PIN chosen by the sender.
public func xauXatValidGroupPIN(_ pin: String) -> Bool {
    let digits = Array(pin.utf8)
    guard digits.count == 12, digits.allSatisfy({ (48...57).contains($0) }),
          Set(digits).count >= 4 else { return false }
    for period in [4, 6] where digits.indices.allSatisfy({ digits[$0] == digits[$0 % period] }) {
        return false
    }
    return !"012345678901234567890".contains(pin) && !"987654321098765432109".contains(pin)
}

public func xauXatCreateGroupAccessPolicy(
    groupId: Int64, rawLink: String, expiresAt: Date? = nil, customPIN: String? = nil
) -> XauXatGroupAccessPolicy? {
    let code: String
    if let customPIN {
        guard xauXatValidGroupPIN(customPIN) else { return nil }
        code = customPIN
    } else {
        guard let generated = xauXatGenerateGroupAccessCode() else { return nil }
        code = generated
    }
    guard let protectedLink = xauXatProtectedGroupInviteLink(rawLink: rawLink, accessCode: code, expiresAt: expiresAt) else { return nil }
    return XauXatGroupAccessPolicy(
        groupId: groupId,
        accessCode: code,
        protectedLink: protectedLink,
        rawLinkFingerprint: xauXatGroupAccessRawLinkFingerprint(rawLink),
        createdAt: .now,
        expiresAt: expiresAt
    )
}

public func xauXatRefreshGroupAccessPolicy(_ policy: XauXatGroupAccessPolicy, rawLink: String) -> XauXatGroupAccessPolicy? {
    guard let protectedLink = xauXatProtectedGroupInviteLink(rawLink: rawLink, accessCode: policy.accessCode, expiresAt: policy.expiresAt) else { return nil }
    return XauXatGroupAccessPolicy(
        groupId: policy.groupId,
        accessCode: policy.accessCode,
        protectedLink: protectedLink,
        rawLinkFingerprint: xauXatGroupAccessRawLinkFingerprint(rawLink),
        createdAt: policy.createdAt,
        expiresAt: policy.expiresAt
    )
}

public func xauXatGroupAccessPolicyMatches(_ policy: XauXatGroupAccessPolicy, rawLink: String) -> Bool {
    policy.rawLinkFingerprint == xauXatGroupAccessRawLinkFingerprint(rawLink)
}

public func xauXatIsProtectedGroupInviteLink(_ value: String) -> Bool {
    guard let components = URLComponents(string: value) else { return false }
    return components.host == XAUXAT_GROUP_ACCESS_HOST
        && components.path == XAUXAT_GROUP_ACCESS_PATH
        && components.queryItems?.contains(where: { $0.name == XAUXAT_GROUP_ACCESS_QUERY_ITEM }) == true
}

public func xauXatProtectedGroupInviteLink(rawLink: String, accessCode: String, expiresAt: Date? = nil) -> String? {
    guard !rawLink.isEmpty,
          let normalizedCode = xauXatNormalizedGroupAccessCode(accessCode),
          let salt = xauXatRandomData(count: XAUXAT_GROUP_ACCESS_SALT_BYTES),
          let key = xauXatDerivedKey(code: normalizedCode, salt: salt, iterations: XAUXAT_GROUP_ACCESS_ITERATIONS) else { return nil }
    let header = xauXatGroupAccessHeader(version: XAUXAT_GROUP_ACCESS_VERSION)
    let payload = XauXatGroupAccessPayload(
        link: rawLink,
        expiresAt: expiresAt.map { Int64($0.timeIntervalSince1970.rounded(.down)) }
    )
    guard let payloadData = try? JSONEncoder().encode(payload),
          let box = try? ChaChaPoly.seal(payloadData, using: key, authenticating: header) else { return nil }
    let envelope = XauXatGroupAccessEnvelope(
        version: XAUXAT_GROUP_ACCESS_VERSION,
        kdf: XAUXAT_GROUP_ACCESS_KDF,
        iterations: XAUXAT_GROUP_ACCESS_ITERATIONS,
        salt: salt,
        sealedLink: box.combined
    )
    guard let data = try? JSONEncoder().encode(envelope) else { return nil }
    var components = URLComponents()
    components.scheme = "https"
    components.host = XAUXAT_GROUP_ACCESS_HOST
    components.path = XAUXAT_GROUP_ACCESS_PATH
    components.queryItems = [URLQueryItem(name: XAUXAT_GROUP_ACCESS_QUERY_ITEM, value: xauXatBase64URL(data))]
    return components.string
}

public func xauXatUnlockProtectedGroupInvite(
    _ value: String,
    accessCode: String,
    at now: Date = .now
) -> XauXatGroupAccessUnlockResult {
    guard xauXatIsProtectedGroupInviteLink(value) else { return .notProtected }
    let attemptItem = KeyChainItem(forKey: xauXatGroupAccessAttemptKey(value))
    let expiredItem = KeyChainItem(forKey: xauXatGroupAccessExpiredKey(value))
    if expiredItem.get() != nil { return .expired }
    if let stored = attemptItem.get(),
       let data = stored.data(using: .utf8),
       let state = try? JSONDecoder().decode(XauXatGroupAccessAttemptState.self, from: data),
       state.blockedUntil > now {
        return .rateLimited(retryAfter: max(1, Int(ceil(state.blockedUntil.timeIntervalSince(now)))))
    }
    guard let components = URLComponents(string: value),
          let encoded = components.queryItems?.first(where: { $0.name == XAUXAT_GROUP_ACCESS_QUERY_ITEM })?.value,
          let data = xauXatBase64URLData(encoded),
          let envelope = try? JSONDecoder().decode(XauXatGroupAccessEnvelope.self, from: data),
          (1...XAUXAT_GROUP_ACCESS_VERSION).contains(envelope.version),
          envelope.kdf == XAUXAT_GROUP_ACCESS_KDF,
          envelope.iterations == XAUXAT_GROUP_ACCESS_ITERATIONS,
          envelope.salt.count == XAUXAT_GROUP_ACCESS_SALT_BYTES,
          let box = try? ChaChaPoly.SealedBox(combined: envelope.sealedLink) else { return .invalid }
    guard let normalizedCode = xauXatNormalizedGroupAccessCode(accessCode),
          let key = xauXatDerivedKey(code: normalizedCode, salt: envelope.salt, iterations: envelope.iterations) else {
        return xauXatRecordGroupAccessFailure(attemptItem: attemptItem, now: now)
    }
    do {
        let cleartext = try ChaChaPoly.open(box, using: key, authenticating: xauXatGroupAccessHeader(version: envelope.version))
        let link: String
        if envelope.version == 1 {
            guard let legacyLink = String(data: cleartext, encoding: .utf8), !legacyLink.isEmpty else { return .invalid }
            link = legacyLink
        } else {
            guard let payload = try? JSONDecoder().decode(XauXatGroupAccessPayload.self, from: cleartext),
                  !payload.link.isEmpty else { return .invalid }
            if let expiresAt = payload.expiresAt,
               now >= Date(timeIntervalSince1970: TimeInterval(expiresAt)) {
                _ = attemptItem.remove()
                _ = expiredItem.set("expired")
                return .expired
            }
            link = payload.link
        }
        _ = attemptItem.remove()
        return .unlocked(link: link)
    } catch {
        return xauXatRecordGroupAccessFailure(attemptItem: attemptItem, now: now)
    }
}

private func xauXatRecordGroupAccessFailure(attemptItem: KeyChainItem, now: Date) -> XauXatGroupAccessUnlockResult {
    let previous: XauXatGroupAccessAttemptState? = attemptItem.get()
        .flatMap { $0.data(using: .utf8) }
        .flatMap { try? JSONDecoder().decode(XauXatGroupAccessAttemptState.self, from: $0) }
    let failures = (previous?.failures ?? 0) + 1
    let delay = min(60, 1 << min(max(0, failures - 1), 6))
    let state = XauXatGroupAccessAttemptState(failures: failures, blockedUntil: now.addingTimeInterval(TimeInterval(delay)))
    if let stateData = try? JSONEncoder().encode(state), let stateValue = String(data: stateData, encoding: .utf8) {
        _ = attemptItem.set(stateValue)
    }
    return .incorrectCode(retryAfter: delay)
}

private func xauXatNormalizedGroupAccessCode(_ code: String) -> String? {
    let normalized = code.uppercased().filter { $0.isLetter || $0.isNumber }
    return normalized.count == 12 ? normalized : nil
}

private func xauXatGroupAccessHeader(version: Int) -> Data {
    Data("xauxat.group-access|v\(version)|pbkdf2-sha256|310000|chacha20-poly1305".utf8)
}

private func xauXatRandomData(count: Int) -> Data? {
    var data = Data(count: count)
    let status = data.withUnsafeMutableBytes { bytes in
        SecRandomCopyBytes(kSecRandomDefault, count, bytes.baseAddress!)
    }
    return status == errSecSuccess ? data : nil
}

private func xauXatDerivedKey(code: String, salt: Data, iterations: Int) -> SymmetricKey? {
    let password = Array(code.utf8)
    var key = [UInt8](repeating: 0, count: XAUXAT_DERIVED_KEY_BYTES)
    let result = password.withUnsafeBytes { passwordBytes in
        salt.withUnsafeBytes { saltBytes in
            CCKeyDerivationPBKDF(
                CCPBKDFAlgorithm(kCCPBKDF2),
                passwordBytes.baseAddress?.assumingMemoryBound(to: Int8.self),
                passwordBytes.count,
                saltBytes.baseAddress?.assumingMemoryBound(to: UInt8.self),
                saltBytes.count,
                CCPseudoRandomAlgorithm(kCCPRFHmacAlgSHA256),
                UInt32(iterations),
                &key,
                key.count
            )
        }
    }
    return result == kCCSuccess ? SymmetricKey(data: key) : nil
}

private enum VaultStorageError: Error { case unavailable }

private func vaultPINItem(_ scope: XauXatStorageScope) -> KeyChainItem {
    KeyChainItem(forKey: PRIMARY_VAULT_PINS_ITEM + (scope == .primary ? "" : ".localProfile"))
}

public func xauXatRemoveVaultPINs(_ scope: XauXatStorageScope) {
    xauXatStorageRolesLock.lock()
    defer { xauXatStorageRolesLock.unlock() }
    guard let key = xauXatResolvedKeychainName(vaultPINItem(scope).forKey) else { return }
    _ = deleteItem(forKey: key + ".appAttempts")
    deleteVaultFaceItems(key)
    _ = vaultPINItem(scope).remove()
}

// Store one map per physical database, so promotion moves PINs with the data
// and erasure can remove every profile even when the database is closed.
public struct XauXatVaultStorage {
    private let key: String
    private let userID: Int64
    private let scope: XauXatStorageScope

    private let additionalFolderID: Int64?

    public init(userID: Int64, scope: XauXatStorageScope, additionalFolderID: Int64? = nil) throws {
        guard userID > 0, (additionalFolderID ?? 1) > 0 else { throw VaultStorageError.unavailable }
        self.additionalFolderID = additionalFolderID
        self.userID = userID
        self.scope = scope
        self.key = try Self.resolvedKey(scope)
    }

    private static func resolvedKey(_ scope: XauXatStorageScope) throws -> String {
        xauXatStorageRolesLock.lock()
        defer { xauXatStorageRolesLock.unlock() }
        guard let key = xauXatResolvedKeychainName(vaultPINItem(scope).forKey) else {
            throw VaultStorageError.unavailable
        }
        return key
    }

    private func records() throws -> [Int64: Data] {
        guard try Self.resolvedKey(scope) == key else { throw VaultStorageError.unavailable }
        guard let data = try readItemData(forKey: key) else { return [:] }
        return try JSONDecoder().decode([Int64: Data].self, from: data)
    }

    public func read() throws -> Data? {
        xauXatStorageRolesLock.lock()
        defer { xauXatStorageRolesLock.unlock() }
        let values = try records()
        if let additionalFolderID { return try additional(in: values)[additionalFolderID] }
        return values[userID]
    }

    // Existing positive keys keep the exact original PIN bytes. The paired
    // negative key holds a folderID -> record map for this profile only.
    private func additional(in values: [Int64: Data]) throws -> [Int64: Data] {
        guard let data = values[-userID] else { return [:] }
        return try JSONDecoder().decode([Int64: Data].self, from: data)
    }

    public func removeDeletedProfile() throws {
        xauXatStorageRolesLock.lock()
        defer { xauXatStorageRolesLock.unlock() }
        var values = try records()
        guard values[userID] != nil || values[-userID] != nil else { return }
        values[userID] = nil
        values[-userID] = nil
        try write(values)
    }

    // App PIN attempts belong to the physical store, never a particular
    // profile or folder. Do not mix them with destructive app unlock attempts.
    public func updateAppPINAttempts<T>(_ update: (Data?) throws -> (Data?, T)) throws -> T {
        xauXatStorageRolesLock.lock()
        defer { xauXatStorageRolesLock.unlock() }
        guard try Self.resolvedKey(scope) == key else { throw VaultStorageError.unavailable }
        let name = key + ".appAttempts"
        let previous = try readItemData(forKey: name)
        let (next, result) = try update(previous)
        if previous != next {
            let ok = next.map { setItemData($0, forKey: name) } ?? deleteItem(forKey: name)
            guard ok else { throw VaultStorageError.unavailable }
        }
        return result
    }

    // Only reconcile against the complete native profile list (including
    // hidden users). Never infer a deletion from a filtered UI list.
    public func reconcileProfiles(_ ids: Set<Int64>) throws {
        xauXatStorageRolesLock.lock()
        defer { xauXatStorageRolesLock.unlock() }
        guard ids.contains(userID) else { throw VaultStorageError.unavailable }
        let values = try records()
        let kept = values.filter { ids.contains($0.key) || ($0.key != Int64.min && ids.contains(-$0.key)) }
        guard kept.count != values.count else { return }
        if kept.isEmpty {
            guard deleteItem(forKey: key) else { throw VaultStorageError.unavailable }
        } else {
            guard setItemData(try JSONEncoder().encode(kept), forKey: key) else { throw VaultStorageError.unavailable }
        }
    }

    // App Lock applies to every profile in this storage scope. Check even
    // inactive profiles before allowing the shared credential to be removed.
    public func containsRecord(where predicate: (Data) throws -> Bool) throws -> Bool {
        xauXatStorageRolesLock.lock()
        defer { xauXatStorageRolesLock.unlock() }
        for (key, data) in try records() {
            if key < 0 {
                let folders = try JSONDecoder().decode([Int64: Data].self, from: data)
                if try folders.values.contains(where: predicate) { return true }
            } else if try predicate(data) { return true }
        }
        return false
    }

    public func replace(_ previous: Data?, with value: Data?) throws {
        xauXatStorageRolesLock.lock()
        defer { xauXatStorageRolesLock.unlock() }
        var values = try records()
        if let additionalFolderID {
            var folders = try additional(in: values)
            guard folders[additionalFolderID] == previous else { throw VaultStorageError.unavailable }
            if previous == value { return }
            folders[additionalFolderID] = value
            values[-userID] = folders.isEmpty ? nil : try JSONEncoder().encode(folders)
        } else {
            guard values[userID] == previous else { throw VaultStorageError.unavailable }
            if previous == value { return }
            values[userID] = value
        }
        try write(values)
    }

    private func write(_ values: [Int64: Data]) throws {
        if values.isEmpty {
            guard deleteItem(forKey: key) else { throw VaultStorageError.unavailable }
        } else {
            let data = try JSONEncoder().encode(values)
            guard setItemData(data, forKey: key) else { throw VaultStorageError.unavailable }
        }
    }
}

private func deleteVaultFaceItems(_ key: String) {
    let query: [String: Any] = [
        kSecClass as String: kSecClassGenericPassword,
        kSecAttrService as String: "xauxat.biometry." + key
    ]
    SecItemDelete(query as CFDictionary)
}

extension XauXatVaultStorage {
    private func faceQuery(_ id: UUID) -> [String: Any] {
        [kSecClass as String: kSecClassGenericPassword,
         kSecAttrService as String: "xauxat.biometry." + key,
         kSecAttrAccount as String: id.uuidString]
    }

    public func enrollFaceID(_ id: UUID, context: LAContext) throws {
        guard try Self.resolvedKey(scope) == key,
              let access = SecAccessControlCreateWithFlags(nil, kSecAttrAccessibleWhenPasscodeSetThisDeviceOnly,
                                                           .biometryCurrentSet, nil) else {
            throw VaultStorageError.unavailable
        }
        var query = faceQuery(id)
        query[kSecAttrAccessControl as String] = access
        query[kSecUseAuthenticationContext as String] = context
        query[kSecValueData as String] = Data(id.uuidString.utf8)
        guard SecItemAdd(query as CFDictionary, nil) == errSecSuccess else {
            throw VaultStorageError.unavailable
        }
    }

    public func verifyFaceID(_ id: UUID, context: LAContext) throws {
        guard try Self.resolvedKey(scope) == key else { throw VaultStorageError.unavailable }
        var query = faceQuery(id)
        query[kSecUseAuthenticationContext as String] = context
        query[kSecReturnData as String] = true
        var item: CFTypeRef?
        guard SecItemCopyMatching(query as CFDictionary, &item) == errSecSuccess,
              let marker = item as? Data, marker == Data(id.uuidString.utf8) else {
            throw VaultStorageError.unavailable
        }
    }

    public func removeFaceID(_ id: UUID) {
        SecItemDelete(faceQuery(id) as CFDictionary)
    }
}

extension XauXatVaultStorage {
    public static func verifier(pin: String, salt: Data) throws -> Data {
        guard salt.count == 16,
              let key = xauXatDerivedKey(code: pin, salt: salt, iterations: 600_000) else {
            throw VaultStorageError.unavailable
        }
        return key.withUnsafeBytes { Data($0) }
    }
}

private func expressionLibraryKeyName(_ userID: Int64, _ scope: XauXatStorageScope) -> String {
    "expressionLibrary.\(scope == .primary ? "primary" : "localProfile").\(userID)"
}

public func xauXatExpressionLibraryKey(userID: Int64, create: Bool) -> Data? {
    let item = KeyChainItem(forKey: expressionLibraryKeyName(userID, xauXatStorageScope()))
    if let value = item.get() {
        guard let data = Data(base64Encoded: value), data.count == 32 else { return nil }
        return data
    }
    guard create else { return nil }
    let data = SymmetricKey(size: .bits256).withUnsafeBytes { Data($0) }
    return item.set(data.base64EncodedString()) ? data : nil
}

public func xauXatRemoveExpressionLibraryKey(userID: Int64, scope: XauXatStorageScope) {
    _ = KeyChainItem(forKey: expressionLibraryKeyName(userID, scope)).remove()
}

public struct KeyChainItem {
    var forKey: String

    public func get() -> String? {
        xauXatStorageRolesLock.lock()
        defer { xauXatStorageRolesLock.unlock() }
        guard let key = xauXatResolvedKeychainName(forKey) else { return nil }
        return getItemString(forKey: key)
    }

    public func set(_ value: String) -> Bool {
        xauXatStorageRolesLock.lock()
        defer { xauXatStorageRolesLock.unlock() }
        guard let key = xauXatResolvedKeychainName(forKey) else { return false }
        return setItemString(value, forKey: key)
    }

    public func remove() -> Bool {
        xauXatStorageRolesLock.lock()
        defer { xauXatStorageRolesLock.unlock() }
        guard let key = xauXatResolvedKeychainName(forKey) else { return false }
        return deleteItem(forKey: key)
    }
}

private func xauXatCodeLockedAttemptsKey(_ contentID: String) -> String {
    let scope = xauXatStorageScope() == .decoy ? "localProfile" : "primary"
    return "\(CODE_LOCKED_ATTEMPTS_PREFIX).\(scope).\(contentID)"
}

public func xauXatCodeLockedAttemptCount(_ contentID: String) -> Int {
    Int(KeyChainItem(forKey: xauXatCodeLockedAttemptsKey(contentID)).get() ?? "") ?? 0
}

public func xauXatCodeLockedContentDestroyed(_ contentID: String) -> Bool {
    KeyChainItem(forKey: xauXatCodeLockedAttemptsKey(contentID)).get() == "destroyed"
}

@discardableResult
public func xauXatSetCodeLockedAttemptCount(_ count: Int, contentID: String) -> Bool {
    let item = KeyChainItem(forKey: xauXatCodeLockedAttemptsKey(contentID))
    return count > 0 ? item.set(String(count)) : item.remove()
}

@discardableResult
public func xauXatMarkCodeLockedContentDestroyed(_ contentID: String) -> Bool {
    KeyChainItem(forKey: xauXatCodeLockedAttemptsKey(contentID)).set("destroyed")
}

func randomDatabasePassword() -> String {
    var keyData = Data(count: 32)
    let status = keyData.withUnsafeMutableBytes {
        SecRandomCopyBytes(kSecRandomDefault, 32, $0.baseAddress!)
    }
    if status == errSecSuccess {
        return keyData.base64EncodedString()
    } else {
        logger.error("randomDatabasePassword: error \(status)")
        return ""
    }
}

#if DEBUG
public func xauXatDirectCallTestDatabaseKey() -> String? {
    let item = KeyChainItem(forKey: "xauxatDirectCallTestDatabaseKey")
    if let key = item.get(), !key.isEmpty { return key }
    let key = randomDatabasePassword()
    return !key.isEmpty && item.set(key) ? key : nil
}
#endif

private func getItemData(forKey key: String) -> Data? {
    try? readItemData(forKey: key)
}

// A locked or unavailable Keychain must never look like an unconfigured vault.
private func readItemData(forKey key: String) throws -> Data? {
    var query = baseItemQuery(forKey: key)
    query[kSecMatchLimit] = kSecMatchLimitOne
    query[kSecReturnData] = true as AnyObject?

    var dataRef: CFTypeRef?
    let status = SecItemCopyMatching(query as CFDictionary, &dataRef)
    if status == errSecItemNotFound { return nil }
    guard status == errSecSuccess, let data = dataRef as? Data else {
        logger.error("Keychain read failed: \(status)")
        throw VaultStorageError.unavailable
    }
    return data
}

private func getItemString(forKey key: String) -> String? {
    if let data = getItemData(forKey: key) {
        return NSString(data: data, encoding: String.Encoding.utf8.rawValue) as? String
    }
    return nil
}

private func setItemData(_ data: Data, forKey key: String) -> Bool {
    var query = baseItemQuery(forKey: key)
    var update = [NSString : AnyObject]()
    update[kSecValueData] = data as AnyObject?
    update[kSecAttrAccessible] = ACCESS_POLICY
    var status: OSStatus
    if getItemData(forKey: key) == nil {
        for (key, value) in update { query[key] = value }
        status = SecItemAdd(query as CFDictionary, nil)
    } else {
        status = SecItemUpdate(query as CFDictionary, update as CFDictionary)
    }
    if status != errSecSuccess {
        logger.error("setItemData: error setting data for key '\(key)', error: \(status)")
        return false
    }
    return true
}

private func setItemString(_ s: String, forKey key: String) -> Bool {
    if let data = s.data(using: .utf8) {
        return setItemData(data, forKey: key)
    }
    return false
}

private func deleteItem(forKey key: String) -> Bool {
    let query = baseItemQuery(forKey: key)
    let status = SecItemDelete(query as CFDictionary)
    if status != errSecSuccess && status != errSecItemNotFound {
        logger.error("deleteItem: error deleting data for key '\(key)', error: \(status)")
        return false
    }
    return true
}

private func baseItemQuery(forKey key: String) -> [NSString : AnyObject] {
    var query = [NSString : AnyObject]()
    query[kSecClass] = kSecClassGenericPassword
    query[kSecAttrAccount] = key as AnyObject?
    #if TARGET_OS_IOS && !TARGET_OS_SIMULATOR
        if let accessGroup = Bundle.main.object(forInfoDictionaryKey: ACCESS_GROUP_INFO_KEY) as? String,
           !accessGroup.isEmpty,
           !accessGroup.contains("$(") {
            query[kSecAttrAccessGroup] = accessGroup as AnyObject
        } else {
            logger.error("Missing resolved XauXat keychain access group")
        }
    #endif
    return query
}
