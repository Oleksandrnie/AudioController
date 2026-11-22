import Foundation
import ServiceManagement

@MainActor
enum LaunchAtLoginService {
    enum Status: String {
        case enabled
        case notRegistered
        case requiresApproval
        case notFound
        case unknown

        var isEnabled: Bool { self == .enabled }
    }

    static var status: Status {
        switch SMAppService.mainApp.status {
        case .enabled: .enabled
        case .notRegistered: .notRegistered
        case .requiresApproval: .requiresApproval
        case .notFound: .notFound
        @unknown default: .unknown
        }
    }

    @discardableResult
    static func setEnabled(_ enabled: Bool) throws -> Status {
        let current = status
        let service = SMAppService.mainApp
        if current.satisfiesRequest(enabled) || (!enabled && current == .notFound) {
            return current
        }
        do {
            if enabled {
                // A missing login-item record can be the initial state for an installed app.
                try service.register()
            } else {
                try service.unregister()
            }
        } catch {
            let updated = status
            if enabled && updated.satisfiesRequest(true) { return updated }
            let failure = error as NSError
            if !enabled && updated.satisfiesRequest(false) &&
                failure.domain == SMAppServiceErrorDomain && failure.code == kSMErrorJobNotFound {
                return updated
            }
            throw RegistrationError(enabled: enabled, status: updated, underlying: failure)
        }
        let updated = status
        guard updated.satisfiesRequest(enabled) else {
            throw RegistrationError(enabled: enabled, status: updated, underlying: nil)
        }
        return updated
    }

    static func openLoginItemsSettings() {
        SMAppService.openSystemSettingsLoginItems()
    }

    private struct RegistrationError: LocalizedError {
        let enabled: Bool
        let status: Status
        let underlying: NSError?

        var errorDescription: String? {
            let action = enabled ? "enable" : "disable"
            let state = "Service Management status: \(status.rawValue)."
            guard let underlying else {
                return "macOS did not confirm the change to Launch at Login. \(state)"
            }
            let reason = underlying.localizedDescription
            return "Could not \(action) Launch at Login. \(reason) (\(underlying.domain) \(underlying.code)) \(state)"
        }
    }
}

private extension LaunchAtLoginService.Status {
    func satisfiesRequest(_ enabled: Bool) -> Bool {
        switch self {
        case .enabled, .requiresApproval:
            enabled
        case .notRegistered:
            !enabled
        case .notFound, .unknown:
            false
        }
    }
}
