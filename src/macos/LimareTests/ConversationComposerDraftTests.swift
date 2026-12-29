import Foundation
import CoreGraphics
import ImageIO
import UniformTypeIdentifiers
import XCTest
@testable import Limare

private final class GatedImageConverter: RepresentationConverter, @unchecked Sendable {
    private let inner = ChatImageNormalizationConverter()
    private let lock = NSLock()
    private var convertCount = 0
    private var releaseWaiters: [CheckedContinuation<Void, Never>] = []
    private var pendingReleases = 0
    var failNextConvert = false

    var capability: ConverterCapability { inner.capability }

    var recordedConvertCount: Int {
        lock.withLock { convertCount }
    }

    func applicableRoutes(source: ResourceResolvedContent, requirement: RepresentationRequirement) throws -> [ConversionRoute] {
        try inner.applicableRoutes(source: source, requirement: requirement)
    }

    func convert(source: ResourceResolvedContent, route: ConversionRoute, budget: ConversionBudget) async throws -> ConversionOutput {
        lock.withLock {
            convertCount += 1
        }
        await withCheckedContinuation { (cont: CheckedContinuation<Void, Never>) in
            lock.withLock {
                if pendingReleases > 0 {
                    pendingReleases -= 1
                    cont.resume()
                } else {
                    releaseWaiters.append(cont)
                }
            }
        }
        let shouldFail = lock.withLock { () -> Bool in
            defer { failNextConvert = false }
            return failNextConvert
        }
        if shouldFail {
            throw ConversionExecutionError(reason: "injected failure", cleanupStatus: .notRequired)
        }
        return try await inner.convert(source: source, route: route, budget: budget)
    }

    func waitUntilStarted(count: Int = 1) async throws {
        let deadline = ContinuousClock.now + .seconds(5)
        while lock.withLock({ convertCount < count }) {
            if ContinuousClock.now >= deadline {
                throw NSError(
                    domain: "GatedImageConverter",
                    code: 1,
                    userInfo: [NSLocalizedDescriptionKey: "Timed out waiting for convertCount >= \(count); current=\(lock.withLock { convertCount })"]
                )
            }
            try await Task.sleep(for: .milliseconds(20))
        }
    }

    func releaseNext(count: Int = 1) {
        lock.withLock {
            for _ in 0..<count {
                if !releaseWaiters.isEmpty {
                    let cont = releaseWaiters.removeFirst()
                    cont.resume()
                } else {
                    pendingReleases += 1
                }
            }
        }
    }
}

