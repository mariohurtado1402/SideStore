//
//  MinimuxerWrapper.swift
//
//  Created by Magesh K on 22/02/26.
//  Copyright © 2026 SideStore. All rights reserved.
//

import Foundation
import Network
import Minimuxer
import MinimuxerCommon
import SideSign
import Combine

public var selectedGatewayBackendCache: GatewayBackend = .idevice
public var remotePairingPortCache: UInt16 = AppConstants.Minimuxer.remotePairingPort
public var deviceProbeTimeoutCache: Int = AppConstants.Minimuxer.defaultTCPProbeTimeoutMs

public func syncMinimuxerBackendFromUserDefaults() {
    let raw = UserDefaults.standard.minimuxerGatewayBackend
    selectedGatewayBackendCache = GatewayBackend(rawValue: raw) ?? .idevice

    let overridePort = UserDefaults.standard.remotePairingPortOverride
    if overridePort > 0 && overridePort <= 65535 {
        remotePairingPortCache = UInt16(overridePort)
    } else {
        let lastDiscovered = UserDefaults.standard.lastDiscoveredRemotePairingPort
        if lastDiscovered > 0 && lastDiscovered <= 65535 {
            remotePairingPortCache = UInt16(lastDiscovered)
        } else {
            remotePairingPortCache = AppConstants.Minimuxer.remotePairingPort
        }
    }

    let overrideTimeout = UserDefaults.standard.deviceProbeTimeoutOverride
    if overrideTimeout > 0 {
        deviceProbeTimeoutCache = overrideTimeout
    } else {
        deviceProbeTimeoutCache = AppConstants.Minimuxer.defaultTCPProbeTimeoutMs
    }

    minimuxer.set(MinimuxerParams(
        backend: selectedGatewayBackendCache,
        remotePairingPort: remotePairingPortCache,
        deviceProbeTimeout: deviceProbeTimeoutCache
    ))
}

var minimuxer: any MinimuxerFacade {
    Minimuxer.shared
}

func minimuxerPairingProtocol() -> PairingProtocol {
    minimuxer.core.pairingFileType
}

var ddiMountPath: String {
    FileManager.default.documentsDirectory.absoluteString
}

private func resolveDiscoveredRemotePairingPort() async -> UInt16? {
    guard UserDefaults.standard.isAutoRetryRemotePairingPortEnabled else {
        return nil
    }
    let overridePort = UserDefaults.standard.remotePairingPortOverride
    if overridePort > 0 && overridePort <= 65535 {
        return UInt16(overridePort)
    }
    if let resolved = await BonjourDiscoveryManager.resolveFirstService(
        ofType: AppConstants.Minimuxer.remotePairingDaemonServiceType,
        timeout: AppConstants.Bonjour.defaultDiscoveryTimeout,
        isPreferredCandidate: { res in
            res.interfaces.contains { $0.name == "lo0" || $0.name.hasPrefix("lo") }
        }
    ) {
        debugLog("[SideStore] Discovered RemotePairing port via Bonjour: \(resolved.port)")
        UserDefaults.standard.lastDiscoveredRemotePairingPort = Int(resolved.port)
        return resolved.port
    }
    return nil
}

private var lastRemotePairingPortResolveTime: Date = .distantPast
private var activeRemotePairingPortResolveTask: Task<UInt16?, Never>?

private func resolveDiscoveredRemotePairingPortThrottled() async -> UInt16? {
    let overridePort = UserDefaults.standard.remotePairingPortOverride
    if overridePort > 0 && overridePort <= 65535 {
        return UInt16(overridePort)
    }

    let now = Date()
    guard now.timeIntervalSince(lastRemotePairingPortResolveTime) > 5.0 else {
        return nil
    }

    if let inFlight = activeRemotePairingPortResolveTask {
        return await inFlight.value
    }

    let task = Task<UInt16?, Never> {
        defer {
            activeRemotePairingPortResolveTask = nil
            lastRemotePairingPortResolveTime = Date()
        }
        return await resolveDiscoveredRemotePairingPort()
    }
    activeRemotePairingPortResolveTask = task
    return await task.value
}

private func isRetriableRemotePairingError(_ error: Error) -> Bool {
    if let minErr = error as? MinimuxerError {
        switch minErr {
        case .noDevice, .notReachable:
            return true
        default:
            return false
        }
    }
    if let opErr = error as? OperationError {
        switch opErr {
        case .noDevice, .notReachable, .unknownUDID:
            return true
        default:
            return false
        }
    }
    return true
}

