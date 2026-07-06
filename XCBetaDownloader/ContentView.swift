import SwiftUI
import Observation
import Foundation
import Playgrounds
import Combine
import SwiftData
import Accelerate
import AppKit

@main struct MyApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) private var appDelegate
    private let modelContainer: ModelContainer
    @State private var appState: AppState

    init() {
        do {
            let container = try ModelContainer(for: XcodeHistoryModel.self, StoredCookie.self)
            modelContainer = container
            let state = AppState(modelContext: container.mainContext)
            _appState = State(initialValue: state)
            // AppDelegate is created by the adaptor before init returns.
        } catch {
            fatalError("Failed to create model container: \(error)")
        }
    }

    var body: some Scene {
        WindowGroup {
            ContentView()
                .environment(appState)
        }
        .modelContainer(modelContainer)
        Window("Apple Developer Sign In", id: "apple-dev-sign-in") {
            AppleDeveloperSignInWindow()
                .environment(appState)
                .frame(minWidth: 900, minHeight: 700)
        }
        .windowResizability(.contentSize)
    }
}

@Observable
@MainActor
class AppState {
    var installedVersion: String = "Xcode 27.0 beta 2"
    var releases: [XcodeRelease] = []
    var cookies: [HTTPCookie] = []
    var installingTitle: String?
    var installStatus: String = ""
    var installAlertMessage: String?
    var validated: Bool = false
    var downloads: [String: DownloadProgress] = [:]

    @ObservationIgnored private var modelContext: ModelContext?
    @ObservationIgnored private var downloadHandlers: [String: BetaDownloadHandler] = [:]

    init(modelContext: ModelContext? = nil) {
        self.modelContext = modelContext
        loadStoredCookies()
        reconcileValidationState()
        AppServices.appState = self
    }

    // MARK: - Cookie Persistence

    /// Replaces the in-memory cookies and persists them to SwiftData.
    func saveCookies(_ newCookies: [HTTPCookie]) {
        guard AppleCookieValidation.isAuthenticated(cookies: newCookies, currentURL: nil) else {
            invalidateCookies()
            return
        }
        cookies = newCookies
        validated = true
        persistCookies()
    }

    /// Clears stored cookies and marks the session as unauthenticated.
    func invalidateCookies() {
        cookies = []
        validated = false
        guard let modelContext else { return }
        do {
            try modelContext.delete(model: StoredCookie.self)
            try modelContext.save()
        } catch {
            print("Failed to clear stored cookies:", error)
        }
    }

    private func reconcileValidationState() {
        if cookies.isEmpty {
            validated = false
            return
        }
        validated = AppleCookieValidation.isAuthenticated(cookies: cookies, currentURL: nil)
        if !validated {
            invalidateCookies()
        }
    }

    func recordDownload(release: XcodeRelease) {
        recordDownloadHistory(
            downloadURL: release.downloadURL,
            infoURL: release.infoURL,
            releaseDate: release.releaseDate.flatMap {
                Date.fromMDY(month: $0.month, day: $0.day, year: $0.year)
            },
            productName: release.productName,
            versionNumber: release.versionNumber,
            betaNumber: release.betaNumber
        )
    }

    func recordDownloadHistory(
        downloadURL: URL?,
        infoURL: URL?,
        releaseDate: Date?,
        productName: String?,
        versionNumber: String?,
        betaNumber: Int?
    ) {
        guard let modelContext else { return }
        let entry = XcodeHistoryModel(
            downloadDate: Date(),
            downloadURL: downloadURL,
            infoURL: infoURL,
            releaseDate: releaseDate,
            productName: productName,
            versionNumber: versionNumber,
            betaNumber: betaNumber
        )
        modelContext.insert(entry)
        try? modelContext.save()
    }

    private func persistCookies() {
        guard let modelContext else { return }
        do {
            try modelContext.delete(model: StoredCookie.self)
            for cookie in cookies {
                modelContext.insert(StoredCookie(cookie: cookie))
            }
            try modelContext.save()
        } catch {
            print("Failed to persist cookies:", error)
        }
    }

    private func loadStoredCookies() {
        guard let modelContext else { return }
        do {
            let stored = try modelContext.fetch(FetchDescriptor<StoredCookie>())
            cookies = stored
                .filter { !$0.isExpired }
                .compactMap(\.httpCookie)
        } catch {
            print("Failed to load stored cookies:", error)
            cookies = []
        }
    }

    var isInstalling: Bool {
        installingTitle != nil
    }

    func isInstalling(title: String) -> Bool {
        installingTitle == title
    }

    // MARK: - Downloads

    func isDownloading(title: String) -> Bool {
        downloads[title] != nil
    }

    func downloadProgress(title: String) -> DownloadProgress? {
        downloads[title]
    }

