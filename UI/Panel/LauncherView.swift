import SwiftUI

@MainActor
struct LauncherView: View {
    @ObservedObject var viewModel: LauncherViewModel
    @ObservedObject var animation: PanelAnimationCoordinator
    let iconProvider: any IconProviding
    let onOpen: (SearchResult) -> Void
    let onAction: (ResultMenuAction, SearchResult) -> Void
    let onDismiss: () -> Void
    /// 复制 Quick AI 回答中的代码块。
    let onCopy: (String) -> Void

    @State private var isAgentHistoryPresented = false
    @State private var isAgentSessionInfoPresented = false

    var body: some View {
        VStack(spacing: 0) {
            Group {
                // 提问之后输入框移到对话下方，顶部的输入行变为标题栏。
                if let session = viewModel.quickAISession {
                    quickAIHeader(session: session)
                } else {
                    searchBar
                }
            }
            .frame(height: topRowHeight)
            // Quick AI 模式下按住输入框以外的空白处（提问之后为整个标题栏）拖动面板；检索模式下面板不可拖动。
            .contentShape(Rectangle())
            .gesture(WindowDragGesture(), including: viewModel.isQuickAIModeActive ? .all : .subviews)

            if viewModel.isExpanded {
                divider
                Group {
                    if let session = viewModel.quickAISession {
                        QuickAIAnswerView(
                            session: session,
                            returnAction: viewModel.quickAIReturnAction ?? QuickAISession.ReturnAction.none,
                            scrollRequest: viewModel.quickAIScrollRequest,
                            restoreRequest: viewModel.quickAIRestoreRequest,
                            onCopyCode: onCopy,
                            onApprove: { viewModel.submitPendingAgentApproval(approved: true) },
                            onDeny: { viewModel.submitPendingAgentApproval(approved: false) }
                        ) {
                            // 与顶部的输入框共用问题草稿；回车等按键同样由面板统一处理。
                            LauncherSearchInput(
                                query: $viewModel.query,
                                style: .followUp,
                                isQuickAIMode: true,
                                quickAIMode: viewModel.quickAIMode,
                                hasResumableAgentSession: false,
                                focusRequest: viewModel.focusRequest,
                                onSubmit: {}
                            )
                        }
                    } else {
                        results
                    }
                }
                .frame(height: max(0, animation.currentHeight - topRowHeight - 1), alignment: .top)
            }
        }
        .frame(width: LauncherLayout.width, height: animation.currentHeight)
        .overlay(alignment: .bottomTrailing) {
            if viewModel.isActionSheetVisible,
               let selectedResult = viewModel.selectedResult {
                let actions = viewModel.currentAvailableActions
                if !actions.isEmpty {
                    ZStack(alignment: .bottomTrailing) {
                        Color.clear
                            .contentShape(Rectangle())
                            .onTapGesture {
                                viewModel.dismissActionSheet()
                            }

                        LauncherActionSheetView(
                            result: selectedResult,
                            actions: actions,
                            selectedIndex: viewModel.selectedActionIndex,
                            iconProvider: iconProvider,
                            onSelect: { action in
                                onAction(action, selectedResult)
                            }
                        )
                        .padding(.trailing, LauncherLayout.actionSheetTrailingInset)
                        .padding(.bottom, LauncherLayout.actionSheetBottomInset)
                        .transition(
                            .asymmetric(
                                insertion: .scale(scale: 0.94, anchor: .bottomTrailing)
                                    .combined(with: .opacity),
                                removal: .scale(scale: 0.94, anchor: .bottomTrailing)
                                    .combined(with: .opacity)
                            )
                        )
                    }
                    .frame(width: LauncherLayout.width, height: animation.currentHeight)
                }
            }
        }
        .animation(.spring(response: 0.22, dampingFraction: 0.82), value: viewModel.isActionSheetVisible)
        .onChange(of: viewModel.query.isEmpty) { _, isEmpty in
            if !isEmpty && isAgentHistoryPresented {
                isAgentHistoryPresented = false
            }
        }
        .onChange(of: viewModel.quickAIMode) { _, mode in
            if mode != .agent {
                isAgentSessionInfoPresented = false
                isAgentHistoryPresented = false
            }
        }
        .onChange(of: viewModel.quickAISession == nil) { _, isNil in
            if isNil {
                isAgentSessionInfoPresented = false
            }
        }
        .onAppear { viewModel.requestFocus() }
        .onExitCommand {
            if viewModel.isActionSheetVisible {
                viewModel.dismissActionSheet()
            } else if viewModel.cancelActiveAgentTurnIfRunning() {
                return
            } else if viewModel.quickAISession != nil {
                onDismiss()
            } else if viewModel.isQuickAIModeActive {
                viewModel.returnToSearch()
            } else if !viewModel.query.isEmpty {
                viewModel.query = ""
            } else {
                onDismiss()
            }
        }
        .onMoveCommand { direction in
            if viewModel.isActionSheetVisible {
                switch direction {
                case .up: viewModel.moveActionSelection(by: -1)
                case .down: viewModel.moveActionSelection(by: 1)
                default: break
                }
            } else {
                switch direction {
                case .up: viewModel.moveSelection(by: -1)
                case .down: viewModel.moveSelection(by: 1)
                default: break
                }
            }
        }
    }

