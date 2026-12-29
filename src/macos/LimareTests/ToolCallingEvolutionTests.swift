import XCTest
@testable import Limare

@MainActor
final class ToolCallingEvolutionTests: XCTestCase {
    private func makeTempDir() throws -> URL {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("limare-tce-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    // MARK: - SSOT Consistency

    func testBuiltInToolCatalogSSOTConsistency() {
        XCTAssertEqual(ToolExecutor.builtInToolNames, BuiltInToolCatalog.executorBuiltInNames)
        XCTAssertEqual(ConversationRunCoordinator.deferredBuiltInToolNames, BuiltInToolCatalog.defaultDeferredNames)
        XCTAssertEqual(SubagentCoordinator.researchTools, BuiltInToolCatalog.researchToolNames)
        XCTAssertEqual(SubagentCoordinator.excludedFromChildren, BuiltInToolCatalog.excludedFromChildrenNames)
        XCTAssertEqual(UndoRestorePlanner.recordedFileTools, BuiltInToolCatalog.recordedFileToolNames)
        XCTAssertTrue(BuiltInToolCatalog.nonProjectToolNames.isSubset(of: UndoRestorePlanner.nonProjectTools))
        XCTAssertEqual(
            BuiltInToolCatalog.concurrencySafeToolNames,
            ["file_read", "file_list", "file_search", "tool_result_read", "conversation_read"]
        )
        XCTAssertFalse(BuiltInToolCatalog.isConcurrencySafe("tool_search"))
        XCTAssertTrue(BuiltInToolCatalog.isConcurrencySafe(" FILE_READ "))
        XCTAssertFalse(BuiltInToolCatalog.isConcurrencySafe("read_image"))
        XCTAssertFalse(BuiltInToolCatalog.isConcurrencySafe("shell_task"))
        XCTAssertTrue(ContextWorkingSetManager.isMutationSensitiveTool("file_write"))
        XCTAssertTrue(ContextWorkingSetManager.isMutationSensitiveTool("file_edit"))
        XCTAssertTrue(ContextWorkingSetManager.isMutationSensitiveTool("shell_execute"))
        XCTAssertFalse(ContextWorkingSetManager.isMutationSensitiveTool("shell_task"))
        XCTAssertFalse(ContextWorkingSetManager.isMutationSensitiveTool("file_read"))
        XCTAssertTrue(HarnessToolDefinitions.all.contains { $0.function.name == "shell_task" })
    }

    // MARK: - Batch 1-A: Managed Background Shell

    func testBackgroundShellFastFailReturnsSynchronouslyWithoutWakeup() async throws {
        let root = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: root) }
        let logs = DebugLogStore(storageRootURL: root, osLogProjection: { _, _, _ in })
        let workspace = WorkspaceStore(persistence: .runScoped, logs: logs)
        try workspace.setWorkspace(root)
        let permissions = PermissionStore(logs: logs, initialMode: .fullAccess)
        let registry = BackgroundShellRegistry()
        registry.fastFailWindowSeconds = 1.0

        var steerCount = 0
        var noticeCount = 0
        registry.steer = { _, _ in steerCount += 1; return true }
        registry.deliverNotice = { _, _, _ in noticeCount += 1; return true }

        let convID = UUID()
        let executor = ToolExecutor(workspace: workspace, permissions: permissions, logs: logs)
        executor.setBackgroundShells(registry)
        executor.setConversationContext(activeConversationID: { convID }, modelSources: { (nil, nil) })

        let outcome = await executor.execute(
            ProviderToolCall(
                id: "bg-fast-1",
                function: .init(name: "shell_execute", arguments: #"{"command":"echo fast-ok","run_in_background":true}"#)
            ),
            onUpdate: { _ in }
        )
        XCTAssertFalse(outcome.isError)
        XCTAssertTrue(outcome.content.contains("fast-ok"))
        XCTAssertFalse(outcome.content.contains("\"task_id\""))
        XCTAssertTrue(registry.list(conversationID: convID).isEmpty)

        try await Task.sleep(for: .milliseconds(150))
        XCTAssertEqual(steerCount, 0)
        XCTAssertEqual(noticeCount, 0)
    }

    func testBackgroundShellPromotionRedactionTailStopIsolationAndWakeupRouting() async throws {
        let root = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: root) }
        let logs = DebugLogStore(storageRootURL: root, osLogProjection: { _, _, _ in })
        let workspace = WorkspaceStore(persistence: .runScoped, logs: logs)
        try workspace.setWorkspace(root)
        let permissions = PermissionStore(logs: logs, initialMode: .fullAccess)
        let registry = BackgroundShellRegistry()
        registry.fastFailWindowSeconds = 0.15

        let convActive = UUID()
        let convIdle = UUID()
        let convQuiet = UUID()
        let modelSource = ConversationModelSource.direct(providerID: UUID(), modelID: "test-model")

        var steeredMessages: [(UUID, ChatMessage)] = []
        var deliveredNotices: [(UUID, ChatMessage)] = []
        var activeConvSet: Set<UUID> = [convActive]

        registry.isConversationActive = { activeConvSet.contains($0) }
        registry.steer = { id, msg in steeredMessages.append((id, msg)); return true }
        registry.deliverNotice = { id, msg, _ in deliveredNotices.append((id, msg)); return true }
        registry.modelSourceForConversation = { _ in modelSource }

        let executorActive = ToolExecutor(workspace: workspace, permissions: permissions, logs: logs)
        executorActive.setBackgroundShells(registry)
        executorActive.setConversationContext(activeConversationID: { convActive }, modelSources: { (nil, modelSource) })

        let secretValue = "SUPER_SECRET_TOKEN_XYZ_987"
        let launchOutcome = await executorActive.execute(
            ProviderToolCall(
                id: "bg-prom-1",
                function: .init(
                    name: "shell_execute",
                    arguments: """
                    {"command":"echo line1-$MY_TOK; sleep 0.35; echo line2-done-$MY_TOK","environment":{"MY_TOK":"\(secretValue)"},"run_in_background":true}
                    """
                )
            ),
            onUpdate: { _ in }
        )
        XCTAssertFalse(launchOutcome.isError)
        let launchData = try XCTUnwrap(launchOutcome.content.data(using: .utf8))
        let launchJSON = try XCTUnwrap(JSONSerialization.jsonObject(with: launchData) as? [String: Any])
        let taskID = try XCTUnwrap(launchJSON["task_id"] as? String)
        let logPath = try XCTUnwrap(launchJSON["log_path"] as? String)
        XCTAssertEqual(launchJSON["status"] as? String, "running")
        defer { try? FileManager.default.removeItem(atPath: logPath) }

        // Cross-conversation isolation check
        XCTAssertEqual(registry.list(conversationID: convActive).count, 1)
        XCTAssertTrue(registry.list(conversationID: convIdle).isEmpty)

