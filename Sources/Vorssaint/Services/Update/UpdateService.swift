// SPDX-License-Identifier: GPL-3.0-or-later
// Copyright (C) 2026 Vorssaint

import AppKit
import Combine

/// Checks GitHub Releases for a newer version. In this privacy-safe fork the
/// updater is notify-only: it never downloads or installs anything. Installing
/// the upstream DMG would silently replace this build with the official app,
/// whose share link uploads to a Vorssaint server. Updates are applied by
/// reviewing the upstream changes and rebuilding from source (see BUILD.md).
final class UpdateService: ObservableObject {
    static let shared = UpdateService()

    enum State: Equatable {
        case idle
        case checking
        case upToDate
        case available(version: String)
        /// nil while the total size is still unknown (indeterminate spinner).
        case downloading(progress: Double?)
        case installing
        case failed(String)
    }

    @Published private(set) var state: State = .idle
    @Published private(set) var lastChecked: Date?
    /// Markdown release notes for the available update, shown in the pre-install
    /// preview. Set alongside `.available`; cleared otherwise.
    @Published private(set) var availableNotes: String?

    private let repository = "vorssaintapp/vorssaint-utils"
    private var refreshTimer: Timer?
    private var notifiedVersion: String?   // last release we posted a notification for

    private init() {}

    var autoCheckEnabled: Bool {
        get { UserDefaults.standard.object(forKey: DefaultsKey.autoCheckUpdates) as? Bool ?? true }
        set {
            UserDefaults.standard.set(newValue, forKey: DefaultsKey.autoCheckUpdates)
            configureAutomaticChecks()
        }
    }

    var includeBetaUpdates: Bool {
        get {
            if let explicit = UserDefaults.standard.object(forKey: DefaultsKey.includeBetaUpdates) as? Bool {
                return explicit
            }
            return AppInfo.isBeta
        }
        set {
            UserDefaults.standard.set(newValue, forKey: DefaultsKey.includeBetaUpdates)
        }
    }

    // MARK: - Scheduling

    /// Called at launch: checks shortly after start and then daily, if enabled.
    func startAutomaticChecks() {
        consumeInstallResult()
        if AppInfo.isBeta && UserDefaults.standard.object(forKey: DefaultsKey.includeBetaUpdates) == nil {
            UserDefaults.standard.set(true, forKey: DefaultsKey.includeBetaUpdates)
        }
        // The local dev build never auto-updates, but can simulate the
        // "update available" UI via the `simulateUpdate` default, for testing.
        if AppInfo.isDeveloperBuild {
            if UserDefaults.standard.bool(forKey: DefaultsKey.simulateUpdate) {
                let simulatedVersion = AppInfo.isBeta ? "9.9.9-beta.1" : "9.9.9"
                state = .available(version: simulatedVersion)
                availableNotes = ReleaseNotes.rawNotes(for: AppInfo.version)
            }
            return
        }
        configureAutomaticChecks()
        if autoCheckEnabled {
            DispatchQueue.main.asyncAfter(deadline: .now() + 6) { [weak self] in
                self?.check(manual: false)
            }
        }
    }

    private func configureAutomaticChecks() {
        refreshTimer?.invalidate()
        refreshTimer = nil
        guard autoCheckEnabled else { return }
        // Hourly (was daily). Combined with the activate / panel-open checks, a new
        // release surfaces within the hour instead of up to a day later.
        let timer = Timer(timeInterval: 60 * 60, repeats: true) { [weak self] _ in
            self?.check(manual: false)
        }
        timer.tolerance = 60 * 5
        RunLoop.main.add(timer, forMode: .common)
        refreshTimer = timer
    }

    // MARK: - Check

    func check(manual: Bool) {
        if AppInfo.isDeveloperBuild {
            // No real update target; reflect the simulation default so the
            // notification UI can be exercised locally.
            if UserDefaults.standard.bool(forKey: DefaultsKey.simulateUpdate) {
                state = .available(version: "9.9.9")
                availableNotes = ReleaseNotes.rawNotes(for: AppInfo.version)
            } else {
                state = .upToDate
                availableNotes = nil
            }
            lastChecked = Date()
            return
        }
        if case .checking = state { return }
        if case .downloading = state { return }
        if case .installing = state { return }
        state = .checking

        let endpoint = includeBetaUpdates
            ? "https://api.github.com/repos/\(repository)/releases?per_page=10"
            : "https://api.github.com/repos/\(repository)/releases/latest"

        var request = URLRequest(url: URL(string: endpoint)!)
        request.setValue("application/vnd.github+json", forHTTPHeaderField: "Accept")
        request.setValue("Vorssaint/\(AppInfo.version)", forHTTPHeaderField: "User-Agent")
        request.cachePolicy = .reloadIgnoringLocalCacheData

        URLSession.shared.dataTask(with: request) { [weak self] data, _, error in
            guard let self else { return }
            DispatchQueue.main.async {
                self.lastChecked = Date()
                guard let data, error == nil else {
                    self.availableNotes = nil
                    self.state = .failed(error?.localizedDescription ?? "-")
                    return
                }

                let releases: [GitHubRelease]
                if self.includeBetaUpdates {
                    releases = (try? JSONDecoder().decode([GitHubRelease].self, from: data)) ?? []
                } else if let single = try? JSONDecoder().decode(GitHubRelease.self, from: data) {
                    releases = [single]
                } else {
                    releases = []
                }

                guard !releases.isEmpty else {
                    self.availableNotes = nil
                    self.state = .failed(error?.localizedDescription ?? "-")
                    return
                }

                let candidates = releases.map { rel -> UpdateServiceSupport.ReleaseCandidate in
                    let asset = rel.assets.first { $0.name.hasSuffix(".dmg") }
                    return UpdateServiceSupport.ReleaseCandidate(
                        tagName: rel.tagName,
                        isPrerelease: rel.prerelease ?? false,
                        isDraft: rel.draft ?? false,
                        dmgURL: asset?.browserDownloadURL,
                        dmgExpectedBytes: asset?.size,
                        body: rel.body
                    )
                }

                if let chosen = UpdateServiceSupport.selectUpdate(
                    from: candidates,
                    currentVersion: AppInfo.version,
                    includeBetas: self.includeBetaUpdates
                ) {
                    let versionClean = chosen.tagName.trimmingCharacters(in: CharacterSet(charactersIn: "vV "))
                    self.availableNotes = ReleaseNotes.inAppUpdateNotes(from: chosen.body)
                    self.state = .available(version: versionClean)
                    // Notify once per distinct release, not on every hourly re-check.
                    if !manual, versionClean != self.notifiedVersion {
                        self.notifiedVersion = versionClean
                        let s = L10n.shared.s
                        Notifier.post(title: s.updateNotifyTitle,
                                      body: "\(s.updateAvailablePrefix) \(versionClean)")
                    }
                } else {
                    self.availableNotes = nil
                    self.state = .upToDate
                }
            }
        }.resume()
    }

