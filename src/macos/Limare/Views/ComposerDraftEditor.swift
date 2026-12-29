import SwiftUI
import AppKit

/// A key the composer's open command menu may take before the editor does.
public enum ComposerMenuKey {
    case up, down, accept, complete, dismiss
}

struct ComposerScrollOverflowEdges: Equatable {
    let top: Bool
    let bottom: Bool
    static let none = ComposerScrollOverflowEdges(top: false, bottom: false)

    static func evaluate(
        visibleMinY: CGFloat,
        visibleHeight: CGFloat,
        documentHeight: CGFloat,
        tolerance: CGFloat = 1
    ) -> ComposerScrollOverflowEdges {
        guard visibleHeight > 0, documentHeight > visibleHeight + tolerance else {
            return .none
        }
        return ComposerScrollOverflowEdges(
            top: visibleMinY > tolerance,
            bottom: (visibleMinY + visibleHeight) < (documentHeight - tolerance)
        )
    }
}

public struct ComposerDraftEditor: View {
    @Binding var text: String
    var placeholder: String
    var onSend: () -> Void
    var onFocusChange: ((Bool) -> Void)?
    var onFilesDropped: (([URL]) -> Void)? = nil
    var onContentHeightChange: ((CGFloat) -> Void)?
    /// Offered navigation keys first; returns whether it used the key.
    var onMenuKey: ((ComposerMenuKey) -> Bool)? = nil
    /// A change makes the editor first responder (the Focus Composer command).
    var focusToken: Int = 0
    var focusAtEnd: Bool = false
    @State private var scrollOverflow: ComposerScrollOverflowEdges = .none

    public init(
        text: Binding<String>,
        placeholder: String = String(localized: "Ask anything, @ to mention files or tools…"),
        onSend: @escaping () -> Void,
        onFocusChange: ((Bool) -> Void)? = nil,
        onContentHeightChange: ((CGFloat) -> Void)? = nil,
        onFilesDropped: (([URL]) -> Void)? = nil,
        onMenuKey: ((ComposerMenuKey) -> Bool)? = nil,
        focusToken: Int = 0,
        focusAtEnd: Bool = false
    ) {
        self._text = text
        self.onMenuKey = onMenuKey
        self.focusToken = focusToken
        self.focusAtEnd = focusAtEnd
        self.placeholder = placeholder
        self.onFilesDropped = onFilesDropped
        self.onSend = onSend
        self.onFocusChange = onFocusChange
        self.onContentHeightChange = onContentHeightChange
    }

    public var body: some View {
        NativeDraftTextViewRepresentable(
            text: $text,
            placeholder: placeholder,
            font: AppTypography.chatNSFont,
            onFilesDropped: onFilesDropped,
            onSend: onSend,
            onFocusChange: { isFocused in
                onFocusChange?(isFocused)
            },
            onContentHeightChange: onContentHeightChange,
            onScrollOverflowChange: { overflow in
                scrollOverflow = overflow
            },
            onMenuKey: onMenuKey,
            focusToken: focusToken,
            focusAtEnd: focusAtEnd
        )
        .overlay {
            VStack(spacing: 0) {
                if scrollOverflow.top {
                    scrollEdgeFadeGradient(fromOuterEdge: .top)
                }
                Spacer(minLength: 0)
                if scrollOverflow.bottom {
                    scrollEdgeFadeGradient(fromOuterEdge: .bottom)
                }
            }
            .animation(.easeOut(duration: 0.15), value: scrollOverflow)
            .allowsHitTesting(false)
        }
    }

    private func scrollEdgeFadeGradient(fromOuterEdge edge: Edge) -> some View {
        let startPoint: UnitPoint = edge == .top ? .top : .bottom
        let endPoint: UnitPoint = edge == .top ? .bottom : .top
        return LinearGradient(
            stops: AppLayout.scrollEdgeFadeStops(color: AppColors.raisedSurface, inverted: true),
            startPoint: startPoint,
            endPoint: endPoint
        )
        .frame(height: AppLayout.composerScrollEdgeFade)
    }
}

// MARK: - AppKit Representable

