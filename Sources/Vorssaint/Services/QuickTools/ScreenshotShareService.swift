// SPDX-License-Identifier: GPL-3.0-or-later
// Copyright (C) 2026 Vorssaint

import AppKit
import Foundation

enum ScreenshotShareError: Error {
    case invalidImage
    case invalidEndpoint
    case unavailable
    case rejected
    case invalidResponse
    case localStorage
}

@MainActor
final class ScreenshotShareService: ObservableObject {
    static let shared = ScreenshotShareService()

    @Published private(set) var records: [ScreenshotShareRecord] = []

    private let encoder = JSONEncoder()
    private let decoder = JSONDecoder()
    private var expiryRefresh: DispatchWorkItem?
    private var removedRecordIDs = Set<String>()

    private init() {
        refresh()
    }

    func refresh(now: Date = Date()) {
        guard let stored = try? loadRecords() else {
            records = normalizedRecords(records, now: now)
            publishArtifacts(records)
            scheduleExpiryRefresh(now: now)
            return
        }
        let active = normalizedRecords(stored + records, now: now)
        if active != stored {
            guard (try? saveRecords(active)) != nil else {
                records = active
                publishArtifacts(active)
                scheduleExpiryRefresh(now: now)
                return
            }
        }
        removedRecordIDs.removeAll()
        records = active
        publishArtifacts(active)
        scheduleExpiryRefresh(now: now)
    }

    func createLink(pngData: Data,
                    duration: ScreenshotShareDuration) async throws -> ScreenshotShareRecord {
        guard UserDefaults.standard.bool(forKey: DefaultsKey.screenshotSharingEnabled) else {
            throw ScreenshotShareError.unavailable
        }
        guard !pngData.isEmpty,
              pngData.count <= ScreenshotSharingSupport.maximumShareBytes,
              pngData.starts(with: [137, 80, 78, 71, 13, 10, 26, 10])
        else { throw ScreenshotShareError.invalidImage }

        do {
            try saveRecords(normalizedRecords(try loadRecords() + records))
        } catch {
            throw ScreenshotShareError.localStorage
        }

        let port: UInt16
        do {
            port = try LocalShareHTTPServer.shared.ensureListening()
        } catch {
            throw ScreenshotShareError.invalidEndpoint
        }

        let id = LocalShareSupport.randomIdentifier()
        let deleteToken = LocalShareSupport.randomDeleteToken()
        let expiresAt = Date().addingTimeInterval(TimeInterval(duration.rawValue))
        // Loopback unless the Tailscale opt-in is on and its listener is up.
        let host = LocalShareHTTPServer.shared.preferredShareHost()
        guard let record = ScreenshotSharingSupport.localRecord(
            id: id, host: host, port: port, expiresAt: expiresAt, deleteToken: deleteToken)
        else { throw ScreenshotShareError.invalidResponse }

        guard let directory = filesDirectory,
              PrivateFileStore.createDirectory(at: directory),
              PrivateFileStore.write(pngData, to: fileURL(for: id))
        else { throw ScreenshotShareError.localStorage }

        removedRecordIDs.remove(record.id)
        let updated = normalizedRecords(records + [record])
        do {
            try saveRecords(updated)
        } catch {
            discardArtifact(id: record.id)
            throw ScreenshotShareError.localStorage
        }
        records = updated
        publishArtifacts(updated)
        scheduleExpiryRefresh()
        return record
    }

    func delete(_ record: ScreenshotShareRecord) async throws {
        discardArtifact(id: record.id)
        removedRecordIDs.insert(record.id)
        let stored = try? loadRecords()
        let remaining = normalizedRecords((stored ?? []) + records)
        records = remaining
        publishArtifacts(remaining)
        scheduleExpiryRefresh()
        if stored != nil, (try? saveRecords(remaining)) != nil {
            removedRecordIDs.remove(record.id)
        }
    }