@MainActor
final class ConversationComposerDraftTests: XCTestCase {
    private func makeRoot() throws -> URL {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("limare-composer-test-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        return root
    }

    private func conversation(_ app: AppState, _ text: String) throws -> ConversationRecord {
        let record = app.conversations.newConversation()
        try app.conversations.commitDurableMessages(id: record.id, messages: [ChatMessage(role: .user, content: text)])
        return record
    }

    func testSwitchRestoresDraftAndAttachmentsWithoutCreatingHistory() throws {
        let root = try makeRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let app = AppState(storageRootURL: root)
        let first = try conversation(app, "first")
        let second = try conversation(app, "second")
        let source = root.appendingPathComponent("attachment.txt")
        try Data("file".utf8).write(to: source)
        let attachment = try app.attachments.saveFile(url: source)

        app.conversations.selectConversation(id: first.id)
        app.chat.draft = "第一段草稿"
        try app.chat.addAttachment(attachment)
        app.conversations.selectConversation(id: second.id)
        XCTAssertTrue(app.chat.draft.isEmpty)
        app.chat.draft = "第二段草稿"
        app.conversations.selectConversation(id: first.id)
        XCTAssertEqual(app.chat.draft, "第一段草稿")
        XCTAssertEqual(app.chat.pendingAttachments.map(\.id), [attachment.id])
        XCTAssertTrue(app.chat.recoverableHistoricalDrafts.isEmpty)

        app.chat.draft = "编辑后的草稿"
        app.conversations.selectConversation(id: second.id)
        XCTAssertEqual(app.chat.draft, "第二段草稿")
        app.conversations.selectConversation(id: first.id)
        XCTAssertEqual(app.chat.draft, "编辑后的草稿")
        XCTAssertTrue(app.chat.recoverableHistoricalDrafts.isEmpty)
        XCTAssertEqual(app.draftArchive.drafts(for: first.id).count, 1)
    }

    func testDraftSurvivesRelaunchAndClearingDoesNotRestoreOldText() throws {
        let root = try makeRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let app = AppState(storageRootURL: root)
        let first = try conversation(app, "first")
        let second = try conversation(app, "second")
        app.conversations.selectConversation(id: first.id)
        app.chat.draft = "保留的草稿"
        app.conversations.selectConversation(id: second.id)

        let relaunched = AppState(storageRootURL: root)
        relaunched.conversations.selectConversation(id: first.id)
        XCTAssertEqual(relaunched.chat.draft, "保留的草稿")
        relaunched.chat.draft = ""
        relaunched.conversations.selectConversation(id: second.id)
        relaunched.conversations.selectConversation(id: first.id)
        XCTAssertTrue(relaunched.chat.draft.isEmpty)
        XCTAssertNil(relaunched.draftArchive.currentDraft(for: first.id))
    }

    func testLegacyLatestDraftIsRestoredAndOlderDraftRemainsAccessible() throws {
        let root = try makeRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let app = AppState(storageRootURL: root)
        let first = try conversation(app, "first")
        let second = try conversation(app, "second")
        let latest = ArchivedDraft(text: "最近的草稿", attachments: [], origin: .composerDraft)
        let older = ArchivedDraft(text: "更早的草稿", attachments: [], origin: .composerDraft)
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        try encoder.encode([latest, older]).write(to: app.draftArchive.directoryURL.appendingPathComponent("\(first.id.uuidString).json"))

        let upgraded = AppState(storageRootURL: root)
        upgraded.conversations.selectConversation(id: first.id)
        XCTAssertEqual(upgraded.chat.draft, latest.text)
        XCTAssertEqual(upgraded.chat.recoverableHistoricalDrafts.map(\.id), [older.id])
        upgraded.conversations.selectConversation(id: second.id)
        upgraded.conversations.selectConversation(id: first.id)
        XCTAssertEqual(upgraded.chat.draft, latest.text)
        XCTAssertEqual(upgraded.chat.recoverableHistoricalDrafts.map(\.id), [older.id])
    }

    func testDifferentWindowsDoNotOverwriteAnotherWindowsDraft() throws {
        let root = try makeRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let store = DraftArchiveStore(rootURL: root, logs: DebugLogStore())
        let id = UUID()
        let original = ArchivedDraft(text: "original", attachments: [], origin: .composerDraft)
        try store.saveCurrentDraft(original, previouslyRestoredID: nil, conversationID: id)
        let first = ArchivedDraft(text: "window one", attachments: [], origin: .composerDraft)
        let second = ArchivedDraft(text: "window two", attachments: [], origin: .composerDraft)
        try store.saveCurrentDraft(first, previouslyRestoredID: original.id, conversationID: id)
        try store.saveCurrentDraft(second, previouslyRestoredID: original.id, conversationID: id)
        XCTAssertEqual(store.currentDraft(for: id)?.text, "window two")
        XCTAssertTrue(store.drafts(for: id).contains { $0.text == "window one" })
        try store.saveCurrentDraft(nil, previouslyRestoredID: first.id, conversationID: id)
        XCTAssertEqual(store.currentDraft(for: id)?.text, "window two")
    }

    func testSendingRestoredDraftDoesNotBringItBack() throws {
        let root = try makeRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let app = AppState(storageRootURL: root)
        let first = try conversation(app, "first")
        let second = try conversation(app, "second")
        app.conversations.selectConversation(id: first.id)
        app.chat.draft = "要发送的草稿"
        app.conversations.selectConversation(id: second.id)
        app.conversations.selectConversation(id: first.id)
        app.conversations.setConversationModelSource(id: first.id, source: .direct(providerID: UUID(), modelID: "test"))
        app.conversationRuns.testInjectActiveRun(first.id, run: ConversationRun(conversationID: first.id, status: .running))
        app.chat.queue()
        XCTAssertTrue(app.chat.draft.isEmpty)
        XCTAssertNil(app.draftArchive.currentDraft(for: first.id))
        app.conversations.selectConversation(id: second.id)
        app.conversations.selectConversation(id: first.id)
        XCTAssertTrue(app.chat.draft.isEmpty)
    }

    func testFailedSaveKeepsDraftInMemoryUntilSwitchBack() throws {
        let root = try makeRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let app = AppState(storageRootURL: root)
        let first = try conversation(app, "first")
        let second = try conversation(app, "second")
        app.conversations.selectConversation(id: first.id)
        app.chat.draft = "不能丢失"
        let directory = app.draftArchive.directoryURL
        try FileManager.default.setAttributes([.posixPermissions: 0o500], ofItemAtPath: directory.path)
        defer { try? FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: directory.path) }
        app.conversations.selectConversation(id: second.id)
        XCTAssertNotNil(app.chat.errorMessage)
        app.conversations.selectConversation(id: first.id)
        XCTAssertEqual(app.chat.draft, "不能丢失")
    }

