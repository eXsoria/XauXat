//
//  GroupDefaults.swift
//  SimpleX (iOS)
//
//  Created by Evgeny on 26/04/2022.
//  Copyright © 2022 SimpleX Chat. All rights reserved.
//

import Foundation
import SwiftUI
import StoreKit

public enum XauXatPlusConfiguration {
    static let fallbackProductID = "pt.exsoria.xauxat.plus.monthly"
    // A Release or TestFlight build must never grant Plus by installation.
    public static let includedInBuild = false

    // The app can be refreshing its catalog while a subscriber saves a file.
    // Read verified entitlements directly in either process, independently of
    // the product fetch, with the same grace-period handling as the paywall.
    public static func requiresFreeVaultLimit() async -> Bool {
        if includedInBuild { return false }
        return await !hasVerifiedMembership()
    }

    // The PIN prompt and the share extension do not need a product catalog.
    public static func hasPlusAccess() async -> Bool {
        if includedInBuild { return true }
        return await hasVerifiedMembership()
    }

    public static func hasVerifiedMembership() async -> Bool {
        for await result in StoreKit.Transaction.currentEntitlements {
            if case let .verified(transaction) = result,
               transaction.productID == productID,
               transaction.revocationDate == nil { return true }
        }
        return false
    }

    public static var productID: String {
        if let override = ProcessInfo.processInfo.environment["XAUXAT_PLUS_PRODUCT_ID"],
           !override.isEmpty {
            return override
        }
        if let configured = Bundle.main.object(forInfoDictionaryKey: "XauXatPlusProductID") as? String,
           !configured.isEmpty,
           !configured.contains("$(") {
            return configured
        }
        return fallbackProductID
    }
}

public let appSuspendTimeout: Int = 15 // seconds

public let defaultProfileImageCorner: Double = 22.5

