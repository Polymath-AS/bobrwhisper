import AppKit
import Foundation
import ServiceManagement

enum LaunchAtLoginStatus: Equatable {
    case enabled
    case disabled
    case requiresApproval
    case notFound

    var isEnabled: Bool {
        self == .enabled
    }

    var statusLabel: String {
        switch self {
        case .enabled: return "Enabled"
        case .disabled: return "Off"
        case .requiresApproval: return "Needs Approval"
        case .notFound: return "Unavailable"
        }
    }
}

protocol LaunchAtLoginService {
    var currentStatus: LaunchAtLoginStatus { get }
    func register() throws
    func unregister() throws
    func openSystemSettingsLoginItems()
}

struct SystemLaunchAtLoginService: LaunchAtLoginService {
    var currentStatus: LaunchAtLoginStatus {
        switch SMAppService.mainApp.status {
        case .enabled:
            return .enabled
        case .notRegistered:
            return .disabled
        case .requiresApproval:
            return .requiresApproval
        case .notFound:
            return .notFound
        @unknown default:
            return .disabled
        }
    }

    func register() throws {
        try SMAppService.mainApp.register()
    }

    func unregister() throws {
        try SMAppService.mainApp.unregister()
    }

    func openSystemSettingsLoginItems() {
        SMAppService.openSystemSettingsLoginItems()
    }
}

/// Manages real macOS Launch-at-Login registration via `SMAppService.mainApp`.
final class LaunchAtLoginController: ObservableObject {
    @Published private(set) var status: LaunchAtLoginStatus = .disabled

    private let service: LaunchAtLoginService
    private var activationObserver: NSObjectProtocol?

    var isEnabled: Bool {
        status == .enabled
    }

    init(service: LaunchAtLoginService = SystemLaunchAtLoginService(), observeActivation: Bool = true) {
        self.service = service
        refresh()

        if observeActivation {
            activationObserver = NotificationCenter.default.addObserver(
                forName: NSApplication.didBecomeActiveNotification,
                object: nil,
                queue: .main
            ) { [weak self] _ in
                self?.refresh()
            }
        }
    }

    deinit {
        if let obs = activationObserver {
            NotificationCenter.default.removeObserver(obs)
        }
    }

    func refresh() {
        let updated = service.currentStatus
        if updated != status {
            status = updated
        }
    }

    func setEnabled(_ enabled: Bool, onWarning: (String) -> Void) {
        do {
            if enabled {
                try service.register()
            } else {
                try service.unregister()
            }
        } catch {
            onWarning("Could not update Launch at Login: \(error.localizedDescription)")
        }
        refresh()
        if enabled && status == .requiresApproval {
            onWarning("Approve Whispy in System Settings → General → Login Items.")
        }
    }

    func openLoginItemsSettings() {
        service.openSystemSettingsLoginItems()
    }
}
