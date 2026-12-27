import Foundation

/// 云端个人 Agent（OIMate）的 HTTP + SSE 客户端实现，对接 `oimate serve` `/v1/*` 接口。
struct OIMateClient: AgentServicing {
    /// 流式对话相邻数据包之间的空闲超时：服务端每 15 秒推送 `: ping` 保活，放宽到 180 秒以兼容长工具执行与审批等待。
    static let streamIdleTimeout: TimeInterval = 180
    /// 普通管理接口超时（健康检查、会话列表、创建、审批、取消）。
    static let requestTimeout: TimeInterval = 15
    /// 手动上下文压缩需调用服务端摘要模型，适当放宽超时。
    static let compactTimeout: TimeInterval = 60

    private let session: URLSession

    init(session: URLSession = .shared) {
        self.session = session
    }

    func checkHealth(configuration: AgentConfiguration) async throws -> AgentHealth {
        let request = makeJSONRequest(
            url: Self.endpointURL(baseURL: configuration.baseURL, pathSegments: ["health"]),
            method: "GET",
            token: configuration.token,
            timeout: Self.requestTimeout
        )
        let data = try await performDataRequest(request)
        guard let payload = try? JSONDecoder().decode(HealthPayload.self, from: data) else {
            throw AgentServiceError.invalidResponse
        }
        return AgentHealth(
            status: payload.status,
            model: payload.model,
            workspace: payload.workspace,
            approvalMode: payload.approvalMode,
            toolsCount: payload.toolsCount,
            contextWindow: payload.contextWindow,
            compactThreshold: payload.compactThreshold
        )
    }

    func listSessions(
        limit: Int,
        channel: String?,
        configuration: AgentConfiguration
    ) async throws -> [AgentSessionSummary] {
        var components = URLComponents(
            url: Self.endpointURL(baseURL: configuration.baseURL, pathSegments: ["sessions"]),
            resolvingAgainstBaseURL: false
        )
        var queryItems = [URLQueryItem(name: "limit", value: String(min(max(limit, 1), 100)))]
        if let channel, !channel.isEmpty {
            queryItems.append(URLQueryItem(name: "channel", value: channel))
        }
        components?.queryItems = queryItems
        guard let url = components?.url else {
            throw AgentServiceError.invalidResponse
        }
        let request = makeJSONRequest(
            url: url,
            method: "GET",
            token: configuration.token,
            timeout: Self.requestTimeout
        )
        let data = try await performDataRequest(request)
        guard let payload = try? JSONDecoder().decode(SessionListPayload.self, from: data) else {
            throw AgentServiceError.invalidResponse
        }
        return payload.sessions.map {
            AgentSessionSummary(
                sessionID: $0.sessionID,
                mode: $0.mode,
                channel: $0.channel,
                sessionKind: $0.sessionKind,
                workspace: $0.workspace,
                model: $0.model,
                createdAt: $0.createdAt,
                updatedAt: $0.updatedAt,
                eventCount: $0.eventCount,
                preview: $0.preview
            )
        }
    }

    func createSession(
        mode: String,
        channel: String,
        approvalMode: String?,
        configuration: AgentConfiguration
    ) async throws -> AgentSessionCreated {
        let body = CreateSessionBody(mode: mode, channel: channel, approvalMode: approvalMode)
        var request = makeJSONRequest(
            url: Self.endpointURL(baseURL: configuration.baseURL, pathSegments: ["sessions"]),
            method: "POST",
            token: configuration.token,
            timeout: Self.requestTimeout
        )
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.httpBody = try? JSONEncoder().encode(body)

        let data = try await performDataRequest(request)
        guard let payload = try? JSONDecoder().decode(SessionCreatedPayload.self, from: data) else {
            throw AgentServiceError.invalidResponse
        }
        return AgentSessionCreated(
            sessionID: payload.sessionID,
            mode: payload.mode,
            channel: payload.channel,
            workspace: payload.workspace,
            model: payload.model,
            createdAt: payload.createdAt,
            prefixHash: payload.prefixHash,
            approvalMode: payload.approvalMode,
            toolNames: payload.toolNames
        )
    }