let GROUP_DEFAULT_APP_STATE = "appState"
let GROUP_DEFAULT_NSE_STATE = "nseState"
let GROUP_DEFAULT_SE_STATE = "seState"
let GROUP_DEFAULT_DB_CONTAINER = "dbContainer"
public let GROUP_DEFAULT_CHAT_LAST_START = "chatLastStart"
public let GROUP_DEFAULT_CHAT_LAST_BACKGROUND_RUN = "chatLastBackgroundRun"
let GROUP_DEFAULT_NTF_PREVIEW_MODE = "ntfPreviewMode"
public let GROUP_DEFAULT_NTF_ENABLE_LOCAL = "ntfEnableLocal" // no longer used
public let GROUP_DEFAULT_NTF_ENABLE_PERIODIC = "ntfEnablePeriodic" // no longer used
// replaces DEFAULT_PERFORM_LA
let GROUP_DEFAULT_APP_LOCAL_AUTH_ENABLED = "appLocalAuthEnabled"
public let GROUP_DEFAULT_ALLOW_SHARE_EXTENSION = "allowShareExtension"
// replaces DEFAULT_PRIVACY_LINK_PREVIEWS
public let GROUP_DEFAULT_PRIVACY_LINK_PREVIEWS = "privacyLinkPreviews"
// Renew the choice after the pre-0.0.1 release disclosure changed to cover IP exposure.
public let GROUP_DEFAULT_PRIVACY_LINK_PREVIEWS_SHOW_ALERT = "XauXat.previewDisclosure.v2.showAlert"
public let GROUP_DEFAULT_PRIVACY_SANITIZE_LINKS = "privacySanitizeLinks"
// This setting is a main one, while having an unused duplicate from the past: DEFAULT_PRIVACY_ACCEPT_IMAGES
let GROUP_DEFAULT_PRIVACY_ACCEPT_IMAGES = "privacyAcceptImages"
public let GROUP_DEFAULT_PRIVACY_TRANSFER_IMAGES_INLINE = "privacyTransferImagesInline" // no longer used
public let GROUP_DEFAULT_PRIVACY_ENCRYPT_LOCAL_FILES = "privacyEncryptLocalFiles"
public let GROUP_DEFAULT_PRIVACY_ASK_TO_APPROVE_RELAYS = "privacyAskToApproveRelays"
// replaces DEFAULT_PROFILE_IMAGE_CORNER_RADIUS
public let GROUP_DEFAULT_PROFILE_IMAGE_CORNER_RADIUS = "profileImageCornerRadius"
let GROUP_DEFAULT_NTF_BADGE_COUNT = "ntgBadgeCount"
public let GROUP_DEFAULT_NETWORK_SOCKS_PROXY = "networkSocksProxy"
public let GROUP_DEFAULT_XAUXAT_TOR_SOCKS_PROXY = "xauxatTorSocksProxy"
public let GROUP_DEFAULT_XAUXAT_TOR_READY = "xauxatTorReady"
let GROUP_DEFAULT_NETWORK_USE_ONION_HOSTS = "networkUseOnionHosts"
let GROUP_DEFAULT_NETWORK_SESSION_MODE = "networkSessionMode"
let GROUP_DEFAULT_NETWORK_SMP_PROXY_MODE = "networkSMPProxyMode"
let GROUP_DEFAULT_NETWORK_SMP_PROXY_FALLBACK = "networkSMPProxyFallback"
let GROUP_DEFAULT_NETWORK_SMP_WEB_PORT_SERVERS = "networkSMPWebPortServers"
//let GROUP_DEFAULT_NETWORK_TCP_CONNECT_TIMEOUT = "networkTCPConnectTimeout"
//let GROUP_DEFAULT_NETWORK_TCP_TIMEOUT = "networkTCPTimeout"
let GROUP_DEFAULT_NETWORK_TCP_CONNECT_TIMEOUT_BACKGROUND = "networkTCPConnectTimeoutBackground"
let GROUP_DEFAULT_NETWORK_TCP_CONNECT_TIMEOUT_INTERACTIVE = "networkTCPConnectTimeoutInteractive"
let GROUP_DEFAULT_NETWORK_TCP_TIMEOUT_BACKGROUND = "networkTCPTimeoutInteractive"
let GROUP_DEFAULT_NETWORK_TCP_TIMEOUT_INTERACTIVE = "networkTCPTimeoutBackground"
let GROUP_DEFAULT_NETWORK_TCP_TIMEOUT_PER_KB = "networkTCPTimeoutPerKb"
let GROUP_DEFAULT_NETWORK_RCV_CONCURRENCY = "networkRcvConcurrency"
let GROUP_DEFAULT_NETWORK_SMP_PING_INTERVAL = "networkSMPPingInterval"
let GROUP_DEFAULT_NETWORK_SMP_PING_COUNT = "networkSMPPingCount"
let GROUP_DEFAULT_NETWORK_ENABLE_KEEP_ALIVE = "networkEnableKeepAlive"
let GROUP_DEFAULT_NETWORK_TCP_KEEP_IDLE = "networkTCPKeepIdle"
let GROUP_DEFAULT_NETWORK_TCP_KEEP_INTVL = "networkTCPKeepIntvl"
let GROUP_DEFAULT_NETWORK_TCP_KEEP_CNT = "networkTCPKeepCnt"
public let GROUP_DEFAULT_INCOGNITO = "incognito"
let GROUP_DEFAULT_STORE_DB_PASSPHRASE = "storeDBPassphrase"
public let GROUP_DEFAULT_INITIAL_RANDOM_DB_PASSPHRASE = "initialRandomDBPassphrase"
public let GROUP_DEFAULT_CONFIRM_DB_UPGRADES = "confirmDBUpgrades"
public let GROUP_DEFAULT_CALL_KIT_ENABLED = "callKitEnabled"
public let GROUP_DEFAULT_CALL_WAKE_ALLOWED = "callWakeAllowed"
public let GROUP_DEFAULT_PQ_EXPERIMENTAL_ENABLED = "pqExperimentalEnabled" // no longer used
public let GROUP_DEFAULT_ONE_HAND_UI = "oneHandUI"
public let GROUP_DEFAULT_CHAT_BOTTOM_BAR = "chatBottomBar"

public let APP_GROUP_NAME = "group.pt.exsoria.xauxat"

public let groupDefaults = UserDefaults(suiteName: APP_GROUP_NAME)!