private func withRemotePairingRetry<T>(_ operation: () async throws -> T) async throws -> T {
    do {
        return try await operation()
    } catch {
        guard UserDefaults.standard.isAutoRetryRemotePairingPortEnabled,
              minimuxer.gateway.pairingFileType == .rppairing,
              isRetriableRemotePairingError(error) else 
        {
            throw error
        }

        if let newPort = await resolveDiscoveredRemotePairingPortThrottled(), newPort != remotePairingPortCache {
            debugLog("[SideStore] Operation failed with retriable error (\(error)), updating RemotePairing port from \(remotePairingPortCache) -> \(newPort) and retrying...")
            remotePairingPortCache = newPort
            minimuxer.set(MinimuxerParams(remotePairingPort: newPort))
            return try await operation()
        }
        throw error
    }
}

public var minimuxerStatusPublisher: AnyPublisher<Result<Bool, Error>, Never> {
    minimuxer.core.statusPublisher
        .map { result in
            result.mapError { $0 as Error }
        }
        .eraseToAnyPublisher()
}

func bindConnectionConfig() async {
    defer { debugLog("[SideStore] bindTunnelConfig() completed") }

    debugLog("[SideStore] bindTunnelConfig() invoked")
    let config = ConnectionConfig.shared
    let configBinding = ConnectionConfigBinding(
        setTunnelIfaceIp: { value in Task { @MainActor in config.tunnelIfaceIp = value } },
        setTunnelPeerIp: { value in Task { @MainActor in config.tunnelPeerIp = value } },
        setTunnelPeerSubnetMask: { value in Task { @MainActor in config.tunnelPeerSubnetMask = value } },
        setTunnelPeerReachable: { value in Task { @MainActor in config.tunnelPeerReachable = value } },
        setTunnelIfaceSubnetMask: { value in Task { @MainActor in config.tunnelIfaceSubnetMask = value } },
        getRemoteServerIp: { config.remoteServerIp },
        setRemoteReachable: { value in Task { @MainActor in config.remoteReachable = value } },
        getOverrideTunnelPeerIp: { config.overrideTunnelPeerIp },
        setOverrideTunnelPeerReachable: { value in Task { @MainActor in config.overrideTunnelPeerReachable = value } },
        getConnectionMode: { config.useLocalVPN ? .localVPN : .remoteServer },
        resolveServicePort: { failed in
            guard UserDefaults.standard.isAutoRetryRemotePairingPortEnabled else {
                return failed
            }
            switch failed.protocolType {
                case .rppairing:
                    if let discovered = await resolveDiscoveredRemotePairingPort() {
                        remotePairingPortCache = discovered
                        minimuxer.set(MinimuxerParams(remotePairingPort: discovered))
                        return ServicePort(protocolType: .rppairing, port: discovered)
                    }
                    return failed
                case .lockdown:
                    return ServicePort(protocolType: .lockdown, port: AppConstants.Minimuxer.lockdowndPort)
                case .unknown:
                    return failed
            }
        }
    )
    await minimuxer.core.bindConnectionConfig(configBinding)
}

func getDeviceConnectionMode() async -> DeviceConnectionMode {
    return await minimuxer.core.getConnectionMode()
}

public func isMinimuxerReady() async -> Result<Bool, MinimuxerError> {
    let isEnabled = CellularRefreshManager.shared.isEnabled
    return await minimuxer.core.isReady(withNetworkCheck: !isEnabled)
}

public func ensureMinimuxerReady() async throws {
    if CellularRefreshManager.shared.isEnabled && UserDefaults.standard.enableEMPforWireguard {
        throw OperationError.invalidVPN(
            reason: "WireGuard VPN is not supported with Cellular Refresh because iOS pauses the WireGuard tunnel when cellular data is toggled off."
        )
    }
    if minimuxerPairingProtocol() == .unknown {
        PairingFileManager.shared.adoptExternallyPlacedPairingFiles()
        if let pf = PairingFileManager.shared.fetchPairingFile() {
            debugLog("[SideStore] ensureMinimuxerReady(): pairing file on disk but not loaded, starting minimuxer")
            try? await minimuxerStop()
            try await AppBootManager.shared.startMinimuxer(pairingFile: pf)
        }
    }
    if !CellularRefreshManager.shared.isEnabled {
        try await withRemotePairingRetry {
            if case .failure(let error) = await isMinimuxerReady() {
                throw error.asOperationError
            }
        }
    }
}

