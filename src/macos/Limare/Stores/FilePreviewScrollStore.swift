import Foundation
import SwiftUI
import AppKit

/// Saved vertical scroll position for a file preview tab or document.
public struct FilePreviewScrollPosition: Codable, Equatable, Sendable {
    public var y: Double
    public var pdfPageIndex: Int?

    public init(y: Double, pdfPageIndex: Int? = nil) {
        self.y = y
        self.pdfPageIndex = pdfPageIndex
    }
}

private struct FilePreviewScrollKeyEnvironmentKey: EnvironmentKey {
    static let defaultValue: String? = nil
}

extension EnvironmentValues {
    var filePreviewScrollKey: String? {
        get { self[FilePreviewScrollKeyEnvironmentKey.self] }
        set { self[FilePreviewScrollKeyEnvironmentKey.self] = newValue }
    }
}

/// Remembers file preview scroll offsets across panel close/open, tab switches, refreshes,
/// resizes, and file re-opening. Deliberately not `@Observable` so high-frequency scroll events
/// never trigger SwiftUI body recomputation.
@MainActor
public final class FilePreviewScrollStore {
    public static let shared = FilePreviewScrollStore(
        userDefaults: LimareStorage.isLimareApp ? .standard : nil
    )

    private let userDefaults: UserDefaults?
    private let storageKey: String
    private let maxEntries: Int
    private var entries: [String: FilePreviewScrollPosition] = [:]
    private var order: [String] = []
    private var isDirty = false
    private var flushWorkItem: DispatchWorkItem?

    public init(
        userDefaults: UserDefaults? = nil,
        storageKey: String = "limare.files.previewScrollPositions.v1",
        maxEntries: Int = 200
    ) {
        self.userDefaults = userDefaults
        self.storageKey = storageKey
        self.maxEntries = max(1, maxEntries)
        load()
    }

    public static func makeKey(identity: String, showsSource: Bool) -> String {
        "\(showsSource ? "source" : "preview"):\(identity)"
    }

    public func position(for key: String?) -> FilePreviewScrollPosition? {
        guard let key, !key.isEmpty else { return nil }
        return entries[key]
    }

    public func setOffset(_ y: CGFloat, for key: String?) {
        guard let key, !key.isEmpty, y.isFinite else { return }
        let clamped = max(0, Double(y))
        let existing = entries[key]
        if let existing, existing.pdfPageIndex == nil, abs(existing.y - clamped) < 0.5 {
            touchLRU(key)
            return
        }
        entries[key] = FilePreviewScrollPosition(y: clamped, pdfPageIndex: nil)
        touchLRU(key)
        evictIfNeeded()
        schedulePersist()
    }

    public func setPDFPosition(pageIndex: Int, y: CGFloat, for key: String?) {
        guard let key, !key.isEmpty, pageIndex >= 0, y.isFinite else { return }
        let clamped = max(0, Double(y))
        let existing = entries[key]
        if let existing, existing.pdfPageIndex == pageIndex, abs(existing.y - clamped) < 0.5 {
            touchLRU(key)
            return
        }
        entries[key] = FilePreviewScrollPosition(y: clamped, pdfPageIndex: pageIndex)
        touchLRU(key)
        evictIfNeeded()
        schedulePersist()
    }

    public func flush() {
        flushWorkItem?.cancel()
        flushWorkItem = nil
        guard isDirty, let userDefaults else { return }
        let snapshot = PersistedPayload(order: order, entries: entries)
        if let data = try? JSONEncoder().encode(snapshot) {
            userDefaults.set(data, forKey: storageKey)
        }
        isDirty = false
    }

    private struct PersistedPayload: Codable {
        var order: [String]
        var entries: [String: FilePreviewScrollPosition]
    }

    private func load() {
        guard let userDefaults,
              let data = userDefaults.data(forKey: storageKey),
              let payload = try? JSONDecoder().decode(PersistedPayload.self, from: data) else {
            return
        }
        var seen = Set<String>()
        var loadedOrder: [String] = []
        var loadedEntries: [String: FilePreviewScrollPosition] = [:]
        for key in payload.order where !key.isEmpty && seen.insert(key).inserted {
            if let pos = payload.entries[key], pos.y.isFinite {
                loadedOrder.append(key)
                loadedEntries[key] = FilePreviewScrollPosition(y: max(0, pos.y), pdfPageIndex: pos.pdfPageIndex)
            }
        }
        for (key, pos) in payload.entries where !key.isEmpty && pos.y.isFinite && seen.insert(key).inserted {
            loadedOrder.append(key)
            loadedEntries[key] = FilePreviewScrollPosition(y: max(0, pos.y), pdfPageIndex: pos.pdfPageIndex)
        }
        order = loadedOrder
        entries = loadedEntries
        evictIfNeeded()
    }

