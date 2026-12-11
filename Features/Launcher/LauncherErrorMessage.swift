import Foundation

/// 启动器中的错误提示：失败横幅、Quick AI 回答区与后台打开失败的系统通知各自使用的文案。
enum LauncherErrorMessage {
    static func message(for error: Error) -> String {
        switch error {
        case let applicationError as ApplicationError:
            message(for: applicationError)
        default:
            String(localized: "操作未能完成，请重试。")
        }
    }

    private static func message(for applicationError: ApplicationError) -> String {
        switch applicationError {
        case .discoveryFailed(let reason):
            String(localized: "无法加载应用列表：\(reason)")
        case .launchFailed(let applicationName, let reason):
            String(localized: "无法启动 \(applicationName)：\(reason)")
        case .fileSearchFailed(let reason):
            String(localized: "无法搜索文件：\(reason)")
        case .fileOpenFailed(let fileName, let reason):
            String(localized: "无法打开 \(fileName)：\(reason)")
        case .urlOpenFailed(let reason):
            String(localized: "无法打开链接：\(reason)")
        case .aiNotConfigured:
            String(localized: "请先在「设置… → Quick AI」中填写接口地址与模型。")
        case .aiRequestFailed(let reason):
            String(localized: "回答失败：\(reason)")
        case .agentNotConfigured:
            String(localized: "请先在「设置… → Quick AI」中填写 OIMate 服务地址与 API Token。")
        case .agentUnauthorized:
            String(localized: "OIMate API Token 无效或没有权限，请检查「设置… → Quick AI」。")
        case .agentSessionNotFound:
            String(localized: "云端会话不存在或已被清理，请按 ⌘N 开启新对话。")
        case .agentSessionBusy(let reason):
            reason
        case .agentApprovalExpired(let reason):
            reason
        case .agentRequestFailed(let reason):
            String(localized: "Agent 请求失败：\(reason)")
        case .updateCheckFailed(let reason):
            String(localized: "检查更新失败：\(reason)")
        }
    }

    /// 后台打开失败的系统通知：标题说明哪一项没能打开，正文为原因。
    static func notification(for error: Error) -> (title: String, body: String) {
        switch error as? ApplicationError {
        case .launchFailed(let applicationName, let reason)?:
            (String(localized: "无法启动 \(applicationName)"), reason)
        case .fileOpenFailed(let fileName, let reason)?:
            (String(localized: "无法打开 \(fileName)"), reason)
        case .urlOpenFailed(let reason)?:
            (String(localized: "无法打开链接"), reason)
        default:
            (String(localized: "操作未能完成"), String(localized: "请重试。"))
        }
    }
}