    /// Re-checks only if the last check is stale — called when the app reactivates
    /// or the panel opens, so a new release surfaces promptly without hammering the
    /// API. The hourly timer is the floor; this makes it feel immediate.
    func checkIfStale(maxAge: TimeInterval = 15 * 60) {
        if AppInfo.isDeveloperBuild { return }
        guard autoCheckEnabled else { return }
        switch state {
        case .checking, .downloading, .installing: return
        default: break
        }
        if let last = lastChecked, Date().timeIntervalSince(last) < maxAge { return }
        check(manual: false)
    }

    // MARK: - Apply an update (review, then rebuild from source)

    /// This fork never self-installs. The official DMG uploads share links to
    /// a Vorssaint server, so swapping it in would undo the privacy changes
    /// without any visible sign. Confirming the update opens the upstream
    /// releases page in the browser instead, so the new code can be reviewed
    /// and the fork rebuilt with `./build.sh --install` (see BUILD.md).
    func downloadAndInstall() {
        NSWorkspace.shared.open(AppInfo.repositoryURL.appendingPathComponent("releases"))
    }

    // MARK: - Install result

    /// Marker the installer script writes; read on the next launch so a swap
    /// that failed after the app quit is reported instead of looking like the
    /// update was simply ignored.
    private static var installResultURL: URL? {
        guard let base = FileManager.default.urls(for: .applicationSupportDirectory,
                                                  in: .userDomainMask).first,
              let bundleID = Bundle.main.bundleIdentifier
        else { return nil }
        return base
            .appendingPathComponent(bundleID, isDirectory: true)
            .appendingPathComponent("update-install-result", isDirectory: false)
    }

    private func consumeInstallResult() {
        guard let url = Self.installResultURL else { return }
        // A leftover progress file means an installer died mid-run (or is
        // still running right now); it is never a finished verdict.
        try? FileManager.default.removeItem(at: url.appendingPathExtension("progress"))
        guard let marker = try? String(contentsOf: url, encoding: .utf8) else { return }
        try? FileManager.default.removeItem(at: url)
        guard let code = UpdateInstallerSupport.installFailureCode(fromMarker: marker) else {
            // The swap finished: this launch IS the new version, so any
            // remembered failure no longer applies.
            UserDefaults.standard.removeObject(forKey: DefaultsKey.updateLastInstallFailure)
            return
        }
        // Remember the failing step so the next attempt can route around it
        // (copy/swap failures retry through the admin prompt), and check
        // again soon so the update offer comes right back instead of
        // looking silently dropped.
        UserDefaults.standard.set(code, forKey: DefaultsKey.updateLastInstallFailure)
        let s = L10n.shared.s
        Notifier.post(title: s.updateNotifyTitle,
                      body: "\(s.updateInstallFailedBody) (\(code))")
        if !AppInfo.isDeveloperBuild {
            DispatchQueue.main.asyncAfter(deadline: .now() + 3) { [weak self] in
                self?.check(manual: false)
            }
        }
    }

    // MARK: - Version compare

    /// True when `latest` is a higher semantic version than `current`.
    static func isNewer(_ latest: String, than current: String) -> Bool {
        UpdateServiceSupport.isNewer(latest, than: current)
    }
}

// MARK: - GitHub API shapes

private struct GitHubRelease: Decodable {
    let tagName: String
    let prerelease: Bool?
    let draft: Bool?
    let assets: [Asset]
    let body: String?

    enum CodingKeys: String, CodingKey {
        case tagName = "tag_name"
        case prerelease
        case draft
        case assets
        case body
    }

    struct Asset: Decodable {
        let name: String
        let browserDownloadURL: URL
        let size: Int64?

        enum CodingKeys: String, CodingKey {
            case name
            case browserDownloadURL = "browser_download_url"
            case size
        }
    }
}
