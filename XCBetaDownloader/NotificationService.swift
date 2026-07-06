//
//  NotificationService.swift
//  XCBetaDownloader
//

import Foundation
import UserNotifications

enum NotificationService {
    private static let newVersionID = "new-beta-available"
    private static let downloadCompleteID = "beta-download-complete"

    static func requestAuthorizationIfNeeded() {
        guard UserDefaults.standard.bool(forKey: "notifications") else { return }
        requestAuthorization()
    }

    static func requestAuthorization() {
        UNUserNotificationCenter.current().requestAuthorization(options: [.alert, .sound]) { _, _ in }
    }

    static func notifyNewVersionAvailable(title: String) {
        guard UserDefaults.standard.bool(forKey: "notifications") else { return }
        post(
            identifier: "\(newVersionID)-\(title)",
            title: "New Xcode Beta Available",
            body: "\(title) is now available to download."
        )
    }

    static func notifyDownloadComplete(title: String) {
        guard UserDefaults.standard.bool(forKey: "notifications") else { return }
        post(
            identifier: "\(downloadCompleteID)-\(title)",
            title: "Xcode Beta Downloaded",
            body: "\(title) has been downloaded and is ready to install."
        )
    }

    private static func post(identifier: String, title: String, body: String) {
        let content = UNMutableNotificationContent()
        content.title = title
        content.body = body
        content.sound = .default

        let request = UNNotificationRequest(
            identifier: identifier,
            content: content,
            trigger: nil
        )
        UNUserNotificationCenter.current().add(request)
    }
}
