import SwiftUI
import AppKit

// MARK: - MCP Management Sheet

struct MCPManagementSheet: View {
    @Environment(AppState.self) private var appState
    @Environment(\.dismiss) private var dismiss
    let server: MCPServerConfig
    @Bindable var state: MCPSettingsState
    var onBack: (() -> Void)? = nil
    var onDelete: (() -> Void)? = nil

    @State private var didCopyConfig = false
    @State private var runtimeActionError: String?

    private var status: MCPServerStatus {
        appState.mcp.status(for: server.id)
    }

    private var tools: [MCPTool] {
        appState.mcp.tools(for: server.id)
    }

    private var usesOAuth: Bool {
        appState.mcp.usesOAuth(serverID: server.id)
    }

    /// Reconnect, authenticate and sign-out run through the same durable runtime operation as the
    /// Agent's mcp_manage. Outcomes land in the server status; refusals are shown here.
    private func perform(_ action: String) {
        runtimeActionError = nil
        Task {
            do {
                _ = try await appState.mcp.performRuntimeAction(action, serverID: server.id,
                    expectedRevision: appState.mcp.configurationRevision, requestID: UUID())
            } catch {
                runtimeActionError = error.localizedDescription
            }
        }
    }

    /// Browser sign-in or the protected token prompt, whichever the server allows.
    private func authenticate() { perform("authenticate") }

    /// The authenticate action's label for this connection, or nil when it takes no credential.
    private var authenticateTitle: LocalizedStringKey? {
        if usesOAuth { return "Sign In…" }
        if !server.credentialSlots.isEmpty { return "Replace Credentials…" }
        return nil
    }

    var body: some View {
        Group {
            switch state.managementRoute {
            case .overview:
                overviewContent
            case .edit:
                MCPServerEditFormView(
                    existingConfig: server,
                    onSave: { updated, clientSecret in
                        try await appState.mcp.saveConfiguration(updated, clientSecret: clientSecret)
                        state.managementRoute = .overview
                    },
                    onCancel: {
                        state.managementRoute = .overview
                    }
                )
            case .tools:
                MCPToolsListView(
                    serverID: server.id,
                    tools: tools,
                    onBack: {
                        state.managementRoute = .overview
                    }
                )
            }
        }
        .frame(minWidth: 520, idealWidth: 580, maxWidth: 660, minHeight: 440, idealHeight: 520, maxHeight: 680)
        .confirmationDialog(
            "Delete MCP Server “\(server.id)”?",
            isPresented: Binding(
                get: { state.pendingDeleteServerID == server.id },
                set: { if !$0 { state.pendingDeleteServerID = nil } }
            ),
            titleVisibility: .visible
        ) {
            Button("Delete MCP Server", role: .destructive) {
                do {
                    try appState.mcp.delete(id: server.id)
                    state.resetSheetState()
                    if let onDelete { onDelete() } else { dismiss() }
                } catch {
                    state.pendingDeleteServerID = nil
                    state.deleteErrorMessage = String(localized: "Failed to delete server “\(server.id)”: \(error.localizedDescription)")
                }
            }
            Button("Cancel", role: .cancel) {
                state.pendingDeleteServerID = nil
            }
        } message: {
            Text("This will remove the server configuration and all stored credentials. It will not delete external files or processes from your Mac.")
        }
        .alert(
            "Delete Failed",
            isPresented: Binding(
                get: { state.deleteErrorMessage != nil },
                set: { if !$0 { state.deleteErrorMessage = nil } }
            )
        ) {
            Button("OK", role: .cancel) {
                state.deleteErrorMessage = nil
            }
        } message: {
            Text(state.deleteErrorMessage ?? String(localized: "An unexpected error occurred."))
        }
    }