    /// Starts a download owned by AppState so it survives view teardown
    /// (e.g. navigating away from the Downloads page).
    func startDownload(release: DownloadRequest) {
        let title = release.title
        guard let url = release.url, downloadHandlers[title] == nil else { return }

        downloads[title] = DownloadProgress()

        let handler = BetaDownloadHandler()
        handler.onProgress = { [weak self] fraction, received, expected in
            guard let self else { return }
            self.downloads[title] = DownloadProgress(
                fraction: fraction,
                bytesReceived: received,
                bytesExpected: expected
            )
        }
        handler.onComplete = { [weak self] tempURL, response in
            self?.handleDownloadCompletion(request: release, tempURL: tempURL, response: response)
        }
        handler.onError = { [weak self] error in
            print("Download failed for \(title):", error.localizedDescription)
            self?.finishDownload(title: title)
        }

        downloadHandlers[title] = handler
        handler.start(
            request: authenticatedRequest(for: url),
            configuration: authenticatedSessionConfiguration()
        )
    }

    private func finishDownload(title: String) {
        downloadHandlers[title]?.cancel()
        downloadHandlers[title] = nil
        downloads[title] = nil
    }

    private func handleDownloadCompletion(
        request: DownloadRequest,
        tempURL: URL,
        response: URLResponse?
    ) {
        let title = request.title
        defer {
            try? FileManager.default.removeItem(at: tempURL)
            finishDownload(title: title)
        }

        guard let http = response as? HTTPURLResponse else {
            print("Download failed for \(title): no HTTP response")
            return
        }

        let finalURL = http.url?.absoluteString ?? ""
        let contentType = http.value(forHTTPHeaderField: "Content-Type") ?? ""
        if finalURL.contains("/unauthorized/") || contentType.contains("text/html") {
            print("Download unauthorized for \(title). Re-login and save cookies again.")
            return
        }

        let destinationURL = DownloadPaths.xipFile(named: title)
        do {
            try FileManager.default.createDirectory(
                at: DownloadPaths.directory,
                withIntermediateDirectories: true
            )
            if FileManager.default.fileExists(atPath: destinationURL.path) {
                try FileManager.default.removeItem(at: destinationURL)
            }
            try FileManager.default.moveItem(at: tempURL, to: destinationURL)
            request.onSaved()
        } catch {
            print("Failed to save file for \(title):", error.localizedDescription)
        }
    }

    func startInstall(title: String) {
        guard installingTitle == nil else { return }
        installingTitle = title
        installStatus = "Preparing install..."

        Task {
            do {
                try await XcodeInstaller.install(title: title) { status in
                    self.installStatus = status
                }
                installStatus = "Installed Xcode-beta.app"
                installedVersion = title
            } catch let error as InstallError {
                switch error {
                case .removalFailed(let url, let underlying):
                    installAlertMessage = """
                    The existing \(url.lastPathComponent) could not be removed.

                    \(underlying.localizedDescription)

                    Make sure Xcode is fully quit, then try again. You can also move the old app to the Trash manually from /Applications.
                    """
                case .authorizationCancelled:
                    installAlertMessage = """
                    Administrator access is required to install Xcode in /Applications.

                    Enter your password when prompted, or install manually after expanding the downloaded XIP.
                    """
                case .privilegedCommandFailed(let message):
                    installAlertMessage = """
                    The install command failed after authorization.

                    \(message)
                    """
                default:
                    break
                }
                installStatus = "Install failed: \(error.localizedDescription)"
            } catch {
                installStatus = "Install failed: \(error.localizedDescription)"
            }
            installingTitle = nil
        }
    }

    func authenticatedSessionConfiguration() -> URLSessionConfiguration {
        let cookieStorage = HTTPCookieStorage()
        cookieStorage.cookieAcceptPolicy = .always

        for cookie in cookies {
            cookieStorage.setCookie(cookie)
        }

        let config = URLSessionConfiguration.default
        config.httpCookieStorage = cookieStorage
        config.httpShouldSetCookies = true
        config.httpCookieAcceptPolicy = .always

        return config
    }

    func authenticatedRequest(for url: URL) -> URLRequest {
        var request = URLRequest(url: url)
        request.httpShouldHandleCookies = true

        let cookieStorage = HTTPCookieStorage()
        for cookie in cookies {
            cookieStorage.setCookie(cookie)
        }
        let matchingCookies = cookieStorage.cookies(for: url) ?? []
        let cookiesToSend = matchingCookies.isEmpty ? cookies : matchingCookies
        for (field, value) in HTTPCookie.requestHeaderFields(with: cookiesToSend) {
            request.setValue(value, forHTTPHeaderField: field)
        }

        return request
    }
}

/// Observable snapshot of a download's progress, keyed by title in `AppState`.
struct DownloadProgress {
    var fraction: Double = 0
    var bytesReceived: Int64 = 0
    var bytesExpected: Int64 = 0

