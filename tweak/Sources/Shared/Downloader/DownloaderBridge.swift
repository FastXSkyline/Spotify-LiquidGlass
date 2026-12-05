import Foundation
import Security
import UIKit
import AuthenticationServices

private let SGDownloaderChanged = Notification.Name("com.vitrine.downloader.changed")


/// Presents provider verification in Safari's shared authentication context and
/// captures the one-time signed-session callback inside the Spotify process.
private final class SGDownloaderVerificationSession: NSObject, ASWebAuthenticationPresentationContextProviding {
    static let shared = SGDownloaderVerificationSession()
    private var activeSession: ASWebAuthenticationSession?

    func start(url: URL, callbackScheme: String, completion: @escaping (URL?, Error?) -> Void) {
        DispatchQueue.main.async {
            guard self.activeSession == nil else {
                completion(nil, NSError(domain: "VitrineDownloader.Verification", code: 1,
                                        userInfo: [NSLocalizedDescriptionKey: "A provider verification window is already open."]))
                return
            }

            let session = ASWebAuthenticationSession(url: url, callbackURLScheme: callbackScheme) { [weak self] callbackURL, error in
                self?.activeSession = nil
                completion(callbackURL, error)
            }
            session.presentationContextProvider = self
            // Reuse Safari cookies so the provider's anti-bot/security page
            // sees the same browser session instead of a fresh ephemeral one.
            session.prefersEphemeralWebBrowserSession = false
            self.activeSession = session
            if !session.start() {
                self.activeSession = nil
                completion(nil, NSError(domain: "VitrineDownloader.Verification", code: 2,
                                        userInfo: [NSLocalizedDescriptionKey: "iOS could not present the provider verification page."]))
            }
        }
    }

    func cancel() {
        DispatchQueue.main.async {
            let session = self.activeSession
            self.activeSession = nil
            session?.cancel()
        }
    }

    func presentationAnchor(for session: ASWebAuthenticationSession) -> ASPresentationAnchor {
        let scenes = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }
        let active = scenes.first { $0.activationState == .foregroundActive } ?? scenes.first
        return active?.windows.first { $0.isKeyWindow }
            ?? active?.windows.first
            ?? ASPresentationAnchor()
    }
}

@objc(SGDownloaderBridge)
public final class SGDownloaderBridge: NSObject {
    private static let instance = SGDownloaderBridge()
    @objc(shared) public static func shared() -> SGDownloaderBridge { instance }

    private let engineQueue = DispatchQueue(label: "com.vitrine.downloader.engine", qos: .userInitiated)
    private let downloadQueue = DispatchQueue(label: "com.vitrine.downloader.downloads", qos: .utility)
    private let lock = NSLock()
    private static let providerRegistryURL = "https://raw.githubusercontent.com/mornyeapp/Mornye-Extension/main/registry.json"
    private static let requiredMetadataProviderID = "spotify-web"
    private static let losslessProviderIDs = ["tidal-web", "deezer"]
    private static let singleProviderKey = "vitrine.downloader.singleProvider"
    private static let playlistProviderKey = "vitrine.downloader.playlistProvider"
    private static let qualityKey = "vitrine.downloader.quality"
    private static let trackIndexKey = "vitrine.downloader.track-index.v1"
    private static let activeLosslessProvidersKey = "vitrine.downloader.active-lossless-providers.v1"

    private var manager: ExtensionManager?
    private var repository: ExtensionRepository?
    private var providerRepository: ExtensionRepository?
    private var downloadState: DownloadState?
    private var sourceDir = ""
    private var downloadDir = ""
    private var recent: [[String: String]] = []

    private override init() {
        recent = UserDefaults.standard.array(forKey: "vitrine.downloader.activity") as? [[String: String]] ?? []
        super.init()
    }

    private func error(_ message: String, code: Int = 1) -> NSError {
        NSError(domain: "VitrineDownloader", code: code, userInfo: [NSLocalizedDescriptionKey: message])
    }