    private var overviewContent: some View {
        VStack(spacing: 0) {
            // Header
            HStack(alignment: .center) {
                if let onBack {
                    Button(action: onBack) {
                        Label("Back", systemImage: "chevron.left")
                    }
                    .buttonStyle(.plain)
                    Divider().frame(height: 16)
                }
                HStack(spacing: AppSpacing.xSmall) {
                    Text(server.id)
                        .font(AppTypography.interfaceTitle2)
                        .foregroundStyle(AppColors.textPrimary)

                    SettingsBadge(state.connectionTypeDisplayName(for: server))
                }

                Spacer()

                HStack(spacing: AppSpacing.medium) {
                    Toggle(
                        "Enabled",
                        isOn: Binding(
                            get: { server.enabled },
                            set: { appState.mcp.setEnabled($0, for: server.id) }
                        )
                    )
                    .toggleStyle(.switch)
                    .labelsHidden()

                    Button("Done") {
                        dismiss()
                    }
                    .buttonStyle(.charcoalProminent)
                    .controlSize(.small)
                }
            }
            .padding(AppSpacing.medium)

            Divider()

            // Scrollable Content
            ScrollView {
                VStack(alignment: .leading, spacing: AppSemanticSpacing.settingsSectionGap) {
                    if let note = server.note, !note.isEmpty {
                        Text(note)
                            .foregroundStyle(AppColors.textSecondary)
                            .textSelection(.enabled)
                    }
                    // Status Section
                    statusView
                    if let runtimeActionError {
                        InlineStatus(kind: .error, message: "\(runtimeActionError)")
                    }

                    if server.requiresReview {
                        SettingsSection(
                            title: "Imported Fields Need Review",
                            description: "Limare does not understand these imported fields and has not applied them: \((server.quarantinedFields ?? []).joined(separator: ", ")). Their values are held in secure storage. The connection stays off until they are discarded."
                        ) {
                            Button("Discard Imported Fields") {
                                do { try appState.mcp.discardQuarantinedFields(serverID: server.id) }
                                catch { appState.mcp.setServerStatus(.failed(message: String(localized: "The imported fields could not be discarded."), kind: .credentialStorage), for: server.id) }
                            }
                        }
                    }

                    // Tools Section
                    SettingsSection(
                        title: "Tools",
                        description: "\(tools.count) tools discovered"
                    ) {
                        HStack {
                            Text(tools.isEmpty ? "No tools available from this server." : "\(tools.count) tools ready for agent execution.")
                                .font(.body)
                                .foregroundStyle(AppColors.textSecondary)

                            Spacer()

                            Button("View Tools (\(tools.count))") {
                                state.managementRoute = .tools
                            }
                            .controlSize(.small)
                            .disabled(tools.isEmpty)
                        }
                    }

                    // Connection Section
                    SettingsSection(
                        title: "Connection Details",
                        description: server.isHTTP ? "Remote HTTP Endpoint" : "Local Process Command"
                    ) {
                        VStack(alignment: .leading, spacing: AppSpacing.small) {
                            Text(server.transportSummary)
                                .font(.system(.caption, design: .monospaced))
                                .foregroundStyle(AppColors.textPrimary)
                                .textSelection(.enabled)
                                .padding(AppSpacing.small)
                                .frame(maxWidth: .infinity, alignment: .leading)
                                .background(AppColors.surfaceSecondary)
                                .clipShape(RoundedRectangle(cornerRadius: AppRadius.small))

                            HStack {
                                Spacer()
                                Button("Edit Connection…") {
                                    state.managementRoute = .edit
                                }
                                .controlSize(.small)
                            }
                        }
                    }
                }
                .padding(AppSpacing.medium)
            }

            Divider()

            // Footer Actions
            HStack(spacing: AppSpacing.medium) {
                Button("Reconnect") { perform("reconnect") }
                .controlSize(.small)
                .disabled(!server.enabled)

                if usesOAuth && appState.mcp.credentialPresence(serverID: server.id, key: MCPSecretKey.oauthToken) == .present {
                    Button("Sign Out") { perform("logout") }
                    .controlSize(.small)
                    .disabled(!server.enabled)
                    .help("Forget the OAuth token stored for this connection")
                } else if let authenticateTitle {
                    Button(authenticateTitle) { authenticate() }
                        .controlSize(.small)
                        .disabled(!server.enabled || status == .signingIn)
                }

                Button(didCopyConfig ? "✓ Copied" : "Copy Config") {
                    if let json = appState.mcp.exportJSON(for: server.id, redacted: true) {
                        NSPasteboard.general.clearContents()
                        NSPasteboard.general.setString(json, forType: .string)
                        didCopyConfig = true
                        Task {
                            try? await Task.sleep(nanoseconds: 1_500_000_000)
                            didCopyConfig = false
                        }
                    }
                }
                .controlSize(.small)

                Spacer()

                Button("Delete MCP…", role: .destructive) {
                    state.pendingDeleteServerID = server.id
                }
                .controlSize(.small)
                .foregroundStyle(AppColors.statusError)
            }
            .padding(.horizontal, AppSpacing.medium)
            .padding(.vertical, AppSpacing.small)
            .background(AppColors.surfaceSecondary.opacity(0.4))
        }
    }

    @ViewBuilder
    private var statusView: some View {
        if !server.enabled {
            InlineStatus(
                kind: .info,
                message: "Connection is currently turned off."
            )
        } else {
            switch status {
            case .connected(let toolCount):
                InlineStatus(
                    kind: toolCount == 0 ? .warning : .success,
                    message: toolCount == 0 ? "Connected · no tools discovered" : "Connected and ready · \(toolCount) tools available"
                )
            case .connecting:
                InlineStatus(
                    kind: .warning,
                    message: "Connecting to server…"
                )
            case .configSaved:
                InlineStatus(
                    kind: .info,
                    message: "Configuration saved."
                )
            case .credentialRequired:
                VStack(alignment: .leading, spacing: AppSpacing.small) {
                    InlineStatus(
                        kind: .warning,
                        message: appState.mcp.missingCredentials[server.id].map { "This connection needs: \(ListFormatter.localizedString(byJoining: $0))." }
                            ?? "This connection needs an access token."
                    )
                    Button("Enter Credentials…") { authenticate() }
                        .controlSize(.small)
                }
            case .signInRequired:
                VStack(alignment: .leading, spacing: AppSpacing.small) {
                    InlineStatus(
                        kind: .warning,
                        message: "This server uses OAuth. Sign in through your browser to connect."
                    )
                    Button("Sign In…") { authenticate() }
                        .controlSize(.small)
                }
            case .signingIn:
                InlineStatus(
                    kind: .warning,
                    message: "Waiting for you to finish signing in in your browser…"
                )
            case .disconnected:
                InlineStatus(
                    kind: .info,
                    message: "Server is not currently connected."
                )
            case .failed(let message, let kind):
                let classified = MCPErrorClassifier.details(for: kind, message: message)
                let retryAuthenticates = kind == .authentication && authenticateTitle != nil
                ThreeLevelErrorView(
                    explanation: "\(classified.explanation)",
                    recommendedAction: "\(classified.recommendedAction)",
                    technicalDetails: classified.technicalDetails,
                    onRetry: {
                        perform(retryAuthenticates ? "authenticate" : "reconnect")
                    },
                    retryTitle: retryAuthenticates ? (authenticateTitle ?? "Try Again") : "Try Again"
                )
            }
        }
    }
}