    var isDeterminate: Bool { bytesExpected > 0 }
}

/// Everything `AppState` needs to run a download without holding onto a view.
struct DownloadRequest {
    let title: String
    let url: URL?
    let onSaved: @MainActor () -> Void
}

enum DownloadPaths {
    static var directory: URL {
        FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("XCBetaDownloader", isDirectory: true)
    }

    static func xipFile(named title: String) -> URL {
        directory.appendingPathComponent("\(title).xip")
    }
}

func downloaded(title: String) -> String {
    do {
        if try DownloadPaths.xipFile(named: title).checkResourceIsReachable() {
            return "Install"
        } else {
            return "Download"
        }
    } catch {
        return "Download"
    }
}

enum InstallError: LocalizedError {
    case missingArchive(URL)
    case missingExtractedApp
    case removalFailed(URL, Error)
    case authorizationCancelled
    case privilegedCommandFailed(String)
    case xipFailed(String)

    var errorDescription: String? {
        switch self {
        case .missingArchive(let url):
            "Downloaded archive not found at \(url.path)"
        case .missingExtractedApp:
            "The XIP did not contain an app bundle."
        case .removalFailed(let url, let error):
            "Could not remove \(url.lastPathComponent): \(error.localizedDescription)"
        case .authorizationCancelled:
            "Administrator access is required to install Xcode in /Applications."
        case .privilegedCommandFailed(let message):
            message
        case .xipFailed(let message):
            message.isEmpty ? "xip failed to expand the archive." : message
        }
    }
}

private enum PrivilegedShell {
    static func shellQuote(_ value: String) -> String {
        "'" + value.replacingOccurrences(of: "'", with: "'\\''") + "'"
    }

    static func run(_ command: String) throws {
        let escapedCommand = command
            .replacingOccurrences(of: "\\", with: "\\\\")
            .replacingOccurrences(of: "\"", with: "\\\"")
        let source = "do shell script \"\(escapedCommand)\" with administrator privileges"
        var errorInfo: NSDictionary?
        let script = NSAppleScript(source: source)!
        script.executeAndReturnError(&errorInfo)

        guard let errorInfo else { return }

        let code = errorInfo[NSAppleScript.errorNumber] as? Int ?? 0
        if code == -128 {
            throw InstallError.authorizationCancelled
        }
        let message = errorInfo[NSAppleScript.errorMessage] as? String ?? "Privileged command failed."
        throw InstallError.privilegedCommandFailed(message)
    }
}

@MainActor
enum XcodeInstaller {
    static let installedAppName = "Xcode-beta.app"

    private static var applicationsDirectory: URL {
        FileManager.default.urls(for: .applicationDirectory, in: .localDomainMask)[0]
    }

    static func install(title: String, status: @escaping @MainActor (String) -> Void) async throws {
        let fileManager = FileManager.default
        let archive = DownloadPaths.xipFile(named: title)
        guard fileManager.fileExists(atPath: archive.path) else {
            throw InstallError.missingArchive(archive)
        }

        let applications = applicationsDirectory
        let destination = applications.appendingPathComponent(installedAppName, isDirectory: true)
        let extractionDirectory = DownloadPaths.directory
            .appendingPathComponent("Install-\(UUID().uuidString)", isDirectory: true)

        try fileManager.createDirectory(at: DownloadPaths.directory, withIntermediateDirectories: true)
        try fileManager.createDirectory(at: extractionDirectory, withIntermediateDirectories: true)
        defer {
            try? fileManager.removeItem(at: extractionDirectory)
        }

        status("Waiting for Xcode to close...")
        _ = await waitForXcodeToExit()

        status("Expanding XIP archive...")
        try await expandXIP(archive, in: extractionDirectory)

        status("Moving Xcode-beta.app...")
        guard let extractedApp = findExtractedApp(in: extractionDirectory) else {
            throw InstallError.missingExtractedApp
        }

        let appsToRemove = installedBetaApps(
            in: applications,
            destination: destination,
            using: fileManager
        )

        status("Requesting administrator access...")
        try installToApplications(
            removing: appsToRemove,
            movingFrom: extractedApp,
            to: destination
        )
    }

