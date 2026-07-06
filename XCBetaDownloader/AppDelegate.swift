//
//  AppDelegate.swift
//  XCBetaDownloader
//

import AppKit

@MainActor
enum AppServices {
    static weak var appState: AppState?
}

final class AppDelegate: NSObject, NSApplicationDelegate {
    func applicationDidFinishLaunching(_ notification: Notification) {
        NotificationService.requestAuthorizationIfNeeded()
        BackgroundActivityManager.shared.start(appState: AppServices.appState)
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool {
        false
    }

    func applicationWillTerminate(_ notification: Notification) {
        BackgroundActivityManager.shared.stop()
    }
}