    func testAppReplacementPreservesThePreviousRestoredDraft() throws {
        let root = try makeRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let app = AppState(storageRootURL: root)
        let first = try conversation(app, "first")
        let second = try conversation(app, "second")
        app.conversations.selectConversation(id: first.id)
        app.chat.draft = "原来的草稿"
        app.conversations.selectConversation(id: second.id)
        app.conversations.selectConversation(id: first.id)
        XCTAssertTrue(app.chat.replaceComposerText("新准备的内容"))
        app.conversations.selectConversation(id: second.id)
        app.conversations.selectConversation(id: first.id)
        XCTAssertEqual(app.chat.draft, "新准备的内容")
        XCTAssertTrue(app.chat.recoverableHistoricalDrafts.contains { $0.text == "原来的草稿" })
    }

    func testSendingReplacementDoesNotReactivateDisplacedDraft() throws {
        let root = try makeRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let app = AppState(storageRootURL: root)
        let first = try conversation(app, "first")
        let second = try conversation(app, "second")
        app.conversations.selectConversation(id: first.id)
        app.chat.draft = "原草稿"
        app.conversations.selectConversation(id: second.id)
        app.conversations.selectConversation(id: first.id)
        XCTAssertTrue(app.chat.replaceComposerText("发送这段"))
        app.conversations.setConversationModelSource(id: first.id, source: .direct(providerID: UUID(), modelID: "test"))
        app.conversationRuns.testInjectActiveRun(first.id, run: ConversationRun(conversationID: first.id, status: .running))
        app.chat.queue()
        app.conversations.selectConversation(id: second.id)
        app.conversations.selectConversation(id: first.id)
        XCTAssertTrue(app.chat.draft.isEmpty)
        XCTAssertTrue(app.chat.recoverableHistoricalDrafts.contains { $0.text == "原草稿" })
    }

