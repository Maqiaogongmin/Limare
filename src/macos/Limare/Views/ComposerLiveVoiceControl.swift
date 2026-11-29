import SwiftUI
#if canImport(AppKit)
import AppKit
#endif

struct ComposerLiveVoiceButton: View {
    @Environment(AppState.self) private var appState
    @Environment(WindowSession.self) private var window
    @State private var showingSetupHint = false

    private static let brandTeal = Color(red: 0x00 / 255.0, green: 0xB6 / 255.0, blue: 0x99 / 255.0)

    private var liveVoice: LiveVoiceSessionStore { appState.liveVoice }

    private var projectID: UUID? {
        window.conversation?.projectID
    }

    var body: some View {
        let options = liveVoice.availableModels
        let isLive = liveVoice.state.isSessionLive

        if isLive {
            EmptyView()
        } else {
            Button {
                if options.isEmpty {
                    showingSetupHint = true
                } else {
                    liveVoice.start(conversationID: window.conversationID, projectID: projectID)
                }
            } label: {
                Image(systemName: "waveform")
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundStyle(Color.secondary)
                    .frame(width: AppControlHeight.runButton, height: AppControlHeight.runButton)
                    .background(
                        RoundedRectangle(cornerRadius: AppRadius.runButton, style: .continuous)
                            .fill(Color.primary.opacity(0.05))
                    )
                    .contentShape(RoundedRectangle(cornerRadius: AppRadius.runButton, style: .continuous))
            }
            .buttonStyle(.plain)
            .help("Start live voice session")
            .accessibilityLabel("Live Voice")
            .contextMenu {
                LiveVoiceProfileContextMenu(options: options, isLive: false)
            }
            .popover(isPresented: $showingSetupHint, arrowEdge: .top) {
                VStack(alignment: .leading, spacing: AppSpacing.xSmall) {
                    Text("No Live Voice Service Ready")
                        .font(.caption.weight(.semibold))
                    Text("Add a Gemini Live, OpenAI Realtime, GPT-Live, xAI Grok Voice, or Qwen Omni Realtime service in Voice Settings.")
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                    Button("Open Voice Settings") {
                        showingSetupHint = false
                        window.screen = .settingsVoice
                    }
                    .buttonStyle(.charcoalProminent)
                    .controlSize(.small)
                    .padding(.top, 2)
                }
                .padding(AppSpacing.small)
                .frame(width: 240)
            }
        }
    }
}

private struct LiveVoiceProfileContextMenu: View {
    @Environment(AppState.self) private var appState
    @Environment(WindowSession.self) private var window

    let options: [LiveVoiceModelOption]
    let isLive: Bool

    private var liveVoice: LiveVoiceSessionStore { appState.liveVoice }
    private var projectID: UUID? { window.conversation?.projectID }

    var body: some View {
        if options.isEmpty {
            Text("No configured live voice models")
        } else {
            ForEach(options) { option in
                Button {
                    liveVoice.selectOption(option)
                    if !isLive {
                        liveVoice.start(conversationID: window.conversationID, projectID: projectID, option: option)
                    }
                } label: {
                    HStack {
                        if let voice = option.voice, !voice.isEmpty {
                            Text("\(option.resolvedDisplayName) (\(option.protocolKind.displayName) · \(voice))")
                        } else {
                            Text("\(option.resolvedDisplayName) (\(option.protocolKind.displayName))")
                        }
                        if liveVoice.effectiveOption?.entryID == option.entryID {
                            Image(systemName: "checkmark")
                        }
                    }
                }
            }
        }
        Divider()
        Button("Voice Settings…") {
            window.screen = .settingsVoice
        }
    }
}

enum LiveVoiceMatrixOrbState: CaseIterable, Hashable {
    case idle
    case listening
    case thinking
}

@MainActor
private final class LiveVoiceMatrixOrbEngine {
    private static let stiffness = 180.0
    private static let damping = 26.0
    private static let attack = 0.22
    private static let release = 0.08
    private static let blend = 0.16

