//
//  XauXatCallWakeIntent.swift
//  XauXat (iOS)
//
//  Decides what this device has to tell the call wake service. No side effects.
//

import Foundation
import XauXatCore

enum XauXatCallWakeIntent: Equatable { case register, forget, none }

private let callWakeRegistrationMaxAge: TimeInterval = 7 * 24 * 60 * 60

/// `confirmed` tells whether this process has already brought the service to the
/// state wanted for the current profile, token and settings. `registration` is
/// what the active profile has stored.
func xauXatCallWakeIntent(configured: Bool, primaryScope: Bool, instant: Bool, callKit: Bool, allowed: Bool,
                          token: String?, environment: String,
                          registration: XauXatCallWakeState.Registration?,
                          confirmed: Bool, now: Date) -> XauXatCallWakeIntent {
    guard configured, let token, !token.isEmpty else { return .none }
    guard primaryScope && instant && callKit && allowed else { return confirmed ? .none : .forget }
    guard confirmed, let registration,
          registration.token == token, registration.environment == environment,
          now.timeIntervalSince(registration.at) <= callWakeRegistrationMaxAge
    else { return .register }
    return .none
}