    private static func waitForXcodeToExit(timeout: TimeInterval = 30) async -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            let xcodeStillRunning = NSWorkspace.shared.runningApplications.contains {
                $0.bundleIdentifier?.contains("Xcode") == true
            }
            if !xcodeStillRunning {
                return true
            }
            try? await Task.sleep(for: .milliseconds(500))
        }
        return false
    }

    private static func installedBetaApps(
        in applications: URL,
        destination: URL,
        using fileManager: FileManager
    ) -> [URL] {
        var appsToRemove: [URL] = []
        if fileManager.fileExists(atPath: destination.path) {
            appsToRemove.append(destination)
        }

        if let installedXcodeBetas = try? fileManager.contentsOfDirectory(
            at: applications,
            includingPropertiesForKeys: [.isDirectoryKey],
            options: [.skipsHiddenFiles]
        ) {
            for url in installedXcodeBetas where url.pathExtension == "app" {
                let name = url.lastPathComponent.lowercased()
                guard name.hasPrefix("xcode"), name.contains("beta") else { continue }
                if !appsToRemove.contains(url) {
                    appsToRemove.append(url)
                }
            }
        }

        return appsToRemove
    }

    private static func installToApplications(
        removing apps: [URL],
        movingFrom source: URL,
        to destination: URL
    ) throws {
        var commands: [String] = []
        for app in apps {
            commands.append("/bin/rm -rf \(PrivilegedShell.shellQuote(app.path))")
        }
        commands.append("/bin/mv \(PrivilegedShell.shellQuote(source.path)) \(PrivilegedShell.shellQuote(destination.path))")
        try PrivilegedShell.run(commands.joined(separator: " && "))
    }

    private static func expandXIP(_ archive: URL, in directory: URL) async throws {
        let process = Process()
        let pipe = Pipe()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/xip")
        process.arguments = ["--expand", archive.path]
        process.currentDirectoryURL = directory
        process.standardError = pipe

        try await withCheckedThrowingContinuation { continuation in
            process.terminationHandler = { process in
                if process.terminationStatus == 0 {
                    continuation.resume()
                } else {
                    let data = pipe.fileHandleForReading.readDataToEndOfFile()
                    let message = String(data: data, encoding: .utf8) ?? ""
                    continuation.resume(throwing: InstallError.xipFailed(message))
                }
            }

            do {
                try process.run()
            } catch {
                continuation.resume(throwing: error)
            }
        }
    }

    private static func findExtractedApp(in directory: URL) -> URL? {
        guard let enumerator = FileManager.default.enumerator(
            at: directory,
            includingPropertiesForKeys: [.isDirectoryKey],
            options: [.skipsHiddenFiles]
        ) else {
            return nil
        }

        for case let url as URL in enumerator where url.pathExtension == "app" {
            enumerator.skipDescendants()
            return url
        }

        return nil
    }
}

func closeXcodes() -> Bool {
    let target = NSWorkspace.shared.runningApplications.filter {
        $0.bundleIdentifier?.contains("Xcode") == true
    }
    guard !target.isEmpty else { return false }

    for app in target {
        if !app.terminate() {
            app.forceTerminate()
        }
    }
    return true
}

@MainActor
final class BetaDownloadHandler: NSObject, URLSessionDownloadDelegate {
    private var session: URLSession?
    private var didReceiveFile = false

    var onProgress: ((Double, Int64, Int64) -> Void)?
    var onComplete: ((URL, URLResponse?) -> Void)?
    var onError: ((Error) -> Void)?

    func start(request: URLRequest, configuration: URLSessionConfiguration) {
        didReceiveFile = false
        let session = URLSession(
            configuration: configuration,
            delegate: self,
            delegateQueue: OperationQueue()
        )
        self.session = session
        session.downloadTask(with: request).resume()
    }

    func cancel() {
        session?.invalidateAndCancel()
        session = nil
    }

    func urlSession(
        _ session: URLSession,
        downloadTask: URLSessionDownloadTask,
        didWriteData bytesWritten: Int64,
        totalBytesWritten: Int64,
        totalBytesExpectedToWrite: Int64
    ) {
        let written = totalBytesWritten
        let expected = totalBytesExpectedToWrite
        Task { @MainActor in
            let fraction = expected > 0 ? Double(written) / Double(expected) : 0
            onProgress?(fraction, written, expected)
        }
    }

    func urlSession(
        _ session: URLSession,
        downloadTask: URLSessionDownloadTask,
        didFinishDownloadingTo location: URL
    ) {
        didReceiveFile = true
        let response = downloadTask.response
        let tempCopy = FileManager.default.temporaryDirectory
            .appendingPathComponent(UUID().uuidString + ".xip")

        do {
            try FileManager.default.copyItem(at: location, to: tempCopy)
            Task { @MainActor in
                onComplete?(tempCopy, response)
                self.session?.finishTasksAndInvalidate()
                self.session = nil
            }
        } catch {
            Task { @MainActor in
                onError?(error)
                self.session?.finishTasksAndInvalidate()
                self.session = nil
            }
        }
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        guard let error, !didReceiveFile else { return }
        Task { @MainActor in
            onError?(error)
            self.session?.finishTasksAndInvalidate()
            self.session = nil
        }
    }
}

