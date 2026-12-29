import SwiftUI

struct GeneralSettingsView: View {
    @Environment(AppState.self) private var appState
    @AppStorage(AppearancePreference.storageKey) private var appearance: AppearancePreference = .system
    @AppStorage(StreamingSendPreference.storageKey) private var streamingSendPreference: StreamingSendPreference = .queue
    @AppStorage(BackgroundActivityNotifier.enabledKey) private var backgroundAlerts = false
    @State private var notificationsDenied = false

    var body: some View {
        @Bindable var typography = appState.typography
        SettingsPage {
            SettingsSection(title: "About Limare") {
                SettingsRow("Version") {
                    Text(LimareBuild.current.displayVersion)
                }
                // Three of a kind: two pages on the web and the licenses panel.
                HStack(spacing: AppSpacing.small) {
                    Link("Privacy", destination: URL(string: "https://limare.app/privacy/")!)
                    Link("Support", destination: URL(string: "https://limare.app/support/")!)
                    Button("Licenses") { NSApp.orderFrontStandardAboutPanel(nil) }
                }
                .buttonStyle(.settingsOutline)
            }

            SettingsSection(title: "Language") {
                LanguageSettingsRow()
            }

            // Appearance Section
            SettingsSection(title: "Appearance") {
                SettingsRow("Theme") {
                    SettingsSegmentedPicker(
                        selection: $appearance,
                        options: AppearancePreference.allCases.map { (value: $0, title: $0.displayName) }
                    )
                    .frame(width: 220)
                    .accessibilityLabel("Theme")
                    .onChange(of: appearance) { _, newPref in
                        newPref.apply()
                    }
                }

                SettingsDivider()

                SettingsRow("Interface") {
                    Picker("", selection: $typography.interfaceSize) {
                        ForEach(TypographyPreferences.interfaceSizeOptions, id: \.self) { size in
                            Text(TypographyPreferences.formatSize(size)).tag(size)
                        }
                    }
                    .frame(width: 100)
                    .labelsHidden()
                }

                SettingsRow("Conversation") {
                    Picker("", selection: $typography.conversationSize) {
                        ForEach(TypographyPreferences.conversationSizeOptions, id: \.self) { size in
                            Text(TypographyPreferences.formatSize(size)).tag(size)
                        }
                    }
                    .frame(width: 100)
                    .labelsHidden()
                }

                SettingsRow("Code") {
                    Picker("", selection: $typography.codeSize) {
                        ForEach(TypographyPreferences.codeSizeOptions, id: \.self) { size in
                            Text(TypographyPreferences.formatSize(size)).tag(size)
                        }
                    }
                    .frame(width: 100)
                    .labelsHidden()
                }
            }

            // Composer & Run Section
            SettingsSection(title: "Composer & Run") {
                SettingsRow("When Agent is Running") {
                    Picker("", selection: $streamingSendPreference) {
                        ForEach(StreamingSendPreference.allCases) { pref in
                            Text(pref.displayName).tag(pref)
                        }
                    }
                    .frame(width: 180)
                    .labelsHidden()
                }
            }

            // Background alerts and Computer Use share one card, a rule between them.
            SettingsSection(title: "Notifications & Capabilities") {
                SettingsRow("Background Alerts") {
                    Toggle(
                        "",
                        isOn: Binding(
                            get: { backgroundAlerts },
                            set: { enabled in
                                guard enabled else {
                                    backgroundAlerts = false
                                    return
                                }
                                Task {
                                    let allowed = await appState.backgroundNotifier.requestAuthorizationIfNeeded()
                                    backgroundAlerts = allowed
                                    notificationsDenied = !allowed
                                }
                            }
                        )
                    )
                    .toggleStyle(.switch)
                    .controlSize(.small)
                    .labelsHidden()
                    .accessibilityIdentifier("settings.general.backgroundAlerts")
                    .accessibilityLabel("Background Alerts")
                }
                if notificationsDenied {
                    InlineStatus(
                        kind: .error,
                        message: "Notifications are off for Limare in System Settings.",
                        actionTitle: "Open System Settings",
                        onAction: { PrivacySettingsOpener.openNotificationSettings() }
                    )
                }
            }
            .task {
                notificationsDenied = await appState.backgroundNotifier.isDenied()
                if notificationsDenied { backgroundAlerts = false }
            }

            // Default Workspace Section
            SettingsSection(title: "Workspace") {
                if let errorMessage = appState.workspace.errorMessage {
                    InlineStatus(kind: .error, message: "\(errorMessage)")
                }

                if let workspace = appState.workspace.configuration {
                    SettingsRow("Default Workspace") {
                        HStack(spacing: AppSpacing.small) {
                            Button("Change…") {
                                appState.workspace.chooseWorkspace()
                            }

                            Button("Clear") {
                                appState.workspace.clearWorkspace()
                            }
                        }
                        .buttonStyle(.settingsOutline)
                    }

                    SettingsDivider()

                    HStack(spacing: AppSpacing.small) {
                        Image(systemName: "folder")
                            .foregroundStyle(AppColors.textSecondary)
                        Text(workspace.path)
                            .font(.caption.monospaced())
                            .foregroundStyle(AppColors.textSecondary)
                            .textSelection(.enabled)
                            .lineLimit(1)
                            .truncationMode(.middle)
                            .help(workspace.path)
                        Spacer()
                    }
                    .padding(.vertical, AppSpacing.xxSmall)
                } else {
                    SettingsRow("Default Workspace") {
                        Button("Choose…") {
                            appState.workspace.chooseWorkspace()
                        }
                        .buttonStyle(.settingsOutline)
                    }
                }
            }

            WorktreeSettingsSection()
        }
    }
}

/// The display language. "System" follows macOS; the other choices are the languages the app
/// ships (see AppLanguage). The new language applies at the next launch, so the row offers a
/// relaunch until the language in effect matches the choice.
private struct LanguageSettingsRow: View {
    /// "" stands for following the system, so the picker can tag it.
    @State private var selection = AppLanguage.selected ?? ""

    private var needsRelaunch: Bool {
        let wanted = selection.isEmpty ? AppLanguage.systemResolved : selection
        return wanted != AppLanguage.inEffect
    }

    var body: some View {
        SettingsRow("Language") {
            Picker("", selection: $selection) {
                Text("System").tag("")
                Divider()
                ForEach(AppLanguage.available, id: \.self) { language in
                    Text(verbatim: AppLanguage.displayName(for: language)).tag(language)
                }
            }
            .frame(width: 180)
            .labelsHidden()
            .accessibilityIdentifier("settings.general.language")
            .accessibilityLabel("Language")
            .onChange(of: selection) { _, language in
                AppLanguage.select(language.isEmpty ? nil : language)
            }
        }
        if needsRelaunch {
            InlineStatus(
                kind: .info,
                message: "Limare will use the new language after it restarts.",
                actionTitle: "Restart Now",
                onAction: { AppLanguage.relaunch() }
            )
        }
    }
}