    private func locations() throws -> (sources: URL, data: URL, cache: URL, downloads: URL) {
        let support = try FileManager.default.url(for: .applicationSupportDirectory, in: .userDomainMask, appropriateFor: nil, create: true)
        let documents = try FileManager.default.url(for: .documentDirectory, in: .userDomainMask, appropriateFor: nil, create: true)
        let root = support.appendingPathComponent("Vitrine/Downloader", isDirectory: true)
        let sources = root.appendingPathComponent("Extensions", isDirectory: true)
        let data = root.appendingPathComponent("Data", isDirectory: true)
        let cache = root.appendingPathComponent("RegistryCache", isDirectory: true)
        let downloads = documents.appendingPathComponent("Vitrine Downloads", isDirectory: true)
        for url in [root, sources, data, cache, downloads] {
            try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true, attributes: nil)
        }
        return (sources, data, cache, downloads)
    }

    private func masterKey() throws -> String {
        let service = (Bundle.main.bundleIdentifier ?? "com.spotify.client") + ".vitrine.downloader"
        let account = "extension-runtime-master-key"
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
            kSecReturnData as String: true,
            kSecMatchLimit as String: kSecMatchLimitOne
        ]
        var found: CFTypeRef?
        let status = SecItemCopyMatching(query as CFDictionary, &found)
        if status == errSecSuccess, let data = found as? Data, data.count == 32 {
            return data.base64EncodedString()
        }
        guard status == errSecItemNotFound else {
            throw error("Cannot read the extension key from Keychain.", code: Int(status))
        }
        var bytes = Data(count: 32)
        let randomStatus = bytes.withUnsafeMutableBytes {
            SecRandomCopyBytes(kSecRandomDefault, $0.count, $0.baseAddress!)
        }
        guard randomStatus == errSecSuccess else { throw error("Cannot generate the extension key.", code: Int(randomStatus)) }
        let add: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
            kSecAttrAccessible as String: kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly,
            kSecValueData as String: bytes
        ]
        let addStatus = SecItemAdd(add as CFDictionary, nil)
        guard addStatus == errSecSuccess || addStatus == errSecDuplicateItem else {
            throw error("Cannot save the extension key to Keychain.", code: Int(addStatus))
        }
        return bytes.base64EncodedString()
    }

    private func start() throws {
        if manager != nil { return }
        let dirs = try locations()
        let nativeManager = try ExtensionManager(
            sourceDirectory: dirs.sources.path,
            dataDirectory: dirs.data.path,
            masterKey: try masterKey(),
            // Extension manifests enforce minAppVersion, so this must be a numeric SpotiFLAC-compatible version.
            appVersion: "5.2.7",
            timeoutMs: 30_000
        )
        let env = nativeManager.environment()
        try env.setAllowedDownloadDirectories(directories: [dirs.downloads.path])
        let nativeRepository = try ExtensionRepository(manager: nativeManager, cacheDirectory: dirs.cache.path)
        // Keep the user's extension catalog separate. This pinned provider registry supplies the
        // Spotify URL resolver and YouTube Music download provider required by the player action.
        let providerCache = dirs.cache.appendingPathComponent("RequiredProviders", isDirectory: true)
        try FileManager.default.createDirectory(at: providerCache, withIntermediateDirectories: true, attributes: nil)
        let nativeProviderRepository = try ExtensionRepository(manager: nativeManager, cacheDirectory: providerCache.path)
        do {
            try nativeProviderRepository.setRegistryUrl(url: Self.providerRegistryURL)
        } catch {
            NSLog("[VitrineDownloader] Provider registry is temporarily unavailable: %@", error.localizedDescription)
        }
        let savedURL = UserDefaults.standard.string(forKey: "vitrine.downloader.repository") ?? ""
        let currentURL = (try? nativeRepository.registryUrl()) ?? ""
        if currentURL.isEmpty && !savedURL.isEmpty {
            try nativeRepository.setRegistryUrl(url: savedURL)
        }
        let loadReport = try nativeManager.loadAll()
        if let data = loadReport.data(using: .utf8),
           let report = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
           let errors = report["errors"] as? [String], !errors.isEmpty {
            NSLog("[VitrineDownloader] Extension load warnings: %@", errors.joined(separator: " | "))
        }

        // Repair extensions disabled by the first build's invalid non-semver appVersion.
        let enableMigrationKey = "vitrine.downloader.enable-migration.v1"
        if !UserDefaults.standard.bool(forKey: enableMigrationKey),
           let raw = try? nativeManager.installed(),
           let data = raw.data(using: .utf8),
           let entries = (try? JSONSerialization.jsonObject(with: data)) as? [[String: Any]] {
            for entry in entries {
                guard let id = entry["id"] as? String,
                      (entry["enabled"] as? Bool) == false else { continue }
                do {
                    try nativeManager.setEnabled(extensionId: id, enabled: true)
                    NSLog("[VitrineDownloader] Re-enabled compatible extension after version fix: %@", id)
                } catch {
                    NSLog("[VitrineDownloader] Could not re-enable %@: %@", id, error.localizedDescription)
                }
            }
            UserDefaults.standard.set(true, forKey: enableMigrationKey)
        }

        manager = nativeManager
        repository = nativeRepository
        providerRepository = nativeProviderRepository
        sourceDir = dirs.sources.path
        downloadDir = dirs.downloads.path
        lock.lock()
        downloadState = env.downloadState()
        lock.unlock()
    }

    private func update(_ id: String, _ title: String, _ state: String, _ detail: String) {
        lock.lock()
        recent.removeAll { $0["id"] == id }
        recent.insert(["id": id, "title": title, "state": state, "detail": detail], at: 0)
        if recent.count > 40 { recent.removeLast(recent.count - 40) }
        UserDefaults.standard.set(recent, forKey: "vitrine.downloader.activity")
        lock.unlock()
        DispatchQueue.main.async {
            NotificationCenter.default.post(name: SGDownloaderChanged, object: self)
        }
    }

    private func spotifyTrackID(_ raw: String) -> String? {
        let value = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        if value.hasPrefix("spotify:track:") { return String(value.dropFirst("spotify:track:".count)) }
        if let url = URL(string: value), url.host?.lowercased() == "open.spotify.com" {
            let parts = url.pathComponents.filter { $0 != "/" }
            if parts.count >= 2 && parts[0] == "track" { return parts[1] }
        }
        if value.count == 22 && value.unicodeScalars.allSatisfy({ CharacterSet.alphanumerics.contains($0) }) {
            return value
        }
        return nil
    }

    private func installedEntries(_ manager: ExtensionManager) throws -> [[String: Any]] {
        let raw = try manager.installed()
        guard let data = raw.data(using: .utf8),
              let entries = (try? JSONSerialization.jsonObject(with: data)) as? [[String: Any]] else {
            throw error("Could not inspect installed extensions.")
        }
        return entries
    }

    private func prepareProvider(_ id: String, manager: ExtensionManager) throws {
        let entries = try installedEntries(manager)
        if let entry = entries.first(where: {
            let value = (($0["id"] as? String) ?? ($0["name"] as? String) ?? "")
            return value.caseInsensitiveCompare(id) == .orderedSame
        }) {
            let installedID = (entry["id"] as? String) ?? id
            let enabled = entry["enabled"] as? Bool ?? false
            let message = (entry["error_message"] as? String) ?? ""
            if enabled && message.isEmpty { return }
            try manager.setEnabled(extensionId: installedID, enabled: true)
            NSLog("[VitrineDownloader] Enabled provider: %@", installedID)
            return
        }

        guard let providerRepository else {
            throw error("The provider registry is unavailable; missing extension \(id) cannot be installed.")
        }
        let package = try providerRepository.download(extensionId: id, destinationDirectory: sourceDir)
        let installedJSON = try manager.install(packagePath: package)
        guard let data = installedJSON.data(using: .utf8),
              let installed = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
              let installedID = installed["id"] as? String else {
            throw error("The \(id) package installed without returning its extension ID.")
        }
        try manager.setEnabled(extensionId: installedID, enabled: true)
        NSLog("[VitrineDownloader] Installed and enabled provider: %@", installedID)
    }

    private func ensureRequiredProviders(manager: ExtensionManager, forPlaylist: Bool = false) throws {
        // Spotify Web is the required URL/metadata resolver. Download providers are independent:
        // one failing installation must not prevent the other lossless source from working.
        do {
            try prepareProvider(Self.requiredMetadataProviderID, manager: manager)
        } catch {
            throw self.error("Could not prepare Spotify Web resolver: \(error.localizedDescription)")
        }

        var available: [String] = []
        var providerErrors: [String] = []
        for id in Self.losslessProviderIDs {
            do {
                try prepareProvider(id, manager: manager)
                let entries = try installedEntries(manager)
                let active = entries.contains {
                    let installedID = (($0["id"] as? String) ?? ($0["name"] as? String) ?? "")
                    return installedID.caseInsensitiveCompare(id) == .orderedSame
                        && ($0["enabled"] as? Bool ?? false)
                        && (($0["error_message"] as? String) ?? "").isEmpty
                }
                if active { available.append(id) }
                else { providerErrors.append("\(id) was installed but is not active") }
            } catch {
                providerErrors.append("\(id): \(error.localizedDescription)")
                NSLog("[VitrineDownloader] Optional lossless provider unavailable %@: %@", id, error.localizedDescription)
            }
        }

        guard !available.isEmpty else {
            let detail = providerErrors.joined(separator: " · ")
            throw self.error("No lossless download provider is ready. \(detail)")
        }

        let preferenceKey = forPlaylist ? Self.playlistProviderKey : Self.singleProviderKey
        let requested = UserDefaults.standard.string(forKey: preferenceKey) ?? "tidal-web"
        let preferred = available.contains(requested) ? requested : available[0]
        UserDefaults.standard.set(available, forKey: Self.activeLosslessProvidersKey)
        let ordered = [preferred] + available.filter { $0 != preferred }
        try manager.setProviderPriority(kind: "download", ids: ordered)
        try manager.setProviderPriority(kind: "metadata", ids: [Self.requiredMetadataProviderID])
        NSLog("[VitrineDownloader] %@ lossless provider order: %@",
              forPlaylist ? "Playlist" : "Single-track", ordered.joined(separator: " -> "))
    }

    private func selectedProvider(forPlaylist: Bool) -> String {
        let key = forPlaylist ? Self.playlistProviderKey : Self.singleProviderKey
        let value = UserDefaults.standard.string(forKey: key) ?? "tidal-web"
        let valid = ["tidal-web", "deezer"].contains(value) ? value : "tidal-web"
        let active = UserDefaults.standard.stringArray(forKey: Self.activeLosslessProvidersKey) ?? []
        return active.contains(valid) ? valid : (active.first ?? valid)
    }

    private func selectedQuality() -> String {
        let value = UserDefaults.standard.string(forKey: Self.qualityKey) ?? "HI_RES_LOSSLESS"
        return ["HI_RES_LOSSLESS", "LOSSLESS"].contains(value) ? value : "HI_RES_LOSSLESS"
    }

    private func providerDisplayName(_ id: String) -> String {
        switch id {
        case "tidal-web": return "TIDAL"
        case "deezer": return "Deezer"
        default: return id
        }
    }

    private func trackIndex() -> [String: [String: String]] {
        UserDefaults.standard.dictionary(forKey: Self.trackIndexKey) as? [String: [String: String]] ?? [:]
    }

    private func recordDownloadedTrack(_ id: String, title: String, artist: String, album: String, file: URL) {
        lock.lock()
        var index = trackIndex()
        index[id] = [
            "path": file.path,
            "title": title,
            "artist": artist,
            "album": album,
            "fileName": file.lastPathComponent
        ]
        UserDefaults.standard.set(index, forKey: Self.trackIndexKey)
        lock.unlock()
    }

    private func indexedFile(forTrackID id: String) -> URL? {
        guard let entry = trackIndex()[id], let path = entry["path"] else { return nil }
        let file = URL(fileURLWithPath: path)
        return FileManager.default.fileExists(atPath: file.path) ? file : nil
    }

    @objc(isTrackDownloadedURI:)
    public func isTrackDownloadedURI(_ uri: String) -> Bool {
        guard let id = spotifyTrackID(uri) else { return false }
        return indexedFile(forTrackID: id) != nil
    }

    @objc(localFileURLForTrackURI:)
    public func localFileURLForTrackURI(_ uri: String) -> URL? {
        guard let id = spotifyTrackID(uri) else { return nil }
        return indexedFile(forTrackID: id)
    }


    private func isVerificationRequired(_ result: [String: Any]?, raw: String) -> Bool {
        let kind = (result?["error_type"] as? String ?? "").lowercased()
        if kind == "verification_required" || kind == "verify_required" { return true }
        let message = [
            result?["error"] as? String ?? "",
            result?["error_message"] as? String ?? "",
            result?["message"] as? String ?? "",
            raw
        ].joined(separator: " ").lowercased()
        return message.contains("verification_required")
            || message.contains("verify_required")
            || message.contains("verification required before download")
            || message.contains("needs signed-session verification")
    }

    /// Completes the upstream SpotiFLAC signed-session challenge for one provider.
    /// The callback is state-checked by the Rust AuthRegistry before the grant is accepted.
    private func completeProviderVerification(
        manager: ExtensionManager,
        providerID: String,
        progress: ((String?, Bool, Bool) -> Void)?
    ) throws {
        let pendingJSON = try manager.getExtensionPendingAuthJson(extensionId: providerID)
        guard let pendingData = pendingJSON.data(using: .utf8),
              let pending = try? JSONSerialization.jsonObject(with: pendingData) as? [String: Any],
              let authString = pending["auth_url"] as? String,
              let authURL = URL(string: authString),
              authURL.scheme?.lowercased() == "https" else {
            throw error("No valid verification page was returned by \(providerDisplayName(providerID)). Retry the download; the provider may have expired its challenge.")
        }

        guard let callbackString = pending["callback_url"] as? String,
              let callbackTemplate = URL(string: callbackString),
              let callbackScheme = callbackTemplate.scheme,
              !callbackScheme.isEmpty else {
            throw error("The \(providerDisplayName(providerID)) verification challenge did not provide a callback URL.")
        }

        emitProgress("Opening \(providerDisplayName(providerID)) security verification…", to: progress)
        let semaphore = DispatchSemaphore(value: 0)
        let callbackLock = NSLock()
        var receivedCallback: URL?
        var callbackError: Error?

        SGDownloaderVerificationSession.shared.start(
            url: authURL,
            callbackScheme: callbackScheme
        ) { callbackURL, sessionError in
            callbackLock.lock()
            receivedCallback = callbackURL
            callbackError = sessionError
            callbackLock.unlock()
            semaphore.signal()
        }

        guard semaphore.wait(timeout: .now() + 180) == .success else {
            SGDownloaderVerificationSession.shared.cancel()
            throw error("\(providerDisplayName(providerID)) verification timed out. Complete the security check and try again.")
        }

        callbackLock.lock()
        let callbackURL = receivedCallback
        let sessionError = callbackError
        callbackLock.unlock()

        if let sessionError {
            throw error("\(providerDisplayName(providerID)) verification was not completed: \(sessionError.localizedDescription)")
        }
        guard let callbackURL,
              callbackURL.scheme?.caseInsensitiveCompare(callbackScheme) == .orderedSame else {
            throw error("\(providerDisplayName(providerID)) did not return a valid verification callback.")
        }

        let callbackHost = (callbackURL.host ?? "").lowercased()
        guard callbackHost == "session-grant" else {
            throw error("Unexpected \(providerDisplayName(providerID)) callback route: \(callbackHost.isEmpty ? callbackURL.absoluteString : callbackHost)")
        }

        let queryItems = URLComponents(url: callbackURL, resolvingAgainstBaseURL: false)?.queryItems ?? []
        let state = queryItems.first { $0.name == "state" }?.value?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let grant = (
            queryItems.first { $0.name == "grant" }?.value
                ?? queryItems.first { $0.name == "code" }?.value
                ?? ""
        ).trimmingCharacters(in: .whitespacesAndNewlines)
        guard !state.isEmpty, !grant.isEmpty else {
            throw error("\(providerDisplayName(providerID)) returned an incomplete verification callback.")
        }

        let environment = manager.environment()
        let resolvedID = try environment.resolveCallbackState(state: state)
        guard resolvedID.caseInsensitiveCompare(providerID) == .orderedSame else {
            throw error("The verification callback belongs to \(resolvedID), not \(providerID).")
        }
        try environment.setSessionGrant(extensionId: resolvedID, grant: grant)

        let actionResponse = try manager.invokeAction(extensionId: resolvedID, action: "completeGrant")
        guard let actionData = actionResponse.data(using: .utf8),
              let actionResult = try? JSONSerialization.jsonObject(with: actionData) as? [String: Any],
              actionResult["success"] as? Bool == true else {
            let detail = (try? JSONSerialization.jsonObject(with: Data(actionResponse.utf8)) as? [String: Any])?["error"] as? String
                ?? String(actionResponse.prefix(220))
            throw error("\(providerDisplayName(providerID)) rejected the verification grant: \(detail)")
        }

        emitProgress("\(providerDisplayName(providerID)) verified · retrying download…", to: progress)
    }

    private func actionableDownloadError(_ message: String) -> String {
        if message.localizedCaseInsensitiveContains("no extension found to handle URL") {
            return "Spotify Web could not resolve this Spotify link. The required resolver must be installed and enabled; check the extension registry connection, then retry. Details: \(message)"
        }
        return message
    }

    private func emitProgress(
        _ message: String,
        success: Bool = false,
        finished: Bool = false,
        to handler: ((String?, Bool, Bool) -> Void)?
    ) {
        guard let handler else { return }
        DispatchQueue.main.async { handler(message, success, finished) }
    }

    private func enqueue(
        _ track: [String: Any],
        manager: ExtensionManager,
        itemID suppliedItemID: String? = nil,
        service: String? = nil,
        quality: String? = nil,
        allowFallback: Bool = true,
        progress: ((String?, Bool, Bool) -> Void)? = nil
    ) {
        let itemID = suppliedItemID ?? UUID().uuidString
        let rawID = (track["spotify_id"] as? String) ?? (track["spotify_uri"] as? String) ?? (track["id"] as? String) ?? ""
        guard let spotifyID = spotifyTrackID(rawID) else {
            update(itemID, (track["name"] as? String) ?? "Track", "Failed", "The URL handler did not return a Spotify track ID.")
            return
        }
        let title = (track["name"] as? String) ?? (track["track_name"] as? String) ?? "Unknown track"
        let artist: String
        if let value = track["artists"] as? String { artist = value }
        else if let values = track["artists"] as? [[String: Any]] {
            artist = values.compactMap { $0["name"] as? String }.joined(separator: ", ")
        } else { artist = (track["artist_name"] as? String) ?? "" }
        let album = (track["album_name"] as? String) ?? ""
        let cover = (track["cover_url"] as? String) ?? ""
        let duration = (track["duration_ms"] as? NSNumber)?.int64Value ?? 0
        let provider = service ?? selectedProvider(forPlaylist: false)
        let requestQuality = quality ?? selectedQuality()
        let providerName = providerDisplayName(provider)
        update(itemID, title, "Queued", "Waiting for \(providerName) · lossless quality…")
        emitProgress("Queued · \(providerName) selected", to: progress)
        downloadQueue.async {
            self.update(itemID, title, "Downloading", "Downloading with \(providerName)…")
            self.emitProgress("Downloading with \(providerName)…", to: progress)
            let request: [String: Any] = [
                "spotify_id": spotifyID, "track_name": title, "artist_name": artist,
                "album_name": album, "cover_url": cover, "duration_ms": duration,
                "output_dir": self.downloadDir, "item_id": itemID,
                "service": provider, "quality": requestQuality,
                "embed_metadata": true, "use_extensions": true, "use_fallback": allowFallback,
                "network_concurrency_limit": 2
            ]
            do {
                let data = try JSONSerialization.data(withJSONObject: request, options: [.sortedKeys])
                let requestJSON = String(data: data, encoding: .utf8) ?? "{}"
                var raw = try manager.downloadByStrategy(requestJson: requestJSON)
                var resultData = raw.data(using: .utf8) ?? Data()
                var result = (try? JSONSerialization.jsonObject(with: resultData)) as? [String: Any]

                // SpotiFLAC reports signed-session challenges as a structured
                // verification_required result. Complete that provider's browser
                // challenge once, then retry the exact same download request.
                if self.isVerificationRequired(result, raw: raw) {
                    let challengeProvider = (result?["service"] as? String)
                        ?? (result?["provider_id"] as? String)
                        ?? provider
                    guard Self.losslessProviderIDs.contains(challengeProvider) else {
                        throw self.error("The download requires verification for an unknown provider: \(challengeProvider)")
                    }
                    self.update(itemID, title, "Verification Required", "Complete the \(self.providerDisplayName(challengeProvider)) security check…")
                    try self.completeProviderVerification(
                        manager: manager,
                        providerID: challengeProvider,
                        progress: progress
                    )
                    raw = try manager.downloadByStrategy(requestJson: requestJSON)
                    resultData = raw.data(using: .utf8) ?? Data()
                    result = (try? JSONSerialization.jsonObject(with: resultData)) as? [String: Any]
                }

                if self.isVerificationRequired(result, raw: raw) {
                    let message = "\(providerName) still requires verification after the security check. The provider may have rejected this session; try again later or select the other lossless provider."
                    self.update(itemID, title, "Failed", message)
                    self.emitProgress("Failed · \(message)", success: false, finished: true, to: progress)
                    return
                }

                let ok = result?["success"] as? Bool ?? false
                let savedPath = (result?["file_path"] as? String) ?? (result?["path"] as? String) ?? ""
                let savedURL = savedPath.hasPrefix("file://")
                    ? URL(string: savedPath)
                    : (savedPath.isEmpty ? nil : URL(fileURLWithPath: savedPath))
                let fileExists = savedURL.map { FileManager.default.fileExists(atPath: $0.path) } ?? false

                if ok && fileExists, let savedURL {
                    self.recordDownloadedTrack(spotifyID, title: title, artist: artist, album: album, file: savedURL)
                    let detail = "Saved as \(savedURL.pathExtension.uppercased()) · \(savedURL.lastPathComponent)"
                    self.update(itemID, title, "Completed", detail)
                    self.emitProgress("Downloaded · \(savedURL.lastPathComponent)", success: true, finished: true, to: progress)
                } else {
                    let message = (result?["error"] as? String)
                        ?? (result?["error_message"] as? String)
                        ?? (result?["message"] as? String)
                        ?? (ok ? "The engine reported success but no audio file was found in Vitrine Downloads. Path: \(savedPath)" : raw)
                    self.update(itemID, title, "Failed", message)
                    self.emitProgress("Failed · \(message)", success: false, finished: true, to: progress)
                }
            } catch {
                self.update(itemID, title, "Failed", error.localizedDescription)
                self.emitProgress("Failed · \(error.localizedDescription)", success: false, finished: true, to: progress)
            }
        }
    }

    @objc(queueTrackWithURI:title:artist:album:durationMs:progress:)
    public func queueTrack(
        uri: String,
        title: String,
        artist: String,
        album: String,
        durationMs: Int64,
        progress: @escaping (String?, Bool, Bool) -> Void
    ) {
        engineQueue.async {
            let activityID = UUID().uuidString
            self.update(activityID, title, "Preparing", "Checking installed download extensions…")
            self.emitProgress("Preparing download extensions…", to: progress)
            do {
                try self.start()
                guard let manager = self.manager, let id = self.spotifyTrackID(uri) else {
                    let message = "No Spotify track is currently playing."
                    self.update(activityID, title, "Failed", message)
                    self.emitProgress(message, success: false, finished: true, to: progress)
                    return
                }
                try self.ensureRequiredProviders(manager: manager)
                self.enqueue(
                    ["spotify_id": id, "name": title, "artists": artist, "album_name": album, "duration_ms": durationMs],
                    manager: manager,
                    itemID: activityID,
                    service: self.selectedProvider(forPlaylist: false),
                    quality: self.selectedQuality(),
                    progress: progress
                )
            } catch {
                let message = self.actionableDownloadError(error.localizedDescription)
                self.update(activityID, title, "Failed", message)
                self.emitProgress("Failed · \(message)", success: false, finished: true, to: progress)
            }
        }
    }

    @objc(queuePlaylistWithURI:title:)
    public func queuePlaylist(uri: String, title: String) {
        engineQueue.async {
            let batchID = UUID().uuidString
            self.update(batchID, title, "Preparing", "Resolving the Spotify playlist…")
            do {
                try self.start()
                guard let manager = self.manager else { throw self.error("Downloader is unavailable.") }
                // The Spotify URL resolver must be prepared before handleUrlJson, but the
                // playlist-specific download provider is selected only after the playlist resolves.
                try self.prepareProvider(Self.requiredMetadataProviderID, manager: manager)
                let raw = try manager.handleUrlJson(url: uri)
                guard let data = raw.data(using: .utf8),
                      let result = try JSONSerialization.jsonObject(with: data) as? [String: Any] else {
                    throw self.error("Spotify Web returned invalid playlist metadata.")
                }
                if result["success"] as? Bool == false {
                    throw self.error((result["error"] as? String) ?? "Spotify could not resolve this playlist.")
                }
                let tracks = (result["tracks"] as? [[String: Any]])
                    ?? (result["track_list"] as? [[String: Any]])
                    ?? ((result["playlist"] as? [String: Any])?["tracks"] as? [[String: Any]])
                    ?? []
                guard !tracks.isEmpty else {
                    throw self.error("Spotify Web returned no playable tracks for this playlist.")
                }
                let playlistName = (result["name"] as? String)
                    ?? ((result["playlist_info"] as? [String: Any])?["name"] as? String)
                    ?? title
                try self.ensureRequiredProviders(manager: manager, forPlaylist: true)
                let provider = self.selectedProvider(forPlaylist: true)
                let quality = self.selectedQuality()
                let providerName = self.providerDisplayName(provider)
                self.update(batchID, playlistName, "Queued", "\(tracks.count) tracks · \(providerName) · maximum available lossless")
                NSLog("[VitrineDownloader] Queued playlist %@ with %lu tracks via %@", playlistName, tracks.count, provider)
                for track in tracks {
                    self.enqueue(track, manager: manager, service: provider, quality: quality, allowFallback: false)
                }
            } catch {
                self.update(batchID, title, "Failed", self.actionableDownloadError(error.localizedDescription))
            }
        }
    }

    func downloadURL(_ url: String, completion: @escaping (String?) -> Void) {
        engineQueue.async {
            do {
                try self.start()
                guard let manager = self.manager else { throw self.error("Downloader is unavailable.") }
                try self.ensureRequiredProviders(manager: manager)
                let raw = try manager.handleUrlJson(url: url)
                guard let data = raw.data(using: .utf8),
                      let json = try JSONSerialization.jsonObject(with: data) as? [String: Any] else {
                    throw self.error("The link extension returned invalid metadata.")
                }
                let tracks: [[String: Any]]
                if let track = json["track"] as? [String: Any] { tracks = [track] }
                else if let list = json["tracks"] as? [[String: Any]] { tracks = list }
                else if let list = json["track_list"] as? [[String: Any]] { tracks = list }
                else if let artist = json["artist"] as? [String: Any], let list = artist["top_tracks"] as? [[String: Any]] { tracks = list }
                else { tracks = [] }
                guard !tracks.isEmpty else { throw self.error("The link handler returned no tracks.") }
                let playlist = (json["type"] as? String) == "playlist"
                try self.ensureRequiredProviders(manager: manager, forPlaylist: playlist)
                let provider = self.selectedProvider(forPlaylist: playlist)
                let quality = self.selectedQuality()
                tracks.forEach {
                    self.enqueue($0, manager: manager, service: provider, quality: quality, allowFallback: !playlist)
                }
                DispatchQueue.main.async { completion(nil) }
            } catch {
                let message = self.actionableDownloadError(error.localizedDescription)
                DispatchQueue.main.async { completion(message) }
            }
        }
    }

    func connectRepository(_ url: String, completion: @escaping (String?, String?) -> Void) {
        engineQueue.async {
            do {
                try self.start()
                guard let repository = self.repository else { throw self.error("Repository manager is unavailable.") }
                try repository.setRegistryUrl(url: url)
                let list = try repository.extensions(forceRefresh: true)
                UserDefaults.standard.set(url, forKey: "vitrine.downloader.repository")
                DispatchQueue.main.async { completion(list, nil) }
            } catch { DispatchQueue.main.async { completion(nil, error.localizedDescription) } }
        }
    }

    func refreshExtensions(completion: @escaping (String?, String?, String?) -> Void) {
        engineQueue.async {
            do {
                try self.start()
                guard let manager = self.manager, let repository = self.repository else { throw self.error("Extension manager is unavailable.") }
                do {
                    try self.ensureRequiredProviders(manager: manager)
                } catch {
                    NSLog("[VitrineDownloader] Provider setup warning while opening Extensions: %@", error.localizedDescription)
                }
                let installed = try manager.installed()
                let url = (try? repository.registryUrl()) ?? ""
                let catalog = url.isEmpty ? "[]" : try repository.extensions(forceRefresh: false)
                DispatchQueue.main.async { completion(installed, catalog, nil) }
            } catch { DispatchQueue.main.async { completion(nil, nil, error.localizedDescription) } }
        }
    }

    func installExtension(_ id: String, completion: @escaping (String?) -> Void) {
        engineQueue.async {
            do {
                try self.start()
                guard let manager = self.manager, let repository = self.repository else { throw self.error("Extension manager is unavailable.") }
                let package = try repository.download(extensionId: id, destinationDirectory: self.sourceDir)
                let installedJSON = try manager.install(packagePath: package)
                guard let data = installedJSON.data(using: .utf8),
                      let installed = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
                      let installedID = installed["id"] as? String else {
                    throw self.error("The extension package installed, but the engine did not return its extension ID.")
                }
                // Use the manifest ID (which may differ from the registry listing ID) and start the
                // provider immediately after installation.
                try manager.setEnabled(extensionId: installedID, enabled: true)
                DispatchQueue.main.async { completion(nil) }
            } catch { DispatchQueue.main.async { completion(error.localizedDescription) } }
        }
    }

    func setExtensionEnabled(_ id: String, enabled: Bool, completion: @escaping (String?) -> Void) {
        engineQueue.async {
            do {
                try self.start()
                guard let manager = self.manager else { throw self.error("Extension manager is unavailable.") }
                try manager.setEnabled(extensionId: id, enabled: enabled)
                DispatchQueue.main.async { completion(nil) }
            } catch { DispatchQueue.main.async { completion(error.localizedDescription) } }
        }
    }

    func removeExtension(_ id: String, completion: @escaping (String?) -> Void) {
        engineQueue.async {
            do {
                try self.start()
                guard let manager = self.manager else { throw self.error("Extension manager is unavailable.") }
                try manager.remove(extensionId: id)
                DispatchQueue.main.async { completion(nil) }
            } catch { DispatchQueue.main.async { completion(error.localizedDescription) } }
        }
    }

    func listDownloadedFiles(completion: @escaping ([URL], String?) -> Void) {
        engineQueue.async {
            do {
                try self.start()
                let root = URL(fileURLWithPath: self.downloadDir, isDirectory: true)
                guard let enumerator = FileManager.default.enumerator(
                    at: root,
                    includingPropertiesForKeys: [.isRegularFileKey, .fileSizeKey, .contentModificationDateKey],
                    options: [.skipsHiddenFiles]
                ) else {
                    throw self.error("The Vitrine Downloads folder could not be read.")
                }
                let audioExtensions: Set<String> = ["flac", "m4a", "mp3", "aac", "ogg", "opus", "wav", "aiff", "alac"]
                var files: [URL] = []
                for case let file as URL in enumerator {
                    guard audioExtensions.contains(file.pathExtension.lowercased()) else { continue }
                    let values = try? file.resourceValues(forKeys: [.isRegularFileKey])
                    if values?.isRegularFile == true { files.append(file) }
                }
                files.sort {
                    let a = (try? $0.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate) ?? .distantPast
                    let b = (try? $1.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate) ?? .distantPast
                    return a > b
                }
                DispatchQueue.main.async { completion(files, nil) }
            } catch {
                DispatchQueue.main.async { completion([], error.localizedDescription) }
            }
        }
    }

    func deleteDownloadedFile(_ file: URL, completion: @escaping (String?) -> Void) {
        engineQueue.async {
            do {
                try self.start()
                let root = URL(fileURLWithPath: self.downloadDir, isDirectory: true).standardizedFileURL
                let target = file.standardizedFileURL
                let prefix = root.path.hasSuffix("/") ? root.path : root.path + "/"
                guard target.path.hasPrefix(prefix) else {
                    throw self.error("Refusing to delete a file outside Vitrine Downloads.")
                }
                try FileManager.default.removeItem(at: target)
                self.lock.lock()
                var index = self.trackIndex()
                index = index.filter { $0.value["path"] != target.path }
                UserDefaults.standard.set(index, forKey: Self.trackIndexKey)
                self.lock.unlock()
                DispatchQueue.main.async { completion(nil) }
            } catch {
                DispatchQueue.main.async { completion(error.localizedDescription) }
            }
        }
    }

    func installedSnapshot() -> [[String: String]] {
        lock.lock()
        defer { lock.unlock() }
        return recent
    }

    func progressJSON() -> String {
        lock.lock()
        let state = downloadState
        lock.unlock()
        return (try? state?.allProgress()) ?? "{\"items\":{}}"
    }

    func savedRepositoryURL() -> String {
        UserDefaults.standard.string(forKey: "vitrine.downloader.repository") ?? ""
    }
}