@Model
class XcodeHistoryModel {
    var id: UUID
    var downloadDate: Date?
    var installed: Bool = false
    var active: Bool = false
    var downloadURL: URL?
    var infoURL: URL?
    var releaseDate: Date?
    var productName: String?
    var versionNumber: String?
    var betaNumber: Int?
    var xipAvailable: Bool = true
    init(
        id: UUID = UUID(),
        downloadDate: Date? = nil,
        downloadURL: URL? = nil,
        infoURL: URL? = nil,
        releaseDate: Date? = nil,
        productName: String? = nil,
        versionNumber: String? = nil,
        betaNumber: Int? = nil
    ) {
        self.id = id
        self.downloadDate = downloadDate
        self.downloadURL = downloadURL
        self.infoURL = infoURL
        self.releaseDate = releaseDate
        self.productName = productName
        self.versionNumber = versionNumber
        self.betaNumber = betaNumber
    }
}

enum NetworkError: Error {
    case invalidURL
    case invalidResponse
    case decodingError
}


func getReleases() async throws -> [XcodeRelease] {
    guard let url = URL(string: "https://xcodereleases.com/data.json") else {
        throw NetworkError.invalidURL
    }
    let (data, response) = try await URLSession.shared.data(from: url)
    guard let httpResponse = response as? HTTPURLResponse,
          httpResponse.statusCode == 200 else {
        print("Yo it failed")
        throw NetworkError.invalidResponse
    }
    do {
        print(data)
        let decoder = JSONDecoder()
        return try decoder.decode([XcodeRelease].self, from: data)
    } catch {
        print(error)
        return []
    }
}

enum AppPage: String, CaseIterable, Identifiable {
    case downloads
    case history
    case settings

    var id: String { rawValue }

    var title: String {
        switch self {
        case .downloads: "Downloads"
        case .history: "History"
        case .settings: "Settings"
        }
    }

    var icon: String {
        switch self {
        case .downloads: "hammer"
        case .history: "clock"
        case .settings: "gear"
        }
    }

    @ViewBuilder
    var view: some View {
        switch self {
        case .downloads: DownloaderView()
        case .history: HistoryView()
        case .settings: SettingsView()
        }
    }
}

class ToolbarIcon {
    static var NOT_LOGGED_IN = "person.crop.circle.badge.plus"
    static var LOGGED_IN = "person.crop.circle.badge.checkmark"
}

struct ContentView: View {
    @Environment(\.openWindow) private var openWindow
    @Environment(AppState.self) var appState
    @AppStorage("InstalledVersion") private var installedVersion: String?
    @State private var selectedPage: AppPage? = .downloads
    var body: some View {
        NavigationSplitView {
            List(selection: $selectedPage) {
                ForEach(AppPage.allCases) { page in
                    NavigationLink(value: page) {
                        Label(page.title, systemImage: page.icon)
                    }
                }
            }
            .listStyle(.sidebar)
        } detail: {
            if let selectedPage {
                selectedPage.view
            }
        }
        .onChange(of: appState.installedVersion, initial: true) {
            installedVersion = appState.installedVersion
        }
        .onAppear {
            // List selection highlight doesn't sync on first layout without a deferred update.
            DispatchQueue.main.async {
                selectedPage = .downloads
            }
        }
        .toolbar {
            ToolbarItem(placement: .automatic) {
                Button("Login", systemImage: appState.validated ? ToolbarIcon.LOGGED_IN : ToolbarIcon.NOT_LOGGED_IN) {
                    openWindow(id: "apple-dev-sign-in")
                }
            }
        }
        .alert(
            "Could Not Remove Existing Xcode",
            isPresented: Binding(
                get: { appState.installAlertMessage != nil },
                set: { if !$0 { appState.installAlertMessage = nil } }
            )
        ) {
            Button("OK", role: .cancel) {}
        } message: {
            Text(appState.installAlertMessage ?? "")
        }
    }
}

struct DownloaderView: View {
    @Environment(AppState.self) var appState
    var body: some View {
        ScrollView(showsIndicators: false) {
            LazyVStack(alignment: .leading, spacing: 15) {
                Image(decorative: "large_2x")
                    .resizable()
                    .aspectRatio(contentMode: .fill)
                    .flexibleHeaderContent(height: 190)
                    .backgroundExtensionEffect()
                Text("Install Latest Betas")
                    .font(Font.title.weight(.bold))
                    .padding(.leading, 15)
                ScrollView(.horizontal, showsIndicators: false) {
                    LazyHStack(spacing: 10) {
                        Spacer()
                            .frame(width: 10)
                        ForEach(appState.releases) { release in
                            if release.isBeta {
                                Beta(
                                    title: release.versionName?.replacingOccurrences(of: " (Apple Silicon)", with: "") ?? "null title",
                                    version: Date.fromMDY(month: release.releaseDate?.month ?? 0, day: release.releaseDate?.day ?? 0, year: release.releaseDate?.year ?? 0)?.formatted(date: .abbreviated, time: .omitted) ?? "null version",
                                    url: release.downloadURL ?? URL(string: "developer.apple.com"),
                                    isAS: release.versionName?.contains("Apple Silicon") ?? false,
                                    infoURL: release.infoURL,
                                    releaseDate: Date.fromMDY(month: release.releaseDate?.month ?? 0, day: release.releaseDate?.day ?? 0, year: release.releaseDate?.year ?? 0),
                                    productName: release.productName,
                                    versionNumber: release.versionNumber,
                                    betaNumber: release.betaNumber
                                )
                            }
                        }
                    }
                    .frame(height: 145)
                }
            }
        }
        .flexibleHeaderScrollView()
        .ignoresSafeArea(edges: .top)
    }
}