    func getSession(sessionID: String, configuration: AgentConfiguration) async throws -> AgentSessionDetail {
        let request = makeJSONRequest(
            url: Self.endpointURL(baseURL: configuration.baseURL, pathSegments: ["sessions", sessionID]),
            method: "GET",
            token: configuration.token,
            timeout: Self.requestTimeout
        )
        let data = try await performDataRequest(request)
        guard let payload = try? JSONDecoder().decode(SessionDetailPayload.self, from: data) else {
            throw AgentServiceError.invalidResponse
        }
        return AgentSessionDetail(
            sessionID: payload.sessionID,
            mode: payload.mode,
            channel: payload.channel,
            sessionKind: payload.sessionKind,
            workspace: payload.workspace,
            model: payload.model,
            createdAt: payload.createdAt,
            updatedAt: payload.updatedAt,
            prefixHash: payload.prefixHash,
            approvalMode: payload.approvalMode,
            toolNames: payload.toolNames,
            usage: payload.usage.domainValue,
            context: payload.context?.domainValue,
            turns: payload.turns.map { turn in
                AgentTurnHistoryItem(
                    sequence: turn.sequence,
                    createdAt: turn.createdAt,
                    userMessage: turn.userMessage,
                    assistantMessage: turn.assistantMessage,
                    tools: turn.tools.map {
                        AgentTurnToolSummary(
                            callID: $0.callID,
                            toolName: $0.toolName,
                            status: $0.status,
                            isError: $0.isError,
                            durationMs: $0.durationMs
                        )
                    }
                )
            }
        )
    }

    func streamTurn(
        sessionID: String,
        message: String,
        approvalMode: String?,
        configuration: AgentConfiguration
    ) -> AsyncThrowingStream<AgentStreamEvent, Error> {
        var request = makeJSONRequest(
            url: Self.endpointURL(baseURL: configuration.baseURL, pathSegments: ["sessions", sessionID, "turns"]),
            method: "POST",
            token: configuration.token,
            timeout: Self.streamIdleTimeout
        )
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue("text/event-stream", forHTTPHeaderField: "Accept")
        let body = RunTurnBody(message: message, approvalMode: approvalMode)
        request.httpBody = try? JSONEncoder().encode(body)

        let immutableRequest = request
        let session = self.session
        return AsyncThrowingStream { continuation in
            let task = Task {
                do {
                    let (bytes, response) = try await session.bytes(for: immutableRequest)
                    let status = (response as? HTTPURLResponse)?.statusCode ?? 0
                    guard (200..<300).contains(status) else {
                        var errorBody = Data()
                        for try await byte in bytes {
                            errorBody.append(byte)
                            if errorBody.count >= 4096 { break }
                        }
                        throw Self.mapHTTPError(status: status, body: errorBody)
                    }
                    var currentEventName: String?
                    for try await line in bytes.lines {
                        if line.hasPrefix(":") {
                            // 服务端每 15s 发送 `: ping` 保活注释行，忽略即可。
                            continue
                        }
                        if line.hasPrefix("event:") {
                            currentEventName = line.dropFirst(6).trimmingCharacters(in: .whitespaces)
                            continue
                        }
                        if line.hasPrefix("data:") {
                            let payload = line.dropFirst(5).trimmingCharacters(in: .whitespaces)
                            let eventName = currentEventName
                            currentEventName = nil
                            if let event = Self.parseSSEFrame(eventName: eventName, dataLine: payload) {
                                continuation.yield(event)
                            }
                        }
                    }
                    continuation.finish()
                } catch is CancellationError {
                    continuation.finish(throwing: CancellationError())
                } catch let urlError as URLError where urlError.code == .cancelled {
                    continuation.finish(throwing: CancellationError())
                } catch let urlError as URLError {
                    continuation.finish(throwing: AgentServiceError.unreachable(urlError.localizedDescription))
                } catch {
                    continuation.finish(throwing: error)
                }
            }
            continuation.onTermination = { _ in task.cancel() }
        }
    }

