import Foundation

/// OIMate `GET /v1/health` 返回的服务运行概览。
struct AgentHealth: Sendable, Equatable {
    let status: String
    let model: String
    let workspace: String
    let approvalMode: String
    let toolsCount: Int
}

/// OIMate 归一化 Token 用量统计。
struct AgentTokenUsage: Sendable, Equatable {
    let uncachedInputTokens: Int
    let cacheReadTokens: Int
    let cacheWriteTokens: Int
    let outputTokens: Int
    let promptTokens: Int
    let cacheHitRate: Double

    /// 是否包含任意非零 Token 统计，用于在尚无用量时隐藏数字胶囊。
    var hasAnyTokens: Bool {
        promptTokens > 0
            || outputTokens > 0
            || cacheReadTokens > 0
            || cacheWriteTokens > 0
            || uncachedInputTokens > 0
    }

    /// 累加两份用量并重算缓存命中率（用于在拉取云端详情前实时更新会话累计统计）。
    func adding(_ other: AgentTokenUsage) -> AgentTokenUsage {
        let uncached = uncachedInputTokens + other.uncachedInputTokens
        let cacheRead = cacheReadTokens + other.cacheReadTokens
        let cacheWrite = cacheWriteTokens + other.cacheWriteTokens
        let output = outputTokens + other.outputTokens
        let prompt = promptTokens + other.promptTokens
        let hitRate = prompt > 0 ? Double(cacheRead) / Double(prompt) : 0
        return AgentTokenUsage(
            uncachedInputTokens: uncached,
            cacheReadTokens: cacheRead,
            cacheWriteTokens: cacheWrite,
            outputTokens: output,
            promptTokens: prompt,
            cacheHitRate: hitRate
        )
    }
}

/// 云端会话列表中的单条摘要（`GET /v1/sessions`）。
struct AgentSessionSummary: Sendable, Equatable, Identifiable {
    let sessionID: String
    let mode: String
    let channel: String?
    let sessionKind: String
    let workspace: String
    let model: String
    let createdAt: String
    let updatedAt: String
    let eventCount: Int
    let preview: String

    var id: String { sessionID }
}

/// 创建云端会话成功后的响应（`POST /v1/sessions`）。
struct AgentSessionCreated: Sendable, Equatable {
    let sessionID: String
    let mode: String
    let channel: String?
    let workspace: String
    let model: String
    let createdAt: String
    let prefixHash: String
    let approvalMode: String
    let toolNames: [String]
}

/// 历史轮次中的单次工具调用摘要。
struct AgentTurnToolSummary: Sendable, Equatable, Identifiable {
    let callID: String
    let toolName: String
    let status: String
    let isError: Bool
    let durationMs: Int

    var id: String { callID }
}

/// 会话详情中的单轮问答历史。
struct AgentTurnHistoryItem: Sendable, Equatable {
    let sequence: Int
    let createdAt: String
    let userMessage: String
    let assistantMessage: String
    let tools: [AgentTurnToolSummary]
}

/// 云端会话详情与历史轮次（`GET /v1/sessions/{session_id}`）。
struct AgentSessionDetail: Sendable, Equatable {
    let sessionID: String
    let mode: String
    let channel: String?
    let sessionKind: String
    let workspace: String
    let model: String
    let createdAt: String
    let updatedAt: String
    let prefixHash: String
    let approvalMode: String
    let toolNames: [String]
    let usage: AgentTokenUsage
    let turns: [AgentTurnHistoryItem]
}

/// 手动触发上下文压缩的响应（`POST /v1/sessions/{session_id}/compact`）。
struct AgentCompactResult: Sendable, Equatable {
    let sessionID: String
    let status: String
    let tokensBefore: Int
    let tokensAfter: Int
    let reason: String
    let notShorter: Bool
    let warnings: [String]
    let prefixHash: String
}

/// Gatekeeper 挂起等待人工审批的工具调用请求（SSE `approval_required`）。
struct AgentApprovalRequest: Sendable, Equatable, Identifiable {
    let approvalID: String
    let callID: String
    let toolName: String
    let reason: String
    let reviewerReason: String?
    let argumentsSummary: String
    let argumentsJSON: String
    let timeoutSeconds: Int

    var id: String { approvalID }
}

/// Gatekeeper 审批结论（SSE `tool_approval`）。
struct AgentToolApprovalEvent: Sendable, Equatable {
    let callID: String
    let toolName: String
    let decision: String
    let reason: String
    let scope: String
}

/// 工具调用执行结束（SSE `tool_finish`）。
struct AgentToolFinishEvent: Sendable, Equatable {
    let callID: String
    let toolName: String
    let status: String
    let isError: Bool
    let durationMs: Int
    let preview: String
    let artifactPath: String?
    let subagentSessionID: String?
    let subagentLabel: String?
    let subagentSteps: Int?
}

/// 自动上下文压缩事件（SSE `compaction`）。
struct AgentCompactionEvent: Sendable, Equatable {
    let status: String
    let tokensBefore: Int
    let tokensAfter: Int
    let reason: String
}

/// OIMate `/turns` 接口推送的全部 11 种 SSE 事件。
enum AgentStreamEvent: Sendable, Equatable {
    case turnStart(sessionID: String, turnID: String, mode: String, approvalMode: String)
    case reasoningDelta(String)
    case textDelta(String)
    case toolStart(callID: String, toolName: String, argumentsSummary: String, argumentsJSON: String)
    case approvalRequired(AgentApprovalRequest)
    case toolApproval(AgentToolApprovalEvent)
    case toolFinish(AgentToolFinishEvent)
    case compaction(AgentCompactionEvent)
    case turnDone(steps: Int, stopReason: String, usage: AgentTokenUsage)
    case turnCancelled(sessionID: String, turnID: String)
    case error(code: String, message: String)
}