extension Date {
    static func fromMDY(month: Int, day: Int, year: Int) -> Date? {
        let components = DateComponents(year: year, month: month, day: day)
        return Calendar.current.date(from: components)
    }
}

struct HistoryView: View {
    @Query(sort: \XcodeHistoryModel.downloadDate, order: .reverse) private var history: [XcodeHistoryModel]

    var body: some View {
        Group {
            if history.isEmpty {
                ContentUnavailableView(
                    "No Download History",
                    systemImage: "clock",
                    description: Text("Successfully downloaded Xcode betas will appear here.")
                )
            } else {
                ScrollView {
                    LazyVStack {
                        ForEach(history) { entry in
                            HistoryRow(entry: entry)
                        }
                    }
                }
                .onAppear {
                    print("History \(history.count)")
                }
            }
        }
        .navigationTitle("History")
    }
}

struct HistoryRow: View {
    @Environment(AppState.self) var appState
    @AppStorage("InstalledVersion") private var installedVersion: String?
    let entry: XcodeHistoryModel
    private var shape: RoundedRectangle = RoundedRectangle(cornerRadius: 15)
    @State private var showAlert: Bool = false
    @State private var downloadHandler: BetaDownloadHandler?
    @State private var downloadProgress: Double = 0
    @State private var downloadBytesExpected: Int64 = 0
    private var title: String {
        "\(entry.productName ?? "") \(entry.versionNumber ?? "") beta \(entry.betaNumber ?? 0)"
    }

    var body: some View {
        HStack {
            Image("beta")
                .resizable()
                .frame(width: 48, height: 48)
            VStack(alignment: .leading) {
                Text(title)
                    .font(.title2)
                HStack {
                    Text(entry.downloadDate ?? Date.distantPast, style: .date)
                        .font(.caption)
                        .foregroundColor(.secondary)
                    Text("•")
                    Link("Build Info", destination: (entry.infoURL ?? URL(string: "https://developer.apple.com")!))
                        .font(.caption)
                }
                .padding(.top, -8)
            }
            Spacer()
            if title == installedVersion {
                Button("Installed", systemImage: "checkmark.circle") {
                    
                }
                .allowsHitTesting(false)
                .foregroundStyle(Color.green)
            } else if appState.isInstalling(title: title) {
                    ProgressView()
                        .frame(width: 20)
                    Text(appState.installStatus)
                        .font(.caption)
                        .foregroundColor(.secondary)
                        .lineLimit(1)
            } else if downloadHandler != nil {
                if downloadBytesExpected > 0 {
                    ProgressView(value: downloadProgress)
                        .frame(width: 100)
                } else {
                    ProgressView()
                        .frame(width: 20)
                }
            } else if entry.xipAvailable {
                Button("Install", systemImage: "square.and.arrow.down") {
                    let xcode = NSWorkspace.shared.runningApplications.filter { $0.bundleIdentifier?.contains("Xcode") == true }.count > 0
                    if xcode {
                        showAlert = true
                    } else {
                        appState.startInstall(title: title)
                    }
                }
                .disabled(appState.isInstalling)
            } else {
                Button("Download", systemImage: "arrow.down.circle") {
                    startRedownload()
                }
                .disabled(!appState.validated || entry.downloadURL == nil)
            }
            if entry.xipAvailable {
                Button("Reveal", systemImage: "arrow.up.right") {
                    NSWorkspace.shared.activateFileViewerSelecting([DownloadPaths.xipFile(named: title)])
                }

                Button("Delete Version", systemImage: "trash", role: .destructive) {
                    do {
                        try FileManager.default.removeItem(at: DownloadPaths.xipFile(named: title))
                        entry.xipAvailable = false
                    } catch {
                        print("Error: \(error.localizedDescription)")
                    }
                }
                .labelStyle(.iconOnly)
                .foregroundStyle(.red)
            } else {
                Button("Xip Deleted", systemImage: "xmark") {
                    
                }
                .allowsHitTesting(false)
            }
        }
        .padding(.vertical, 10)
        .padding(.horizontal, 15)
        .glassEffect(in: shape)
        .padding(.vertical, 4)
        .padding(.horizontal, 5)
        .alert("Close Xcode Instances?", isPresented: $showAlert) {
            Button("Cancel", role: .cancel) {}
            Button("Close Xcode", role: .destructive) {
                if closeXcodes() {
                    appState.startInstall(title: title)
                }
            }
        } message: {
            Text("Xcode must be closed to install a different version.")
        }
        .contentShape(Rectangle())
        .contextMenu {
            Button("Copy Link", systemImage: "document.on.clipboard") {
                NSPasteboard.general.clearContents()
                NSPasteboard.general.setString(entry.infoURL?.absoluteString ?? "", forType: .string)
            }
            Button("Remove Record", systemImage: "trash", role: .destructive) {
                entry.modelContext?.delete(entry)
            }
        }
    }

