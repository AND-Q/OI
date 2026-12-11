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
    /// 左边 `‹` 返回搜索；中间为模式切换（Chat / Agent）与模型名；右边为 Agent 历史会话菜单（Agent 模式）与「新对话（⌘N）」。
    private func quickAIHeader(session: QuickAISession) -> some View {
        ZStack {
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
            .padding(.horizontal, 82)

            HStack(spacing: 4) {
                QuickAIHeaderButton(systemImage: "chevron.left", help: "返回搜索") {
                    viewModel.returnToSearch()
                }
                Spacer()
                if viewModel.isAgentModeSupported, viewModel.quickAIMode == .agent {
                    agentHistoryButton
                }
                QuickAIHeaderButton(systemImage: "square.and.pencil", help: "新对话（⌘N）") {
                    viewModel.startNewQuickAIConversation()
                }
            }
        }
        .padding(.horizontal, 14)
    }

    private var agentHistoryButton: some View {
        QuickAIHeaderButton(systemImage: "clock.arrow.circlepath", help: "云端历史会话与操作") {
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