@MainActor
struct NativeDraftTextViewRepresentable: NSViewRepresentable {
    @Binding var text: String
    let placeholder: String
    let font: NSFont
    let onFilesDropped: (([URL]) -> Void)?
    let onSend: () -> Void
    let onFocusChange: (Bool) -> Void
    let onContentHeightChange: ((CGFloat) -> Void)?
    var onScrollOverflowChange: ((ComposerScrollOverflowEdges) -> Void)? = nil
    let onMenuKey: ((ComposerMenuKey) -> Bool)?
    let focusToken: Int
    var focusAtEnd: Bool = false

    func makeCoordinator() -> Coordinator {
        Coordinator(self)
    }

    func makeNSView(context: Context) -> NSScrollView {
        let scrollView = NSScrollView()
        scrollView.drawsBackground = false
        scrollView.borderType = .noBorder
        scrollView.hasVerticalScroller = true
        scrollView.hasHorizontalScroller = false
        scrollView.autohidesScrollers = true
        scrollView.verticalScrollElasticity = .automatic

        scrollView.postsFrameChangedNotifications = true
        scrollView.contentView.postsBoundsChangedNotifications = true

        let contentSize = scrollView.contentSize
        // TextKit 2, the platform's text system. AppKit's click-to-place selection is built on
        // it; under TextKit 1 a click on the empty last line put the caret back on the line above.
        // Nothing here may touch `layoutManager`, which would switch the view back to TextKit 1.
        let textView = NativeAppKitDraftTextView(usingTextLayoutManager: true)
        textView.frame = NSRect(origin: .zero, size: contentSize)
        textView.textContainer?.containerSize = NSSize(width: contentSize.width, height: CGFloat.greatestFiniteMagnitude)
        textView.textContainer?.widthTracksTextView = true
        textView.minSize = NSSize(width: 0, height: 0)
        textView.maxSize = NSSize(width: CGFloat.greatestFiniteMagnitude, height: CGFloat.greatestFiniteMagnitude)
        textView.isVerticallyResizable = true
        textView.isHorizontallyResizable = false
        textView.autoresizingMask = [.width]
        textView.onFilesDropped = onFilesDropped
        textView.onSend = onSend
        textView.onFocusChange = { [weak coordinator = context.coordinator] focused in
            coordinator?.reportFocusChange(focused)
        }
        textView.onMenuKey = onMenuKey
        textView.onMarkedTextChange = { [weak coordinator = context.coordinator] in
            coordinator?.markedTextDidChange()
        }
        textView.placeholder = placeholder
        textView.delegate = context.coordinator
        textView.drawsBackground = false
        textView.font = font
        textView.textColor = NSColor.labelColor
        textView.isRichText = false
        textView.isAutomaticQuoteSubstitutionEnabled = false
        textView.isAutomaticDashSubstitutionEnabled = false
        textView.isAutomaticSpellingCorrectionEnabled = true
        textView.allowsUndo = true
        textView.textContainerInset = NSSize(width: 4, height: 4)

        scrollView.documentView = textView
        context.coordinator.textView = textView
        context.coordinator.scrollView = scrollView
        context.coordinator.lastFocusToken = focusToken
        context.coordinator.setupScrollViewObserver(scrollView)

        context.coordinator.scheduleMeasureAndReportHeight()

        return scrollView
    }