private final class SGDownloaderLibraryController: UITableViewController {
    private let bridge = SGDownloaderBridge.shared()
    private var files: [URL] = []
    private var observer: NSObjectProtocol?

    init() {
        super.init(style: .insetGrouped)
    }

    required init?(coder: NSCoder) {
        super.init(coder: coder)
    }

    override func viewDidLoad() {
        super.viewDidLoad()
        title = "Downloaded songs"
        overrideUserInterfaceStyle = .dark
        tableView.backgroundColor = UIColor(white: 0.055, alpha: 1)
        tableView.separatorColor = UIColor(white: 1, alpha: 0.1)
        tableView.rowHeight = 68
        tableView.register(UITableViewCell.self, forCellReuseIdentifier: "downloaded-file")
        navigationItem.rightBarButtonItem = UIBarButtonItem(
            title: "Refresh", style: .plain, target: self, action: #selector(reloadFiles)
        )
        let refresh = UIRefreshControl()
        refresh.addTarget(self, action: #selector(reloadFiles), for: .valueChanged)
        refreshControl = refresh
        observer = NotificationCenter.default.addObserver(
            forName: SGDownloaderChanged, object: bridge, queue: .main
        ) { [weak self] _ in self?.reloadFiles() }
        reloadFiles()
    }

    deinit {
        if let observer { NotificationCenter.default.removeObserver(observer) }
    }

    @objc private func reloadFiles() {
        bridge.listDownloadedFiles { [weak self] files, error in
            guard let self else { return }
            self.files = files
            self.tableView.reloadData()
            self.refreshControl?.endRefreshing()
            if files.isEmpty {
                let label = UILabel()
                label.textAlignment = .center
                label.numberOfLines = 0
                label.textColor = .secondaryLabel
                label.text = error.map { "Could not read Vitrine Downloads.\n\($0)" }
                    ?? "No downloaded songs yet.\nUse Download track in the player menu to save a song here."
                label.font = .preferredFont(forTextStyle: .body)
                self.tableView.backgroundView = label
            } else {
                self.tableView.backgroundView = nil
            }
        }
    }

    override func tableView(_ tableView: UITableView, numberOfRowsInSection section: Int) -> Int {
        files.count
    }

    override func tableView(_ tableView: UITableView, cellForRowAt indexPath: IndexPath) -> UITableViewCell {
        let cell = tableView.dequeueReusableCell(withIdentifier: "downloaded-file", for: indexPath)
        let file = files[indexPath.row]
        let values = try? file.resourceValues(forKeys: [.fileSizeKey, .contentModificationDateKey])
        let size = values?.fileSize ?? 0
        let date = values?.contentModificationDate
        let sizeText = ByteCountFormatter.string(fromByteCount: Int64(size), countStyle: .file)
        let dateText = date.map { DateFormatter.localizedString(from: $0, dateStyle: .medium, timeStyle: .short) } ?? ""
        var content = cell.defaultContentConfiguration()
        content.text = file.deletingPathExtension().lastPathComponent
        content.secondaryText = [sizeText, dateText].filter { !$0.isEmpty }.joined(separator: " · ")
        content.image = UIImage(systemName: "waveform")
        content.imageProperties.tintColor = .systemGreen
        cell.contentConfiguration = content
        cell.accessoryType = .disclosureIndicator
        cell.backgroundColor = UIColor(white: 0.09, alpha: 1)
        return cell
    }

    override func tableView(_ tableView: UITableView, didSelectRowAt indexPath: IndexPath) {
        tableView.deselectRow(at: indexPath, animated: true)
        share(files[indexPath.row])
    }

    override func tableView(
        _ tableView: UITableView,
        trailingSwipeActionsConfigurationForRowAt indexPath: IndexPath
    ) -> UISwipeActionsConfiguration? {
        let file = files[indexPath.row]
        let remove = UIContextualAction(style: .destructive, title: "Delete") { [weak self] _, _, done in
            guard let self else { done(false); return }
            self.bridge.deleteDownloadedFile(file) { error in
                if let error {
                    let alert = UIAlertController(title: "Could Not Delete", message: error, preferredStyle: .alert)
                    alert.addAction(UIAlertAction(title: "OK", style: .default))
                    self.present(alert, animated: true)
                }
                self.reloadFiles()
                done(error == nil)
            }
        }
        return UISwipeActionsConfiguration(actions: [remove])
    }

    private func share(_ file: URL) {
        let sheet = UIActivityViewController(activityItems: [file], applicationActivities: nil)
        if let popover = sheet.popoverPresentationController {
            popover.sourceView = view
            popover.sourceRect = CGRect(x: view.bounds.midX, y: view.bounds.midY, width: 1, height: 1)
        }
        present(sheet, animated: true)
    }
}

@objc(SGDownloaderPageFactory)
public final class SGDownloaderPageFactory: NSObject {
    @objc(makePage) public static func makePage() -> UIViewController { SGDownloaderSettingsController() }
    @objc(makeLibraryPage) public static func makeLibraryPage() -> UIViewController { SGDownloaderLibraryController() }
}

private final class SGDownloaderSettingsController: UIViewController, UITextFieldDelegate {
    private enum Tab: Int, CaseIterable {
        case download, quality, playlists, extensions, activity

