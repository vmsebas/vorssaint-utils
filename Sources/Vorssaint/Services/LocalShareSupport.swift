// SPDX-License-Identifier: GPL-3.0-or-later
// Copyright (C) 2026 Vorssaint

import Darwin
import Foundation
import Security

/// Helpers for time-limited share links that never leave this Mac's control.
///
/// A "link" is an HTTP URL served by this app itself, normally on loopback
/// (`http://127.0.0.1:<port>/s/<id>`). With the opt-in Tailscale preference,
/// the same link can instead use this Mac's own tailnet address
/// (100.64.0.0/10), reachable only by the user's other Tailscale devices.
/// The former remote upload path is disabled: PNG and video are stored in the
/// app's private container and served only by this process.
enum LocalShareSupport {
    static let loopbackHost = "127.0.0.1"
    static let identifierLength = 32
    static let deleteTokenLength = 43
    static let identifierPattern = "^[A-Za-z0-9_-]{32}$"
    static let deleteTokenPattern = "^[A-Za-z0-9_-]{43}$"
    private static let tokenAlphabet = Array("ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-_")

    /// Opt-in via `defaults write <bundle id> localShareTailscaleEnabled -bool true`.
    /// Off by default so a fresh build shares strictly on 127.0.0.1.
    static var tailscaleSharingEnabled: Bool {
        UserDefaults.standard.bool(forKey: DefaultsKey.localShareTailscaleEnabled)
    }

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

    /// True for an IPv4 literal in the Tailscale CGNAT range 100.64.0.0/10
    /// (100.64.x.x through 100.127.x.x). These addresses are not routable on
    /// the public internet; they exist only inside the user's own tailnet.
    static func isTailscaleIPv4(_ host: String) -> Bool {
        let parts = host.split(separator: ".")
        guard parts.count == 4 else { return false }
        let octets = parts.compactMap { UInt8($0) }
        guard octets.count == 4 else { return false }
        return octets[0] == 100 && (64...127).contains(octets[1])
    }

    /// Endpoints a stored share record may carry: loopback always, plus this
    /// machine's own tailnet address range. Anything else (public IPs, DNS
    /// names, HTTPS hosts) is refused, so no record can point off-box.
    static func isPrivateShareEndpoint(_ url: URL) -> Bool {
        if isLocalLoopbackEndpoint(url) { return true }
        guard url.scheme?.lowercased() == "http",
              url.user == nil,
              url.password == nil,
              let host = url.host
        else { return false }
        return isTailscaleIPv4(host)
    }

    /// This Mac's own Tailscale IPv4 address, when the Tailscale interface is
    /// up. Read from the local interface list; no network request is made.
    static func tailscaleIPv4Address() -> String? {
        var head: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&head) == 0 else { return nil }
        defer { freeifaddrs(head) }
        var cursor = head
        while let entry = cursor?.pointee {
            defer { cursor = entry.ifa_next }
            guard let sockaddrPointer = entry.ifa_addr,
                  sockaddrPointer.pointee.sa_family == sa_family_t(AF_INET)
            else { continue }
            var address = sockaddr_in()
            memcpy(&address, sockaddrPointer, MemoryLayout<sockaddr_in>.size)
            var text = [CChar](repeating: 0, count: Int(INET_ADDRSTRLEN))
            var raw = address.sin_addr
            guard inet_ntop(AF_INET, &raw, &text, socklen_t(text.count)) != nil else { continue }
            let host = String(cString: text)
            if isTailscaleIPv4(host) { return host }
        }
        return nil
    }

    static func baseURL(port: UInt16) -> URL? {
        baseURL(host: loopbackHost, port: port)
    }

    static func baseURL(host: String, port: UInt16) -> URL? {
        guard port > 0, host == loopbackHost || isTailscaleIPv4(host) else { return nil }
        var components = URLComponents()
        components.scheme = "http"
        components.host = host
        components.port = Int(port)
        return components.url
    }

    static func viewURL(port: UInt16, id: String) -> URL? {
        viewURL(host: loopbackHost, port: port, id: id)
    }

    static func viewURL(host: String, port: UInt16, id: String) -> URL? {
        guard isValidIdentifier(id), let base = baseURL(host: host, port: port) else { return nil }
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