    func updateNSView(_ nsView: NSScrollView, context: Context) {
        guard let textView = nsView.documentView as? NativeAppKitDraftTextView else { return }
        context.coordinator.parent = self
        textView.onFilesDropped = onFilesDropped
        textView.onSend = onSend
        textView.onFocusChange = { [weak coordinator = context.coordinator] focused in
            coordinator?.reportFocusChange(focused)
        }
        textView.onMenuKey = onMenuKey
        textView.placeholder = placeholder
        if context.coordinator.lastFocusToken != focusToken {
            context.coordinator.lastFocusToken = focusToken
            // A composer that just appeared is not in its window until this update ends.
            let moveToEnd = focusAtEnd
            DispatchQueue.main.async {
                context.coordinator.synchronizeText()
                textView.window?.makeFirstResponder(textView)
                if moveToEnd {
                    let end = (textView.string as NSString).length
                    textView.setSelectedRange(NSRange(location: end, length: 0))
                    textView.scrollRangeToVisible(textView.selectedRange())
                }
            }
        }

        // The height is reported through a callback that sets SwiftUI state, which must not
        // happen during this update: report it on the next main-loop turn.
        var heightMayHaveChanged = false
        if textView.font != font {
            textView.font = font
            heightMayHaveChanged = true
        }

        // Replacing NSTextView's text can synchronously enter the input method and spin a
        // nested run loop. Doing that while SwiftUI is updating its view graph can deadlock
        // the graph when a conversation switch clears the draft. Apply it after this update.
        context.coordinator.scheduleTextSynchronization()
        if heightMayHaveChanged {
            context.coordinator.scheduleMeasureAndReportHeight()
        }
    }

    @MainActor
    final class Coordinator: NSObject, NSTextViewDelegate {
        var parent: NativeDraftTextViewRepresentable
        weak var textView: NativeAppKitDraftTextView?
        weak var scrollView: NSScrollView?
        var lastFocusToken = 0
        private var textSynchronizationScheduled = false
        private var layoutMeasurementScheduled = false
        private var pendingScrollSelectionToVisible = false
        private var heightReportScheduled = false
        private var pendingHeight: CGFloat?
        private var lastReportedHeight: CGFloat?
        private var overflowReportScheduled = false
        private var pendingOverflow: ComposerScrollOverflowEdges?
        private var lastReportedOverflow: ComposerScrollOverflowEdges?
        nonisolated(unsafe) private var frameObserver: (any NSObjectProtocol)?
        nonisolated(unsafe) private var boundsObserver: (any NSObjectProtocol)?

        init(_ parent: NativeDraftTextViewRepresentable) {
            self.parent = parent
            super.init()
        }

        func reportFocusChange(_ focused: Bool) {
            // AppKit can change focus while SwiftUI is laying out the representable.
            DispatchQueue.main.async { [weak self] in self?.parent.onFocusChange(focused) }
        }

        private func reportHeight(_ height: CGFloat) {
            pendingHeight = height
            guard !heightReportScheduled else { return }
            heightReportScheduled = true
            DispatchQueue.main.async { [weak self] in
                guard let self else { return }
                self.heightReportScheduled = false
                guard let height = self.pendingHeight else { return }
                self.pendingHeight = nil
                guard self.lastReportedHeight != height else { return }
                self.lastReportedHeight = height
                self.parent.onContentHeightChange?(height)
            }
        }

        private func reportScrollOverflow() {
            let edges: ComposerScrollOverflowEdges
            if let sv = scrollView, let textView {
                edges = ComposerScrollOverflowEdges.evaluate(
                    visibleMinY: sv.contentView.bounds.minY,
                    visibleHeight: sv.contentView.bounds.height,
                    documentHeight: textView.frame.height
                )
            } else {
                edges = .none
            }
            pendingOverflow = edges
            guard !overflowReportScheduled else { return }
            overflowReportScheduled = true
            DispatchQueue.main.async { [weak self] in
                guard let self else { return }
                self.overflowReportScheduled = false
                guard let overflow = self.pendingOverflow else { return }
                self.pendingOverflow = nil
                guard self.lastReportedOverflow != overflow else { return }
                self.lastReportedOverflow = overflow
                self.parent.onScrollOverflowChange?(overflow)
            }
        }

        func scheduleTextSynchronization() {
            guard !textSynchronizationScheduled else { return }
            textSynchronizationScheduled = true
            DispatchQueue.main.async { [weak self] in
                guard let self else { return }
                self.textSynchronizationScheduled = false
                self.synchronizeText()
            }
        }