    private var searchBar: some View {
        HStack(spacing: 12) {
            LauncherSearchInput(
                query: $viewModel.query,
                isQuickAIMode: viewModel.isQuickAIModeActive,
                quickAIMode: viewModel.quickAIMode,
                hasResumableAgentSession: viewModel.hasResumableAgentSession,
                focusRequest: viewModel.focusRequest,
                onSubmit: {
                    guard let result = viewModel.selectedResult else { return }
                    onOpen(result)
                }
            )
            .frame(maxWidth: .infinity)
            .frame(height: 36)

            if viewModel.isQuickAIModeActive {
                if viewModel.isAgentModeSupported, viewModel.query.isEmpty {
                    HStack(spacing: 6) {
                        if viewModel.quickAIMode == .agent {
                            agentHistoryButton
                        }
                        QuickAIModeSwitch(
                            selection: viewModel.quickAIMode,
                            isOtherModeActive: viewModel.isOtherModeStreaming
                        ) { mode in
                            viewModel.switchQuickAIMode(to: mode)
                        }
                    }
                }
            } else if viewModel.isLoading {
                ProgressView()
                    .controlSize(.small)
            } else if let result = viewModel.selectedResult {
                if let symbolName = result.symbolName {
                    Image(systemName: symbolName)
                        .font(.system(size: 22))
                        .foregroundStyle(.secondary)
                        .frame(width: 28, height: 28)
                } else if let url = result.url {
                    Image(nsImage: iconProvider.icon(for: url))
                        .resizable()
                        .aspectRatio(contentMode: .fit)
                        .frame(width: 28, height: 28)
                }
            }
        }
        .padding(.horizontal, 20)
    }

    /// 顶部一行的高度：提问之后的标题栏比检索行矮，省下的高度归回答区，面板总高度不变。
    private var topRowHeight: CGFloat {
        viewModel.quickAISession == nil ? LauncherLayout.searchHeight : LauncherLayout.quickAIHeaderHeight
    }

    /// Quick AI 提问之后的标题栏：
    /// 左边 `‹` 返回搜索；中间为模式切换（Chat / Agent）与模型名；右边为 Agent 上下文/用量胶囊、历史会话菜单（Agent 模式）与「新对话（⌘N）」。
    private func quickAIHeader(session: QuickAISession) -> some View {
        let showsAgentActions = viewModel.isAgentModeSupported && viewModel.quickAIMode == .agent
        return ZStack {
            HStack(spacing: 8) {
                if viewModel.isAgentModeSupported {
                    QuickAIModeSwitch(
                        selection: viewModel.quickAIMode,
                        isOtherModeActive: viewModel.isOtherModeStreaming
                    ) { mode in
                        viewModel.switchQuickAIMode(to: mode)
                    }
                    if !session.modelName.isEmpty {
                        Text(verbatim: "· \(session.modelName)")
                            .font(.system(size: 13))
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                            .truncationMode(.middle)
                    }
                } else {
                    HStack(spacing: 6) {
                        Image(systemName: "sparkles")
                            .foregroundStyle(Color.accentColor)
                        Text(verbatim: "Quick AI")
                            .fontWeight(.semibold)
                            .layoutPriority(1)
                        if !session.modelName.isEmpty {
                            Text(verbatim: "· \(session.modelName)")
                                .foregroundStyle(.secondary)
                                .truncationMode(.middle)
                        }
                    }
                    .font(.system(size: 15))
                    .lineLimit(1)
                }
            }
            .padding(.horizontal, showsAgentActions ? 164 : 82)

            HStack(spacing: 4) {
                QuickAIHeaderButton(systemImage: "chevron.left", help: "返回搜索") {
                    viewModel.returnToSearch()
                }
                Spacer()
                if showsAgentActions {
                    agentSessionInfoButton(session: session)
                    agentHistoryButton
                }
                QuickAIHeaderButton(systemImage: "square.and.pencil", help: "新对话（⌘N）") {
                    viewModel.startNewQuickAIConversation()
                }
            }
        }
        .padding(.horizontal, 14)
    }

    private func agentSessionInfoButton(session: QuickAISession) -> some View {
        AgentSessionInfoTrigger(
            context: session.agentInfo?.contextStatus,
            usage: session.agentInfo?.displayUsage,
            isPresented: isAgentSessionInfoPresented
        ) {
            isAgentHistoryPresented = false
            isAgentSessionInfoPresented.toggle()
            if isAgentSessionInfoPresented {
                viewModel.refreshAgentSessionInfo()
            }
        }
        .popover(isPresented: $isAgentSessionInfoPresented, arrowEdge: .bottom) {
            AgentSessionInfoPopover(
                session: session,
                isRefreshing: viewModel.isRefreshingAgentSessionInfo,
                errorMessage: viewModel.agentSessionInfoError,
                canCompact: viewModel.canCompactAgentSession,
                onRefresh: {
                    viewModel.refreshAgentSessionInfo()
                },
                onCompact: {
                    isAgentSessionInfoPresented = false
                    viewModel.compactCurrentAgentSession()
                },
                onCopy: onCopy
            )
        }
    }