    private static let targetScales: [LiveVoiceMatrixOrbState: Double] = [
        .idle: 0.88,
        .listening: 1.0,
        .thinking: 0.92,
    ]

    private static let orbiters: [(radius: Double, speed: Double, phase: Double, spread: Double)] = [
        (0.62, 2.2, 0.0, 0.42),
        (0.4, -1.7, 2.1, 0.36),
        (0.8, 1.15, 4.0, 0.34),
    ]

    private var t = 0.0
    private var amplitude = 0.0
    private var scale = 1.0
    private var velocity = 0.0
    private var weights: [LiveVoiceMatrixOrbState: Double] = [:]
    private var lastDate: Date?

    func step(
        now: Date,
        targetState: LiveVoiceMatrixOrbState,
        rawLevel: Double,
        reducedMotion: Bool
    ) {
        let clampedLevel = min(1.0, max(0.0, rawLevel))
        let targetScale = Self.targetScales[targetState] ?? 1.0

        if lastDate == nil {
            for s in LiveVoiceMatrixOrbState.allCases {
                weights[s] = (s == targetState) ? 1.0 : 0.0
            }
            scale = targetScale
            amplitude = clampedLevel
            lastDate = now
            return
        }

        let rawDelta = now.timeIntervalSince(lastDate ?? now)
        let dt = min(max(rawDelta, 0.0), 0.05)
        lastDate = now

        if reducedMotion {
            for s in LiveVoiceMatrixOrbState.allCases {
                weights[s] = (s == targetState) ? 1.0 : 0.0
            }
            scale = targetScale
            velocity = 0.0
            amplitude = clampedLevel
            t = 0.0
            return
        }

        t += dt
        let rate = clampedLevel > amplitude ? Self.attack : Self.release
        let ampStep = 1.0 - pow(1.0 - rate, dt * 60.0)
        amplitude += (clampedLevel - amplitude) * ampStep

        let blendStep = 1.0 - pow(1.0 - Self.blend, dt * 60.0)
        for s in LiveVoiceMatrixOrbState.allCases {
            let current = weights[s] ?? 0.0
            let goal = (s == targetState) ? 1.0 : 0.0
            weights[s] = current + (goal - current) * blendStep
        }

        velocity += (-Self.stiffness * (scale - targetScale) - Self.damping * velocity) * dt
        scale += velocity * dt
    }

    func draw(
        in context: inout GraphicsContext,
        size: CGFloat,
        color: Color,
        dots: Int,
        displayScale: CGFloat,
        dimmed: Bool
    ) {
        let grid = max(3, dots)
        let half = Double(grid - 1) / 2.0
        let side = Double(size)
        let spacing = (side * 0.74) / Double(grid - 1)
        let maxRadius = spacing * 0.6
        let center = side / 2.0
        let pixelScale = max(1.0, Double(displayScale))
        let shading = GraphicsContext.Shading.color(color)

        context.opacity = dimmed ? 0.45 : 1.0

        for iy in 0..<grid {
            for ix in 0..<grid {
                let nx = (Double(ix) - half) / half
                let ny = (Double(iy) - half) / half
                let d = hypot(nx, ny)
                if d > 1.12 { continue }

                var blended = 0.0
                for s in LiveVoiceMatrixOrbState.allCases {
                    let w = weights[s] ?? 0.0
                    if w < 0.001 { continue }
                    blended += w * Self.intensity(for: s, d: d, nx: nx, ny: ny, t: t, amplitude: amplitude)
                }

                let clampedIntensity = min(1.0, max(0.0, blended))
                let radius = maxRadius * exp(-d * d * 1.7) * clampedIntensity * scale
                if radius * pixelScale < 0.5 { continue }

                let cx = center + (Double(ix) - half) * spacing * scale
                let cy = center + (Double(iy) - half) * spacing * scale
                let rect = CGRect(
                    x: cx - radius,
                    y: cy - radius,
                    width: radius * 2.0,
                    height: radius * 2.0
                )
                context.fill(Path(ellipseIn: rect), with: shading)
            }
        }
    }

