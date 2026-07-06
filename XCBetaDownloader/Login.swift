//
//  Login.swift
//  XCBetaDownloader
//
//  Created by Stephen Paul on 6/15/26.
//

import SwiftUI
import WebKit
import Observation

// MARK: - Sign-In Popup Window

struct AppleDeveloperSignInWindow: View {
    @Environment(AppState.self) private var appState
    @Environment(\.dismissWindow) private var dismissWindow

    @State private var status = "Sign in on the Downloads page, then click Save Cookies."
    @State private var currentURL: URL?

    var body: some View {
        VStack(spacing: 0) {
            AppleDeveloperWebView(
                url: URL(string: "https://developer.apple.com/download/all/")!,
                currentURL: $currentURL
            )

            Divider()

            HStack {
                Text(status)
                    .font(.callout)
                    .foregroundStyle(.secondary)

                Spacer()

                Button("Save Cookies") {
                    saveCookiesAndClose()
                }
                .keyboardShortcut(.defaultAction)
            }
            .padding()
        }
    }

    private func saveCookiesAndClose() {
        let store = WKWebsiteDataStore.default().httpCookieStore
        let pageURL = currentURL

        store.getAllCookies { cookies in
            let appleCookies = cookies.filter { $0.domain.contains("apple.com") }

            guard AppleCookieValidation.isAuthenticated(cookies: appleCookies, currentURL: pageURL) else {
                Task { @MainActor in
                    status = "Download access not ready. Sign in, wait for the Downloads page to load, then try again."
                    appState.invalidateCookies()
                }
                return
            }

            Task { @MainActor in
                appState.saveCookies(appleCookies)
                status = "Saved \(appleCookies.count) Apple cookies."
                dismissWindow(id: "apple-dev-sign-in")
            }
        }
    }
}

// MARK: - WKWebView Wrapper

struct AppleDeveloperWebView: NSViewRepresentable {
    let url: URL
    @Binding var currentURL: URL?

    func makeNSView(context: Context) -> WKWebView {
        let config = WKWebViewConfiguration()
        config.websiteDataStore = .default()

        let webView = WKWebView(frame: .zero, configuration: config)
        webView.navigationDelegate = context.coordinator
        context.coordinator.currentURL = $currentURL

        var request = URLRequest(url: url)
        request.cachePolicy = .reloadIgnoringLocalCacheData

        webView.load(request)
        return webView
    }

    func updateNSView(_ webView: WKWebView, context: Context) {}

    func makeCoordinator() -> Coordinator {
        Coordinator()
    }

    final class Coordinator: NSObject, WKNavigationDelegate {
        var currentURL: Binding<URL?>?

        func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
            currentURL?.wrappedValue = webView.url
            print("WebView finished:", webView.url?.absoluteString ?? "nil")
        }

        func webView(
            _ webView: WKWebView,
            didFail navigation: WKNavigation!,
            withError error: Error
        ) {
            print("WebView navigation failed:", error.localizedDescription)
        }

        func webView(
            _ webView: WKWebView,
            didFailProvisionalNavigation navigation: WKNavigation!,
            withError error: Error
        ) {
            print("WebView provisional navigation failed:", error.localizedDescription)
        }
    }
}
