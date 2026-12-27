import Foundation

/// 启动器加载应用目录的状态。
enum LauncherLoadState: Equatable, Sendable {
    case idle
    case loading
    case loaded
    case failed(String)
}

/// 选中项无法定位（如文件已被移动）时结果列表上方的失败横幅。
/// 打开在面板收起后于后台进行，打开失败改由系统通知告知。
enum LauncherLaunchState: Equatable, Sendable {
    case idle
    case failed(String)
}

/// 启动器查询文件索引的状态。
/// 查询失败时文件分组静默留空，因此没有失败状态。
enum LauncherFileSearchState: Equatable, Sendable {
    case idle
    case searching
    case loaded
}

/// 结果列表的一行：可选中的结果，或不可选中的分组标题。
enum LauncherRow: Hashable, Sendable {
    case sectionHeader(String)
    case result(SearchResult)
}

/// 一段 Quick AI 对话（Chat 直连或 Agent 云端）：按轮次往下排列的提问与流式到达的回答，显示在结果列表的位置。
struct QuickAISession: Equatable, Sendable {
    /// Agent 模式下的一次工具调用状态，用于紧凑进度条与折叠明细。
    struct ToolCall: Equatable, Sendable, Identifiable {
        enum Status: Equatable, Sendable {
            case running
            case waitingApproval
            case ok
            case error
            case denied
            case timeout
            case cancelled
        }

        let callID: String
        let toolName: String
        var argumentsSummary: String
        var argumentsJSON: String
        var status: Status
        var durationMs: Int?
        var preview: String = ""
        var artifactPath: String?
        var subagentLabel: String?
        var subagentSteps: Int?
        var approvalDecision: String?

        var id: String { callID }

        var isActive: Bool {
            status == .running || status == .waitingApproval
        }
    }

    /// 轮次中的上下文压缩提示。
    struct CompactionNotice: Equatable, Sendable {
        let status: String
        let tokensBefore: Int
        let tokensAfter: Int
        let reason: String
    }

    /// 等待用户确认的工具审批请求及到达时间（用于倒计时展示）。
    struct PendingApproval: Equatable, Sendable {
        let request: AgentApprovalRequest
        let receivedAt: Date
        var isSubmitting = false
    }

    /// 一轮提问与回答。
    struct Turn: Equatable, Sendable {
        enum State: Equatable, Sendable {
            case streaming
            case finished
            case failed(String)
        }

        let question: String
        var answer = ""
        var state: State = .streaming
        /// Agent 模式下的流式思考片段（来自 `reasoning_delta`）。
        var reasoning = ""
        /// Agent 模式下的工具调用记录。
        var toolCalls: [ToolCall] = []
        /// 本轮触发的上下文压缩事件。
        var compaction: CompactionNotice?
        /// 是否由用户主动取消中断。
        var isCancelled = false

        /// 显示、复制与发给模型的回答，不含 `<think>` 推理内容。
        var visibleAnswer: String { MarkdownParser.removingThinking(from: answer) }

        /// 本轮所有已完成工具的累计耗时（毫秒）。
        var totalToolDurationMs: Int {
            toolCalls.compactMap(\.durationMs).reduce(0, +)
        }
    }

    /// Agent 云端会话的上下文用量、缓存命中与环境元信息（仅 Agent 模式使用）。
    struct AgentSessionInfo: Equatable, Sendable {
        var workspace = ""
        var approvalMode = ""
        var prefixHash = ""
        var toolNames: [String] = []
        /// 最近一轮结束时的用量（来自 SSE `turn_done`）。
        var lastTurnUsage: AgentTokenUsage?
        /// 最近一轮的执行步数与停止原因（来自 SSE `turn_done`）。
        var lastTurnSteps: Int?
        var lastTurnStopReason: String?
        /// 会话累计用量（来自 `GET /v1/sessions/{id}`，或在每轮结束时先本地累加再由云端校准）。
        var sessionUsage: AgentTokenUsage?
        /// 当前活跃上下文窗口占用估算（来自 `GET /v1/sessions/{id}`、SSE `turn_done` 与 `/compact`）。
        var contextStatus: AgentContextStatus?

        /// 标题栏胶囊优先展示会话累计用量（与弹窗默认口径一致），尚未获取到累计用量时回退到最近一轮用量。
        var displayUsage: AgentTokenUsage? {
            if let sessionUsage, sessionUsage.hasAnyTokens {
                return sessionUsage
            }
            if let lastTurnUsage, lastTurnUsage.hasAnyTokens {
                return lastTurnUsage
            }
            return nil
        }