        func synchronizeText() {
            guard let textView, !textView.hasMarkedText() else { return }
            // Read the latest binding, rather than the value from the update that queued this
            // work: the user may have typed or switched conversations again in the meantime.
            let text = parent.text
            guard textView.string != text else { return }
            let selectedRanges = textView.selectedRanges.map(\.rangeValue)
            let caretWasAtEnd = selectedRanges.count == 1
                && selectedRanges[0].length == 0
                && selectedRanges[0].location == (textView.string as NSString).length
            textView.string = text
            textView.needsDisplay = true
            let length = (text as NSString).length
            if caretWasAtEnd {
                textView.setSelectedRange(NSRange(location: length, length: 0))
            } else if !selectedRanges.isEmpty {
                textView.selectedRanges = selectedRanges.map { range in
                    let location = min(range.location, length)
                    return NSValue(range: NSRange(location: location, length: min(range.length, length - location)))
                }
            }
            textView.scrollRangeToVisible(textView.selectedRange())
            measureAndReportHeight()
        }

        func scheduleMeasureAndReportHeight(scrollSelectionToVisible: Bool = false) {
            if scrollSelectionToVisible { pendingScrollSelectionToVisible = true }
            guard !layoutMeasurementScheduled else { return }
            layoutMeasurementScheduled = true
            DispatchQueue.main.async { [weak self] in
                guard let self else { return }
                self.layoutMeasurementScheduled = false
                let shouldScroll = self.pendingScrollSelectionToVisible
                self.pendingScrollSelectionToVisible = false
                self.measureAndReportHeight()
                if shouldScroll, let textView = self.textView {
                    textView.scrollRangeToVisible(textView.selectedRange())
                }
            }
        }

        func setupScrollViewObserver(_ sv: NSScrollView) {
            if let obs = frameObserver {
                NotificationCenter.default.removeObserver(obs)
            }
            if let obs = boundsObserver {
                NotificationCenter.default.removeObserver(obs)
            }
            frameObserver = NotificationCenter.default.addObserver(
                forName: NSView.frameDidChangeNotification,
                object: sv,
                queue: .main
            ) { [weak self] _ in
                MainActor.assumeIsolated {
                    self?.scheduleMeasureAndReportHeight()
                }
            }
            boundsObserver = NotificationCenter.default.addObserver(
                forName: NSView.boundsDidChangeNotification,
                object: sv.contentView,
                queue: .main
            ) { [weak self] _ in
                MainActor.assumeIsolated {
                    self?.reportScrollOverflow()
                }
            }
        }

        deinit {
            if let obs = frameObserver {
                NotificationCenter.default.removeObserver(obs)
            }
            if let obs = boundsObserver {
                NotificationCenter.default.removeObserver(obs)
            }
        }

        func textDidChange(_ notification: Notification) {
            guard let textView else { return }
            textView.needsDisplay = true
            if parent.text != textView.string {
                parent.text = textView.string
            }
            scheduleMeasureAndReportHeight(scrollSelectionToVisible: true)
        }

        /// Marked text is laid out like typed text but sends no `textDidChange`, so a
        /// composition that wraps to a new line must grow the composer here, or the clip view
        /// scrolls the first line out of sight.
        func markedTextDidChange() {
            scheduleMeasureAndReportHeight(scrollSelectionToVisible: true)
            if let textView, !textView.hasMarkedText() { scheduleTextSynchronization() }
        }

        func textViewDidChangeSelection(_ notification: Notification) {
            guard let textView else { return }
            textView.scrollRangeToVisible(textView.selectedRange())
        }

