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
        let cap_add: String
        let cap_remove: String
        let ring: String
    }
    let reg: Key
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

    let register = XauXatCallWake.registerMessage(reg: vectors.reg.id, token: vectors.token, env: vectors.env, ts: vectors.ts)
    let capAdd = XauXatCallWake.capAddMessage(reg: vectors.reg.id, cap: vectors.ring.id, ringKey: vectors.ring.key, ts: vectors.ts)
    let capRemove = XauXatCallWake.capRemoveMessage(reg: vectors.reg.id, cap: vectors.ring.id, ts: vectors.ts)
    let ring = XauXatCallWake.ringMessage(cap: vectors.ring.id, call: vectors.call, ts: vectors.ts)
    for (name, message, expected, signature, seed, key) in [
        ("register", register, vectors.messages.register, vectors.signatures.register, regSeed, regKey),
        ("cap_add", capAdd, vectors.messages.cap_add, vectors.signatures.cap_add, regSeed, regKey),
        ("cap_remove", capRemove, vectors.messages.cap_remove, vectors.signatures.cap_remove, regSeed, regKey),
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

guard CommandLine.arguments.count == 2 else { fatalError("usage: call-wake-tests <vectors.json>") }
let vectors = try JSONDecoder().decode(Vectors.self, from: Data(contentsOf: URL(fileURLWithPath: CommandLine.arguments[1])))
protocolChecks(vectors)
print("Call wake checks: \(checks), failures: \(failures)")
exit(failures == 0 ? 0 : 1)