        /// 是否已获取到任意会话元信息或用量数据。
        var hasMetadata: Bool {
            !workspace.isEmpty
                || !approvalMode.isEmpty
                || !prefixHash.isEmpty
                || !toolNames.isEmpty
                || lastTurnStopReason?.isEmpty == false
        }
    }

    private(set) var turns: [Turn]
    /// 所属模式：Chat 直连大模型，或 Agent 云端 OIMate。
    let mode: QuickAIMode
    /// 这段对话使用的模型（Chat 为设置中的模型名，Agent 为云端返回的模型名）；未知时为空。
    var modelName: String
    /// Agent 模式绑定的云端 `session_id`；Chat 模式为 nil。
    var remoteSessionID: String?
    /// Agent 模式的上下文用量、缓存与环境元信息；Chat 模式为 nil。
    var agentInfo: AgentSessionInfo?
    /// `Cmd+C` 复制后在追问框右端给出反馈；显示一会儿后、回答继续增长或开始新的一轮时复位。
    var isAnswerCopied = false
    /// Agent 模式当前挂起等待人工审批的请求。
    var pendingApproval: PendingApproval?
    /// 会话级轻提示（如自动重建会话、手动压缩结果、审批超时提示）。
    var notice: String?
    /// 正在手动执行上下文压缩。
    var isCompacting = false
    /// 是否由云端历史会话直接打开（打开时默认停在最底部，追问后恢复新问题置顶滚动）。
    var isRestoredFromHistory = false

    init(
        question: String,
        modelName: String = "",
        mode: QuickAIMode = .chat,
        remoteSessionID: String? = nil,
        agentInfo: AgentSessionInfo? = nil
    ) {
        turns = [Turn(question: question)]
        self.mode = mode
        self.modelName = modelName
        self.remoteSessionID = remoteSessionID
        self.agentInfo = mode == .agent ? (agentInfo ?? AgentSessionInfo()) : nil
    }

    /// 从云端会话详情恢复 Agent 历史轮次。
    init(
        mode: QuickAIMode,
        modelName: String,
        remoteSessionID: String?,
        turns: [Turn],
        agentInfo: AgentSessionInfo? = nil,
        isRestoredFromHistory: Bool = false
    ) {
        self.mode = mode
        self.modelName = modelName
        self.remoteSessionID = remoteSessionID
        self.turns = turns
        self.agentInfo = mode == .agent ? (agentInfo ?? AgentSessionInfo()) : nil
        self.isRestoredFromHistory = isRestoredFromHistory
    }

    /// 最后一轮：流式增量写入这一轮，重试也只重来这一轮。
    var lastTurn: Turn {
        get { turns[turns.count - 1] }
        set { turns[turns.count - 1] = newValue }
    }

    var isStreaming: Bool {
        guard let last = turns.last else { return false }
        return last.state == .streaming
    }

    /// 追问：在末尾开始新的一轮。
    mutating func append(question: String) {
        turns.append(Turn(question: question))
        isAnswerCopied = false
        notice = nil
        isRestoredFromHistory = false
    }

    /// 在当前轮次之前补齐从云端拉取的历史轮次（从胶囊态续聊时使用）。
    mutating func prependHistoryTurns(_ historyTurns: [Turn]) {
        guard !historyTurns.isEmpty else { return }
        turns.insert(contentsOf: historyTurns, at: 0)
    }

    /// 重试：清空最后一轮的回答与工具进度，以同一个问题重新输出。
    mutating func restartLastTurn() {
        guard !turns.isEmpty else { return }
        lastTurn = Turn(question: lastTurn.question)
        isAnswerCopied = false
        pendingApproval = nil
        notice = nil
        isRestoredFromHistory = false
    }

    /// 记录一次新的工具开始执行（或更新已有 callID）。
    mutating func recordToolStart(
        callID: String,
        toolName: String,
        argumentsSummary: String,
        argumentsJSON: String
    ) {
        guard !turns.isEmpty else { return }
        if let index = turns[turns.count - 1].toolCalls.firstIndex(where: { $0.callID == callID }) {
            turns[turns.count - 1].toolCalls[index].argumentsSummary = argumentsSummary
            turns[turns.count - 1].toolCalls[index].argumentsJSON = argumentsJSON
            turns[turns.count - 1].toolCalls[index].status = .running
        } else {
            turns[turns.count - 1].toolCalls.append(
                ToolCall(
                    callID: callID,
                    toolName: toolName,
                    argumentsSummary: argumentsSummary,
                    argumentsJSON: argumentsJSON,
                    status: .running
                )
            )
        }
    }

