import AppKit
import AudioToolbox
import CoreAudio
import Darwin
import Foundation
import os

struct AppAudioSource: Identifiable, Equatable, Sendable {
    let id: String
    fileprivate(set) var name: String
    let persistentLevelID: String?
    let processPIDs: [AudioObjectID: pid_t]
    fileprivate let instancePID: pid_t
    fileprivate(set) var playbackAction: AppAudioPlaybackAction? = nil
    fileprivate(set) var playbackUnavailableReason: String? = nil

    var processIDs: [AudioObjectID] { processPIDs.keys.sorted() }
}

struct AppAudioControlIssue: Equatable, Sendable {
    let eventID = UUID()
    let sourceID: String
    let sourceName: String
    let message: String
    let offersPrivacySettings: Bool

    init(_ error: Error, source: AppAudioSource) {
        sourceID = source.id
        sourceName = source.name
        message = "\(source.name) · \(error.localizedDescription)"
        offersPrivacySettings = (error as? AppAudioRouteError)?.offersPrivacySettings == true
    }
}

enum AppAudioPermissionState: Equatable, Sendable {
    case unknown
    case requesting
    case authorized
    case denied
}

/// Reads the app's AudioCapture grant. If the private TCC entry points are unavailable,
/// a single source can use the system prompt on AudioDeviceStart.
@MainActor
final class AppAudioCapturePermission {
    private static let logger = Logger(subsystem: "com.oleksandr.AudioController", category: "AppAudioPermission")
    private static let service = "kTCCServiceAudioCapture" as CFString
    private typealias PreflightFunction = @convention(c) (CFString, CFDictionary?) -> Int32
    private typealias Completion = @convention(block) @Sendable (Bool) -> Void
    private typealias RequestFunction = @convention(c) (CFString, CFDictionary?, Completion) -> Void

    private static let tccHandle = dlopen("/System/Library/PrivateFrameworks/TCC.framework/Versions/A/TCC", RTLD_NOW)
    private static let preflightFunction: PreflightFunction? = {
        guard let tccHandle, let symbol = dlsym(tccHandle, "TCCAccessPreflight") else { return nil }
        return unsafeBitCast(symbol, to: PreflightFunction.self)
    }()
    private static let requestFunction: RequestFunction? = {
        guard let tccHandle, let symbol = dlsym(tccHandle, "TCCAccessRequest") else { return nil }
        return unsafeBitCast(symbol, to: RequestFunction.self)
    }()

    private(set) var status: AppAudioPermissionState = .unknown
    var onChange: ((AppAudioPermissionState) -> Void)?
    init() {
        refresh()
    }

    /// TCC records the grant for Audio Controller, not for an individual app source.
    func refresh() {
        guard status != .requesting else { return }
        guard let preflight = Self.preflightFunction else { return }
        switch preflight(Self.service, nil) {
        case 0: setStatus(.authorized)
        case 1: setStatus(.denied)
        default: setStatus(.unknown)
        }
    }

    /// Returns false when the source has to invoke the documented Core Audio permission flow.
    func request() -> Bool {
        guard let request = Self.requestFunction else {
            Self.logger.warning("TCC request SPI unavailable; using the Core Audio permission prompt")
            return false
        }
        setStatus(.requesting)
        request(Self.service, nil) { [weak self] granted in
            Task { @MainActor in
                self?.setStatus(granted ? .authorized : .denied)
            }
        }
        return true
    }

    func beginCaptureRequest() { setStatus(.requesting) }
    func markAuthorized() { setStatus(.authorized) }
    func markDenied() { setStatus(.denied) }
    func allowCaptureRetry() {
        if Self.preflightFunction == nil, status == .denied { setStatus(.unknown) }
    }

    func endCaptureRequest() {
        if status == .requesting { setStatus(.unknown) }
    }

    private func setStatus(_ newValue: AppAudioPermissionState) {
        guard status != newValue else { return }
        status = newValue
        onChange?(newValue)
    }
}

/// Discovers HAL output clients. A running output stream does not prove that samples are audible
/// or that a browser tab is playing, so the UI intentionally describes these as active processes.
@MainActor
final class AppAudioService {
    private static let logger = Logger(subsystem: "com.oleksandr.AudioController", category: "AppAudio")