    func submitApproval(
        sessionID: String,
        approvalID: String,
        approved: Bool,
        configuration: AgentConfiguration
    ) async throws {
        var request = makeJSONRequest(
            url: Self.endpointURL(
                baseURL: configuration.baseURL,
                pathSegments: ["sessions", sessionID, "approvals", approvalID]
            ),
            method: "POST",
            token: configuration.token,
            timeout: Self.requestTimeout
        )
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.httpBody = try? JSONEncoder().encode(ApprovalSubmitBody(approved: approved))
        _ = try await performDataRequest(request)
    }

    func cancelTurn(sessionID: String, configuration: AgentConfiguration) async throws {
        let request = makeJSONRequest(
            url: Self.endpointURL(baseURL: configuration.baseURL, pathSegments: ["sessions", sessionID, "cancel"]),
            method: "POST",
            token: configuration.token,
            timeout: Self.requestTimeout
        )
        _ = try await performDataRequest(request)
    }

    func compactSession(sessionID: String, configuration: AgentConfiguration) async throws -> AgentCompactResult {
        let request = makeJSONRequest(
            url: Self.endpointURL(baseURL: configuration.baseURL, pathSegments: ["sessions", sessionID, "compact"]),
            method: "POST",
            token: configuration.token,
            timeout: Self.compactTimeout
        )
        let data = try await performDataRequest(request)
        guard let payload = try? JSONDecoder().decode(CompactSessionPayload.self, from: data) else {
            throw AgentServiceError.invalidResponse
        }
        return AgentCompactResult(
            sessionID: payload.sessionID,
            status: payload.status,
            tokensBefore: payload.tokensBefore,
            tokensAfter: payload.tokensAfter,
            reason: payload.reason,
            notShorter: payload.notShorter,
            warnings: payload.warnings,
            prefixHash: payload.prefixHash,
            context: payload.context?.domainValue
        )
    }

    // MARK: - URL 与请求构造

    /// 构造 `/v1/<segments>` 地址；用户填写的地址本身已以 `/v1` 结尾时不重复拼接。
    static func endpointURL(baseURL: URL, pathSegments: [String]) -> URL {
        let trimmedPath = baseURL.path().trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        var url = baseURL
        if trimmedPath != "v1" && !trimmedPath.hasSuffix("/v1") {
            url = url.appending(path: "v1")
        }
        for segment in pathSegments {
            url = url.appending(path: segment)
        }
        return url
    }

    private func makeJSONRequest(url: URL, method: String, token: String, timeout: TimeInterval) -> URLRequest {
        var request = URLRequest(url: url)
        request.httpMethod = method
        request.timeoutInterval = timeout
        request.cachePolicy = .reloadIgnoringLocalCacheData
        request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        return request
    }

    private func performDataRequest(_ request: URLRequest) async throws -> Data {
        let result: (Data, URLResponse)
        do {
            result = try await session.data(for: request)
        } catch let error as URLError where error.code == .cancelled {
            throw CancellationError()
        } catch let error as URLError {
            throw AgentServiceError.unreachable(error.localizedDescription)
        }
        let (data, response) = result
        let status = (response as? HTTPURLResponse)?.statusCode ?? 0
        guard (200..<300).contains(status) else {
            throw Self.mapHTTPError(status: status, body: data)
        }
        return data
    }

    // MARK: - 错误与 SSE 解析