    private static func intensity(
        for orbState: LiveVoiceMatrixOrbState,
        d: Double,
        nx: Double,
        ny: Double,
        t: Double,
        amplitude: Double
    ) -> Double {
        switch orbState {
        case .listening:
            let ripple = 0.5 + 0.5 * sin(d * 4.2 - t * 3.0)
            return 0.32 + amplitude * (0.34 + 0.38 * ripple)

        case .thinking:
            var heat = 0.0
            for orbiter in orbiters {
                let angle = t * orbiter.speed + orbiter.phase
                let dx = nx - cos(angle) * orbiter.radius
                let dy = ny - sin(angle) * orbiter.radius
                heat += exp(-(dx * dx + dy * dy) / (orbiter.spread * orbiter.spread))
            }
            return 0.26 + 0.8 * min(1.0, heat)

        case .idle:
            return 0.62 + 0.12 * sin(t * 1.05 - d * 2.4)
        }
    }
}

struct LiveVoiceMatrixOrbView: View {
    let state: LiveVoiceMatrixOrbState
    let level: Double
    let size: CGFloat
    let color: Color
    let dots: Int
    let dimmed: Bool

    @Environment(\.displayScale) private var displayScale
    @Environment(\.accessibilityReduceMotion) private var accessibilityReduceMotion
    @State private var engine = LiveVoiceMatrixOrbEngine()

    var body: some View {
        let osReduceMotion: Bool = {
            #if canImport(AppKit)
            return NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
            #else
            return false
            #endif
        }()
        let reduceMotion = accessibilityReduceMotion || osReduceMotion

        TimelineView(.animation(paused: reduceMotion)) { timeline in
            Canvas { context, _ in
                engine.step(
                    now: timeline.date,
                    targetState: state,
                    rawLevel: level,
                    reducedMotion: reduceMotion
                )
                engine.draw(
                    in: &context,
                    size: size,
                    color: color,
                    dots: dots,
                    displayScale: displayScale,
                    dimmed: dimmed
                )
            }
            .frame(width: size, height: size)
        }
    }
}

struct ComposerLiveVoiceBanner: View {
    @Environment(AppState.self) private var appState
    @Environment(WindowSession.self) private var window

    private static let brandTeal = Color(red: 0x00 / 255.0, green: 0xB6 / 255.0, blue: 0x99 / 255.0)

    private var liveVoice: LiveVoiceSessionStore { appState.liveVoice }