extension MinimuxerError {
    var asOperationError: OperationError {
        switch self {
        case .noDevice(let reason):             return .noDevice(reason: reason)
        case .noConnection(let reason):         return .noConnection(reason: reason)
        case .notReachable(let reason):         return .notReachable(reason: reason)
        case .noVPN(let reason):                return .noVPN(reason: reason)
        case .invalidVPN(let reason):           return .invalidVPN(reason: reason)
        case .invalidPairing(_, let reason):    return .invalidPairingFile(reason: reason)
        case .notStarted(let reason):           return .minimuxerNotStarted(reason: reason)
        case .pairingNotLoaded(let reason):            return .pairingNotComplete(reason: reason)
        case .connectionModeNotConfigured(let reason): return .invalidParameters(reason)
        default:                                       return .invalidParameters(self.description)
        }
    }
}

func reinitializePairingData(pairingFile: String) async throws {
    defer { debugLog("[SideStore] reinitializePairingData(pairingFile) completed") }
    #if targetEnvironment(simulator)
    debugLog("[SideStore] reinitializePairingData(pairingFile) is no-op on simulator")
    #else
    debugLog("[SideStore] reinitializePairingData(pairingFile) invoked")
    try await withRemotePairingRetry {
        try await minimuxer.core.reinitializePairingData(pairingFile: pairingFile)
    }
    #endif
}

func minimuxerStart(_ pairingFile: String, preferred: PairingProtocol? = nil) async throws {
    defer { debugLog("[SideStore] minimuxerStart(pairingFile) completed") }
    #if targetEnvironment(simulator)
    debugLog("[SideStore] minimuxerStart(pairingFile) is no-op on simulator")
    await bindConnectionConfig()
    await minimuxer.network.start()
    #else
    await bindConnectionConfig()
    debugLog("[SideStore] minimuxerStart(pairingFile) invoked")
    try await withRemotePairingRetry {
        try await minimuxer.core.start(pairingFile: pairingFile, mountPath: ddiMountPath, preferred: preferred)
    }
    #endif
}

func minimuxerStop() async throws {
    defer { debugLog("[SideStore] minimuxerStop() completed") }
    #if targetEnvironment(simulator)
    debugLog("[SideStore] minimuxerStop() is no-op on simulator")
    #else
    debugLog("[SideStore] minimuxerStop() invoked")
    try await minimuxer.core.stop()
    #endif
}

// MARK: - misagent install recovery

// `idevice` misagent client only accepts an *unsigned* `Status` in the Install response, so when the
// device answers with a negative MIS/AMD error code the real failure is discarded and we surface the
// opaque "install Status is not an unsigned integer" instead. Recovery runs only on that error and
// walks three steps: dump what the profile actually contains, drop any existing copy and retry on the
// same backend, then retry on libimobiledevice, which parses a signed Status and sends a slightly
// different Install request.
// Needs proper testing across iOS versions.
private let misagentUnsignedStatusMarker = "is not an unsigned integer"

private func isMisagentUnsignedStatusError(_ error: Error) -> Bool {
    guard let minErr = error as? MinimuxerError else { return false }
    if case .profileInstall(let reason) = minErr {
        return reason.contains(misagentUnsignedStatusMarker)
    }
    return false
}

/// Logs what the rejected profile actually targets. Never logs the UDID itself nor the profile's
/// device list, only counts and a match flag, so the log stays safe to share.
private func logRejectedProfileDiagnostics(_ profileData: Data) async {
    guard let profile = try? ProvisioningProfile(data: profileData) else {
        debugLog("[SideStore] misagent diagnostics: could not parse the rejected profile (\(profileData.count) bytes)")
        return
    }
    var targets = "unknown (UDID unavailable)"
    if let udid = try? await fetchUDID() {
        // UDID casing differs between lockdown and the portal, so compare case-insensitively.
        targets = profile.deviceIDs.contains { $0.caseInsensitiveCompare(udid) == .orderedSame } ? "yes" : "NO"
    }
    debugLog("""
    [SideStore] misagent diagnostics for the rejected profile:
      name: \(profile.name)
      uuid: \(profile.uuid.uuidString)
      bundle: \(profile.bundleIdentifier)
      team: \(profile.teamIdentifier)
      free account profile: \(profile.isFreeProvisioningProfile)
      expires: \(profile.expirationDate)
      devices listed: \(profile.deviceIDs.count)
      targets this device: \(targets)
    """)
}