        var title: String {
            switch self {
            case .download: return "Download"
            case .quality: return "Quality"
            case .playlists: return "Playlists"
            case .extensions: return "Extensions"
            case .activity: return "Activity"
            }
        }

        var symbol: String {
            switch self {
            case .download: return "arrow.down.circle"
            case .quality: return "waveform"
            case .playlists: return "music.note.list"
            case .extensions: return "puzzlepiece.extension"
            case .activity: return "clock.arrow.circlepath"
            }
        }
    }

    private let bridge = SGDownloaderBridge.shared()
    private let scroll = UIScrollView()
    private let content = UIStackView()
    private let tabsBar = UIVisualEffectView(effect: UIBlurEffect(style: .systemThinMaterialDark))
    private let tabsScroll = UIScrollView()
    private let tabsStack = UIStackView()
    private let link = UITextField()
    private let repo = UITextField()
    private let installed = UIStackView()
    private let catalog = UIStackView()
    private let activity = UIStackView()
    private let status = UILabel()
    private var tabButtons: [UIButton] = []
    private var selectedTab: Tab = .download
    private var observer: NSObjectProtocol?

    private let singleProviderKey = "vitrine.downloader.singleProvider"
    private let playlistProviderKey = "vitrine.downloader.playlistProvider"
    private let qualityKey = "vitrine.downloader.quality"

