import Foundation

/// 设置面板的 OIMate「测试连接」用例：使用当前输入框中的服务地址与 Token 校验 `GET /v1/health`。
@MainActor
struct CheckAgentHealth {
    private let service: any AgentServicing

    init(service: any AgentServicing) {
        self.service = service
    }

    func execute(baseURLString: String, token: String?) async throws -> AgentHealth {
        guard let configuration = AgentConfiguration(baseURLString: baseURLString, token: token) else {
            throw ApplicationError.agentNotConfigured
        }
        do {
            return try await service.checkHealth(configuration: configuration)
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            throw AgentErrorMapper.map(error)
        }
    }
}

/// 启动器 Agent 模式的核心用例集合：按当前设置与钥匙串读取配置，统一完成会话管理、流式对话、
/// 人工审批、主动取消与上下文压缩，并将底层通信错误映射为稳定的 `ApplicationError`。
@MainActor
struct ManageAgentSession {
    static let oiChannel = "oi"

    private let service: any AgentServicing
    private let settingsStore: any AppSettingsStoring
    private let keyStore: any APIKeyStoring

    init(
        service: any AgentServicing,
        settingsStore: any AppSettingsStoring,
        keyStore: any APIKeyStoring
    ) {
        self.service = service
        self.settingsStore = settingsStore
        self.keyStore = keyStore
    }

    /// 当前设置的服务地址对应的归一化键，用于判断持久化的 `session_id` 是否仍属于当前服务。
    func currentBaseURLKey() -> String? {
        AgentConfiguration.normalizedBaseURLKey(from: settingsStore.load().agentBaseURL)
    }

    /// 列出近期 `oi` 渠道的云端会话摘要。
    func listSessions(limit: Int = 20) async throws -> [AgentSessionSummary] {
        let configuration = try loadConfiguration()
        do {
            return try await service.listSessions(
                limit: limit,
                channel: Self.oiChannel,
                configuration: configuration
            )
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            throw AgentErrorMapper.map(error)
        }
    }

    /// 创建新的 `agent` 模式云端会话（渠道固定为 `oi`）。
    func createSession() async throws -> AgentSessionCreated {
        let configuration = try loadConfiguration()
        do {
            return try await service.createSession(
                mode: "agent",
                channel: Self.oiChannel,
                approvalMode: configuration.approvalPreference.apiValue,
                configuration: configuration
            )
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            throw AgentErrorMapper.map(error)
        }
    }

    /// 无锁只读拉取指定会话的元信息与历史轮次。
    func getSession(sessionID: String) async throws -> AgentSessionDetail {
        let configuration = try loadConfiguration()
        do {
            return try await service.getSession(sessionID: sessionID, configuration: configuration)
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            throw AgentErrorMapper.map(error)
        }
    }

    /// 向指定会话发送一轮消息，按到达顺序逐条回调 SSE 事件。
    func streamTurn(
        sessionID: String,
        message: String,
        onEvent: (AgentStreamEvent) -> Void
    ) async throws {
        let configuration = try loadConfiguration()
        do {
            for try await event in service.streamTurn(
                sessionID: sessionID,
                message: message,
                approvalMode: configuration.approvalPreference.apiValue,
                configuration: configuration
            ) {
                onEvent(event)
            }
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            throw AgentErrorMapper.map(error)
        }
    }

    /// 提交挂起工具调用的人工审批结果。
    func submitApproval(sessionID: String, approvalID: String, approved: Bool) async throws {
        let configuration = try loadConfiguration()
        do {
            try await service.submitApproval(
                sessionID: sessionID,
                approvalID: approvalID,
                approved: approved,
                configuration: configuration
            )
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            throw AgentErrorMapper.map(error)
        }
    }

    /// 主动取消指定会话当前运行中的轮次（尽力通知云端立即释放会话锁）。
    func cancelTurn(sessionID: String) async {
        guard let configuration = try? loadConfiguration() else { return }
        try? await service.cancelTurn(sessionID: sessionID, configuration: configuration)
    }

    /// 手动触发指定会话的上下文压缩。
    func compactSession(sessionID: String) async throws -> AgentCompactResult {
        let configuration = try loadConfiguration()
        do {
            return try await service.compactSession(sessionID: sessionID, configuration: configuration)
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            throw AgentErrorMapper.map(error)
        }
    }

    private func loadConfiguration() throws -> AgentConfiguration {
        let settings = settingsStore.load()
        guard let configuration = AgentConfiguration(
            baseURLString: settings.agentBaseURL,
            token: keyStore.load(),
            approvalPreference: settings.agentApprovalPreference
        ) else {
            throw ApplicationError.agentNotConfigured
        }
        return configuration
    }
}

private enum AgentErrorMapper {
    static func map(_ error: Error) -> ApplicationError {
        if let applicationError = error as? ApplicationError {
            return applicationError
        }
        if let serviceError = error as? AgentServiceError {
            switch serviceError {
            case .unauthorized:
                return .agentUnauthorized
            case .sessionNotFound:
                return .agentSessionNotFound
            case .sessionBusy, .sessionLocked:
                return .agentSessionBusy(reason: serviceError.localizedDescription)
            case .approvalNotFound, .approvalAlreadyResolved:
                return .agentApprovalExpired(reason: serviceError.localizedDescription)
            default:
                return .agentRequestFailed(reason: serviceError.localizedDescription)
            }
        }
        return .agentRequestFailed(
            reason: (error as? LocalizedError)?.errorDescription ?? error.localizedDescription
        )
    }
}