/// One affirmative decision for both named preset operators on this installation.
/// A pre-upgrade core flag, an imported profile or notification preference is not
/// evidence of that decision. Extensions also wait for the primary store to agree.
public enum XauXatNetworkAgreement {
    public static let commit = "df5cf8e069c4fc9eb8d1237b3bd65787f0d911a5"
    private static let operators = ["flux", "simplex"]
    private static let receiptKey = "XauXat.operatorAgreement.v1"
    private static let confirmationKey = "XauXat.confirmedPrimaryOperators.v1"

    private static var receipt: [String: Any]? {
        guard let value = groupDefaults.dictionary(forKey: receiptKey),
              value["commit"] as? String == commit,
              value["operators"] as? [String] == operators,
              value["ageConfirmed"] as? Bool == true,
              value["acceptedAt"] is Date else { return nil }
        return value
    }

    public static var canConnect: Bool { receipt != nil }

    public static var canUseExtensions: Bool {
        guard let acceptedAt = receipt?["acceptedAt"] as? Date else { return false }
        return groupDefaults.object(forKey: confirmationKey) as? Date == acceptedAt
    }

    @discardableResult
    public static func accept(ageConfirmed: Bool, termsAccepted: Bool) -> Bool {
        guard ageConfirmed, termsAccepted else { return false }
        groupDefaults.removeObject(forKey: confirmationKey)
        groupDefaults.set(["commit": commit, "operators": operators,
                           "ageConfirmed": true, "acceptedAt": Date.now] as [String: Any], forKey: receiptKey)
        return canConnect
    }

    public static func confirmPrimaryStore() {
        guard let acceptedAt = receipt?["acceptedAt"] as? Date else { return }
        if !canUseExtensions { groupDefaults.set(acceptedAt, forKey: confirmationKey) }
    }
}

public let groupAppDefaults: [String: Any] = [
    GROUP_DEFAULT_NTF_ENABLE_LOCAL: false,
    GROUP_DEFAULT_NTF_ENABLE_PERIODIC: false,
    // A closed loopback port is the fail-closed route until embedded Tor is ready.
    GROUP_DEFAULT_XAUXAT_TOR_SOCKS_PROXY: "127.0.0.1:1",
    GROUP_DEFAULT_XAUXAT_TOR_READY: false,
    GROUP_DEFAULT_NETWORK_USE_ONION_HOSTS: OnionHosts.no.rawValue,
    GROUP_DEFAULT_NETWORK_SESSION_MODE: TransportSessionMode.session.rawValue,
    GROUP_DEFAULT_NETWORK_SMP_PROXY_MODE: SMPProxyMode.unknown.rawValue,
    GROUP_DEFAULT_NETWORK_SMP_PROXY_FALLBACK: SMPProxyFallback.allowProtected.rawValue,
    GROUP_DEFAULT_NETWORK_SMP_WEB_PORT_SERVERS: SMPWebPortServers.preset.rawValue,
    GROUP_DEFAULT_NETWORK_TCP_CONNECT_TIMEOUT_BACKGROUND: NetCfg.defaults.tcpConnectTimeout.backgroundTimeout,
    GROUP_DEFAULT_NETWORK_TCP_CONNECT_TIMEOUT_INTERACTIVE: NetCfg.defaults.tcpConnectTimeout.interactiveTimeout,
    GROUP_DEFAULT_NETWORK_TCP_TIMEOUT_BACKGROUND: NetCfg.defaults.tcpTimeout.backgroundTimeout,
    GROUP_DEFAULT_NETWORK_TCP_TIMEOUT_INTERACTIVE: NetCfg.defaults.tcpTimeout.interactiveTimeout,
    GROUP_DEFAULT_NETWORK_TCP_TIMEOUT_PER_KB: NetCfg.defaults.tcpTimeoutPerKb,
    GROUP_DEFAULT_NETWORK_RCV_CONCURRENCY: NetCfg.defaults.rcvConcurrency,
    GROUP_DEFAULT_NETWORK_SMP_PING_INTERVAL: NetCfg.defaults.smpPingInterval,
    GROUP_DEFAULT_NETWORK_SMP_PING_COUNT: NetCfg.defaults.smpPingCount,
    GROUP_DEFAULT_NETWORK_ENABLE_KEEP_ALIVE: NetCfg.defaults.enableKeepAlive,
    GROUP_DEFAULT_NETWORK_TCP_KEEP_IDLE: KeepAliveOpts.defaults.keepIdle,
    GROUP_DEFAULT_NETWORK_TCP_KEEP_INTVL: KeepAliveOpts.defaults.keepIntvl,
    GROUP_DEFAULT_NETWORK_TCP_KEEP_CNT: KeepAliveOpts.defaults.keepCnt,
    GROUP_DEFAULT_INCOGNITO: false,
    GROUP_DEFAULT_STORE_DB_PASSPHRASE: true,
    GROUP_DEFAULT_INITIAL_RANDOM_DB_PASSPHRASE: false,
    GROUP_DEFAULT_APP_LOCAL_AUTH_ENABLED: true,
    GROUP_DEFAULT_ALLOW_SHARE_EXTENSION: false,
    GROUP_DEFAULT_PRIVACY_LINK_PREVIEWS: true,
    GROUP_DEFAULT_PRIVACY_LINK_PREVIEWS_SHOW_ALERT: true,
    GROUP_DEFAULT_PRIVACY_SANITIZE_LINKS: false,
    GROUP_DEFAULT_PRIVACY_ACCEPT_IMAGES: true,
    GROUP_DEFAULT_PRIVACY_TRANSFER_IMAGES_INLINE: false,
    GROUP_DEFAULT_PRIVACY_ENCRYPT_LOCAL_FILES: true,
    GROUP_DEFAULT_PRIVACY_ASK_TO_APPROVE_RELAYS: true,
    GROUP_DEFAULT_PROFILE_IMAGE_CORNER_RADIUS: defaultProfileImageCorner,
    GROUP_DEFAULT_CONFIRM_DB_UPGRADES: false,
    GROUP_DEFAULT_CALL_KIT_ENABLED: true,
    GROUP_DEFAULT_CALL_WAKE_ALLOWED: true,
    GROUP_DEFAULT_PQ_EXPERIMENTAL_ENABLED: false,
    GROUP_DEFAULT_ONE_HAND_UI: true,
    GROUP_DEFAULT_CHAT_BOTTOM_BAR: true
]