    var body: some View {
        switch liveVoice.state {
        case .idle:
            EmptyView()

        case .disconnected(let reason):
            HStack(spacing: AppSpacing.small) {
                Circle()
                    .fill(AppColors.statusError)
                    .frame(width: 7, height: 7)
                Text("\(liveVoice.activeModelName ?? String(localized: "Live Voice")) · \(reason)")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(2)
                Spacer(minLength: 0)
                Button("Retry") {
                    liveVoice.retry(conversationID: window.conversationID, projectID: window.conversation?.projectID)
                }
                .font(.caption.weight(.semibold))
                .buttonStyle(.plain)
                .foregroundStyle(Color.accentColor)

                Button("Dismiss") {
                    liveVoice.dismissDisconnected()
                }
                .font(.caption)
                .buttonStyle(.plain)
                .foregroundStyle(.secondary)
            }
            .padding(.horizontal, AppSpacing.small)
            .padding(.vertical, AppSpacing.xSmall)
            .background(AppColors.surfaceElevated)
            .clipShape(RoundedRectangle(cornerRadius: AppRadius.card, style: .continuous))

        case .requestingPermission, .connecting, .active, .reconnecting:
            VStack(alignment: .leading, spacing: AppSpacing.xSmall) {
                Rectangle()
                    .fill(AppColors.hairline)
                    .frame(height: 1)

                HStack(spacing: AppSpacing.medium) {
                    LiveVoiceMatrixOrbView(
                        state: matrixOrbState,
                        level: matrixOrbLevel,
                        size: 30,
                        color: Self.brandTeal,
                        dots: 7,
                        dimmed: isOrbMuted
                    )
                    .accessibilityLabel(statusAccessibilityLabel)

                    VStack(alignment: .leading, spacing: 2) {
                        if let latestTurn = visibleTurns.last {
                            let turnText = latestTurn.text.trimmingCharacters(in: .whitespacesAndNewlines)
                            HStack(spacing: AppSpacing.xxSmall) {
                                if latestTurn.speaker == .user {
                                    Text("You:")
                                        .font(.caption.weight(.semibold))
                                        .foregroundStyle(.secondary)
                                }
                                Text(turnText)
                                    .font(.subheadline)
                                    .foregroundStyle(latestTurn.speaker == .user ? AppColors.textPrimary : .secondary)
                                    .lineLimit(2)
                                    .truncationMode(.tail)
                            }
                        } else {
                            Text(primaryStatusText)
                                .font(.subheadline.weight(.medium))
                                .foregroundStyle(AppColors.textPrimary)
                                .lineLimit(1)
                        }

                        HStack(spacing: AppSpacing.xSmall) {
                            Text(secondaryStatusLine)
                                .font(.caption2)
                                .foregroundStyle(.secondary)
                                .lineLimit(1)
                                .truncationMode(.tail)

                            if let boundID = liveVoice.boundConversationID,
                               boundID != window.conversationID,
                               let record = appState.conversations.conversations.first(where: { $0.id == boundID }) {
                                Button("Open Chat") {
                                    window.show(record)
                                }
                                .font(.caption2.weight(.semibold))
                                .buttonStyle(.plain)
                                .foregroundStyle(Color.accentColor)
                            }
                        }
                    }

                    Spacer(minLength: AppSpacing.small)

                    HStack(spacing: AppSpacing.xxSmall) {
                        if liveVoice.state == .active || liveVoice.state == .reconnecting {
                            LiveVoicePauseButton(isMuted: liveVoice.isMuted) {
                                liveVoice.toggleMute()
                            }
                        }

                        LiveVoiceHangUpButton {
                            liveVoice.hangUp()
                        }
                        .contextMenu {
                            LiveVoiceProfileContextMenu(options: liveVoice.availableModels, isLive: true)
                        }
                    }
                }
                .padding(.horizontal, AppSpacing.xSmall)
                .padding(.top, AppSpacing.xSmall)
                .padding(.bottom, AppSpacing.xxSmall)

                if let err = liveVoice.errorMessage, !err.isEmpty {
                    VoiceErrorCapsule(message: err) {
                        liveVoice.clearError()
                    }
                }
            }
        }
    }

    private var visibleTurns: [LiveVoiceTranscriptTurn] {
        Array(liveVoice.transcriptTurns.filter {
            !$0.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        }.suffix(2))
    }

    private var hasLocalQueueBanner: Bool {
        guard let id = window.conversationID else { return false }
        return appState.conversationRuns.queuedInputCount(for: id) > 0
    }

    private var primaryStatusText: String {
        switch liveVoice.state {
        case .requestingPermission:
            return String(localized: "Requesting microphone access…")
        case .connecting:
            return String(localized: "Connecting…")
        case .reconnecting:
            return String(localized: "Reconnecting…")
        case .active:
            return liveVoice.isMuted ? String(localized: "Muted") : String(localized: "Listening…")
        case .idle, .disconnected:
            return ""
        }
    }

    private var secondaryStatusLine: String {
        let model = liveVoice.activeModelName ?? String(localized: "Live Voice")
        guard let status = subtleStatusText, !status.isEmpty else {
            return model
        }
        return "\(model) · \(status)"
    }

    private var isOrbMuted: Bool {
        liveVoice.state == .active && liveVoice.isMuted && liveVoice.outputAudioLevel < 0.02
    }

