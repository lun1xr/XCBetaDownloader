//
//  CookieStore.swift
//  XCBetaDownloader
//
//  Created by Stephen Paul on 7/6/26.
//

import Foundation
import SwiftData
import WebKit

// MARK: - Persisted Cookie Model

@Model
final class StoredCookie {
    var name: String = ""
    var value: String = ""
    var domain: String = ""
    var path: String = "/"
    var expiresDate: Date?
    var isSecure: Bool = false
    var isHTTPOnly: Bool = false
    var savedDate: Date = Date()

    init(cookie: HTTPCookie) {
        name = cookie.name
        value = cookie.value
        domain = cookie.domain
        path = cookie.path
        expiresDate = cookie.expiresDate
        isSecure = cookie.isSecure
        isHTTPOnly = cookie.isHTTPOnly
        savedDate = Date()
    }

    var isExpired: Bool {
        if let expiresDate {
            return expiresDate < Date()
        }
        return false
    }

    var httpCookie: HTTPCookie? {
        var properties: [HTTPCookiePropertyKey: Any] = [
            .name: name,
            .value: value,
            .domain: domain,
            .path: path,
        ]
        if let expiresDate {
            properties[.expires] = expiresDate
        }
        if isSecure {
            properties[.secure] = "TRUE"
        }
        if isHTTPOnly {
            properties[HTTPCookiePropertyKey("HttpOnly")] = "TRUE"
        }
        return HTTPCookie(properties: properties)
    }
}

// MARK: - Shared Cookie Validation

enum AppleCookieValidation {
    static func isAuthenticated(cookies: [HTTPCookie], currentURL: URL?) -> Bool {
        if let urlString = currentURL?.absoluteString.lowercased() {
            if urlString.contains("/login") { return false }
            if urlString.contains("idmsa.apple.com") { return false }
        }

        guard !cookies.isEmpty else { return false }

        let hasAppleIDSession = cookies.contains { cookie in
            cookie.name.hasPrefix("DES")
                || ["dqsid", "myacinfo", "aid", "itctx", "aa"].contains(cookie.name)
        }

        let hasDownloadAuth = cookies.contains { $0.name == "ADCDownloadAuth" }

        return hasAppleIDSession && hasDownloadAuth
    }
}

// MARK: - Hourly Cookie Refresher

/// Periodically reloads the Apple Developer downloads page in a hidden
/// WKWebView using the stored cookies, then harvests the refreshed cookies.
@MainActor
final class CookieRefresher: NSObject, WKNavigationDelegate {
    static let refreshInterval: TimeInterval = 60 * 60
    private static let loadTimeout: TimeInterval = 60
    private static let settleDelay: Duration = .seconds(3)
    private let downloadPageURL = URL(string: "https://developer.apple.com/download/all/")!

    private weak var appState: AppState?
    private var webView: WKWebView?
    private var scheduler: NSBackgroundActivityScheduler?
    private var timeoutTask: Task<Void, Never>?
    private var harvestScheduled = false

    init(appState: AppState) {
        self.appState = appState
    }

    /// Starts (or restarts) the hourly background refresh schedule.
    func start() {
        scheduler?.invalidate()
        scheduler = nil

        let scheduler = NSBackgroundActivityScheduler(identifier: "com.lun1xr.xcbetadownloader.cookie-refresh")
        scheduler.repeats = true
        scheduler.interval = Self.refreshInterval
        scheduler.tolerance = 5 * 60
        scheduler.qualityOfService = .utility
        scheduler.schedule { [weak self] completion in
            guard let self else {
                completion(.finished)
                return
            }
            Task { @MainActor in
                await self.refreshNow()
                completion(.finished)
            }
        }
        self.scheduler = scheduler

        Task { @MainActor in
            await refreshNow()
        }
    }

    func stop() {
        scheduler?.invalidate()
        scheduler = nil
        teardown()
    }

    /// Loads the downloads page in a hidden web view seeded with the current
    /// cookies, then saves whatever cookies come back.
    func refreshNow() async {
        guard let appState, appState.validated, !appState.cookies.isEmpty else { return }
        guard webView == nil else { return }

        let config = WKWebViewConfiguration()
        let dataStore = WKWebsiteDataStore.nonPersistent()
        config.websiteDataStore = dataStore

        let webView = WKWebView(
            frame: CGRect(x: 0, y: 0, width: 1280, height: 800),
            configuration: config
        )
        webView.navigationDelegate = self
        self.webView = webView
        harvestScheduled = false

        timeoutTask = Task { [weak self] in
            try? await Task.sleep(for: .seconds(Self.loadTimeout))
            guard !Task.isCancelled else { return }
            print("Cookie refresh timed out")
            self?.appState?.invalidateCookies()
            self?.teardown()
        }

        let cookies = appState.cookies
        for cookie in cookies {
            await dataStore.httpCookieStore.setCookie(cookie)
        }
        webView.load(URLRequest(url: downloadPageURL))
    }

    func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
        guard webView === self.webView, !harvestScheduled else { return }
        harvestScheduled = true

        Task { @MainActor in
            try? await Task.sleep(for: Self.settleDelay)
            await harvest(from: webView)
        }
    }

    func webView(_ webView: WKWebView, didFail navigation: WKNavigation!, withError error: Error) {
        print("Cookie refresh navigation failed:", error.localizedDescription)
        teardown()
    }

    func webView(
        _ webView: WKWebView,
        didFailProvisionalNavigation navigation: WKNavigation!,
        withError error: Error
    ) {
        print("Cookie refresh provisional navigation failed:", error.localizedDescription)
        teardown()
    }

    private func harvest(from webView: WKWebView) async {
        guard webView === self.webView else { return }
        defer { teardown() }

        let allCookies = await webView.configuration.websiteDataStore.httpCookieStore.allCookies()
        let appleCookies = allCookies.filter { $0.domain.contains("apple.com") }

        guard AppleCookieValidation.isAuthenticated(cookies: appleCookies, currentURL: webView.url) else {
            print("Cookie refresh finished but session no longer looks authenticated; wiping cookies.")
            appState?.invalidateCookies()
            return
        }

        appState?.saveCookies(appleCookies)
        print("Cookie refresh succeeded with \(appleCookies.count) Apple cookies.")
    }

    private func teardown() {
        timeoutTask?.cancel()
        timeoutTask = nil
        webView?.stopLoading()
        webView?.navigationDelegate = nil
        webView = nil
        harvestScheduled = false
    }
}
