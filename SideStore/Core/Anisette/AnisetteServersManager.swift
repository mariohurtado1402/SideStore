//
//  AnisetteServersManager.swift
//  SideStore
//
//  Created by Magesh K on 28/07/26.
//  Copyright © 2026 SideStore. All rights reserved.
//

import Foundation

public struct AnisetteServerItem: Codable, Identifiable, Hashable {
    public var id: String { address }
    public var name: String
    public var address: String
    public var isHidden: Bool
    public var kind: Int?

    public init(name: String, address: String, isHidden: Bool = false, kind: Int? = nil) {
        self.name = name
        self.address = address
        self.isHidden = isHidden
        self.kind = kind
    }

    public static let macKind = 2
}

public struct AnisetteServerClientInfo: Sendable, Hashable {
    public let clientInfo: String
    public let userAgent: String

    /// The servers still report macOS 10.12.6. These are the values iloader 2.4.8 uses with the same
    /// kind of server, for provisioning and for sign-in. Needs proper testing on device.
    public static let recentMac = AnisetteServerClientInfo(
        clientInfo: "<MacBookPro17,1> <Mac OS X;27.2.1;26B131> <com.apple.AuthKit/1 (com.apple.akd/1.0)>",
        userAgent: "akd/1.0 CFNetwork/3896.200.61 Darwin/27.2.0"
    )
    public static let serialNumber = "C02000000000"

    /// A recent Mac if the server provisions as a Mac, otherwise the identity it reports.
    public var updatedMac: AnisetteServerClientInfo {
        clientInfo.contains("<Mac OS X;") || clientInfo.contains("<macOS;") ? Self.recentMac : self
    }
}