    private func startRedownload() {
        guard let url = entry.downloadURL else { return }
        downloadProgress = 0
        downloadBytesExpected = 0

        let handler = BetaDownloadHandler()
        handler.onProgress = { fraction, _, expected in
            downloadProgress = fraction
            downloadBytesExpected = expected
        }
        handler.onComplete = { tempURL, response in
            handleRedownloadCompletion(tempURL: tempURL, response: response)
        }
        handler.onError = { error in
            print("Re-download failed: \(error.localizedDescription)")
            downloadHandler?.cancel()
            downloadHandler = nil
        }

        downloadHandler = handler
        handler.start(
            request: appState.authenticatedRequest(for: url),
            configuration: appState.authenticatedSessionConfiguration()
        )
    }

    private func handleRedownloadCompletion(tempURL: URL, response: URLResponse?) {
        defer {
            try? FileManager.default.removeItem(at: tempURL)
            downloadHandler = nil
        }

        guard let http = response as? HTTPURLResponse else {
            print("Re-download failed: no HTTP response")
            return
        }

        let finalURL = http.url?.absoluteString ?? ""
        let contentType = http.value(forHTTPHeaderField: "Content-Type") ?? ""
        if finalURL.contains("/unauthorized/") || contentType.contains("text/html") {
            print("Re-download unauthorized. Re-login and save cookies again.")
            return
        }

        let destinationURL = DownloadPaths.xipFile(named: title)
        do {
            try FileManager.default.createDirectory(
                at: DownloadPaths.directory,
                withIntermediateDirectories: true
            )
            if FileManager.default.fileExists(atPath: destinationURL.path) {
                try FileManager.default.removeItem(at: destinationURL)
            }
            try FileManager.default.moveItem(at: tempURL, to: destinationURL)
            entry.xipAvailable = true
            entry.downloadDate = Date()
        } catch {
            print("Failed to save re-downloaded file: \(error.localizedDescription)")
        }
    }
}
struct SettingsView: View {
    @AppStorage("autoUpdate") var autoUpdate: Bool = true
    @AppStorage("notifications") var notifications: Bool = false
    @AppStorage("preDownloads") var preDownloads: Bool = true
    var body: some View {
        List {
            Section(header: Text("Updates")) {
                Toggle("Auto Update", isOn: $autoUpdate)
                Toggle("Notifications", isOn: $notifications)
                    .onChange(of: notifications) { _, enabled in
                        if enabled {
                            NotificationService.requestAuthorization()
                        }
                    }
            }
            Section(header: Text("Downloads")) {
                Toggle("Pre-Download Latest Beta", isOn: $preDownloads)
            }
        }
    }
}