public func registerGroupDefaults() {
    groupDefaults.register(defaults: groupAppDefaults)
}

public enum AppState: String, Codable {
    case active
    case activating
    case bgRefresh
    case suspending
    case suspended
    case stopped

    public var running: Bool {
        switch self {
        case .active: return true
        case .activating: return true
        case .bgRefresh: return true
        default: return false
        }
    }

    public var inactive: Bool {
        switch self {
        case .suspending: return true
        case .suspended: return true
        default: return false
        }
    }

    public var canSuspend: Bool {
        switch self {
        case .active: return true
        case .activating: return true
        case .bgRefresh: return true
        default: return false
        }
    }
}

public enum NSEState: String, Codable {
    case created
    case starting
    case active
    case suspending
    case suspended

    public var inactive: Bool {
        switch self {
        case .created: true
        case .suspended: true
        default: false
        }
    }

    public var canSuspend: Bool {
        if case .active = self { true } else { false }
    }
}

public enum SEState: String, Codable {
    case inactive
    case sendingMessage
}

public enum DBContainer: String {
    case documents
    case group
}

// appStateGroupDefault must not be used in the app directly, only via AppChatState singleton
public let appStateGroupDefault = EnumDefault<AppState>(
    defaults: groupDefaults,
    forKey: GROUP_DEFAULT_APP_STATE,
    withDefault: .active
)

// nseStateGroupDefault must not be used in NSE directly, only via NSEChatState singleton
public let nseStateGroupDefault = EnumDefault<NSEState>(
    defaults: groupDefaults,
    forKey: GROUP_DEFAULT_NSE_STATE,
    withDefault: .suspended // so that NSE that was never launched does not delay the app from resuming
)

public let seStateGroupDefault = EnumDefault<SEState>(
    defaults: groupDefaults,
    forKey: GROUP_DEFAULT_SE_STATE,
    withDefault: .inactive
)

// inactive app states do not include "stopped" state
public func allowBackgroundRefresh() -> Bool {
    appStateGroupDefault.get().inactive && nseStateGroupDefault.get().inactive
}

public let dbContainerGroupDefault = EnumDefault<DBContainer>(
    defaults: groupDefaults,
    forKey: GROUP_DEFAULT_DB_CONTAINER,
    withDefault: .documents
)

