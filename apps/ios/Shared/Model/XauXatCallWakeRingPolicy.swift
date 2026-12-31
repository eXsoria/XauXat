//
//  XauXatCallWakeRingPolicy.swift
//  XauXat (iOS)
//
//  Decides what follows an attempt to ring a contact's device. No side effects.
//

import Foundation

enum XauXatCallWakeRingOutcome: Equatable {
    case rang
    /// The service does not have the key: another one may work.
    case unknownKey
    case retry(after: TimeInterval)
    case failed
}

/// One more attempt is made when the request may not have arrived. Repeating it is
/// safe, since the service rings once per call.
func xauXatCallWakeRingOutcome(_ answer: Result<Int, XauXatCallWakeFailure>, attempt: Int) -> XauXatCallWakeRingOutcome {
    switch answer {
    case .success: .rang
    case .failure(.status(404, "unknown_cap"?)): .unknownKey
    case .failure(.transport), .failure(.torUnavailable), .failure(.status(503, "in_progress"?)):
        attempt == 0 ? .retry(after: 2) : .failed
    case .failure: .failed
    }
}