    override func viewDidLoad() {
        super.viewDidLoad()
        title = "Downloads"
        overrideUserInterfaceStyle = .dark
        view.backgroundColor = UIColor(white: 0.035, alpha: 1)
        repo.text = bridge.savedRepositoryURL()
        buildShell()
        observer = NotificationCenter.default.addObserver(
            forName: SGDownloaderChanged,
            object: bridge,
            queue: .main
        ) { [weak self] _ in
            self?.refreshActivity()
        }
        renderCurrentTab()
        refresh()
        refreshActivity()
    }

    deinit {
        if let observer { NotificationCenter.default.removeObserver(observer) }
    }

    private func buildShell() {
        tabsBar.translatesAutoresizingMaskIntoConstraints = false
        tabsBar.overrideUserInterfaceStyle = .dark
        tabsBar.layer.cornerRadius = 20
        tabsBar.clipsToBounds = true
        tabsBar.layer.borderWidth = 1
        tabsBar.layer.borderColor = UIColor.white.withAlphaComponent(0.09).cgColor

        tabsScroll.translatesAutoresizingMaskIntoConstraints = false
        tabsScroll.showsHorizontalScrollIndicator = false
        tabsStack.axis = .horizontal
        tabsStack.spacing = 6
        tabsStack.alignment = .fill
        tabsStack.translatesAutoresizingMaskIntoConstraints = false

        tabsBar.contentView.addSubview(tabsScroll)
        tabsScroll.addSubview(tabsStack)

        NSLayoutConstraint.activate([
            tabsScroll.leadingAnchor.constraint(equalTo: tabsBar.contentView.leadingAnchor, constant: 7),
            tabsScroll.trailingAnchor.constraint(equalTo: tabsBar.contentView.trailingAnchor, constant: -7),
            tabsScroll.topAnchor.constraint(equalTo: tabsBar.contentView.topAnchor, constant: 6),
            tabsScroll.bottomAnchor.constraint(equalTo: tabsBar.contentView.bottomAnchor, constant: -6),
            tabsStack.leadingAnchor.constraint(equalTo: tabsScroll.contentLayoutGuide.leadingAnchor),
            tabsStack.trailingAnchor.constraint(equalTo: tabsScroll.contentLayoutGuide.trailingAnchor),
            tabsStack.topAnchor.constraint(equalTo: tabsScroll.contentLayoutGuide.topAnchor),
            tabsStack.bottomAnchor.constraint(equalTo: tabsScroll.contentLayoutGuide.bottomAnchor),
            tabsStack.heightAnchor.constraint(equalTo: tabsScroll.frameLayoutGuide.heightAnchor)
        ])

        for tab in Tab.allCases {
            var config = UIButton.Configuration.tinted()
            config.title = tab.title
            config.image = UIImage(systemName: tab.symbol)
            config.imagePlacement = .top
            config.imagePadding = 4
            config.cornerStyle = .medium
            config.baseForegroundColor = .secondaryLabel
            let item = UIButton(configuration: config)
            item.tag = tab.rawValue
            item.titleLabel?.font = .systemFont(ofSize: 10, weight: .semibold)
            item.widthAnchor.constraint(equalToConstant: 70).isActive = true
            item.heightAnchor.constraint(equalToConstant: 54).isActive = true
            item.addAction(UIAction { [weak self] _ in
                guard let value = Tab(rawValue: item.tag) else { return }
                self?.selectTab(value)
            }, for: .touchUpInside)
            tabsStack.addArrangedSubview(item)
            tabButtons.append(item)
        }

        scroll.translatesAutoresizingMaskIntoConstraints = false
        scroll.alwaysBounceVertical = true
        scroll.contentInsetAdjustmentBehavior = .never
        content.axis = .vertical
        content.spacing = 14
        content.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(tabsBar)
        view.addSubview(scroll)
        scroll.addSubview(content)

        NSLayoutConstraint.activate([
            tabsBar.leadingAnchor.constraint(equalTo: view.safeAreaLayoutGuide.leadingAnchor, constant: 14),
            tabsBar.trailingAnchor.constraint(equalTo: view.safeAreaLayoutGuide.trailingAnchor, constant: -14),
            tabsBar.topAnchor.constraint(equalTo: view.safeAreaLayoutGuide.topAnchor, constant: 8),
            tabsBar.heightAnchor.constraint(equalToConstant: 66),

            scroll.leadingAnchor.constraint(equalTo: view.leadingAnchor),
            scroll.trailingAnchor.constraint(equalTo: view.trailingAnchor),
            scroll.topAnchor.constraint(equalTo: tabsBar.bottomAnchor, constant: 14),
            scroll.bottomAnchor.constraint(equalTo: view.bottomAnchor),

            content.leadingAnchor.constraint(equalTo: scroll.contentLayoutGuide.leadingAnchor, constant: 16),
            content.trailingAnchor.constraint(equalTo: scroll.contentLayoutGuide.trailingAnchor, constant: -16),
            content.topAnchor.constraint(equalTo: scroll.contentLayoutGuide.topAnchor, constant: 4),
            content.bottomAnchor.constraint(equalTo: scroll.contentLayoutGuide.bottomAnchor, constant: -24),
            content.widthAnchor.constraint(equalTo: scroll.frameLayoutGuide.widthAnchor, constant: -32)
        ])
        updateTabButtons()
    }