    /// 标记指定工具进入等待人工审批状态。
    mutating func markToolWaitingApproval(callID: String) {
        guard !turns.isEmpty,
              let index = turns[turns.count - 1].toolCalls.firstIndex(where: { $0.callID == callID }) else { return }
        turns[turns.count - 1].toolCalls[index].status = .waitingApproval
    }

    /// 记录工具审批结论。
    mutating func recordToolApproval(_ event: AgentToolApprovalEvent) {
        guard !turns.isEmpty else { return }
        if let index = turns[turns.count - 1].toolCalls.firstIndex(where: { $0.callID == event.callID }) {
            turns[turns.count - 1].toolCalls[index].approvalDecision = event.decision
            if event.decision == "ask_denied" || event.decision == "deny" {
                turns[turns.count - 1].toolCalls[index].status = .denied
            } else if turns[turns.count - 1].toolCalls[index].status == .waitingApproval {
                turns[turns.count - 1].toolCalls[index].status = .running
            }
        }
        if pendingApproval?.request.callID == event.callID {
            pendingApproval = nil
        }
    }

    /// 记录工具执行完成。
    mutating func recordToolFinish(_ event: AgentToolFinishEvent) {
        guard !turns.isEmpty else { return }
        let mappedStatus: ToolCall.Status = switch event.status {
        case "ok": .ok
        case "denied": .denied
        case "timeout": .timeout
        case "cancelled": .cancelled
        default: event.isError ? .error : .ok
        }
        if let index = turns[turns.count - 1].toolCalls.firstIndex(where: { $0.callID == event.callID }) {
            turns[turns.count - 1].toolCalls[index].status = mappedStatus
            turns[turns.count - 1].toolCalls[index].durationMs = event.durationMs
            turns[turns.count - 1].toolCalls[index].preview = event.preview
            turns[turns.count - 1].toolCalls[index].artifactPath = event.artifactPath
            turns[turns.count - 1].toolCalls[index].subagentLabel = event.subagentLabel
            turns[turns.count - 1].toolCalls[index].subagentSteps = event.subagentSteps
        } else {
            turns[turns.count - 1].toolCalls.append(
                ToolCall(
                    callID: event.callID,
                    toolName: event.toolName,
                    argumentsSummary: "",
                    argumentsJSON: "",
                    status: mappedStatus,
                    durationMs: event.durationMs,
                    preview: event.preview,
                    artifactPath: event.artifactPath,
                    subagentLabel: event.subagentLabel,
                    subagentSteps: event.subagentSteps
                )
            )
        }
        if pendingApproval?.request.callID == event.callID {
            pendingApproval = nil
        }
    }

    /// 主动取消当前轮次时收尾进行中的工具与审批状态。
    mutating func markLastTurnCancelled() {
        guard !turns.isEmpty else { return }
        pendingApproval = nil
        for index in turns[turns.count - 1].toolCalls.indices
        where turns[turns.count - 1].toolCalls[index].isActive {
            turns[turns.count - 1].toolCalls[index].status = .cancelled
        }
        turns[turns.count - 1].isCancelled = true
        turns[turns.count - 1].state = .finished
    }

    /// 同步新建云端会话返回的环境元信息（404 重建会话时同步清空旧用量）。
    mutating func applySessionCreated(_ created: AgentSessionCreated) {
        guard mode == .agent else { return }
        remoteSessionID = created.sessionID
        if !created.model.isEmpty {
            modelName = created.model
        }
        agentInfo = AgentSessionInfo(
            workspace: created.workspace,
            approvalMode: created.approvalMode,
            prefixHash: created.prefixHash,
            toolNames: created.toolNames
        )
    }

    /// 同步 `GET /v1/sessions/{id}` 返回的累计用量与会话元信息，同时保留本轮实时统计。
    mutating func applySessionDetail(_ detail: AgentSessionDetail) {
        guard mode == .agent else { return }
        remoteSessionID = detail.sessionID
        if !detail.model.isEmpty {
            modelName = detail.model
        }
        var info = agentInfo ?? AgentSessionInfo()
        info.workspace = detail.workspace
        info.approvalMode = detail.approvalMode
        info.prefixHash = detail.prefixHash
        info.toolNames = detail.toolNames
        info.sessionUsage = detail.usage
        if let context = detail.context {
            info.contextStatus = context
        }
        agentInfo = info
    }

