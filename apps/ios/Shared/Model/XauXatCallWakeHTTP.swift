//
//  XauXatCallWakeHTTP.swift
//  XauXat (iOS)
//
//  The small part of HTTP/1.1 that the call wake service needs: one JSON POST
//  per connection and a status with an optional error code. No networking here.
//

import Foundation

/// The configured service address, or nil when the feature is disabled because
/// the build setting is empty, unresolved or not a v3 onion host.
func xauXatCallWakeOnion(_ value: Any?) -> String? {
    let suffix = ".onion"
    guard let host = value as? String, host.utf8.count == 56 + suffix.utf8.count, host.hasSuffix(suffix),
          host.utf8.prefix(56).allSatisfy({ (0x61...0x7a).contains($0) || (0x32...0x37).contains($0) })
    else { return nil }
    return host
}

enum XauXatCallWakeFailure: Error, Equatable {
    case notConfigured
    case torUnavailable
    case transport
    /// The service answered outside 200-299, with its error code if it sent one.
    case status(Int, String?)
}

enum XauXatCallWakeHTTP {
    /// Carries nothing that identifies the device or the app version.
    static func request(host: String, path: String, json: Data) -> Data {
        let head = "POST \(path) HTTP/1.1\r\n"
            + "Host: \(host)\r\n"
            + "Content-Type: application/json\r\n"
            + "Content-Length: \(json.count)\r\n"
            + "Connection: close\r\n\r\n"
        return Data(head.utf8) + json
    }

    /// Parses untrusted bytes. Returns nil if the response is incomplete or malformed.
    static func response(_ data: Data) -> (status: Int, error: String?)? {
        let versions = [Data("HTTP/1.1 ".utf8), Data("HTTP/1.0 ".utf8)]
        guard let version = versions.first(where: { data.starts(with: $0) }) else { return nil }
        let rest = data.dropFirst(version.count)
        let digits = rest.prefix(3)
        guard digits.count == 3, digits.allSatisfy({ (0x30...0x39).contains($0) }) else { return nil }
        let afterStatus = rest.dropFirst(3)
        guard afterStatus.first == 0x20 || afterStatus.starts(with: Data("\r\n".utf8)),
              let headerEnd = afterStatus.range(of: Data("\r\n\r\n".utf8))
        else { return nil }
        let status = digits.reduce(0) { $0 * 10 + Int($1 - 0x30) }
        return (status, errorCode(Data(afterStatus[headerEnd.upperBound...])))
    }

    private static func errorCode(_ body: Data) -> String? {
        guard let object = try? JSONSerialization.jsonObject(with: body) as? [String: Any],
              let code = object["error"] as? String, code.utf8.count <= 64,
              code.utf8.allSatisfy({ (0x61...0x7a).contains($0) || $0 == 0x5f })
        else { return nil }
        return code
    }
}
