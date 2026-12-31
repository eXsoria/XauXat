import CryptoKit
import Foundation

var checks = 0
var failures = 0
func check(_ condition: Bool, _ message: String) {
    checks += 1
    guard !condition else { return }
    failures += 1
    print("FAIL: \(message)")
}

struct Vectors: Decodable {
    struct Key: Decodable {
        let seed: String
        let key: String
        let id: String
    }
    struct Signed: Decodable {
        let register: String
        let caps: String
        let ring: String
    }
    struct Push: Decodable {
        let seed: String
        let key: String
        let plaintext: String
        let box: String
    }
    let reg: Key
    let push: Push
    let ring_keys: String
    let ring: Key
    let token: String
    let env: String
    let call: String
    let ts: Int64
    let messages: Signed
    let signatures: Signed
}

func protocolChecks(_ vectors: Vectors) {
    codingChecks()
    vectorChecks(vectors)
    keyChecks(vectors)
    pushChecks(vectors)
    ringChecks(vectors)
    payloadChecks(vectors)
}

func codingChecks() {
    for count in 0...66 {
        let data = Data((0..<count).map { UInt8(truncatingIfNeeded: $0 &* 37 &+ 251) })
        let text = XauXatCallWake.b64url(data)
        check(!text.contains("=") && !text.contains("+") && !text.contains("/"), "b64url must be unpadded and URL safe (\(count) bytes)")
        check(XauXatCallWake.data(b64url: text) == data, "b64url must round-trip \(count) bytes")
    }
    check(XauXatCallWake.b64url(Data([0xfb, 0xff])) == "-_8", "b64url must use the URL alphabet")
    for (name, text) in [
        ("padding", "AA=="),
        ("partial padding", "AAA="),
        ("standard plus", "AA+A"),
        ("standard slash", "AA/A"),
        ("space", "AA A"),
        ("newline", "AAAA\n"),
        ("non ASCII", "AAAé"),
        ("impossible length 1", "A"),
        ("impossible length 5", "AAAAA"),
        ("non-zero trailing bits, 2 characters", "AB"),
        ("non-zero trailing bits, 3 characters", "AAB"),
        // The same case the service rejects in TestDecodeKey.
        ("non-canonical key", String(repeating: "A", count: 42) + "B"),
    ] {
        check(XauXatCallWake.data(b64url: text) == nil, "b64url must reject \(name)")
    }
}

func vectorChecks(_ vectors: Vectors) {
    let regKey = XauXatCallWake.data(b64url: vectors.reg.key)!
    let ringKey = XauXatCallWake.data(b64url: vectors.ring.key)!
    let regSeed = XauXatCallWake.data(b64url: vectors.reg.seed)!
    let ringSeed = XauXatCallWake.data(b64url: vectors.ring.seed)!
    check(XauXatCallWake.id(publicKey: regKey) == vectors.reg.id, "reg id must match the service")
    check(XauXatCallWake.id(publicKey: ringKey) == vectors.ring.id, "cap id must match the service")
    check(XauXatCallWake.publicKey(privateKey: regSeed) == regKey, "seed must derive the vector registration key")
    check(XauXatCallWake.publicKey(privateKey: ringSeed) == ringKey, "seed must derive the vector key")

    let register = XauXatCallWake.registerMessage(reg: vectors.reg.id, token: vectors.token, env: vectors.env, pushKey: vectors.push.key, ts: vectors.ts)
    let caps = XauXatCallWake.capsMessage(reg: vectors.reg.id, ringKeys: vectors.ring_keys, ts: vectors.ts)
    let ring = XauXatCallWake.ringMessage(cap: vectors.ring.id, call: vectors.call, ts: vectors.ts)
    for (name, message, expected, signature, seed, key) in [
        ("register", register, vectors.messages.register, vectors.signatures.register, regSeed, regKey),
        ("caps", caps, vectors.messages.caps, vectors.signatures.caps, regSeed, regKey),
        ("ring", ring, vectors.messages.ring, vectors.signatures.ring, ringSeed, ringKey),
    ] {
        check(message == Data(expected.utf8), "\(name) message layout")
        let publicKey = try! Curve25519.Signing.PublicKey(rawRepresentation: key)
        let theirs = XauXatCallWake.data(b64url: signature)!
        check(publicKey.isValidSignature(theirs, for: message), "\(name) vector signature must verify")
        // CryptoKit signatures are randomised, so only a round trip can be checked.
        let ours = XauXatCallWake.sign(message, privateKey: seed)
        check(ours.map { publicKey.isValidSignature($0, for: message) } == true, "own \(name) signature must verify")
    }
}

func pushChecks(_ vectors: Vectors) {
    let seed = XauXatCallWake.data(b64url: vectors.push.seed)!
    let box = vectors.push.box
    check(XauXatCallWake.pushPublicKey(privateKey: seed).map(XauXatCallWake.b64url) == vectors.push.key, "push key must match the service")
    check(XauXatCallWake.openPush(box, privateKey: seed) == Data(vectors.push.plaintext.utf8), "a sealed push must open")
    check(XauXatCallWake.openPush(box, privateKey: XauXatCallWake.newPushKey()) == nil, "another device cannot open it")
    let bytes = XauXatCallWake.data(b64url: box)!
    for index in [0, 31, 32, bytes.count - 17, bytes.count - 16, bytes.count - 1] {
        var bad = bytes
        bad[index] ^= 1
        check(XauXatCallWake.openPush(XauXatCallWake.b64url(bad), privateKey: seed) == nil, "a changed byte \(index) must fail")
    }
    for count in [0, 1, 32, 47, 48, bytes.count - 1] {
        check(XauXatCallWake.openPush(XauXatCallWake.b64url(bytes.prefix(count)), privateKey: seed) == nil, "\(count) bytes must fail")
    }
    check(XauXatCallWake.openPush(box + "=", privateKey: seed) == nil && XauXatCallWake.openPush(box, privateKey: Data(count: 31)) == nil,
          "neither another spelling nor a malformed key opens it")

    let payload: [AnyHashable: Any] = ["aps": [String: Any](), "v": 1, "box": box]
    let ring = XauXatCallWakeRing(push: payload, privateKey: seed)
    check(ring != nil && ring == XauXatCallWakeRing(payload: vectorPayload(vectors)), "the push carries the ring")
    for (name, bad) in [("version", ["v": 2, "box": box]), ("box", ["v": 1]), ("type", ["v": 1, "box": 5]), ("open ring", vectorPayload(vectors))]
        as [(String, [AnyHashable: Any])] {
        check(XauXatCallWakeRing(push: bad, privateKey: seed) == nil, "a push with a wrong \(name) is refused")
    }

    let keys = stride(from: 0, to: 2048, by: 32).map { XauXatCallWake.data(b64url: vectors.ring_keys)!.dropFirst($0).prefix(32) }.map { Data($0) }
    check(XauXatCallWake.ringKeysField(keys.shuffled()) == vectors.ring_keys, "the keys are sent in ascending order")

    dispositionChecks(vectors, seed)
}

