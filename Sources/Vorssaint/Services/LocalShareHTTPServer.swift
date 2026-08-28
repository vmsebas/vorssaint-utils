// SPDX-License-Identifier: GPL-3.0-or-later
// Copyright (C) 2026 Vorssaint

import Darwin
import Foundation

struct LocalShareArtifact: Sendable {
    let id: String
    let fileURL: URL
    let contentType: String
    let expiresAt: Date
}

/// Serves share artifacts on 127.0.0.1, and — only with the opt-in Tailscale
/// preference — additionally on this Mac's own tailnet address (100.64.0.0/10).
/// Each socket is bound to one specific address; nothing ever binds to
/// 0.0.0.0, so a copied link can never be opened from the LAN or the internet.
final class LocalShareHTTPServer: @unchecked Sendable {
    static let shared = LocalShareHTTPServer()

    private let queue = DispatchQueue(label: "com.vorssaint.local-share-http")
    private var artifacts: [String: LocalShareArtifact] = [:]
    private var listenFD: Int32 = -1
    private var acceptSource: DispatchSourceRead?
    private var portValue: UInt16 = 0
    private var tailscaleFD: Int32 = -1
    private var tailscaleSource: DispatchSourceRead?
    private var tailscaleHostValue: String?

    var port: UInt16 {
        queue.sync { portValue }
    }

    var baseURL: URL? {
        LocalShareSupport.baseURL(port: port)
    }

    func ensureListening() throws -> UInt16 {
        try queue.sync {
            if listenFD < 0 || portValue == 0 {
                try startLocked()
            }
            syncTailscaleLocked()
            return portValue
        }
    }

    /// The host new links should carry: the tailnet address when the opt-in
    /// is enabled and its listener is bound, loopback otherwise.
    func preferredShareHost() -> String {
        queue.sync { tailscaleHostValue ?? LocalShareSupport.loopbackHost }
    }

    func register(_ artifact: LocalShareArtifact) {
        queue.sync { artifacts[artifact.id] = artifact }
        _ = try? ensureListening()
    }

    func unregister(id: String) {
        queue.sync { artifacts.removeValue(forKey: id) }
    }

    private func startLocked() throws {
        let preferred = storedPort()
        var port = preferred
        var fd = port > 0 ? boundSocket(host: LocalShareSupport.loopbackHost, port: port) : -1
        if fd < 0 {
            port = 0
            fd = boundSocket(host: LocalShareSupport.loopbackHost, port: 0)
        }
        guard fd >= 0 else { throw POSIXError(.EADDRINUSE) }
        guard listen(fd, 16) == 0 else {
            close(fd)
            throw POSIXError(.ECONNREFUSED)
        }

        var actual = sockaddr_in()
        var length = socklen_t(MemoryLayout<sockaddr_in>.size)
        let named = withUnsafeMutablePointer(to: &actual) { pointer in
            pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) { sock in
                getsockname(fd, sock, &length)
            }
        }
        guard named == 0 else {
            close(fd)
            throw POSIXError(.ECONNREFUSED)
        }