        func measureAndReportHeight() {
            guard let textView,
                  let textLayoutManager = textView.textLayoutManager,
                  let textContainer = textView.textContainer else { return }

            let viewportWidth = scrollView?.contentSize.width ?? textView.frame.width

            // 1. Guard empty text: Immediately snap to composerDraftMinimumHeight (32pt)
            if textView.string.isEmpty {
                let minHeight = AppLayout.composerDraftMinimumHeight
                if viewportWidth > 0 {
                    textView.setFrameSize(NSSize(width: viewportWidth, height: minHeight))
                }
                if let sv = scrollView {
                    sv.contentView.scroll(to: .zero)
                    sv.reflectScrolledClipView(sv.contentView)
                }
                reportHeight(minHeight)
                reportScrollOverflow()
                return
            }

            // 2. Synchronize container and textview width to current viewport BEFORE layout pass
            if viewportWidth > 0 {
                let insetW = textView.textContainerInset.width * 2
                let effectiveWidth = max(1, viewportWidth - insetW)
                if abs(textContainer.containerSize.width - effectiveWidth) > 0.5 {
                    textContainer.containerSize = NSSize(width: effectiveWidth, height: CGFloat.greatestFiniteMagnitude)
                }
                if abs(textView.frame.width - viewportWidth) > 0.5 {
                    textView.setFrameSize(NSSize(width: viewportWidth, height: textView.frame.height))
                }
            }

            // 3. Ensure layout with accurate container width
            textLayoutManager.ensureLayout(for: textLayoutManager.documentRange)
            let usedHeight = textLayoutManager.usageBoundsForTextContainer.height
            let calculated = max(AppLayout.composerDraftMinimumHeight, ceil(usedHeight + textView.textContainerInset.height * 2))

            // 4. Update document frame size and prevent stranded scroll offsets
            if viewportWidth > 0 {
                let targetHeight = max(calculated, scrollView?.contentSize.height ?? calculated)
                if abs(textView.frame.height - targetHeight) > 0.5 || abs(textView.frame.width - viewportWidth) > 0.5 {
                    textView.setFrameSize(NSSize(width: viewportWidth, height: targetHeight))
                }
                if let sv = scrollView, calculated <= sv.contentSize.height {
                    sv.contentView.scroll(to: .zero)
                    sv.reflectScrolledClipView(sv.contentView)
                }
            }

            reportHeight(calculated)
            reportScrollOverflow()
        }
    }
}

// MARK: - AppKit TextView Subclass

final class NativeAppKitDraftTextView: NSTextView {
    var onFilesDropped: (([URL]) -> Void)?

    /// Ends an in-progress input-method composition before the owning conversation changes.
    /// Return the visible content so the old conversation can archive it first.
    func endCompositionForConversationSwitch() -> String? {
        guard hasMarkedText() else { return nil }
        let visibleDraft = string
        inputContext?.discardMarkedText()
        if hasMarkedText() { unmarkText() }
        return visibleDraft
    }

    private func droppedFiles(_ sender: any NSDraggingInfo) -> [URL] {
        (sender.draggingPasteboard.readObjects(forClasses: [NSURL.self], options: [.urlReadingFileURLsOnly: true]) as? [URL]) ?? []
    }

    override func draggingEntered(_ sender: any NSDraggingInfo) -> NSDragOperation {
        droppedFiles(sender).isEmpty ? super.draggingEntered(sender) : .copy
    }

    override func draggingUpdated(_ sender: any NSDraggingInfo) -> NSDragOperation {
        droppedFiles(sender).isEmpty ? super.draggingUpdated(sender) : .copy
    }

    override func performDragOperation(_ sender: any NSDraggingInfo) -> Bool {
        if receiveFileDrop(sender.draggingPasteboard) { return true }
        return super.performDragOperation(sender)
    }

    /// Single native file-drop ingress; ordinary text drops continue through NSTextView.
    func receiveFileDrop(_ pasteboard: NSPasteboard) -> Bool {
        let urls = (pasteboard.readObjects(forClasses: [NSURL.self], options: [.urlReadingFileURLsOnly: true]) as? [URL]) ?? []
        guard !urls.isEmpty, let onFilesDropped else { return false }
        onFilesDropped(urls)
        return true
    }

    var onSend: (() -> Void)?
    var onFocusChange: ((Bool) -> Void)?
    var onMenuKey: ((ComposerMenuKey) -> Bool)?
    var onMarkedTextChange: (() -> Void)?
    static let placeholderMaximumPointSize: CGFloat = 14.5
    var placeholder = "" {
        didSet {
            if placeholder != oldValue { needsDisplay = true }
        }
    }