/// misagent can refuse to overwrite a profile that is already present. Dropping it first is cheap and
/// needs no minimuxer restart, so it is worth trying before the heavier backend swap.
private func retryInstallAfterRemovingProfile(_ profileData: Data) async -> Bool {
    guard let profile = try? ProvisioningProfile(data: profileData) else { return false }
    let uuid = profile.uuid.uuidString
    do {
        debugLog("[SideStore] removing existing profile \(uuid) before retrying the install")
        try await removeProvisioningProfile(uuid)
    } catch {
        debugLog("[SideStore] removing profile \(uuid) failed: \(error) - retrying the install anyway")
    }
    do {
        try await minimuxer.core.installProvisioningProfile(profile: profileData)
        debugLog("[SideStore] install succeeded after removing the existing profile")
        return true
    } catch {
        debugLog("[SideStore] install still rejected after the remove: \(error)")
        return false
    }
}

/// Swaps the live gateway backend and reloads the pairing file into it.
/// Deliberately does not touch `UserDefaults.minimuxerGatewayBackend`, so the backend the user picked
/// in Settings is restored on the next launch.
private func restartMinimuxer(on backend: GatewayBackend) async throws {
    guard let pf = PairingFileManager.shared.fetchPairingFile() else {
        throw MinimuxerError.pairingNotLoaded("Missing pairing file while switching to \(backend.rawValue)")
    }
    let proto = PairingFileManager.shared.fetchedPairingProtocol()
    // Stop on the current gateway before swapping it out, otherwise the old one is left running.
    try? await minimuxerStop()
    selectedGatewayBackendCache = backend
    minimuxer.set(MinimuxerParams(backend: backend))
    try await AppBootManager.shared.startMinimuxer(pairingFile: pf, preferred: proto)
}

/// A freshly restarted backend needs a moment before its services answer; boot logs show the RP
/// connection coming up only after the first probes fail.
private func waitForMinimuxerReady(timeout: TimeInterval = 10) async -> Bool {
    let deadline = Date().addingTimeInterval(timeout)
    while Date() < deadline {
        if await isMinimuxerReady().isSuccess { return true }
        try? await Task.sleep(nanoseconds: 500_000_000)
    }
    return false
}

// MARK: - stale profile pruning

// Every refresh mints a new profile (new UUID) per app, and misagent keeps the old copies until they
// expire. AltServer removes older copies of the profiles it is about to install, and maps misagent status
// -402620383 to "maximum free app limit reached", which is what a pile-up of free profiles runs into.
// Our idevice client hides that status behind "install Status is not an unsigned integer", so we prune
// the same way instead of waiting for the device to reject the install.
// Needs proper testing across iOS versions.

/// Reads every profile installed on the device. Returns nil when misagent could not be read, so callers
/// can tell "nothing installed" apart from "unknown".
private func fetchInstalledProvisioningProfiles() async -> [ProvisioningProfile]? {
    let scanDir = FileManager.default.temporaryDirectory
        .appendingPathComponent("profile-scan-\(UUID().uuidString)", isDirectory: true)
    defer { try? FileManager.default.removeItem(at: scanDir) }
    do {
        let dumpDir = try await dumpProfiles(scanDir.path, mode: .raw)
        let files = (try? FileManager.default.contentsOfDirectory(
            at: URL(fileURLWithPath: dumpDir),
            includingPropertiesForKeys: nil
        )) ?? []
        return files
            .filter { $0.pathExtension == "mobileprovision" }
            .compactMap { url in
                guard let data = try? Data(contentsOf: url) else { return nil }
                return try? ProvisioningProfile(data: data)
            }
    } catch {
        debugLog("[SideStore] could not list installed profiles, skipping profile pruning: \(error)")
        return nil
    }
}

private func profileKey(_ profile: ProvisioningProfile) -> String {
    "\(profile.teamIdentifier)|\(profile.bundleIdentifier)"
}

/// Removes the given profiles by UUID. Failures are logged and skipped: pruning is best effort and must
/// never be the reason a refresh fails.
private func removeProfiles(_ profiles: [ProvisioningProfile], reason: String) async {
    for profile in profiles {
        // AltServer removes by lowercased UUID.
        let uuid = profile.uuid.uuidString.lowercased()
        do {
            try await removeProvisioningProfile(uuid)
            debugLog("[SideStore] removed \(reason) profile \(uuid) (\(profile.bundleIdentifier), expires \(profile.expirationDate))")
        } catch {
            debugLog("[SideStore] could not remove \(reason) profile \(uuid): \(error)")
        }
    }
}