    func testRestoringHistoryChangesCurrentDraftBeforeSending() throws {
        let root = try makeRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let app = AppState(storageRootURL: root)
        let first = try conversation(app, "first")
        let second = try conversation(app, "second")
        app.conversations.selectConversation(id: first.id)
        app.chat.draft = "当前草稿"
        app.conversations.selectConversation(id: second.id)
        app.conversations.selectConversation(id: first.id)
        let old = ArchivedDraft(text: "历史草稿", attachments: [], origin: .composerDraft)
        try app.draftArchive.archive(old, conversationID: first.id)
        XCTAssertTrue(app.chat.restoreArchivedDraft(old.id))
        XCTAssertEqual(app.draftArchive.currentDraft(for: first.id)?.id, old.id)
        app.conversations.setConversationModelSource(id: first.id, source: .direct(providerID: UUID(), modelID: "test"))
        app.conversationRuns.testInjectActiveRun(first.id, run: ConversationRun(conversationID: first.id, status: .running))
        app.chat.queue()
        app.conversations.selectConversation(id: second.id)
        app.conversations.selectConversation(id: first.id)
        XCTAssertTrue(app.chat.draft.isEmpty)
        XCTAssertTrue(app.chat.recoverableHistoricalDrafts.contains { $0.text == "当前草稿" })
    }

    private func makeTinyPNGData() throws -> Data {
        let colorSpace = CGColorSpaceCreateDeviceRGB()
        guard let context = CGContext(
            data: nil,
            width: 8,
            height: 8,
            bitsPerComponent: 8,
            bytesPerRow: 32,
            space: colorSpace,
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ), let image = context.makeImage() else {
            throw NSError(domain: "ConversationComposerDraftTests", code: 1)
        }
        let output = NSMutableData()
        guard let dest = CGImageDestinationCreateWithData(output, UTType.png.identifier as CFString, 1, nil) else {
            throw NSError(domain: "ConversationComposerDraftTests", code: 2)
        }
        CGImageDestinationAddImage(dest, image, nil)
        guard CGImageDestinationFinalize(dest) else {
            throw NSError(domain: "ConversationComposerDraftTests", code: 3)
        }
        return output as Data
    }

    private func makeWindowBoundChat(root: URL, converter: RepresentationConverter) -> (
        chat: ChatStore,
        conversations: ConversationStore,
        attachments: AttachmentStore
    ) {
        let logs = DebugLogStore(storageRootURL: root)
        let attachments = AttachmentStore(storageRootURL: root)
        let draftArchive = DraftArchiveStore(rootURL: root, logs: logs)
        let persistence = ConversationPersistence(storageRootURL: root, logs: logs)
        let conversations = ConversationStore(
            persistence: persistence,
            logs: logs,
            attachmentStore: attachments,
            hasRetainedDrafts: { [weak draftArchive] id in draftArchive?.hasDrafts(for: id) == true }
        )
        let providers = ProviderStore(storageRootURL: root, logs: logs)
        let workspace = WorkspaceStore(storageRootURL: root, logs: logs)
        let permissions = PermissionStore(logs: logs)
        let executor = ToolExecutor(workspace: workspace, permissions: permissions, logs: logs, attachmentStore: attachments)
        let chat = ChatStore(
            providers: providers,
            workspace: workspace,
            toolExecutor: executor,
            logs: logs,
            attachmentStore: attachments,
            representationResolver: RepresentationResolver(converters: [converter])
        )
        chat.setConversationStore(conversations)
        chat.setDraftArchive(draftArchive)
        chat.bindToWindow()
        return (chat, conversations, attachments)
    }

    private func attachmentDiskFiles(under root: URL) throws -> [URL] {
        let dir = root.appendingPathComponent("attachments", isDirectory: true)
        return try FileManager.default.contentsOfDirectory(at: dir, includingPropertiesForKeys: nil)
    }