    private func touchLRU(_ key: String) {
        if let idx = order.firstIndex(of: key) {
            order.remove(at: idx)
        }
        order.append(key)
    }

    private func evictIfNeeded() {
        while order.count > maxEntries {
            let oldest = order.removeFirst()
            entries.removeValue(forKey: oldest)
        }
    }

    private func schedulePersist() {
        isDirty = true
        guard userDefaults != nil else { return }
        flushWorkItem?.cancel()
        let item = DispatchWorkItem { [weak self] in
            Task { @MainActor in
                self?.flush()
            }
        }
        flushWorkItem = item
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.35, execute: item)
    }
}

/// Restores and persists vertical scroll offset for AppKit `NSScrollView`-backed previews.
@MainActor
final class NSScrollViewScrollRestorer {
    private weak var scrollView: NSScrollView?
    private weak var store: FilePreviewScrollStore?
    private var activeKey: String?
    private var pendingTargetY: CGFloat?
    private var boundsObserver: NSObjectProtocol?
    private var frameObserver: NSObjectProtocol?

    func attach(to scrollView: NSScrollView, key: String?, store: FilePreviewScrollStore? = nil) {
        let resolvedStore = store ?? .shared
        let scrollChanged = self.scrollView !== scrollView
        let keyChanged = self.activeKey != key
        if scrollChanged {
            removeObservers()
            self.scrollView = scrollView
            self.store = resolvedStore
            let clipView = scrollView.contentView
            clipView.postsBoundsChangedNotifications = true
            scrollView.postsFrameChangedNotifications = true
            boundsObserver = NotificationCenter.default.addObserver(
                forName: NSView.boundsDidChangeNotification,
                object: clipView,
                queue: .main
            ) { [weak self] _ in
                Task { @MainActor in
                    self?.handleBoundsDidChange()
                }
            }
            frameObserver = NotificationCenter.default.addObserver(
                forName: NSView.frameDidChangeNotification,
                object: scrollView,
                queue: .main
            ) { [weak self] _ in
                Task { @MainActor in
                    self?.attemptRestore()
                }
            }
        }

        guard scrollChanged || keyChanged else { return }

        if keyChanged && !scrollChanged {
            resolvedStore.flush()
        }

        activeKey = key
        let savedY = resolvedStore.position(for: key)?.y ?? 0
        if savedY > 0 {
            pendingTargetY = CGFloat(savedY)
            DispatchQueue.main.async { [weak self] in
                self?.attemptRestore()
            }
        } else {
            pendingTargetY = nil
            if keyChanged && !scrollChanged {
                scrollView.contentView.scroll(to: .zero)
                scrollView.reflectScrolledClipView(scrollView.contentView)
            }
        }
    }

    func attemptRestore() {
        guard let targetY = pendingTargetY,
              let scrollView,
              let documentView = scrollView.documentView else { return }
        let clipHeight = scrollView.contentView.bounds.height
        let docHeight = documentView.frame.height
        guard scrollView.bounds.height > 0, clipHeight > 0, docHeight > 0 else { return }

        let maxY = max(0, docHeight - clipHeight)
        let clamped = min(targetY, maxY)
        scrollView.contentView.scroll(to: NSPoint(x: 0, y: clamped))
        scrollView.reflectScrolledClipView(scrollView.contentView)
        pendingTargetY = nil
    }

    func detach() {
        removeObservers()
        store?.flush()
        scrollView = nil
        pendingTargetY = nil
    }

    private func handleBoundsDidChange() {
        guard pendingTargetY == nil,
              let scrollView,
              scrollView.window != nil,
              scrollView.bounds.height > 0,
              let key = activeKey else { return }
        store?.setOffset(max(0, scrollView.contentView.bounds.origin.y), for: key)
    }

    private func removeObservers() {
        if let boundsObserver {
            NotificationCenter.default.removeObserver(boundsObserver)
            self.boundsObserver = nil
        }
        if let frameObserver {
            NotificationCenter.default.removeObserver(frameObserver)
            self.frameObserver = nil
        }
    }
}
