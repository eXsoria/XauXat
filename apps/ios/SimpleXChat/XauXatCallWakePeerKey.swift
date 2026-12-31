//
//  XauXatCallWakePeerKey.swift
//  SimpleXChat
//
//  Stores the call wake key a contact sent. The app and the notification
//  extension both receive these; only the app talks to the service.
//

import Foundation

/// Stores the public key a contact will sign its ring requests with, in base64url.
/// Returns false if calls are not allowed, the key is malformed or nothing changed.
public func xauXatCallWakeStorePeerKey(chatId: String, ringKey: String, callsAllowed: Bool, now: Date = Date()) -> Bool {
    guard callsAllowed, let key = XauXatCallWake.data(b64url: ringKey) else { return false }
    return xauXatCallWakeUpdate { $0.acceptPeerKey(chatId: chatId, ringKey: key, now: now) }
}