func dispositionChecks(_ vectors: Vectors, _ seed: Data) {
    let at = Date(timeIntervalSince1970: TimeInterval(vectors.ts))
    let payload: [AnyHashable: Any] = ["v": 1, "box": vectors.push.box]
    let call = UUID(uuidString: vectors.call)!
    let ringKey = XauXatCallWake.data(b64url: vectors.ring.key)!
    var state = XauXatCallWakeState()
    state.pushKey = seed
    _ = state.acceptPeerKey(chatId: "@1", ringKey: ringKey, now: at.addingTimeInterval(-7_200))
    func show(_ payload: [AnyHashable: Any], _ state: XauXatCallWakeState, allowed: Bool = true, late: TimeInterval = 0) -> XauXatCallWakeDisposition? {
        xauXatCallWakeDisposition(payload, state: state, allowed: allowed, now: at.addingTimeInterval(late))
    }
    let ring = XauXatCallWakeDisposition.ring(chatId: "@1", wire: call, expires: at.addingTimeInterval(90))
    check(show(payload, state) == ring, "a contact's ring is shown")
    check(show(payload, state, late: 60) == ring, "it lasts from when it was made")
    check(show(payload, state, late: -60) == .ring(chatId: "@1", wire: call, expires: at.addingTimeInterval(30)), "a clock behind does not extend it")
    check(show(payload, state, late: 90) == .expire && show(payload, state, late: 200) == .expire, "a late one is ended")
    check(show(payload, state, allowed: false) == .expire, "so is one that is not wanted")
    check(show(["v": 1, "box": "AA"], state) == .expire && show(["v": 9], state) == .expire, "so is one that cannot be read")
    check(show(["contactId": "@1", "callUUID": vectors.call], state) == nil, "the extension's push is not the service's")
    check(show(payload, XauXatCallWakeState()) == .expire, "nothing rings without the keys")
    var other = state
    other.removeContact(chatId: "@1")
    check(show(payload, other) == .expire, "a removed contact does not ring")
    other = state
    _ = other.acceptPeerKey(chatId: "@1", ringKey: peerA, now: at)
    check(show(payload, other) == ring, "a replaced key rings until the service has the new one")
    other.synced(revision: other.revision)
    check(show(payload, other) == .expire, "and no longer")
}

func keyChecks(_ vectors: Vectors) {
    let first = XauXatCallWake.newPrivateKey()
    let second = XauXatCallWake.newPrivateKey()
    check(first.count == 32, "private key must be the 32 byte raw form")
    check(first != second, "private keys must be fresh")
    check(XauXatCallWake.publicKey(privateKey: first)?.count == 32, "new private key must derive a public key")
    for count in [0, 31, 33, 64] {
        let bad = Data(repeating: 1, count: count)
        check(XauXatCallWake.publicKey(privateKey: bad) == nil, "\(count) byte private key has no public key")
        check(XauXatCallWake.sign(Data("x".utf8), privateKey: bad) == nil, "\(count) byte private key cannot sign")
        check(XauXatCallWakeRing.signed(privateKey: bad, call: UUID(), ts: vectors.ts) == nil, "\(count) byte private key cannot ring")
    }
}

func vectorPayload(_ vectors: Vectors) -> [AnyHashable: Any] {
    ["v": 1, "cap": vectors.ring.id, "call": vectors.call, "ts": vectors.ts, "sig": vectors.signatures.ring]
}