    func testAsyncImageImportDiscardsOrphanWhenConversationSwitches() async throws {
        let root = try makeRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let converter = GatedImageConverter()
        let env = makeWindowBoundChat(root: root, converter: converter)
        let first = env.conversations.newConversation()
        try env.conversations.commitDurableMessages(id: first.id, messages: [ChatMessage(role: .user, content: "A")])
        let second = env.conversations.newConversation()
        try env.conversations.commitDurableMessages(id: second.id, messages: [ChatMessage(role: .user, content: "B")])
        XCTAssertNotEqual(first.id, second.id)

        let img1URL = root.appendingPathComponent("img1.png")
        let img2URL = root.appendingPathComponent("img2.png")
        let pngData = try makeTinyPNGData()
        try pngData.write(to: img1URL)
        try pngData.write(to: img2URL)

        env.chat.loadConversation(first)
        let targetA = env.chat.currentAttachmentTarget()
        let importTask = Task {
            await env.chat.importAttachments(
                from: [
                    HostFileSelection.openPanelSelection(url: img1URL),
                    HostFileSelection.openPanelSelection(url: img2URL)
                ],
                target: targetA
            )
        }
        try await converter.waitUntilStarted(count: 1)

        // Switch to conversation B while img1 is still converting.
        env.chat.loadConversation(second)
        converter.releaseNext(count: 1)
        await importTask.value

        XCTAssertTrue(env.chat.pendingAttachments.isEmpty)
        XCTAssertNil(env.chat.errorMessage)
        XCTAssertEqual(converter.recordedConvertCount, 1)
        XCTAssertEqual(try attachmentDiskFiles(under: root).count, 0)

        // Also verify an import failure after switching away does not set B's errorMessage.
        env.chat.loadConversation(first)
        converter.failNextConvert = true
        let targetA2 = env.chat.currentAttachmentTarget()
        let failingTask = Task {
            await env.chat.importAttachments(
                from: [HostFileSelection.openPanelSelection(url: img1URL)],
                target: targetA2
            )
        }
        try await converter.waitUntilStarted(count: 2)
        env.chat.loadConversation(second)
        converter.releaseNext(count: 1)
        await failingTask.value

        XCTAssertTrue(env.chat.pendingAttachments.isEmpty)
        XCTAssertNil(env.chat.errorMessage)
        XCTAssertEqual(try attachmentDiskFiles(under: root).count, 0)
    }

    func testConcurrentAsyncImageImportsRespectPendingAttachmentCap() async throws {
        let root = try makeRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let converter = GatedImageConverter()
        let env = makeWindowBoundChat(root: root, converter: converter)
        let first = env.conversations.newConversation()
        try env.conversations.commitDurableMessages(id: first.id, messages: [ChatMessage(role: .user, content: "A")])

        env.chat.loadConversation(first)
        for index in 0..<(AttachmentStore.maxPendingAttachments - 1) {
            let fileURL = root.appendingPathComponent("seed-\(index).txt")
            try Data("seed-\(index)".utf8).write(to: fileURL)
            try env.chat.addAttachment(try env.attachments.saveFile(url: fileURL))
        }
        XCTAssertEqual(env.chat.pendingAttachments.count, 7)

        let img1URL = root.appendingPathComponent("first.png")
        let img2URL = root.appendingPathComponent("second.png")
        let pngData = try makeTinyPNGData()
        try pngData.write(to: img1URL)
        try pngData.write(to: img2URL)

        let target = env.chat.currentAttachmentTarget()
        let firstTask = Task {
            await env.chat.importAttachments(
                from: [HostFileSelection.openPanelSelection(url: img1URL)],
                target: target
            )
        }
        try await converter.waitUntilStarted(count: 1)
        let secondTask = Task {
            await env.chat.importAttachments(
                from: [HostFileSelection.openPanelSelection(url: img2URL)],
                target: target
            )
        }
        try await converter.waitUntilStarted(count: 2)

        converter.releaseNext(count: 1)
        await firstTask.value
        converter.releaseNext(count: 1)
        await secondTask.value

        XCTAssertEqual(env.chat.pendingAttachments.count, AttachmentStore.maxPendingAttachments)
        XCTAssertEqual(env.chat.pendingAttachments.last?.filename, "first.png")
        XCTAssertNotNil(env.chat.errorMessage)
        XCTAssertEqual(try attachmentDiskFiles(under: root).count, AttachmentStore.maxPendingAttachments)
    }
}
