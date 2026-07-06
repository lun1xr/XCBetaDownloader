//
//  BackgroundServices.swift
//  XCBetaDownloader
//

import AppKit
import Foundation

// MARK: - Release Helpers

func releaseDisplayTitle(_ release: XcodeRelease) -> String {
    (release.versionName ?? "Unknown").replacingOccurrences(of: " (Apple Silicon)", with: "")
}

func releaseDate(_ release: XcodeRelease) -> Date? {
    guard let date = release.releaseDate else { return nil }
    return Date.fromMDY(month: date.month, day: date.day, year: date.year)
}

func latestBeta(from releases: [XcodeRelease]) -> XcodeRelease? {
    releases
        .filter(\.isBeta)
        .max { lhs, rhs in
            (releaseDate(lhs) ?? .distantPast) < (releaseDate(rhs) ?? .distantPast)
        }
}

func preferredBetaForDownload(from releases: [XcodeRelease]) -> XcodeRelease? {
    let betas = releases.filter(\.isBeta)
    guard let latest = latestBeta(from: betas) else { return nil }

    #if arch(arm64)
    let latestDate = releaseDate(latest)
    if let appleSilicon = betas.first(where: { release in
        release.versionName?.contains("Apple Silicon") == true
            && releaseDate(release) == latestDate
            && release.versionNumber == latest.versionNumber
            && release.betaNumber == latest.betaNumber
    }) {
        return appleSilicon
    }
    #endif

    return latest.versionName?.contains("Apple Silicon") == true
        ? betas.first(where: {
            releaseDate($0) == releaseDate(latest)
                && $0.versionNumber == latest.versionNumber
                && $0.betaNumber == latest.betaNumber
                && !($0.versionName?.contains("Apple Silicon") ?? false)
        }) ?? latest
        : latest
}

// MARK: - Background Download

enum XcodeDownloadService {
    static func download(release: XcodeRelease, appState: AppState) async throws {
        guard let url = release.downloadURL else {
            throw NetworkError.invalidURL
        }

        let title = releaseDisplayTitle(release)
        let destination = DownloadPaths.xipFile(named: title)
        if FileManager.default.fileExists(atPath: destination.path) {
            return
        }

        let session = URLSession(configuration: appState.authenticatedSessionConfiguration())
        let request = appState.authenticatedRequest(for: url)
        let (tempURL, response) = try await session.download(for: request)

        defer {
            try? FileManager.default.removeItem(at: tempURL)
        }

        guard let http = response as? HTTPURLResponse else {
            throw NetworkError.invalidResponse
        }

        let finalURL = http.url?.absoluteString ?? ""
        let contentType = http.value(forHTTPHeaderField: "Content-Type") ?? ""

        if finalURL.contains("/unauthorized/") || contentType.contains("text/html") {
            throw NetworkError.invalidResponse
        }

        try FileManager.default.createDirectory(
            at: DownloadPaths.directory,
            withIntermediateDirectories: true
        )
        if FileManager.default.fileExists(atPath: destination.path) {
            try FileManager.default.removeItem(at: destination)
        }
        try FileManager.default.moveItem(at: tempURL, to: destination)

        appState.recordDownload(release: release)
    }
}

// MARK: - Release Update Service

@MainActor
final class ReleaseUpdateService {
    static let refreshInterval: TimeInterval = 60 * 60
    private static let lastKnownBetaKey = "lastKnownLatestBeta"

    private weak var appState: AppState?
    private var scheduler: NSBackgroundActivityScheduler?
    private var checkTask: Task<Void, Never>?

    func start(appState: AppState) {
        self.appState = appState
        scheduler?.invalidate()
        scheduler = nil

        let scheduler = NSBackgroundActivityScheduler(identifier: "com.lun1xr.xcbetadownloader.release-check")
        scheduler.repeats = true
        scheduler.interval = Self.refreshInterval
        scheduler.tolerance = 5 * 60
        scheduler.qualityOfService = .utility
        scheduler.schedule { [weak self] completion in
            guard let self else {
                completion(.finished)
                return
            }
            self.checkTask?.cancel()
            self.checkTask = Task { @MainActor in
                await self.checkForUpdates()
                completion(.finished)
            }
        }
        self.scheduler = scheduler

        checkTask?.cancel()
        checkTask = Task { @MainActor in
            await checkForUpdates(forceInitialSeed: true)
        }
    }

    func stop() {
        checkTask?.cancel()
        checkTask = nil
        scheduler?.invalidate()
        scheduler = nil
    }

    func checkForUpdates(forceInitialSeed: Bool = false) async {
        guard let appState else { return }

        let releases: [XcodeRelease]
        do {
            releases = try await getReleases()
        } catch {
            print("Release check failed:", error)
            return
        }

        appState.releases = releases

        guard let latest = preferredBetaForDownload(from: releases) else { return }
        let title = releaseDisplayTitle(latest)
        let defaults = UserDefaults.standard
        let previous = defaults.string(forKey: Self.lastKnownBetaKey)

        if previous == nil || forceInitialSeed {
            defaults.set(title, forKey: Self.lastKnownBetaKey)
            return
        }

        guard title != previous else { return }

        defaults.set(title, forKey: Self.lastKnownBetaKey)
        NotificationService.notifyNewVersionAvailable(title: title)

        guard defaults.bool(forKey: "preDownloads"), appState.validated else { return }

        do {
            try await XcodeDownloadService.download(release: latest, appState: appState)
            NotificationService.notifyDownloadComplete(title: title)
        } catch {
            print("Pre-download failed for \(title):", error)
        }
    }
}

// MARK: - Background Activity Manager

@MainActor
final class BackgroundActivityManager {
    static let shared = BackgroundActivityManager()

    private var cookieRefresher: CookieRefresher?
    private let releaseUpdateService = ReleaseUpdateService()

    private init() {}

    func start(appState: AppState?) {
        guard let appState else { return }
        stop()

        let refresher = CookieRefresher(appState: appState)
        cookieRefresher = refresher
        refresher.start()

        releaseUpdateService.start(appState: appState)
    }

    func stop() {
        cookieRefresher?.stop()
        cookieRefresher = nil
        releaseUpdateService.stop()
    }

    func checkReleasesNow(forceInitialSeed: Bool = false) async {
        await releaseUpdateService.checkForUpdates(forceInitialSeed: forceInitialSeed)
    }
}