func ringChecks(_ vectors: Vectors) {
    check(XauXatCallWake.ringLifetime == 90, "ring lifetime")
    check(XauXatCallWake.ringSkew == 120, "ring skew")
    let regKey = XauXatCallWake.data(b64url: vectors.reg.key)!
    let ringKey = XauXatCallWake.data(b64url: vectors.ring.key)!
    let ringSeed = XauXatCallWake.data(b64url: vectors.ring.seed)!
    let at = Date(timeIntervalSince1970: TimeInterval(vectors.ts))

    guard let vectorRing = XauXatCallWakeRing(payload: vectorPayload(vectors)) else {
        check(false, "service payload must parse")
        return
    }
    check(vectorRing.cap == vectors.ring.id, "parsed cap")
    check(vectorRing.call == UUID(uuidString: vectors.call), "parsed call")
    check(vectorRing.ts == vectors.ts, "parsed ts")
    check(vectorRing.sig == XauXatCallWake.data(b64url: vectors.signatures.ring), "parsed sig")
    check(vectorRing.verify(ringKey: ringKey, now: at), "service-signed ring must verify")
    check(!vectorRing.verify(ringKey: regKey, now: at), "wrong key must fail")
    check(vectorRing.verify(ringKey: ringKey, now: at.addingTimeInterval(120)), "skew limit is inclusive")
    check(vectorRing.verify(ringKey: ringKey, now: at.addingTimeInterval(-120)), "future skew limit is inclusive")
    check(!vectorRing.verify(ringKey: ringKey, now: at.addingTimeInterval(121)), "late ring must fail")
    check(!vectorRing.verify(ringKey: ringKey, now: at.addingTimeInterval(-121)), "future ring must fail")
    for count in [0, 31, 33] {
        check(!vectorRing.verify(ringKey: Data(repeating: 2, count: count), now: at), "\(count) byte ring key must fail")
    }
    check(!vectorRing.verify(ringKey: Data(repeating: 0xff, count: 32), now: at), "invalid public key must fail")

    for (name, field, value) in [
        ("cap", "cap", vectors.reg.id as Any),
        ("call", "call", "0f8fad5b-d9cb-469f-a165-70867728950f" as Any),
        ("ts", "ts", (vectors.ts + 1) as Any),
    ] {
        var payload = vectorPayload(vectors)
        payload[field] = value
        let tampered = XauXatCallWakeRing(payload: payload)
        check(tampered != nil, "tampered \(name) still parses")
        check(tampered?.verify(ringKey: ringKey, now: at) == false, "tampered \(name) must not verify")
    }
    for ts in [Int64.min, Int64.max] {
        var payload = vectorPayload(vectors)
        payload["ts"] = ts
        check(XauXatCallWakeRing(payload: payload)?.verify(ringKey: ringKey, now: at) == false, "extreme ts \(ts) must fail without trapping")
    }

    guard let mine = XauXatCallWakeRing.signed(privateKey: ringSeed, call: UUID(uuidString: vectors.call)!, ts: vectors.ts) else {
        check(false, "signing a ring must succeed")
        return
    }
    check(mine.cap == vectors.ring.id, "own cap must derive from the key")
    check(mine.verify(ringKey: ringKey, now: at), "own signature must round-trip")

    let body = mine.body
    check(Set(body.keys) == ["cap", "call", "ts", "sig"], "body has exactly the ring request fields")
    check(body["cap"] as? String == vectors.ring.id, "body cap")
    check(body["call"] as? String == vectors.call, "call must be lowercase")
    check(body["ts"] as? Int64 == vectors.ts, "body ts must be an integer")
    check(body["sig"] as? String == XauXatCallWake.b64url(mine.sig), "body sig must be base64url")
    check(JSONSerialization.isValidJSONObject(body), "body must encode as JSON")

    // What the phone receives: the body plus the version, decoded from JSON.
    var push = body
    push["v"] = 1
    let json = try! JSONSerialization.data(withJSONObject: push)
    let received = try! JSONSerialization.jsonObject(with: json) as! [AnyHashable: Any]
    check(XauXatCallWakeRing(payload: received) == mine, "body must survive the JSON trip to the phone")
}

func payloadChecks(_ vectors: Vectors) {
    for (name, v, ts) in [
        ("Int", 1 as Any, Int(vectors.ts) as Any),
        ("Int64", Int64(1) as Any, vectors.ts as Any),
        ("NSNumber", NSNumber(value: 1) as Any, NSNumber(value: vectors.ts) as Any),
        ("integral NSNumber double", NSNumber(value: 1.0) as Any, NSNumber(value: Double(vectors.ts)) as Any),
    ] {
        var payload = vectorPayload(vectors)
        payload["v"] = v
        payload["ts"] = ts
        let ring = XauXatCallWakeRing(payload: payload)
        check(ring?.ts == vectors.ts, "\(name) numbers must be accepted")
    }

    func rejects(_ field: String, _ value: Any?, _ name: String) {
        var payload = vectorPayload(vectors)
        payload[field] = value
        check(XauXatCallWakeRing(payload: payload) == nil, name)
    }
    for field in ["v", "cap", "call", "ts", "sig"] {
        rejects(field, nil, "missing \(field)")
        rejects(field, NSNull(), "null \(field)")
    }
    rejects("v", 2, "unknown version")
    rejects("v", 0, "version zero")
    rejects("v", "1", "version as a string")
    rejects("v", true, "version as a boolean")
    rejects("v", NSNumber(value: true), "version as a boolean NSNumber")
    rejects("v", 1.5, "fractional version")
    rejects("ts", String(vectors.ts), "ts as a string")
    rejects("ts", true, "ts as a boolean")
    rejects("ts", false, "ts as false")
    rejects("ts", Double(vectors.ts) + 0.5, "fractional ts")
    rejects("ts", Double.nan, "ts that is not a number")
    rejects("ts", 1e30, "ts out of range")
    rejects("ts", UInt64.max, "ts above Int64")

    let cap = vectors.ring.id
    rejects("cap", 1, "numeric cap")
    rejects("cap", String(cap.dropLast()), "short cap")
    rejects("cap", cap + "A", "long cap")
    rejects("cap", XauXatCallWake.b64url(Data(repeating: 0, count: 15)), "15 byte cap")
    rejects("cap", XauXatCallWake.b64url(Data(repeating: 0, count: 17)), "17 byte cap")
    rejects("cap", cap + "==", "padded cap")
    rejects("cap", "+" + cap.dropFirst(), "cap outside the URL alphabet")
    rejects("cap", String(repeating: "A", count: 21) + "B", "non-canonical cap")

    let sig = vectors.signatures.ring
    rejects("sig", 1, "numeric sig")
    rejects("sig", String(sig.dropLast()), "short sig")
    rejects("sig", sig + "A", "long sig")
    rejects("sig", XauXatCallWake.b64url(Data(repeating: 0, count: 63)), "63 byte sig")
    rejects("sig", XauXatCallWake.b64url(Data(repeating: 0, count: 65)), "65 byte sig")
    rejects("sig", sig + "==", "padded sig")
    rejects("sig", "/" + sig.dropFirst(), "sig outside the URL alphabet")
    rejects("sig", String(repeating: "A", count: 85) + "B", "non-canonical sig")

    rejects("call", "nope", "bad uuid")
    rejects("call", vectors.call.uppercased(), "uppercase uuid")
    rejects("call", vectors.call.replacingOccurrences(of: "-", with: ""), "uuid without hyphens")
    rejects("call", vectors.call + "\n", "uuid with a newline")
    rejects("call", "{\(vectors.call)}", "braced uuid")
    rejects("call", UUID(uuidString: vectors.call)!, "uuid that is not a string")

    check(XauXatCallWakeRing(payload: ["contactId": "@1", "callUUID": vectors.call]) == nil, "NSE payload is not a wake ring")
    check(XauXatCallWakeRing(payload: [:]) == nil, "empty payload")
}

