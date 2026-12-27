import Foundation
import XCTest

@testable import OI

@MainActor
final class OIMateAgentTests: XCTestCase {
    // MARK: - 配置、URL 与协议解析

    func testAgentConfigurationRequiresValidURLAndNonEmptyToken() {
        XCTAssertNil(AgentConfiguration(baseURLString: "", token: "tok"))
        XCTAssertNil(AgentConfiguration(baseURLString: "https://agent.example.com", token: nil))
        XCTAssertNil(AgentConfiguration(baseURLString: "https://agent.example.com", token: "   "))
        XCTAssertNil(AgentConfiguration(baseURLString: "ftp://agent.example.com", token: "tok"))

        let config = AgentConfiguration(
            baseURLString: " agent.example.com ",
            token: " secret-token ",
            approvalPreference: .manual
        )
        XCTAssertEqual(config?.baseURL.absoluteString, "https://agent.example.com")
        XCTAssertEqual(config?.token, "secret-token")
        XCTAssertEqual(config?.approvalPreference, .manual)
        XCTAssertEqual(
            AgentConfiguration.normalizedBaseURLKey(from: "https://Agent.Example.com///"),
            "https://agent.example.com"
        )
    }

    func testOIMateEndpointURLAvoidsDuplicatingV1() throws {
        let root = try XCTUnwrap(URL(string: "https://agent.example.com"))
        let withV1 = try XCTUnwrap(URL(string: "https://agent.example.com/v1/"))
        let nonV1Suffix = try XCTUnwrap(URL(string: "https://agent.example.com/myv1"))

        XCTAssertEqual(
            OIMateClient.endpointURL(baseURL: root, pathSegments: ["health"]).absoluteString,
            "https://agent.example.com/v1/health"
        )
        XCTAssertEqual(
            OIMateClient.endpointURL(baseURL: withV1, pathSegments: ["sessions", "s1", "turns"]).absoluteString,
            "https://agent.example.com/v1/sessions/s1/turns"
        )
        XCTAssertEqual(
            OIMateClient.endpointURL(baseURL: nonV1Suffix, pathSegments: ["health"]).absoluteString,
            "https://agent.example.com/myv1/v1/health"
        )
    }

    func testParseSSEFramesHandlesAllOIMateEventTypes() {
        let start = OIMateClient.parseSSEFrame(
            eventName: "turn_start",
            dataLine: #"{"session_id":"s1","turn_id":"t1","mode":"agent","approval_mode":"manual"}"#
        )
        XCTAssertEqual(start, .turnStart(sessionID: "s1", turnID: "t1", mode: "agent", approvalMode: "manual"))

        let reasoning = OIMateClient.parseSSEFrame(
            eventName: "reasoning_delta",
            dataLine: #"{"text":"先查一下文件"}"#
        )
        XCTAssertEqual(reasoning, .reasoningDelta("先查一下文件"))

        let text = OIMateClient.parseSSEFrame(
            eventName: "text_delta",
            dataLine: #"{"text":"已完成"}"#
        )
        XCTAssertEqual(text, .textDelta("已完成"))

        let toolStart = OIMateClient.parseSSEFrame(
            eventName: "tool_start",
            dataLine: #"{"call_id":"c1","tool_name":"shell","arguments":{"command":"git status"}}"#
        )
        if case .toolStart(let callID, let toolName, let summary, let json)? = toolStart {
            XCTAssertEqual(callID, "c1")
            XCTAssertEqual(toolName, "shell")
            XCTAssertEqual(summary, "git status")
            XCTAssertTrue(json.contains("git status"))
        } else {
            XCTFail("Expected toolStart event")
        }

        let approval = OIMateClient.parseSSEFrame(
            eventName: "approval_required",
            dataLine: #"{"approval_id":"apr_1","call_id":"c1","tool_name":"shell","reason":"需要执行命令","reviewer_reason":null,"arguments":{"command":"rm -rf tmp"},"timeout_s":180}"#
        )
        if case .approvalRequired(let req)? = approval {
            XCTAssertEqual(req.approvalID, "apr_1")
            XCTAssertEqual(req.toolName, "shell")
            XCTAssertEqual(req.argumentsSummary, "rm -rf tmp")
            XCTAssertEqual(req.timeoutSeconds, 180)
        } else {
            XCTFail("Expected approvalRequired event")
        }

        let toolApproval = OIMateClient.parseSSEFrame(
            eventName: "tool_approval",
            dataLine: #"{"call_id":"c1","tool_name":"shell","decision":"ask_approved","reason":"ok","scope":"once"}"#
        )
        XCTAssertEqual(
            toolApproval,
            .toolApproval(AgentToolApprovalEvent(callID: "c1", toolName: "shell", decision: "ask_approved", reason: "ok", scope: "once"))
        )

        let toolFinish = OIMateClient.parseSSEFrame(
            eventName: "tool_finish",
            dataLine: #"{"call_id":"c1","tool_name":"shell","status":"ok","is_error":false,"duration_ms":42,"preview":"clean","artifact_path":null,"subagent_session_id":null,"subagent_label":null,"subagent_steps":null}"#
        )
        XCTAssertEqual(
            toolFinish,
            .toolFinish(
                AgentToolFinishEvent(
                    callID: "c1",
                    toolName: "shell",
                    status: "ok",
                    isError: false,
                    durationMs: 42,
                    preview: "clean",
                    artifactPath: nil,
                    subagentSessionID: nil,
                    subagentLabel: nil,
                    subagentSteps: nil
                )
            )
        )

        let compaction = OIMateClient.parseSSEFrame(
            eventName: "compaction",
            dataLine: #"{"status":"compacted","tokens_before":18200,"tokens_after":3100,"reason":""}"#
        )
        XCTAssertEqual(
            compaction,
            .compaction(AgentCompactionEvent(status: "compacted", tokensBefore: 18200, tokensAfter: 3100, reason: ""))
        )

        let doneWithoutContext = OIMateClient.parseSSEFrame(
            eventName: "turn_done",
            dataLine: #"{"steps":2,"stop_reason":"end_turn","usage":{"uncached_input_tokens":100,"cache_read_tokens":200,"cache_write_tokens":0,"output_tokens":30,"prompt_tokens":300,"cache_hit_rate":0.6667}}"#
        )
        if case .turnDone(let steps, let stopReason, let usage, let context)? = doneWithoutContext {
            XCTAssertEqual(steps, 2)
            XCTAssertEqual(stopReason, "end_turn")
            XCTAssertEqual(usage.promptTokens, 300)
            XCTAssertNil(context)
        } else {
            XCTFail("Expected turnDone event without context")
        }

        let doneWithContext = OIMateClient.parseSSEFrame(
            eventName: "turn_done",
            dataLine: #"{"steps":2,"stop_reason":"end_turn","usage":{"uncached_input_tokens":100,"cache_read_tokens":200,"cache_write_tokens":0,"output_tokens":30,"prompt_tokens":300,"cache_hit_rate":0.6667},"context":{"tokens":6842,"window":1048576,"compact_threshold":0.8,"usage_ratio":0.0065}}"#
        )
        if case .turnDone(_, _, _, let context)? = doneWithContext {
            XCTAssertEqual(
                context,
                AgentContextStatus(tokens: 6842, window: 1_048_576, compactThreshold: 0.8, usageRatio: 0.0065)
            )
        } else {
            XCTFail("Expected turnDone event with context")
        }

        let cancelled = OIMateClient.parseSSEFrame(
            eventName: "turn_cancelled",
            dataLine: #"{"session_id":"s1","turn_id":"t1"}"#
        )
        XCTAssertEqual(cancelled, .turnCancelled(sessionID: "s1", turnID: "t1"))

        let error = OIMateClient.parseSSEFrame(
            eventName: "error",
            dataLine: #"{"code":"upstream_error","message":"timeout"}"#
        )
        XCTAssertEqual(error, .error(code: "upstream_error", message: "timeout"))
    }

