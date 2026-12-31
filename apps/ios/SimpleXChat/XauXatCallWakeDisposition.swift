//
//  XauXatCallWakeDisposition.swift
//  SimpleXChat
//
//  Decides what to show for a VoIP push of the call wake service. No side effects.
//

import Foundation

public enum XauXatCallWakeDisposition: Equatable {
    /// A contact is calling. `wire` is the call's identifier on both phones and
    /// never the one given to the system, since the caller chose it.
    case ring(chatId: String, wire: UUID, expires: Date)
    /// iOS requires a call to be shown for every push: it is ended at once.
    case expire
}

/// Nil if the push does not come from the service. `allowed` tells whether calls
/// may ring this device now.
public func xauXatCallWakeDisposition(_ payload: [AnyHashable: Any], state: XauXatCallWakeState,
                                      allowed: Bool, now: Date) -> XauXatCallWakeDisposition? {
    guard payload["v"] != nil else { return nil }
    guard allowed, let pushKey = state.pushKey,
          let ring = XauXatCallWakeRing(push: payload, privateKey: pushKey),
          let peer = state.peer(cap: ring.cap),
          ring.verify(ringKey: peer.ringKey, now: now)
    else { return .expire }
    let expires = min(Date(timeIntervalSince1970: TimeInterval(ring.ts)), now).addingTimeInterval(XauXatCallWake.ringLifetime)
    guard expires > now else { return .expire }
    return .ring(chatId: peer.chatId, wire: ring.call, expires: expires)
}