    /// 记录轮次开始时服务端生效的审批模式。
    mutating func recordTurnStart(sessionID: String, approvalMode: String) {
        guard mode == .agent else { return }
        remoteSessionID = sessionID
        var info = agentInfo ?? AgentSessionInfo()
        if !approvalMode.isEmpty {
            info.approvalMode = approvalMode
        }
        agentInfo = info
    }

    /// 记录轮次完成时的本轮用量、步数、结束原因与最新上下文窗口占用，并先在本地累加到会话累计用量。
    mutating func recordTurnDone(
        steps: Int,
        stopReason: String,
        usage: AgentTokenUsage,
        context: AgentContextStatus?
    ) {
        guard mode == .agent else { return }
        var info = agentInfo ?? AgentSessionInfo()
        info.lastTurnUsage = usage
        info.lastTurnSteps = steps
        info.lastTurnStopReason = stopReason
        if let existing = info.sessionUsage {
            info.sessionUsage = existing.adding(usage)
        } else {
            info.sessionUsage = usage
        }
        if let context {
            info.contextStatus = context
        }
        agentInfo = info
    }

    /// 记录自动上下文压缩事件后先本地同步估算上下文占用（本轮结束后仍以 `turn_done.context` 为准）。
    mutating func recordAutoCompaction(_ event: AgentCompactionEvent) {
        guard mode == .agent, event.status == "compacted" else { return }
        guard var info = agentInfo, let existing = info.contextStatus, existing.window > 0 else { return }
        let ratio = (Double(event.tokensAfter) / Double(existing.window) * 10_000).rounded() / 10_000
        info.contextStatus = AgentContextStatus(
            tokens: event.tokensAfter,
            window: existing.window,
            compactThreshold: existing.compactThreshold,
            usageRatio: ratio
        )
        agentInfo = info
    }

    /// 记录手动上下文压缩后更新的 `prefixHash` 与最新上下文窗口占用。
    mutating func recordCompaction(_ result: AgentCompactResult) {
        guard mode == .agent else { return }
        var info = agentInfo ?? AgentSessionInfo()
        var changed = false
        if !result.prefixHash.isEmpty {
            info.prefixHash = result.prefixHash
            changed = true
        }
        if let context = result.context {
            info.contextStatus = context
            changed = true
        }
        if changed {
            agentInfo = info
        }
    }

    /// 最后一轮之前、随最后一轮的提问发给模型的问答：只含有可见回答的轮次（输出到一半失败的部分回答也算），
    /// 没有回答的失败轮次不发送。
    var history: [AIConversationTurn] {
        turns.dropLast().compactMap { turn in
            let answer = turn.visibleAnswer
            return answer.isEmpty ? nil : AIConversationTurn(question: turn.question, answer: answer)
        }
    }

    /// 复制（`Enter` / `Cmd+C`）用的最后一条回答：最近一条有可见内容的回答，都没有时为 nil。
    var answerToCopy: String? {
        turns.lazy.map(\.visibleAnswer).last(where: { !$0.isEmpty })
    }

    /// 回车在当前状态下的作用，面板按键与追问框右端的提示共用同一判断。
    enum ReturnAction: Equatable, Sendable {
        case none
        case followUp
        case copyAndClose
        case retry
    }

    /// 输出期间、压缩期间或等待人工审批时不响应裸回车（审批必须经 ⌘↩ 或按钮防误触）；
    /// 输入框有文字（`hasDraft`）时追问；最后一轮失败或没有可复制的内容时重试这一轮；否则复制并关闭。
    func returnAction(hasDraft: Bool) -> ReturnAction {
        if pendingApproval != nil || isStreaming || isCompacting { return .none }
        if hasDraft { return .followUp }
        guard let last = turns.last else { return .none }
        if case .failed = last.state { return .retry }
        if last.isCancelled { return last.visibleAnswer.isEmpty ? .retry : .copyAndClose }
        return last.visibleAnswer.isEmpty ? .retry : .copyAndClose
    }
}

/// `↑` / `↓` 滚动 Quick AI 回答区的请求；`serial` 递增保证连续同向按键也会触发。
struct QuickAIScrollRequest: Equatable, Sendable {
    var direction = 0
    var serial = 0
}