public actor AnisetteServersManager {
    public static let shared = AnisetteServersManager()
    public static let defaultSource = AppConstants.Anisette.Servers.defaultSource

    private var inMemoryServersCache: [AnisetteServerItem]?
    private var isSyncing: Bool = false
    private var clientInfoCache: [String: AnisetteServerClientInfo] = [:]

    private let userFacingFileURL: URL = {
        let docs = FileManager.default.documentsDirectory
        return docs.appendingPathComponent("anisette-servers.json")
    }()

    private let privateBackupFileURL: URL = {
        let appSupport = FileManager.default.applicationSupportDirectory
        let dir = appSupport.appendingPathComponent("SideStore", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir.appendingPathComponent("anisette-servers-backup.json")
    }()

    private let rawImportedBackupFileURL: URL = {
        let appSupport = FileManager.default.applicationSupportDirectory
        let dir = appSupport.appendingPathComponent("SideStore", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir.appendingPathComponent("raw-imported-backup.json")
    }()

    private let lastDailySyncKey = "AnisetteServersManager.lastDailySyncTimestamp"
    private let lastDailySyncSuccessKey = "AnisetteServersManager.lastDailySyncSuccess"
    private let lastFailureSyncKey = "AnisetteServersManager.lastFailureSyncTimestamp"

    private init() {}

    // MARK: - Local Persistence & In-Memory Caching

    public func loadLocalServers() -> [AnisetteServerItem] {
        if let cached = inMemoryServersCache {
            return cached
        }

        let fileManager = FileManager.default

        // If user-facing file was deleted by user, restore from private internal mirror backup
        if !fileManager.fileExists(atPath: userFacingFileURL.path) && fileManager.fileExists(atPath: privateBackupFileURL.path) {
            try? fileManager.copyItem(at: privateBackupFileURL, to: userFacingFileURL)
            debugLog("[AnisetteServersManager] User-facing file was missing. Successfully restored from private mirror backup.")
        }

        let targetURL = fileManager.fileExists(atPath: userFacingFileURL.path) ? userFacingFileURL : privateBackupFileURL

        guard fileManager.fileExists(atPath: targetURL.path),
              let data = try? Data(contentsOf: targetURL) else {
            return []
        }

        let decoder = Foundation.JSONDecoder()
        var items: [AnisetteServerItem] = []

        if let decoded = try? decoder.decode([AnisetteServerItem].self, from: data) {
            items = decoded
        } else if let json = try? JSONSerialization.jsonObject(with: data) as? [[String: Any]] {
            for dict in json {
                if let name = dict["name"] as? String, let address = dict["address"] as? String {
                    let isHidden = dict["isHidden"] as? Bool ?? false
                    items.append(AnisetteServerItem(name: name, address: address, isHidden: isHidden))
                }
            }
        }

        inMemoryServersCache = items
        return items
    }

    public func saveLocalServers(_ items: [AnisetteServerItem]) {
        inMemoryServersCache = items

        let encoder = Foundation.JSONEncoder()
        encoder.outputFormatting = .prettyPrinted
        if let data = try? encoder.encode(items) {
            // 1. Write to user-facing Documents directory
            try? data.write(to: userFacingFileURL, options: .atomic)
            // 2. Mirror write to internal Application Support backup directory
            try? data.write(to: privateBackupFileURL, options: .atomic)
        }

        let active = items.filter { !$0.isHidden }.map(\.address)
        let currentURL = UserDefaults.standard.menuAnisetteURL
        if !active.contains(currentURL), let first = active.first {
            UserDefaults.standard.menuAnisetteURL = first
        }
    }

    public func getActiveServerURLs() -> [String] {
        let servers = loadLocalServers()
        return servers.filter { !$0.isHidden }.map(\.address)
    }

    // MARK: - Offline File Mode State Keys

    private let isOfflineModeKey = "AnisetteServersManager.isOfflineMode"
    private let importedFileNameKey = "AnisetteServersManager.importedFileName"

    public var isOfflineMode: Bool {
        get { storedOfflineMode }
        set { storedOfflineMode = newValue }
    }

    public var importedFileName: String? {
        get { storedImportedFileName }
        set { storedImportedFileName = newValue }
    }

    public func importFromFile(url: URL) throws -> [AnisetteServerItem] {
        let isAccessing = url.startAccessingSecurityScopedResource()
        defer {
            if isAccessing {
                url.stopAccessingSecurityScopedResource()
            }
        }

        let data = try Data(contentsOf: url)
        return try importFromData(data: data, filename: url.lastPathComponent)
    }

    public func importFromData(data: Data, filename: String) throws -> [AnisetteServerItem] {
        var parsedServers: [Server] = []

        let decoder = Foundation.JSONDecoder()
        if let serversObj = try? decoder.decode(AnisetteServerData.self, from: data) {
            parsedServers = serversObj.servers
        } else if let serversArray = try? decoder.decode([Server].self, from: data) {
            parsedServers = serversArray
        } else if let json = try? JSONSerialization.jsonObject(with: data) as? [[String: Any]] {
            for dict in json {
                if let name = dict["name"] as? String, let address = dict["address"] as? String {
                    parsedServers.append(Server(name: name, address: address, kind: dict["kind"] as? Int))
                }
            }
        } else if let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                  let list = json["servers"] as? [[String: Any]] {
            for dict in list {
                if let name = dict["name"] as? String, let address = dict["address"] as? String {
                    parsedServers.append(Server(name: name, address: address, kind: dict["kind"] as? Int))
                }
            }
        } else {
            throw NSError(domain: "AnisetteServersManager", code: -1, userInfo: [NSLocalizedDescriptionKey: "Invalid JSON format in imported file."])
        }

        let importedItems = parsedServers.map { AnisetteServerItem(name: $0.name, address: $0.address, isHidden: false, kind: $0.kind) }
        saveLocalServers(importedItems)
        // Save raw imported file backup for Reset feature
        try? data.write(to: rawImportedBackupFileURL, options: .atomic)
        self.isOfflineMode = true
        self.importedFileName = filename
        return importedItems
    }

    public func exportCatalogData(unmodified: Bool = false) -> Data? {
        let itemsToExport: [AnisetteServerItem]

        if unmodified, isOfflineMode,
           FileManager.default.fileExists(atPath: rawImportedBackupFileURL.path),
           let data = try? Data(contentsOf: rawImportedBackupFileURL) {
            let decoder = Foundation.JSONDecoder()
            var parsedServers: [Server] = []
            if let serversObj = try? decoder.decode(AnisetteServerData.self, from: data) {
                parsedServers = serversObj.servers
            } else if let serversArray = try? decoder.decode([Server].self, from: data) {
                parsedServers = serversArray
            } else if let json = try? JSONSerialization.jsonObject(with: data) as? [[String: Any]] {
                for dict in json {
                    if let name = dict["name"] as? String, let address = dict["address"] as? String {
                        parsedServers.append(Server(name: name, address: address, kind: dict["kind"] as? Int))
                    }
                }
            } else if let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                      let list = json["servers"] as? [[String: Any]] {
                for dict in list {
                    if let name = dict["name"] as? String, let address = dict["address"] as? String {
                        parsedServers.append(Server(name: name, address: address, kind: dict["kind"] as? Int))
                    }
                }
            }
            itemsToExport = parsedServers.map { AnisetteServerItem(name: $0.name, address: $0.address, isHidden: false, kind: $0.kind) }
        } else {
            itemsToExport = loadLocalServers().filter { !$0.isHidden }
        }

        let exportableServers = itemsToExport.map { Server(name: $0.name, address: $0.address, kind: $0.kind) }
        let catalog = AnisetteServerData(servers: exportableServers)

        let encoder = Foundation.JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        return try? encoder.encode(catalog)
    }

    @discardableResult
    public func resetToOriginalState() async throws -> [AnisetteServerItem] {
        if isOfflineMode {
            guard FileManager.default.fileExists(atPath: rawImportedBackupFileURL.path),
                  let data = try? Data(contentsOf: rawImportedBackupFileURL) else {
                throw NSError(domain: "AnisetteServersManager", code: -1, userInfo: [NSLocalizedDescriptionKey: "No raw imported backup found to reset."])
            }

            let decoder = Foundation.JSONDecoder()
            var parsedServers: [Server] = []

            if let serversObj = try? decoder.decode(AnisetteServerData.self, from: data) {
                parsedServers = serversObj.servers
            } else if let serversArray = try? decoder.decode([Server].self, from: data) {
                parsedServers = serversArray
            } else if let json = try? JSONSerialization.jsonObject(with: data) as? [[String: Any]] {
                for dict in json {
                    if let name = dict["name"] as? String, let address = dict["address"] as? String {
                        parsedServers.append(Server(name: name, address: address, kind: dict["kind"] as? Int))
                    }
                }
            } else if let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                      let list = json["servers"] as? [[String: Any]] {
                for dict in list {
                    if let name = dict["name"] as? String, let address = dict["address"] as? String {
                        parsedServers.append(Server(name: name, address: address, kind: dict["kind"] as? Int))
                    }
                }
            }

            let rawItems = parsedServers.map { AnisetteServerItem(name: $0.name, address: $0.address, isHidden: false, kind: $0.kind) }
            saveLocalServers(rawItems)
            return rawItems
        } else {
            inMemoryServersCache = nil
            let sourceURL = UserDefaults.standard.menuAnisetteList.isEmpty ? AnisetteServersManager.defaultSource : UserDefaults.standard.menuAnisetteList
            let remoteServers = try await fetchRemoteServers(serverSource: sourceURL)
            let rawItems = remoteServers.map { AnisetteServerItem(name: $0.name, address: $0.address, isHidden: false, kind: $0.kind) }
            saveLocalServers(rawItems)
            return rawItems
        }
    }

    public func clearOfflineFileMode() {
        self.isOfflineMode = false
        self.importedFileName = nil
        try? FileManager.default.removeItem(at: rawImportedBackupFileURL)
        UserDefaults.standard.menuAnisetteList = AnisetteServersManager.defaultSource
    }

    // MARK: - Remote Fetching & Public Internet Check

    func fetchRemoteServers(serverSource: String) async throws -> [Server] {
        var aniServers: [Server] = []

        guard let url = URL(string: serverSource) else {
            return aniServers
        }

        var request = URLRequest(url: url)
        request.cachePolicy = .reloadIgnoringLocalCacheData

        let (data, response) = try await URLSession.shared.data(for: request)

        guard let httpResponse = response as? HTTPURLResponse, (200...299).contains(httpResponse.statusCode) else {
            let statusCode = (response as? HTTPURLResponse)?.statusCode ?? -1
            let statusName = HTTPURLResponse.localizedString(forStatusCode: statusCode).capitalized
            debugLog("[AnisetteServersManager] Remote fetch failed for URL '\(serverSource)' | Status: HTTP \(statusCode) (\(statusName))")
            throw NSError(domain: "AnisetteServersManager", code: statusCode, userInfo: [NSLocalizedDescriptionKey: "Request failed with HTTP status \(statusCode)."])
        }

        let decoder = Foundation.JSONDecoder()
        if let serversObj = try? decoder.decode(AnisetteServerData.self, from: data) {
            aniServers.append(contentsOf: serversObj.servers)
        } else if let serversArray = try? decoder.decode([Server].self, from: data) {
            aniServers.append(contentsOf: serversArray)
        } else if let json = try? JSONSerialization.jsonObject(with: data) as? [[String: Any]] {
            for dict in json {
                if let name = dict["name"] as? String, let address = dict["address"] as? String {
                    aniServers.append(Server(name: name, address: address, kind: dict["kind"] as? Int))
                }
            }
        } else if let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                  let list = json["servers"] as? [[String: Any]] {
            for dict in list {
                if let name = dict["name"] as? String, let address = dict["address"] as? String {
                    aniServers.append(Server(name: name, address: address, kind: dict["kind"] as? Int))
                }
            }
        } else {
            throw NSError(domain: "AnisetteServersManager", code: -1, userInfo: [NSLocalizedDescriptionKey: "Invalid JSON format returned from '\(serverSource)'."])
        }

        return aniServers
    }

    public func isPublicInternetAvailable() async -> Bool {
        let url = AppConstants.Anisette.Servers.connectivityCheckURL
        var request = URLRequest(url: url)
        request.timeoutInterval = 3.0
        request.httpMethod = "HEAD"
        do {
            let (_, response) = try await URLSession.shared.data(for: request)
            if let httpResp = response as? HTTPURLResponse, (200...399).contains(httpResp.statusCode) {
                return true
            }
            return false
        } catch {
            return false
        }
    }

    // MARK: - Smart Syncing

    @discardableResult
    public func syncWithRemote(sourceURLString: String? = nil, forceRemote: Bool = false) async throws -> [AnisetteServerItem] {
        if isOfflineMode && !forceRemote {
            debugLog("[AnisetteServersManager] Background remote sync skipped because user is in Offline File Mode.")
            return loadLocalServers()
        }

        guard !isSyncing else {
            debugLog("[AnisetteServersManager] Sync request ignored (sync operation is already in progress)")
            return loadLocalServers()
        }
        isSyncing = true
        defer { isSyncing = false }

        let sourceURL = sourceURLString ?? (UserDefaults.standard.menuAnisetteList.isEmpty ? AnisetteServersManager.defaultSource : UserDefaults.standard.menuAnisetteList)

        let remoteServers = try await fetchRemoteServers(serverSource: sourceURL)
        let localItems = loadLocalServers()

        var mergedItems: [AnisetteServerItem] = []
        var remainingRemote = remoteServers

        // 1. Preserve local user preferences (ordering and hidden status) for existing servers
        for local in localItems {
            if let remoteIndex = remainingRemote.firstIndex(where: { $0.address == local.address }) {
                let remote = remainingRemote.remove(at: remoteIndex)
                var updated = local
                updated.name = remote.name
                updated.kind = remote.kind
                mergedItems.append(updated)
            }
        }

        // 2. Append newly added remote servers
        for newRemote in remainingRemote {
            mergedItems.append(AnisetteServerItem(name: newRemote.name, address: newRemote.address, isHidden: false, kind: newRemote.kind))
        }

        saveLocalServers(mergedItems)
        return mergedItems
    }

    // MARK: - Server Client Info

    /// The identity the server provisions as, or nil if the server does not publish one.
    /// Throws when the server could not be asked and no earlier answer is stored: signing in with the
    /// generic identity would be rejected by Apple, so callers should move on to the next server.
    public func clientInfo(for server: URL) async throws -> AnisetteServerClientInfo? {
        if let cached = clientInfoCache[server.absoluteString] {
            return cached
        }

        var request = URLRequest(url: server.appendingPathComponent("v3").appendingPathComponent("client_info"))
        // Some of the official servers take 8 seconds or more to answer.
        request.timeoutInterval = 15
        request.cachePolicy = .reloadIgnoringLocalCacheData

        let result: (Data, URLResponse)
        do {
            result = try await URLSession.shared.data(for: request)
            if let status = (result.1 as? HTTPURLResponse)?.statusCode, status >= 500 {
                throw URLError(.badServerResponse)
            }
        } catch {
            guard let stored = UserDefaults.standard.anisetteServerClientInfo[server.absoluteString],
                  let clientInfo = stored["client_info"], let userAgent = stored["user_agent"] else {
                debugLog("[AnisetteServersManager] Could not read client info from '\(server.absoluteString)': \(error.localizedDescription)")
                throw error
            }
            debugLog("[AnisetteServersManager] '\(server.absoluteString)' did not answer, using its last known client info: \(clientInfo)")
            return AnisetteServerClientInfo(clientInfo: clientInfo, userAgent: userAgent)
        }

        guard let httpResponse = result.1 as? HTTPURLResponse, (200...299).contains(httpResponse.statusCode),
              let json = try? JSONSerialization.jsonObject(with: result.0) as? [String: Any],
              let clientInfo = json["client_info"] as? String, !clientInfo.isEmpty,
              let userAgent = json["user_agent"] as? String, !userAgent.isEmpty else {
            debugLog("[AnisetteServersManager] No /v3/client_info from '\(server.absoluteString)', using configured headers")
            return nil
        }

        let info = AnisetteServerClientInfo(clientInfo: clientInfo, userAgent: userAgent)
        clientInfoCache[server.absoluteString] = info
        UserDefaults.standard.anisetteServerClientInfo[server.absoluteString] = ["client_info": clientInfo, "user_agent": userAgent]
        debugLog("[AnisetteServersManager] Using client info from '\(server.absoluteString)': \(clientInfo)")
        return info
    }

    // MARK: - Mac Anisette Migration

    /// One-time move off On-Device Anisette and legacy servers, which Apple now rejects with -80046.
    public func migrateToMacServerIfNeeded() async {
        let defaults = UserDefaults.standard
        guard !defaults.didMigrateToMacAnisetteServer else { return }

        if !isOfflineMode {
            do {
                try await syncWithRemote()
            } catch {
                debugLog("[AnisetteServersManager] Mac anisette migration deferred, server list sync failed: \(error.localizedDescription)")
                return
            }
        }

        defaults.useOnDeviceAnisette = false
        if defaults.anisetteAdiBlobSource == nil {
            AnisetteConfigManager.shared.anisetteAdiBlob = nil
        }

        let active = loadLocalServers().filter { !$0.isHidden }
        let current = active.first(where: { $0.address == defaults.menuAnisetteURL })
        if current?.kind != AnisetteServerItem.macKind,
           let mac = active.first(where: { $0.kind == AnisetteServerItem.macKind }) {
            debugLog("[AnisetteServersManager] Switching anisette server '\(defaults.menuAnisetteURL)' -> '\(mac.address)'")
            defaults.menuAnisetteURL = mac.address
        }

        defaults.didMigrateToMacAnisetteServer = true
    }

    // MARK: - Triggered Syncs

    /// Kicks off background sync on app boot if > 24 hours ago OR if previous sync failed/interrupted
    public func performDailySyncIfNeeded() async {
        if isOfflineMode {
            return
        }

        let lastSyncTime = lastDailySyncTimestamp
        let lastSuccess = lastDailySyncWasSuccessful
        let now = Date().timeIntervalSince1970

        let twentyFourHours: TimeInterval = 24 * 60 * 60

        if !lastSuccess || (now - lastSyncTime >= twentyFourHours) {
            do {
                try await syncWithRemote()
                lastDailySyncTimestamp = now
                lastDailySyncWasSuccessful = true
                debugLog("[AnisetteServersManager] Daily boot sync completed successfully")
            } catch {
                lastDailySyncWasSuccessful = false
                debugLog("[AnisetteServersManager] Daily boot sync failed for URL '\(UserDefaults.standard.menuAnisetteList)': \(error.localizedDescription)")
            }
        }
    }

    /// Triggered when FetchAnisetteDataOperation encounters no working server.
    /// Rate-limited to once per 15 minutes and ignores duplicate requests while syncing.
    public func syncOnFailureIfNeeded() async {
        if isOfflineMode {
            return
        }

        guard !isSyncing else {
            debugLog("[AnisetteServersManager] Failure-triggered sync skipped (sync operation is already in progress)")
            return
        }

        let lastFailureTime = lastFailureSyncTimestamp
        let now = Date().timeIntervalSince1970
        let fifteenMinutes: TimeInterval = 15 * 60

        guard (now - lastFailureTime >= fifteenMinutes) else {
            debugLog("[AnisetteServersManager] Failure-triggered sync skipped (rate limited to once per 15 mins)")
            return
        }

        lastFailureSyncTimestamp = now
        do {
            try await syncWithRemote()
            debugLog("[AnisetteServersManager] Failure-triggered background sync completed")
        } catch {
            debugLog("[AnisetteServersManager] Failure-triggered background sync failed for URL '\(UserDefaults.standard.menuAnisetteList)': \(error.localizedDescription)")
        }
    }
}

// MARK: - Private AnisetteServersManager Domain Persistence Extension

private extension AnisetteServersManager {
    var storedOfflineMode: Bool {
        get { UserDefaults.standard.bool(forKey: isOfflineModeKey) }
        set { UserDefaults.standard.set(newValue, forKey: isOfflineModeKey) }
    }
    
    var storedImportedFileName: String? {
        get { UserDefaults.standard.string(forKey: importedFileNameKey) }
        set { UserDefaults.standard.set(newValue, forKey: importedFileNameKey) }
    }
    
    var lastDailySyncTimestamp: Double {
        get { UserDefaults.standard.double(forKey: lastDailySyncKey) }
        set { UserDefaults.standard.set(newValue, forKey: lastDailySyncKey) }
    }
    
    var lastDailySyncWasSuccessful: Bool {
        get { UserDefaults.standard.bool(forKey: lastDailySyncSuccessKey) }
        set { UserDefaults.standard.set(newValue, forKey: lastDailySyncSuccessKey) }
    }
    
    var lastFailureSyncTimestamp: Double {
        get { UserDefaults.standard.double(forKey: lastFailureSyncKey) }
        set { UserDefaults.standard.set(newValue, forKey: lastFailureSyncKey) }
    }
}