    private func selectTab(_ tab: Tab) {
        guard selectedTab != tab else { return }
        selectedTab = tab
        updateTabButtons()
        renderCurrentTab()
    }

    private func updateTabButtons() {
        for (index, button) in tabButtons.enumerated() {
            let selected = index == selectedTab.rawValue
            var config = button.configuration ?? UIButton.Configuration.tinted()
            config.baseForegroundColor = selected ? .white : .secondaryLabel
            config.baseBackgroundColor = selected ? UIColor.systemGreen.withAlphaComponent(0.22) : .clear
            button.configuration = config
        }
    }

    private func renderCurrentTab() {
        clear(content)
        switch selectedTab {
        case .download:
            renderDownloadTab()
        case .quality:
            renderQualityTab()
        case .playlists:
            renderPlaylistTab()
        case .extensions:
            renderExtensionsTab()
        case .activity:
            renderActivityTab()
        }
    }

    private func renderDownloadTab() {
        content.addArrangedSubview(intro(
            "Offline audio, inside your library",
            "Save the current song or paste a Spotify track, album, or playlist link. Downloaded tracks are marked in playlist rows."
        ))
        content.addArrangedSubview(card("Resolve a Spotify link", "Spotify Web reads the link and turns it into one or more tracks.") { [weak self] body in
            guard let self else { return }
            self.style(self.link, "https://open.spotify.com/playlist/…")
            body.addArrangedSubview(self.link)
            body.addArrangedSubview(self.button("Resolve and download", "arrow.down.circle.fill") {
                self.downloadLink()
            })
        })
        content.addArrangedSubview(card("Your downloaded music", "Saved in Documents/Vitrine Downloads. This library is separate from Spotify's encrypted offline cache.") { [weak self] body in
            guard let self else { return }
            body.addArrangedSubview(self.button("Open downloaded songs", "music.note.list") {
                self.openLibrary()
            })
        })
        content.addArrangedSubview(note(
            "Lossless formats are FLAC. Hi-Res is available only when the selected service has a Hi-Res source for that track; unavailable source quality is never converted into fake 24-bit audio."
        ))
    }