    private var matrixOrbState: LiveVoiceMatrixOrbState {
        switch liveVoice.state {
        case .requestingPermission, .connecting, .reconnecting:
            return .thinking
        case .active:
            if liveVoice.activeDelegationCount > 0 {
                return .thinking
            }
            return isOrbMuted ? .idle : .listening
        case .idle, .disconnected:
            return .idle
        }
    }

    private var matrixOrbLevel: Double {
        if isOrbMuted { return 0.0 }
        let energy = Double(min(1.0, max(0.0, liveVoice.audioEnergy)))
        if liveVoice.state == .active && liveVoice.activeDelegationCount == 0 {
            return max(energy, 0.12)
        }
        return energy
    }

    private var subtleStatusText: String? {
        switch liveVoice.state {
        case .requestingPermission:
            return String(localized: "Requesting microphone access…")
        case .connecting:
            return String(localized: "Connecting…")
        case .reconnecting:
            return String(localized: "Reconnecting…")
        case .active:
            if liveVoice.isMuted {
                return String(localized: "Muted")
            }
            if let notice = liveVoice.lastStatusNotice, !notice.isEmpty {
                if hasLocalQueueBanner && notice == String(localized: "Background task queued") {
                    return String(localized: "Listening")
                }
                return notice
            }
            return String(localized: "Listening")
        case .idle, .disconnected:
            return nil
        }
    }

    private var statusAccessibilityLabel: String {
        let label = liveVoice.activeModelName ?? String(localized: "Live Voice")
        switch liveVoice.state {
        case .idle: return label
        case .requestingPermission: return "\(label) · Requesting microphone access"
        case .connecting: return "\(label) · Connecting"
        case .active: return liveVoice.isMuted ? "\(label) · Muted" : "\(label) · Live"
        case .reconnecting: return "\(label) · Reconnecting"
        case .disconnected(let reason): return "\(label) · Disconnected: \(reason)"
        }
    }
}

private struct LiveVoicePauseButton: View {
    let isMuted: Bool
    let action: () -> Void
    @State private var isHovering = false

    var body: some View {
        Button(action: action) {
            Image(systemName: isMuted ? "play.fill" : "pause.fill")
                .font(.system(size: 12, weight: .medium))
                .foregroundStyle(isMuted ? AppColors.cautionIcon : (isHovering ? AppColors.textPrimary : AppColors.ghostIdle))
                .frame(width: AppControlHeight.runButton, height: AppControlHeight.runButton)
                .background(
                    RoundedRectangle(cornerRadius: AppRadius.control, style: .continuous)
                        .fill(isMuted ? AppColors.cautionIcon.opacity(isHovering ? 0.18 : 0.12) : (isHovering ? AppColors.ghostHover : .clear))
                )
                .contentShape(RoundedRectangle(cornerRadius: AppRadius.control, style: .continuous))
        }
        .buttonStyle(.plain)
        .onHover { isHovering = $0 }
        .animation(AppMotion.resolved(AppMotion.quick), value: isHovering)
        .help(isMuted ? "Resume listening" : "Pause listening")
        .accessibilityLabel(isMuted ? "Resume listening" : "Pause listening")
    }
}

private struct LiveVoiceHangUpButton: View {
    let action: () -> Void
    @State private var isHovering = false

    var body: some View {
        Button(action: action) {
            Image(systemName: "phone.down.fill")
                .font(.system(size: 12, weight: .medium))
                .foregroundStyle(isHovering ? AppColors.dangerHover : AppColors.ghostIdle)
                .frame(width: AppControlHeight.runButton, height: AppControlHeight.runButton)
                .background(
                    RoundedRectangle(cornerRadius: AppRadius.control, style: .continuous)
                        .fill(isHovering ? AppColors.dangerHover.opacity(0.10) : .clear)
                )
                .contentShape(RoundedRectangle(cornerRadius: AppRadius.control, style: .continuous))
        }
        .buttonStyle(.plain)
        .onHover { isHovering = $0 }
        .animation(AppMotion.resolved(AppMotion.quick), value: isHovering)
        .help("Hang up live voice session")
        .accessibilityLabel("Hang up live voice session")
    }
}