    /// 按 HTTP 状态码与 OIMate 统一错误结构 `{"error":{"code":...,"message":...}}` 映射错误。
    static func mapHTTPError(status: Int, body: Data) -> AgentServiceError {
        let envelope = try? JSONDecoder().decode(ErrorEnvelope.self, from: body)
        let code = envelope?.error.code
        let message = envelope?.error.message

        if status == 401 || code == "unauthorized" {
            return .unauthorized
        }
        switch code {
        case "session_not_found":
            return .sessionNotFound
        case "approval_not_found":
            return .approvalNotFound
        case "session_busy":
            return .sessionBusy
        case "session_locked":
            return .sessionLocked
        case "approval_already_resolved":
            return .approvalAlreadyResolved
        case "session_corrupted":
            return .sessionCorrupted
        case "validation_error":
            return .validationError(message ?? String(localized: "请求参数无效"))
        default:
            if let message, !message.isEmpty {
                return .httpStatus(status, message)
            }
            let fallback = String(decoding: body, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
            return .httpStatus(status, fallback.isEmpty ? nil : String(fallback.prefix(200)))
        }
    }

    /// 解析单条 SSE 事件帧（`event:` + `data:`）。未知或格式损坏的帧忽略，保证向前兼容。
    static func parseSSEFrame(eventName: String?, dataLine: String) -> AgentStreamEvent? {
        guard let eventName, let data = dataLine.data(using: .utf8) else { return nil }
        let decoder = JSONDecoder()

        switch eventName {
        case "turn_start":
            guard let payload = try? decoder.decode(TurnStartEventPayload.self, from: data) else { return nil }
            return .turnStart(
                sessionID: payload.sessionID,
                turnID: payload.turnID,
                mode: payload.mode,
                approvalMode: payload.approvalMode
            )
        case "reasoning_delta":
            guard let payload = try? decoder.decode(TextDeltaEventPayload.self, from: data),
                  !payload.text.isEmpty else { return nil }
            return .reasoningDelta(payload.text)
        case "text_delta":
            guard let payload = try? decoder.decode(TextDeltaEventPayload.self, from: data),
                  !payload.text.isEmpty else { return nil }
            return .textDelta(payload.text)
        case "tool_start":
            guard let payload = try? decoder.decode(ToolStartEventPayload.self, from: data) else { return nil }
            let formatted = Self.formatArguments(payload.arguments ?? [:])
            return .toolStart(
                callID: payload.callID,
                toolName: payload.toolName,
                argumentsSummary: formatted.summary,
                argumentsJSON: formatted.prettyJSON
            )
        case "approval_required":
            guard let payload = try? decoder.decode(ApprovalRequiredEventPayload.self, from: data) else { return nil }
            let formatted = Self.formatArguments(payload.arguments ?? [:])
            return .approvalRequired(
                AgentApprovalRequest(
                    approvalID: payload.approvalID,
                    callID: payload.callID,
                    toolName: payload.toolName,
                    reason: payload.reason,
                    reviewerReason: payload.reviewerReason,
                    argumentsSummary: formatted.summary,
                    argumentsJSON: formatted.prettyJSON,
                    timeoutSeconds: payload.timeoutS
                )
            )
        case "tool_approval":
            guard let payload = try? decoder.decode(ToolApprovalEventPayload.self, from: data) else { return nil }
            return .toolApproval(
                AgentToolApprovalEvent(
                    callID: payload.callID,
                    toolName: payload.toolName,
                    decision: payload.decision,
                    reason: payload.reason,
                    scope: payload.scope
                )
            )
        case "tool_finish":
            guard let payload = try? decoder.decode(ToolFinishEventPayload.self, from: data) else { return nil }
            return .toolFinish(
                AgentToolFinishEvent(
                    callID: payload.callID,
                    toolName: payload.toolName,
                    status: payload.status,
                    isError: payload.isError,
                    durationMs: payload.durationMs,
                    preview: payload.preview,
                    artifactPath: payload.artifactPath,
                    subagentSessionID: payload.subagentSessionID,
                    subagentLabel: payload.subagentLabel,
                    subagentSteps: payload.subagentSteps
                )
            )
        case "compaction":
            guard let payload = try? decoder.decode(CompactionEventPayload.self, from: data) else { return nil }
            return .compaction(
                AgentCompactionEvent(
                    status: payload.status,
                    tokensBefore: payload.tokensBefore,
                    tokensAfter: payload.tokensAfter,
                    reason: payload.reason
                )
            )
        case "turn_done":
            guard let payload = try? decoder.decode(TurnDoneEventPayload.self, from: data) else { return nil }
            return .turnDone(
                steps: payload.steps,
                stopReason: payload.stopReason,
                usage: payload.usage.domainValue,
                context: payload.context?.domainValue
            )
        case "turn_cancelled":
            guard let payload = try? decoder.decode(TurnCancelledEventPayload.self, from: data) else { return nil }
            return .turnCancelled(sessionID: payload.sessionID, turnID: payload.turnID)
        case "error":
            guard let payload = try? decoder.decode(StreamErrorEventPayload.self, from: data) else { return nil }
            return .error(code: payload.code, message: payload.message)
        default:
            return nil
        }
    }

    /// 把工具调用的 JSON 参数对象提取为「单行关键摘要」与「缩进 JSON」两份可读文本。
    private static func formatArguments(_ arguments: [String: JSONValue]) -> (summary: String, prettyJSON: String) {
        guard !arguments.isEmpty else { return ("", "{}") }

        let priorityKeys = ["command", "cmd", "path", "file_path", "target_file", "pattern", "query", "url", "task", "prompt", "name", "action"]
        var summary = ""
        for key in priorityKeys {
            if let value = arguments[key] {
                let text = value.inlineDescription
                if !text.isEmpty {
                    summary = text
                    break
                }
            }
        }
        if summary.isEmpty, let firstKey = arguments.keys.sorted().first, let value = arguments[firstKey] {
            let text = value.inlineDescription
            summary = text.isEmpty ? firstKey : "\(firstKey): \(text)"
        }
        let singleLine = summary
            .replacingOccurrences(of: "\r\n", with: " ")
            .replacingOccurrences(of: "\n", with: " ")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        let clippedSummary = singleLine.count > 120 ? String(singleLine.prefix(120)) + "…" : singleLine

        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        let prettyJSON = (try? encoder.encode(arguments))
            .flatMap { String(data: $0, encoding: .utf8) } ?? "{}"
        return (clippedSummary, prettyJSON)
    }
}

// MARK: - 请求体与响应载荷

private struct CreateSessionBody: Encodable {
    let mode: String
    let channel: String
    let approvalMode: String?

