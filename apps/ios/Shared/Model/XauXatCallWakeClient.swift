//
//  XauXatCallWakeClient.swift
//  XauXat (iOS)
//
//  Posts one request per connection to the call wake service, only through the
//  embedded Tor client. Nothing about a request or its answer is logged.
//

import Foundation
import Network

enum XauXatCallWakeClient {
    private static let maxRequestBody = 24 * 1024
    private static let maxResponse = 4096

    /// Nil disables the feature.
    static var onion: String? {
        xauXatCallWakeOnion(Bundle.main.object(forInfoDictionaryKey: "XauXatCallWakeOnion"))
    }

    /// Returns the 2xx status. Every failure is a `XauXatCallWakeFailure`.
    /// `timeout` covers waiting for Tor, the tunnel and the exchange together.
    @discardableResult
    static func post(_ path: String, _ body: [String: Any], timeout: TimeInterval = 20) async throws -> Int {
        guard let onion else { throw XauXatCallWakeFailure.notConfigured }
        let expires = ProcessInfo.processInfo.systemUptime + timeout
        // Serializing an invalid object raises an Objective-C exception.
        guard JSONSerialization.isValidJSONObject(body),
              let json = try? JSONSerialization.data(withJSONObject: body, options: .sortedKeys),
              json.count <= maxRequestBody
        else { throw XauXatCallWakeFailure.transport }

        let port: UInt16
        do {
            port = try await EmbeddedTorManager.shared.readyBefore(expires, maxAge: 15)
        } catch {
            throw XauXatCallWakeFailure.torUnavailable
        }

        let received: Data
        do {
            let request = XauXatCallWakeHTTP.request(host: onion, path: path, json: json)
            received = try await exchange(request, host: onion, socksPort: port, expires: expires)
        } catch {
            throw XauXatCallWakeFailure.transport
        }
        guard let response = XauXatCallWakeHTTP.response(received) else { throw XauXatCallWakeFailure.transport }
        guard (200...299).contains(response.status) else {
            throw XauXatCallWakeFailure.status(response.status, response.error)
        }
        return response.status
    }

    private static func exchange(_ request: Data, host: String, socksPort: UInt16, expires: TimeInterval) async throws -> Data {
        let opening = expires - ProcessInfo.processInfo.systemUptime
        guard opening > 0 else { throw XauXatCallWakeFailure.transport }
        let connection = try await TorSOCKSProbe.open(port: socksPort, timeout: opening, host: host, relayPort: 80)
        // A plain cancel() would end a pending read like a peer that closed, so
        // a response cut off by the deadline could pass for a complete one.
        let deadline = DispatchWorkItem { connection.forceCancel() }
        let remaining = max(0, expires - ProcessInfo.processInfo.systemUptime)
        DispatchQueue.global(qos: .userInitiated).asyncAfter(deadline: .now() + remaining, execute: deadline)
        defer {
            deadline.cancel()
            connection.cancel()
        }
        return try await withTaskCancellationHandler {
            try await TorSOCKSProbe.send(request, on: connection)
            return try await TorSOCKSProbe.receiveAll(from: connection, limit: maxResponse)
        } onCancel: {
            connection.forceCancel()
        }
    }
}