    var onChange: (([AppAudioSource]) -> Void)?
    var onDiscoveryIssueChange: ((String?) -> Void)?
    var onControlChange: (() -> Void)?
    var onControlError: ((AppAudioControlIssue) -> Void)?
    var onRouteFinished: ((String) -> Void)?
    var onPlaybackError: ((String) -> Void)?
    private(set) var sources: [AppAudioSource] = []
    private(set) var discoveryIssue: String?
    private(set) var controlledIDs = Set<String>()
    private(set) var runningAppIDs = Set<String>()
    private var lastDiagnostic: String?
    private var polling: Task<Void, Never>?
    private var sessions: [String: Session] = [:]
    private var failedProcesses: [String: [AudioObjectID: pid_t]] = [:]
    private var cleanupFailureIDs = Set<String>()
    private let playback = AppAudioPlaybackService()
    private struct Session {
        let token: UUID
        let processPIDs: [AudioObjectID: pid_t]
        let route: AppAudioRoute
        let task: Task<Void, Never>
    }

    var stoppingIDs: Set<String> { Set(sessions.filter { $0.value.task.isCancelled }.keys) }
    var pendingIDs: Set<String> { Set(sessions.keys).subtracting(controlledIDs).subtracting(stoppingIDs) }
    var canControlVolume: Bool {
        guard let description = Bundle.main.object(forInfoDictionaryKey: "NSAudioCaptureUsageDescription") as? String else {
            return false
        }
        return !description.isEmpty
    }

    func allowRetry(for id: String) {
        failedProcesses.removeValue(forKey: id)
    }

    func allowRetries() {
        failedProcesses.removeAll()
    }

    func canEnableCurrent(_ source: AppAudioSource) -> Bool {
        polling != nil && canControlVolume && !source.processPIDs.isEmpty && sessions[source.id] == nil
            && !cleanupFailureIDs.contains(source.id) && failedProcesses[source.id] != source.processPIDs
            && sources.contains { $0.id == source.id && $0.processPIDs == source.processPIDs }
    }

    /// Starts a route from the current HAL snapshot without triggering another discovery pass.
    func enableCurrent(_ source: AppAudioSource, level: Double) {
        guard canEnableCurrent(source) else { return }
        startRoute(for: source, level: level)
    }

    private func startRoute(for source: AppAudioSource, level: Double) {
        let token = UUID()
        let route = AppAudioRoute(level: level)
        let task = Task.detached { [weak self] in
            var failure: Error?
            do {
                try await route.run(processPIDs: source.processPIDs) { [weak self] in
                    Task { @MainActor [weak self] in self?.activateRoute(for: source.id, token: token) }
                }
            } catch is CancellationError {
                // Stopping a session is a normal way to return to the original playback.
            } catch AppAudioRouteError.cleanupFailed(let detail) {
                failure = AppAudioRouteError.cleanupFailed(detail)
            } catch {
                if !Task.isCancelled { failure = error }
            }
            await self?.finishRoute(for: source, token: token, failure: failure)
        }
        sessions[source.id] = Session(token: token, processPIDs: source.processPIDs, route: route, task: task)
        onControlChange?()
    }

    func disable(_ id: String) {
        guard let session = sessions[id], !session.task.isCancelled else { return }
        session.task.cancel()
        controlledIDs.remove(id)
        onControlChange?()
    }

    func setLevel(_ level: Double, for id: String) {
        sessions[id]?.route.setLevel(level)
    }

    func performPlaybackAction(for source: AppAudioSource) {
        guard let action = source.playbackAction else { return }
        refresh()
        playback.perform(action, for: source.id)
    }

    private func activateRoute(for id: String, token: UUID) {
        if let session = sessions[id], session.token == token, !session.task.isCancelled {
            controlledIDs.insert(id)
            onControlChange?()
        }
    }

    private func finishRoute(for source: AppAudioSource, token: UUID, failure: Error?) {
        let id = source.id
        guard sessions[id]?.token == token else { return }
        sessions.removeValue(forKey: id)
        controlledIDs.remove(id)
        if let failure {
            if let error = failure as? AppAudioRouteError, case .cleanupFailed = error {
                cleanupFailureIDs.insert(id)
            }
            failedProcesses[id] = source.processPIDs
            onControlError?(AppAudioControlIssue(failure, source: source))
        }
        onControlChange?()
        if polling != nil { onRouteFinished?(id) }
    }