    private enum CodingKeys: String, CodingKey {
        case mode
        case channel
        case approvalMode = "approval_mode"
    }
}

private struct RunTurnBody: Encodable {
    let message: String
    let approvalMode: String?

    private enum CodingKeys: String, CodingKey {
        case message
        case approvalMode = "approval_mode"
    }
}

private struct ApprovalSubmitBody: Encodable {
    let approved: Bool
}

private struct ErrorEnvelope: Decodable {
    struct Detail: Decodable {
        let code: String
        let message: String
    }

    let error: Detail
}

private struct HealthPayload: Decodable {
    let status: String
    let model: String
    let workspace: String
    let approvalMode: String
    let toolsCount: Int
    let contextWindow: Int?
    let compactThreshold: Double?

    private enum CodingKeys: String, CodingKey {
        case status
        case model
        case workspace
        case approvalMode = "approval_mode"
        case toolsCount = "tools_count"
        case contextWindow = "context_window"
        case compactThreshold = "compact_threshold"
    }
}

private struct ContextStatusPayload: Decodable {
    let tokens: Int
    let window: Int
    let compactThreshold: Double
    let usageRatio: Double

    private enum CodingKeys: String, CodingKey {
        case tokens
        case window
        case compactThreshold = "compact_threshold"
        case usageRatio = "usage_ratio"
    }

    var domainValue: AgentContextStatus {
        AgentContextStatus(
            tokens: tokens,
            window: window,
            compactThreshold: compactThreshold,
            usageRatio: usageRatio
        )
    }
}

private struct UsagePayload: Decodable {
    let uncachedInputTokens: Int
    let cacheReadTokens: Int
    let cacheWriteTokens: Int
    let outputTokens: Int
    let promptTokens: Int
    let cacheHitRate: Double

    private enum CodingKeys: String, CodingKey {
        case uncachedInputTokens = "uncached_input_tokens"
        case cacheReadTokens = "cache_read_tokens"
        case cacheWriteTokens = "cache_write_tokens"
        case outputTokens = "output_tokens"
        case promptTokens = "prompt_tokens"
        case cacheHitRate = "cache_hit_rate"
    }