public let chatLastStartGroupDefault = DateDefault(defaults: groupDefaults, forKey: GROUP_DEFAULT_CHAT_LAST_START)

public let chatLastBackgroundRunGroupDefault = DateDefault(defaults: groupDefaults, forKey: GROUP_DEFAULT_CHAT_LAST_BACKGROUND_RUN)

public let ntfPreviewModeGroupDefault = EnumDefault<NotificationPreviewMode>(
    defaults: groupDefaults,
    forKey: GROUP_DEFAULT_NTF_PREVIEW_MODE,
    withDefault: .message
)

/// XauXat never exposes contact names or message contents in system notifications.
/// Keep the upstream preference stored for compatibility, but do not use it when
/// rendering notifications in either the app or its notification service extension.
public let xauXatNtfPreviewMode: NotificationPreviewMode = .hidden

public let incognitoGroupDefault = BoolDefault(defaults: groupDefaults, forKey: GROUP_DEFAULT_INCOGNITO)

public let appLocalAuthEnabledGroupDefault = BoolDefault(defaults: groupDefaults, forKey: GROUP_DEFAULT_APP_LOCAL_AUTH_ENABLED)

public let allowShareExtensionGroupDefault = BoolDefault(defaults: groupDefaults, forKey: GROUP_DEFAULT_ALLOW_SHARE_EXTENSION)

public let privacyLinkPreviewsGroupDefault =  BoolDefault(defaults: groupDefaults, forKey: GROUP_DEFAULT_PRIVACY_LINK_PREVIEWS)

public let privacyLinkPreviewsShowAlertGroupDefault =  BoolDefault(defaults: groupDefaults, forKey: GROUP_DEFAULT_PRIVACY_LINK_PREVIEWS_SHOW_ALERT)

// This setting is a main one, while having an unused duplicate from the past: DEFAULT_PRIVACY_ACCEPT_IMAGES
public let privacyAcceptImagesGroupDefault = BoolDefault(defaults: groupDefaults, forKey: GROUP_DEFAULT_PRIVACY_ACCEPT_IMAGES)

public let privacyEncryptLocalFilesGroupDefault = BoolDefault(defaults: groupDefaults, forKey: GROUP_DEFAULT_PRIVACY_ENCRYPT_LOCAL_FILES)

public let privacyAskToApproveRelaysGroupDefault = BoolDefault(defaults: groupDefaults, forKey: GROUP_DEFAULT_PRIVACY_ASK_TO_APPROVE_RELAYS)

public let privacySanitizeLinksGroupDefault = BoolDefault(defaults: groupDefaults, forKey: GROUP_DEFAULT_PRIVACY_SANITIZE_LINKS)

public let profileImageCornerRadiusGroupDefault = Default<Double>(defaults: groupDefaults, forKey: GROUP_DEFAULT_PROFILE_IMAGE_CORNER_RADIUS)

public let ntfBadgeCountGroupDefault = IntDefault(defaults: groupDefaults, forKey: GROUP_DEFAULT_NTF_BADGE_COUNT)

public let networkUseOnionHostsGroupDefault = EnumDefault<OnionHosts>(
    defaults: groupDefaults,
    forKey: GROUP_DEFAULT_NETWORK_USE_ONION_HOSTS,
    withDefault: .no
)

public let networkSessionModeGroupDefault = EnumDefault<TransportSessionMode>(
    defaults: groupDefaults,
    forKey: GROUP_DEFAULT_NETWORK_SESSION_MODE,
    withDefault: .session
)

public let networkSMPProxyModeGroupDefault = EnumDefault<SMPProxyMode>(
    defaults: groupDefaults,
    forKey: GROUP_DEFAULT_NETWORK_SMP_PROXY_MODE,
    withDefault: .unknown
)

public let networkSMPProxyFallbackGroupDefault = EnumDefault<SMPProxyFallback>(
    defaults: groupDefaults,
    forKey: GROUP_DEFAULT_NETWORK_SMP_PROXY_FALLBACK,
    withDefault: .allowProtected
)

