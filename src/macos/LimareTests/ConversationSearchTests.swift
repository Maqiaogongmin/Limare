import XCTest
@testable import Limare

@MainActor
final class ConversationSearchTests: XCTestCase {
    func testFullTextSearchMatchesMessagesAndTitlesWithRanking() {
        let now = Date()
        let olderDate = now.addingTimeInterval(-3600)
        let olderMessageID = UUID()
        let newerMessageID = UUID()

        var convByMessage = ConversationRecord(
            title: "公众号选题研究",
            updatedAt: now,
            messages: [
                ChatMessage(id: olderMessageID, role: .user, content: "请帮我调研编码代理的架构演进。"),
                ChatMessage(id: newerMessageID, role: .assistant, content: "这里有最新的 Limare harness 上下文优化对比结果。"),
            ],
            memoryEnabled: true
        )
        convByMessage.updatedAt = now

        var convByTitle = ConversationRecord(
            title: "Harness 优化方案",
            updatedAt: olderDate,
            messages: [
                ChatMessage(role: .user, content: "今天聊聊构建速度。"),
            ],
            memoryEnabled: true
        )
        convByTitle.updatedAt = olderDate

        var archivedConv = ConversationRecord(
            title: "已归档对话",
            messages: [
                ChatMessage(role: .user, content: "这里也有 harness 关键词。"),
            ],
            memoryEnabled: true
        )
        archivedConv.archivedAt = now

        var childConv = ConversationRecord(
            title: "子任务",
            messages: [
                ChatMessage(role: .assistant, content: "子代理 harness 结果。"),
            ],
            memoryEnabled: false,
            nativeDelegationTaskID: UUID(),
            nativeDelegationParentID: convByMessage.id
        )
        childConv.updatedAt = now

        let results = ConversationSearch.search(
            query: "harness",
            projects: [],
            conversations: [convByMessage, convByTitle, archivedConv, childConv]
        )

        XCTAssertEqual(results.conversations.map(\.id), [convByTitle.id, convByMessage.id],
                       "Title matches rank ahead of body-only matches, excluding archived and child conversations")
        XCTAssertTrue(results.conversations[0].matchedTitle)
        XCTAssertNil(results.conversations[0].matchedMessageID)

        let bodyHit = results.conversations[1]
        XCTAssertFalse(bodyHit.matchedTitle)
        XCTAssertEqual(bodyHit.matchedMessageID, newerMessageID)
        XCTAssertEqual(bodyHit.matchCount, 1)
        XCTAssertTrue(bodyHit.snippet?.contains("harness") == true)
    }

    func testSearchExcludesIntermediateAssistantExecutionMessages() {
        let userPrompt = ChatMessage(role: .user, content: "请帮我分析插件机制与 MCP。")
        let toolStep = ChatMessage(
            role: .assistant,
            content: "两个子代理都交付了。我补齐最后几处本机核实……",
            toolCalls: [ToolCallRecord(providerCallID: "c1", name: "file_read", input: "{}", state: .completed)]
        )
        let intermediateNote = ChatMessage(
            role: .assistant,
            content: "中间过程独白 intermediate-only-token。"
        )
        let finalReply = ChatMessage(
            role: .assistant,
            content: "总结：插件系统通过声明式清单与 MCP 协议协同工作。"
        )

        let conv = ConversationRecord(
            title: "插件机制解析",
            messages: [userPrompt, toolStep, intermediateNote, finalReply],
            memoryEnabled: true
        )

        let searchable = ConversationSearch.searchableMessages(in: conv.messages)
        XCTAssertEqual(searchable.map(\.id), [userPrompt.id, finalReply.id])

        XCTAssertTrue(
            ConversationSearch.search(query: "两个子代理都交付了", projects: [], conversations: [conv]).conversations.isEmpty,
            "Tool-calling intermediate execution narration must not match"
        )
        XCTAssertTrue(
            ConversationSearch.search(query: "intermediate-only-token", projects: [], conversations: [conv]).conversations.isEmpty,
            "Intermediate assistant turn message before final reply must not match"
        )

        let userHits = ConversationSearch.search(query: "分析插件机制", projects: [], conversations: [conv])
        XCTAssertEqual(userHits.conversations.first?.matchedMessageID, userPrompt.id)

        let finalHits = ConversationSearch.search(query: "声明式清单", projects: [], conversations: [conv])
        XCTAssertEqual(finalHits.conversations.first?.matchedMessageID, finalReply.id)
    }