/// Installed profiles that are older copies of the ones we are about to install: same team and bundle ID,
/// different UUID.
private func supersededProfiles(
    in installed: [ProvisioningProfile],
    by newProfiles: [ProvisioningProfile]
) -> [ProvisioningProfile] {
    let newUUIDs = Set(newProfiles.map(\.uuid))
    let newKeys = Set(newProfiles.map(profileKey))
    return installed.filter { !newUUIDs.contains($0.uuid) && newKeys.contains(profileKey($0)) }
}

/// Installs one app's profiles (main app + extensions) and keeps misagent from filling up:
/// expired free profiles go first (they are dead weight), then the profiles are installed, and only once
/// every install went through are the older copies of the same apps removed. Removing the old copies
/// after the install means a failed refresh never leaves the app without its still-valid profile.
func installProvisioningProfiles(batch profileDatas: [Data]) async throws {
    let newProfiles = profileDatas.compactMap { try? ProvisioningProfile(data: $0) }
    let installed = await fetchInstalledProvisioningProfiles()

    if let installed {
        let now = Date()
        let newUUIDs = Set(newProfiles.map(\.uuid))
        let expired = installed.filter {
            $0.isFreeProvisioningProfile && $0.expirationDate < now && !newUUIDs.contains($0.uuid)
        }
        if !expired.isEmpty {
            debugLog("[SideStore] \(installed.count) profile(s) on device, removing \(expired.count) expired free profile(s) before installing")
            await removeProfiles(expired, reason: "expired")
        }
    }

    for profileData in profileDatas {
        try await installProvisioningProfiles(profileData)
    }

    if let installed {
        let now = Date()
        // Expired ones were already handled above.
        let superseded = supersededProfiles(in: installed, by: newProfiles).filter { $0.expirationDate >= now }
        if !superseded.isEmpty {
            await removeProfiles(superseded, reason: "superseded")
        }
    }
}

/// Recovery step for a rejected install: old copies of this same app are what most likely pushed misagent
/// over its limit, so drop them (plus any expired free profile) and retry.
/// This does remove the app's previous, possibly still valid profile before the new one is in. The install
/// is already failing at this point, and without a retry the refresh fails anyway.
private func retryInstallAfterPruningStaleProfiles(_ profileData: Data) async -> Bool {
    guard let profile = try? ProvisioningProfile(data: profileData),
          let installed = await fetchInstalledProvisioningProfiles()
    else { return false }

    let now = Date()
    var stale = supersededProfiles(in: installed, by: [profile])
    stale += installed.filter {
        $0.isFreeProvisioningProfile && $0.expirationDate < now && $0.uuid != profile.uuid
            && !stale.contains($0)
    }
    debugLog("[SideStore] misagent recovery: \(installed.count) profile(s) on device, \(stale.count) stale")
    guard !stale.isEmpty else { return false }

    await removeProfiles(stale, reason: "stale")
    do {
        try await minimuxer.core.installProvisioningProfile(profile: profileData)
        debugLog("[SideStore] install succeeded after pruning stale profiles")
        return true
    } catch {
        debugLog("[SideStore] install still rejected after pruning stale profiles: \(error)")
        return false
    }
}

private func recoverFromRejectedProfileInstall(_ profileData: Data, originalError: Error) async throws {
    await logRejectedProfileDiagnostics(profileData)

    if await retryInstallAfterPruningStaleProfiles(profileData) { return }

    if await retryInstallAfterRemovingProfile(profileData) { return }

    let originalBackend = selectedGatewayBackendCache
    guard originalBackend == .idevice,
          // Restarting minimuxer mid cellular refresh would tear down the tunnel while data is off.
          !CellularRefreshManager.shared.isEnabled,
          PairingFileManager.shared.fetchPairingFile() != nil
    else {
        throw originalError
    }

    debugLog("[SideStore] retrying the profile install on the libimobiledevice backend")
    do {
        try await restartMinimuxer(on: .libimobiledevice)
    } catch {
        debugLog("[SideStore] could not bring up the libimobiledevice backend: \(error)")
        try? await restartMinimuxer(on: originalBackend)
        throw originalError
    }

    guard await waitForMinimuxerReady() else {
        debugLog("[SideStore] libimobiledevice backend never became ready; keeping the original error")
        try? await restartMinimuxer(on: originalBackend)
        throw originalError
    }

    do {
        try await minimuxer.core.installProvisioningProfile(profile: profileData)
        debugLog("[SideStore] profile installed through the libimobiledevice backend")
        try? await restartMinimuxer(on: originalBackend)
    } catch {
        try? await restartMinimuxer(on: originalBackend)
        // Keep both messages: the retry carries the device's real status code when it got that far.
        let combined = "\(String(describing: originalError)) | libimobiledevice retry: \(String(describing: error))"
        debugLog("[SideStore] profile install failed on both backends: \(combined)")
        throw MinimuxerError.profileInstall(combined)
    }
}