    func start() {
        guard polling == nil else { return }
        playback.onChange = { [weak self] in self?.refresh() }
        playback.onError = { [weak self] message in self?.onPlaybackError?(message) }
        polling = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(1))
                guard !Task.isCancelled, let self else { return }
                self.refresh()
            }
        }
        refresh()
    }

    func stop() {
        polling?.cancel()
        polling = nil
        playback.stop()
        for id in sessions.keys { disable(id) }
    }

    func refresh() {
        let objectIDs: [AudioObjectID]
        do {
            objectIDs = try Self.processObjectIDs()
        } catch {
            reportDiscoveryIssue(
                "Core Audio could not refresh the app audio list.",
                diagnostic: error.localizedDescription
            )
            return
        }

        let running = NSWorkspace.shared.runningApplications
        let nextRunningAppIDs = Set(running.map(Self.instanceID))
        playback.updateTargets(running.compactMap { app in
            guard app.bundleIdentifier == AppAudioPlaybackTarget.bundleID, let launchDate = app.launchDate else {
                return nil
            }
            return AppAudioPlaybackTarget(id: Self.instanceID(app), pid: app.processIdentifier,
                                          launchDate: launchDate, name: app.localizedName ?? "Music")
        })
        let appsByPID = Dictionary(running.map { ($0.processIdentifier, $0) }, uniquingKeysWith: { first, _ in first })
        var grouped: [String: AppAudioSource] = [:]
        var unreadableCount = 0
        var firstFailure: String?
        let ownPID = ProcessInfo.processInfo.processIdentifier
        for objectID in objectIDs {
            let pid: pid_t
            do {
                let isRunningOutput = try Self.read(UInt32(0), from: objectID,
                                                    selector: kAudioProcessPropertyIsRunningOutput)
                guard isRunningOutput != 0 else { continue }
                pid = try Self.read(pid_t(0), from: objectID, selector: kAudioProcessPropertyPID)
            } catch {
                // A process can exit between the HAL list read and either property read.
                unreadableCount += 1
                if firstFailure == nil { firstFailure = error.localizedDescription }
                continue
            }
            guard pid > 0, pid != ownPID else { continue }

            let processApp = appsByPID[pid]
            let processBundleID = Self.bundleID(for: objectID) ?? processApp?.bundleIdentifier
            let executable = processApp?.executableURL ?? Self.executableURL(for: pid)
            let app = Self.owner(of: pid, processApp: processApp, executable: executable, among: running)
                ?? Self.owner(of: pid, helperBundleID: processBundleID, among: running)
            let bundleID = app?.bundleIdentifier ?? processBundleID
            let fallbackName = processApp?.localizedName
                ?? bundleID?.split(separator: ".").last.map(String.init)
                ?? executable?.lastPathComponent
                ?? "Process \(pid)"
            let name = app?.localizedName ?? fallbackName
            if bundleID?.hasPrefix("com.apple.coreaudio") == true || name == "coreaudiod" { continue }
            // Bundle IDs identify a preference, not a particular running instance.
            let key = app.map(Self.instanceID) ?? "pid:\(pid):\(objectID)"
            let persistentLevelID = app?.bundleIdentifier
            let instancePID = app?.processIdentifier ?? pid
            if let existing = grouped[key] {
                var processPIDs = existing.processPIDs
                processPIDs[objectID] = pid
                grouped[key] = AppAudioSource(id: key, name: existing.name,
                    persistentLevelID: persistentLevelID, processPIDs: processPIDs, instancePID: instancePID,
                    playbackUnavailableReason: existing.playbackUnavailableReason)
            } else {
                grouped[key] = AppAudioSource(id: key, name: name,
                    persistentLevelID: persistentLevelID, processPIDs: [objectID: pid], instancePID: instancePID,
                    playbackUnavailableReason: Self.browserPlaybackLimitation(bundleID: bundleID, name: name))
            }
        }
        reportDiscoveryIssue(
            unreadableCount > 0
                ? "Core Audio could not read \(unreadableCount) of \(objectIDs.count) audio processes."
                : nil,
            diagnostic: firstFailure
        )
        // A nonempty process list with no readable entries cannot replace the previous snapshot.
        if unreadableCount > 0, unreadableCount == objectIDs.count { return }

        for target in playback.pausedTargets {
            grouped[target.id] = AppAudioSource(id: target.id, name: target.name,
                persistentLevelID: AppAudioPlaybackTarget.bundleID, processPIDs: [:], instancePID: target.pid)
        }
        let nameCounts = Dictionary(grouping: grouped.values, by: \.name).mapValues(\.count)
        let next = grouped.values.map { source in
            var source = source
            if nameCounts[source.name, default: 0] > 1 { source.name += " · PID \(source.instancePID)" }
            source.playbackAction = playback.action(for: source.id)
            if source.persistentLevelID == AppAudioPlaybackTarget.bundleID, source.playbackAction == nil {
                source.playbackUnavailableReason = AppAudioPlaybackService.isConfigured
                    ? "Music has not confirmed that it is playing or paused."
                    : "This build does not include Music Automation support."
            }
            return source
        }.sorted {
            let order = $0.name.localizedStandardCompare($1.name)
            return order == .orderedSame ? $0.id < $1.id : order == .orderedAscending
        }
        if next != sources || nextRunningAppIDs != runningAppIDs {
            sources = next
            runningAppIDs = nextRunningAppIDs
            let activeProcesses = Dictionary(uniqueKeysWithValues: next.map { ($0.id, $0.processPIDs) })
            failedProcesses = failedProcesses.filter { activeProcesses[$0.key] == $0.value }
            for (id, session) in sessions where !next.contains(where: {
                $0.id == id && $0.processPIDs == session.processPIDs
            }) {
                disable(id)
            }
            onChange?(next)
        }
    }

    private static func browserPlaybackLimitation(bundleID: String?, name: String) -> String? {
        if bundleID == "com.google.Chrome" || bundleID == "com.apple.Safari"
            || (bundleID == "com.apple.WebKit.GPU" && name.hasPrefix("Safari ")) {
            return "This browser does not expose a playback command for the media behind this audio source."
        }
        return nil
    }

    private func reportDiscoveryIssue(_ issue: String?, diagnostic: String?) {
        if diagnostic != lastDiagnostic {
            if let diagnostic {
                Self.logger.warning("App audio discovery: \(diagnostic, privacy: .public)")
            } else {
                Self.logger.info("App audio discovery recovered.")
            }
            lastDiagnostic = diagnostic
        }
        if issue != discoveryIssue {
            discoveryIssue = issue
            onDiscoveryIssueChange?(issue)
        }
    }

    private static func instanceID(_ app: NSRunningApplication) -> String {
        let launchTime = app.launchDate?.timeIntervalSinceReferenceDate ?? 0
        return "app:\(app.processIdentifier):\(launchTime)"
    }

    private static func owner(of pid: pid_t, processApp: NSRunningApplication?, executable: URL?,
                              among apps: [NSRunningApplication]) -> NSRunningApplication? {
        if let processApp, processApp.bundleURL?.pathExtension == "app", !isHelper(processApp) {
            return processApp
        }
        guard let executablePath = executable?.resolvingSymlinksInPath().path else { return nil }
        // A launcher can be an unrelated app. Match helper binaries embedded in an app bundle.
        let candidates = apps.compactMap { app -> (app: NSRunningApplication, prefixLength: Int)? in
            guard let bundle = app.bundleURL, bundle.pathExtension == "app", !isHelper(app) else { return nil }
            let prefix = bundle.resolvingSymlinksInPath().path + "/Contents/"
            guard executablePath.hasPrefix(prefix) else { return nil }
            return (app, prefix.count)
        }
        guard let longest = candidates.map(\.prefixLength).max() else { return nil }
        return instanceOwning(pid, among: candidates.filter { $0.prefixLength == longest }.map(\.app))
    }

    private static func executableURL(for pid: pid_t) -> URL? {
        var storage = [CChar](repeating: 0, count: 4 * Int(MAXPATHLEN))
        return storage.withUnsafeMutableBufferPointer { buffer in
            guard let address = buffer.baseAddress,
                  proc_pidpath(pid, address, UInt32(buffer.count)) > 0,
                  let path = String(validatingCString: address) else { return nil }
            return URL(fileURLWithPath: path)
        }
    }

    private static func owner(of pid: pid_t, helperBundleID bundleID: String?,
                              among apps: [NSRunningApplication]) -> NSRunningApplication? {
        guard let parentBundleID = parentBundleID(ofHelper: bundleID) else { return nil }
        let candidates = apps.filter {
            $0.bundleIdentifier == parentBundleID && $0.bundleURL?.pathExtension == "app" && !isHelper($0)
        }
        return instanceOwning(pid, among: candidates)
    }

    private static func instanceOwning(_ pid: pid_t, among candidates: [NSRunningApplication]) -> NSRunningApplication? {
        if candidates.count <= 1 { return candidates.first }
        // A shared bundle path can be ambiguous. Use a matching ancestor, or keep the helper
        // isolated in its own row if macOS reparented it and we cannot verify the owner.
        var current = pid
        for _ in 0..<32 {
            var info = proc_bsdinfo()
            let size = Int32(MemoryLayout<proc_bsdinfo>.size)
            guard proc_pidinfo(current, PROC_PIDTBSDINFO, 0, &info, size) == size,
                  let parent = pid_t(exactly: info.pbi_ppid), parent > 1, parent != current else { return nil }
            if let owner = candidates.first(where: { $0.processIdentifier == parent }) { return owner }
            current = parent
        }
        return nil
    }

    private static func parentBundleID(ofHelper bundleID: String?) -> String? {
        guard let bundleID,
              let suffix = bundleID.range(of: ".helper", options: .caseInsensitive) else { return nil }
        return String(bundleID[..<suffix.lowerBound])
    }

    private static func isHelper(_ app: NSRunningApplication) -> Bool {
        app.bundleIdentifier?.range(of: ".helper", options: .caseInsensitive) != nil
            || app.bundleURL?.lastPathComponent.localizedCaseInsensitiveContains("Helper") == true
    }

    private static func processObjectIDs() throws -> [AudioObjectID] {
        do {
            return try readProcessObjectIDs()
        } catch DiscoveryReadError.coreAudio(_, let status) where status == kAudioHardwareBadPropertySizeError {
            // The process list can change after the size query.
            return try readProcessObjectIDs()
        }
    }

    private static func readProcessObjectIDs() throws -> [AudioObjectID] {
        let system = AudioObjectID(kAudioObjectSystemObject)
        let selector = kAudioHardwarePropertyProcessObjectList
        var address = propertyAddress(selector)
        var size: UInt32 = 0
        let sizeStatus = AudioObjectGetPropertyDataSize(system, &address, 0, nil, &size)
        guard sizeStatus == noErr else { throw DiscoveryReadError.coreAudio(selector, sizeStatus) }
        let objectSize = UInt32(MemoryLayout<AudioObjectID>.stride)
        guard size % objectSize == 0 else { throw DiscoveryReadError.invalidSize(selector, size) }
        if size == 0 { return [] }
        let allocatedSize = size
        var values = Array(repeating: AudioObjectID(kAudioObjectUnknown),
                           count: Int(size / objectSize))
        let status = values.withUnsafeMutableBufferPointer { pointer in
            AudioObjectGetPropertyData(system, &address, 0, nil, &size, pointer.baseAddress!)
        }
        guard status == noErr else { throw DiscoveryReadError.coreAudio(selector, status) }
        guard size <= allocatedSize, size % objectSize == 0 else {
            throw DiscoveryReadError.invalidSize(selector, size)
        }
        return Array(values.prefix(Int(size / objectSize)))
    }

    private static func propertyAddress(_ selector: AudioObjectPropertySelector) -> AudioObjectPropertyAddress {
        AudioObjectPropertyAddress(mSelector: selector, mScope: kAudioObjectPropertyScopeGlobal,
                                   mElement: kAudioObjectPropertyElementMain)
    }

    private static func read<T>(_ initial: T, from id: AudioObjectID,
                                selector: AudioObjectPropertySelector) throws -> T {
        var address = propertyAddress(selector)
        var value = initial
        var size = UInt32(MemoryLayout<T>.size)
        let status = withUnsafeMutableBytes(of: &value) { data in
            AudioObjectGetPropertyData(id, &address, 0, nil, &size, data.baseAddress!)
        }
        guard status == noErr else { throw DiscoveryReadError.coreAudio(selector, status) }
        guard size == MemoryLayout<T>.size else { throw DiscoveryReadError.invalidSize(selector, size) }
        return value
    }

    private static func bundleID(for id: AudioObjectID) -> String? {
        guard let value = try? read(nil as Unmanaged<CFString>?, from: id,
                                    selector: kAudioProcessPropertyBundleID) else { return nil }
        let bundleID = value.takeRetainedValue() as String
        return bundleID.isEmpty ? nil : bundleID
    }

    private enum DiscoveryReadError: LocalizedError {
        case coreAudio(AudioObjectPropertySelector, OSStatus)
        case invalidSize(AudioObjectPropertySelector, UInt32)

        var errorDescription: String? {
            let selector: AudioObjectPropertySelector
            let detail: String
            switch self {
            case .coreAudio(let property, let status):
                selector = property
                detail = "OSStatus \(status)"
            case .invalidSize(let property, let size):
                selector = property
                detail = "unexpected byte count \(size)"
            }
            let name = String(bytes: withUnsafeBytes(of: selector.bigEndian, Array.init), encoding: .ascii)
                ?? String(selector)
            return "Core Audio property \(name) returned \(detail)."
        }
    }
}