func stateChecks() throws {
    try planStateChecks()
    peerKeyChecks()
    peerKeyIntervalChecks()
    removalChecks()
    decoyChecks()
    rotationChecks()
    ringPolicyChecks()
    keyCreationChecks()
    registrationOutcomeChecks()
    try decodingChecks()
}

private let t0 = Date(timeIntervalSince1970: 1_700_000_000)
private let peerA = XauXatCallWake.publicKey(privateKey: XauXatCallWake.newPrivateKey())!
private let peerB = XauXatCallWake.publicKey(privateKey: XauXatCallWake.newPrivateKey())!
private let capA = XauXatCallWake.id(publicKey: peerA)
private let capB = XauXatCallWake.id(publicKey: peerB)

func planStateChecks() throws {
    var s = XauXatCallWakeState()
    let k1 = s.outgoingKey(chatId: "@1")
    check(s.outgoingKey(chatId: "@1") == k1, "outgoing key must be stable")
    check(s.shouldAnnounce(chatId: "@1", now: t0), "new key must be announced")
    s.outgoing["@1"]!.announcedAt = t0
    check(!s.shouldAnnounce(chatId: "@1", now: t0.addingTimeInterval(90_000)), "announced key stays quiet")
    s.outgoing["@1"]!.unknownAt = t0.addingTimeInterval(60)
    check(!s.shouldAnnounce(chatId: "@1", now: t0.addingTimeInterval(3_600)), "re-announce waits 24 hours")
    check(s.shouldAnnounce(chatId: "@1", now: t0.addingTimeInterval(86_401)), "re-announce after 24 hours")
    check(!s.shouldAnnounce(chatId: "@1", now: t0.addingTimeInterval(86_400)), "24 hours exactly is not yet enough")
    s.outgoing["@1"]!.announcedAt = t0.addingTimeInterval(120)
    check(!s.shouldAnnounce(chatId: "@1", now: t0.addingTimeInterval(200_000)), "an announcement after the failure stays quiet")
    check(s.shouldAnnounce(chatId: "@9", now: t0), "a contact without a key has not been announced to")

    check(s.acceptPeerKey(chatId: "@2", ringKey: peerA, now: t0), "first peer key is a change")
    check(!s.acceptPeerKey(chatId: "@2", ringKey: peerA, now: t0), "same key is not a change")
    check(s.incoming == [capA: XauXatCallWakeState.Incoming(chatId: "@2", ringKey: peerA, acceptedAt: t0)] && s.needsSync,
          "the peer key is stored under its cap and has to be sent")
    s.synced(revision: s.revision)
    check(!s.needsSync, "a confirmed set is not sent again")

    s.registered(token: "aa", environment: "sandbox", at: t0, created: true, afterUnknownOutcome: false)
    check(s.needsSync, "a created registration holds no keys")
    check(s.registration == XauXatCallWakeState.Registration(token: "aa", environment: "sandbox", at: t0), "the registration is kept")
    s.synced(revision: s.revision)
    s.registered(token: "aa", environment: "sandbox", at: t0.addingTimeInterval(60), created: false, afterUnknownOutcome: false)
    check(!s.needsSync && s.registration?.at == t0.addingTimeInterval(60), "a refresh keeps the keys")
    s.registrationLost()
    check(s.registration == nil && s.needsSync, "a lost registration holds none")
    check(try JSONDecoder().decode(XauXatCallWakeState.self, from: JSONEncoder().encode(s)) == s, "state must round-trip")
}

func peerKeyChecks() {
    var s = XauXatCallWakeState()
    for count in [0, 31, 33] {
        check(!s.acceptPeerKey(chatId: "@1", ringKey: Data(repeating: 1, count: count)), "a \(count) byte key is refused")
    }
    check(s == XauXatCallWakeState(), "a refused key changes nothing")

    // Each change comes two hours after the one before.
    func later(_ change: Int) -> Date { t0.addingTimeInterval(Double(change) * 7_200) }
    check(s.acceptPeerKey(chatId: "@1", ringKey: peerA, now: later(0)), "first contact's key")
    check(s.acceptPeerKey(chatId: "@2", ringKey: peerA, now: later(1)), "another contact takes the cap over")
    check(s.incoming == [capA: XauXatCallWakeState.Incoming(chatId: "@2", ringKey: peerA, acceptedAt: later(1))] && s.replaced.isEmpty,
          "the cap belongs to the new contact only")

    check(s.acceptPeerKey(chatId: "@2", ringKey: peerB, now: later(2)), "a contact replaces its key")
    check(Array(s.incoming.keys) == [capB] && s.peer(cap: capA)?.chatId == "@2", "the old key rings until the service has the new one")
    let peerC = XauXatCallWake.publicKey(privateKey: XauXatCallWake.newPrivateKey())!
    check(s.acceptPeerKey(chatId: "@2", ringKey: peerC, now: later(3)), "and once more")
    check(Array(s.replaced.keys) == [capA], "only the key the service can have is kept")
    var back = s
    check(back.acceptPeerKey(chatId: "@2", ringKey: peerA, now: later(4)) && Array(back.incoming.keys) == [capA] && back.replaced[capA] == nil,
          "a contact can return to an old key")
    let sent = s.revision
    check(s.acceptPeerKey(chatId: "@3", ringKey: peerB, now: later(4)), "another contact during a request")
    s.synced(revision: sent)
    check(s.needsSync && s.peer(cap: capA) != nil, "an outdated answer confirms nothing")
    s.synced(revision: s.revision)
    check(s.replaced.isEmpty && s.peer(cap: capA) == nil && s.incoming.count == 2, "then the old key is gone")
}