func installProvisioningProfiles(_ profileData: Data) async throws {
    defer { debugLog("[SideStore] installProvisioningProfiles(profileData) completed") }
    #if targetEnvironment(simulator)
    debugLog("[SideStore] installProvisioningProfiles(profileData) is no-op on simulator")
    #else
    debugLog("[SideStore] installProvisioningProfiles(profileData) invoked")
    do {
        try await withRemotePairingRetry {
            try await minimuxer.core.installProvisioningProfile(profile: profileData)
        }
    } catch {
        guard isMisagentUnsignedStatusError(error) else { throw error }
        try await recoverFromRejectedProfileInstall(profileData, originalError: error)
    }
    #endif
}

func removeProvisioningProfile(_ id: String) async throws {
    defer { debugLog("[SideStore] removeProvisioningProfile(id) completed") }
    #if targetEnvironment(simulator)
    debugLog("[SideStore] removeProvisioningProfile(id) is no-op on simulator")
    #else
    debugLog("[SideStore] removeProvisioningProfile(id) invoked")
    try await withRemotePairingRetry {
        try await minimuxer.core.removeProvisioningProfile(id: id)
    }
    #endif
}

func removeApp(_ bundleId: String) async throws {
    defer { debugLog("[SideStore] removeApp(bundleId) completed") }
    #if targetEnvironment(simulator)
    debugLog("[SideStore] removeApp(bundleId) is no-op on simulator")
    #else
    debugLog("[SideStore] removeApp(bundleId) invoked")
    try await withRemotePairingRetry {
        try await minimuxer.core.removeApp(bundleId: bundleId)
    }
    #endif
}

func sendIpaAfc(_ bundleId: String, _ rawBytes: Data) async throws {
    defer { debugLog("[SideStore] sendIpaAfc(bundleId, rawBytes) completed") }
    #if targetEnvironment(simulator)
    debugLog("[SideStore] sendIpaAfc(bundleId, rawBytes) is no-op on simulator")
    #else
    debugLog("[SideStore] sendIpaAfc(bundleId, rawBytes) invoked")
    try await withRemotePairingRetry {
        try await minimuxer.core.sendIpaAfc(bundleId: bundleId, ipaBytes: rawBytes)
    }
    #endif
}

func sendAppBundleAfc(_ bundleId: String, at appURL: URL) async throws {
    defer { debugLog("[SideStore] sendAppBundleAfc(bundleId, appURL) completed") }
    #if targetEnvironment(simulator)
    debugLog("[SideStore] sendAppBundleAfc(bundleId, appURL) is no-op on simulator")
    #else
    debugLog("[SideStore] sendAppBundleAfc(bundleId, appURL) invoked")
    try await withRemotePairingRetry {
        try await minimuxer.core.sendAppBundleAfc(bundleId: bundleId, appURL: appURL)
    }
    #endif
}

func installIPA(_ bundleId: String) async throws {
    defer { debugLog("[SideStore] installIPA(bundleId) completed") }
    #if targetEnvironment(simulator)
    debugLog("[SideStore] installIPA(bundleId) is no-op on simulator")
    #else
    debugLog("[SideStore] installIPA(bundleId) invoked")
    try await withRemotePairingRetry {
        try await minimuxer.core.installIpa(bundleId: bundleId)
    }
    #endif
}

func installAppBundle(_ bundleId: String, appName: String) async throws {
    defer { debugLog("[SideStore] installAppBundle(bundleId, appName) completed") }
    #if targetEnvironment(simulator)
    debugLog("[SideStore] installAppBundle(bundleId, appName) is no-op on simulator")
    #else
    debugLog("[SideStore] installAppBundle(bundleId, appName) invoked")
    try await withRemotePairingRetry {
        try await minimuxer.core.installAppBundle(bundleId: bundleId, appName: appName)
    }
    #endif
}

