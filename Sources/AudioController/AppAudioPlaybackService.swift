import AppKit
import Carbon
import Foundation

enum AppAudioPlaybackAction: Equatable, Sendable {
    case allow
    case pause
    case resume
    case busy
    case automationSettings
}

struct AppAudioPlaybackTarget: Sendable {
    let id: String
    let pid: pid_t
    let launchDate: Date
    let name: String

    static let bundleID = "com.apple.Music"
}

/// Music exposes its transport and player state through its native Apple Events dictionary.
@MainActor
final class AppAudioPlaybackService {
    var onChange: (() -> Void)?
    var onError: ((String) -> Void)?
    private var targets: [String: AppAudioPlaybackTarget] = [:]
    private var states: [String: MusicPlayback.State] = [:]
    private var commands: [String: Task<Void, Never>] = [:]
    private var poll: Task<Void, Never>?
    private var nextPoll = ContinuousClock.now
    private var revision = 0

    static var isConfigured: Bool {
        guard let purpose = Bundle.main.object(forInfoDictionaryKey: "NSAppleEventsUsageDescription") as? String else {
            return false
        }
        return !purpose.isEmpty
    }

    var pausedTargets: [AppAudioPlaybackTarget] {
        targets.values.filter { states[$0.id] == .paused }
    }

    func action(for id: String) -> AppAudioPlaybackAction? {
        guard targets[id] != nil else { return nil }
        if commands[id] != nil { return .busy }
        switch states[id] {
        case .playing: return .pause
        case .paused: return .resume
        case .needsAuthorization: return .allow
        case .denied: return .automationSettings
        case .idle, nil: return nil
        }
    }

    func updateTargets(_ runningTargets: [AppAudioPlaybackTarget]) {
        guard Self.isConfigured else { return }
        targets = Dictionary(uniqueKeysWithValues: runningTargets.map { ($0.id, $0) })
        states = states.filter { targets[$0.key] != nil }
        for id in commands.keys where targets[id] == nil { commands[id]?.cancel() }
        let query = runningTargets.filter { commands[$0.id] == nil }
        guard poll == nil, !query.isEmpty, ContinuousClock.now >= nextPoll else { return }
        nextPoll = ContinuousClock.now + .seconds(1)
        let revision = self.revision
        poll = Task.detached { [weak self] in
            var results: [String: MusicPlayback.State] = [:]
            for target in query where !Task.isCancelled {
                results[target.id] = try? MusicPlayback.state(of: target)
            }
            await self?.apply(results, revision: revision)
        }
    }

    func perform(_ action: AppAudioPlaybackAction, for id: String) {
        guard let target = targets[id], self.action(for: id) == action,
              action == .allow || action == .pause || action == .resume else { return }
        revision += 1
        commands[id] = Task.detached { [weak self] in
            do {
                let state = try await MusicPlayback.perform(action, on: target)
                await self?.finish(id, state: state)
            } catch is CancellationError {
                await self?.finish(id, state: nil)
            } catch {
                let state = MusicPlayback.authorizationState(for: error) ?? (action == .allow ? .idle : nil)
                await self?.finish(id, state: state, error: "\(target.name) · \(error.localizedDescription)")
            }
        }
        onChange?()
    }

    func stop() {
        revision += 1
        poll?.cancel()
        for command in commands.values { command.cancel() }
        targets.removeAll()
        states.removeAll()
    }

    private func apply(_ results: [String: MusicPlayback.State], revision: Int) {
        poll = nil
        guard revision == self.revision else { return }
        var changed = false
        for (id, state) in results where targets[id] != nil && commands[id] == nil && states[id] != state {
            states[id] = state
            changed = true
        }
        if changed { onChange?() }
    }

    private func finish(_ id: String, state: MusicPlayback.State?, error: String? = nil) {
        commands.removeValue(forKey: id)
        guard targets[id] != nil else { return }
        if let state { states[id] = state }
        if let error { onError?(error) }
        onChange?()
    }
}

private enum MusicPlayback {
    enum State: Equatable, Sendable {
        case needsAuthorization
        case denied
        case playing
        case paused
        case idle
    }

    enum Failure: LocalizedError, Equatable {
        case targetChanged
        case notAllowed
        case consentRequired
        case invalidReply
        case playbackUnconfirmed
        case appleEvent(OSStatus)

        var errorDescription: String? {
            switch self {
            case .targetChanged: "This Music instance is no longer available."
            case .notAllowed, .consentRequired:
                "Allow Audio Controller to control Music in Privacy & Security → Automation."
            case .invalidReply: "Music returned an unrecognized player state."
            case .playbackUnconfirmed: "Music did not confirm the requested playback change."
            case .appleEvent(let status): "Music could not complete the playback request (\(status))."
            }
        }
    }

    // Four-character codes from the installed Music scripting definition.
    private static let musicSuite: AEEventClass = 0x686f6f6b // hook
    private static let playerState: OSType = 0x70506c53 // pPlS
    private static let playing: OSType = 0x6b505350 // kPSP
    private static let paused: OSType = 0x6b505370 // kPSp
    private static let pause: AEEventID = 0x50617573 // Paus
    private static let play: AEEventID = 0x506c6179 // Play

