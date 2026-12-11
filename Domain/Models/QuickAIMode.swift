import Foundation

/// Quick AI 的两种工作模式：直连大模型极速问答（Chat）与云端 OIMate 个人代理（Agent）。
enum QuickAIMode: String, CaseIterable, Identifiable, Sendable, Equatable {
    case chat
    case agent

    var id: String { rawValue }

    var displayName: String {
        switch self {
        case .chat: "Chat"
        case .agent: "Agent"
        }
    }
}

/// OIMate Agent 工具调用的审批策略；`rawValue` 用于持久化。
enum AgentApprovalPreference: String, CaseIterable, Identifiable, Sendable, Equatable {
    case serverDefault
    case auto
    case manual

    var id: String { rawValue }

    /// 传给 OIMate API 的 `approval_mode` 字段值；`nil` 表示沿用服务端默认配置。
    var apiValue: String? {
        switch self {
        case .serverDefault: nil
        case .auto: "auto"
        case .manual: "manual"
        }
    }

    var displayName: String {
        switch self {
        case .serverDefault: String(localized: "跟随服务端")
        case .auto: String(localized: "自动审批")
        case .manual: String(localized: "手动确认")
        }
    }
}
