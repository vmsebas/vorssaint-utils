// SPDX-License-Identifier: GPL-3.0-or-later
// Copyright (C) 2026 Vorssaint

import Foundation

enum ScreenshotShareDuration: Int, CaseIterable, Codable, Identifiable {
    case oneHour = 3_600
    case sixHours = 21_600
    case twentyFourHours = 86_400

    var id: Int { rawValue }

    func title(_ strings: ScreenshotFeatureStrings) -> String {
        switch self {
        case .oneHour: strings.shareOneHour
        case .sixHours: strings.shareSixHours
        case .twentyFourHours: strings.shareTwentyFourHours
        }
    }
}

struct ScreenshotShareRecord: Codable, Equatable, Identifiable {
    let id: String
    let endpoint: URL
    let expiresAt: Date
    let deleteToken: String

    var url: URL {
        endpoint.appendingPathComponent("s", isDirectory: true)
            .appendingPathComponent(id, isDirectory: false)
    }
}

enum ScreenshotSharingSupport {
    static let maximumShareBytes = 25 * 1_024 * 1_024
    /// Kept so older test names and comments still describe the same cap.
    static let maximumUploadBytes = maximumShareBytes

    static func localRecord(id: String,
                            host: String = LocalShareSupport.loopbackHost,
                            port: UInt16,
                            expiresAt: Date,
                            deleteToken: String,
                            now: Date = Date()) -> ScreenshotShareRecord? {
        guard LocalShareSupport.isValidIdentifier(id),
              LocalShareSupport.isValidDeleteToken(deleteToken),
              expiresAt > now,
              expiresAt <= now.addingTimeInterval(24 * 60 * 60 + 5 * 60),
              let endpoint = LocalShareSupport.baseURL(host: host, port: port),
              LocalShareSupport.isPrivateShareEndpoint(endpoint)
        else { return nil }
        return ScreenshotShareRecord(id: id,
                                     endpoint: endpoint,
                                     expiresAt: expiresAt,
                                     deleteToken: deleteToken)
    }

    static func acceptsStoredEndpoint(_ url: URL) -> Bool {
        LocalShareSupport.isPrivateShareEndpoint(url)
    }

    static func viewURL(port: UInt16, id: String) -> URL? {
        LocalShareSupport.viewURL(port: port, id: id)
    }
}
