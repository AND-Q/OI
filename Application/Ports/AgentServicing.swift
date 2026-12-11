import Foundation

/// 连接云端 OIMate 服务所需的接口配置。所有 `/v1/*` 端点均强制校验 Bearer Token。
struct AgentConfiguration: Sendable, Equatable {
    let baseURL: URL
    let token: String
    let approvalPreference: AgentApprovalPreference

    /// 服务地址须为有效的 http(s) 地址且 Token 非空，否则视为未配置。
    init?(
        baseURLString: String,
        token: String?,
        approvalPreference: AgentApprovalPreference = .serverDefault
    ) {
        guard let url = AIEndpointConfiguration.baseURL(from: baseURLString) else { return nil }
        let trimmedToken = token?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        guard !trimmedToken.isEmpty else { return nil }
        self.baseURL = url
        self.token = trimmedToken
        self.approvalPreference = approvalPreference
    }

    /// 归一化后的服务地址键，用于把持久化的 `session_id` 与当前服务地址绑定，改地址时旧会话自动失效。
    static func normalizedBaseURLKey(from baseURLString: String) -> String? {
        guard let url = AIEndpointConfiguration.baseURL(from: baseURLString) else { return nil }
        var value = url.absoluteString
        while value.hasSuffix("/") {
            value.removeLast()
        }
        return value.lowercased()
    }
}

/// OIMate 远端服务通信失败的原因（对齐服务端统一 `ErrorResponse` 错误码）。
enum AgentServiceError: Error, LocalizedError, Equatable, Sendable {
    case unreachable(String)
    case unauthorized
    case sessionNotFound
    case approvalNotFound
    case sessionBusy
    case sessionLocked
    case approvalAlreadyResolved
    case sessionCorrupted
    case validationError(String)
    case httpStatus(Int, String?)
    case server(code: String, message: String)
    case invalidResponse

    var errorDescription: String? {
        switch self {
        case .unreachable(let reason):
            String(localized: "无法连接到 OIMate 服务：\(reason)")
        case .unauthorized:
            String(localized: "API Token 无效或没有权限（401）")
        case .sessionNotFound:
            String(localized: "云端会话不存在或已被清理")
        case .approvalNotFound:
            String(localized: "该审批请求已超时或不存在")
        case .sessionBusy:
            String(localized: "当前云端会话正在执行中，请稍后再试")
        case .sessionLocked:
            String(localized: "当前云端会话正被其他终端占用")
        case .approvalAlreadyResolved:
            String(localized: "该审批请求已被处理")
        case .sessionCorrupted:
            String(localized: "云端会话数据已损坏，请开启新对话")
        case .validationError(let message):
            message
        case .httpStatus(let status, let message?):
            String(localized: "服务返回 \(status)：\(message)")
        case .httpStatus(let status, nil):
            String(localized: "服务返回 \(status)")
        case .server(_, let message):
            message
        case .invalidResponse:
            String(localized: "无法识别 OIMate 返回的数据")
        }
    }
}

/// 云端个人 Agent（OIMate）服务端口。
protocol AgentServicing: Sendable {
    func checkHealth(configuration: AgentConfiguration) async throws -> AgentHealth
    func listSessions(limit: Int, channel: String?, configuration: AgentConfiguration) async throws -> [AgentSessionSummary]
    func createSession(
        mode: String,
        channel: String,
        approvalMode: String?,
        configuration: AgentConfiguration
    ) async throws -> AgentSessionCreated
    func getSession(sessionID: String, configuration: AgentConfiguration) async throws -> AgentSessionDetail
    func streamTurn(
        sessionID: String,
        message: String,
        approvalMode: String?,
        configuration: AgentConfiguration
    ) -> AsyncThrowingStream<AgentStreamEvent, Error>
    func submitApproval(
        sessionID: String,
        approvalID: String,
        approved: Bool,
        configuration: AgentConfiguration
    ) async throws
    func cancelTurn(sessionID: String, configuration: AgentConfiguration) async throws
    func compactSession(sessionID: String, configuration: AgentConfiguration) async throws -> AgentCompactResult
}