    private func renderQualityTab() {
        let single = UserDefaults.standard.string(forKey: singleProviderKey) ?? "tidal-web"
        let quality = UserDefaults.standard.string(forKey: qualityKey) ?? "HI_RES_LOSSLESS"

        content.addArrangedSubview(intro(
            "Single-track quality",
            "Choose which lossless source is preferred for Download current song."
        ))
        content.addArrangedSubview(selectionCard(
            title: "Single-track provider",
            subtitle: "TIDAL offers Hi-Res FLAC where available. Deezer supplies FLAC where available.",
            choices: [("tidal-web", "TIDAL"), ("deezer", "Deezer")],
            selected: single
        ) { [weak self] value in
            self?.saveChoice(self?.singleProviderKey ?? "", value: value, message: "Single-track provider saved.")
        })
        content.addArrangedSubview(selectionCard(
            title: "Preferred quality",
            subtitle: "The selected service returns its best compatible source tier. Actual bit depth and sample rate depend on the recording.",
            choices: [
                ("HI_RES_LOSSLESS", "Hi-Res FLAC"),
                ("LOSSLESS", "Lossless FLAC")
            ],
            selected: quality
        ) { [weak self] value in
            self?.saveChoice(self?.qualityKey ?? "", value: value, message: "Quality preference saved.")
        })
        content.addArrangedSubview(card("What these settings mean", "Hi-Res FLAC requests the highest available lossless tier. TIDAL falls back only to standard lossless when a track has no Hi-Res source. Deezer returns its best available FLAC tier. Actual bit depth and sample rate depend on the source recording.") { _ in })
    }

    private func renderPlaylistTab() {
        let selected = UserDefaults.standard.string(forKey: playlistProviderKey) ?? "tidal-web"
        content.addArrangedSubview(intro(
            "Full-playlist downloads",
            "This provider is used only when you press Download on a playlist. It does not change the single-track provider above."
        ))
        content.addArrangedSubview(selectionCard(
            title: "Playlist download extension",
            subtitle: "Pick one extension for the entire playlist. A playlist job keeps this selection and does not silently switch to the single-track preference.",
            choices: [("tidal-web", "TIDAL"), ("deezer", "Deezer")],
            selected: selected
        ) { [weak self] value in
            self?.saveChoice(self?.playlistProviderKey ?? "", value: value, message: "Playlist provider saved.")
        })
        content.addArrangedSubview(card("Batch behavior", "Spotify Web resolves the playlist and Vitrine queues every track. Each song is written as a separate audio file and gets its own downloaded marker when the file is saved.") { _ in })
        content.addArrangedSubview(card("Playlist quality", "The current quality preference in the Quality tab applies to playlist tracks too. The selected playlist provider is kept separate from the single-track provider.") { [weak self] body in
            guard let self else { return }
            body.addArrangedSubview(self.button("Open quality settings", "waveform") {
                self.selectTab(.quality)
            })
        })
    }

    private func renderExtensionsTab() {
        content.addArrangedSubview(intro(
            "Extensions",
            "Spotify Web resolves Spotify links. TIDAL and Deezer are the lossless download sources prepared by Vitrine."
        ))
        content.addArrangedSubview(card("Custom extension repository", "Optional: connect another compatible registry. The built-in resolver and lossless download providers use Vitrine's bundled registry.") { [weak self] body in
            guard let self else { return }
            self.style(self.repo, "https://github.com/owner/music-extensions")
            body.addArrangedSubview(self.repo)
            body.addArrangedSubview(self.button("Connect repository", "link") {
                self.connect()
            })
        })
        content.addArrangedSubview(card("Installed extensions", "Enable or remove optional extensions. Required downloader providers are repaired automatically when the manager refreshes.") { [weak self] body in
            guard let self else { return }
            self.installed.axis = .vertical
            self.installed.spacing = 10
            body.addArrangedSubview(self.installed)
            body.addArrangedSubview(self.button("Refresh extensions", "arrow.clockwise") {
                self.refresh()
            })
        })
        content.addArrangedSubview(card("Available in custom repository", "Packages from your connected registry.") { [weak self] body in
            guard let self else { return }
            self.catalog.axis = .vertical
            self.catalog.spacing = 12
            body.addArrangedSubview(self.catalog)
        })
    }

    private func renderActivityTab() {
        content.addArrangedSubview(intro(
            "Download activity",
            "Each track reports its own status. Completed means a real audio file was found in Vitrine Downloads."
        ))
        content.addArrangedSubview(card("Recent downloads", "Queued, downloading, completed, or failed.") { [weak self] body in
            guard let self else { return }
            self.status.font = .preferredFont(forTextStyle: .footnote)
            self.status.textColor = .secondaryLabel
            self.status.numberOfLines = 0
            self.activity.axis = .vertical
            self.activity.spacing = 10
            body.addArrangedSubview(self.status)
            body.addArrangedSubview(self.activity)
            body.addArrangedSubview(self.button("Refresh activity", "arrow.clockwise") {
                self.refreshActivity()
            })
        })
        content.addArrangedSubview(card("Downloaded files", "Open, export, or delete saved audio files.") { [weak self] body in
            guard let self else { return }
            body.addArrangedSubview(self.button("Open downloaded songs", "folder") {
                self.openLibrary()
            })
        })
    }

    private func intro(_ title: String, _ detail: String) -> UIView {
        let block = UIStackView()
        block.axis = .vertical
        block.spacing = 5
        let heading = UILabel()
        heading.text = title
        heading.font = .systemFont(ofSize: 22, weight: .bold)
        heading.textColor = .white
        let subtitle = UILabel()
        subtitle.text = detail
        subtitle.numberOfLines = 0
        subtitle.font = .preferredFont(forTextStyle: .footnote)
        subtitle.textColor = UIColor.white.withAlphaComponent(0.62)
        block.addArrangedSubview(heading)
        block.addArrangedSubview(subtitle)
        return block
    }

    private func card(_ title: String, _ subtitle: String, configure: (UIStackView) -> Void) -> UIView {
        let glass = UIVisualEffectView(effect: UIBlurEffect(style: .systemThinMaterialDark))
        glass.overrideUserInterfaceStyle = .dark
        glass.clipsToBounds = true
        glass.layer.cornerRadius = 19
        glass.layer.cornerCurve = .continuous
        glass.layer.borderWidth = 1
        glass.layer.borderColor = UIColor.white.withAlphaComponent(0.09).cgColor

        let body = UIStackView()
        body.axis = .vertical
        body.spacing = 10
        body.isLayoutMarginsRelativeArrangement = true
        body.layoutMargins = UIEdgeInsets(top: 15, left: 15, bottom: 15, right: 15)
        body.translatesAutoresizingMaskIntoConstraints = false
        glass.contentView.addSubview(body)
        NSLayoutConstraint.activate([
            body.leadingAnchor.constraint(equalTo: glass.contentView.leadingAnchor),
            body.trailingAnchor.constraint(equalTo: glass.contentView.trailingAnchor),
            body.topAnchor.constraint(equalTo: glass.contentView.topAnchor),
            body.bottomAnchor.constraint(equalTo: glass.contentView.bottomAnchor)
        ])

        let heading = UILabel()
        heading.text = title
        heading.font = .systemFont(ofSize: 16, weight: .semibold)
        heading.textColor = .white
        let detail = UILabel()
        detail.text = subtitle
        detail.font = .preferredFont(forTextStyle: .footnote)
        detail.textColor = UIColor.white.withAlphaComponent(0.62)
        detail.numberOfLines = 0
        body.addArrangedSubview(heading)
        if !subtitle.isEmpty { body.addArrangedSubview(detail) }
        configure(body)
        return glass
    }

    private func note(_ text: String) -> UIView {
        let label = UILabel()
        label.text = text
        label.font = .preferredFont(forTextStyle: .footnote)
        label.textColor = UIColor.white.withAlphaComponent(0.55)
        label.numberOfLines = 0
        return label
    }

    private func selectionCard(
        title: String,
        subtitle: String,
        choices: [(String, String)],
        selected: String,
        onSelect: @escaping (String) -> Void
    ) -> UIView {
        card(title, subtitle) { [weak self] body in
            guard let self else { return }
            let row = UIStackView()
            row.axis = .horizontal
            row.spacing = 7
            row.distribution = .fillEqually
            for (identifier, label) in choices {
                var config = UIButton.Configuration.tinted()
                config.title = label
                config.cornerStyle = .medium
                config.baseForegroundColor = identifier == selected ? .white : .secondaryLabel
                config.baseBackgroundColor = identifier == selected
                    ? UIColor.systemGreen.withAlphaComponent(0.22)
                    : UIColor.white.withAlphaComponent(0.035)
                let option = UIButton(configuration: config)
                option.titleLabel?.font = .systemFont(ofSize: 12, weight: .semibold)
                option.heightAnchor.constraint(greaterThanOrEqualToConstant: 44).isActive = true
                option.addAction(UIAction { _ in
                    UIImpactFeedbackGenerator(style: .light).impactOccurred()
                    onSelect(identifier)
                    self.setStatus("\(label) selected.")
                    self.renderCurrentTab()
                }, for: .touchUpInside)
                row.addArrangedSubview(option)
            }
            body.addArrangedSubview(row)
        }
    }