public let networkSMPWebPortServersDefault = EnumDefault<SMPWebPortServers>(
    defaults: groupDefaults,
    forKey: GROUP_DEFAULT_NETWORK_SMP_WEB_PORT_SERVERS,
    withDefault: .preset
)

public let storeDBPassphraseGroupDefault = BoolDefault(defaults: groupDefaults, forKey: GROUP_DEFAULT_STORE_DB_PASSPHRASE)

public let initialRandomDBPassphraseGroupDefault = BoolDefault(defaults: groupDefaults, forKey: GROUP_DEFAULT_INITIAL_RANDOM_DB_PASSPHRASE)

public let confirmDBUpgradesGroupDefault = BoolDefault(defaults: groupDefaults, forKey: GROUP_DEFAULT_CONFIRM_DB_UPGRADES)

public let callKitEnabledGroupDefault = BoolDefault(defaults: groupDefaults, forKey: GROUP_DEFAULT_CALL_KIT_ENABLED)

/// Whether contacts may ring this device through the call wake service.
public let xauXatCallWakeAllowedGroupDefault = BoolDefault(defaults: groupDefaults, forKey: GROUP_DEFAULT_CALL_WAKE_ALLOWED)

public class DateDefault {
    var defaults: UserDefaults
    var key: String

    public init(defaults: UserDefaults = UserDefaults.standard, forKey: String) {
        self.defaults = defaults
        self.key = forKey
    }

    public func get() -> Date {
        let ts = defaults.double(forKey: key)
        return Date(timeIntervalSince1970: ts)
    }

    public func set(_ ts: Date) {
        defaults.set(ts.timeIntervalSince1970, forKey: key)
        defaults.synchronize()
    }
}

public class EnumDefault<T: RawRepresentable> where T.RawValue == String {
    var defaults: UserDefaults
    var key: String
    var defaultValue: T

    public init(defaults: UserDefaults = UserDefaults.standard, forKey: String, withDefault: T) {
        self.defaults = defaults
        self.key = forKey
        self.defaultValue = withDefault
    }

    public func get() -> T {
        if let rawValue = defaults.string(forKey: key),
           let value = T(rawValue: rawValue) {
            return value
        }
        return defaultValue
    }

    public func set(_ value: T) {
        defaults.set(value.rawValue, forKey: key)
        defaults.synchronize()
    }
}

public class BoolDefault: Default<Bool> {
    @inline(__always)
    public func get() -> Bool {
        self.defaults.bool(forKey: self.key)
    }
}

public class IntDefault: Default<Int> {
    @inline(__always)
    public func get() -> Int {
        self.defaults.integer(forKey: self.key)
    }
}

public class Default<T> {
    var defaults: UserDefaults
    var key: String

    @inline(__always)
    public init(defaults: UserDefaults = UserDefaults.standard, forKey: String) {
        self.defaults = defaults
        self.key = forKey
    }

    @inline(__always)
    public func set(_ value: T) {
        defaults.set(value, forKey: key)
        defaults.synchronize()
    }
}

