// SPDX-License-Identifier: GPL-3.0-or-later
// Copyright (C) 2026 Vorssaint

import AppKit
import Foundation

enum RecordingShareError: Error {
    case invalidArtifact
    case invalidEndpoint
    case unavailable
    case rejected
    case invalidResponse
    case localStorage
}

@MainActor
final class RecordingShareService: ObservableObject {
    static let shared = RecordingShareService()

    @Published private(set) var records: [RecordingShareRecord] = []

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

    func createLink(artifact: RecorderExporter.ShareArtifact,
                    duration: RecordingShareDuration) async throws -> RecordingShareRecord {
        defer { artifact.discard() }
        guard UserDefaults.standard.bool(forKey: DefaultsKey.recorderSharingEnabled) else {
            throw RecordingShareError.unavailable
        }
        let file = artifact.fileURL
        guard let values = try? file.resourceValues(
            forKeys: [.isRegularFileKey, .isSymbolicLinkKey, .fileSizeKey]),
              values.isRegularFile == true,
              values.isSymbolicLink != true,
              let bytes = values.fileSize,
              bytes > 0,
              bytes <= RecordingSharingSupport.maximumUploadBytes
        else { throw RecordingShareError.invalidArtifact }

        do {
            try saveRecords(normalizedRecords(try loadRecords() + records))
        } catch {
            throw RecordingShareError.localStorage
        }

        let port: UInt16
        do {
            port = try LocalShareHTTPServer.shared.ensureListening()
        } catch {
            throw RecordingShareError.invalidEndpoint
        }

        let id = LocalShareSupport.randomIdentifier()
        let deleteToken = LocalShareSupport.randomDeleteToken()
        let expiresAt = Date().addingTimeInterval(TimeInterval(duration.rawValue))
        // Loopback unless the Tailscale opt-in is on and its listener is up.
        let host = LocalShareHTTPServer.shared.preferredShareHost()
        guard let record = RecordingSharingSupport.localRecord(
            id: id, host: host, port: port, expiresAt: expiresAt, deleteToken: deleteToken)
        else { throw RecordingShareError.invalidResponse }

        guard let directory = filesDirectory,
              PrivateFileStore.createDirectory(at: directory)
        else { throw RecordingShareError.localStorage }

        let destination = fileURL(for: id)
        do {
            if FileManager.default.fileExists(atPath: destination.path) {
                try FileManager.default.removeItem(at: destination)
            }
            try FileManager.default.copyItem(at: file, to: destination)
            try FileManager.default.setAttributes(
                [.posixPermissions: 0o600], ofItemAtPath: destination.path)
        } catch {
            throw RecordingShareError.localStorage
        }

        removedRecordIDs.remove(record.id)
        let updated = normalizedRecords(records + [record])
        do {
            try saveRecords(updated)
        } catch {
            discardArtifact(id: record.id)
            throw RecordingShareError.localStorage
        }
        records = updated
        publishArtifacts(updated)
        scheduleExpiryRefresh()
        return record
    }

    func delete(_ record: RecordingShareRecord) async throws {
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
            .appendingPathComponent("TemporaryRecordingLinks", isDirectory: true)
    }

    private var filesDirectory: URL? {
        storageDirectory?.appendingPathComponent("files", isDirectory: true)
    }

    private func fileURL(for id: String) -> URL {
        (filesDirectory ?? URL(fileURLWithPath: "/tmp"))
            .appendingPathComponent("\(id).mp4")
    }

    private func loadRecords() throws -> [RecordingShareRecord] {
        guard let file = storageDirectory?.appendingPathComponent("records.json") else {
            throw RecordingShareError.localStorage
        }
        guard FileManager.default.fileExists(atPath: file.path) else { return [] }
        do {
            let data = try Data(contentsOf: file)
            return try decoder.decode([RecordingShareRecord].self, from: data)
        } catch {
            throw RecordingShareError.localStorage
        }
    }

    private func saveRecords(_ records: [RecordingShareRecord]) throws {
        guard let directory = storageDirectory else {
            throw RecordingShareError.localStorage
        }
        guard PrivateFileStore.createDirectory(at: directory),
              let data = try? encoder.encode(records),
              PrivateFileStore.write(data, to: directory.appendingPathComponent("records.json"))
        else { throw RecordingShareError.localStorage }
    }

    private func normalizedRecords(_ candidates: [RecordingShareRecord],
                                   now: Date = Date()) -> [RecordingShareRecord] {
        var byID: [String: RecordingShareRecord] = [:]
        for record in candidates
        where record.expiresAt > now
            && !removedRecordIDs.contains(record.id)
            && RecordingSharingSupport.acceptsStoredEndpoint(record.endpoint) {
            if let existing = byID[record.id], existing.expiresAt >= record.expiresAt {
                continue
            }
            byID[record.id] = record
        }
        return byID.values.sorted { $0.expiresAt < $1.expiresAt }
    }

    private func publishArtifacts(_ records: [RecordingShareRecord]) {
        let activeIDs = Set(records.map(\.id))
        purgeArtifacts(keeping: activeIDs)
        for record in records {
            let file = fileURL(for: record.id)
            guard FileManager.default.isReadableFile(atPath: file.path) else { continue }
            LocalShareHTTPServer.shared.register(
                LocalShareArtifact(id: record.id,
                                   fileURL: file,
                                   contentType: "video/mp4",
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