    func testMapHTTPErrorRecognizesAllOIMateErrorCodes() {
        func errorFor(_ status: Int, code: String, message: String = "msg") -> AgentServiceError {
            let body = Data(#"{"error":{"code":"\#(code)","message":"\#(message)"}}"#.utf8)
            return OIMateClient.mapHTTPError(status: status, body: body)
        }

        XCTAssertEqual(errorFor(401, code: "unauthorized"), .unauthorized)
        XCTAssertEqual(errorFor(404, code: "session_not_found"), .sessionNotFound)
        XCTAssertEqual(errorFor(404, code: "approval_not_found"), .approvalNotFound)
        XCTAssertEqual(errorFor(409, code: "session_busy"), .sessionBusy)
        XCTAssertEqual(errorFor(409, code: "session_locked"), .sessionLocked)
        XCTAssertEqual(errorFor(409, code: "approval_already_resolved"), .approvalAlreadyResolved)
        XCTAssertEqual(errorFor(422, code: "validation_error", message: "bad input"), .validationError("bad input"))
        XCTAssertEqual(errorFor(500, code: "session_corrupted"), .sessionCorrupted)
    }

    // MARK: - 模式切换与双模式独立会话

    func testTabCyclesSearchChatAgentSearchAndPreservesIndependentSessions() async {
        let stubAgent = StubAgentService()
        let stubChat = StubChatAnswerer(chunks: ["Chat 回答"])
        let settingsStore = MemoryAppSettingsStore(initial: makeConfiguredSettings())
        let viewModel = makeAgentLauncherViewModel(
            agentService: stubAgent,
            chatAnswerer: stubChat,
            settingsStore: settingsStore
        )

        // 搜索 -> Chat
        viewModel.cycleModeWithTab()
        XCTAssertTrue(viewModel.isQuickAIModeActive)
        XCTAssertEqual(viewModel.quickAIMode, .chat)

        // Chat 发问并完成
        viewModel.query = "Chat 问题"
        await viewModel.startQuickAI()?.value
        XCTAssertEqual(viewModel.quickAISession?.mode, .chat)
        XCTAssertEqual(viewModel.quickAISession?.lastTurn.answer, "Chat 回答")

        // Chat -> Agent（Tab 顺序循环）
        viewModel.cycleModeWithTab()
        XCTAssertTrue(viewModel.isQuickAIModeActive)
        XCTAssertEqual(viewModel.quickAIMode, .agent)
        XCTAssertNil(viewModel.quickAISession)

        // Agent 发问并完成
        stubAgent.streamEventsQueue = [[
            .turnStart(sessionID: "sess-1", turnID: "t1", mode: "agent", approvalMode: "auto"),
            .textDelta("Agent 回答"),
            .turnDone(steps: 1, stopReason: "end_turn", usage: Self.sampleUsage, context: nil),
        ]]
        viewModel.query = "Agent 问题"
        await viewModel.startQuickAI()?.value
        XCTAssertEqual(viewModel.quickAISession?.mode, .agent)
        XCTAssertEqual(viewModel.quickAISession?.lastTurn.answer, "Agent 回答")

        // ⇧Tab 切回 Chat：Chat 对话原样保留
        viewModel.toggleChatAndAgentMode()
        XCTAssertEqual(viewModel.quickAIMode, .chat)
        XCTAssertEqual(viewModel.quickAISession?.lastTurn.answer, "Chat 回答")

        // ⇧Tab 切回 Agent：Agent 对话原样保留
        viewModel.toggleChatAndAgentMode()
        XCTAssertEqual(viewModel.quickAIMode, .agent)
        XCTAssertEqual(viewModel.quickAISession?.lastTurn.answer, "Agent 回答")

        // Agent -> 搜索（Tab 回到搜索）
        viewModel.cycleModeWithTab()
        XCTAssertFalse(viewModel.isQuickAIModeActive)
        XCTAssertNil(viewModel.quickAISession)
    }

    // MARK: - 会话生命周期、404 重建、审批与取消

    func testAgentLazyCreatesPersistsAndReusesSessionAcrossDismissal() async {
        var now = Date(timeIntervalSince1970: 1_000)
        let stubAgent = StubAgentService()
        stubAgent.createdSessionIDs = ["sess-persist"]
        stubAgent.streamEventsQueue = [
            [
                .turnStart(sessionID: "sess-persist", turnID: "t1", mode: "agent", approvalMode: "auto"),
                .textDelta("第一轮回答"),
                .turnDone(steps: 1, stopReason: "end_turn", usage: Self.sampleUsage, context: nil),
            ],
            [
                .turnStart(sessionID: "sess-persist", turnID: "t2", mode: "agent", approvalMode: "auto"),
                .textDelta("第二轮回答"),
                .turnDone(steps: 1, stopReason: "end_turn", usage: Self.sampleUsage, context: nil),
            ],
        ]
        stubAgent.sessionDetails["sess-persist"] = AgentSessionDetail(
            sessionID: "sess-persist",
            mode: "agent",
            channel: "oi",
            sessionKind: "interactive",
            workspace: "/root/OIMate",
            model: "deepseek-v4",
            createdAt: "2026-12-11T10:00:00Z",
            updatedAt: "2026-12-11T10:01:00Z",
            prefixHash: "abc",
            approvalMode: "auto",
            toolNames: ["shell"],
            usage: Self.sampleUsage,
            turns: [
                AgentTurnHistoryItem(
                    sequence: 1,
                    createdAt: "2026-12-11T10:00:10Z",
                    userMessage: "第一问",
                    assistantMessage: "第一轮回答",
                    tools: []
                ),
            ]
        )

        let settingsStore = MemoryAppSettingsStore(initial: makeConfiguredSettings())
        let viewModel = makeAgentLauncherViewModel(
            agentService: stubAgent,
            settingsStore: settingsStore,
            now: { now }
        )

        viewModel.switchQuickAIMode(to: .agent)
        viewModel.query = "第一问"
        await viewModel.startQuickAI()?.value

        XCTAssertEqual(stubAgent.createSessionCount, 1)
        XCTAssertEqual(settingsStore.load().agentLastSessionID, "sess-persist")

        // 收起超过 5 分钟再呼出：回到搜索，再切到 Agent 胶囊显示可续聊状态
        viewModel.prepareForDismissal()
        now = now.addingTimeInterval(400)
        viewModel.prepareForPresentation()
        XCTAssertFalse(viewModel.isQuickAIModeActive)
        viewModel.switchQuickAIMode(to: .agent)
        XCTAssertNil(viewModel.quickAISession)
        XCTAssertTrue(viewModel.hasResumableAgentSession)

        // 发第二问：自动复用旧 session_id、拉取历史补在上方，不再新建会话
        viewModel.query = "第二问"
        await viewModel.startQuickAI()?.value

        XCTAssertEqual(stubAgent.createSessionCount, 1)
        XCTAssertEqual(viewModel.quickAISession?.turns.count, 2)
        XCTAssertEqual(viewModel.quickAISession?.turns.first?.question, "第一问")
        XCTAssertEqual(viewModel.quickAISession?.lastTurn.answer, "第二轮回答")
    }

    func testAgentRecreatesSessionOnceWhenServerReturnsSessionNotFound() async {
        let stubAgent = StubAgentService()
        stubAgent.createdSessionIDs = ["sess-new"]
        stubAgent.getSessionError = AgentServiceError.sessionNotFound
        stubAgent.streamEventsQueue = [[
            .turnStart(sessionID: "sess-new", turnID: "t1", mode: "agent", approvalMode: "auto"),
            .textDelta("重建后成功"),
            .turnDone(steps: 1, stopReason: "end_turn", usage: Self.sampleUsage, context: nil),
        ]]

        var settings = makeConfiguredSettings()
        settings.agentLastSessionID = "sess-stale"
        settings.agentLastSessionBaseURL = "https://agent.example.com"
        let settingsStore = MemoryAppSettingsStore(initial: settings)
        let viewModel = makeAgentLauncherViewModel(agentService: stubAgent, settingsStore: settingsStore)

        viewModel.switchQuickAIMode(to: .agent)
        viewModel.query = "你好"
        await viewModel.startQuickAI()?.value

        XCTAssertEqual(stubAgent.createSessionCount, 1)
        XCTAssertEqual(settingsStore.load().agentLastSessionID, "sess-new")
        XCTAssertEqual(viewModel.quickAISession?.lastTurn.answer, "重建后成功")
        XCTAssertEqual(viewModel.quickAISession?.notice, "原云端会话不存在，已自动开启新会话。")
    }

    func testAgentApprovalBlocksBareReturnNotifiesInBackgroundAndSubmitsDecision() async throws {
        let stubAgent = StubAgentService()
        let notifier = MemoryUserNotifier()
        let settingsStore = MemoryAppSettingsStore(initial: makeConfiguredSettings())
        let viewModel = makeAgentLauncherViewModel(
            agentService: stubAgent,
            settingsStore: settingsStore,
            notifier: notifier
        )

        var continuation: AsyncThrowingStream<AgentStreamEvent, Error>.Continuation?
        stubAgent.customStreamFactory = {
            AsyncThrowingStream { cont in
                continuation = cont
            }
        }

        viewModel.prepareForPresentation()
        viewModel.switchQuickAIMode(to: .agent)
        viewModel.query = "清理临时目录"
        let task = viewModel.startQuickAI()
        try await waitUntil { continuation != nil }

        // 模拟面板收起到后台后服务端推送审批请求
        viewModel.prepareForDismissal()
        continuation?.yield(.turnStart(sessionID: "sess-1", turnID: "t1", mode: "agent", approvalMode: "manual"))
        continuation?.yield(.toolStart(callID: "c1", toolName: "shell", argumentsSummary: "rm -rf tmp", argumentsJSON: "{}"))
        continuation?.yield(.approvalRequired(
            AgentApprovalRequest(
                approvalID: "apr_123",
                callID: "c1",
                toolName: "shell",
                reason: "删除目录",
                reviewerReason: nil,
                argumentsSummary: "rm -rf tmp",
                argumentsJSON: #"{"command":"rm -rf tmp"}"#,
                timeoutSeconds: 180
            )
        ))

        try await waitUntil { viewModel.quickAISession?.pendingApproval?.request.approvalID == "apr_123" }
        XCTAssertEqual(viewModel.quickAIReturnAction, QuickAISession.ReturnAction.none)
        XCTAssertEqual(notifier.records.count, 1)
        XCTAssertEqual(notifier.records.first?.title, "OIMate 需要确认操作")

        // 提交批准
        await viewModel.submitPendingAgentApproval(approved: true)?.value
        XCTAssertEqual(stubAgent.submittedApprovals.count, 1)
        XCTAssertEqual(stubAgent.submittedApprovals.first?.approvalID, "apr_123")
        XCTAssertEqual(stubAgent.submittedApprovals.first?.approved, true)
        XCTAssertNil(viewModel.quickAISession?.pendingApproval)

        continuation?.yield(.toolFinish(
            AgentToolFinishEvent(
                callID: "c1",
                toolName: "shell",
                status: "ok",
                isError: false,
                durationMs: 15,
                preview: "done",
                artifactPath: nil,
                subagentSessionID: nil,
                subagentLabel: nil,
                subagentSteps: nil
            )
        ))
        continuation?.yield(.textDelta("已清理完成"))
        continuation?.yield(.turnDone(steps: 1, stopReason: "end_turn", usage: Self.sampleUsage, context: nil))
        continuation?.finish()
        await task?.value

        XCTAssertEqual(viewModel.quickAISession?.lastTurn.answer, "已清理完成")
        XCTAssertEqual(viewModel.quickAISession?.lastTurn.toolCalls.first?.status, .ok)
    }

    func testAgentTwoStageCancelCallsServerCancelAndKeepsPanelSession() async throws {
        let stubAgent = StubAgentService()
        let settingsStore = MemoryAppSettingsStore(initial: makeConfiguredSettings())
        let viewModel = makeAgentLauncherViewModel(agentService: stubAgent, settingsStore: settingsStore)

        var continuation: AsyncThrowingStream<AgentStreamEvent, Error>.Continuation?
        stubAgent.customStreamFactory = {
            AsyncThrowingStream { cont in
                continuation = cont
            }
        }

        viewModel.switchQuickAIMode(to: .agent)
        viewModel.query = "执行长任务"
        _ = viewModel.startQuickAI()
        try await waitUntil { continuation != nil }
        continuation?.yield(.turnStart(sessionID: "sess-1", turnID: "t1", mode: "agent", approvalMode: "auto"))
        continuation?.yield(.toolStart(callID: "c1", toolName: "shell", argumentsSummary: "sleep 60", argumentsJSON: "{}"))
        try await waitUntil { viewModel.quickAISession?.lastTurn.toolCalls.count == 1 }

        // 首次 Esc 触发 cancelActiveAgentTurnIfRunning：取消并留在面板
        XCTAssertTrue(viewModel.cancelActiveAgentTurnIfRunning())
        XCTAssertNotNil(viewModel.quickAISession)
        XCTAssertEqual(viewModel.quickAISession?.lastTurn.isCancelled, true)
        XCTAssertEqual(viewModel.quickAISession?.lastTurn.toolCalls.first?.status, .cancelled)
        try await waitUntil { stubAgent.cancelledSessionIDs == ["sess-1"] }

        // 再次检查已空闲，第二次 Esc 不再拦截（交由面板收起）
        XCTAssertFalse(viewModel.cancelActiveAgentTurnIfRunning())
    }

    func testAgentManualCompactCommandAndHistorySessionSelection() async {
        let stubAgent = StubAgentService()
        stubAgent.compactResult = AgentCompactResult(
            sessionID: "sess-hist",
            status: "compacted",
            tokensBefore: 18200,
            tokensAfter: 3100,
            reason: "",
            notShorter: false,
            warnings: [],
            prefixHash: "h2"
        )
        let summary = AgentSessionSummary(
            sessionID: "sess-hist",
            mode: "agent",
            channel: "oi",
            sessionKind: "interactive",
            workspace: "/root/OIMate",
            model: "deepseek-v4",
            createdAt: "2026-12-11T10:00:00Z",
            updatedAt: "2026-12-11T11:00:00Z",
            eventCount: 4,
            preview: "历史提问"
        )
        stubAgent.listedSessions = [summary]
        stubAgent.sessionDetails["sess-hist"] = AgentSessionDetail(
            sessionID: "sess-hist",
            mode: "agent",
            channel: "oi",
            sessionKind: "interactive",
            workspace: "/root/OIMate",
            model: "deepseek-v4",
            createdAt: "2026-12-11T10:00:00Z",
            updatedAt: "2026-12-11T11:00:00Z",
            prefixHash: "h1",
            approvalMode: "auto",
            toolNames: ["read_file"],
            usage: Self.sampleUsage,
            turns: [
                AgentTurnHistoryItem(
                    sequence: 1,
                    createdAt: "2026-12-11T10:05:00Z",
                    userMessage: "历史提问",
                    assistantMessage: "历史回答",
                    tools: [
                        AgentTurnToolSummary(callID: "c0", toolName: "read_file", status: "ok", isError: false, durationMs: 5),
                    ]
                ),
            ]
        )

        let settingsStore = MemoryAppSettingsStore(initial: makeConfiguredSettings())
        let viewModel = makeAgentLauncherViewModel(agentService: stubAgent, settingsStore: settingsStore)

        await viewModel.loadAgentHistorySessions()?.value
        XCTAssertEqual(viewModel.agentHistorySessions, [summary])

        await viewModel.selectAgentHistorySession(summary)?.value
        XCTAssertEqual(viewModel.quickAISession?.remoteSessionID, "sess-hist")
        XCTAssertEqual(viewModel.quickAISession?.turns.first?.answer, "历史回答")
        XCTAssertEqual(viewModel.quickAISession?.turns.first?.toolCalls.first?.toolName, "read_file")

        // 输入 /compact 触发手动压缩
        viewModel.query = "/compact"
        await viewModel.startQuickAI()?.value
        XCTAssertEqual(viewModel.query, "")
        XCTAssertEqual(viewModel.quickAISession?.notice, "已压缩上下文：18.2k → 3.1k")
        XCTAssertEqual(viewModel.quickAISession?.agentInfo?.prefixHash, "h2")
    }

    func testAgentSessionCapturesUsageAndMetadataAcrossTurnsRefreshAndCompact() async throws {
        let stubAgent = StubAgentService()
        stubAgent.createdSessionIDs = ["sess-metrics"]
        let turn1Usage = AgentTokenUsage(
            uncachedInputTokens: 800,
            cacheReadTokens: 200,
            cacheWriteTokens: 100,
            outputTokens: 120,
            promptTokens: 1100,
            cacheHitRate: 200.0 / 1100.0
        )
        let turn2Usage = AgentTokenUsage(
            uncachedInputTokens: 200,
            cacheReadTokens: 1800,
            cacheWriteTokens: 0,
            outputTokens: 180,
            promptTokens: 2000,
            cacheHitRate: 0.9
        )
        let serverAuthoritativeUsage = AgentTokenUsage(
            uncachedInputTokens: 1000,
            cacheReadTokens: 2100,
            cacheWriteTokens: 100,
            outputTokens: 300,
            promptTokens: 3200,
            cacheHitRate: 2100.0 / 3200.0
        )
        let contextAfterTurn1 = AgentContextStatus(
            tokens: 6842,
            window: 1_048_576,
            compactThreshold: 0.8,
            usageRatio: 0.0065
        )
        let contextAfterTurn2 = AgentContextStatus(
            tokens: 18_200,
            window: 1_048_576,
            compactThreshold: 0.8,
            usageRatio: 0.0174
        )
        let contextAfterRefresh = AgentContextStatus(
            tokens: 19_000,
            window: 1_048_576,
            compactThreshold: 0.8,
            usageRatio: 0.0181
        )
        let contextAfterCompact = AgentContextStatus(
            tokens: 3100,
            window: 1_048_576,
            compactThreshold: 0.8,
            usageRatio: 0.003
        )
        stubAgent.streamEventsQueue = [
            [
                .turnStart(sessionID: "sess-metrics", turnID: "t1", mode: "agent", approvalMode: "manual"),
                .textDelta("第一轮"),
                .turnDone(steps: 2, stopReason: "end_turn", usage: turn1Usage, context: contextAfterTurn1),
            ],
            [
                .turnStart(sessionID: "sess-metrics", turnID: "t2", mode: "agent", approvalMode: "manual"),
                .textDelta("第二轮"),
                .turnDone(steps: 3, stopReason: "end_turn", usage: turn2Usage, context: contextAfterTurn2),
            ],
        ]
        stubAgent.sessionDetails["sess-metrics"] = AgentSessionDetail(
            sessionID: "sess-metrics",
            mode: "agent",
            channel: "oi",
            sessionKind: "interactive",
            workspace: "/root/workspace",
            model: "deepseek-v4",
            createdAt: "2026-12-11T10:00:00Z",
            updatedAt: "2026-12-11T10:02:00Z",
            prefixHash: "abcdef123456",
            approvalMode: "manual",
            toolNames: ["shell", "read_file", "write_file"],
            usage: serverAuthoritativeUsage,
            context: contextAfterRefresh,
            turns: []
        )
        stubAgent.compactResult = AgentCompactResult(
            sessionID: "sess-metrics",
            status: "compacted",
            tokensBefore: 18200,
            tokensAfter: 3100,
            reason: "",
            notShorter: false,
            warnings: [],
            prefixHash: "compacted999",
            context: contextAfterCompact
        )

        let settingsStore = MemoryAppSettingsStore(initial: makeConfiguredSettings())
        let viewModel = makeAgentLauncherViewModel(
            agentService: stubAgent,
            chatAnswerer: StubChatAnswerer(chunks: ["Chat OK"]),
            settingsStore: settingsStore
        )

        // Chat 模式不携带 Agent 元信息
        viewModel.switchQuickAIMode(to: .chat)
        viewModel.query = "普通对话"
        await viewModel.startQuickAI()?.value
        XCTAssertNil(viewModel.quickAISession?.agentInfo)

        // Agent 第 1 轮：创建会话元信息 + 本轮用量
        viewModel.switchQuickAIMode(to: .agent)
        viewModel.query = "第一问"
        await viewModel.startQuickAI()?.value

        let infoAfterTurn1 = try XCTUnwrap(viewModel.quickAISession?.agentInfo)
        XCTAssertEqual(infoAfterTurn1.workspace, "/root/OIMate")
        XCTAssertEqual(infoAfterTurn1.approvalMode, "manual")
        XCTAssertEqual(infoAfterTurn1.prefixHash, "prefix")
        XCTAssertEqual(infoAfterTurn1.toolNames, ["shell"])
        XCTAssertEqual(infoAfterTurn1.lastTurnUsage, turn1Usage)
        XCTAssertEqual(infoAfterTurn1.sessionUsage, turn1Usage)
        XCTAssertEqual(infoAfterTurn1.displayUsage, turn1Usage)
        XCTAssertEqual(infoAfterTurn1.contextStatus, contextAfterTurn1)
        XCTAssertEqual(infoAfterTurn1.lastTurnSteps, 2)
        XCTAssertEqual(infoAfterTurn1.lastTurnStopReason, "end_turn")

        // Agent 第 2 轮：本轮用量更新，累计用量本地累加，标题栏优先展示累计口径
        viewModel.query = "第二问"
        await viewModel.startQuickAI()?.value

        let infoAfterTurn2 = try XCTUnwrap(viewModel.quickAISession?.agentInfo)
        XCTAssertEqual(infoAfterTurn2.lastTurnUsage, turn2Usage)
        XCTAssertEqual(infoAfterTurn2.sessionUsage, turn1Usage.adding(turn2Usage))
        XCTAssertEqual(infoAfterTurn2.displayUsage, turn1Usage.adding(turn2Usage))
        XCTAssertEqual(infoAfterTurn2.contextStatus, contextAfterTurn2)
        XCTAssertEqual(infoAfterTurn2.lastTurnSteps, 3)

        // 手动刷新详情：以云端累计用量与元信息为准，同时保留最近一轮统计
        await viewModel.refreshAgentSessionInfo()?.value
        let infoAfterRefresh = try XCTUnwrap(viewModel.quickAISession?.agentInfo)
        XCTAssertEqual(infoAfterRefresh.workspace, "/root/workspace")
        XCTAssertEqual(infoAfterRefresh.prefixHash, "abcdef123456")
        XCTAssertEqual(infoAfterRefresh.toolNames, ["shell", "read_file", "write_file"])
        XCTAssertEqual(infoAfterRefresh.sessionUsage, serverAuthoritativeUsage)
        XCTAssertEqual(infoAfterRefresh.displayUsage, serverAuthoritativeUsage)
        XCTAssertEqual(infoAfterRefresh.contextStatus, contextAfterRefresh)
        XCTAssertEqual(infoAfterRefresh.lastTurnUsage, turn2Usage)
        XCTAssertFalse(viewModel.isRefreshingAgentSessionInfo)
        XCTAssertNil(viewModel.agentSessionInfoError)

        // 手动压缩后更新 prefixHash 与最新上下文窗口占用
        await viewModel.compactCurrentAgentSession()?.value
        XCTAssertEqual(viewModel.quickAISession?.agentInfo?.prefixHash, "compacted999")
        XCTAssertEqual(viewModel.quickAISession?.agentInfo?.contextStatus, contextAfterCompact)
    }

    func testAgentHistorySelectionPopulatesSessionUsageAndMetadata() async throws {
        let stubAgent = StubAgentService()
        let summary = AgentSessionSummary(
            sessionID: "sess-hist-usage",
            mode: "agent",
            channel: "oi",
            sessionKind: "interactive",
            workspace: "/root/workspace",
            model: "deepseek-v4",
            createdAt: "2026-12-11T10:00:00Z",
            updatedAt: "2026-12-11T11:00:00Z",
            eventCount: 2,
            preview: "历史会话"
        )
        stubAgent.sessionDetails["sess-hist-usage"] = AgentSessionDetail(
            sessionID: "sess-hist-usage",
            mode: "agent",
            channel: "oi",
            sessionKind: "interactive",
            workspace: "/root/workspace",
            model: "deepseek-v4",
            createdAt: "2026-12-11T10:00:00Z",
            updatedAt: "2026-12-11T11:00:00Z",
            prefixHash: "hist1234",
            approvalMode: "auto",
            toolNames: ["read_file", "shell"],
            usage: Self.sampleUsage,
            turns: [
                AgentTurnHistoryItem(
                    sequence: 1,
                    createdAt: "2026-12-11T10:05:00Z",
                    userMessage: "问",
                    assistantMessage: "答",
                    tools: []
                ),
            ]
        )

        let viewModel = makeAgentLauncherViewModel(
            agentService: stubAgent,
            settingsStore: MemoryAppSettingsStore(initial: makeConfiguredSettings())
        )
        await viewModel.selectAgentHistorySession(summary)?.value

        let info = try XCTUnwrap(viewModel.quickAISession?.agentInfo)
        XCTAssertEqual(viewModel.quickAISession?.isRestoredFromHistory, true)
        XCTAssertEqual(info.workspace, "/root/workspace")
        XCTAssertEqual(info.approvalMode, "auto")
        XCTAssertEqual(info.prefixHash, "hist1234")
        XCTAssertEqual(info.toolNames, ["read_file", "shell"])
        XCTAssertNil(info.lastTurnUsage)
        XCTAssertEqual(info.sessionUsage, Self.sampleUsage)
        XCTAssertEqual(info.displayUsage, Self.sampleUsage)
        XCTAssertEqual(LauncherViewModel.formatTokenCount(512), "512")
        XCTAssertEqual(LauncherViewModel.formatTokenCount(18_200), "18.2k")
        XCTAssertEqual(LauncherViewModel.formatTokenCount(1_250_000), "1.25M")
        XCTAssertEqual(LauncherViewModel.formatContextWindow(1_048_576), "1M")
        XCTAssertEqual(LauncherViewModel.formatContextWindow(131_072), "128k")
        XCTAssertEqual(LauncherViewModel.formatContextWindow(200_000), "200k")
        XCTAssertEqual(LauncherViewModel.formatContextUsagePercent(0), "0%")
        XCTAssertEqual(LauncherViewModel.formatContextUsagePercent(0.0065), "0.7%")
        XCTAssertEqual(LauncherViewModel.formatContextUsagePercent(0.334), "33%")
        let tinyContext = AgentContextStatus(tokens: 20, window: 1_048_576, compactThreshold: 0.8, usageRatio: 0)
        XCTAssertGreaterThan(tinyContext.effectiveUsageRatio, 0)
    }

    // MARK: - 设置页与持久化

    func testSettingsViewModelChecksAgentHealthAndIsolatesOIMateToken() async {
        let stubAgent = StubAgentService()
        let oimateKeyStore = MemoryAPIKeyStore(initial: "tok-initial")
        let quickAIKeyStore = MemoryAPIKeyStore(initial: "sk-chat")
        var settings = AppSettings()
        settings.agentBaseURL = "https://agent.example.com"
        let settingsViewModel = SettingsViewModel(
            settingsStore: MemoryAppSettingsStore(initial: settings),
            loginItemController: StubLoginItemController(),
            quickAIKeyStore: quickAIKeyStore,
            oimateKeyStore: oimateKeyStore,
            checkAgentHealth: CheckAgentHealth(service: stubAgent)
        )

        settingsViewModel.reloadOIMateAPIToken()
        XCTAssertEqual(settingsViewModel.oimateAPIToken, "tok-initial")
        XCTAssertEqual(quickAIKeyStore.load(), "sk-chat")

        await settingsViewModel.checkAgentConnection()?.value
        XCTAssertEqual(settingsViewModel.agentHealthStatus, .connected(stubAgent.health))

        // 修改 Token 后连接状态重置，提交后独立写入 oimateKeyStore
        settingsViewModel.setOIMateAPIToken("tok-updated")
        XCTAssertNil(settingsViewModel.agentHealthStatus)
        settingsViewModel.commitOIMateAPIToken()
        XCTAssertEqual(oimateKeyStore.load(), "tok-updated")
        XCTAssertEqual(quickAIKeyStore.load(), "sk-chat")
    }

    func testUserDefaultsStoreRoundTripsAgentSettings() throws {
        let suiteName = "OITests-AgentSettings-\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let store = UserDefaultsAppSettingsStore(defaults: defaults)
        var settings = store.load()
        settings.quickAIMode = .agent
        settings.agentBaseURL = "https://agent.example.com"
        settings.agentApprovalPreference = .manual
        settings.agentLastSessionID = "sess-42"
        settings.agentLastSessionBaseURL = "https://agent.example.com"
        store.save(settings)

        let reloaded = UserDefaultsAppSettingsStore(defaults: defaults).load()
        XCTAssertEqual(reloaded.quickAIMode, .agent)
        XCTAssertEqual(reloaded.agentBaseURL, "https://agent.example.com")
        XCTAssertEqual(reloaded.agentApprovalPreference, .manual)
        XCTAssertEqual(reloaded.agentLastSessionID, "sess-42")
        XCTAssertEqual(reloaded.agentLastSessionBaseURL, "https://agent.example.com")
    }

    // MARK: - 测试辅助

    private static let sampleUsage = AgentTokenUsage(
        uncachedInputTokens: 100,
        cacheReadTokens: 200,
        cacheWriteTokens: 0,
        outputTokens: 50,
        promptTokens: 300,
        cacheHitRate: 0.6667
    )

    private func makeConfiguredSettings() -> AppSettings {
        var settings = AppSettings()
        settings.quickAIBaseURL = "https://api.openai.com/v1"
        settings.quickAIModel = "gpt-4o-mini"
        settings.agentBaseURL = "https://agent.example.com"
        settings.agentApprovalPreference = .serverDefault
        return settings
    }

    private func makeAgentLauncherViewModel(
        agentService: StubAgentService,
        chatAnswerer: any AIAnswering = StubChatAnswerer(chunks: []),
        settingsStore: any AppSettingsStoring,
        notifier: any UserNotifying = MemoryUserNotifier(),
        now: @escaping () -> Date = { Date() }
    ) -> LauncherViewModel {
        LauncherViewModel(
            discoverApplications: DiscoverApplications(catalog: StubAppCatalog(descriptors: [])),
            launchApplication: LaunchApplication(launcher: StubApplicationLauncher()),
            askQuickAI: AskQuickAI(
                answerer: chatAnswerer,
                settingsStore: settingsStore,
                keyStore: MemoryAPIKeyStore(initial: "sk-chat")
            ),
            manageAgentSession: ManageAgentSession(
                service: agentService,
                settingsStore: settingsStore,
                keyStore: MemoryAPIKeyStore(initial: "oimate-token")
            ),
            settingsStore: settingsStore,
            notifier: notifier,
            now: now
        )
    }
}

private struct StubChatAnswerer: AIAnswering {
    let chunks: [String]

