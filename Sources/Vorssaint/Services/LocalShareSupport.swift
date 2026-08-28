// SPDX-License-Identifier: GPL-3.0-or-later
// Copyright (C) 2026 Vorssaint

import Foundation
import Security

/// Helpers for time-limited share links that never leave this Mac.
///
/// A "link" is a loopback HTTP URL (`http://127.0.0.1:<port>/s/<id>`). The
/// former remote upload path is disabled: PNG and video are stored in the
/// app's private container and served only on 127.0.0.1.
enum LocalShareSupport {
    static let loopbackHost = "127.0.0.1"
    static let identifierLength = 32
    static let deleteTokenLength = 43
    static let identifierPattern = "^[A-Za-z0-9_-]{32}$"
    static let deleteTokenPattern = "^[A-Za-z0-9_-]{43}$"
    private static let tokenAlphabet = Array("ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-_")

    static func randomIdentifier() -> String {
        randomToken(length: identifierLength)
    }

    static func randomDeleteToken() -> String {
        randomToken(length: deleteTokenLength)
    }

    static func isValidIdentifier(_ value: String) -> Bool {
        value.range(of: identifierPattern, options: .regularExpression) != nil
    }

    static func isValidDeleteToken(_ value: String) -> Bool {
        value.range(of: deleteTokenPattern, options: .regularExpression) != nil
    }

    /// True only for plain HTTP on this machine. Remote HTTPS hosts, credentials
    /// and other schemes are refused so a stored record can never be treated
    /// as something to contact off-box.
    static func isLocalLoopbackEndpoint(_ url: URL) -> Bool {
        guard url.scheme?.lowercased() == "http",
              url.user == nil,
              url.password == nil,
              let host = url.host?.lowercased()
        else { return false }
        return host == loopbackHost || host == "localhost" || host == "::1"
    }

    static func baseURL(port: UInt16) -> URL? {
        guard port > 0 else { return nil }
        var components = URLComponents()
        components.scheme = "http"
        components.host = loopbackHost
        components.port = Int(port)
        return components.url
    }

    static func viewURL(port: UInt16, id: String) -> URL? {
        guard isValidIdentifier(id), let base = baseURL(port: port) else { return nil }
        return base.appendingPathComponent("s", isDirectory: true)
            .appendingPathComponent(id, isDirectory: false)
    }

    static func randomToken(length: Int) -> String {
        precondition(length > 0)
        var bytes = [UInt8](repeating: 0, count: length)
        let status = SecRandomCopyBytes(kSecRandomDefault, bytes.count, &bytes)
        if status != errSecSuccess {
            arc4random_buf(&bytes, bytes.count)
        }
        return String(bytes.map { tokenAlphabet[Int($0) % tokenAlphabet.count] })
    }
}
