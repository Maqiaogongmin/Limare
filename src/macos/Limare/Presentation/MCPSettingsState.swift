import Foundation
import Observation

public enum MCPManagementRoute: Hashable, Sendable {
    case overview
    case edit
    case tools
}

@MainActor
@Observable
final class MCPSettingsState {
    var managementRoute: MCPManagementRoute = .overview
    var pendingDeleteServerID: String?
    var deleteErrorMessage: String? = nil

    init(
        managementRoute: MCPManagementRoute = .overview,
        pendingDeleteServerID: String? = nil,
        deleteErrorMessage: String? = nil
    ) {
        self.managementRoute = managementRoute
        self.pendingDeleteServerID = pendingDeleteServerID
        self.deleteErrorMessage = deleteErrorMessage
    }

    func resetSheetState() {
        managementRoute = .overview
        pendingDeleteServerID = nil
        deleteErrorMessage = nil
    }

    func statusDisplayText(for status: MCPServerStatus, isEnabled: Bool) -> String {
        guard isEnabled else { return String(localized: "Off") }
        switch status {
        case .connected(let count):
            return String(localized: "Connected · \(count) tools")
        case .connecting:
            return String(localized: "Connecting…")
        case .credentialRequired:
            return String(localized: "Credential required")
        case .signInRequired:
            return String(localized: "Sign-in required")
        case .signingIn:
            return String(localized: "Signing in…")
        case .configSaved:
            return String(localized: "Config saved")
        case .failed:
            return String(localized: "Needs attention")
        case .disconnected:
            return String(localized: "Not connected")
        }
    }

    func connectionTypeDisplayName(for server: MCPServerConfig) -> String {
        server.isHTTP ? String(localized: "Remote Server") : String(localized: "Local Command")
    }
}