    func streamAnswer(
        to question: String,
        history: [AIConversationTurn],
        systemPrompt: String,
        configuration: AIEndpointConfiguration
    ) -> AsyncThrowingStream<String, Error> {
        let chunks = self.chunks
        return AsyncThrowingStream { continuation in
            for chunk in chunks {
                continuation.yield(chunk)
            }
            continuation.finish()
        }
    }
}

private final class StubAgentService: AgentServicing, @unchecked Sendable {
    var health = AgentHealth(
        status: "ok",
        model: "deepseek-v4",
        workspace: "/root/OIMate",
        approvalMode: "auto",
        toolsCount: 16
    )
    var listedSessions: [AgentSessionSummary] = []
    var createdSessionIDs: [String] = ["sess-1"]
    var createSessionCount = 0
    var sessionDetails: [String: AgentSessionDetail] = [:]
    var getSessionError: Error?
    var streamEventsQueue: [[AgentStreamEvent]] = []
    var customStreamFactory: (() -> AsyncThrowingStream<AgentStreamEvent, Error>)?
    var submittedApprovals: [(sessionID: String, approvalID: String, approved: Bool)] = []
    var cancelledSessionIDs: [String] = []
    var compactResult = AgentCompactResult(
        sessionID: "sess-1",
        status: "skipped",
        tokensBefore: 100,
        tokensAfter: 100,
        reason: "short",
        notShorter: true,
        warnings: [],
        prefixHash: "p1"
    )

