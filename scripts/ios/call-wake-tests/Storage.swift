// In-memory stand-ins for the call wake accessors of KeyChain.swift, which is
// not part of the test binary.

import Foundation

enum XauXatStorageScope { case primary, decoy }

private let lock = NSLock()
private var scope = XauXatStorageScope.primary
private var states: [XauXatStorageScope: XauXatCallWakeState] = [:]
private var stored: XauXatCallWakeState? {
    get { states[scope] }
    set { states[scope] = newValue }
}
private var writes = 0
/// Makes updates run without being saved, like a Keychain that refuses writes.
var storageRefusesWrites = false

func xauXatStorageScope() -> XauXatStorageScope { scope }
func setXauXatStorageScope(_ newScope: XauXatStorageScope) { scope = newScope }

@discardableResult
func xauXatRemoveCallWakeState(_ scope: XauXatStorageScope) -> Bool {
    states[scope] = nil
    return true
}

public func xauXatCallWakeState() -> XauXatCallWakeState {
    lock.lock()
    defer { lock.unlock() }
    return stored ?? XauXatCallWakeState()
}

public func xauXatCallWakeUpdate<T>(_ body: (inout XauXatCallWakeState) -> T) -> T {
    lock.lock()
    defer { lock.unlock() }
    let previous = stored ?? XauXatCallWakeState()
    var state = previous
    let result = body(&state)
    if state != previous, !storageRefusesWrites {
        stored = state == XauXatCallWakeState() ? nil : state
        writes += 1
    }
    return result
}

public func xauXatCallWakeIncoming(cap: String) -> XauXatCallWakeState.Incoming? {
    xauXatCallWakeState().peer(cap: cap)
}

func storageChecks() {
    let peer = XauXatCallWake.publicKey(privateKey: XauXatCallWake.newPrivateKey())!
    let cap = XauXatCallWake.id(publicKey: peer)
    check(xauXatCallWakeState() == XauXatCallWakeState(), "nothing is stored at first")
    check(xauXatCallWakeUpdate { $0.acceptPeerKey(chatId: "@1", ringKey: peer) }, "update returns the body's result")
    check(!xauXatCallWakeUpdate { $0.acceptPeerKey(chatId: "@1", ringKey: peer) }, "update applies the body to the stored state")
    check(xauXatCallWakeIncoming(cap: cap)?.chatId == "@1", "a stored key is found by its cap")
    check(xauXatCallWakeIncoming(cap: "unknown") == nil, "an unknown cap finds nothing")
    let before = writes
    check(xauXatCallWakeUpdate { _ in 7 } == 7 && writes == before, "a no-op body does not write")
    xauXatCallWakeUpdate { $0.removeContact(chatId: "@1") }
    check(stored != nil, "the service still has to learn of the removal")
    xauXatCallWakeUpdate { $0 = XauXatCallWakeState() }
    check(stored == nil, "an empty state is removed")
}