struct Beta: View {
    @Environment(AppState.self) var appState
    @AppStorage("InstalledVersion") private var installedVersion: String?
    @State var showAlert: Bool = false
    @State var buttonText: String = "Download"
    var title: String
    var version: String
    var url: URL?
    var isAS: Bool
    var infoURL: URL?
    var releaseDate: Date?
    var productName: String?
    var versionNumber: String?
    var betaNumber: Int?
    let rect = RoundedRectangle(cornerRadius: 15)
    var body: some View {
        ZStack {
            RoundedRectangle(cornerRadius: 15)
                .frame(width: 150, height: 145)
                .foregroundStyle(Color(red:0.2,green:0.2,blue:0.2))
            VStack {
                Image("beta")
                    .resizable()
                    .frame(width: 90, height: 90)
                Spacer()
                    .frame(height: 45)
            }
            if isAS {
                HStack {
                    Spacer()
                        .frame(width: 95)
                    VStack {
                        Button("ASTag", systemImage: "cpu") {
                            
                        }
                            .labelStyle(.iconOnly)
                            .buttonStyle(.glass)
                            .help("Apple Silicon binary")
                        Spacer()
                            .frame(height: 110)
                    }
                }
            }
            VStack {
                Spacer()
                    .frame(height: 50)
                RoundedRectangle(cornerRadius: 15)
                    .frame(width: 137, height: 80)
                    .glassEffect(.regular.tint(Color(.black.opacity(0.3))),in: rect)
                    .shadow(radius: 10)
                    .overlay(alignment: .top) {
                        VStack {
                            HStack {
                                VStack(alignment: .leading) {
                                    Text(title)
                                        .font(.headline.weight(.bold))
                                    Text(version)
                                        .font(.footnote)
                                    
                                }
                                Spacer()
                            }
                            .padding(.leading, 10)
                            .padding(.top, 10)
                            if title == installedVersion {
                                Button("Installed", systemImage: "checkmark.circle") {
                                    
                                }
                                .allowsHitTesting(false)
                            } else if let progress = appState.downloadProgress(title: title) {
                                if progress.isDeterminate {
                                    ProgressView(value: progress.fraction)
                                        .frame(width: 100)
                                } else {
                                    ProgressView()
                                        .frame(width: 20)
                                }
                            } else if !appState.isInstalling(title: title) {
                                Button(buttonText) {
                                    if buttonText == "Download" {
                                        startDownload()
                                    } else if buttonText == "Install" {
                                        let xcode = NSWorkspace.shared.runningApplications.filter { $0.bundleIdentifier?.contains("Xcode") == true }.count > 0
                                        if xcode {
                                            showAlert = true
                                        } else {
                                            appState.startInstall(title: title)
                                        }
                                    } else {
                                        
                                    }
                                }
                                .buttonStyle(.borderedProminent)
                                .disabled((!appState.validated && buttonText != "Install") || appState.isInstalling)
                            }
                        }
                    }
            }
        }
        .alert("Close Xcode Instances?", isPresented: $showAlert) {
            Button("Cancel", role: .cancel) {}
            Button("Close Xcode", role: .destructive) {
                if closeXcodes() {
                    appState.startInstall(title: title)
                }
            }
        } message: {
            Text("Xcode must be closed to install a different version.")
        }
        .onAppear {
            buttonText = downloaded(title: title)
        }
        .onChange(of: appState.isDownloading(title: title)) { _, downloading in
            // Refresh Download/Install label once a download finishes.
            if !downloading {
                buttonText = downloaded(title: title)
            }
        }
    }

    private func startDownload() {
        let downloadURL = url
        let infoURL = infoURL
        let releaseDate = releaseDate
        let productName = productName
        let versionNumber = versionNumber
        let betaNumber = betaNumber

        appState.startDownload(
            release: DownloadRequest(title: title, url: url) { [appState] in
                appState.recordDownloadHistory(
                    downloadURL: downloadURL,
                    infoURL: infoURL,
                    releaseDate: releaseDate,
                    productName: productName,
                    versionNumber: versionNumber,
                    betaNumber: betaNumber
                )
            }
        )
    }
}

@Observable private class FlexibleHeaderGeometry {
    var offset: CGFloat = 0
}

/// A view modifer that stretches content when the containing geometry offset changes.
private struct FlexibleHeaderContentModifier: ViewModifier {
    let height: CGFloat
    
    @Environment(FlexibleHeaderGeometry.self) private var geometry

    func body(content: Content) -> some View {
        let stretchedHeight = height + abs(geometry.offset)
        return content
            .frame(maxWidth: .infinity)
            .frame(height: stretchedHeight)
            .padding(.bottom, geometry.offset)
            .offset(y: geometry.offset)
    }
}

/// A view modifier that tracks scroll view geometry to stretch a view with ``FlexibleHeaderContentModifier``.
private struct FlexibleHeaderScrollViewModifier: ViewModifier {
    @State private var geometry = FlexibleHeaderGeometry()

    func body(content: Content) -> some View {
        content
            .onScrollGeometryChange(for: CGFloat.self) { geometry in
                min(geometry.contentOffset.y + geometry.contentInsets.top, 0)
            } action: { _, offset in
                geometry.offset = offset
            }
            .environment(geometry)
    }
}

// MARK: - View Extensions

extension ScrollView {
    /// A function that returns a view after it applies `FlexibleHeaderScrollViewModifier` to it.
    @MainActor func flexibleHeaderScrollView() -> some View {
        modifier(FlexibleHeaderScrollViewModifier())
    }
}

extension View {
    /// A function that returns a view after it applies `FlexibleHeaderContentModifier` to it.
    func flexibleHeaderContent(height: CGFloat) -> some View {
        modifier(FlexibleHeaderContentModifier(height: height))
    }
}


#Preview {
    @Previewable @State var appState = AppState()
    ContentView()
        .environment(appState)
}

#Playground {
    print("hi")
}