    private var agentHistoryButton: some View {
        QuickAIHeaderButton(systemImage: "clock.arrow.circlepath", help: "云端历史会话与操作") {
            isAgentSessionInfoPresented = false
            isAgentHistoryPresented.toggle()
            if isAgentHistoryPresented {
                viewModel.loadAgentHistorySessions()
            }
        }
        .popover(isPresented: $isAgentHistoryPresented, arrowEdge: .bottom) {
            AgentHistoryPopover(
                sessions: viewModel.agentHistorySessions,
                currentSessionID: viewModel.quickAISession?.remoteSessionID ?? viewModel.resumableAgentSessionID,
                isLoading: viewModel.isLoadingAgentHistory,
                errorMessage: viewModel.agentHistoryError,
                canCompact: viewModel.canCompactAgentSession,
                onSelect: { summary in
                    isAgentHistoryPresented = false
                    viewModel.selectAgentHistorySession(summary)
                },
                onCompact: {
                    isAgentHistoryPresented = false
                    viewModel.compactCurrentAgentSession()
                },
                onRefresh: {
                    viewModel.loadAgentHistorySessions()
                }
            )
        }
    }

    private var divider: some View {
        Color.primary.opacity(0.08)
            .frame(height: 1)
            .padding(.horizontal, 12)
    }