func peerKeyIntervalChecks() {
    let hour: TimeInterval = 3_600
    var s = XauXatCallWakeState()
    _ = s.acceptPeerKey(chatId: "@1", ringKey: peerA, now: t0)
    s.synced(revision: s.revision)
    let first = s
    for (name, key) in [("the same", peerA), ("another", peerB)] {
        for elapsed in [0, 1, hour - 1, hour] {
            check(!s.acceptPeerKey(chatId: "@1", ringKey: key, now: t0.addingTimeInterval(elapsed)) && s == first,
                  "\(name) key is refused \(Int(elapsed)) seconds after the last one")
        }
    }
    check(s.acceptPeerKey(chatId: "@2", ringKey: peerB, now: t0), "the interval is per contact")

    s = first
    let next = t0.addingTimeInterval(hour + 1)
    check(s.acceptPeerKey(chatId: "@1", ringKey: peerA, now: next), "the same key after an hour is a change")
    check(s.incoming == [capA: XauXatCallWakeState.Incoming(chatId: "@1", ringKey: peerA, acceptedAt: next)] && s.replaced.isEmpty && s.needsSync,
          "the same key is only sent to the service again")
    check(!s.acceptPeerKey(chatId: "@1", ringKey: peerA, now: next.addingTimeInterval(hour)), "the same key starts a new hour")

    s = first
    check(s.acceptPeerKey(chatId: "@1", ringKey: peerB, now: t0.addingTimeInterval(-60)), "a clock set back does not lock a contact out")

    // Contacts passing one key around would otherwise free each other's hour.
    s = first
    check(!s.acceptPeerKey(chatId: "@2", ringKey: peerA, now: t0.addingTimeInterval(hour)) && s == first,
          "another contact cannot take over a key accepted within the hour")

    // A key stored before the time was kept.
    s = first
    s.incoming[capA]!.acceptedAt = nil
    check(s.acceptPeerKey(chatId: "@1", ringKey: peerA, now: t0) && s.incoming[capA]?.acceptedAt == t0, "a key of unknown age is not limited")
}

func removalChecks() {
    var s = XauXatCallWakeState()
    _ = s.outgoingKey(chatId: "@1")
    _ = s.outgoingKey(chatId: "@2")
    _ = s.acceptPeerKey(chatId: "@1", ringKey: peerA, now: t0)
    _ = s.acceptPeerKey(chatId: "@2", ringKey: peerB, now: t0)
    s.synced(revision: s.revision)
    let before = s
    s.removeContact(chatId: "@3")
    check(s == before, "removing an unknown contact changes nothing")
    _ = s.acceptPeerKey(chatId: "@1", ringKey: XauXatCallWake.publicKey(privateKey: XauXatCallWake.newPrivateKey())!, now: t0.addingTimeInterval(7_200))
    s.synced(revision: s.revision)
    s.removeContact(chatId: "@1")
    check(s.outgoing["@1"] == nil && s.outgoing["@2"] != nil, "only the contact's outgoing key is deleted")
    check(Array(s.incoming.keys) == [capB] && s.replaced.isEmpty && s.needsSync, "only the contact's keys are revoked")
}

func newPeer() -> Data { XauXatCallWake.publicKey(privateKey: XauXatCallWake.newPrivateKey())! }

func decoyChecks() {
    var s = XauXatCallWakeState()
    var set = s.ringKeysToSend()
    check(set.count == 64 && Set(set).count == 64, "no contacts look like a few")
    check(set.allSatisfy { $0.count == 32 && (try? Curve25519.Signing.PublicKey(rawRepresentation: $0)) != nil }, "decoys are real keys")
    check(s.ringKeysToSend() == set, "an attempt that is repeated sends the same set")

    // Whatever changes among the contacts, the service sees keys come and go.
    for (name, change) in [
        ("a new contact", { _ = $0.acceptPeerKey(chatId: "@1", ringKey: peerA, now: t0) }),
        ("a replaced key", { _ = $0.acceptPeerKey(chatId: "@1", ringKey: peerB, now: t0.addingTimeInterval(7_200)) }),
        ("a repeated key", { _ = $0.acceptPeerKey(chatId: "@1", ringKey: peerB, now: t0.addingTimeInterval(14_400)) }),
        ("a removed contact", { $0.removeContact(chatId: "@1") }),
    ] as [(String, (inout XauXatCallWakeState) -> Void)] {
        change(&s)
        let next = s.ringKeysToSend()
        check(next.count == 64 && (7...17).contains(Set(set).subtracting(next).count), "\(name) is hidden among decoys")
        check(s.incoming.values.allSatisfy { next.contains($0.ringKey) }, "\(name): every contact is included")
        set = next
    }
    check(!set.contains(peerA) && !set.contains(peerB), "removed keys are not sent")

    var last = 0
    for (contacts, size) in [(48, 64), (49, 128), (112, 128), (113, 256), (240, 256), (241, 512), (512, 512), (514, 512)] {
        for number in last..<contacts { _ = s.acceptPeerKey(chatId: "@\(number)", ringKey: newPeer(), now: t0.addingTimeInterval(Double(number))) }
        last = contacts
        set = s.ringKeysToSend()
        check(set.count == size && Set(set).count == size, "\(contacts) contacts are sent as \(size) keys")
        check(s.incoming.values.filter { set.contains($0.ringKey) }.count == min(contacts, 512), "\(contacts) contacts are included")
    }
    check(!s.incoming.values.contains { ["@0", "@1"].contains($0.chatId) && set.contains($0.ringKey) }, "beyond the limit the oldest are left out")
}