    override func draw(_ dirtyRect: NSRect) {
        super.draw(dirtyRect)
        guard string.isEmpty, !hasMarkedText(), !placeholder.isEmpty else { return }

        // The hint is lighter than what it stands for: at most 14.5pt, on the typed text's
        // baseline so the caret and the hint's letters share a line.
        let textFont = font ?? NSFont.systemFont(ofSize: NSFont.systemFontSize)
        let placeholderFont = NSFont.systemFont(ofSize: min(Self.placeholderMaximumPointSize, textFont.pointSize))
        let paragraphStyle = NSMutableParagraphStyle()
        paragraphStyle.lineBreakMode = .byTruncatingTail
        let attributes: [NSAttributedString.Key: Any] = [
            .font: placeholderFont,
            .foregroundColor: NSColor.secondaryLabelColor.withAlphaComponent(0.55),
            .paragraphStyle: paragraphStyle
        ]
        // Where typed text starts: the container inset plus the line fragment padding, so the
        // caret sits before the placeholder's first letter rather than on it.
        let horizontalInset = textContainerInset.width + (textContainer?.lineFragmentPadding ?? 0)
        let lineHeight = ceil(placeholderFont.ascender - placeholderFont.descender + placeholderFont.leading) + 2
        let placeholderRect = NSRect(
            x: horizontalInset,
            y: textContainerInset.height + (textFont.ascender - placeholderFont.ascender),
            width: max(0, bounds.width - horizontalInset * 2),
            height: lineHeight
        )
        (placeholder as NSString).draw(in: placeholderRect, withAttributes: attributes)
    }

    override func setMarkedText(_ string: Any, selectedRange: NSRange, replacementRange: NSRange) {
        super.setMarkedText(string, selectedRange: selectedRange, replacementRange: replacementRange)
        needsDisplay = true
        onMarkedTextChange?()
    }

    override func unmarkText() {
        super.unmarkText()
        needsDisplay = true
        onMarkedTextChange?()
    }

    override func becomeFirstResponder() -> Bool {
        let accepted = super.becomeFirstResponder()
        if accepted { onFocusChange?(true) }
        return accepted
    }

    override func resignFirstResponder() -> Bool {
        let accepted = super.resignFirstResponder()
        if accepted { onFocusChange?(false) }
        return accepted
    }

    /// Up and Down move through the menu, Return runs its command, Tab completes it, Escape
    /// closes it. Keys with ⌘, ⌥ or ⌃ stay with the editor, as does Shift-Return (a new line).
    private static func menuKey(for event: NSEvent) -> ComposerMenuKey? {
        let modifiers = event.modifierFlags.intersection([.command, .option, .control, .shift])
        guard modifiers.isEmpty else { return nil }
        switch event.keyCode {
        case 126: return .up
        case 125: return .down
        case 36, 76: return .accept
        case 48: return .complete
        case 53: return .dismiss
        default: return nil
        }
    }

    override func keyDown(with event: NSEvent) {
        let isCommand = event.modifierFlags.contains(.command)
        let isShift = event.modifierFlags.contains(.shift)

        // An open command menu takes its keys first; the input method keeps its own.
        if !hasMarkedText(), let onMenuKey, let key = Self.menuKey(for: event), onMenuKey(key) {
            return
        }

        // Let Tab leave the editor; keep IME candidate navigation with AppKit.
        if event.keyCode == 48 && !hasMarkedText() && !isCommand &&
            !event.modifierFlags.contains(.option) && !event.modifierFlags.contains(.control) {
            if isShift {
                window?.selectPreviousKeyView(self)
            } else {
                window?.selectNextKeyView(self)
            }
            return
        }

        // ⌘Return -> Send always
        if isCommand && (event.keyCode == 36 || event.charactersIgnoringModifiers == "\r") {
            onSend?()
            return
        }

        // Return key (keyCode 36)
        if event.keyCode == 36 {
            // If IME candidate selection is active (e.g. Chinese/Japanese composition),
            // pass event to system so Return confirms the candidate text without sending.
            if hasMarkedText() {
                super.keyDown(with: event)
                return
            }

            if isShift {
                // Shift+Return -> insert newline
                insertNewlineIgnoringFieldEditor(nil)
                return
            } else {
                // Return -> Send
                onSend?()
                return
            }
        }

        super.keyDown(with: event)
    }
}