    static func state(of target: AppAudioPlaybackTarget) throws -> State {
        do {
            return try readState(target)
        } catch {
            if let state = authorizationState(for: error) { return state }
            throw error
        }
    }

    static func authorizationState(for error: Error) -> State? {
        switch error as? Failure {
        case .consentRequired: return .needsAuthorization
        case .notAllowed: return .denied
        default: return nil
        }
    }

    static func perform(_ action: AppAudioPlaybackAction, on target: AppAudioPlaybackTarget) async throws -> State {
        try Task.checkCancellation()
        if action == .allow {
            // Prompt for the same Music event used by polling and transport verification.
            return try readState(target, mayPromptForConsent: true)
        }

        let current = try readState(target)
        let command: AEEventID
        let expected: State
        switch (action, current) {
        case (.pause, .playing): (command, expected) = (pause, .paused)
        case (.resume, .paused): (command, expected) = (play, .playing)
        default: return current
        }
        try Task.checkCancellation()
        _ = try send(musicSuite, id: command, to: target)
        let deadline = ContinuousClock.now + .seconds(1)
        while true {
            let observed = try readState(target)
            if observed == expected || observed == .idle { return observed }
            guard ContinuousClock.now < deadline else { throw Failure.playbackUnconfirmed }
            try await Task.sleep(for: .milliseconds(100))
        }
    }

    private static func readState(_ target: AppAudioPlaybackTarget, mayPromptForConsent: Bool = false) throws -> State {
        let record = NSAppleEventDescriptor.record()
        record.setDescriptor(NSAppleEventDescriptor(typeCode: OSType(cProperty)), forKeyword: AEKeyword(keyAEDesiredClass))
        record.setDescriptor(NSAppleEventDescriptor(enumCode: OSType(formPropertyID)), forKeyword: AEKeyword(keyAEKeyForm))
        record.setDescriptor(NSAppleEventDescriptor(typeCode: playerState), forKeyword: AEKeyword(keyAEKeyData))
        record.setDescriptor(NSAppleEventDescriptor.null(), forKeyword: AEKeyword(keyAEContainer))
        guard let property = record.coerce(toDescriptorType: DescType(typeObjectSpecifier)) else {
            throw Failure.invalidReply
        }
        let reply = try send(AEEventClass(kAECoreSuite), id: AEEventID(kAEGetData), to: target,
                             object: property, mayPromptForConsent: mayPromptForConsent)
        guard let result = reply.paramDescriptor(forKeyword: AEKeyword(keyDirectObject)),
              result.descriptorType == DescType(typeEnumerated) else { throw Failure.invalidReply }
        switch result.enumCodeValue {
        case playing: return .playing
        case paused: return .paused
        default: return .idle
        }
    }

    private static func send(
        _ eventClass: AEEventClass, id: AEEventID, to target: AppAudioPlaybackTarget,
        object: NSAppleEventDescriptor? = nil, mayPromptForConsent: Bool = false
    ) throws -> NSAppleEventDescriptor {
        let address = try validatedAddress(target)
        let event = NSAppleEventDescriptor(eventClass: eventClass, eventID: id, targetDescriptor: address,
                                           returnID: AEReturnID(kAutoGenerateReturnID), transactionID: AETransactionID(kAnyTransactionID))
        if let object { event.setParam(object, forKeyword: AEKeyword(keyDirectObject)) }
        var reply = AppleEvent()
        var mode = AESendMode(kAEWaitReply | kAENeverInteract | kAEDontRecord)
        if !mayPromptForConsent { mode |= AESendMode(kAEDoNotPromptForUserConsent) }
        let timeout = mayPromptForConsent ? Int(kAEDefaultTimeout) : 120
        try check(AESendMessage(event.aeDesc, &reply, mode, timeout))
        let result = NSAppleEventDescriptor(aeDescNoCopy: &reply)
        if let error = result.paramDescriptor(forKeyword: AEKeyword(keyErrorNumber)) {
            try check(OSStatus(error.int32Value))
        }
        return result
    }

    private static func validatedAddress(_ target: AppAudioPlaybackTarget) throws -> NSAppleEventDescriptor {
        guard let app = NSRunningApplication(processIdentifier: target.pid), !app.isTerminated,
              app.bundleIdentifier == AppAudioPlaybackTarget.bundleID, app.launchDate == target.launchDate else {
            throw Failure.targetChanged
        }
        return NSAppleEventDescriptor(processIdentifier: target.pid)
    }

    private static func check(_ status: OSStatus) throws {
        switch status {
        case noErr: return
        case OSStatus(errAEEventNotPermitted): throw Failure.notAllowed
        case OSStatus(errAEEventWouldRequireUserConsent): throw Failure.consentRequired
        default: throw Failure.appleEvent(status)
        }
    }
}