        listenFD = fd
        portValue = UInt16(bigEndian: actual.sin_port)
        UserDefaults.standard.set(Int(portValue), forKey: DefaultsKey.localShareListenPort)
        acceptSource = acceptSourceFor(fd)
    }

    /// Binds or tears down the optional tailnet listener so it always matches
    /// the preference and the interface's current address. Called on the
    /// serving queue.
    private func syncTailscaleLocked() {
        let wanted = LocalShareSupport.tailscaleSharingEnabled
            ? LocalShareSupport.tailscaleIPv4Address()
            : nil
        if tailscaleHostValue == wanted, wanted == nil || tailscaleFD >= 0 { return }
        if tailscaleFD >= 0 {
            tailscaleSource?.cancel()   // the cancel handler closes the socket
            tailscaleSource = nil
            tailscaleFD = -1
            tailscaleHostValue = nil
        }
        guard let host = wanted, portValue > 0 else { return }
        let fd = boundSocket(host: host, port: portValue)
        guard fd >= 0, listen(fd, 16) == 0 else {
            if fd >= 0 { close(fd) }
            return
        }
        tailscaleFD = fd
        tailscaleHostValue = host
        tailscaleSource = acceptSourceFor(fd)
    }

    private func acceptSourceFor(_ fd: Int32) -> DispatchSourceRead {
        let source = DispatchSource.makeReadSource(fileDescriptor: fd, queue: queue)
        source.setEventHandler { [weak self] in
            self?.acceptOne(on: fd)
        }
        source.setCancelHandler {
            Darwin.close(fd)
        }
        source.resume()
        return source
    }

    private func storedPort() -> UInt16 {
        let value = UserDefaults.standard.integer(forKey: DefaultsKey.localShareListenPort)
        return UInt16(exactly: value) ?? 0
    }

    /// A TCP socket bound to exactly one IPv4 address, which must be loopback
    /// or this Mac's own tailnet address. Returns -1 on failure.
    private func boundSocket(host: String, port: UInt16) -> Int32 {
        guard host == LocalShareSupport.loopbackHost
            || LocalShareSupport.isTailscaleIPv4(host) else { return -1 }
        let fd = socket(AF_INET, SOCK_STREAM, IPPROTO_TCP)
        guard fd >= 0 else { return -1 }

        var reuse: Int32 = 1
        _ = setsockopt(fd, SOL_SOCKET, SO_REUSEADDR, &reuse,
                       socklen_t(MemoryLayout.size(ofValue: reuse)))
        var nosig: Int32 = 1
        _ = setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &nosig,
                       socklen_t(MemoryLayout.size(ofValue: nosig)))

        var raw = in_addr()
        guard inet_pton(AF_INET, host, &raw) == 1 else {
            close(fd)
            return -1
        }
        var addr = sockaddr_in()
        addr.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        addr.sin_family = sa_family_t(AF_INET)
        addr.sin_addr = raw
        addr.sin_port = port.bigEndian
        guard bindIPv4(fd, &addr) else {
            close(fd)
            return -1
        }
        return fd
    }

    private func bindIPv4(_ fd: Int32, _ addr: inout sockaddr_in) -> Bool {
        withUnsafePointer(to: &addr) { pointer in
            pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) { sock in
                Darwin.bind(fd, sock, socklen_t(MemoryLayout<sockaddr_in>.size)) == 0
            }
        }
    }

    private func acceptOne(on fd: Int32) {
        var addr = sockaddr_storage()
        var length = socklen_t(MemoryLayout<sockaddr_storage>.size)
        let client = withUnsafeMutablePointer(to: &addr) { pointer in
            pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) { sock in
                accept(fd, sock, &length)
            }
        }
        guard client >= 0 else { return }
        serve(client)
    }

    private func serve(_ fd: Int32) {
        defer { Darwin.close(fd) }
        var nosig: Int32 = 1
        _ = setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &nosig,
                       socklen_t(MemoryLayout.size(ofValue: nosig)))

        var buffer = [UInt8](repeating: 0, count: 8_192)
        let readCount = Darwin.read(fd, &buffer, buffer.count)
        guard readCount > 0 else { return }
        let request = String(decoding: buffer.prefix(readCount), as: UTF8.self)
        guard let firstLine = request.split(whereSeparator: \.isNewline).first else {
            writeResponse(fd, status: "400 Bad Request", type: "text/plain", body: Data())
            return
        }
        let parts = firstLine.split(separator: " ", maxSplits: 2, omittingEmptySubsequences: true)
        guard parts.count >= 2 else {
            writeResponse(fd, status: "400 Bad Request", type: "text/plain", body: Data())
            return
        }
        guard parts[0] == "GET" else {
            writeResponse(fd, status: "405 Method Not Allowed", type: "text/plain", body: Data())
            return
        }

        let rawPath = parts[1].split(separator: "?", maxSplits: 1, omittingEmptySubsequences: true).first
            .map(String.init) ?? ""
        guard rawPath.hasPrefix("/s/") else {
            writeResponse(fd, status: "404 Not Found", type: "text/plain", body: Data())
            return
        }
        let id = String(rawPath.dropFirst(3))
        guard LocalShareSupport.isValidIdentifier(id),
              let artifact = artifacts[id],
              artifact.expiresAt > Date(),
              FileManager.default.isReadableFile(atPath: artifact.fileURL.path),
              let body = try? Data(contentsOf: artifact.fileURL)
        else {
            writeResponse(fd, status: "404 Not Found", type: "text/plain", body: Data())
            return
        }
        writeResponse(fd, status: "200 OK", type: artifact.contentType, body: body)
    }

    private func writeResponse(_ fd: Int32, status: String, type: String, body: Data) {
        let header = """
        HTTP/1.1 \(status)\r
        Content-Type: \(type)\r
        Content-Length: \(body.count)\r
        Cache-Control: no-store\r
        Connection: close\r
        \r

        """
        var payload = Data(header.utf8)
        payload.append(body)
        payload.withUnsafeBytes { raw in
            guard let base = raw.bindMemory(to: UInt8.self).baseAddress else { return }
            var sent = 0
            while sent < raw.count {
                let n = Darwin.write(fd, base + sent, raw.count - sent)
                if n <= 0 { break }
                sent += n
            }
        }
    }
}