        let crossConvExecutor = ToolExecutor(workspace: workspace, permissions: permissions, logs: logs)
        crossConvExecutor.setBackgroundShells(registry)
        crossConvExecutor.setConversationContext(activeConversationID: { convIdle }, modelSources: { (nil, modelSource) })
        let crossTail = await crossConvExecutor.execute(
            ProviderToolCall(id: "bg-cross", function: .init(name: "shell_task", arguments: #"{"action":"tail","task_id":"\#(taskID)"}"#)),
            onUpdate: { _ in }
        )
        XCTAssertTrue(crossTail.isError)

        // Wait for natural exit on convActive -> steers active run & redacts secret in log/tail/notice
        try await Task.sleep(for: .milliseconds(600))
        XCTAssertEqual(steeredMessages.count, 1)
        XCTAssertEqual(steeredMessages.first?.0, convActive)
        XCTAssertTrue(steeredMessages.first?.1.content.contains("line2-done-") == true)
        XCTAssertFalse(steeredMessages.first?.1.content.contains(secretValue) == true)

        let tailOutcome = await executorActive.execute(
            ProviderToolCall(id: "bg-tail-1", function: .init(name: "shell_task", arguments: #"{"action":"tail","task_id":"\#(taskID)","tail_lines":20}"#)),
            onUpdate: { _ in }
        )
        XCTAssertFalse(tailOutcome.isError)
        XCTAssertTrue(tailOutcome.content.contains("line2-done-••••"))
        XCTAssertFalse(tailOutcome.content.contains(secretValue))
        let logContent = try String(contentsOfFile: logPath, encoding: .utf8)
        XCTAssertFalse(logContent.contains(secretValue))

        // Idle conversation receives deliverNotice on natural exit
        let idleExecutor = ToolExecutor(workspace: workspace, permissions: permissions, logs: logs)
        idleExecutor.setBackgroundShells(registry)
        idleExecutor.setConversationContext(activeConversationID: { convIdle }, modelSources: { (nil, modelSource) })
        let idleLaunch = await idleExecutor.execute(
            ProviderToolCall(id: "bg-idle-1", function: .init(name: "shell_execute", arguments: #"{"command":"sleep 0.35; echo idle-finished","run_in_background":true}"#)),
            onUpdate: { _ in }
        )
        XCTAssertFalse(idleLaunch.isError)
        let idleJSON = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(idleLaunch.content.utf8)) as? [String: Any])
        if let p = idleJSON["log_path"] as? String { try? FileManager.default.removeItem(atPath: p) }
        try await Task.sleep(for: .milliseconds(600))
        XCTAssertEqual(deliveredNotices.count, 1)
        XCTAssertEqual(deliveredNotices.first?.0, convIdle)
        XCTAssertTrue(deliveredNotices.first?.1.content.contains("idle-finished") == true)

        // Quiet conversation after non-completed run (Stop/Failed) suppresses wakeup until userRunStarted
        let quietExecutor = ToolExecutor(workspace: workspace, permissions: permissions, logs: logs)
        quietExecutor.setBackgroundShells(registry)
        quietExecutor.setConversationContext(activeConversationID: { convQuiet }, modelSources: { (nil, modelSource) })
        let quietLaunch = await quietExecutor.execute(
            ProviderToolCall(id: "bg-quiet-1", function: .init(name: "shell_execute", arguments: #"{"command":"sleep 0.35; echo quiet-done","run_in_background":true}"#)),
            onUpdate: { _ in }
        )
        XCTAssertFalse(quietLaunch.isError)
        let quietJSON = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(quietLaunch.content.utf8)) as? [String: Any])
        if let p = quietJSON["log_path"] as? String { try? FileManager.default.removeItem(atPath: p) }
        registry.runFinished(conversationID: convQuiet, completed: false)
        try await Task.sleep(for: .milliseconds(600))
        XCTAssertEqual(deliveredNotices.count, 1)

        // userRunStarted clears quiet flag and allows future notices
        registry.userRunStarted(conversationID: convQuiet)
        activeConvSet.removeAll()
        let unquietLaunch = await quietExecutor.execute(
            ProviderToolCall(id: "bg-unquiet-1", function: .init(name: "shell_execute", arguments: #"{"command":"sleep 0.35; echo unquiet-done","run_in_background":true}"#)),
            onUpdate: { _ in }
        )
        XCTAssertFalse(unquietLaunch.isError)
        let unquietJSON = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(unquietLaunch.content.utf8)) as? [String: Any])
        if let p = unquietJSON["log_path"] as? String { try? FileManager.default.removeItem(atPath: p) }
        try await Task.sleep(for: .milliseconds(600))
        XCTAssertEqual(deliveredNotices.count, 2)
        XCTAssertEqual(deliveredNotices.last?.0, convQuiet)

        // Explicit shell_task stop does NOT trigger wakeup
        let stoppedLaunch = await idleExecutor.execute(
            ProviderToolCall(id: "bg-stop-1", function: .init(name: "shell_execute", arguments: #"{"command":"sleep 5","run_in_background":true}"#)),
            onUpdate: { _ in }
        )
        let stopJSON = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(stoppedLaunch.content.utf8)) as? [String: Any])
        let stopID = try XCTUnwrap(stopJSON["task_id"] as? String)
        if let p = stopJSON["log_path"] as? String { try? FileManager.default.removeItem(atPath: p) }
        let stopOutcome = await idleExecutor.execute(
            ProviderToolCall(id: "bg-stop-cmd", function: .init(name: "shell_task", arguments: #"{"action":"stop","task_id":"\#(stopID)"}"#)),
            onUpdate: { _ in }
        )
        XCTAssertFalse(stopOutcome.isError)
        XCTAssertTrue(stopOutcome.content.contains("\"stopped\""))
        try await Task.sleep(for: .milliseconds(300))
        XCTAssertEqual(deliveredNotices.count, 2)
    }

    func testShellTaskWaitWakesImmediatelyAndAvoidsDuplicateNotice() async throws {
        let root = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: root) }
        let logs = DebugLogStore(storageRootURL: root, osLogProjection: { _, _, _ in })
        let workspace = WorkspaceStore(persistence: .runScoped, logs: logs)
        try workspace.setWorkspace(root)
        let permissions = PermissionStore(logs: logs, initialMode: .fullAccess)
        let registry = BackgroundShellRegistry()
        registry.fastFailWindowSeconds = 0.08

        let convID = UUID()
        let modelSource = ConversationModelSource.direct(providerID: UUID(), modelID: "m-wait")
        var steeredMessages: [(UUID, ChatMessage)] = []
        var deliveredNotices: [(UUID, ChatMessage)] = []
        registry.isConversationActive = { _ in true }
        registry.modelSourceForConversation = { _ in modelSource }
        registry.steer = { id, msg in steeredMessages.append((id, msg)); return true }
        registry.deliverNotice = { id, msg, _ in deliveredNotices.append((id, msg)); return true }

        let executor = ToolExecutor(workspace: workspace, permissions: permissions, logs: logs)
        executor.setBackgroundShells(registry)
        executor.setConversationContext(activeConversationID: { convID }, modelSources: { (nil, modelSource) })

        // 1. wait wakes on process exit, returns exit_code + output tail, and suppresses duplicate completion notice.
        let launchA = await executor.execute(
            ProviderToolCall(id: "bg-wait-a", function: .init(name: "shell_execute", arguments: #"{"command":"sleep 0.25; echo wait-hit-ok; exit 7","run_in_background":true}"#)),
            onUpdate: { _ in }
        )
        XCTAssertFalse(launchA.isError)
        let launchAJSON = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(launchA.content.utf8)) as? [String: Any])
        let taskIDA = try XCTUnwrap(launchAJSON["task_id"] as? String)
        if let p = launchAJSON["log_path"] as? String { defer { try? FileManager.default.removeItem(atPath: p) } }

        let waitA = await executor.execute(
            ProviderToolCall(id: "bg-wait-cmd", function: .init(name: "shell_task", arguments: #"{"action":"wait","task_id":"\#(taskIDA)","timeout_seconds":10}"#)),
            onUpdate: { _ in }
        )
        XCTAssertFalse(waitA.isError)
        let waitAJSON = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(waitA.content.utf8)) as? [String: Any])
        XCTAssertEqual(waitAJSON["task_id"] as? String, taskIDA)
        XCTAssertEqual(waitAJSON["status"] as? String, "failed")
        XCTAssertEqual(waitAJSON["exit_code"] as? Int, 7)
        XCTAssertEqual(waitAJSON["timed_out_waiting"] as? Bool, false)
        XCTAssertTrue((waitAJSON["output"] as? String)?.contains("wait-hit-ok") == true)
        try await Task.sleep(for: .milliseconds(200))
        XCTAssertTrue(steeredMessages.isEmpty && deliveredNotices.isEmpty, "wait-consumed task must not emit duplicate completion notice")

        // 2. Short wait timeout returns timedOutWaiting == true while later exit still delivers completion notice.
        let launchB = await executor.execute(
            ProviderToolCall(id: "bg-wait-b", function: .init(name: "shell_execute", arguments: #"{"command":"sleep 0.45; echo after-wait-timeout","run_in_background":true}"#)),
            onUpdate: { _ in }
        )
        let launchBJSON = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(launchB.content.utf8)) as? [String: Any])
        let taskIDB = try XCTUnwrap(launchBJSON["task_id"] as? String)
        if let p = launchBJSON["log_path"] as? String { defer { try? FileManager.default.removeItem(atPath: p) } }

        let waitB = try await registry.wait(conversationID: convID, taskID: taskIDB, timeoutSeconds: 0.12)
        XCTAssertTrue(waitB.timedOutWaiting)
        XCTAssertEqual(waitB.snapshot.status, .running)
        XCTAssertTrue(steeredMessages.isEmpty)

        try await Task.sleep(for: .milliseconds(550))
        XCTAssertEqual(steeredMessages.count, 1)
        XCTAssertTrue(steeredMessages[0].1.content.contains("after-wait-timeout"))

        // 3. When a background task finishes and queues a steer notice before wait() is called,
        //    committing the wait tool result supersedes and removes the still-pending notice, while an
        //    already-delivered notice stays intact in conversation history.
        let root2 = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: root2) }
        let storageRoot = root2.appendingPathComponent("app-support", isDirectory: true)
        let workspaceDir = root2.appendingPathComponent("ws", isDirectory: true)
        try FileManager.default.createDirectory(at: workspaceDir, withIntermediateDirectories: true)

        let logs2 = DebugLogStore(storageRootURL: storageRoot, osLogProjection: { _, _, _ in })
        let persistence = ConversationPersistence(storageRootURL: storageRoot, logs: logs2)
        let providers = ProviderStore(storageRootURL: storageRoot, logs: logs2)
        let model = ProviderModel(id: "m-race", displayName: "Race")
        let provider = ProviderConfiguration(name: "Mock", baseURL: "https://mock.local/v1", authenticationMode: .none, models: [model], selectedModelID: model.id)
        try providers.save(provider, apiKey: nil)

        let workspace2 = WorkspaceStore(persistence: .runScoped, logs: logs2)
        try workspace2.setWorkspace(workspaceDir)
        let permissions2 = PermissionStore(logs: logs2, initialMode: .fullAccess)
        let raceClient = BackgroundWaitRaceMockClient()
        let executor2 = ToolExecutor(workspace: workspace2, permissions: permissions2, logs: logs2)
        let conversations = ConversationStore(persistence: persistence, logs: logs2)
        let coordinator = ConversationRunCoordinator(
            conversationStore: conversations,
            providers: providers,
            workspace: workspace2,
            toolExecutor: executor2,
            client: raceClient,
            logs: logs2
        )
        coordinator.backgroundShells.fastFailWindowSeconds = 0.08

        let conv = conversations.newConversation(
            workspace: .from(url: workspaceDir),
            modelSource: .direct(providerID: provider.id, modelID: model.id),
            reuseEmpty: false
        )
        conversations.selectConversation(id: conv.id)
        raceClient.waitUntilNoticeQueued = {
            for _ in 0..<60 {
                let hasNotice = await MainActor.run {
                    coordinator.conversationMessages(for: conv.id).contains {
                        $0.isSystemNotice && $0.content.contains(ChatMessage.backgroundShellNoticePrefix)
                    }
                }
                if hasNotice { return }
                try? await Task.sleep(for: .milliseconds(50))
            }
        }

        var subscription: ConversationRunSubscription?
        defer { subscription?.cancel() }
        let status: ConversationRunStatus = await withCheckedContinuation { continuation in
            subscription = coordinator.observe { event in
                if case .runFinished(let id, _, let runStatus, _) = event, id == conv.id {
                    continuation.resume(returning: runStatus)
                }
            }
            coordinator.startRun(
                conversationID: conv.id,
                modelSource: .direct(providerID: provider.id, modelID: model.id),
                prompt: "Run background command then wait",
                initialMessages: [ChatMessage(role: .user, content: "Run background command then wait")]
            )
        }
        XCTAssertEqual(status, .completed)

        let finalTurnMessages = try XCTUnwrap(raceClient.lastRequestMessages)
        let finalTurnNotices = finalTurnMessages.filter {
            $0.role == "user" && ($0.content?.textValue?.contains(ChatMessage.backgroundShellNoticePrefix) == true)
        }
        XCTAssertTrue(finalTurnNotices.isEmpty, "Superseded background notice must be removed before the next model turn")

        let durableMessages = coordinator.conversationMessages(for: conv.id)
        let durableNotices = durableMessages.filter { $0.isSystemNotice && $0.content.contains(ChatMessage.backgroundShellNoticePrefix) }
        XCTAssertTrue(durableNotices.isEmpty, "Superseded background notice must be removed from durable history")
        let waitToolOutput = durableMessages.flatMap(\.toolCalls).first { $0.name == "shell_task" }?.output ?? ""
        XCTAssertTrue(waitToolOutput.contains("race-done"))
        if let launchOut = durableMessages.flatMap(\.toolCalls).first(where: { $0.name == "shell_execute" })?.output,
           let launchData = launchOut.data(using: .utf8),
           let launchObj = try? JSONSerialization.jsonObject(with: launchData) as? [String: Any],
           let logPath = launchObj["log_path"] as? String {
            try? FileManager.default.removeItem(atPath: logPath)
        }

        // Already-delivered notice (not in steeringInputs) must NOT be deleted if wait() runs later.
        let root3 = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: root3) }
        let storageRoot3 = root3.appendingPathComponent("app-support", isDirectory: true)
        let logs3 = DebugLogStore(storageRootURL: storageRoot3, osLogProjection: { _, _, _ in })
        let persistence3 = ConversationPersistence(storageRootURL: storageRoot3, logs: logs3)
        let providers3 = ProviderStore(storageRootURL: storageRoot3, logs: logs3)
        try providers3.save(provider, apiKey: nil)
        let workspace3 = WorkspaceStore(persistence: .runScoped, logs: logs3)
        try workspace3.setWorkspace(workspaceDir)
        let permissions3 = PermissionStore(logs: logs3, initialMode: .fullAccess)
        let conversationsDelivered = ConversationStore(persistence: persistence3, logs: logs3)