public func getNetCfg() -> NetCfg {
    let socksProxy = groupDefaults.string(forKey: GROUP_DEFAULT_XAUXAT_TOR_SOCKS_PROXY) ?? "127.0.0.1:1"
    // Require onion endpoints: XauXat reaches relays only at their .onion
    // addresses, so traffic stays inside Tor end-to-end (no exit node). The
    // SOCKS route is always-on regardless.
    let (hostMode, requiredHostMode) = OnionHosts.require.hostMode
    let sessionMode = networkSessionModeGroupDefault.get()
    // XauXat owns message routing: messages always use an intermediate relay,
    // over the mandatory Tor route. A destination server that cannot proxy
    // falls back to a direct send that still goes through Tor (IP stays
    // hidden); the IP is never exposed.
    let smpProxyMode = SMPProxyMode.always
    let smpProxyFallback = SMPProxyFallback.allowProtected
    let smpWebPortServers = networkSMPWebPortServersDefault.get()
    let tcpConnectTimeout = NetworkTimeout(
            backgroundTimeout: groupDefaults.integer(forKey: GROUP_DEFAULT_NETWORK_TCP_CONNECT_TIMEOUT_BACKGROUND),
            interactiveTimeout: groupDefaults.integer(forKey: GROUP_DEFAULT_NETWORK_TCP_CONNECT_TIMEOUT_INTERACTIVE)
        )
    let tcpTimeout = NetworkTimeout(
            backgroundTimeout: groupDefaults.integer(forKey: GROUP_DEFAULT_NETWORK_TCP_TIMEOUT_BACKGROUND),
            interactiveTimeout: groupDefaults.integer(forKey: GROUP_DEFAULT_NETWORK_TCP_TIMEOUT_INTERACTIVE)
        )
    let tcpTimeoutPerKb = groupDefaults.integer(forKey: GROUP_DEFAULT_NETWORK_TCP_TIMEOUT_PER_KB)
    let rcvConcurrency = groupDefaults.integer(forKey: GROUP_DEFAULT_NETWORK_RCV_CONCURRENCY)
    let smpPingInterval = groupDefaults.integer(forKey: GROUP_DEFAULT_NETWORK_SMP_PING_INTERVAL)
    let smpPingCount = groupDefaults.integer(forKey: GROUP_DEFAULT_NETWORK_SMP_PING_COUNT)
    let enableKeepAlive = groupDefaults.bool(forKey: GROUP_DEFAULT_NETWORK_ENABLE_KEEP_ALIVE)
    var tcpKeepAlive: KeepAliveOpts?
    if enableKeepAlive {
        let keepIdle = groupDefaults.integer(forKey: GROUP_DEFAULT_NETWORK_TCP_KEEP_IDLE)
        let keepIntvl = groupDefaults.integer(forKey: GROUP_DEFAULT_NETWORK_TCP_KEEP_INTVL)
        let keepCnt = groupDefaults.integer(forKey: GROUP_DEFAULT_NETWORK_TCP_KEEP_CNT)
        tcpKeepAlive = KeepAliveOpts(keepIdle: keepIdle, keepIntvl: keepIntvl, keepCnt: keepCnt)
    } else {
        tcpKeepAlive = nil
    }
    return NetCfg(
        socksProxy: socksProxy,
        hostMode: hostMode,
        requiredHostMode: requiredHostMode,
        sessionMode: sessionMode,
        smpProxyMode: smpProxyMode,
        smpProxyFallback: smpProxyFallback,
        smpWebPortServers: smpWebPortServers,
        tcpConnectTimeout: tcpConnectTimeout,
        tcpTimeout: tcpTimeout,
        tcpTimeoutPerKb: tcpTimeoutPerKb,
        rcvConcurrency: rcvConcurrency,
        tcpKeepAlive: tcpKeepAlive,
        smpPingInterval: smpPingInterval,
        smpPingCount: smpPingCount,
        logTLSErrors: false
    ).withProxyTimeouts
}

public func setXauXatTorSocksPort(_ port: UInt16?) {
    if let port, port > 0 {
        groupDefaults.set("127.0.0.1:\(port)", forKey: GROUP_DEFAULT_XAUXAT_TOR_SOCKS_PROXY)
        groupDefaults.set(true, forKey: GROUP_DEFAULT_XAUXAT_TOR_READY)
    } else {
        groupDefaults.set("127.0.0.1:1", forKey: GROUP_DEFAULT_XAUXAT_TOR_SOCKS_PROXY)
        groupDefaults.set(false, forKey: GROUP_DEFAULT_XAUXAT_TOR_READY)
    }
    groupDefaults.synchronize()
}

public func isXauXatTorReady() -> Bool {
    XauXatNetworkAgreement.canConnect && groupDefaults.bool(forKey: GROUP_DEFAULT_XAUXAT_TOR_READY)
}

/// A single, public invariant for the iOS shell and diagnostics. Keeping this
/// check next to `NetCfg` also lets us inspect the otherwise module-internal
/// SOCKS mode without widening the protocol API.
public func isXauXatManagedTorConfig(_ cfg: NetCfg) -> Bool {
    guard isXauXatTorReady(),
          let proxy = cfg.socksProxy,
          proxy.hasPrefix("127.0.0.1:"),
          proxy != "127.0.0.1:1" else {
        return false
    }
    return cfg.socksMode == .always &&
        cfg.hostMode == .onionHost &&
        cfg.requiredHostMode &&
        cfg.smpProxyMode == .always
}

