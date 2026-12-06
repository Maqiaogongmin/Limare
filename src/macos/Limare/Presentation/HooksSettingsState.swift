import Foundation
import Observation

public enum HookManagementRoute: Hashable, Sendable {
    case overview
    case automations
    case review
}

public enum HookHandlerAvailability: String, Sendable, Equatable {
    case available
    case disabledByPackage
    case disabledByUser
    case unsupportedEvent
    case unsupportedHandlerType
    case unsupportedAsync
    case invalidConfiguration

    public var isRunnable: Bool {
        self == .available
    }

    public var displayText: String {
        switch self {
        case .available:
            return String(localized: "Enabled")
        case .disabledByPackage:
            return String(localized: "Disabled by package configuration")
        case .disabledByUser:
            return String(localized: "Disabled")
        case .unsupportedEvent:
            return String(localized: "Unavailable — Event not supported by this version of Limare")
        case .unsupportedHandlerType:
            return String(localized: "Unavailable — Handler type not supported")
        case .unsupportedAsync:
            return String(localized: "Unavailable — Async execution not supported")
        case .invalidConfiguration:
            return String(localized: "Unavailable — Command is missing")
        }
    }
}

@MainActor
@Observable
final class HooksSettingsState {
    var managementRoute: HookManagementRoute = .overview
    var isAdvancedExpanded: Bool = false
    var pendingDeleteSourceID: UUID?

    init(
        managementRoute: HookManagementRoute = .overview,
        isAdvancedExpanded: Bool = false,
        pendingDeleteSourceID: UUID? = nil
    ) {
        self.managementRoute = managementRoute
        self.isAdvancedExpanded = isAdvancedExpanded
        self.pendingDeleteSourceID = pendingDeleteSourceID
    }

    func resetSheetState() {
        managementRoute = .overview
        isAdvancedExpanded = false
        pendingDeleteSourceID = nil
    }

    func friendlyEventName(for rawKey: String) -> String {
        switch rawKey {
        case HookEventName.sessionStart.rawValue:
            return String(localized: "When a conversation starts")
        case HookEventName.userPromptSubmit.rawValue:
            return String(localized: "When you send a message")
        case HookEventName.preToolUse.rawValue:
            return String(localized: "Before Limare uses a tool")
        case HookEventName.postToolUse.rawValue:
            return String(localized: "After Limare uses a tool")
        case HookEventName.postToolUseFailure.rawValue:
            return String(localized: "After a tool fails")
        case HookEventName.stop.rawValue:
            return String(localized: "When Limare finishes a response")
        case HookEventName.sessionEnd.rawValue:
            return String(localized: "When a conversation ends")
        case HookEventName.preCompact.rawValue:
            return String(localized: "Before history compaction")
        case HookEventName.postCompact.rawValue:
            return String(localized: "After history compaction")
        case HookEventName.subagentStart.rawValue:
            return String(localized: "When a subagent starts")
        case HookEventName.subagentStop.rawValue:
            return String(localized: "When a subagent stops")
        case HookEventName.notification.rawValue:
            return String(localized: "On agent notification")
        case HookEventName.taskCompleted.rawValue:
            return String(localized: "When task completes")
        case HookEventName.permissionRequest.rawValue:
            return String(localized: "On permission request")
        case HookEventName.interrupt.rawValue:
            return String(localized: "When task interrupted")
        default:
            return rawKey
        }
    }

    func automationPresentationStatus(
        source: HookSource,
        eventKey: String,
        hook: HookHandlerConfig
    ) -> HookHandlerAvailability {
        let eventSupported = HookEventName(rawValue: eventKey)?.isSupported ?? false
        if !eventSupported {
            return .unsupportedEvent
        }
        if !hook.type.isSupported {
            return .unsupportedHandlerType
        }
        if hook.isAsync == true {
            return .unsupportedAsync
        }
        if !hook.hasRunnableCommand {
            return .invalidConfiguration
        }
        if hook.enabled == false {
            return .disabledByPackage
        }
        if source.disabledHandlerIDs.contains(hook.id) {
            return .disabledByUser
        }
        return .available
    }

    func overviewEventBullets(for source: HookSource) -> [String] {
        var bullets: [String] = []
        for key in source.config.hooks.keys.sorted() {
            let groups = source.config.hooks[key] ?? []
            let hasAvailableHandler = groups.contains { group in
                group.hooks.contains { hook in
                    automationPresentationStatus(source: source, eventKey: key, hook: hook) == .available
                }
            }
            if hasAvailableHandler {
                bullets.append(friendlyEventName(for: key))
            }
        }
        return bullets
    }

    func shouldShowEnableToggle(for source: HookSource, isTrusted: Bool) -> Bool {
        isTrusted && source.loadError == nil
    }

    func trustStatusText(for source: HookSource, isTrusted: Bool) -> String {
        if source.loadError != nil {
            return String(localized: "Load Error")
        }
        return isTrusted ? String(localized: "Trusted") : String(localized: "Needs Review")
    }

    func trustStatusKind(for source: HookSource, isTrusted: Bool) -> InlineStatusKind {
        if source.loadError != nil {
            return .error
        }
        return isTrusted ? .success : .warning
    }
}