    private var results: some View {
        Group {
            if viewModel.quickQueryResult == nil,
               viewModel.webURLResult == nil,
               viewModel.pathResult == nil,
               let errorMessage = viewModel.errorMessage,
               viewModel.apps.isEmpty {
                VStack(spacing: 10) {
                    Image(systemName: "exclamationmark.triangle")
                        .font(.system(size: 28))
                        .foregroundStyle(.secondary)
                    Text(errorMessage)
                        .multilineTextAlignment(.center)
                        .foregroundStyle(.secondary)
                    Button("重试") {
                        viewModel.loadApps()
                    }
                    .buttonStyle(.glassProminent)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else if viewModel.quickQueryResult == nil,
                      viewModel.webURLResult == nil,
                      viewModel.pathResult == nil,
                      viewModel.isLoading,
                      viewModel.apps.isEmpty {
                VStack(spacing: 10) {
                    ProgressView()
                    Text("正在加载应用…")
                        .foregroundStyle(.secondary)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else if viewModel.results.isEmpty {
                VStack(spacing: 0) {
                    if let launchError = viewModel.launchErrorMessage {
                        launchErrorBanner(launchError)
                    }

                    VStack(spacing: 8) {
                        if viewModel.isSearchingFiles {
                            ProgressView()
                        } else {
                            Image(systemName: "magnifyingglass")
                                .font(.system(size: 28))
                                .foregroundStyle(.secondary)
                            Text("没有找到匹配的结果")
                                .foregroundStyle(.secondary)
                        }
                    }
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                VStack(spacing: 0) {
                    if let launchError = viewModel.launchErrorMessage {
                        launchErrorBanner(launchError)
                    }

                    LauncherResultsList(
                        rows: viewModel.rows,
                        selectedRowIndex: viewModel.selectedRowIndex,
                        resetRequest: viewModel.listResetRequest,
                        iconProvider: iconProvider,
                        onOpen: onOpen
                    )
                    .padding(.vertical, LauncherLayout.listVerticalPadding)
                }
            }
        }
    }

    private func launchErrorBanner(_ message: String) -> some View {
        HStack(spacing: 6) {
            Image(systemName: "exclamationmark.circle.fill")
                .foregroundStyle(.red)
            Text(message)
                .font(.system(size: 12))
                .foregroundStyle(.secondary)
                .lineLimit(1)
            Spacer()
        }
        .padding(.horizontal, 14)
        .frame(maxHeight: .infinity)
        .background(Color.red.opacity(0.1))
        .clipShape(RoundedRectangle(cornerRadius: 6))
        .padding(.horizontal, 12)
        .padding(.top, 4)
        .frame(height: LauncherLayout.launchErrorBannerHeight)
    }
}

/// 胶囊与标题栏共用的紧凑模式切换胶囊（`Chat | Agent`）；若另一模式仍在后台流式运行，在其标签旁点亮小圆点提示。
private struct QuickAIModeSwitch: View {
    let selection: QuickAIMode
    let isOtherModeActive: Bool
    let onSelect: (QuickAIMode) -> Void

    var body: some View {
        HStack(spacing: 1) {
            ForEach(QuickAIMode.allCases) { mode in
                let isSelected = selection == mode
                Button {
                    onSelect(mode)
                } label: {
                    HStack(spacing: 3) {
                        Text(mode.displayName)
                            .font(.system(size: 11, weight: isSelected ? .semibold : .regular))
                        if !isSelected && isOtherModeActive {
                            Circle()
                                .fill(Color.accentColor)
                                .frame(width: 4, height: 4)
                        }
                    }
                    .foregroundStyle(isSelected ? Color.primary : Color.secondary)
                    .padding(.horizontal, 8)
                    .padding(.vertical, 3)
                    .background(
                        isSelected ? Color.primary.opacity(0.11) : Color.clear,
                        in: Capsule()
                    )
                    .contentShape(Capsule())
                }
                .buttonStyle(.plain)
            }
        }
        .padding(2)
        .background(Color.primary.opacity(0.055), in: Capsule())
        .help("切换 Chat / Agent 模式（⇧Tab）")
    }
}

/// 云端 `oi` 渠道历史会话弹出列表，并附带「压缩当前上下文」操作入口。
private struct AgentHistoryPopover: View {
    let sessions: [AgentSessionSummary]
    let currentSessionID: String?
    let isLoading: Bool
    let errorMessage: String?
    let canCompact: Bool
    let onSelect: (AgentSessionSummary) -> Void
    let onCompact: () -> Void
    let onRefresh: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack {
                Text("云端历史会话")
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundStyle(.secondary)
                Spacer()
                Button {
                    onRefresh()
                } label: {
                    Image(systemName: "arrow.clockwise")
                        .font(.system(size: 11))
                        .foregroundStyle(.secondary)
                }
                .buttonStyle(.plain)
                .help("刷新会话列表")
                .disabled(isLoading)
            }
            .padding(.horizontal, 12)
            .padding(.top, 10)
            .padding(.bottom, 8)

            Divider()

            Group {
                if isLoading && sessions.isEmpty {
                    HStack(spacing: 8) {
                        ProgressView()
                            .controlSize(.small)
                        Text("正在加载会话…")
                            .font(.system(size: 12))
                            .foregroundStyle(.secondary)
                    }
                    .frame(maxWidth: .infinity, minHeight: 96)
                } else if let errorMessage, sessions.isEmpty {
                    VStack(spacing: 8) {
                        Text(errorMessage)
                            .font(.system(size: 12))
                            .foregroundStyle(.secondary)
                            .multilineTextAlignment(.center)
                        Button("重试") {
                            onRefresh()
                        }
                        .controlSize(.small)
                    }
                    .padding(14)
                    .frame(maxWidth: .infinity, minHeight: 96)
                } else if sessions.isEmpty {
                    Text("暂无云端历史会话")
                        .font(.system(size: 12))
                        .foregroundStyle(.secondary)
                        .frame(maxWidth: .infinity, minHeight: 88)
                } else {
                    ScrollView {
                        VStack(spacing: 2) {
                            ForEach(sessions) { item in
                                let isCurrent = item.sessionID == currentSessionID
                                Button {
                                    onSelect(item)
                                } label: {
                                    HStack(alignment: .top, spacing: 8) {
                                        VStack(alignment: .leading, spacing: 3) {
                                            Text(item.preview.isEmpty ? item.sessionID : item.preview)
                                                .font(.system(size: 12, weight: isCurrent ? .semibold : .regular))
                                                .foregroundStyle(.primary)
                                                .lineLimit(2)
                                                .multilineTextAlignment(.leading)
                                            Text(Self.subtitle(for: item))
                                                .font(.system(size: 10))
                                                .foregroundStyle(.secondary)
                                                .lineLimit(1)
                                        }
                                        Spacer(minLength: 4)
                                        if isCurrent {
                                            Image(systemName: "checkmark")
                                                .font(.system(size: 11, weight: .semibold))
                                                .foregroundStyle(Color.accentColor)
                                                .padding(.top, 2)
                                        }
                                    }
                                    .padding(.horizontal, 10)
                                    .padding(.vertical, 7)
                                    .background(
                                        isCurrent ? Color.accentColor.opacity(0.1) : Color.clear,
                                        in: RoundedRectangle(cornerRadius: 7, style: .continuous)
                                    )
                                    .contentShape(Rectangle())
                                }
                                .buttonStyle(.plain)
                            }
                        }
                        .padding(6)
                    }
                    .frame(maxHeight: 240)
                }
            }

            if canCompact {
                Divider()
                Button {
                    onCompact()
                } label: {
                    HStack(spacing: 6) {
                        Image(systemName: "arrow.down.right.and.arrow.up.left")
                            .font(.system(size: 11))
                        Text("压缩当前会话上下文")
                            .font(.system(size: 12))
                        Spacer()
                        Text(verbatim: "/compact")
                            .font(.system(size: 10, design: .monospaced))
                            .foregroundStyle(.tertiary)
                    }
                    .foregroundStyle(.secondary)
                    .padding(.horizontal, 12)
                    .padding(.vertical, 8)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
            }
        }
        .frame(width: 310)
    }

    private static func subtitle(for item: AgentSessionSummary) -> String {
        let shortTime = Self.formatTimestamp(item.updatedAt)
        return "\(shortTime) · \(item.model)"
    }

    private static let isoFractionalFormatter: ISO8601DateFormatter = {
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return formatter
    }()

    private static let isoFormatter = ISO8601DateFormatter()

    private static let shortDateFormatter: DateFormatter = {
        let formatter = DateFormatter()
        formatter.dateFormat = "MM-dd HH:mm"
        return formatter
    }()

    private static func formatTimestamp(_ isoString: String) -> String {
        let date = isoFractionalFormatter.date(from: isoString) ?? isoFormatter.date(from: isoString)
        guard let date else { return String(isoString.prefix(16)) }
        return shortDateFormatter.string(from: date)
    }
}

/// 标题栏两侧的图标按钮（返回搜索、历史会话、新对话）：悬停时显示圆形淡底。
private struct QuickAIHeaderButton: View {
    let systemImage: String
    let help: LocalizedStringKey
    let action: () -> Void

    @State private var isHovered = false

    var body: some View {
        Button(action: action) {
            Image(systemName: systemImage)
                .font(.system(size: 15, weight: .medium))
                .foregroundStyle(.secondary)
                .frame(width: 28, height: 28)
                .background(Color.primary.opacity(isHovered ? 0.08 : 0), in: Circle())
                .contentShape(Circle())
        }
        .buttonStyle(.plain)
        .onHover { isHovered = $0 }
        .help(help)
        .accessibilityLabel(help)
    }
}

/// Agent 标题栏右侧的上下文与用量入口：有上下文窗口数据时显示 `6.8k / 1M`，旧服务端回退到 `13.9M · 97%`，尚无数据时显示信息图标。
private struct AgentSessionInfoTrigger: View {
    let context: AgentContextStatus?
    let usage: AgentTokenUsage?
    let isPresented: Bool
    let action: () -> Void

    @State private var isHovered = false

    var body: some View {
        Button(action: action) {
            if let context, context.isValid {
                let used = LauncherViewModel.formatTokenCount(context.tokens)
                let total = LauncherViewModel.formatContextWindow(context.window)
                let isNearCompact = context.compactThreshold > 0
                    && context.effectiveUsageRatio >= context.compactThreshold
                Text(verbatim: "\(used) / \(total)")
                    .font(.system(size: 11, weight: .medium).monospacedDigit())
                    .foregroundStyle(isNearCompact ? Color.orange : Color.secondary)
                    .lineLimit(1)
                    .fixedSize()
                    .padding(.horizontal, 8)
                    .padding(.vertical, 4)
                    .background(
                        Color.primary.opacity(isHovered || isPresented ? 0.11 : 0.055),
                        in: Capsule()
                    )
                    .contentShape(Capsule())
            } else if let usage, usage.hasAnyTokens {
                let prompt = LauncherViewModel.formatTokenCount(usage.promptTokens)
                let hitRate = Int((min(max(usage.cacheHitRate, 0), 1) * 100).rounded())
                Text(verbatim: "\(prompt) · \(hitRate)%")
                    .font(.system(size: 11, weight: .medium).monospacedDigit())
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .fixedSize()
                    .padding(.horizontal, 8)
                    .padding(.vertical, 4)
                    .background(
                        Color.primary.opacity(isHovered || isPresented ? 0.11 : 0.055),
                        in: Capsule()
                    )
                    .contentShape(Capsule())
            } else {
                Image(systemName: "info.circle")
                    .font(.system(size: 15, weight: .medium))
                    .foregroundStyle(.secondary)
                    .frame(width: 28, height: 28)
                    .background(Color.primary.opacity(isHovered || isPresented ? 0.08 : 0), in: Circle())
                    .contentShape(Circle())
            }
        }
        .buttonStyle(.plain)
        .onHover { isHovered = $0 }
        .help("上下文与会话信息")
        .accessibilityLabel("上下文与会话信息")
    }
}

/// Agent 当前会话的上下文用量、缓存命中率、压缩快捷操作与环境元信息弹出卡。
private struct AgentSessionInfoPopover: View {
    private enum UsageScope {
        case lastTurn
        case cumulative
    }

    let session: QuickAISession
    let isRefreshing: Bool
    let errorMessage: String?
    let canCompact: Bool
    let onRefresh: () -> Void
    let onCompact: () -> Void
    let onCopy: (String) -> Void

    @State private var scope: UsageScope = .cumulative
    @State private var isToolsExpanded = false
    @State private var isRefreshHovered = false
    @State private var isToolsHovered = false
    @State private var copiedFieldID: String?
    @State private var copyFeedbackTask: Task<Void, Never>?

    private var info: QuickAISession.AgentSessionInfo? {
        session.agentInfo
    }

    private var hasLastTurnUsage: Bool {
        info?.lastTurnUsage?.hasAnyTokens == true
    }

    private var hasSessionUsage: Bool {
        info?.sessionUsage?.hasAnyTokens == true
    }

    private var showsScopePicker: Bool {
        hasLastTurnUsage && hasSessionUsage && info?.lastTurnUsage != info?.sessionUsage
    }

    private var isShowingLastTurn: Bool {
        if showsScopePicker {
            return scope == .lastTurn
        }
        return !hasSessionUsage && hasLastTurnUsage
    }

    private var activeUsage: AgentTokenUsage? {
        if showsScopePicker {
            return scope == .lastTurn ? info?.lastTurnUsage : info?.sessionUsage
        }
        return info?.displayUsage
    }

    private var hasAnyMetadata: Bool {
        !session.modelName.isEmpty
            || session.remoteSessionID?.isEmpty == false
            || info?.hasMetadata == true
    }

    private var validContext: AgentContextStatus? {
        guard let context = info?.contextStatus, context.isValid else { return nil }
        return context
    }

    private var showsCompactAction: Bool {
        canCompact || session.isCompacting
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            headerRow
            if let context = validContext {
                Divider()
                contextWindowSection(context)
            }
            Divider()
            usageSection
            if hasAnyMetadata {
                Divider()
                metadataSection
            }
        }
        .frame(width: 316)
        .onDisappear {
            copyFeedbackTask?.cancel()
            copyFeedbackTask = nil
        }
    }

    private var headerRow: some View {
        HStack(spacing: 8) {
            Text("上下文与会话信息")
                .font(.system(size: 12, weight: .semibold))
                .foregroundStyle(.secondary)
            Spacer()
            if session.remoteSessionID != nil {
                Button {
                    onRefresh()
                } label: {
                    Group {
                        if isRefreshing {
                            ProgressView()
                                .controlSize(.mini)
                        } else {
                            Image(systemName: "arrow.clockwise")
                                .font(.system(size: 11))
                                .foregroundStyle(.secondary)
                        }
                    }
                    .frame(width: 22, height: 22)
                    .background(
                        Color.primary.opacity(isRefreshHovered && !isRefreshing ? 0.08 : 0),
                        in: Circle()
                    )
                    .contentShape(Circle())
                }
                .buttonStyle(.plain)
                .onHover { isRefreshHovered = $0 }
                .help("刷新会话信息")
                .disabled(isRefreshing)
            }
        }
        .padding(.leading, 12)
        .padding(.trailing, 8)
        .padding(.top, 8)
        .padding(.bottom, 6)
    }

    private func contextWindowSection(_ context: AgentContextStatus) -> some View {
        let clampedRatio = context.effectiveUsageRatio
        let threshold = min(max(context.compactThreshold, 0), 1)
        let isNearCompact = threshold > 0 && clampedRatio >= threshold
        let isApproachingCompact = threshold > 0 && clampedRatio >= threshold * 0.85
        let barColor: Color = isNearCompact
            ? .orange
            : (isApproachingCompact ? .orange.opacity(0.8) : .accentColor)
        let usedText = LauncherViewModel.formatTokenCount(context.tokens)
        let windowText = LauncherViewModel.formatContextWindow(context.window)
        let percentText = LauncherViewModel.formatContextUsagePercent(clampedRatio)

        return VStack(alignment: .leading, spacing: 6) {
            if session.isStreaming {
                HStack(spacing: 6) {
                    ProgressView()
                        .controlSize(.mini)
                    Text("本轮执行中，完成后更新")
                        .font(.system(size: 11))
                        .foregroundStyle(.secondary)
                }
            }

            HStack(spacing: 6) {
                Text("上下文窗口")
                    .font(.system(size: 11))
                    .foregroundStyle(.secondary)
                Spacer()
                Text(verbatim: "\(usedText) / \(windowText) · \(percentText)")
                    .font(.system(size: 11.5, weight: .semibold).monospacedDigit())
                    .foregroundStyle(isNearCompact ? Color.orange : Color.primary)
            }

            GeometryReader { geometry in
                let width = geometry.size.width
                ZStack(alignment: .leading) {
                    Capsule()
                        .fill(Color.primary.opacity(0.08))
                        .frame(height: 5)
                    Capsule()
                        .fill(barColor.opacity(0.82))
                        .frame(width: max(width * clampedRatio, clampedRatio > 0 ? 4 : 0), height: 5)
                    if threshold > 0 && threshold < 1 {
                        RoundedRectangle(cornerRadius: 0.75)
                            .fill(Color.primary.opacity(0.32))
                            .frame(width: 1.5, height: 9)
                            .offset(x: max(min(width * threshold - 0.75, width - 1.5), 0))
                    }
                }
                .frame(maxHeight: .infinity)
            }
            .frame(height: 9)

            HStack(spacing: 6) {
                Text(verbatim: "\(Self.formatExactTokens(context.tokens)) / \(Self.formatExactTokens(context.window))")
                    .font(.system(size: 10).monospacedDigit())
                    .foregroundStyle(.secondary)
                Spacer()
                if threshold > 0 && threshold < 1 {
                    let thresholdPercent = Int((threshold * 100).rounded())
                    Text("自动压缩阈值 \(thresholdPercent)%")
                        .font(.system(size: 10).monospacedDigit())
                        .foregroundStyle(.secondary)
                }
            }

            if showsCompactAction {
                CompactContextButton(
                    isCompacting: session.isCompacting,
                    isDisabled: !canCompact,
                    isEmphasized: isNearCompact,
                    action: onCompact
                )
                .padding(.top, 4)
            }
        }
        .padding(12)
    }

    private func scopePill(title: LocalizedStringKey, target: UsageScope) -> some View {
        let isSelected = scope == target
        return Button {
            scope = target
        } label: {
            Text(title)
                .font(.system(size: 10, weight: isSelected ? .semibold : .regular))
                .foregroundStyle(isSelected ? Color.primary : Color.secondary)
                .padding(.horizontal, 6)
                .padding(.vertical, 2)
                .background(isSelected ? Color.primary.opacity(0.11) : Color.clear, in: Capsule())
                .contentShape(Capsule())
        }
        .buttonStyle(.plain)
    }

    private var usageSection: some View {
        VStack(alignment: .leading, spacing: 10) {
            if session.isStreaming && validContext == nil {
                HStack(spacing: 6) {
                    ProgressView()
                        .controlSize(.mini)
                    Text("本轮执行中，完成后更新")
                        .font(.system(size: 11))
                        .foregroundStyle(.secondary)
                }
            }

            if let usage = activeUsage, usage.hasAnyTokens {
                let clampedRate = min(max(usage.cacheHitRate, 0), 1)
                let hitPercent = Int((clampedRate * 100).rounded())
                let barColor: Color = hitPercent >= 50 ? .green : .accentColor

                VStack(alignment: .leading, spacing: 5) {
                    HStack(spacing: 6) {
                        Text("缓存命中率")
                            .font(.system(size: 11))
                            .foregroundStyle(.secondary)
                        if !showsScopePicker {
                            Text(isShowingLastTurn ? "本轮" : "会话累计")
                                .font(.system(size: 10))
                                .foregroundStyle(.secondary)
                                .padding(.horizontal, 6)
                                .padding(.vertical, 1.5)
                                .background(Color.primary.opacity(0.055), in: Capsule())
                        }
                        Spacer()
                        Text(verbatim: "\(hitPercent)%")
                            .font(.system(size: 12, weight: .semibold).monospacedDigit())
                            .foregroundStyle(hitPercent >= 50 ? Color.green : Color.primary)
                        if showsScopePicker {
                            HStack(spacing: 1) {
                                scopePill(title: "累计", target: .cumulative)
                                scopePill(title: "本轮", target: .lastTurn)
                            }
                            .padding(2)
                            .background(Color.primary.opacity(0.06), in: Capsule())
                        }
                    }
                    GeometryReader { geometry in
                        ZStack(alignment: .leading) {
                            Capsule()
                                .fill(Color.primary.opacity(0.08))
                            Capsule()
                                .fill(barColor.opacity(0.78))
                                .frame(width: max(geometry.size.width * clampedRate, clampedRate > 0 ? 4 : 0))
                        }
                    }
                    .frame(height: 4)
                }

                HStack(alignment: .top, spacing: 16) {
                    VStack(spacing: 5) {
                        metricRow("总输入", value: Self.formatExactTokens(usage.promptTokens))
                        metricRow("缓存读取", value: Self.formatExactTokens(usage.cacheReadTokens))
                        metricRow("缓存写入", value: Self.formatExactTokens(usage.cacheWriteTokens))
                    }
                    .frame(maxWidth: .infinity)

                    VStack(spacing: 5) {
                        metricRow("输出", value: Self.formatExactTokens(usage.outputTokens))
                        metricRow("未缓存输入", value: Self.formatExactTokens(usage.uncachedInputTokens))
                        if isShowingLastTurn, let steps = info?.lastTurnSteps {
                            metricRow("本轮步数", value: String(localized: "\(steps) 步"))
                        } else if !session.turns.isEmpty {
                            metricRow("对话轮次", value: String(localized: "\(session.turns.count) 轮"))
                        }
                    }
                    .frame(maxWidth: .infinity)
                }
            } else if isRefreshing {
                HStack(spacing: 8) {
                    ProgressView()
                        .controlSize(.small)
                    Text("正在加载会话信息…")
                        .font(.system(size: 12))
                        .foregroundStyle(.secondary)
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.vertical, 4)
            } else {
                Text("完成一轮对话后显示 Token 与缓存统计")
                    .font(.system(size: 11))
                    .foregroundStyle(.secondary)
            }

            if let errorMessage, !errorMessage.isEmpty {
                Text(errorMessage)
                    .font(.system(size: 11))
                    .foregroundStyle(.red)
                    .fixedSize(horizontal: false, vertical: true)
            }

            if validContext == nil, showsCompactAction {
                CompactContextButton(
                    isCompacting: session.isCompacting,
                    isDisabled: !canCompact,
                    isEmphasized: false,
                    action: onCompact
                )
            }
        }
        .padding(12)
    }

    private func metricRow(_ title: LocalizedStringKey, value: String) -> some View {
        HStack(spacing: 6) {
            Text(title)
                .font(.system(size: 11))
                .foregroundStyle(.secondary)
                .lineLimit(1)
            Spacer(minLength: 4)
            Text(verbatim: value)
                .font(.system(size: 11, weight: .medium).monospacedDigit())
                .foregroundStyle(.primary)
                .lineLimit(1)
        }
    }

    private var metadataSection: some View {
        VStack(alignment: .leading, spacing: 6) {
            if !session.modelName.isEmpty {
                metaRow("模型", value: session.modelName, monospaced: false)
            }
            if let workspace = info?.workspace, !workspace.isEmpty {
                copyableMetaRow(
                    id: "workspace",
                    title: "工作区",
                    display: workspace,
                    copyValue: workspace,
                    monospaced: true
                )
            }
            if let approvalMode = info?.approvalMode, !approvalMode.isEmpty {
                metaRow("审批模式", value: Self.approvalLabel(for: approvalMode), monospaced: false)
            }
            if let toolNames = info?.toolNames, !toolNames.isEmpty {
                VStack(alignment: .leading, spacing: 4) {
                    Button {
                        withAnimation(.easeOut(duration: 0.15)) {
                            isToolsExpanded.toggle()
                        }
                    } label: {
                        HStack(spacing: 6) {
                            Text("可用工具")
                                .font(.system(size: 11))
                                .foregroundStyle(.secondary)
                            Spacer(minLength: 8)
                            Text("\(toolNames.count) 个")
                                .font(.system(size: 11).monospacedDigit())
                                .foregroundStyle(.primary)
                            Image(systemName: isToolsExpanded ? "chevron.down" : "chevron.right")
                                .font(.system(size: 9, weight: .semibold))
                                .foregroundStyle(.tertiary)
                        }
                        .padding(.horizontal, 6)
                        .padding(.vertical, 3)
                        .background(
                            Color.primary.opacity(isToolsHovered ? 0.06 : 0),
                            in: RoundedRectangle(cornerRadius: 5, style: .continuous)
                        )
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .padding(.horizontal, -6)
                    .padding(.vertical, -3)
                    .onHover { isToolsHovered = $0 }

                    if isToolsExpanded {
                        Text(verbatim: toolNames.joined(separator: ", "))
                            .font(.system(size: 10, design: .monospaced))
                            .foregroundStyle(.secondary)
                            .lineSpacing(2)
                            .fixedSize(horizontal: false, vertical: true)
                            .textSelection(.enabled)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .padding(.horizontal, 8)
                            .padding(.vertical, 6)
                            .background(Color.primary.opacity(0.04), in: RoundedRectangle(cornerRadius: 6, style: .continuous))
                    }
                }
            }
            if let prefixHash = info?.prefixHash, !prefixHash.isEmpty {
                copyableMetaRow(
                    id: "prefixHash",
                    title: "Prefix Hash",
                    display: String(prefixHash.prefix(8)),
                    copyValue: prefixHash,
                    monospaced: true
                )
            }
            if let sessionID = session.remoteSessionID, !sessionID.isEmpty {
                copyableMetaRow(
                    id: "sessionID",
                    title: "会话 ID",
                    display: sessionID,
                    copyValue: sessionID,
                    monospaced: true
                )
            }
            if let stopReason = info?.lastTurnStopReason, !stopReason.isEmpty {
                metaRow("停止原因", value: stopReason, monospaced: true)
            }
        }
        .padding(12)
    }

    private func metaRow(_ title: LocalizedStringKey, value: String, monospaced: Bool) -> some View {
        HStack(spacing: 8) {
            Text(title)
                .font(.system(size: 11))
                .foregroundStyle(.secondary)
                .fixedSize()
            Spacer(minLength: 8)
            Text(verbatim: value)
                .font(monospaced ? .system(size: 11, design: .monospaced) : .system(size: 11))
                .foregroundStyle(.primary)
                .lineLimit(1)
                .truncationMode(.middle)
        }
    }

    private func copyableMetaRow(
        id: String,
        title: LocalizedStringKey,
        display: String,
        copyValue: String,
        monospaced: Bool
    ) -> some View {
        CopyableMetaRow(
            title: title,
            display: display,
            monospaced: monospaced,
            isCopied: copiedFieldID == id
        ) {
            onCopy(copyValue)
            copiedFieldID = id
            copyFeedbackTask?.cancel()
            copyFeedbackTask = Task {
                try? await Task.sleep(for: .milliseconds(1500))
                guard !Task.isCancelled else { return }
                if copiedFieldID == id {
                    copiedFieldID = nil
                }
            }
        }
    }

    private static func formatExactTokens(_ count: Int) -> String {
        count.formatted(.number.grouping(.automatic))
    }

    private static func approvalLabel(for mode: String) -> String {
        switch mode {
        case "auto": String(localized: "自动审批")
        case "manual": String(localized: "手动确认")
        default: mode
        }
    }
}

/// 弹窗内的全宽「压缩当前会话上下文」圆角按钮：支持悬停高亮、接近阈值强调与压缩中禁用态。
private struct CompactContextButton: View {
    let isCompacting: Bool
    let isDisabled: Bool
    let isEmphasized: Bool
    let action: () -> Void

    @State private var isHovered = false

    private var fillColor: Color {
        if isDisabled || isCompacting {
            return Color.primary.opacity(0.04)
        }
        if isEmphasized {
            return Color.orange.opacity(isHovered ? 0.2 : 0.13)
        }
        return Color.primary.opacity(isHovered ? 0.1 : 0.055)
    }

    private var borderColor: Color {
        if isEmphasized && !isDisabled && !isCompacting {
            return Color.orange.opacity(0.35)
        }
        return Color.primary.opacity(0.1)
    }

    var body: some View {
        Button(action: action) {
            HStack(spacing: 6) {
                if isCompacting {
                    ProgressView()
                        .controlSize(.mini)
                    Text("正在压缩上下文…")
                        .font(.system(size: 11.5, weight: .medium))
                        .foregroundStyle(.secondary)
                    Spacer()
                } else {
                    Image(systemName: "arrow.down.right.and.arrow.up.left")
                        .font(.system(size: 10.5, weight: .medium))
                        .foregroundStyle(isEmphasized ? Color.orange : Color.secondary)
                    Text("压缩当前会话上下文")
                        .font(.system(size: 11.5, weight: .medium))
                        .foregroundStyle(isEmphasized ? Color.orange : Color.primary)
                    Spacer()
                    Text(verbatim: "/compact")
                        .font(.system(size: 10, design: .monospaced))
                        .foregroundStyle(.secondary)
                }
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 6)
            .frame(maxWidth: .infinity)
            .background(fillColor, in: RoundedRectangle(cornerRadius: 8, style: .continuous))
            .overlay {
                RoundedRectangle(cornerRadius: 8, style: .continuous)
                    .strokeBorder(borderColor, lineWidth: 0.75)
            }
            .contentShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
        }
        .buttonStyle(.plain)
        .disabled(isDisabled || isCompacting)
        .onHover { isHovered = $0 }
        .animation(.easeOut(duration: 0.12), value: isHovered)
    }
}

/// 元信息区可点击复制的行：悬停时显示极轻的圆角浅底，不改变左右对齐。
private struct CopyableMetaRow: View {
    let title: LocalizedStringKey
    let display: String
    let monospaced: Bool
    let isCopied: Bool
    let action: () -> Void

    @State private var isHovered = false

    var body: some View {
        Button(action: action) {
            HStack(spacing: 6) {
                Text(title)
                    .font(.system(size: 11))
                    .foregroundStyle(.secondary)
                    .fixedSize()
                Spacer(minLength: 8)
                Text(verbatim: display)
                    .font(monospaced ? .system(size: 11, design: .monospaced) : .system(size: 11))
                    .foregroundStyle(.primary)
                    .lineLimit(1)
                    .truncationMode(.middle)
                Image(systemName: isCopied ? "checkmark" : "doc.on.doc")
                    .font(.system(size: 10))
                    .foregroundStyle(isCopied ? Color.green : Color.secondary.opacity(isHovered ? 0.9 : 0.65))
            }
            .padding(.horizontal, 6)
            .padding(.vertical, 3)
            .background(
                Color.primary.opacity(isHovered ? 0.06 : 0),
                in: RoundedRectangle(cornerRadius: 5, style: .continuous)
            )
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .padding(.horizontal, -6)
        .padding(.vertical, -3)
        .onHover { isHovered = $0 }
        .help("点击复制")
    }
}