        let deliveredClient = AlreadyDeliveredWaitMockClient()
        let deliveredConv = conversationsDelivered.newConversation(
            workspace: .from(url: workspaceDir),
            modelSource: .direct(providerID: provider.id, modelID: model.id),
            reuseEmpty: false
        )
        conversationsDelivered.selectConversation(id: deliveredConv.id)
        let coordinatorDelivered = ConversationRunCoordinator(
            conversationStore: conversationsDelivered,
            providers: providers3,
            workspace: workspace3,
            toolExecutor: ToolExecutor(workspace: workspace3, permissions: permissions3, logs: logs3),
            client: deliveredClient,
            logs: logs3
        )
        coordinatorDelivered.backgroundShells.fastFailWindowSeconds = 0.08
        deliveredClient.waitUntilNoticeQueued = {
            for _ in 0..<60 {
                let hasNotice = await MainActor.run {
                    coordinatorDelivered.conversationMessages(for: deliveredConv.id).contains {
                        $0.isSystemNotice && $0.content.contains(ChatMessage.backgroundShellNoticePrefix)
                    }
                }
                if hasNotice { return }
                try? await Task.sleep(for: .milliseconds(50))
            }
        }
        var sub2: ConversationRunSubscription?
        defer { sub2?.cancel() }
        let deliveredStatus: ConversationRunStatus = await withCheckedContinuation { continuation in
            sub2 = coordinatorDelivered.observe { event in
                if case .runFinished(let id, _, let runStatus, _) = event, id == deliveredConv.id {
                    continuation.resume(returning: runStatus)
                }
            }
            coordinatorDelivered.startRun(
                conversationID: deliveredConv.id,
                modelSource: .direct(providerID: provider.id, modelID: model.id),
                prompt: "Run then receive notice then wait later",
                initialMessages: [ChatMessage(role: .user, content: "Run then receive notice then wait later")]
            )
        }
        XCTAssertEqual(deliveredStatus, .completed)
        let deliveredMsgs = coordinatorDelivered.conversationMessages(for: deliveredConv.id)
        let keptNotices = deliveredMsgs.filter { $0.isSystemNotice && $0.content.contains(ChatMessage.backgroundShellNoticePrefix) }
        XCTAssertEqual(keptNotices.count, 1, "Already-delivered background notice must stay in history")
        if let launchOut = deliveredMsgs.flatMap(\.toolCalls).first(where: { $0.name == "shell_execute" })?.output,
           let launchData = launchOut.data(using: .utf8),
           let launchObj = try? JSONSerialization.jsonObject(with: launchData) as? [String: Any],
           let logPath = launchObj["log_path"] as? String {
            try? FileManager.default.removeItem(atPath: logPath)
        }
    }

    func testUnattendedAndSubagentRejectRunInBackground() async throws {
        let root = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: root) }
        let logs = DebugLogStore(storageRootURL: root, osLogProjection: { _, _, _ in })
        let workspace = WorkspaceStore(persistence: .runScoped, logs: logs)
        try workspace.setWorkspace(root)
        let permissions = PermissionStore(logs: logs, initialMode: .fullAccess)
        let registry = BackgroundShellRegistry()

        let executor = ToolExecutor(workspace: workspace, permissions: permissions, logs: logs)
        executor.setBackgroundShells(registry)
        executor.setUnattended(true)

        let unattendedOutcome = await executor.execute(
            ProviderToolCall(id: "bg-unatt", function: .init(name: "shell_execute", arguments: #"{"command":"echo hi","run_in_background":true}"#)),
            onUpdate: { _ in }
        )
        XCTAssertTrue(unattendedOutcome.isError)
        XCTAssertTrue(unattendedOutcome.content.contains("not supported"))

        let subagentExec = ToolExecutor(workspace: workspace, permissions: permissions, logs: logs)
        subagentExec.setBackgroundShells(registry)
        subagentExec.setSubagent(
            SubagentRunBinding(taskID: UUID(), runID: UUID(), parentConversationID: UUID(), childConversationID: UUID(), role: .coding, allowWeb: false),
            coordinator: nil
        )
        let subagentOutcome = await subagentExec.execute(
            ProviderToolCall(id: "bg-sub", function: .init(name: "shell_execute", arguments: #"{"command":"echo hi","run_in_background":true}"#)),
            onUpdate: { _ in }
        )
        XCTAssertTrue(subagentOutcome.isError)
    }

    // MARK: - Batch 1-B: file_search & file_edit

    func testResearchFileSearchModesGlobGitignoreDotfilesAndSensitiveFilter() throws {
        let root = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: root) }

        try "build/\n*.ignored.swift\n".write(to: root.appendingPathComponent(".gitignore"), atomically: true, encoding: .utf8)
        try FileManager.default.createDirectory(at: root.appendingPathComponent("Sources/Core"), withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: root.appendingPathComponent("build"), withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: root.appendingPathComponent(".github/workflows"), withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: root.appendingPathComponent(".git"), withIntermediateDirectories: true)

        try "line0\nfunc targetSymbol() {\n  return 1\n}\nfunc targetSymbolTwo() {}".write(
            to: root.appendingPathComponent("Sources/Core/Alpha.swift"), atomically: true, encoding: .utf8
        )
        try "// README mention targetSymbol".write(
            to: root.appendingPathComponent("Sources/Core/Notes.md"), atomically: true, encoding: .utf8
        )
        try "func targetSymbol() {} // in build".write(
            to: root.appendingPathComponent("build/Gen.swift"), atomically: true, encoding: .utf8
        )
        try "func targetSymbol() {} // gitignored".write(
            to: root.appendingPathComponent("Sources/Temp.ignored.swift"), atomically: true, encoding: .utf8
        )
        try "name: targetSymbol CI".write(
            to: root.appendingPathComponent(".github/workflows/ci.yml"), atomically: true, encoding: .utf8
        )
        try "SECRET=targetSymbol".write(
            to: root.appendingPathComponent(".env"), atomically: true, encoding: .utf8
        )
        try "ref: targetSymbol".write(
            to: root.appendingPathComponent(".git/HEAD"), atomically: true, encoding: .utf8
        )

        let service = ResearchFileService()

        // files_with_matches + glob + .gitignore + non-sensitive dotfile (.github) + sensitive (.env, .git)
        let filesOnly = try service.searchFiles(
            in: root,
            query: "targetSymbol",
            mode: "files_with_matches"
        )
        let matchedPaths = Set(filesOnly.compactMap { $0["path"] as? String })
        XCTAssertEqual(matchedPaths, ["Sources/Core/Alpha.swift", "Sources/Core/Notes.md", ".github/workflows/ci.yml"])

        // glob filtering
        let swiftCount = try service.searchFiles(
            in: root,
            query: "targetSymbol",
            mode: "count",
            glob: "Sources/**/*.swift"
        )
        XCTAssertEqual(swiftCount.count, 1)
        XCTAssertEqual(swiftCount.first?["path"] as? String, "Sources/Core/Alpha.swift")
        XCTAssertEqual(swiftCount.first?["matches"] as? Int, 2)

        // content mode with context_lines
        let contentWithContext = try service.searchFiles(
            in: root,
            query: "targetSymbol()",
            mode: "content",
            glob: "*.swift",
            contextLines: 1
        )
        XCTAssertEqual(contentWithContext.count, 1)
        XCTAssertEqual(contentWithContext.first?["line"] as? Int, 2)
        XCTAssertEqual(contentWithContext.first?["context_before"] as? [String], ["line0"])
        XCTAssertEqual(contentWithContext.first?["context_after"] as? [String], ["return 1"])

        // Invalid mode must throw instead of silently running content mode
        XCTAssertThrowsError(try service.searchFiles(
            in: root,
            query: "targetSymbol",
            mode: "files"
        ))

        // .gitignore negation beneath ignored dir + un-slashed nested directory rule + subpath glob resolution
        try """
        build/
        *.ignored.swift
        logs/
        !logs/keep.log
        generated/out
        """.write(to: root.appendingPathComponent(".gitignore"), atomically: true, encoding: .utf8)
        try FileManager.default.createDirectory(at: root.appendingPathComponent("logs"), withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: root.appendingPathComponent("generated/out"), withIntermediateDirectories: true)
        try "targetSymbol drop log".write(to: root.appendingPathComponent("logs/app.log"), atomically: true, encoding: .utf8)
        try "targetSymbol keep log".write(to: root.appendingPathComponent("logs/keep.log"), atomically: true, encoding: .utf8)
        try "targetSymbol generated".write(to: root.appendingPathComponent("generated/out/gen.swift"), atomically: true, encoding: .utf8)

        let negatedAndNested = try service.searchFiles(
            in: root,
            query: "targetSymbol",
            mode: "files_with_matches"
        )
        let negatedPaths = Set(negatedAndNested.compactMap { $0["path"] as? String })
        XCTAssertTrue(negatedPaths.contains("logs/keep.log"))
        XCTAssertFalse(negatedPaths.contains("logs/app.log"))
        XCTAssertFalse(negatedPaths.contains("generated/out/gen.swift"))

        let subpathGlob = try service.searchFiles(
            in: root,
            query: "targetSymbol",
            subpath: "Sources",
            mode: "files_with_matches",
            glob: "Core/**/*.swift"
        )
        XCTAssertEqual(subpathGlob.compactMap { $0["path"] as? String }, ["Sources/Core/Alpha.swift"])
    }

    func testFileSearchToolDefaultsToRegexTrueAndPreservesLiteralOption() async throws {
        let root = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: root) }
        try FileManager.default.createDirectory(at: root.appendingPathComponent("Sources/Core"), withIntermediateDirectories: true)
        try "func targetSymbol() {}\nfunc targetSymbolTwo() {}\n".write(
            to: root.appendingPathComponent("Sources/Core/Alpha.swift"),
            atomically: true,
            encoding: .utf8
        )
        try "let betaToken = 1\n".write(
            to: root.appendingPathComponent("Sources/Core/Beta.swift"),
            atomically: true,
            encoding: .utf8
        )

        let logs = DebugLogStore(storageRootURL: root, osLogProjection: { _, _, _ in })
        let workspace = WorkspaceStore(persistence: .runScoped, logs: logs)
        try workspace.setWorkspace(root)
        let permissions = PermissionStore(logs: logs, initialMode: .fullAccess)
        let executor = ToolExecutor(workspace: workspace, permissions: permissions, logs: logs)

        // Omitted regex defaults to true: alternation matches both files.
        let regexDefault = await executor.execute(
            ProviderToolCall(id: "fs-regex-default", function: .init(name: "file_search", arguments: #"{"query":"targetSymbol\\(\\)|betaToken","mode":"files_with_matches"}"#)),
            onUpdate: { _ in }
        )
        XCTAssertFalse(regexDefault.isError)
        let defaultJSON = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(regexDefault.content.utf8)) as? [String: Any])
        XCTAssertEqual(defaultJSON["count"] as? Int, 2)

        // Explicit regex: false performs literal matching.
        let literalMatch = await executor.execute(
            ProviderToolCall(id: "fs-literal", function: .init(name: "file_search", arguments: #"{"query":"targetSymbol()","regex":false}"#)),
            onUpdate: { _ in }
        )
        XCTAssertFalse(literalMatch.isError)
        let literalJSON = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(literalMatch.content.utf8)) as? [String: Any])
        XCTAssertEqual(literalJSON["count"] as? Int, 1)

        // Invalid regex returns explicit error instead of silent fallback.
        let invalidRegex = await executor.execute(
            ProviderToolCall(id: "fs-invalid", function: .init(name: "file_search", arguments: #"{"query":"[unclosed"}"#)),
            onUpdate: { _ in }
        )
        XCTAssertTrue(invalidRegex.isError)
        XCTAssertTrue(invalidRegex.content.contains("Invalid regular expression"))
    }

    func testBackgroundShellCrossChunkRedactionDurationAndPromptCancellation() async throws {
        let root = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: root) }
        let logs = DebugLogStore(storageRootURL: root, osLogProjection: { _, _, _ in })
        let workspace = WorkspaceStore(persistence: .runScoped, logs: logs)
        try workspace.setWorkspace(root)
        let permissions = PermissionStore(logs: logs, initialMode: .fullAccess)
        let registry = BackgroundShellRegistry()
        registry.fastFailWindowSeconds = 0.08

        let convID = UUID()
        let executor = ToolExecutor(workspace: workspace, permissions: permissions, logs: logs)
        executor.setBackgroundShells(registry)
        executor.setConversationContext(activeConversationID: { convID }, modelSources: { (nil, nil) })

        var notices: [ChatMessage] = []
        registry.isConversationActive = { _ in false }
        registry.modelSourceForConversation = { _ in .direct(providerID: UUID(), modelID: "m-test") }
        registry.deliverNotice = { _, msg, _ in notices.append(msg); return true }

        // Print secret split across two stdout writes so single-chunk masking would miss it.
        let secret = "SPLIT_SECRET_TOKEN_42"
        let launchOutcome = await executor.execute(
            ProviderToolCall(
                id: "bg-split-1",
                function: .init(
                    name: "shell_execute",
                    arguments: """
                    {"command":"printf 'prefix_SPLIT_SECRET'; sleep 0.12; printf '_TOKEN_42\\n'; sleep 0.15","environment":{"TOK":"\(secret)"},"run_in_background":true}
                    """
                )
            ),
            onUpdate: { _ in }
        )
        XCTAssertFalse(launchOutcome.isError)
        XCTAssertGreaterThan(launchOutcome.durationMilliseconds, 0)
        let launchJSON = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(launchOutcome.content.utf8)) as? [String: Any])
        let taskID = try XCTUnwrap(launchJSON["task_id"] as? String)
        let logPath = try XCTUnwrap(launchJSON["log_path"] as? String)
        defer { try? FileManager.default.removeItem(atPath: logPath) }

        try await Task.sleep(for: .milliseconds(500))
        let diskLog = try String(contentsOfFile: logPath, encoding: .utf8)
        XCTAssertFalse(diskLog.contains(secret))
        XCTAssertTrue(diskLog.contains("prefix_••••"))

        let tailOutcome = await executor.execute(
            ProviderToolCall(id: "bg-split-tail", function: .init(name: "shell_task", arguments: #"{"action":"tail","task_id":"\#(taskID)"}"#)),
            onUpdate: { _ in }
        )
        XCTAssertFalse(tailOutcome.content.contains(secret))
        XCTAssertFalse(notices.first?.content.contains(secret) ?? false)

        // Task cancellation during fast-fail window exits immediately without waiting full 3s + 2s drain
        let cancelRegistry = BackgroundShellRegistry()
        cancelRegistry.fastFailWindowSeconds = 3.0
        let request = ShellExecutionRequest(command: "sleep 10", cwd: root, unconfined: true)
        let started = ContinuousClock.now
        let cancelTask = Task {
            try await cancelRegistry.launch(
                conversationID: UUID(),
                request: request,
                displayCommand: "sleep 10",
                secrets: [],
                shellRunner: ShellRunner(),
                logDirectory: root
            )
        }
        try await Task.sleep(for: .milliseconds(80))
        cancelTask.cancel()
        do {
            _ = try await cancelTask.value
            XCTFail("Expected CancellationError")
        } catch is CancellationError {
            // Expected
        }
        XCTAssertLessThan(started.duration(to: .now), .milliseconds(1_500))
    }

    func testUnattendedRunRejectsRunInBackgroundBeforeApproval() async throws {
        let root = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: root) }
        let logs = DebugLogStore(storageRootURL: root, osLogProjection: { _, _, _ in })
        let workspace = WorkspaceStore(persistence: .runScoped, logs: logs)
        try workspace.setWorkspace(root)
        let permissions = PermissionStore(logs: logs, initialMode: .requestApproval)
        var presentedApproval = false
        permissions.onApprovalPresented = { _ in presentedApproval = true }

        let executor = ToolExecutor(workspace: workspace, permissions: permissions, logs: logs)
        executor.setBackgroundShells(BackgroundShellRegistry())
        executor.setUnattended(true)

        let outcome = await executor.execute(
            ProviderToolCall(
                id: "bg-unattended-1",
                function: .init(name: "shell_execute", arguments: #"{"command":"echo hi","require_escalated":true,"run_in_background":true}"#)
            ),
            onUpdate: { _ in }
        )
        XCTAssertTrue(outcome.isError)
        XCTAssertFalse(presentedApproval, "Approval dialog must not be presented when run_in_background is disallowed")
    }

    func testMemoryPromptSnapshotSeedsUntruncatedFilesOnlyAndAllowsEdit() async throws {
        let root = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: root) }
        let logs = DebugLogStore(storageRootURL: root, osLogProjection: { _, _, _ in })
        let memory = MemoryStore(storageRootURL: root, logs: logs)
        let workspace = WorkspaceStore(persistence: .runScoped, logs: logs)
        try workspace.setWorkspace(root)

        let globalContent = "# Global\n- rule one\n"
        try globalContent.write(to: memory.globalFileURL, atomically: true, encoding: .utf8)

        let dailyURL = memory.dailyDirectoryURL.appendingPathComponent("2099-01-01.md")
        // Truncated >200 lines daily note should NOT be seeded.
        let oversizedDaily = (1...230).map { "line \($0)" }.joined(separator: "\n")
        try oversizedDaily.write(to: dailyURL, atomically: true, encoding: .utf8)

        let now = ISO8601DateFormatter().date(from: "2099-01-01T12:00:00Z")!
        // Empty PROJECT.md on disk should also be seeded in projectedFullFiles
        let projectDir = root.appendingPathComponent("proj-empty", isDirectory: true)
        try FileManager.default.createDirectory(at: projectDir, withIntermediateDirectories: true)
        let scope = try memory.projectScope(for: projectDir)
        try FileManager.default.createDirectory(at: scope.longTerm.deletingLastPathComponent(), withIntermediateDirectories: true)
        let projectLongTermURL = scope.longTerm
        try "".write(to: projectLongTermURL, atomically: true, encoding: .utf8)

        let snapshot = try XCTUnwrap(MemoryStore(storageRootURL: root, nowProvider: { now }, logs: logs).projectPromptSnapshot(enabled: true, workspace: projectDir))
        XCTAssertTrue(snapshot.projectedFullFiles.contains { $0.url == memory.globalFileURL.standardizedFileURL && $0.content == globalContent })
        XCTAssertTrue(snapshot.projectedFullFiles.contains { $0.url == projectLongTermURL.standardizedFileURL && $0.content == "" })
        XCTAssertFalse(snapshot.projectedFullFiles.contains { $0.url == dailyURL.standardizedFileURL })

        let permissions = PermissionStore(logs: logs, initialMode: .requestApproval)
        let executor = ToolExecutor(
            workspace: workspace,
            permissions: permissions,
            logs: logs,
            memoryLocations: { snapshot.memoryLocations },
            memoryLongTermLocations: { snapshot.longTermLocations }
        )
        executor.seedFileReadVersions(snapshot.projectedFullFiles)

        // Untruncated GLOBAL.md can be edited immediately without a redundant file_read
        let editOK = await executor.execute(
            ProviderToolCall(
                id: "mem-edit-1",
                function: .init(
                    name: "file_edit",
                    arguments: #"{"path":"\#(memory.globalFileURL.path)","old_text":"- rule one","new_text":"- rule two"}"#
                )
            ),
            onUpdate: { _ in }
        )
        XCTAssertFalse(editOK.isError, "Expected seeded memory file edit to succeed: \(editOK.content)")

        // External disk change still triggers changedSinceRead
        try "# Global\n- external mutation\n".write(to: memory.globalFileURL, atomically: true, encoding: .utf8)
        let editStale = await executor.execute(
            ProviderToolCall(
                id: "mem-edit-2",
                function: .init(
                    name: "file_edit",
                    arguments: #"{"path":"\#(memory.globalFileURL.path)","old_text":"- external mutation","new_text":"- overwritten"}"#
                )
            ),
            onUpdate: { _ in }
        )
        XCTAssertTrue(editStale.isError)
        XCTAssertTrue(editStale.content.contains("changed since"))
    }

    func testFileEditMatchNotFoundIncludesNearestSnippetHintWithoutMutating() throws {
        let root = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: root) }
        let file = root.appendingPathComponent("Sample.swift")
        let original = """
        struct Example {
            func compute() -> Int {
                return 42
            }
        }
        """
        try original.write(to: file, atomically: true, encoding: .utf8)
        let service = FileToolService()

        XCTAssertThrowsError(try service.editContent(
            url: file,
            oldText: "  func compute() -> Int {\nreturn 99\n}",
            newText: "  func compute() -> Int { return 0 }"
        )) { error in
            let desc = error.localizedDescription
            XCTAssertTrue(desc.contains("Closest matching section:"))
            XCTAssertTrue(desc.contains("func compute() -> Int"))
            XCTAssertTrue(desc.contains("return 42"))
        }
        XCTAssertEqual(try String(contentsOf: file, encoding: .utf8), original)

        // Multi-byte Chinese hint truncates strictly by UTF-8 bytes
        let longChinese = (1...12).map { "第\($0)行：" + String(repeating: "中文", count: 40) }.joined(separator: "\n")
        let hint = try XCTUnwrap(FileToolService.nearestMatchHint(in: longChinese, for: "第1行：中文\n不存在的第二行"))
        XCTAssertTrue(hint.hasSuffix("\n…"))
        let bodyBeforeEllipsis = String(hint.dropLast(2))
        XCTAssertLessThanOrEqual(bodyBeforeEllipsis.utf8.count, 800)
    }

    // MARK: - Batch 2-A & 2-B: Read-only Micro-batch Concurrency, Merged Durability, Persistent tool_result_read

    func testAgentLoopMicroBatchPartitioningAndConcurrentExecution() async throws {
        let calls = [
            ProviderToolCall(id: "1", function: .init(name: "file_read", arguments: #"{"path":"a.swift"}"#)),
            ProviderToolCall(id: "2", function: .init(name: "file_search", arguments: #"{"query":"foo"}"#)),
            ProviderToolCall(id: "3", function: .init(name: "file_edit", arguments: #"{"path":"a.swift","old_text":"a","new_text":"b"}"#)),
            ProviderToolCall(id: "4", function: .init(name: "file_list", arguments: #"{}"#)),
            ProviderToolCall(id: "5", function: .init(name: "tool_search", arguments: #"{"query":"select:model_use"}"#)),
            ProviderToolCall(id: "6", function: .init(name: "tool_result_read", arguments: #"{"call_id":"0"}"#)),
        ]
        let partitioned = AgentLoopEngine.partitionToolCallBatches(calls)
        XCTAssertEqual(partitioned.map { $0.map(\.id) }, [["1", "2"], ["3"], ["4"], ["5"], ["6"]])

        // Verify AgentLoopEngine dispatches concurrency-safe batches through toolBatchExecutor concurrently
        let provider = ProviderConfiguration(
            name: "Mock",
            baseURL: "https://mock.local/v1",
            authenticationMode: .none,
            models: [ProviderModel(id: "m-test", displayName: "Test")],
            selectedModelID: "m-test"
        )
        let client = TwoTurnBatchMockClient()
        let engine = AgentLoopEngine(client: client, logs: DebugLogStore(storageRootURL: try makeTempDir(), osLogProjection: { _, _, _ in }))
        var batchedCallIDs: [String] = []
        let startedAt = ContinuousClock.now
        let result = try await engine.run(
            provider: provider,
            apiKey: "",
            modelID: "m-test",
            tools: [],
            configuration: .standard,
            initialMessages: [ChatRequestMessage(role: "user", content: "read three")],
            toolExecutor: { call, _ in
                ToolExecutionOutcome(content: "seq:\(call.id)", isError: false, approvalState: .notRequired, durationMilliseconds: 0)
            },
            toolBatchExecutor: { batch in
                batchedCallIDs = batch.map(\.id)
                return await withTaskGroup(of: (Int, ToolExecutionOutcome).self, returning: [ToolExecutionOutcome].self) { group in
                    for (index, call) in batch.enumerated() {
                        group.addTask {
                            try? await Task.sleep(for: .milliseconds(120))
                            return (index, ToolExecutionOutcome(content: "ok:\(call.id)", isError: false, approvalState: .notRequired, durationMilliseconds: 120))
                        }
                    }
                    var collected: [(Int, ToolExecutionOutcome)] = []
                    for await pair in group { collected.append(pair) }
                    return collected.sorted { $0.0 < $1.0 }.map(\.1)
                }
            }
        )
        let elapsed = startedAt.duration(to: .now)
        XCTAssertEqual(result.finalText, "Done reading all 3.")
        XCTAssertEqual(batchedCallIDs, ["c1", "c2", "c3"])
        // Serial 3 * 120ms would be >= 360ms; concurrent batch finishes well under 300ms
        XCTAssertLessThan(elapsed, .milliseconds(300))
        // Tool messages preserved in original call order regardless of completion order
        let toolContents = result.conversation.filter { $0.role == "tool" }.compactMap { $0.content?.textValue }
        XCTAssertEqual(toolContents, ["ok:c1", "ok:c2", "ok:c3"])
    }

    func testCoordinatorConcurrentReadBatchMergesCommitsDeduplicatesAgentsAndKeepsToolResultRead() async throws {
        let root = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: root) }
        let storageRoot = root.appendingPathComponent("app-support", isDirectory: true)
        let workspaceDir = root.appendingPathComponent("ws", isDirectory: true)
        let subDir = workspaceDir.appendingPathComponent("Submodule", isDirectory: true)
        try FileManager.default.createDirectory(at: subDir, withIntermediateDirectories: true)
        try "Submodule rule XYZ".write(to: subDir.appendingPathComponent("AGENTS.md"), atomically: true, encoding: .utf8)
        try "alpha body".write(to: subDir.appendingPathComponent("A.swift"), atomically: true, encoding: .utf8)
        try "beta body".write(to: subDir.appendingPathComponent("B.swift"), atomically: true, encoding: .utf8)
        try "gamma body".write(to: subDir.appendingPathComponent("C.swift"), atomically: true, encoding: .utf8)

        let logs = DebugLogStore(storageRootURL: storageRoot, osLogProjection: { _, _, _ in })
        let persistence = ConversationPersistence(storageRootURL: storageRoot, logs: logs)
        let providers = ProviderStore(storageRootURL: storageRoot, logs: logs)
        let model = ProviderModel(id: "m-test", displayName: "Test")
        let provider = ProviderConfiguration(name: "Mock", baseURL: "https://mock.local/v1", authenticationMode: .none, models: [model], selectedModelID: model.id)
        try providers.save(provider, apiKey: nil)

        let workspace = WorkspaceStore(persistence: .runScoped, logs: logs)
        try workspace.setWorkspace(workspaceDir)
        let permissions = PermissionStore(logs: logs, initialMode: .fullAccess)
        let client = TwoTurnBatchMockClient()
        let executor = ToolExecutor(workspace: workspace, permissions: permissions, logs: logs)
        let conversations = ConversationStore(persistence: persistence, logs: logs)
        let coordinator = ConversationRunCoordinator(
            conversationStore: conversations,
            providers: providers,
            workspace: workspace,
            toolExecutor: executor,
            client: client,
            logs: logs
        )

        let conv = conversations.newConversation(
            workspace: .from(url: workspaceDir),
            modelSource: .direct(providerID: provider.id, modelID: model.id),
            reuseEmpty: false
        )
        conversations.selectConversation(id: conv.id)

        // Fresh conversation manifest & wire tools always include tool_result_read without offloading
        let manifest = coordinator.buildRuntimeCapabilityManifest(
            conversationID: conv.id,
            workspaceURL: workspaceDir,
            modelID: model.id
        )
        XCTAssertTrue(manifest.toolDefinitions.contains { $0.function.name == "tool_result_read" })
        let wire = coordinator.providerWireTools(candidateTools: manifest.toolDefinitions, conversationID: conv.id)
        XCTAssertTrue(wire.contains { $0.function.name == "tool_result_read" })

        var preBatchRunningMessageChanges = 0
        var subscription: ConversationRunSubscription?
        defer { subscription?.cancel() }

        let terminalStatus: ConversationRunStatus = await withCheckedContinuation { continuation in
            subscription = coordinator.observe { (event: ConversationRunEvent) in
                switch event {
                case .messagesChanged(let id) where id == conv.id:
                    let calls = coordinator.conversationMessages(for: conv.id).flatMap { $0.toolCalls }
                    if calls.count == 3 && calls.allSatisfy({ $0.state == .running }) {
                        preBatchRunningMessageChanges += 1
                    }
                case .runFinished(let id, _, let status, _) where id == conv.id:
                    continuation.resume(returning: status)
                default:
                    break
                }
            }
            let promptMsg = ChatMessage(role: .user, content: "Read A, B, C")
            coordinator.startRun(
                conversationID: conv.id,
                modelSource: .direct(providerID: provider.id, modelID: model.id),
                prompt: "Read A, B, C",
                initialMessages: [promptMsg]
            )
        }

        XCTAssertEqual(terminalStatus, .completed)
        // Merged Pre-Tool commit emits one running snapshot with all 3 calls transitioning together
        XCTAssertGreaterThanOrEqual(preBatchRunningMessageChanges, 1)
        XCTAssertTrue(client.requestedToolNameSets.allSatisfy { $0.contains("tool_result_read") })

        let finalMsgs = coordinator.conversationMessages(for: conv.id)
        let toolRecords = finalMsgs.flatMap { $0.toolCalls }
        XCTAssertEqual(toolRecords.count, 3)
        XCTAssertEqual(toolRecords.map(\.name), ["file_read", "file_read", "file_read"])
        XCTAssertTrue(toolRecords.allSatisfy { $0.state == .completed })
        let attachedCount = toolRecords.filter { $0.output.contains("Submodule rule XYZ") }.count
        XCTAssertEqual(attachedCount, 1, "AGENTS.md should be attached once across the concurrent same-directory read batch")
    }

    // MARK: - Live Monitor Batch 1 (F-01, F-02, F-04, F-05, F-06)

    func testBackgroundShellNoticePrefixLegacyDecodingAndIsolation() async throws {
        let root = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: root) }
        let logs = DebugLogStore(storageRootURL: root, osLogProjection: { _, _, _ in })
        let workspace = WorkspaceStore(persistence: .runScoped, logs: logs)
        try workspace.setWorkspace(root)
        let permissions = PermissionStore(logs: logs, initialMode: .fullAccess)
        let registry = BackgroundShellRegistry()
        registry.fastFailWindowSeconds = 0.1

        let convID = UUID()
        let modelSource = ConversationModelSource.direct(providerID: UUID(), modelID: "test-model")
        var delivered: [ChatMessage] = []
        registry.isConversationActive = { _ in false }
        registry.modelSourceForConversation = { _ in modelSource }
        registry.deliverNotice = { _, msg, _ in delivered.append(msg); return true }

        let executor = ToolExecutor(workspace: workspace, permissions: permissions, logs: logs)
        executor.setBackgroundShells(registry)
        executor.setConversationContext(activeConversationID: { convID }, modelSources: { (nil, modelSource) })

        let launchOutcome = await executor.execute(
            ProviderToolCall(
                id: "bg-prefix-1",
                function: .init(name: "shell_execute", arguments: #"{"command":"sleep 0.3; echo bg-prefix-ok","run_in_background":true}"#)
            ),
            onUpdate: { _ in }
        )
        XCTAssertFalse(launchOutcome.isError)
        let launchJSON = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(launchOutcome.content.utf8)) as? [String: Any])
        if let p = launchJSON["log_path"] as? String { try? FileManager.default.removeItem(atPath: p) }
        let messageText = try XCTUnwrap(launchJSON["message"] as? String)
        XCTAssertTrue(messageText.contains("end your reply now without calling sleep"))
        XCTAssertTrue(messageText.contains("shell_task(action: \"wait\")"))
        XCTAssertTrue(messageText.contains("captured automatically to log_path"))
        let shellDef = try XCTUnwrap(HarnessToolDefinitions.workspaceTools.first { $0.function.name == "shell_execute" })
        let shellDefJSON = String(data: try JSONEncoder().encode(shellDef), encoding: .utf8) ?? ""
        XCTAssertTrue(shellDefJSON.contains("mask exit codes"))

        try await Task.sleep(for: .milliseconds(550))
        let notice = try XCTUnwrap(delivered.first)
        XCTAssertTrue(notice.isSystemNotice)
        XCTAssertFalse(notice.isUserPrompt)
        XCTAssertTrue(notice.content.hasPrefix(ChatMessage.backgroundShellNoticePrefix))
        XCTAssertFalse(notice.content.hasPrefix(ChatMessage.systemNoticePrefix))

        // Legacy decoding without explicit isSystemNotice flag recognizes both prefixes.
        let encoder = JSONEncoder()
        let decoder = JSONDecoder()
        for prefix in [ChatMessage.systemNoticePrefix, ChatMessage.backgroundShellNoticePrefix] {
            let legacyJSON: [String: Any] = [
                "id": UUID().uuidString,
                "role": "user",
                "content": "\(prefix) sample notice",
                "state": "complete",
                "toolCalls": []
            ]
            let data = try JSONSerialization.data(withJSONObject: legacyJSON)
            let decoded = try decoder.decode(ChatMessage.self, from: data)
            XCTAssertTrue(decoded.isSystemNotice, "Legacy notice with prefix \(prefix) must decode as isSystemNotice")
            XCTAssertFalse(decoded.isUserPrompt)
        }
        let normalUserData = try encoder.encode(ChatMessage(role: .user, content: "Normal prompt"))
        let normalUserObj = try XCTUnwrap(JSONSerialization.jsonObject(with: normalUserData) as? [String: Any])
        var strippedUserObj = normalUserObj
        strippedUserObj.removeValue(forKey: "isSystemNotice")
        let strippedUserData = try JSONSerialization.data(withJSONObject: strippedUserObj)
        let decodedUser = try decoder.decode(ChatMessage.self, from: strippedUserData)
        XCTAssertFalse(decodedUser.isSystemNotice)
        XCTAssertTrue(decodedUser.isUserPrompt)

        // Navigator and ScrollFollowCoordinator exclude system notices.
        let user1 = ChatMessage(role: .user, content: "First prompt")
        let reply1 = ChatMessage(role: .assistant, content: "Working on it")
        let bgNotice = ChatMessage.systemNotice("\(ChatMessage.backgroundShellNoticePrefix) Background shell task bg-1 completed")
        let user2 = ChatMessage(role: .user, content: "Second prompt")
        let navMessages = [user1, reply1, bgNotice, user2]

        let entries = UserMessageNavigatorModel.entries(from: navMessages)
        XCTAssertEqual(entries.map(\.id), [user1.id, user2.id])
        XCTAssertEqual(UserMessageNavigatorModel.activeEntryID(visibleIDs: [bgNotice.id], messages: navMessages), user1.id)

        let scroll = ScrollFollowCoordinator(isNearBottom: false, isFollowingTail: false)
        scroll.recordUserMessageID(user1.id)
        XCTAssertFalse(scroll.shouldScrollOnMessageUpdate(messages: [user1, reply1, bgNotice]))
        XCTAssertTrue(scroll.shouldScrollOnMessageUpdate(messages: [user1, reply1, bgNotice, user2]))
    }

    func testArtifactAcquireIsResidentInsteadOfDeferred() {
        XCTAssertFalse(BuiltInToolCatalog.defaultDeferredNames.contains("artifact_acquire"))
        XCTAssertTrue(BuiltInToolCatalog.defaultDeferredNames.contains("model_use"))
        XCTAssertTrue(BuiltInToolCatalog.defaultDeferredNames.contains("mcp_manage"))
    }

    // MARK: - Live Monitor Batch 2 (F-03)

    func testRuntimeEventStoreDefaultCapIs2500AndPreservesStartAnchorAndTimestamp() throws {
        let root = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: root) }
        let store = RuntimeEventStore(storageRootURL: root)
        let convID = UUID()
        let runID = UUID()

        store.record(conversationID: convID, runID: runID, domain: .run, kind: "run.started", summary: "start")
        for index in 0..<600 {
            store.record(conversationID: convID, runID: runID, domain: .context, kind: "context.tick", summary: "tick \(index)")
        }
        let midEvents = store.events(for: runID)
        XCTAssertEqual(midEvents.count, 601)
        XCTAssertFalse(midEvents.contains { $0.kind == "trace.truncated" })

        for index in 600..<2505 {
            store.record(conversationID: convID, runID: runID, domain: .context, kind: "context.tick", summary: "tick \(index)")
        }
        store.record(conversationID: convID, runID: runID, domain: .run, kind: "run.completed", summary: "completed")

        let finalEvents = store.events(for: runID)
        XCTAssertEqual(finalEvents.count, 2500)
        XCTAssertEqual(finalEvents.first?.kind, "run.started")
        let marker = try XCTUnwrap(finalEvents.first { $0.kind == "trace.truncated" })
        let firstAfterMarker = try XCTUnwrap(finalEvents.first { $0.sequence > marker.sequence })
        XCTAssertLessThanOrEqual(marker.timestamp, firstAfterMarker.timestamp)
        XCTAssertEqual(finalEvents.last?.kind, "run.completed")

        let reloaded = RuntimeEventStore(storageRootURL: root)
        let reloadedEvents = reloaded.events(for: runID)
        XCTAssertEqual(reloadedEvents.count, 2500)
        XCTAssertEqual(reloadedEvents.first?.kind, "run.started")
        XCTAssertTrue(reloadedEvents.contains { $0.kind == "trace.truncated" })
        XCTAssertEqual(reloadedEvents.last?.kind, "run.completed")

        // Post-terminal .tool events (e.g. computerUse.driver.sessionEnded) on an already-terminal run flush synchronously.
        store.record(conversationID: convID, runID: runID, domain: .tool, kind: "computerUse.driver.sessionEnded", summary: "session ended")
        let reloadedPostTerminal = RuntimeEventStore(storageRootURL: root).events(for: runID)
        XCTAssertEqual(reloadedPostTerminal.last?.kind, "computerUse.driver.sessionEnded")
    }

    func testShellTaskListIncludesISO8601StartedAt() async throws {
        let root = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: root) }
        let logs = DebugLogStore(storageRootURL: root, osLogProjection: { _, _, _ in })
        let workspace = WorkspaceStore(persistence: .runScoped, logs: logs)
        try workspace.setWorkspace(root)
        let permissions = PermissionStore(logs: logs, initialMode: .fullAccess)
        let registry = BackgroundShellRegistry()
        registry.fastFailWindowSeconds = 0.1

        let convID = UUID()
        let executor = ToolExecutor(workspace: workspace, permissions: permissions, logs: logs)
        executor.setBackgroundShells(registry)
        executor.setConversationContext(activeConversationID: { convID }, modelSources: { (nil, nil) })

        let launch = await executor.execute(
            ProviderToolCall(id: "bg-ts-1", function: .init(name: "shell_execute", arguments: #"{"command":"sleep 0.3; echo done","run_in_background":true}"#)),
            onUpdate: { _ in }
        )
        XCTAssertFalse(launch.isError)
        let launchJSON = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(launch.content.utf8)) as? [String: Any])
        let taskID = try XCTUnwrap(launchJSON["task_id"] as? String)
        if let p = launchJSON["log_path"] as? String { defer { try? FileManager.default.removeItem(atPath: p) } }

        let listOutcome = await executor.execute(
            ProviderToolCall(id: "bg-ts-list", function: .init(name: "shell_task", arguments: #"{"action":"list"}"#)),
            onUpdate: { _ in }
        )
        XCTAssertFalse(listOutcome.isError)
        let listJSON = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(listOutcome.content.utf8)) as? [String: Any])
        let tasks = try XCTUnwrap(listJSON["tasks"] as? [[String: Any]])
        let listed = try XCTUnwrap(tasks.first { ($0["task_id"] as? String) == taskID })
        let snapshot = try XCTUnwrap(registry.list(conversationID: convID).first { $0.taskID == taskID })
        XCTAssertEqual(listed["started_at"] as? String, snapshot.startedAt.ISO8601Format())

        _ = await executor.execute(
            ProviderToolCall(id: "bg-ts-stop", function: .init(name: "shell_task", arguments: #"{"action":"stop","task_id":"\#(taskID)"}"#)),
            onUpdate: { _ in }
        )
    }

    func testAttachmentCopyDeferredForAssistantAttachmentsAndResidentForUserAttachments() {
        XCTAssertTrue(BuiltInToolCatalog.defaultDeferredNames.contains("attachment_copy"))
        XCTAssertTrue(BuiltInToolCatalog.defaultDeferredNames.contains("resource_convert"))

        let att = ChatAttachment(id: UUID(), kind: .image, filename: "shot.png", relativePath: "shot.png", mimeType: "image/png", byteCount: 64)
        let userText = ChatMessage(role: .user, content: "open site")
        let assistantShot = ChatMessage(role: .assistant, content: "", attachments: [att])
        let userSteerWithAtt = ChatMessage(role: .user, content: "follow this", attachments: [att])

        XCTAssertFalse(ConversationRunCoordinator.hasUserAttachments(in: [userText, assistantShot]))
        XCTAssertTrue(ConversationRunCoordinator.hasUserAttachments(in: [userText, assistantShot, userSteerWithAtt]))

        let noUserSplit = ConversationRunCoordinator.buildDeferredToolCandidates(
            builtInTools: HarnessToolDefinitions.all,
            mcpTools: [],
            conversationHasAttachments: false
        )
        let noUserResident = Set(noUserSplit.residentBuiltInTools.map(\.function.name))
        let noUserDeferred = Set(noUserSplit.deferredPool.map(\.function.name))
        XCTAssertFalse(noUserResident.contains("attachment_copy"))
        XCTAssertFalse(noUserResident.contains("resource_convert"))
        XCTAssertTrue(noUserDeferred.contains("attachment_copy"))
        XCTAssertTrue(noUserDeferred.contains("resource_convert"))

        let userSplit = ConversationRunCoordinator.buildDeferredToolCandidates(
            builtInTools: HarnessToolDefinitions.all,
            mcpTools: [],
            conversationHasAttachments: true
        )
        let userResident = Set(userSplit.residentBuiltInTools.map(\.function.name))
        XCTAssertTrue(userResident.contains("attachment_copy"))
        XCTAssertTrue(userResident.contains("resource_convert"))
    }

    func testDefaultDeferredNamesIncludeEarlyLowFreqAndExcludeLateHighContextTools() {
        let deferred = BuiltInToolCatalog.defaultDeferredNames
        XCTAssertTrue(deferred.contains("browser_use"))
        XCTAssertTrue(deferred.contains("ask_user_question"))
        XCTAssertTrue(deferred.contains("conversation_read"))

        XCTAssertFalse(deferred.contains("artifact_acquire"))
        XCTAssertFalse(deferred.contains("artifact_register"))
        XCTAssertFalse(deferred.contains("tool_result_read"))
        XCTAssertFalse(deferred.contains("shell_task"))
        XCTAssertFalse(deferred.contains("update_plan"))
    }

    func testSingleEnabledMCPToolIsDeferredAndInjectedOnNextManifestAfterToolSearch() throws {
        let root = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: root) }

        let app = AppState(storageRootURL: root)
        try app.mcp.addOrUpdate(MCPServerConfig(id: "solo", command: "true"))
        let soloTool = MCPTool(
            serverID: "solo",
            name: "ping",
            description: "Ping solo server",
            inputSchema: AnyCodable.defaultObjectSchema
        )
        app.mcp.simulateDiscoveryForTesting(
            serverID: "solo",
            generation: app.mcp.connectionGenerationForTesting(serverID: "solo"),
            tools: [soloTool]
        )

        let conversation = app.conversations.newConversation(workspace: nil)
        let runID = UUID()
        let firstManifest = app.conversationRuns.buildRuntimeCapabilityManifest(conversationID: conversation.id, runID: runID)
        let firstToolNames = Set(firstManifest.toolDefinitions.map(\.function.name))
        XCTAssertTrue(firstToolNames.contains("tool_search"))
        XCTAssertFalse(firstToolNames.contains("mcp__solo__ping"))
        XCTAssertTrue(firstManifest.systemPrompt.contains("# DEFERRED TOOLS"))
        XCTAssertTrue(firstManifest.systemPrompt.contains("mcp__solo__ping"))

        let searchOutcome = app.conversationRuns.runToolSearch(
            ProviderToolCall(id: "solo-search", function: .init(name: "tool_search", arguments: #"{"query":"select:mcp__solo__ping"}"#)),
            runID: runID
        )
        XCTAssertFalse(searchOutcome.isError)
        XCTAssertTrue(searchOutcome.content.contains("mcp__solo__ping"))

        let nextManifest = app.conversationRuns.buildRuntimeCapabilityManifest(conversationID: conversation.id, runID: runID)
        let nextToolNames = Set(nextManifest.toolDefinitions.map(\.function.name))
        XCTAssertTrue(nextToolNames.contains("mcp__solo__ping"))
    }

    func testResearchSubagentWithAllowWebKeepsBrowserAndConversationReadDirectlyWithoutToolSearch() throws {
        let root = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: root) }

        let app = AppState(storageRootURL: root)
        let conversation = app.conversations.newConversation(workspace: nil)
        let childRunID = UUID()
        app.conversationRuns.testRegisterSubagentRun(
            SubagentRunBinding(
                taskID: UUID(),
                runID: childRunID,
                parentConversationID: UUID(),
                childConversationID: conversation.id,
                role: .research,
                allowWeb: true
            )
        )

        let manifest = app.conversationRuns.buildRuntimeCapabilityManifest(conversationID: conversation.id, runID: childRunID)
        let names = Set(manifest.toolDefinitions.map(\.function.name))
        XCTAssertTrue(names.contains("browser_use"))
        XCTAssertTrue(names.contains("conversation_read"))
        XCTAssertFalse(names.contains("tool_search"))
        XCTAssertFalse(manifest.systemPrompt.contains("# DEFERRED TOOLS"))
    }

    func testMainConversationRetainsBrowserAndAskUserQuestionSelfDescriptionWhileDeferred() throws {
        let root = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: root) }

        let app = AppState(storageRootURL: root)
        let conversation = app.conversations.newConversation(workspace: nil)
        let manifest = app.conversationRuns.buildRuntimeCapabilityManifest(conversationID: conversation.id)
        let names = Set(manifest.toolDefinitions.map(\.function.name))
        XCTAssertFalse(names.contains("browser_use"))
        XCTAssertFalse(names.contains("ask_user_question"))
        XCTAssertTrue(names.contains("tool_search"))
        XCTAssertTrue(manifest.systemPrompt.contains("browser_use drives Limare's per-conversation browser"))
        XCTAssertTrue(manifest.systemPrompt.contains("ask_user_question shows the user a card of choices"))
    }

    func testPromptReadVersionTruthAndFileSearchContextCap20() async throws {
        XCTAssertTrue(CodingAgentPrompt.base.contains("Use `file_read` before editing; `file_search` locates matches but does not record a read version."))
        XCTAssertFalse(CodingAgentPrompt.base.contains("`file_search` and `file_read` record exact read versions"))

        let schemaData = try JSONEncoder().encode(HarnessToolDefinitions.fileSearchDefinition)
        let schemaJSON = try XCTUnwrap(JSONSerialization.jsonObject(with: schemaData) as? [String: Any])
        let functionJSON = try XCTUnwrap(schemaJSON["function"] as? [String: Any])
        let paramsJSON = try XCTUnwrap(functionJSON["parameters"] as? [String: Any])
        let propsJSON = try XCTUnwrap(paramsJSON["properties"] as? [String: Any])
        let ctxJSON = try XCTUnwrap(propsJSON["context_lines"] as? [String: Any])
        let searchDesc = try XCTUnwrap(ctxJSON["description"] as? String)
        XCTAssertTrue(searchDesc.contains("0-20"))

        let root = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: root) }
        let lines = (1...60).map { "line_\($0) \( $0 == 30 ? "NEEDLE" : "pad")" }.joined(separator: "\n") + "\n"
        try lines.write(to: root.appendingPathComponent("Sample.swift"), atomically: true, encoding: .utf8)

        let logs = DebugLogStore(storageRootURL: root, osLogProjection: { _, _, _ in })
        let workspace = WorkspaceStore(persistence: .runScoped, logs: logs)
        try workspace.setWorkspace(root)
        let permissions = PermissionStore(logs: logs, initialMode: .fullAccess)
        let executor = ToolExecutor(workspace: workspace, permissions: permissions, logs: logs)

        let ctx15 = await executor.execute(
            ProviderToolCall(id: "fs-15", function: .init(name: "file_search", arguments: #"{"query":"NEEDLE","mode":"content","context_lines":15}"#)),
            onUpdate: { _ in }
        )
        XCTAssertFalse(ctx15.isError)
        let json15 = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(ctx15.content.utf8)) as? [String: Any])
        let first15 = try XCTUnwrap((json15["results"] as? [[String: Any]])?.first)
        XCTAssertEqual((first15["context_before"] as? [String])?.count, 15)
        XCTAssertEqual((first15["context_after"] as? [String])?.count, 15)
        XCTAssertNil(json15["truncation_hint"])

        let ctx30 = await executor.execute(
            ProviderToolCall(id: "fs-30", function: .init(name: "file_search", arguments: #"{"query":"NEEDLE","mode":"content","context_lines":30}"#)),
            onUpdate: { _ in }
        )
        XCTAssertFalse(ctx30.isError)
        let json30 = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(ctx30.content.utf8)) as? [String: Any])
        let first30 = try XCTUnwrap((json30["results"] as? [[String: Any]])?.first)
        XCTAssertEqual((first30["context_before"] as? [String])?.count, 20)
        XCTAssertEqual((first30["context_after"] as? [String])?.count, 20)
        let hint30 = try XCTUnwrap(json30["truncation_hint"] as? String)
        XCTAssertTrue(hint30.contains("20"))
        XCTAssertTrue(hint30.contains("file_read"))

        let nonContent = await executor.execute(
            ProviderToolCall(id: "fs-files-30", function: .init(name: "file_search", arguments: #"{"query":"NEEDLE","mode":"files_with_matches","context_lines":30}"#)),
            onUpdate: { _ in }
        )
        XCTAssertFalse(nonContent.isError)
        let jsonNonContent = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(nonContent.content.utf8)) as? [String: Any])
        XCTAssertNil(jsonNonContent["truncation_hint"])
    }

    // MARK: - 2026-12-29 Runtime Usage Audit Regression Tests

    func testEditArgumentsIgnoresEmptyTopLevelPairWhenEditsPresent() throws {
        let jsonWithPlaceholder = #"{"path":"a.txt","old_text":"","new_text":"","edits":[{"old_text":"x","new_text":"y"}]}"#
        let withPlaceholder = try JSONDecoder().decode(EditArguments.self, from: Data(jsonWithPlaceholder.utf8))
        XCTAssertEqual(withPlaceholder.resolvedHunks.count, 1)
        XCTAssertEqual(withPlaceholder.resolvedHunks[0].oldText, "x")
        XCTAssertEqual(withPlaceholder.resolvedHunks[0].newText, "y")

        let jsonDeletion = #"{"path":"a.txt","old_text":"x","new_text":""}"#
        let deletion = try JSONDecoder().decode(EditArguments.self, from: Data(jsonDeletion.utf8))
        XCTAssertEqual(deletion.resolvedHunks.count, 1)
        XCTAssertEqual(deletion.resolvedHunks[0].oldText, "x")
        XCTAssertEqual(deletion.resolvedHunks[0].newText, "")

        let jsonEmptyOnly = #"{"path":"a.txt","old_text":"","new_text":""}"#
        let emptyOnly = try JSONDecoder().decode(EditArguments.self, from: Data(jsonEmptyOnly.utf8))
        XCTAssertEqual(emptyOnly.resolvedHunks.count, 1)
        XCTAssertEqual(emptyOnly.resolvedHunks[0].oldText, "")
        XCTAssertEqual(emptyOnly.resolvedHunks[0].newText, "")
    }

    func testBuiltInComputerUseSkillFrontmatterAndUpdateGuide() {
        let parsed = SkillParser.parse(skillMD: BuiltInComputerUseSkill.markdownContent)
        XCTAssertEqual(parsed.name, "Computer Use")
        XCTAssertEqual(parsed.version, BuiltInComputerUseSkill.version)
        XCTAssertFalse(parsed.isHidden)
        XCTAssertEqual(parsed.mcpServers, [BuiltInComputerUseSkill.mcpServerID])
        XCTAssertFalse(parsed.examples.isEmpty)
        XCTAssertTrue(BuiltInComputerUseSkill.markdownContent.contains("## Update"))
        XCTAssertTrue(BuiltInComputerUseSkill.markdownContent.contains("cua-driver check-update --json"))
        XCTAssertTrue(BuiltInComputerUseSkill.markdownContent.contains("cua-driver update --apply --json"))
        XCTAssertTrue(BuiltInComputerUseSkill.markdownContent.contains("mcp_manage"))
    }

    func testMCPConnectionResolvesCuaDriverExternalFirstThenBundledDirect() {
        let bundleURL = URL(fileURLWithPath: "/Applications/Limare.app")
        let bundled = "/Applications/Limare.app/\(BuiltInComputerUseSkill.bundledHelperRelativePath)"
        let externalApp = BuiltInComputerUseSkill.externalAppBinaryPath
        let pathBin = "/opt/homebrew/bin/\(BuiltInComputerUseSkill.mcpServerID)"
        let bundleHelperDir = "/Applications/Limare.app/Contents/Helpers"

        XCTAssertEqual(externalApp, "/Applications/CuaDriver.app/Contents/MacOS/cua-driver")

        // 1. External CuaDriver.app wins over PATH and bundled helper; keeps ["mcp"] without --direct.
        let r1 = MCPConnection.resolveStdioLaunch(
            command: BuiltInComputerUseSkill.mcpServerID,
            args: BuiltInComputerUseSkill.defaultMCPArgs,
            loginPATH: "\(bundleHelperDir):/opt/homebrew/bin",
            bundleURL: bundleURL,
            isExecutable: { [externalApp, pathBin, bundled].contains($0) }
        )
        XCTAssertEqual(r1, .init(command: externalApp, args: ["mcp"]))

        // 2. External PATH binary wins over bundled helper, and PATH entries inside bundleURL are ignored.
        let r2 = MCPConnection.resolveStdioLaunch(
            command: "cua-driver",
            args: ["mcp"],
            loginPATH: "\(bundleHelperDir):/opt/homebrew/bin",
            bundleURL: bundleURL,
            externalAppBinaryPath: externalApp,
            isExecutable: { [pathBin, bundled].contains($0) }
        )
        XCTAssertEqual(r2, .init(command: pathBin, args: ["mcp"]))

        // 3. Bundled fallback appends --direct for bare `mcp`, does not duplicate it or add it with --socket.
        let r3 = MCPConnection.resolveStdioLaunch(
            command: "cua-driver",
            args: ["mcp"],
            loginPATH: bundleHelperDir,
            bundleURL: bundleURL,
            externalAppBinaryPath: externalApp,
            isExecutable: { $0 == bundled }
        )
        XCTAssertEqual(r3, .init(command: bundled, args: ["mcp", "--direct"]))

        let r3Direct = MCPConnection.resolveStdioLaunch(
            command: "cua-driver",
            args: ["mcp", "--direct"],
            loginPATH: nil,
            bundleURL: bundleURL,
            externalAppBinaryPath: externalApp,
            isExecutable: { $0 == bundled }
        )
        XCTAssertEqual(r3Direct, .init(command: bundled, args: ["mcp", "--direct"]))

        let r3Socket = MCPConnection.resolveStdioLaunch(
            command: "cua-driver",
            args: ["mcp", "--socket", "/tmp/cua.sock"],
            loginPATH: nil,
            bundleURL: bundleURL,
            externalAppBinaryPath: externalApp,
            isExecutable: { $0 == bundled }
        )
        XCTAssertEqual(r3Socket, .init(command: bundled, args: ["mcp", "--socket", "/tmp/cua.sock"]))

        // 4. Unrelated commands and explicit paths pass through unchanged.
        let rOther = MCPConnection.resolveStdioLaunch(
            command: "npx",
            args: ["-y", "some-mcp"],
            loginPATH: "/opt/homebrew/bin",
            bundleURL: bundleURL,
            externalAppBinaryPath: externalApp,
            isExecutable: { _ in true }
        )
        XCTAssertEqual(rOther, .init(command: "npx", args: ["-y", "some-mcp"]))
    }

    @MainActor
    func testMCPStoreSeedsBuiltInCuaDriverOnceAndRespectsDeletionAndLegacyPrefs() throws {
        let root = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: root) }
        let suiteName = "limare.test.cu-seed.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let legacyPrefs = root.appendingPathComponent(BuiltInComputerUseSkill.legacyPreferencesFileName)
        try #"{"isEnabled":false}"#.data(using: .utf8)!.write(to: legacyPrefs)

        let logs = DebugLogStore(storageRootURL: root, osLogProjection: { _, _, _ in })
        let secrets = InMemoryMCPSecretStore()
        let store = MCPStore(logs: logs, storageRootURL: root, secretStore: secrets)
        XCTAssertEqual(store.authorityState, .ready)

        // First seed honors legacy isEnabled == false.
        let seeded = store.seedBuiltInCuaDriverIfNeeded(defaults: defaults, preferenceFileURL: legacyPrefs)
        XCTAssertEqual(seeded, false)
        let cu = try XCTUnwrap(store.servers.first { $0.id == BuiltInComputerUseSkill.mcpServerID })
        XCTAssertEqual(cu.command, "cua-driver")
        XCTAssertEqual(cu.args, ["mcp"])
        XCTAssertFalse(cu.enabled)

        // Deleting cua-driver must NOT re-seed on subsequent launch.
        try store.delete(id: BuiltInComputerUseSkill.mcpServerID)
        XCTAssertNil(store.servers.first { $0.id == BuiltInComputerUseSkill.mcpServerID })
        XCTAssertNil(store.seedBuiltInCuaDriverIfNeeded(defaults: defaults, preferenceFileURL: legacyPrefs))
        XCTAssertNil(store.servers.first { $0.id == BuiltInComputerUseSkill.mcpServerID })

        // Pre-existing cua-driver is never overwritten.
        let suiteName2 = "limare.test.cu-seed-existing.\(UUID().uuidString)"
        let defaults2 = try XCTUnwrap(UserDefaults(suiteName: suiteName2))
        defer { defaults2.removePersistentDomain(forName: suiteName2) }
        let custom = MCPServerConfig(id: BuiltInComputerUseSkill.mcpServerID, enabled: true, command: "/custom/cua-driver", args: ["mcp"])
        try store.addOrUpdate(custom)
        XCTAssertNil(store.seedBuiltInCuaDriverIfNeeded(defaults: defaults2, preferenceFileURL: legacyPrefs))
        XCTAssertEqual(store.servers.first { $0.id == BuiltInComputerUseSkill.mcpServerID }?.command, "/custom/cua-driver")
    }

    func testToolMechanicalTerminalFactDecodesLegacyComputerUseJSON() throws {
        let json = #"{"computerUse":{"transientReleaseOutcome":{"released":{}},"actionKind":"move_cursor","osEventStarted":false,"status":"failed"}}"#
        let decoded = try JSONDecoder().decode(ToolMechanicalTerminalFact.self, from: Data(json.utf8))
        guard case .computerUse(let status, let actionKind, let osEventStarted, let release) = decoded else {
            return XCTFail("Expected .computerUse fact")
        }
        XCTAssertEqual(status, "failed")
        XCTAssertEqual(actionKind, "move_cursor")
        XCTAssertFalse(osEventStarted)
        XCTAssertEqual(release, .released)

        let jsonFailedRelease = #"{"computerUse":{"transientReleaseOutcome":{"failed":{"_0":"timeout"}},"actionKind":"click","osEventStarted":true,"status":"dispatched"}}"#
        let decoded2 = try JSONDecoder().decode(ToolMechanicalTerminalFact.self, from: Data(jsonFailedRelease.utf8))
        guard case .computerUse(let s2, let a2, let started2, let r2) = decoded2 else {
            return XCTFail("Expected .computerUse fact")
        }
        XCTAssertEqual(s2, "dispatched")
        XCTAssertEqual(a2, "click")
        XCTAssertTrue(started2)
        XCTAssertEqual(r2, .failed("timeout"))
    }

    func testCompactionPromptStatesCharacterLimitAndFallbackPreservesPreviousSummary() {
        XCTAssertTrue(ContextCompactionSourceBuilder.systemPrompt.contains("\(ContextLifecycle.maximumSummaryCharacters)"))

        let previousSummary = """
        ### Goals & Context
        KEEP_THIS_PREVIOUS_SUMMARY_ANCHOR
        Users are refactoring Yours workout tracker.
        """
        var messages: [ChatMessage] = []
        for idx in 0..<80 {
            let payload = String(repeating: "x", count: 230)
            let call = ToolCallRecord(
                providerCallID: "read-\(idx)",
                name: "file_read",
                input: "{\"path\":\"file_\(idx).ts\"}",
                state: .completed,
                output: "line1 \(payload)"
            )
            messages.append(ChatMessage(role: .assistant, content: "", toolCalls: [call]))
        }
        let summary = ContextLifecycle.summarize(previous: previousSummary, messages: messages)
        XCTAssertLessThanOrEqual(summary.count, ContextLifecycle.maximumSummaryCharacters)
        XCTAssertTrue(summary.contains("KEEP_THIS_PREVIOUS_SUMMARY_ANCHOR"))
        XCTAssertTrue(summary.hasPrefix("### Goals & Context"))
        XCTAssertFalse(summary.hasPrefix("e_read"))
    }
}

