import Foundation

enum UsageKind: String, CaseIterable, Codable, Sendable {
    case chat, subagent, scheduled, modelTool, title, compaction, vision, permissionReview, quickTest, other

    var displayName: String {
        switch self {
        case .chat: String(localized: "Conversation")
        case .subagent: String(localized: "Subagent")
        case .scheduled: String(localized: "Scheduled task")
        case .modelTool: String(localized: "Model tool")
        case .title: String(localized: "Conversation title")
        case .compaction: String(localized: "Context compaction")
        case .vision: String(localized: "Vision")
        case .permissionReview: String(localized: "Permission review")
        case .quickTest: String(localized: "Quick test")
        case .other: String(localized: "Other")
        }
    }

    /// Transient transport retries per provider request when overridden for lightweight tasks.
    var maxTransientAttemptsOverride: Int? {
        switch self {
        case .title: 1
        default: nil
        }
    }

    /// Per-request HTTP timeout override for short background tasks.
    var requestTimeoutSeconds: TimeInterval? {
        switch self {
        case .title: 15
        default: nil
        }
    }
}

/// Request-level inference options passed down from UI / Group routing into Chat Client.
struct ChatInferenceOptions: Sendable, Equatable {
    var thinkingLevel: ThinkingLevel
    var maxOutputTokens: Int?
    var model: ProviderModel?
    var groupContextLimitTokens: Int?
    var providerID: UUID?
    var apiFormat: ProviderAPIFormat?
    var preserveReasoningHistory: Bool
    var adapterDisabledNativeVision: Bool
    var disableToolCalls: Bool = false
    var usageKind: UsageKind
    var promptCacheKey: String? = nil
    var conversationID: UUID? = nil

    init(
        thinkingLevel: ThinkingLevel = .off,
        maxOutputTokens: Int? = nil,
        model: ProviderModel? = nil,
        groupContextLimitTokens: Int? = nil,
        providerID: UUID? = nil,
        apiFormat: ProviderAPIFormat? = nil,
        adapterDisabledNativeVision: Bool = false,
        usageKind: UsageKind = .other,
        conversationID: UUID? = nil
    ) {
        self.thinkingLevel = thinkingLevel
        self.maxOutputTokens = maxOutputTokens
        self.model = model
        self.groupContextLimitTokens = groupContextLimitTokens
        self.providerID = providerID
        self.apiFormat = apiFormat
        self.preserveReasoningHistory = false
        self.adapterDisabledNativeVision = adapterDisabledNativeVision
        self.usageKind = usageKind
        self.conversationID = conversationID
    }

    init(
        thinkingLevel: ThinkingLevel = .off,
        maxOutputTokens: Int? = nil,
        provider: ProviderConfiguration? = nil,
        model: ProviderModel? = nil,
        groupContextLimitTokens: Int? = nil,
        adapterDisabledNativeVision: Bool = false,
        usageKind: UsageKind = .other,
        conversationID: UUID? = nil
    ) {
        self.thinkingLevel = thinkingLevel
        self.maxOutputTokens = maxOutputTokens
        self.model = model
        self.groupContextLimitTokens = groupContextLimitTokens
        self.providerID = provider?.id
        self.apiFormat = provider?.apiFormat
        self.preserveReasoningHistory = provider?.isDeepSeekOfficial == true
            && provider?.apiFormat == .chatCompletions
            && ThinkingRuleResolver.isDeepSeekV4OfficialModel(model?.id ?? "")
        self.adapterDisabledNativeVision = adapterDisabledNativeVision
        self.usageKind = usageKind
        self.conversationID = conversationID
    }

    /// Single authoritative context limits view for this inference configuration.
    func effectiveLimits(
        for targetModel: ProviderModel? = nil,
        tools: [ChatToolDefinition] = []
    ) -> EffectiveContextLimits {
        let selectedModel = targetModel ?? model
        return EffectiveContextLimits.resolve(
            model: selectedModel,
            groupContextLimitTokens: groupContextLimitTokens,
            explicitMaxOutputTokens: maxOutputTokens,
            tools: tools
        )
    }

    /// Model metadata describes a capability ceiling, not the default for every response.
    /// Explicit request limit or default is bounded by model capability ceiling.
    func resolvedMaxOutputTokens(for targetModel: ProviderModel? = nil) -> Int {
        effectiveLimits(for: targetModel).effectiveMaxOutputTokens
    }

    /// Resolved context window in tokens taking model capability and group limit into account.
    func effectiveContextWindow(for targetModel: ProviderModel? = nil) -> Int? {
        effectiveLimits(for: targetModel).effectiveContextWindow
    }
}