/// Retains every tunable network value supplied by upstream UI/code while
/// replacing only the route fields that XauXat owns.
public func xauXatManagedTorConfig(_ cfg: NetCfg) -> NetCfg {
    xauXatManagedTorConfig(
        cfg,
        socksProxy: groupDefaults.string(forKey: GROUP_DEFAULT_XAUXAT_TOR_SOCKS_PROXY) ?? "127.0.0.1:1"
    )
}

/// Applies XauXat's Tor-only route using a process-local endpoint. Extensions
/// use this overload because they cannot rely on the main app's Tor process or
/// publish their short-lived SOCKS port as if it belonged to the app.
public func xauXatManagedTorConfig(_ cfg: NetCfg, socksProxy: String) -> NetCfg {
    var managed = cfg
    let endpoint = socksProxy.split(separator: ":", omittingEmptySubsequences: false)
    let isValidLoopback = endpoint.count == 2 &&
        endpoint[0] == "127.0.0.1" &&
        UInt16(endpoint[1]).map { $0 > 0 } == true
    managed.socksProxy = isValidLoopback ? socksProxy : "127.0.0.1:1"
    managed.socksMode = .always
    managed.hostMode = .onionHost
    managed.requiredHostMode = true
    managed.smpProxyMode = .always
    managed.smpProxyFallback = .allowProtected
    return managed.withProxyTimeouts
}

public func setNetCfg(_ cfg: NetCfg, networkProxy: NetworkProxy?) {
    networkUseOnionHostsGroupDefault.set(OnionHosts(netCfg: cfg))
    networkSessionModeGroupDefault.set(cfg.sessionMode)
    networkSMPProxyModeGroupDefault.set(cfg.smpProxyMode)
    networkSMPProxyFallbackGroupDefault.set(cfg.smpProxyFallback)
    // The embedded Tor endpoint is owned by XauXat and cannot be overwritten
    // by imported or legacy user settings.
    networkSMPWebPortServersDefault.set(cfg.smpWebPortServers)
    groupDefaults.set(cfg.tcpConnectTimeout.backgroundTimeout, forKey: GROUP_DEFAULT_NETWORK_TCP_CONNECT_TIMEOUT_BACKGROUND)
    groupDefaults.set(cfg.tcpConnectTimeout.interactiveTimeout, forKey: GROUP_DEFAULT_NETWORK_TCP_CONNECT_TIMEOUT_INTERACTIVE)
    groupDefaults.set(cfg.tcpTimeout.backgroundTimeout, forKey: GROUP_DEFAULT_NETWORK_TCP_TIMEOUT_BACKGROUND)
    groupDefaults.set(cfg.tcpTimeout.interactiveTimeout, forKey: GROUP_DEFAULT_NETWORK_TCP_TIMEOUT_INTERACTIVE)
    groupDefaults.set(cfg.tcpTimeoutPerKb, forKey: GROUP_DEFAULT_NETWORK_TCP_TIMEOUT_PER_KB)
    groupDefaults.set(cfg.rcvConcurrency, forKey: GROUP_DEFAULT_NETWORK_RCV_CONCURRENCY)
    groupDefaults.set(cfg.smpPingInterval, forKey: GROUP_DEFAULT_NETWORK_SMP_PING_INTERVAL)
    groupDefaults.set(cfg.smpPingCount, forKey: GROUP_DEFAULT_NETWORK_SMP_PING_COUNT)
    if let tcpKeepAlive = cfg.tcpKeepAlive {
        groupDefaults.set(true, forKey: GROUP_DEFAULT_NETWORK_ENABLE_KEEP_ALIVE)
        groupDefaults.set(tcpKeepAlive.keepIdle, forKey: GROUP_DEFAULT_NETWORK_TCP_KEEP_IDLE)
        groupDefaults.set(tcpKeepAlive.keepIntvl, forKey: GROUP_DEFAULT_NETWORK_TCP_KEEP_INTVL)
        groupDefaults.set(tcpKeepAlive.keepCnt, forKey: GROUP_DEFAULT_NETWORK_TCP_KEEP_CNT)
    } else {
        groupDefaults.set(false, forKey: GROUP_DEFAULT_NETWORK_ENABLE_KEEP_ALIVE)
    }
    groupDefaults.synchronize()
}