private final class TwoTurnBatchMockClient: ProviderClient, @unchecked Sendable {
    private let lock = NSLock()
    private var turn = 0
    private var capturedToolNames: [[String]] = []
    var requestedToolNameSets: [[String]] { lock.withLock { capturedToolNames } }

    func fetchModelDiscovery(provider: ProviderConfiguration, apiKey: String?) async throws -> ModelDiscoveryResult {
        ModelDiscoveryResult(models: provider.models, completeness: .complete, fetchedAt: Date())
    }

    func streamChat(
        provider: ProviderConfiguration,
        apiKey: String?,
        modelID: String,
        messages: [ChatRequestMessage],
        tools: [ChatToolDefinition],
        options: ChatInferenceOptions,
        attachmentResolver: (@Sendable (ChatAttachment) throws -> Data)?,
        artifactResolver: (@Sendable (UUID) throws -> (data: Data, mimeType: String))?,
        cancellationHandle: ProviderStreamCancellationHandle?,
        onDiagnostics: (@Sendable (ProviderStreamDiagnostics) -> Void)?,
        onRequestToolNames: (@Sendable ([String]) async -> Void)?,
        onAttemptStarted: (@Sendable (Int) async -> Void)?,
        onRetry: (@Sendable (Int, String) async -> Void)?,
        onTransportFailure: (@Sendable (String) async -> Void)?
    ) -> AsyncThrowingStream<AgentStreamEvent, Error> {
        let currentTurn = lock.withLock { () -> Int in
            turn += 1
            return turn
        }
        return AsyncThrowingStream { continuation in
            Task {
                lock.withLock { capturedToolNames.append(tools.map(\.function.name)) }
                await onRequestToolNames?(tools.map(\.function.name))
                if currentTurn == 1 {
                    let calls = [
                        (0, "c1", "file_read", #"{"path":"Submodule/A.swift"}"#),
                        (1, "c2", "file_read", #"{"path":"Submodule/B.swift"}"#),
                        (2, "c3", "file_read", #"{"path":"Submodule/C.swift"}"#),
                    ]
                    for (idx, id, name, args) in calls {
                        continuation.yield(.toolCallDelta(index: idx, id: id, name: name, arguments: args))
                    }
                    onDiagnostics?(ProviderStreamDiagnostics(toolCallEvents: 3, completedReceived: true, streamOpened: true, finishReason: "tool_calls"))
                    continuation.yield(.completed())
                } else {
                    onDiagnostics?(ProviderStreamDiagnostics(textCharacters: 20, completedReceived: true, streamOpened: true, finishReason: "stop"))
                    continuation.yield(.textDelta("Done reading all 3."))
                    continuation.yield(.completed())
                }
                continuation.finish()
            }
        }
    }
}

private final class BackgroundWaitRaceMockClient: ProviderClient, @unchecked Sendable {
    private let lock = NSLock()
    private var turn = 0
    private var capturedLastMessages: [ChatRequestMessage]?
    var waitUntilNoticeQueued: (@Sendable () async -> Void)?
    var lastRequestMessages: [ChatRequestMessage]? { lock.withLock { capturedLastMessages } }

    func fetchModelDiscovery(provider: ProviderConfiguration, apiKey: String?) async throws -> ModelDiscoveryResult {
        ModelDiscoveryResult(models: provider.models, completeness: .complete, fetchedAt: Date())
    }

    func streamChat(
        provider: ProviderConfiguration,
        apiKey: String?,
        modelID: String,
        messages: [ChatRequestMessage],
        tools: [ChatToolDefinition],
        options: ChatInferenceOptions,
        attachmentResolver: (@Sendable (ChatAttachment) throws -> Data)?,
        artifactResolver: (@Sendable (UUID) throws -> (data: Data, mimeType: String))?,
        cancellationHandle: ProviderStreamCancellationHandle?,
        onDiagnostics: (@Sendable (ProviderStreamDiagnostics) -> Void)?,
        onRequestToolNames: (@Sendable ([String]) async -> Void)?,
        onAttemptStarted: (@Sendable (Int) async -> Void)?,
        onRetry: (@Sendable (Int, String) async -> Void)?,
        onTransportFailure: (@Sendable (String) async -> Void)?
    ) -> AsyncThrowingStream<AgentStreamEvent, Error> {
        let currentTurn = lock.withLock { () -> Int in
            turn += 1
            capturedLastMessages = messages
            return turn
        }
        return AsyncThrowingStream { continuation in
            Task {
                await onRequestToolNames?(tools.map(\.function.name))
                if currentTurn == 1 {
                    let args = #"{"command":"sleep 0.2; echo race-done","run_in_background":true}"#
                    continuation.yield(.toolCallDelta(index: 0, id: "race-1", name: "shell_execute", arguments: args))
                    onDiagnostics?(ProviderStreamDiagnostics(toolCallEvents: 1, completedReceived: true, streamOpened: true, finishReason: "tool_calls"))
                    continuation.yield(.completed())
                } else if currentTurn == 2 {
                    // Wait until handleCompletion queues steer BEFORE shell_task(wait) executes.
                    await self.waitUntilNoticeQueued?()
                    let taskID = Self.extractTaskID(from: messages) ?? ""
                    let args = #"{"action":"wait","task_id":"\#(taskID)","timeout_seconds":5}"#
                    continuation.yield(.toolCallDelta(index: 0, id: "race-2", name: "shell_task", arguments: args))
                    onDiagnostics?(ProviderStreamDiagnostics(toolCallEvents: 1, completedReceived: true, streamOpened: true, finishReason: "tool_calls"))
                    continuation.yield(.completed())
                } else {
                    onDiagnostics?(ProviderStreamDiagnostics(textCharacters: 4, completedReceived: true, streamOpened: true, finishReason: "stop"))
                    continuation.yield(.textDelta("done"))
                    continuation.yield(.completed())
                }
                continuation.finish()
            }
        }
    }

    fileprivate static func extractTaskID(from messages: [ChatRequestMessage]) -> String? {
        for msg in messages.reversed() where msg.role == "tool" {
            if let text = msg.content?.textValue,
               let data = text.data(using: .utf8),
               let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
               let taskID = obj["task_id"] as? String {
                return taskID
            }
        }
        return nil
    }
}

private final class AlreadyDeliveredWaitMockClient: ProviderClient, @unchecked Sendable {
    private let lock = NSLock()
    private var turn = 0
    var waitUntilNoticeQueued: (@Sendable () async -> Void)?

    func fetchModelDiscovery(provider: ProviderConfiguration, apiKey: String?) async throws -> ModelDiscoveryResult {
        ModelDiscoveryResult(models: provider.models, completeness: .complete, fetchedAt: Date())
    }

    func streamChat(
        provider: ProviderConfiguration,
        apiKey: String?,
        modelID: String,
        messages: [ChatRequestMessage],
        tools: [ChatToolDefinition],
        options: ChatInferenceOptions,
        attachmentResolver: (@Sendable (ChatAttachment) throws -> Data)?,
        artifactResolver: (@Sendable (UUID) throws -> (data: Data, mimeType: String))?,
        cancellationHandle: ProviderStreamCancellationHandle?,
        onDiagnostics: (@Sendable (ProviderStreamDiagnostics) -> Void)?,
        onRequestToolNames: (@Sendable ([String]) async -> Void)?,
        onAttemptStarted: (@Sendable (Int) async -> Void)?,
        onRetry: (@Sendable (Int, String) async -> Void)?,
        onTransportFailure: (@Sendable (String) async -> Void)?
    ) -> AsyncThrowingStream<AgentStreamEvent, Error> {
        let currentTurn = lock.withLock { () -> Int in
            turn += 1
            return turn
        }
        return AsyncThrowingStream { continuation in
            Task {
                await onRequestToolNames?(tools.map(\.function.name))
                if currentTurn == 1 {
                    let args = #"{"command":"sleep 0.2; echo delivered-done","run_in_background":true}"#
                    continuation.yield(.toolCallDelta(index: 0, id: "deliv-1", name: "shell_execute", arguments: args))
                    onDiagnostics?(ProviderStreamDiagnostics(toolCallEvents: 1, completedReceived: true, streamOpened: true, finishReason: "tool_calls"))
                    continuation.yield(.completed())
                } else if currentTurn == 2 {
                    // Wait until steer notice is queued, then call a benign tool (not wait)
                    // so steeringInputs delivers the notice before turn 3.
                    await self.waitUntilNoticeQueued?()
                    continuation.yield(.toolCallDelta(index: 0, id: "deliv-2", name: "file_list", arguments: #"{"path":"."}"#))
                    onDiagnostics?(ProviderStreamDiagnostics(toolCallEvents: 1, completedReceived: true, streamOpened: true, finishReason: "tool_calls"))
                    continuation.yield(.completed())
                } else if currentTurn == 3 {
                    let taskID = BackgroundWaitRaceMockClient.extractTaskID(from: messages) ?? ""
                    let args = #"{"action":"wait","task_id":"\#(taskID)","timeout_seconds":5}"#
                    continuation.yield(.toolCallDelta(index: 0, id: "deliv-3", name: "shell_task", arguments: args))
                    onDiagnostics?(ProviderStreamDiagnostics(toolCallEvents: 1, completedReceived: true, streamOpened: true, finishReason: "tool_calls"))
                    continuation.yield(.completed())
                } else {
                    onDiagnostics?(ProviderStreamDiagnostics(textCharacters: 4, completedReceived: true, streamOpened: true, finishReason: "stop"))
                    continuation.yield(.textDelta("done"))
                    continuation.yield(.completed())
                }
                continuation.finish()
            }
        }
    }
}