    var domainValue: AgentTokenUsage {
        AgentTokenUsage(
            uncachedInputTokens: uncachedInputTokens,
            cacheReadTokens: cacheReadTokens,
            cacheWriteTokens: cacheWriteTokens,
            outputTokens: outputTokens,
            promptTokens: promptTokens,
            cacheHitRate: cacheHitRate
        )
    }
}

private struct SessionListPayload: Decodable {
    let sessions: [SessionSummaryPayload]
}

private struct SessionSummaryPayload: Decodable {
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

    private enum CodingKeys: String, CodingKey {
        case sessionID = "session_id"
        case mode
        case channel
        case sessionKind = "session_kind"
        case workspace
        case model
        case createdAt = "created_at"
        case updatedAt = "updated_at"
        case eventCount = "event_count"
        case preview
    }
}

private struct SessionCreatedPayload: Decodable {
    let sessionID: String
    let mode: String
    let channel: String?
    let workspace: String
    let model: String
    let createdAt: String
    let prefixHash: String
    let approvalMode: String
    let toolNames: [String]

    private enum CodingKeys: String, CodingKey {
        case sessionID = "session_id"
        case mode
        case channel
        case workspace
        case model
        case createdAt = "created_at"
        case prefixHash = "prefix_hash"
        case approvalMode = "approval_mode"
        case toolNames = "tool_names"
    }
}

private struct SessionDetailPayload: Decodable {
    struct TurnItem: Decodable {
        struct ToolSummary: Decodable {
            let callID: String
            let toolName: String
            let status: String
            let isError: Bool
            let durationMs: Int

            private enum CodingKeys: String, CodingKey {
                case callID = "call_id"
                case toolName = "tool_name"
                case status
                case isError = "is_error"
                case durationMs = "duration_ms"
            }
        }

        let sequence: Int
        let createdAt: String
        let userMessage: String
        let assistantMessage: String
        let tools: [ToolSummary]

        private enum CodingKeys: String, CodingKey {
            case sequence
            case createdAt = "created_at"
            case userMessage = "user_message"
            case assistantMessage = "assistant_message"
            case tools
        }
    }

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
    let usage: UsagePayload
    let context: ContextStatusPayload?
    let turns: [TurnItem]

    private enum CodingKeys: String, CodingKey {
        case sessionID = "session_id"
        case mode
        case channel
        case sessionKind = "session_kind"
        case workspace
        case model
        case createdAt = "created_at"
        case updatedAt = "updated_at"
        case prefixHash = "prefix_hash"
        case approvalMode = "approval_mode"
        case toolNames = "tool_names"
        case usage
        case context
        case turns
    }
}

private struct CompactSessionPayload: Decodable {
    let sessionID: String
    let status: String
    let tokensBefore: Int
    let tokensAfter: Int
    let reason: String
    let notShorter: Bool
    let warnings: [String]
    let prefixHash: String
    let context: ContextStatusPayload?

    private enum CodingKeys: String, CodingKey {
        case sessionID = "session_id"
        case status
        case tokensBefore = "tokens_before"
        case tokensAfter = "tokens_after"
        case reason
        case notShorter = "not_shorter"
        case warnings
        case prefixHash = "prefix_hash"
        case context
    }
}

private struct TurnStartEventPayload: Decodable {
    let sessionID: String
    let turnID: String
    let mode: String
    let approvalMode: String

    private enum CodingKeys: String, CodingKey {
        case sessionID = "session_id"
        case turnID = "turn_id"
        case mode
        case approvalMode = "approval_mode"
    }
}

private struct TextDeltaEventPayload: Decodable {
    let text: String
}

private struct ToolStartEventPayload: Decodable {
    let callID: String
    let toolName: String
    let arguments: [String: JSONValue]?

    private enum CodingKeys: String, CodingKey {
        case callID = "call_id"
        case toolName = "tool_name"
        case arguments
    }
}

private struct ApprovalRequiredEventPayload: Decodable {
    let approvalID: String
    let callID: String
    let toolName: String
    let reason: String
    let reviewerReason: String?
    let arguments: [String: JSONValue]?
    let timeoutS: Int