    func checkHealth(configuration: AgentConfiguration) async throws -> AgentHealth {
        health
    }

    func listSessions(limit: Int, channel: String?, configuration: AgentConfiguration) async throws -> [AgentSessionSummary] {
        listedSessions
    }

    func createSession(
        mode: String,
        channel: String,
        approvalMode: String?,
        configuration: AgentConfiguration
    ) async throws -> AgentSessionCreated {
        let id = createSessionCount < createdSessionIDs.count ? createdSessionIDs[createSessionCount] : "sess-\(createSessionCount + 1)"
        createSessionCount += 1
        return AgentSessionCreated(
            sessionID: id,
            mode: mode,
            channel: channel,
            workspace: health.workspace,
            model: health.model,
            createdAt: "2026-12-11T10:00:00Z",
            prefixHash: "prefix",
            approvalMode: approvalMode ?? health.approvalMode,
            toolNames: ["shell"]
        )
    }

    func getSession(sessionID: String, configuration: AgentConfiguration) async throws -> AgentSessionDetail {
        if let getSessionError {
            throw getSessionError
        }
        guard let detail = sessionDetails[sessionID] else {
            throw AgentServiceError.sessionNotFound
        }
        return detail
    }

    func streamTurn(
        sessionID: String,
        message: String,
        approvalMode: String?,
        configuration: AgentConfiguration
    ) -> AsyncThrowingStream<AgentStreamEvent, Error> {
        if let customStreamFactory {
            return customStreamFactory()
        }
        let events = streamEventsQueue.isEmpty ? [] : streamEventsQueue.removeFirst()
        return AsyncThrowingStream { continuation in
            for event in events {
                continuation.yield(event)
            }
            continuation.finish()
        }
    }

    func submitApproval(
        sessionID: String,
        approvalID: String,
        approved: Bool,
        configuration: AgentConfiguration
    ) async throws {
        submittedApprovals.append((sessionID, approvalID, approved))
    }

    func cancelTurn(sessionID: String, configuration: AgentConfiguration) async throws {
        cancelledSessionIDs.append(sessionID)
    }

    func compactSession(sessionID: String, configuration: AgentConfiguration) async throws -> AgentCompactResult {
        compactResult
    }
}
