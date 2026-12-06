import SwiftUI
#if canImport(AppKit)
import AppKit
#endif

/// Root container for the Right Work Surface.
/// Hosts the shared Tab Strip and routes to the active surface content (or Launcher when no tabs are open).
public struct WorkSurfaceView: View {
    @Environment(AppState.self) private var appState
    @Environment(WindowSession.self) private var window

    public init() {}

    public var body: some View {
        VStack(spacing: 0) {
            // Always there, empty or not: it holds the add and hide buttons.
            WorkSurfaceTabStrip()

            if window.workSurface.tabs.isEmpty {
                WorkSurfaceLauncherView()
            } else if let activeTab = window.workSurface.activeTab {
                switch activeTab.kind {
                case .browser:
                    BrowserSurfaceView(session: window.workSurface.additionalBrowsers[activeTab.contentID])
                        .id(activeTab.id)
                case .files:
                    FilesSurfaceView(previewStore: window.workSurface.filePreviews[activeTab.contentID])
                        .id(activeTab.id)
                case .changes:
                    ChangesSurfaceView()
                        .id(activeTab.id)
                case .voiceTranscript:
                    VoiceTranscriptSurfaceView(recordID: UUID(uuidString: activeTab.contentID))
                        .id(activeTab.id)
                case .subagents:
                    SubagentsSurfaceView()
                        .id(activeTab.id)
                }
            } else {
                WorkSurfaceLauncherView()
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        // A white sheet lying on the canvas, its edge a hairline and a soft shadow, rather than
        // a column ruled off from the chat. Its content is clipped to the rounded corners.
        .background(AppColors.workSurface)
        .clipShape(RoundedRectangle(cornerRadius: AppRadius.workSurfaceSheet, style: .continuous))
        .background(
            RoundedRectangle(cornerRadius: AppRadius.workSurfaceSheet, style: .continuous)
                .fill(AppColors.workSurface)
                .shadow(color: .black.opacity(0.04), radius: 12, x: 0, y: 4)
        )
        .overlay(
            RoundedRectangle(cornerRadius: AppRadius.workSurfaceSheet, style: .continuous)
                .strokeBorder(AppColors.raisedStroke, lineWidth: 1)
        )
    }
}

private struct VoiceTranscriptSurfaceView: View {
    @Environment(AppState.self) private var appState
    let recordID: UUID?
    @State private var copied = false

    private var resolvedRecord: VoiceCallRecord? {
        guard let recordID else { return nil }
        return appState.conversations.voiceCallRecord(id: recordID)?.record
    }

    var body: some View {
        if let record = resolvedRecord {
            VStack(spacing: 0) {
                HStack(spacing: AppSpacing.small) {
                    Text(record.modelName)
                        .font(.caption.weight(.medium))
                        .foregroundStyle(AppColors.textPrimary)
                        .lineLimit(1)

                    Text("·")
                        .foregroundStyle(AppColors.textMuted)

                    Text(formattedTime(record.startedAt))
                        .font(.caption.monospacedDigit())
                        .foregroundStyle(AppColors.textSecondary)

                    Text("·")
                        .foregroundStyle(AppColors.textMuted)

                    Text(record.formattedDuration)
                        .font(.caption.monospacedDigit())
                        .foregroundStyle(AppColors.textSecondary)

                    Text("·")
                        .foregroundStyle(AppColors.textMuted)

                    Text("\(record.turns.count) turns")
                        .font(.caption)
                        .foregroundStyle(AppColors.textSecondary)

                    Spacer(minLength: 0)

                    Button {
                        #if canImport(AppKit)
                        NSPasteboard.general.clearContents()
                        NSPasteboard.general.setString(record.markdownDocument(), forType: .string)
                        #endif
                        copied = true
                        DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) {
                            copied = false
                        }
                    } label: {
                        Image(systemName: copied ? "checkmark" : "doc.on.doc")
                            .foregroundStyle(copied ? AppColors.positiveText : AppColors.ghostIdle)
                    }
                    .buttonStyle(GhostIconButtonStyle(size: 24, iconSize: 12))
                    .help("Copy full transcript")
                    .accessibilityLabel("Copy full transcript")
                }
                .padding(.horizontal, AppSpacing.standard)
                .frame(height: 36)

                Rectangle()
                    .fill(AppColors.hairline)
                    .frame(height: 1)

                ScrollView {
                    LazyVStack(alignment: .leading, spacing: AppSpacing.standard) {
                        ForEach(record.turns) { turn in
                            let trimmed = turn.text.trimmingCharacters(in: .whitespacesAndNewlines)
                            if !trimmed.isEmpty {
                                if turn.speaker == .user {
                                    VStack(alignment: .trailing, spacing: AppSpacing.xxSmall) {
                                        Text(trimmed)
                                            .font(.body)
                                            .foregroundStyle(AppColors.textPrimary)
                                            .textSelection(.enabled)
                                            .padding(.horizontal, AppSpacing.medium)
                                            .padding(.vertical, AppSpacing.small + 2)
                                            .background(Color.primary.opacity(0.055))
                                            .clipShape(RoundedRectangle(cornerRadius: AppRadius.bubble, style: .continuous))

                                        Text(formattedTime(turn.timestamp))
                                            .font(.caption2.monospacedDigit())
                                            .foregroundStyle(AppColors.textMuted)
                                            .padding(.trailing, AppSpacing.xxSmall)
                                    }
                                    .frame(maxWidth: .infinity, alignment: .trailing)
                                } else {
                                    Text(trimmed)
                                        .font(.body)
                                        .foregroundStyle(AppColors.textPrimary)
                                        .textSelection(.enabled)
                                        .frame(maxWidth: .infinity, alignment: .leading)
                                }
                            }
                        }
                    }
                    .padding(AppSpacing.large)
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        } else {
            VStack(spacing: AppSpacing.small) {
                Image(systemName: "text.bubble")
                    .font(.system(size: 24))
                    .foregroundStyle(AppColors.textMuted)
                Text("Voice transcript unavailable")
                    .font(.subheadline)
                    .foregroundStyle(AppColors.textSecondary)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
    }

    private func formattedTime(_ date: Date) -> String {
        let formatter = DateFormatter()
        formatter.dateFormat = "HH:mm"
        return formatter.string(from: date)
    }
}
