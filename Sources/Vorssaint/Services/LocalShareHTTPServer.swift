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

/// Serves share artifacts on 127.0.0.1 only. The socket is never bound to a
/// public interface, so a copied link cannot be opened from another machine.
final class LocalShareHTTPServer: @unchecked Sendable {
    static let shared = LocalShareHTTPServer()

    private let queue = DispatchQueue(label: "com.vorssaint.local-share-http")
    private var artifacts: [String: LocalShareArtifact] = [:]
    private var listenFD: Int32 = -1
    private var acceptSource: DispatchSourceRead?
    private var portValue: UInt16 = 0

    var port: UInt16 {
        queue.sync { portValue }
    }

    var baseURL: URL? {
        LocalShareSupport.baseURL(port: port)
    }

    func ensureListening() throws -> UInt16 {
        try queue.sync {
            if listenFD >= 0, portValue > 0 { return portValue }
            try startLocked()
            return portValue
        }
    }

    func register(_ artifact: LocalShareArtifact) {
        queue.sync { artifacts[artifact.id] = artifact }
        _ = try? ensureListening()
    }

    func unregister(id: String) {
        queue.sync { artifacts.removeValue(forKey: id) }
    }

    private func startLocked() throws {
        let fd = socket(AF_INET, SOCK_STREAM, IPPROTO_TCP)
        guard fd >= 0 else { throw POSIXError(.ECONNREFUSED) }

        var reuse: Int32 = 1
        _ = setsockopt(fd, SOL_SOCKET, SO_REUSEADDR, &reuse,
                       socklen_t(MemoryLayout.size(ofValue: reuse)))
        var nosig: Int32 = 1
        _ = setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &nosig,
                       socklen_t(MemoryLayout.size(ofValue: nosig)))

        var addr = sockaddr_in()
        addr.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        addr.sin_family = sa_family_t(AF_INET)
        addr.sin_addr = in_addr(s_addr: inet_addr(LocalShareSupport.loopbackHost))

        let preferred = storedPort()
        var bound = false
        if preferred > 0 {
            addr.sin_port = preferred.bigEndian
            bound = bindIPv4(fd, &addr)
        }
        if !bound {
            addr.sin_port = 0
            guard bindIPv4(fd, &addr) else {
                close(fd)
                throw POSIXError(.EADDRINUSE)
            }
        }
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

        let source = DispatchSource.makeReadSource(fileDescriptor: fd, queue: queue)
        source.setEventHandler { [weak self] in
            self?.acceptOne()
        }
        source.setCancelHandler {
            Darwin.close(fd)
        }
        source.resume()
        acceptSource = source
    }

    private func storedPort() -> UInt16 {
        let value = UserDefaults.standard.integer(forKey: DefaultsKey.localShareListenPort)
        return UInt16(exactly: value) ?? 0
    }

    private func bindIPv4(_ fd: Int32, _ addr: inout sockaddr_in) -> Bool {
        withUnsafePointer(to: &addr) { pointer in
            pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) { sock in
                Darwin.bind(fd, sock, socklen_t(MemoryLayout<sockaddr_in>.size)) == 0
            }
        }
    }

    private func acceptOne() {
        var addr = sockaddr_storage()
        var length = socklen_t(MemoryLayout<sockaddr_storage>.size)
        let client = withUnsafeMutablePointer(to: &addr) { pointer in
            pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) { sock in
                accept(listenFD, sock, &length)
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