func rotationChecks() {
    var s = XauXatCallWakeState()
    check(s.ringKeys(chatId: "@1").isEmpty, "no key, no ring")
    let first = s.outgoingKey(chatId: "@1")
    check(s.ringKeys(chatId: "@1").isEmpty, "a key the contact does not have cannot ring")
    s.outgoing["@1"]!.announcedAt = t0
    let day: TimeInterval = 86_400
    check(s.ringKeys(chatId: "@1") == [first] && !s.shouldRotate(chatId: "@1", now: t0.addingTimeInterval(9 * day)), "an unused key stays")
    s.rang(chatId: "@1", privateKey: newPeer(), now: t0)
    check(s.outgoing["@1"]!.usedAt == nil, "another key's ring does not count")
    s.rang(chatId: "@1", privateKey: first, now: t0.addingTimeInterval(5))
    check(!s.shouldRotate(chatId: "@1", now: t0.addingTimeInterval(day)) && s.shouldRotate(chatId: "@1", now: t0.addingTimeInterval(day + 1)),
          "a used key is replaced after a day")
    s.rotate(chatId: "@1")
    let second = s.outgoing["@1"]!.privateKey
    check(second != first && s.shouldAnnounce(chatId: "@1", now: t0) && !s.shouldRotate(chatId: "@1", now: t0.addingTimeInterval(9 * day)),
          "the new key has to be announced")
    check(s.ringKeys(chatId: "@1") == [first], "until then the old one rings")
    s.outgoing["@1"]!.announcedAt = t0.addingTimeInterval(2 * day)
    check(s.ringKeys(chatId: "@1") == [second, first], "then the new one is tried first")
    s.rang(chatId: "@1", privateKey: first, now: t0.addingTimeInterval(2 * day))
    check(s.ringKeys(chatId: "@1") == [second, first] && s.outgoing["@1"]!.usedAt == nil, "the old one stays while it is needed")
    s.rang(chatId: "@1", privateKey: second, now: t0.addingTimeInterval(3 * day))
    check(s.ringKeys(chatId: "@1") == [second], "the old one is dropped once the new one rang")
}

func ringPolicyChecks() {
    for (answer, first, second) in [
        (.success(202), .rang, .rang),
        (.failure(.status(404, "unknown_cap")), .unknownKey, .unknownKey),
        (.failure(.transport), .retry(after: 2), .failed),
        (.failure(.torUnavailable), .retry(after: 2), .failed),
        (.failure(.status(503, "in_progress")), .retry(after: 2), .failed),
        (.failure(.status(503, "full")), .failed, .failed),
        (.failure(.status(404, nil)), .failed, .failed),
        (.failure(.status(429, "rate_limited")), .failed, .failed),
        (.failure(.notConfigured), .failed, .failed),
    ] as [(Result<Int, XauXatCallWakeFailure>, XauXatCallWakeRingOutcome, XauXatCallWakeRingOutcome)] {
        check(xauXatCallWakeRingOutcome(answer, attempt: 0) == first, "\(answer): first attempt")
        check(xauXatCallWakeRingOutcome(answer, attempt: 1) == second, "\(answer): second attempt")
    }
}

func keyCreationChecks() {
    var s = XauXatCallWakeState()
    let registration = s.ensureRegistrationKey()
    check(registration.count == 32 && XauXatCallWake.publicKey(privateKey: registration) != nil, "registration key is a private key")
    check(s.ensureRegistrationKey() == registration && s.registrationKey == registration, "registration key is stable")
    let first = s.outgoingKey(chatId: "@1")
    check(first.count == 32 && XauXatCallWake.publicKey(privateKey: first) != nil, "outgoing key is a private key")
    check(s.outgoingKey(chatId: "@2") != first && first != registration, "every key is its own")
}

func registrationOutcomeChecks() {
    var start = XauXatCallWakeState()
    _ = start.acceptPeerKey(chatId: "@1", ringKey: peerA)
    start.synced(revision: start.revision)
    let first = start.beginRegistration()
    check(start.registrationKey == first.privateKey && start.pushKey == first.pushKey && start.registrationOutcomeUnknown,
          "a register attempt is marked with its keys")
    check(first.pushKey != first.privateKey && XauXatCallWake.pushPublicKey(privateKey: first.pushKey)?.count == 32, "the push key is its own")
    check(!first.afterUnknownOutcome, "the first attempt follows no unknown outcome")
    var repeated = start
    let second = repeated.beginRegistration()
    check(second.privateKey == first.privateKey && second.pushKey == first.pushKey && second.afterUnknownOutcome,
          "the next attempt knows the last outcome is unknown")
    check(repeated == start, "a repeated attempt changes nothing")
    for (created, unknown, needsSync) in [(false, false, false), (false, true, true), (true, false, true), (true, true, true)] {
        var s = start
        s.registered(token: "aa", environment: "production", at: t0, created: created, afterUnknownOutcome: unknown)
        let name = "created \(created), after an unknown outcome \(unknown)"
        check(s.needsSync == needsSync, "keys: " + name)
        check(!s.registrationOutcomeUnknown && s.registration?.token == "aa", "the outcome is known: " + name)
    }
}