    func testMultiTokenAndCrossTitleMessageMatchingIgnoresSystemNotices() {
        let userMsg = ChatMessage(role: .user, content: "我想看\n\n  公众号   选题报告会 2026-12-17 的结果")
        let systemMsg = ChatMessage.systemNotice("Secret subagent token XYZ123")
        var runtimeNotice = ChatMessage(role: .assistant, content: ChatMessage.RuntimeNotice.stoppedText, state: .failed)
        runtimeNotice.runtimeNotice = .stopped
        let assistantMsg = ChatMessage(role: .assistant, content: "报告已经生成完毕，包含 5 个选题。")

        let conv = ConversationRecord(
            title: "写作专栏",
            messages: [userMsg, systemMsg, runtimeNotice, assistantMsg],
            memoryEnabled: true
        )

        // Multi-token AND within one message, collapsing newlines in snippet
        let singleMessageResults = ConversationSearch.search(
            query: "公众号 2026-12-17",
            projects: [],
            conversations: [conv]
        )
        XCTAssertEqual(singleMessageResults.conversations.count, 1)
        let hit = singleMessageResults.conversations[0]
        XCTAssertEqual(hit.matchedMessageID, userMsg.id)
        XCTAssertFalse(hit.snippet?.contains("\n") ?? true)

        // Cross-conversation match: title has "写作专栏", assistant message has "选题"
        let crossResults = ConversationSearch.search(
            query: "写作专栏 选题",
            projects: [],
            conversations: [conv]
        )
        XCTAssertEqual(crossResults.conversations.count, 1)
        XCTAssertEqual(crossResults.conversations[0].matchedMessageID, assistantMsg.id)

        // System notices and runtime notices must not match
        let noticeResults = ConversationSearch.search(
            query: "XYZ123",
            projects: [],
            conversations: [conv]
        )
        XCTAssertTrue(noticeResults.conversations.isEmpty)
    }

    func testCatalogRevisionTracksMutationsAndArchiveUpdatesSearch() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("limare-search-rev-\(UUID())")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }

        let logs = DebugLogStore()
        let persistence = ConversationPersistence(storageRootURL: root, logs: logs)
        let store = ConversationStore(persistence: persistence, logs: logs)

        let project = store.newProject(name: "Research Alpha")
        let conv = store.newConversation(projectID: project.id)
        try store.commitDurableMessages(id: conv.id, messages: [
            ChatMessage(role: .user, content: "讨论检索关键字 nebula-token"),
            ChatMessage(role: .assistant, content: "已确认 nebula-token 位于最终答复中。"),
        ])

        let revAfterCommit = store.catalogRevision
        XCTAssertEqual(store.searchResults(query: "nebula-token").conversations.map(\.id), [conv.id])

        store.renameConversation(id: conv.id, title: "Nebula 专题")
        XCTAssertGreaterThan(store.catalogRevision, revAfterCommit)
        let revAfterRename = store.catalogRevision

        store.renameProject(id: project.id, name: "Research Beta")
        XCTAssertGreaterThan(store.catalogRevision, revAfterRename)
        let revAfterProjectRename = store.catalogRevision

        store.archiveConversation(id: conv.id)
        XCTAssertGreaterThan(store.catalogRevision, revAfterProjectRename)
        XCTAssertTrue(store.searchResults(query: "nebula-token").conversations.isEmpty,
                      "Archiving a conversation must remove it from active search results")
    }

    func testTranscriptTurnGroupingFindsUserAndFinalMessageEntryIDs() {
        let userMsg = ChatMessage(role: .user, content: "Hi")
        let step1 = ChatMessage(role: .assistant, content: "Thinking...", toolCalls: [
            ToolCallRecord(providerCallID: "t1", name: "file_read", input: "{}", state: .completed)
        ])
        let finalReply = ChatMessage(role: .assistant, content: "Done.")
        let entries = TranscriptTurnGrouping.project([userMsg, step1, finalReply], isRunActive: false)

        XCTAssertEqual(TranscriptTurnGrouping.entryID(containing: userMsg.id, in: entries), userMsg.id)
        XCTAssertEqual(TranscriptTurnGrouping.entryID(containing: finalReply.id, in: entries), step1.id,
                       "Final reply resolves to its transcript entry ID")
        XCTAssertNil(TranscriptTurnGrouping.entryID(containing: UUID(), in: entries))
    }

    func testSearchArchivedMatchesBodyAndProjectNameExcludingActive() {
        let now = Date()
        let project = ProjectRecord(name: "Core Harness")
        let matchedMsgID = UUID()

        var archivedConv = ConversationRecord(
            title: "历史复盘",
            updatedAt: now,
            messages: [
                ChatMessage(role: .user, content: "检查归档正文检索"),
                ChatMessage(id: matchedMsgID, role: .assistant, content: "归档内容包含 archive-body-marker 关键字。"),
            ],
            memoryEnabled: true
        )
        archivedConv.projectID = project.id
        archivedConv.archivedAt = now

        var activeConv = ConversationRecord(
            title: "活跃对话",
            updatedAt: now,
            messages: [
                ChatMessage(role: .user, content: "archive-body-marker 在活跃对话里"),
            ],
            memoryEnabled: true
        )
        activeConv.projectID = project.id

        let bodyResults = ConversationSearch.searchArchived(
            query: "archive-body-marker",
            projects: [project],
            conversations: [archivedConv, activeConv]
        )
        XCTAssertEqual(bodyResults.conversations.map(\.id), [archivedConv.id])
        XCTAssertEqual(bodyResults.conversations.first?.matchedMessageID, matchedMsgID)
        XCTAssertTrue(bodyResults.conversations.first?.snippet?.contains("archive-body-marker") == true)

        let projectResults = ConversationSearch.searchArchived(
            query: "Core Harness",
            projects: [project],
            conversations: [archivedConv, activeConv]
        )
        XCTAssertEqual(projectResults.conversations.map(\.id), [archivedConv.id])
        XCTAssertTrue(projectResults.conversations.first?.matchedTitle == true)
    }
}