@discardableResult
func fetchUDID(forceLive: Bool = false) async throws -> String {
    defer { debugLog("[SideStore] fetchUDID() completed") }
    #if targetEnvironment(simulator)
    debugLog("[SideStore] fetchUDID() is no-op on simulator")
    return "00008030-001234567890ABCD"
    
    #else
    if !forceLive, let cachedUDID = Keychain.shared.deviceUDID, !cachedUDID.isEmpty {
        debugLog("[SideStore] fetchUDID() returning cached UDID from Keychain: \(cachedUDID)")
        return cachedUDID
    }
    debugLog("[SideStore] fetchUDID() invoked (forceLive: \(forceLive))")
    return try await withRemotePairingRetry {
        let udid = try await minimuxer.core.fetchUDID()
        guard !udid.isEmpty else {
            throw OperationError.unknownUDID(reason: "Minimuxer returned empty UDID.")
        }
        Keychain.shared.deviceUDID = udid
        return udid
    }
    #endif
}

@discardableResult
func safeFetchUDID(forceLive: Bool = false) async throws -> String {
    try await ensureMinimuxerReady()
    return try await fetchUDID(forceLive: forceLive)
}

func debugApp(_ appId: String) async throws {
    defer { debugLog("[SideStore] debugApp(appId) completed") }
    #if targetEnvironment(simulator)
    debugLog("[SideStore] debugApp(appId) is no-op on simulator")
    #else
    debugLog("[SideStore] debugApp(appId) invoked")
    try await withRemotePairingRetry {
        try await minimuxer.core.debugApp(appId: appId)
    }
    #endif
}

func safeDebugApp(_ appId: String) async throws {
    try await ensureMinimuxerReady()
    try await debugApp(appId)
}

func attachDebugger(_ pid: UInt32) async throws {
    defer { debugLog("[SideStore] attachDebugger(pid) completed") }
    #if targetEnvironment(simulator)
    debugLog("[SideStore] attachDebugger(pid) is no-op on simulator")
    #else
    debugLog("[SideStore] attachDebugger(pid) invoked")
    try await withRemotePairingRetry {
        try await minimuxer.core.attachDebugger(pid: pid)
    }
    #endif
}

func safeAttachDebugger(_ pid: UInt32) async throws {
    try await ensureMinimuxerReady()
    try await attachDebugger(pid)
}

func dumpProfiles(_ docsPath: String, mode: ProfileDumpMode = .zip) async throws -> String {
    defer { debugLog("[SideStore] dumpProfiles(docsPath) completed") }
    #if targetEnvironment(simulator)
    debugLog("[SideStore] dumpProfiles(docsPath) is no-op on simulator")
    return ""
    #else
    debugLog("[SideStore] dumpProfiles(docsPath) invoked")
    return try await withRemotePairingRetry {
        try await minimuxer.core.dumpProfiles(docsPath: docsPath, mode: mode)
    }
    #endif
}

func safeDumpProfiles(_ docsPath: String, mode: ProfileDumpMode = .zip) async throws -> String {
    try await ensureMinimuxerReady()
    return try await dumpProfiles(docsPath, mode: mode)
}

func minimuxerSetLogging(_ enabled: Bool) {
    defer { debugLog("[SideStore] minimuxerSetLogging(enabled) completed") }
    debugLog("[SideStore] minimuxerSetLogging(enabled) invoked")
    #if !targetEnvironment(simulator)
    minimuxer.core.setLogging(enabled)
    #endif
}

public func minimuxerGetDeviceProbeTimeout() -> Int {
    #if targetEnvironment(simulator)
    return deviceProbeTimeoutCache
    #else
    return minimuxer.core.deviceProbeTimeout
    #endif
}

public func minimuxerSetDeviceProbeTimeout(_ timeoutMs: Int) {
    defer { debugLog("[SideStore] minimuxerSetDeviceProbeTimeout(\(timeoutMs)) completed") }
    debugLog("[SideStore] minimuxerSetDeviceProbeTimeout(\(timeoutMs)) invoked")
    deviceProbeTimeoutCache = timeoutMs
    UserDefaults.standard.deviceProbeTimeoutOverride = (timeoutMs == AppConstants.Minimuxer.defaultTCPProbeTimeoutMs) ? 0 : timeoutMs
    #if !targetEnvironment(simulator)
    minimuxer.set(MinimuxerParams(deviceProbeTimeout: timeoutMs))
    #endif
}

extension Result {
    var isSuccess: Bool {
        if case .success = self { return true }
        return false
    }
}

func minimuxerSwitchPairingProtocol(to proto: PairingProtocol) async throws {
    defer { debugLog("[SideStore] minimuxerSwitchPairingProtocol(.\(proto)) completed") }
    debugLog("[SideStore] minimuxerSwitchPairingProtocol(.\(proto)) invoked")
    PairingFileManager.shared.persistedActiveProtocol = proto
    #if !targetEnvironment(simulator)
    try await withRemotePairingRetry {
        debugLog("[SideStore] switchPairingProtocol(to: \(proto.rawValue)) entered")
        guard let pf = PairingFileManager.shared.fetchPairingFile(for: proto) else {
            throw MinimuxerError.pairingNotLoaded("Missing pairing file for \(proto.rawValue)")
        }
        try await minimuxerStop()
        try await AppBootManager.shared.startMinimuxer(pairingFile: pf, preferred: proto)
    }
    #endif
}

