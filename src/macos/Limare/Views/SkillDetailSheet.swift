import SwiftUI
#if canImport(AppKit)
import AppKit
#endif

// MARK: - Skill Detail Sheet

struct SkillDetailSheet: View {
    @Environment(AppState.self) private var appState
    @Environment(\.dismiss) private var dismiss
    let skill: Skill
    @Bindable var state: SkillsSettingsState
    var onBack: (() -> Void)? = nil

    private var isDescriptionLong: Bool {
        skill.description.count > 120 || skill.description.contains("\n")
    }

    var body: some View {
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
                    Text(skill.name)
                        .font(AppTypography.interfaceTitle2)
                        .foregroundStyle(AppColors.textPrimary)

                    SettingsBadge(skill.location.displayName)
                }

                Spacer()

                HStack(spacing: AppSpacing.medium) {
                    Toggle(
                        "Enabled",
                        isOn: Binding(
                            get: { skill.isEnabled },
                            set: { appState.skills.setEnabled($0, for: skill.id) }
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
                    // Section: What it does (with progressive disclosure)
                    SettingsSection(title: "What it does") {
                        VStack(alignment: .leading, spacing: AppSpacing.xSmall) {
                            if skill.description.isEmpty {
                                Text("No description provided.")
                                    .font(.body)
                                    .foregroundStyle(AppColors.textSecondary)
                            } else {
                                Text(skill.description)
                                    .font(.body)
                                    .foregroundStyle(AppColors.textPrimary)
                                    .lineLimit(state.isDescriptionExpanded ? nil : 3)
                                    .textSelection(.enabled)
                                    .frame(maxWidth: .infinity, alignment: .leading)

                                if isDescriptionLong {
                                    Button(state.isDescriptionExpanded ? "Show less" : "Show more") {
                                        withAnimation(AppMotion.resolved(AppMotion.standard)) {
                                            state.isDescriptionExpanded.toggle()
                                        }
                                    }
                                    .buttonStyle(.plain)
                                    .font(.caption.weight(.medium))
                                    .foregroundStyle(Color.primary.opacity(0.75))
                                    .underline()
                                    .padding(.top, 1)
                                }
                            }
                        }
                    }

                    // Section: Instructions (default collapsed)
                    if !skill.body.isEmpty {
                        DisclosureSection(
                            title: "Instructions",
                            summary: "View full instructions",
                            isExpanded: $state.isInstructionsExpanded
                        ) {
                            ScrollView(.vertical) {
                                Text(skill.body)
                                    .font(.system(.callout, design: .monospaced))
                                    .foregroundStyle(AppColors.textPrimary)
                                    .textSelection(.enabled)
                                    .frame(maxWidth: .infinity, alignment: .leading)
                                    .padding(AppSpacing.small)
                            }
                            .frame(maxHeight: 220)
                            .background(AppColors.surfaceSecondary)
                            .clipShape(RoundedRectangle(cornerRadius: AppRadius.small, style: .continuous))
                        }
                    }
                }
                .padding(AppSpacing.medium)
            }

            Divider()

            // Low-weight Metadata Footer
            HStack {
                if !skill.version.isEmpty {
                    Text("v\(skill.version)")
                        .font(.caption.monospaced())
                        .foregroundStyle(AppColors.textSecondary)
                }

                Spacer()

                Button("Reveal in Finder") {
                    NSWorkspace.shared.activateFileViewerSelecting([skill.fileURL])
                }
                .controlSize(.small)
                .help(skill.sourcePath)
            }
            .padding(.horizontal, AppSpacing.medium)
            .padding(.vertical, AppSpacing.small)
            .background(AppColors.surfaceSecondary.opacity(0.4))
        }
        .frame(minWidth: 480, idealWidth: 540, maxWidth: 600, minHeight: 320, idealHeight: 400, maxHeight: 540)
    }
}
