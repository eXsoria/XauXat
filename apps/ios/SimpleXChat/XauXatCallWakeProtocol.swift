//
//  XauXatCallWakeProtocol.swift
//  SimpleXChat
//
//  The xauxat-call-wake/v1 wire format: identifiers, signed messages and the
//  VoIP push payload. It mirrors server/call-wake/internal/wire; the vectors in
//  server/call-wake/testdata keep both sides in agreement.
//

import CryptoKit
import Foundation

public enum XauXatCallWake {
    /// How long a call shown by a ring lasts, counted from its timestamp.
    public static let ringLifetime: TimeInterval = 90
    /// Largest accepted difference between a ring's timestamp and the local clock.
    public static let ringSkew: TimeInterval = 120

    static let idSize = 16
    static let signatureSize = 64
    static let keySize = 32
    /// How many keys a registration may hold. The service learns only which of
    /// these it is, since keys that belong to nobody fill the rest.
    static let ringKeyCounts = [64, 128, 256, 512]

    /// Unpadded base64url.
    public static func b64url(_ data: Data) -> String {
        data.base64EncodedString()
            .replacingOccurrences(of: "+", with: "-")
            .replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: "=", with: "")
    }

    /// Decodes unpadded base64url. Only the spelling that `b64url` produces is
    /// accepted, so padding, other characters, impossible lengths and non-zero
    /// trailing bits all give nil.
    public static func data(b64url: String) -> Data? {
        let base64 = b64url
            .replacingOccurrences(of: "-", with: "+")
            .replacingOccurrences(of: "_", with: "/")
        let padding = String(repeating: "=", count: (4 - base64.utf8.count % 4) % 4)
        guard let data = Data(base64Encoded: base64 + padding),
              // Comparing bytes of the canonical form rejects every other spelling.
              self.b64url(data).utf8.elementsEqual(b64url.utf8)
        else { return nil }
        return data
    }

    /// Identifier of a public key: the first 16 bytes of its SHA-256 digest.
    public static func id(publicKey: Data) -> String {
        b64url(Data(SHA256.hash(data: publicKey).prefix(idSize)))
    }

    public static func publicKey(privateKey: Data) -> Data? {
        signingKey(privateKey)?.publicKey.rawRepresentation
    }

    public static func newPrivateKey() -> Data {
        Curve25519.Signing.PrivateKey().rawRepresentation
    }

    public static func sign(_ message: Data, privateKey: Data) -> Data? {
        try? signingKey(privateKey)?.signature(for: message)
    }

    /// A new X25519 private key for `openPush`.
    public static func newPushKey() -> Data {
        Curve25519.KeyAgreement.PrivateKey().rawRepresentation
    }

    public static func pushPublicKey(privateKey: Data) -> Data? {
        (try? Curve25519.KeyAgreement.PrivateKey(rawRepresentation: privateKey))?.publicKey.rawRepresentation
    }

    public static func registerMessage(reg: String, token: String, env: String, pushKey: String, ts: Int64) -> Data {
        message("register", ts, reg, token, env, pushKey)
    }

    /// The `ring_keys` field: every key in ascending order, encoded as one value.
    public static func ringKeysField(_ keys: [Data]) -> String {
        b64url(keys.sorted { $0.lexicographicallyPrecedes($1) }.reduce(into: Data()) { $0.append($1) })
    }

    /// `ringKeys` is the field as sent, of which only the digest is signed.
    public static func capsMessage(reg: String, ringKeys: String, ts: Int64) -> Data {
        message("caps", ts, reg, b64url(Data(SHA256.hash(data: Data(ringKeys.utf8)))))
    }

    /// Opens what the service sealed for this device, so that Apple cannot read it:
    /// an ephemeral X25519 public key followed by an AES-256-GCM box.
    static func openPush(_ box: String, privateKey: Data) -> Data? {
        guard let bytes = data(b64url: box), bytes.count > keySize + 16,
              let key = try? Curve25519.KeyAgreement.PrivateKey(rawRepresentation: privateKey),
              let sender = try? Curve25519.KeyAgreement.PublicKey(rawRepresentation: bytes.prefix(keySize)),
              let secret = try? key.sharedSecretFromKeyAgreement(with: sender)
        else { return nil }
        let info = Data("xauxat-call-wake/v1/push\n".utf8) + sender.rawRepresentation + key.publicKey.rawRepresentation
        let derived = secret.hkdfDerivedSymmetricKey(using: SHA256.self, salt: Data(), sharedInfo: info, outputByteCount: 44)
            .withUnsafeBytes { Data($0) }
        let sealed = bytes.dropFirst(keySize)
        guard let nonce = try? AES.GCM.Nonce(data: derived.suffix(12)),
              let gcm = try? AES.GCM.SealedBox(nonce: nonce, ciphertext: sealed.dropLast(16), tag: sealed.suffix(16))
        else { return nil }
        return try? AES.GCM.open(gcm, using: SymmetricKey(data: derived.prefix(32)))
    }

    public static func ringMessage(cap: String, call: String, ts: Int64) -> Data {
        message("ring", ts, cap, call)
    }

    private static func signingKey(_ privateKey: Data) -> Curve25519.Signing.PrivateKey? {
        try? Curve25519.Signing.PrivateKey(rawRepresentation: privateKey)
    }

    /// The operation, its fields and the timestamp, joined by newlines without a
    /// trailing one.
    private static func message(_ operation: String, _ ts: Int64, _ fields: String...) -> Data {
        let parts = ["xauxat-call-wake/v1/" + operation] + fields + [String(ts)]
        return Data(parts.joined(separator: "\n").utf8)
    }
}