    private func style(_ field: UITextField, _ placeholder: String) {
        field.placeholder = placeholder
        field.borderStyle = .roundedRect
        field.backgroundColor = UIColor.white.withAlphaComponent(0.055)
        field.textColor = .white
        field.autocorrectionType = .no
        field.autocapitalizationType = .none
        field.keyboardType = .URL
        field.returnKeyType = .done
        field.clearButtonMode = .whileEditing
        field.delegate = self
        field.heightAnchor.constraint(greaterThanOrEqualToConstant: 44).isActive = true
    }

    private func button(_ title: String, _ symbol: String, _ action: @escaping () -> Void) -> UIButton {
        var config = UIButton.Configuration.tinted()
        config.title = title
        config.image = UIImage(systemName: symbol)
        config.imagePadding = 7
        config.cornerStyle = .medium
        config.baseForegroundColor = .white
        config.baseBackgroundColor = UIColor.systemGreen.withAlphaComponent(0.15)
        let control = UIButton(configuration: config)
        control.contentHorizontalAlignment = .leading
        control.isUserInteractionEnabled = true
        control.accessibilityTraits = .button
        control.heightAnchor.constraint(greaterThanOrEqualToConstant: 46).isActive = true
        control.addAction(UIAction { _ in
            UIImpactFeedbackGenerator(style: .light).impactOccurred()
            action()
        }, for: .touchUpInside)
        return control
    }

    private func saveChoice(_ key: String, value: String, message: String) {
        guard !key.isEmpty else { return }
        UserDefaults.standard.set(value, forKey: key)
        setStatus(message)
    }

    private func clear(_ target: UIStackView) {
        target.arrangedSubviews.forEach {
            target.removeArrangedSubview($0)
            $0.removeFromSuperview()
        }
    }

    private func setStatus(_ value: String, error: Bool = false) {
        status.text = value
        status.textColor = error ? .systemRed : UIColor.white.withAlphaComponent(0.62)
    }

    private func parseList(_ raw: String) -> [[String: Any]] {
        guard let data = raw.data(using: .utf8),
              let object = try? JSONSerialization.jsonObject(with: data) else { return [] }
        if let list = object as? [[String: Any]] { return list }
        guard let object = object as? [String: Any] else { return [] }
        for key in ["extensions", "items", "data", "installed"] {
            if let list = object[key] as? [[String: Any]] { return list }
        }
        return []
    }

    private func refresh(finalStatus: String? = nil, showError: Bool = false) {
        if finalStatus == nil { setStatus("Loading extension manager…") }
        bridge.refreshExtensions { [weak self] installedJSON, catalogJSON, error in
            guard let self else { return }
            guard let installedJSON, let catalogJSON else {
                self.setStatus(error ?? "Could not load extensions.", error: true)
                return
            }
            self.renderInstalled(installedJSON)
            self.renderCatalog(catalogJSON)
            self.setStatus(finalStatus ?? "Extension manager ready.", error: showError)
        }
    }

    private func renderInstalled(_ raw: String) {
        clear(installed)
        let list = parseList(raw)
        if list.isEmpty {
            let label = UILabel()
            label.text = "No installed extensions."
            label.textColor = .secondaryLabel
            installed.addArrangedSubview(label)
            return
        }
        for item in list {
            let id = (item["id"] as? String) ?? (item["name"] as? String) ?? ""
            guard !id.isEmpty else { continue }
            let name = (item["display_name"] as? String) ?? (item["displayName"] as? String) ?? id
            let enabled = item["enabled"] as? Bool ?? true
            let label = UILabel()
            label.text = "\(name) · \(enabled ? "Enabled" : "Disabled")"
            label.font = .preferredFont(forTextStyle: .subheadline)
            label.textColor = .white
            label.numberOfLines = 0
            installed.addArrangedSubview(label)
            if let message = item["error_message"] as? String, !message.isEmpty {
                installed.addArrangedSubview(note(message))
            }
            let controls = UIStackView()
            controls.axis = .horizontal
            controls.spacing = 8
            controls.distribution = .fillEqually
            controls.addArrangedSubview(button(enabled ? "Disable" : "Enable", "power") { [weak self] in
                self?.enable(id, !enabled)
            })
            controls.addArrangedSubview(button("Remove", "trash") { [weak self] in
                self?.remove(id)
            })
            installed.addArrangedSubview(controls)
        }
    }

    private func renderCatalog(_ raw: String) {
        clear(catalog)
        let list = parseList(raw)
        if list.isEmpty {
            catalog.addArrangedSubview(note("No optional extensions are listed. Connect a custom repository containing registry.json to browse more."))
            return
        }
        for item in list {
            let id = (item["id"] as? String) ?? (item["name"] as? String) ?? ""
            guard !id.isEmpty else { continue }
            let name = (item["display_name"] as? String) ?? (item["displayName"] as? String) ?? id
            let row = UIStackView()
            row.axis = .vertical
            row.spacing = 6
            let label = UILabel()
            label.text = name
            label.font = .systemFont(ofSize: 14, weight: .semibold)
            label.textColor = .white
            row.addArrangedSubview(label)
            if let description = item["description"] as? String, !description.isEmpty {
                row.addArrangedSubview(note(description))
            }
            row.addArrangedSubview(button("Install \(name)", "arrow.down.to.line") { [weak self] in
                self?.install(id)
            })
            catalog.addArrangedSubview(row)
        }
    }

    private func connect() {
        view.endEditing(true)
        let url = (repo.text ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        guard !url.isEmpty else {
            setStatus("Enter a repository URL first.", error: true)
            return
        }
        setStatus("Connecting to repository…")
        bridge.connectRepository(url) { [weak self] _, error in
            guard let self else { return }
            if let error {
                self.setStatus(error, error: true)
            } else {
                UserDefaults.standard.set(url, forKey: "vitrine.downloader.repository")
                self.refresh(finalStatus: "Repository connected. Extension catalog refreshed.")
            }
        }
    }

    private func downloadLink() {
        view.endEditing(true)
        let url = (link.text ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        guard !url.isEmpty else {
            setStatus("Paste a Spotify URL first.", error: true)
            return
        }
        setStatus("Resolving Spotify URL…")
        bridge.downloadURL(url) { [weak self] error in
            guard let self else { return }
            if let error {
                self.setStatus(error, error: true)
            } else {
                self.link.text = nil
                self.setStatus("Tracks added to the download queue.")
            }
            self.refreshActivity()
        }
    }

    private func install(_ id: String) {
        setStatus("Downloading, validating and enabling extension…")
        bridge.installExtension(id) { [weak self] error in
            guard let self else { return }
            if let error {
                self.refresh(finalStatus: "Installation failed: \(error)", showError: true)
            } else {
                self.refresh(finalStatus: "Extension installed and enabled.")
            }
        }
    }

    private func enable(_ id: String, _ value: Bool) {
        setStatus(value ? "Enabling extension…" : "Disabling extension…")
        bridge.setExtensionEnabled(id, enabled: value) { [weak self] error in
            guard let self else { return }
            let message = error.map { "Could not \(value ? "enable" : "disable") extension: \($0)" }
                ?? (value ? "Extension enabled." : "Extension disabled.")
            self.refresh(finalStatus: message, showError: error != nil)
        }
    }

    private func remove(_ id: String) {
        setStatus("Removing extension…")
        bridge.removeExtension(id) { [weak self] error in
            guard let self else { return }
            let message = error.map { "Could not remove extension: \($0)" } ?? "Extension removed."
            self.refresh(finalStatus: message, showError: error != nil)
        }
    }

    private func refreshActivity() {
        clear(activity)
        let list = bridge.installedSnapshot()
        if list.isEmpty {
            activity.addArrangedSubview(note("No downloads yet."))
        } else {
            for item in list.prefix(18) {
                let state = item["state"] ?? "Queued"
                let detail = item["detail"] ?? ""
                let label = UILabel()
                label.text = "\(state) · \(item["title"] ?? "Track")\n\(detail)"
                label.font = .preferredFont(forTextStyle: .footnote)
                label.textColor = state == "Failed" ? .systemRed : UIColor.white.withAlphaComponent(0.78)
                label.numberOfLines = 0
                activity.addArrangedSubview(label)
            }
        }
        let progress = bridge.progressJSON()
        if progress != "{\"items\":{}}" {
            activity.addArrangedSubview(note("Engine progress: \(progress)"))
        }
    }

    private func openLibrary() {
        let library = SGDownloaderPageFactory.makeLibraryPage()
        if let navigationController {
            navigationController.pushViewController(library, animated: true)
        } else {
            let navigation = UINavigationController(rootViewController: library)
            navigation.modalPresentationStyle = .pageSheet
            present(navigation, animated: true)
        }
    }

    func textFieldShouldReturn(_ textField: UITextField) -> Bool {
        textField.resignFirstResponder()
        return true
    }
}