public struct MinimuxerPairedDevice: Codable, Sendable {
    public let name: String
    public let model: String
    public let pairingFilePath: String
    
    public init(name: String, model: String, pairingFilePath: String) {
        self.name = name
        self.model = model
        self.pairingFilePath = pairingFilePath
    }
}

public final class WirelessPairWrapper {
    public static let shared = WirelessPairWrapper()
    
    private init() {}
    
    public var onPinReceived: ((String) -> Void)? {
        get {
            #if !targetEnvironment(simulator)
            return minimuxer.wirelessPair.onPinReceived
            #else
            return nil
            #endif
        }
        set {
            #if !targetEnvironment(simulator)
            minimuxer.wirelessPair.onPinReceived = newValue
            #endif
        }
    }
    
    public var onReadyToPair: ((String, Int) -> Void)? {
        get {
            #if !targetEnvironment(simulator)
            return minimuxer.wirelessPair.onReadyToPair
            #else
            return nil
            #endif
        }
        set {
            #if !targetEnvironment(simulator)
            minimuxer.wirelessPair.onReadyToPair = newValue
            #endif
        }
    }
    
    public var onRequestPin: ((@escaping (String) -> Void) -> Void)? {
        get {
            #if !targetEnvironment(simulator)
            return minimuxer.wirelessPair.onRequestPin
            #else
            return nil
            #endif
        }
        set {
            #if !targetEnvironment(simulator)
            minimuxer.wirelessPair.onRequestPin = newValue
            #endif
        }
    }
    
    public func start(
        outPath: String,
        resolveFileName: (@Sendable (String, String) -> String)? = nil,
        completion: @escaping (Result<MinimuxerPairedDevice, Error>) -> Void
    ) {
        debugLog("[WirelessPairWrapper] start(outPath: '\(outPath)')")
        #if !targetEnvironment(simulator)
        minimuxer.wirelessPair.start(outPath: outPath, resolveFileName: resolveFileName) { result in
            debugLog("[WirelessPairWrapper] start callback received: result=\(result)")
            switch result {
            case .success(let device):
                completion(.success(MinimuxerPairedDevice(
                    name: device.name,
                    model: device.model,
                    pairingFilePath: device.pairingFilePath
                )))
            case .failure(let error):
                completion(.failure(error))
            }
        }
        #else
        completion(.failure(OperationError.invalidParameters("Wireless pairing is not supported on simulator.")))
        #endif
    }

    public func trigger(
        targetIp: String,
        targetPort: UInt16,
        hostName: String = AppConstants.Minimuxer.defaultHostName,
        hostModel: String = AppConstants.Minimuxer.defaultHostModel,
        outPath: String,
        resolveFileName: (@Sendable (String, String) -> String)? = nil,
        completion: @escaping (Result<MinimuxerPairedDevice, Error>) -> Void
    ) {
        debugLog("[WirelessPairWrapper] trigger(targetIp: '\(targetIp)', targetPort: \(targetPort), hostName: '\(hostName)', hostModel: '\(hostModel)', outPath: '\(outPath)')")
        #if !targetEnvironment(simulator)
        minimuxer.wirelessPair.trigger(
            targetIp: targetIp,
            targetPort: targetPort,
            hostName: hostName,
            hostModel: hostModel,
            outPath: outPath,
            resolveFileName: resolveFileName
        ) { result in
            debugLog("[WirelessPairWrapper] trigger callback received: result=\(result)")
            switch result {
            case .success(let device):
                completion(.success(MinimuxerPairedDevice(
                    name: device.name,
                    model: device.model,
                    pairingFilePath: device.pairingFilePath
                )))
            case .failure(let error):
                completion(.failure(error))
            }
        }
        #else
        completion(.failure(OperationError.invalidParameters("Wireless pairing is not supported on simulator.")))
        #endif
    }
    
    public func stop() {
        debugLog("[WirelessPairWrapper] stop() invoked")
        #if !targetEnvironment(simulator)
        minimuxer.wirelessPair.stop()
        #endif
    }
}

let wirelessPairing = WirelessPairWrapper.shared