func decodingChecks() throws {
    func decode(_ json: String) throws -> XauXatCallWakeState {
        try JSONDecoder().decode(XauXatCallWakeState.self, from: Data(json.utf8))
    }
    check(try decode("{}") == XauXatCallWakeState(), "missing keys decode as empty")
    let partial = try decode(#"{"registrationKey":"AAAA"}"#)
    check(partial.registrationKey == Data(count: 3) && partial.pushKey == nil && partial.incoming.isEmpty && partial.needsSync, "present keys are kept")

    let key = peerA.base64EncodedString()
    let undated = try decode(#"{"incoming":{"cap":{"chatId":"@1","ringKey":"\#(key)"}}}"#)
    check(undated.incoming == ["cap": XauXatCallWakeState.Incoming(chatId: "@1", ringKey: peerA, acceptedAt: nil)],
          "a peer key without its time still loads")

    var full = XauXatCallWakeState()
    _ = full.beginRegistration()
    _ = full.outgoingKey(chatId: "@1")
    full.rotate(chatId: "@1")
    full.outgoing["@1"]!.announcedAt = t0
    full.outgoing["@1"]!.unknownAt = t0.addingTimeInterval(1)
    full.outgoing["@1"]!.usedAt = t0.addingTimeInterval(2)
    _ = full.acceptPeerKey(chatId: "@1", ringKey: peerA, now: t0)
    _ = full.acceptPeerKey(chatId: "@1", ringKey: peerB, now: t0.addingTimeInterval(7_200))
    _ = full.ringKeysToSend()
    full.registered(token: "aa", environment: "production", at: t0, created: false, afterUnknownOutcome: false)
    full.syncedRevision = 1
    _ = full.beginRegistration()
    check(try JSONDecoder().decode(XauXatCallWakeState.self, from: JSONEncoder().encode(full)) == full, "a full state must round-trip")
}

func storePeerKeyChecks() {
    let good = XauXatCallWake.b64url(peerA)
    check(xauXatCallWakeStorePeerKey(chatId: "@7", ringKey: good, callsAllowed: true), "valid key is stored")
    check(!xauXatCallWakeStorePeerKey(chatId: "@7", ringKey: good, callsAllowed: true), "same key is not stored twice")
    check(!xauXatCallWakeStorePeerKey(chatId: "@8", ringKey: good, callsAllowed: false), "contact without call permission is ignored")
    check(!xauXatCallWakeStorePeerKey(chatId: "@9", ringKey: "short", callsAllowed: true), "malformed key is ignored")
    check(xauXatCallWakeIncoming(cap: XauXatCallWake.id(publicKey: peerA))?.chatId == "@7", "cap resolves to the contact")

    let stored = xauXatCallWakeState()
    for bad in ["", good + "=", good + "A", String(good.dropLast()), "+" + good.dropFirst(), XauXatCallWake.b64url(Data(count: 31)),
                XauXatCallWake.b64url(Data(count: 33)), String(repeating: "A", count: 42) + "B"] {
        check(!xauXatCallWakeStorePeerKey(chatId: "@9", ringKey: bad, callsAllowed: true), "key must be 32 bytes of canonical base64url")
    }
    check(!xauXatCallWakeStorePeerKey(chatId: "@7", ringKey: XauXatCallWake.b64url(peerB), callsAllowed: true), "a second key at once is refused")
    check(xauXatCallWakeState() == stored, "refused keys change nothing")
    check(xauXatCallWakeStorePeerKey(chatId: "@7", ringKey: good, callsAllowed: true, now: Date().addingTimeInterval(3_700)),
          "the time is passed on")
    xauXatRemoveCallWakeState(.primary)
}

func httpChecks() {
    onionChecks()
    requestChecks()
    responseChecks()
}

func onionChecks() {
    let onion = String(repeating: "a", count: 56) + ".onion"
    check(xauXatCallWakeOnion(onion) == onion, "valid onion")
    let alphabet = "abcdefghijklmnopqrstuvwxyz234567" + String(repeating: "2", count: 24) + ".onion"
    check(xauXatCallWakeOnion(alphabet) == alphabet, "every base32 character is accepted")
    let short = String(repeating: "a", count: 55)
    let invalid: [Any?] = [
        nil, "", "$(XAUXAT_CALL_WAKE_ONION)", "example.com", short + ".onion", onion.uppercased(), onion + ":80",
        "a" + onion, short + "1.onion", short + "8.onion", short + "\u{e9}.onion", String(repeating: "a", count: 62),
        onion + "\n", " " + onion, "http://" + onion, 62, Data(onion.utf8), [onion],
    ]
    for bad in invalid {
        check(xauXatCallWakeOnion(bad) == nil, "invalid onion must disable the feature")
    }
}

func requestChecks() {
    let onion = String(repeating: "a", count: 56) + ".onion"
    let request = String(decoding: XauXatCallWakeHTTP.request(host: onion, path: "/v1/ring", json: Data("{}".utf8)), as: UTF8.self)
    check(request == "POST /v1/ring HTTP/1.1\r\nHost: \(onion)\r\nContent-Type: application/json\r\nContent-Length: 2\r\nConnection: close\r\n\r\n{}", "request framing")
    let accented = Data("{\"a\":\"\u{e9}\"}".utf8)
    let framed = XauXatCallWakeHTTP.request(host: onion, path: "/v1/ring", json: accented)
    check(framed.range(of: Data("Content-Length: 10\r\n".utf8)) != nil && framed.suffix(10) == accented, "length counts bytes, not characters")
}

func responseChecks() {
    func parse(_ text: String) -> (status: Int, error: String?)? { XauXatCallWakeHTTP.response(Data(text.utf8)) }
    func code(_ body: String) -> String? { parse("HTTP/1.1 400 Bad Request\r\n\r\n" + body)?.error }

    check(parse("HTTP/1.1 204 No Content\r\n\r\n")?.status == 204, "empty success")
    let unknown = parse("HTTP/1.1 404 Not Found\r\nContent-Type: application/json\r\n\r\n{\"error\":\"unknown_cap\"}")
    check(unknown?.status == 404 && unknown?.error == "unknown_cap", "error code is parsed")
    check(parse("HTTP/1.0 201 Created\r\n\r\n")?.status == 201, "HTTP/1.0 is accepted")
    check(parse("HTTP/1.1 202\r\n\r\n")?.status == 202, "the reason phrase is optional")

    let malformed = [
        "", "garbage", "HTTP/1.1 20", "HTTP/1.1 204", "HTTP/1.1 204 No Content", "HTTP/1.1 204 No Content\r\n",
        "HTTP/1.1 204 No Content\r\nA: b\r\n", "HTTP/1.1 204 No Content\n\n", "HTTP/1.1 99 Low\r\n\r\n",
        "HTTP/1.1 1000 High\r\n\r\n", "HTTP/1.1 2x4 No\r\n\r\n", "HTTP/1.1 -20 No\r\n\r\n", "HTTP/1.1 204\tNo\r\n\r\n",
        "HTTP/1.1  204 No\r\n\r\n", "HTTP/2 204 No Content\r\n\r\n", "http/1.1 204 No Content\r\n\r\n",
        " HTTP/1.1 204 No Content\r\n\r\n",
    ]
    for text in malformed {
        check(parse(text) == nil, "malformed response must be refused: \(text.debugDescription)")
    }

    check(code("{\"error\":\"\(String(repeating: "a", count: 64))\"}")?.count == 64, "longest error code")
    let ignored = [
        "", "not json", "{", "[\"error\"]", "[{\"error\":\"stale\"}]", "\"stale\"", "null", "{\"error\":7}", "{\"error\":null}",
        "{\"error\":{\"error\":\"stale\"}}", "{\"other\":\"stale\"}", "{\"error\":\"Stale\"}", "{\"error\":\"bad code\"}",
        "{\"error\":\"st\u{e4}le\"}", "{\"error\":\"\(String(repeating: "a", count: 65))\"}", String(repeating: "[", count: 4000),
    ]
    for body in ignored {
        let response = parse("HTTP/1.1 400 Bad Request\r\n\r\n" + body)
        check(response?.status == 400 && response?.error == nil, "unusable error body keeps the status only")
    }

    let junk = Data([0xff, 0xfe, 0x00, 0xc3])
    let head = Data("HTTP/1.1 502 ".utf8) + junk + Data("\r\nX: ".utf8) + junk + Data("\r\n\r\n".utf8)
    let binary = XauXatCallWakeHTTP.response(head + junk)
    check(binary?.status == 502 && binary?.error == nil, "bytes that are not UTF-8 do not break parsing")
    check(XauXatCallWakeHTTP.response(head + Data("{\"error\":\"push_failed\"}".utf8))?.error == "push_failed", "undecodable headers do not hide the body")
    check(XauXatCallWakeHTTP.response(junk) == nil && XauXatCallWakeHTTP.response(Data("HTTP/1.1 ".utf8) + junk) == nil, "binary data is not a response")

    let whole = Data("HTTP/1.1 404 Not Found\r\nA: b\r\n\r\n{\"error\":\"unknown_cap\"}".utf8)
    let sliced = (Data(repeating: 0x20, count: 5) + whole).dropFirst(5)
    check(XauXatCallWakeHTTP.response(sliced)?.error == "unknown_cap", "a data slice parses like a copy")
    let headLength = whole.count - 23
    for count in 0..<whole.count {
        let response = XauXatCallWakeHTTP.response(whole.prefix(count))
        check(count < headLength ? response == nil : response?.status == 404 && response?.error == nil, "truncated at \(count) bytes")
    }
}

func intentChecks() {
    let t0 = Date(timeIntervalSince1970: 1_800_000_000)
    let reg = XauXatCallWakeState.Registration(token: "aa", environment: "production", at: t0)
    func intent(configured: Bool = true, primary: Bool = true, instant: Bool = true, callKit: Bool = true, allowed: Bool = true,
                token: String? = "aa", env: String = "production",
                reg: XauXatCallWakeState.Registration? = nil, confirmed: Bool = true, now: Date = t0) -> XauXatCallWakeIntent {
        xauXatCallWakeIntent(configured: configured, primaryScope: primary, instant: instant, callKit: callKit, allowed: allowed,
                             token: token, environment: env, registration: reg, confirmed: confirmed, now: now)
    }
    check(intent() == .register, "first registration")
    check(intent(reg: reg, confirmed: false) == .register, "every launch confirms the registration once")
    check(intent(reg: reg) == .none, "confirmed registration is kept")
    check(intent(reg: reg, now: t0.addingTimeInterval(7 * 86_400)) == .none, "a registration exactly 7 days old is kept")
    check(intent(reg: reg, now: t0.addingTimeInterval(7 * 86_400 + 1)) == .register, "refresh after 7 days")
    check(intent(token: "bb", reg: reg) == .register, "token change")
    check(intent(env: "sandbox", reg: reg) == .register, "environment change")
    check(intent(instant: false, reg: reg, confirmed: false) == .forget, "notifications off or periodic")
    check(intent(callKit: false, reg: reg, confirmed: false) == .forget, "CallKit off")
    check(intent(allowed: false, reg: reg, confirmed: false) == .forget && intent(allowed: false) == .none, "turned off by the user")
    check(intent(primary: false, confirmed: false) == .forget, "decoy profile forgets the shared token")
    check(intent(instant: false, confirmed: false) == .forget, "a reinstalled app clears what the service may still hold")
    check(intent(instant: false) == .none && intent(primary: false) == .none, "forget once per launch and profile")
    check(intent(configured: false, confirmed: false) == .none && intent(configured: false, reg: reg) == .none, "unconfigured build does nothing")
    check(intent(token: nil, confirmed: false) == .none, "no token yet")
    check(intent(token: "", confirmed: false) == .none && intent(instant: false, token: "", confirmed: false) == .none,
          "an empty token is no token")
}

guard CommandLine.arguments.count == 2 else { fatalError("usage: call-wake-tests <vectors.json>") }
let vectors = try JSONDecoder().decode(Vectors.self, from: Data(contentsOf: URL(fileURLWithPath: CommandLine.arguments[1])))
protocolChecks(vectors)
try stateChecks()
storageChecks()
storePeerKeyChecks()
httpChecks()
intentChecks()
managerChecks()
print("Call wake checks: \(checks), failures: \(failures)")
exit(failures == 0 ? 0 : 1)