    @discardableResult
    func copy(_ url: URL) -> Bool {
        let pasteboard = NSPasteboard.general
        pasteboard.clearContents()
        return pasteboard.setString(url.absoluteString, forType: .string)
    }

    private var storageDirectory: URL? {
        PrivateFileStore.containerURL?
            .appendingPathComponent("TemporaryScreenshotLinks", isDirectory: true)
    }

    private var filesDirectory: URL? {
        storageDirectory?.appendingPathComponent("files", isDirectory: true)
    }

    private func fileURL(for id: String) -> URL {
        (filesDirectory ?? URL(fileURLWithPath: "/tmp"))
            .appendingPathComponent("\(id).png")
    }

    private func loadRecords() throws -> [ScreenshotShareRecord] {
        guard let file = storageDirectory?.appendingPathComponent("records.json") else {
            throw ScreenshotShareError.localStorage
        }
        guard FileManager.default.fileExists(atPath: file.path) else { return [] }
        do {
            let data = try Data(contentsOf: file)
            return try decoder.decode([ScreenshotShareRecord].self, from: data)
        } catch {
            throw ScreenshotShareError.localStorage
        }
    }

    private func saveRecords(_ records: [ScreenshotShareRecord]) throws {
        guard let directory = storageDirectory else {
            throw ScreenshotShareError.localStorage
        }
        guard PrivateFileStore.createDirectory(at: directory),
              let data = try? encoder.encode(records),
              PrivateFileStore.write(data, to: directory.appendingPathComponent("records.json"))
        else { throw ScreenshotShareError.localStorage }
    }

    private func normalizedRecords(_ candidates: [ScreenshotShareRecord],
                                   now: Date = Date()) -> [ScreenshotShareRecord] {
        var byID: [String: ScreenshotShareRecord] = [:]
        for record in candidates
        where record.expiresAt > now
            && !removedRecordIDs.contains(record.id)
            && ScreenshotSharingSupport.acceptsStoredEndpoint(record.endpoint) {
            if let existing = byID[record.id], existing.expiresAt >= record.expiresAt {
                continue
            }
            byID[record.id] = record
        }
        return byID.values.sorted { $0.expiresAt < $1.expiresAt }
    }

    private func publishArtifacts(_ records: [ScreenshotShareRecord]) {
        let activeIDs = Set(records.map(\.id))
        purgeArtifacts(keeping: activeIDs)
        for record in records {
            let file = fileURL(for: record.id)
            guard FileManager.default.isReadableFile(atPath: file.path) else { continue }
            LocalShareHTTPServer.shared.register(
                LocalShareArtifact(id: record.id,
                                   fileURL: file,
                                   contentType: "image/png",
                                   expiresAt: record.expiresAt))
        }
        if !records.isEmpty {
            _ = try? LocalShareHTTPServer.shared.ensureListening()
        }
    }

    private func purgeArtifacts(keeping ids: Set<String>) {
        guard let directory = filesDirectory else { return }
        let manager = FileManager.default
        guard let files = try? manager.contentsOfDirectory(
            at: directory, includingPropertiesForKeys: nil) else { return }
        for file in files {
            let name = file.deletingPathExtension().lastPathComponent
            if ids.contains(name) { continue }
            try? manager.removeItem(at: file)
            LocalShareHTTPServer.shared.unregister(id: name)
        }
    }

    private func discardArtifact(id: String) {
        LocalShareHTTPServer.shared.unregister(id: id)
        try? FileManager.default.removeItem(at: fileURL(for: id))
    }

    private func scheduleExpiryRefresh(now: Date = Date()) {
        expiryRefresh?.cancel()
        expiryRefresh = nil
        guard let expiration = records.first?.expiresAt else { return }
        let item = DispatchWorkItem { [weak self] in
            Task { @MainActor [weak self] in self?.refresh() }
        }
        expiryRefresh = item
        DispatchQueue.main.asyncAfter(
            deadline: .now() + max(0.1, expiration.timeIntervalSince(now) + 0.1),
            execute: item)
    }
}