/// A signed request to ring a device, as sent to the service and as delivered to
/// the callee in the VoIP push.
public struct XauXatCallWakeRing: Equatable {
    public let cap: String
    public let call: UUID
    public let ts: Int64
    public let sig: Data

    private init(cap: String, call: UUID, ts: Int64, sig: Data) {
        self.cap = cap
        self.call = call
        self.ts = ts
        self.sig = sig
    }

    /// Opens a VoIP push payload with this device's private push key. It does not
    /// check the ring's signature: call `verify`.
    public init?(push payload: [AnyHashable: Any], privateKey: Data) {
        guard Self.integer(payload["v"]) == 1,
              let box = payload["box"] as? String,
              let opened = XauXatCallWake.openPush(box, privateKey: privateKey),
              let ring = (try? JSONSerialization.jsonObject(with: opened)) as? [String: Any]
        else { return nil }
        self.init(payload: ring)
    }

    /// Parses the content of an opened push.
    init?(payload: [AnyHashable: Any]) {
        guard Self.integer(payload["v"]) == 1,
              let cap = payload["cap"] as? String,
              XauXatCallWake.data(b64url: cap)?.count == XauXatCallWake.idSize,
              let callText = payload["call"] as? String,
              let call = UUID(uuidString: callText),
              // The signature covers the string as sent, so only the lowercase form is valid.
              Self.text(call).utf8.elementsEqual(callText.utf8),
              let ts = Self.integer(payload["ts"]),
              let sigText = payload["sig"] as? String,
              let sig = XauXatCallWake.data(b64url: sigText),
              sig.count == XauXatCallWake.signatureSize
        else { return nil }
        self.init(cap: cap, call: call, ts: ts, sig: sig)
    }

    public static func signed(privateKey: Data, call: UUID, ts: Int64) -> XauXatCallWakeRing? {
        guard let publicKey = XauXatCallWake.publicKey(privateKey: privateKey) else { return nil }
        let cap = XauXatCallWake.id(publicKey: publicKey)
        let message = XauXatCallWake.ringMessage(cap: cap, call: text(call), ts: ts)
        guard let sig = XauXatCallWake.sign(message, privateKey: privateKey) else { return nil }
        return XauXatCallWakeRing(cap: cap, call: call, ts: ts, sig: sig)
    }

    /// Whether the signature was made with `ringKey` and the timestamp is within
    /// `ringSkew` of `now`.
    public func verify(ringKey: Data, now: Date) -> Bool {
        guard abs(now.timeIntervalSince1970 - TimeInterval(ts)) <= XauXatCallWake.ringSkew,
              let key = try? Curve25519.Signing.PublicKey(rawRepresentation: ringKey)
        else { return false }
        let message = XauXatCallWake.ringMessage(cap: cap, call: Self.text(call), ts: ts)
        return key.isValidSignature(sig, for: message)
    }

    /// The JSON body of `POST /v1/ring`.
    public var body: [String: Any] {
        ["cap": cap, "call": Self.text(call), "ts": ts, "sig": XauXatCallWake.b64url(sig)]
    }

    private static func text(_ call: UUID) -> String {
        call.uuidString.lowercased()
    }

    /// An integer however Foundation bridged it. Booleans are also `NSNumber`,
    /// so they have to be excluded by type.
    private static func integer(_ value: Any?) -> Int64? {
        guard let number = value as? NSNumber,
              CFGetTypeID(number) != CFBooleanGetTypeID()
        else { return nil }
        return Int64(exactly: number)
    }
}