    private enum CodingKeys: String, CodingKey {
        case approvalID = "approval_id"
        case callID = "call_id"
        case toolName = "tool_name"
        case reason
        case reviewerReason = "reviewer_reason"
        case arguments
        case timeoutS = "timeout_s"
    }
}

private struct ToolApprovalEventPayload: Decodable {
    let callID: String
    let toolName: String
    let decision: String
    let reason: String
    let scope: String

    private enum CodingKeys: String, CodingKey {
        case callID = "call_id"
        case toolName = "tool_name"
        case decision
        case reason
        case scope
    }
}

private struct ToolFinishEventPayload: Decodable {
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

    private enum CodingKeys: String, CodingKey {
        case callID = "call_id"
        case toolName = "tool_name"
        case status
        case isError = "is_error"
        case durationMs = "duration_ms"
        case preview
        case artifactPath = "artifact_path"
        case subagentSessionID = "subagent_session_id"
        case subagentLabel = "subagent_label"
        case subagentSteps = "subagent_steps"
    }
}

private struct CompactionEventPayload: Decodable {
    let status: String
    let tokensBefore: Int
    let tokensAfter: Int
    let reason: String

    private enum CodingKeys: String, CodingKey {
        case status
        case tokensBefore = "tokens_before"
        case tokensAfter = "tokens_after"
        case reason
    }
}

private struct TurnDoneEventPayload: Decodable {
    let steps: Int
    let stopReason: String
    let usage: UsagePayload
    let context: ContextStatusPayload?

    private enum CodingKeys: String, CodingKey {
        case steps
        case stopReason = "stop_reason"
        case usage
        case context
    }
}

private struct TurnCancelledEventPayload: Decodable {
    let sessionID: String
    let turnID: String

    private enum CodingKeys: String, CodingKey {
        case sessionID = "session_id"
        case turnID = "turn_id"
    }
}

private struct StreamErrorEventPayload: Decodable {
    let code: String
    let message: String
}

/// 严格并发模式下可安全编解码的任意 JSON 值，用于工具调用 `arguments` 字段。
private enum JSONValue: Codable, Sendable {
    case string(String)
    case integer(Int)
    case number(Double)
    case bool(Bool)
    case array([JSONValue])
    case object([String: JSONValue])
    case null

    init(from decoder: Decoder) throws {
        let container = try decoder.singleValueContainer()
        if container.decodeNil() {
            self = .null
        } else if let bool = try? container.decode(Bool.self) {
            self = .bool(bool)
        } else if let int = try? container.decode(Int.self) {
            self = .integer(int)
        } else if let double = try? container.decode(Double.self) {
            self = .number(double)
        } else if let string = try? container.decode(String.self) {
            self = .string(string)
        } else if let array = try? container.decode([JSONValue].self) {
            self = .array(array)
        } else if let object = try? container.decode([String: JSONValue].self) {
            self = .object(object)
        } else {
            self = .null
        }
    }

    func encode(to encoder: Encoder) throws {
        var container = encoder.singleValueContainer()
        switch self {
        case .string(let value): try container.encode(value)
        case .integer(let value): try container.encode(value)
        case .number(let value): try container.encode(value)
        case .bool(let value): try container.encode(value)
        case .array(let value): try container.encode(value)
        case .object(let value): try container.encode(value)
        case .null: try container.encodeNil()
        }
    }

    var inlineDescription: String {
        switch self {
        case .string(let value): value
        case .integer(let value): String(value)
        case .number(let value): String(value)
        case .bool(let value): value ? "true" : "false"
        case .array(let items):
            "[" + items.prefix(3).map(\.inlineDescription).joined(separator: ", ") + (items.count > 3 ? ", …]" : "]")
        case .object(let dict):
            "{" + dict.keys.sorted().prefix(3).joined(separator: ", ") + (dict.count > 3 ? ", …}" : "}")
        case .null: ""
        }
    }
}
