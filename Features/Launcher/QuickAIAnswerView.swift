import SwiftUI

/// Quick AI 回答区：按轮次往下排列的提问、Agent 思考/工具进度与流式显示的 Markdown 回答；
/// 追问框以玻璃胶囊浮在对话底部（存在挂起审批时审批卡片固定停靠在追问框正上方）。
@MainActor
struct QuickAIAnswerView<Input: View>: View {
    let session: QuickAISession
    let returnAction: QuickAISession.ReturnAction
    let scrollRequest: QuickAIScrollRequest
    /// 再次呼出回到这段对话或切换模式/会话时递增，滚到最后一轮的顶部。
    let restoreRequest: Int
    /// 复制代码块（代码块右上角的「复制」）。
    let onCopyCode: (String) -> Void
    /// 批准当前挂起的 Agent 工具审批请求。
    let onApprove: () -> Void
    /// 拒绝当前挂起的 Agent 工具审批请求。
    let onDeny: () -> Void
    let input: Input

    /// `↑` / `↓` 每次滚动的距离。
    private static var keyboardScrollStep: CGFloat { 60 }
    /// 回答区顶部边缘渐隐的高度。
    private static var edgeFadeHeight: CGFloat { 20 }
    /// 轮与轮之间的间距，算在下一轮的顶部；比顶部渐隐区高，新问题滚到顶部后不会被淡化。
    private static var turnSpacing: CGFloat { 22 }
    /// 对话上下的留白。
    private static var contentVerticalPadding: CGFloat { 14 }

    @State private var position: ScrollPosition
    @State private var pendingScrollToBottom: Bool
    @State private var metrics = ScrollMetrics()
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    init(
        session: QuickAISession,
        returnAction: QuickAISession.ReturnAction,
        scrollRequest: QuickAIScrollRequest,
        restoreRequest: Int,
        onCopyCode: @escaping (String) -> Void,
        onApprove: @escaping () -> Void = {},
        onDeny: @escaping () -> Void = {},
        @ViewBuilder input: () -> Input
    ) {
        self.session = session
        self.returnAction = returnAction
        self.scrollRequest = scrollRequest
        self.restoreRequest = restoreRequest
        self.onCopyCode = onCopyCode
        self.onApprove = onApprove
        self.onDeny = onDeny
        self.input = input()
        _position = State(initialValue: session.isRestoredFromHistory ? ScrollPosition(edge: .bottom) : ScrollPosition(edge: .top))
        _pendingScrollToBottom = State(initialValue: session.isRestoredFromHistory)
    }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 0) {
                if let notice = session.notice, !notice.isEmpty {
                    sessionNoticeBanner(notice)
                        .padding(.bottom, 12)
                }

                ForEach(Array(session.turns.enumerated()), id: \.offset) { index, turn in
                    VStack(alignment: .leading, spacing: 10) {
                        questionBubble(turn.question)
                        answer(of: turn)
                    }
                    // 间距算在这一轮里：滚到这一轮的顶部时，问题上方正好是这段空白，上一轮完全移出可见区域。
                    .padding(.top, index == 0 ? 0 : Self.turnSpacing)
                    // 追问时最后一轮至少有整个滚动区域那么高，才能把它滚到顶部，回答在下方的空白里往下长；
                    // 打开云端历史会话时不额外撑高尾部留白，确保直接停在最后一条消息底部。
                    .frame(
                        maxWidth: .infinity,
                        minHeight: !session.isRestoredFromHistory && index > 0 && index == session.turns.count - 1
                            ? lastTurnMinHeight
                            : nil,
                        alignment: .topLeading
                    )
                    .id(index)
                    .transition(turnTransition)
                }
            }
            .scrollTargetLayout()
            // 只有追问新增一轮时带动画；流式增量与重试不改变轮数，照常立即上屏。
            .animation(.easeOut(duration: 0.25), value: session.turns.count)
            .textSelection(.enabled)
            .padding(.horizontal, 22)
            .padding(.vertical, Self.contentVerticalPadding)
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .scrollPosition($position)
        .onScrollGeometryChange(for: ScrollMetrics.self) { geometry in
            // 底部停靠栏占去的区域（`contentInsets.bottom`）也可以滚动，滚到底时最后一行停在停靠栏上方。
            ScrollMetrics(
                offset: geometry.contentOffset.y,
                maxOffset: max(
                    geometry.contentSize.height + geometry.contentInsets.bottom - geometry.containerSize.height,
                    0
                ),
                containerHeight: geometry.containerSize.height
            )
        } action: { _, new in
            metrics = new
            if pendingScrollToBottom, session.isRestoredFromHistory, !session.turns.isEmpty {
                let isExpandedEnough = new.containerHeight
                    >= LauncherLayout.quickAIHeight - LauncherLayout.quickAIComposerHeight - 20
                if isExpandedEnough && new.offset >= new.maxOffset - 1 {
                    pendingScrollToBottom = false
                } else {
                    position.scrollTo(edge: .bottom)
                }
            }
        }
        .onAppear {
            guard session.isRestoredFromHistory, !session.turns.isEmpty else { return }
            scrollToBottomAfterLayout()
        }
        // 发送新的问题时把这一轮平滑滚到顶部，回答在它下方往下长，输出期间不自动跟随到最后一行；
        // 若是刚载入的历史会话（轮数变化来自切会话），直接贴底显示最新一条消息。
        .onChange(of: session.turns.count) {
            guard !session.turns.isEmpty else { return }
            if session.isRestoredFromHistory {
                scrollToBottomAfterLayout()
            } else {
                pendingScrollToBottom = false
                withAnimation(.easeOut(duration: 0.25)) {
                    position.scrollTo(id: session.turns.count - 1, anchor: .top)
                }
            }
        }
        // 再次呼出回到这段对话或切换历史会话：历史会话停在最底部，进行中/追问过的会话从最后一轮开始。
        .onChange(of: restoreRequest) {
            guard !session.turns.isEmpty else { return }
            if session.isRestoredFromHistory {
                scrollToBottomAfterLayout()
            } else {
                pendingScrollToBottom = false
                position.scrollTo(id: session.turns.count - 1, anchor: .top)
            }
        }
        .onChange(of: session.isRestoredFromHistory) { _, isHistory in
            if !isHistory {
                pendingScrollToBottom = false
            }
        }
        .onChange(of: scrollRequest) { _, request in
            pendingScrollToBottom = false
            let target = min(
                max(metrics.offset + CGFloat(request.direction) * Self.keyboardScrollStep, 0),
                metrics.maxOffset
            )
            withAnimation(.easeOut(duration: 0.15)) {
                position.scrollTo(y: target)
            }
        }
        .scrollEdgeEffectStyle(.soft, for: .bottom)
        .mask { topFadeMask.ignoresSafeArea(edges: .bottom) }
        .safeAreaBar(edge: .bottom, spacing: 0) {
            VStack(spacing: 0) {
                if let pendingApproval = session.pendingApproval {
                    AgentApprovalCard(
                        pending: pendingApproval,
                        onApprove: onApprove,
                        onDeny: onDeny
                    )
                    .padding(.horizontal, 14)
                    .padding(.top, 6)
                    .transition(.move(edge: .bottom).combined(with: .opacity))
                }
                composer
                    .frame(height: LauncherLayout.quickAIComposerHeight)
            }
            .animation(.easeOut(duration: 0.2), value: session.pendingApproval?.request.approvalID)
        }
        .frame(minHeight: LauncherLayout.quickAIComposerHeight)
    }

    private func scrollToBottomAfterLayout() {
        pendingScrollToBottom = true
        position.scrollTo(edge: .bottom)
        Task { @MainActor in
            guard pendingScrollToBottom, session.isRestoredFromHistory, !session.turns.isEmpty else { return }
            position.scrollTo(edge: .bottom)
        }
    }

    private var lastTurnMinHeight: CGFloat {
        max(metrics.containerHeight - Self.contentVerticalPadding, 0)
    }

    private var turnTransition: AnyTransition {
        reduceMotion ? .opacity : .opacity.combined(with: .offset(y: 12))
    }

    private var topFadeMask: some View {
        let fadesTop = metrics.offset > 1
        return VStack(spacing: 0) {
            LinearGradient(colors: [.black.opacity(fadesTop ? 0 : 1), .black], startPoint: .top, endPoint: .bottom)
                .frame(height: Self.edgeFadeHeight)
            Color.black
        }
        .animation(.easeOut(duration: 0.15), value: fadesTop)
    }

    private func sessionNoticeBanner(_ message: String) -> some View {
        HStack(spacing: 6) {
            Image(systemName: session.isCompacting ? "arrow.trianglehead.2.clockwise" : "info.circle")
                .font(.system(size: 12))
                .foregroundStyle(.secondary)
            Text(message)
                .font(.system(size: 12))
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            Spacer(minLength: 0)
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 6)
        .background(Color.primary.opacity(0.06), in: RoundedRectangle(cornerRadius: 8, style: .continuous))
    }

    /// 提问显示为靠右的强调色气泡，与左侧的回答区分开；过长时换行，左侧至少留出一段空白。
    private func questionBubble(_ question: String) -> some View {
        HStack(spacing: 0) {
            Spacer(minLength: 80)
            Text(question)
                .font(.system(size: 14))
                .lineSpacing(3)
                .fixedSize(horizontal: false, vertical: true)
                .padding(.horizontal, 12)
                .padding(.vertical, 7)
                .background(
                    Color.accentColor.opacity(0.18),
                    in: RoundedRectangle(cornerRadius: 14, style: .continuous)
                )
        }
    }

    @ViewBuilder
    private func answer(of turn: QuickAISession.Turn) -> some View {
        let visibleAnswer = turn.visibleAnswer
        let isStreaming = turn.state == .streaming

        VStack(alignment: .leading, spacing: 8) {
            if !turn.reasoning.isEmpty {
                AgentReasoningBlock(
                    text: turn.reasoning,
                    isStreaming: isStreaming,
                    hasStartedAnswer: !visibleAnswer.isEmpty
                )
            }

            if !turn.toolCalls.isEmpty {
                AgentToolCallsBlock(
                    toolCalls: turn.toolCalls,
                    isTurnStreaming: isStreaming,
                    totalDurationMs: turn.totalToolDurationMs
                )
            }

            if let compaction = turn.compaction, compaction.status == "compacted" {
                compactionRow(compaction)
            }

            if visibleAnswer.isEmpty {
                switch turn.state {
                case .streaming:
                    // 已有活跃工具或思考条时不再叠加占高度的大呼吸动画。
                    if turn.toolCalls.isEmpty && turn.reasoning.isEmpty {
                        ThinkingIndicator()
                    } else if !turn.toolCalls.contains(where: \.isActive) {
                        ThinkingIndicator(dotSize: 4)
                    }
                case .finished:
                    if turn.isCancelled {
                        cancelledLabel
                    } else if turn.toolCalls.isEmpty {
                        Text("没有收到回答")
                            .foregroundStyle(.secondary)
                    }
                case .failed(let message):
                    errorLabel(message)
                }
            } else {
                let blocks = MarkdownParser.blocks(from: visibleAnswer)
                VStack(alignment: .leading, spacing: 0) {
                    ForEach(Array(blocks.enumerated()), id: \.offset) { index, block in
                        MarkdownBlockView(block: block, onCopyCode: onCopyCode)
                            .padding(.top, index == 0 ? 0 : Self.spacing(between: blocks[index - 1], and: block))
                    }
                }
                if isStreaming {
                    ThinkingIndicator(dotSize: 4)
                }
                if turn.isCancelled {
                    cancelledLabel
                }
                if case .failed(let message) = turn.state {
                    errorLabel(message)
                }
            }
        }
    }

    private func compactionRow(_ compaction: QuickAISession.CompactionNotice) -> some View {
        let before = LauncherViewModel.formatTokenCount(compaction.tokensBefore)
        let after = LauncherViewModel.formatTokenCount(compaction.tokensAfter)
        return HStack(spacing: 5) {
            Image(systemName: "arrow.down.right.and.arrow.up.left")
                .font(.system(size: 10))
            Text("已自动压缩上下文：\(before) → \(after)")
                .font(.system(size: 11))
        }
        .foregroundStyle(.secondary)
        .padding(.horizontal, 8)
        .padding(.vertical, 4)
        .background(Color.primary.opacity(0.05), in: Capsule())
    }

    private var cancelledLabel: some View {
        HStack(spacing: 5) {
            Image(systemName: "stop.circle")
                .font(.system(size: 11))
            Text("已中断本轮执行")
                .font(.system(size: 12))
        }
        .foregroundStyle(.secondary)
    }

    /// 回答中相邻两块的间距：同一列表的条目靠紧，标题与上文拉开、与下文靠近，其余为段落间距。
    private static func spacing(between previous: MarkdownBlock, and block: MarkdownBlock) -> CGFloat {
        switch (previous, block) {
        case (.listItem, .listItem): 4
        case (_, .heading): 16
        case (.heading, _): 6
        default: 10
        }
    }

    /// 失败原因显示为淡红底的圆角卡片，与检索的失败横幅一致；文字用正文颜色，服务返回的长原因也不刺眼。
    private func errorLabel(_ message: String) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 8) {
            Image(systemName: "exclamationmark.circle.fill")
                .foregroundStyle(.red)
            Text(message)
                .fixedSize(horizontal: false, vertical: true)
        }
        .font(.system(size: 13))
        .padding(.horizontal, 12)
        .padding(.vertical, 8)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Color.red.opacity(0.1), in: RoundedRectangle(cornerRadius: 10, style: .continuous))
    }

    /// 对话底部的玻璃胶囊追问框：半径 18、左右与下方各留 14pt，与面板 32pt 的圆角同心。
    private var composer: some View {
        HStack(spacing: 10) {
            input
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            hint
        }
        .font(.system(size: 12))
        .padding(.leading, 16)
        .padding(.trailing, 10)
        .frame(height: 36)
        .overlay {
            Capsule()
                .strokeBorder(Color.primary.opacity(0.12), lineWidth: 1)
        }
        .glassEffect(.regular, in: Capsule())
        .padding(.horizontal, 14)
        .padding(.top, 8)
        .padding(.bottom, 14)
    }

    /// 追问框右端只放此刻最有用的一个提示。
    private var hint: some View {
        Group {
            if session.pendingApproval != nil {
                shortcutHint("⌘↩", "允许")
            } else if session.isCompacting {
                Text("正在压缩…")
                    .foregroundStyle(.secondary)
            } else if session.isAnswerCopied, returnAction != .followUp {
                Label("已复制", systemImage: "checkmark")
                    .foregroundStyle(.secondary)
            } else {
                switch returnAction {
                case .followUp:
                    shortcutHint("↩", "追问")
                case .copyAndClose:
                    shortcutHint("↩", "复制并关闭")
                case .retry:
                    shortcutHint("↩", "重试")
                case .none:
                    if session.mode == .agent {
                        shortcutHint("esc", "中断本轮")
                    } else {
                        shortcutHint("esc", "中断并关闭")
                    }
                }
            }
        }
        .transition(.opacity)
        .animation(.easeOut(duration: 0.2), value: session.isAnswerCopied)
    }

    private func shortcutHint(_ key: String, _ title: LocalizedStringKey) -> some View {
        HStack(spacing: 4) {
            Text(key)
                .font(.system(size: 11, weight: .medium))
                .padding(.horizontal, 5)
                .padding(.vertical, 1)
                .background(Color.primary.opacity(0.12))
                .clipShape(RoundedRectangle(cornerRadius: 4))
            Text(title)
        }
        .foregroundStyle(.secondary)
    }
}

// MARK: - Agent 思考折叠条

/// Agent 流式思考过程的可折叠轻条：默认单行，点击展开限高预览；正文开始输出或轮次结束后自动收起。
private struct AgentReasoningBlock: View {
    let text: String
    let isStreaming: Bool
    let hasStartedAnswer: Bool

    @State private var isExpanded = false

    private var isThinkingActive: Bool {
        isStreaming && !hasStartedAnswer
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            Button {
                withAnimation(.easeOut(duration: 0.16)) {
                    isExpanded.toggle()
                }
            } label: {
                HStack(spacing: 6) {
                    if isThinkingActive {
                        ProgressView()
                            .controlSize(.mini)
                    } else {
                        Image(systemName: "brain")
                            .font(.system(size: 11))
                            .foregroundStyle(.secondary)
                    }
                    Text(isThinkingActive ? "正在思考…" : "思考过程")
                        .font(.system(size: 12, weight: .medium))
                        .foregroundStyle(.secondary)
                    Image(systemName: isExpanded ? "chevron.down" : "chevron.right")
                        .font(.system(size: 10, weight: .semibold))
                        .foregroundStyle(.tertiary)
                    Spacer(minLength: 0)
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)

            if isExpanded {
                ScrollView {
                    Text(text.trimmingCharacters(in: .whitespacesAndNewlines))
                        .font(.system(size: 12))
                        .foregroundStyle(.secondary)
                        .lineSpacing(2)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
                .frame(maxHeight: 110)
                .padding(.horizontal, 10)
                .padding(.vertical, 6)
                .background(Color.primary.opacity(0.04), in: RoundedRectangle(cornerRadius: 8, style: .continuous))
            }
        }
        .onChange(of: hasStartedAnswer) { _, started in
            if started { isExpanded = false }
        }
        .onChange(of: isStreaming) { _, streaming in
            if !streaming { isExpanded = false }
        }
    }
}

// MARK: - Agent 工具调用进度与自动折叠汇总

/// Agent 工具执行进度区：执行中实时显示紧凑步骤列表；轮次结束且工具数 ≥ 2 时自动收拢为单行汇总，点击可展开明细。
private struct AgentToolCallsBlock: View {
    let toolCalls: [QuickAISession.ToolCall]
    let isTurnStreaming: Bool
    let totalDurationMs: Int

    @State private var isListExpanded = false
    @State private var expandedCallIDs: Set<String> = []

    private var shouldCollapseToSummary: Bool {
        !isTurnStreaming && toolCalls.count >= 2 && !isListExpanded
    }

    private var issueCount: Int {
        toolCalls.filter { $0.status == .error || $0.status == .denied || $0.status == .timeout }.count
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 5) {
            if shouldCollapseToSummary {
                summaryButton
            } else {
                if !isTurnStreaming && toolCalls.count >= 2 {
                    summaryButton
                }
                ForEach(toolCalls) { tool in
                    toolRow(tool)
                }
            }
        }
        .onChange(of: isTurnStreaming) { _, streaming in
            // 轮次结束且多工具调用时自动折叠，把紧凑面板高度留给最终正文。
            if !streaming && toolCalls.count >= 2 {
                isListExpanded = false
            }
        }
    }

    private var summaryButton: some View {
        Button {
            withAnimation(.easeOut(duration: 0.16)) {
                isListExpanded.toggle()
            }
        } label: {
            HStack(spacing: 6) {
                Image(systemName: issueCount > 0 ? "exclamationmark.triangle.fill" : "wrench.and.screwdriver")
                    .font(.system(size: 11))
                    .foregroundStyle(issueCount > 0 ? .orange : .secondary)
                Text("已调用 \(toolCalls.count) 个工具")
                    .font(.system(size: 12, weight: .medium))
                if totalDurationMs > 0 {
                    Text(verbatim: "· \(Self.formatDuration(totalDurationMs))")
                        .font(.system(size: 11))
                        .foregroundStyle(.secondary)
                }
                if issueCount > 0 {
                    Text("(\(issueCount) 项异常)")
                        .font(.system(size: 11))
                        .foregroundStyle(.orange)
                }
                Image(systemName: isListExpanded ? "chevron.down" : "chevron.right")
                    .font(.system(size: 10, weight: .semibold))
                    .foregroundStyle(.tertiary)
                Spacer(minLength: 0)
            }
            .foregroundStyle(.secondary)
            .padding(.horizontal, 10)
            .padding(.vertical, 5)
            .background(Color.primary.opacity(0.05), in: RoundedRectangle(cornerRadius: 8, style: .continuous))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }

    private func toolRow(_ tool: QuickAISession.ToolCall) -> some View {
        let hasDetails = !tool.argumentsJSON.isEmpty || !tool.preview.isEmpty || tool.artifactPath != nil
        let isExpanded = expandedCallIDs.contains(tool.callID)

        return VStack(alignment: .leading, spacing: 5) {
            Button {
                guard hasDetails else { return }
                withAnimation(.easeOut(duration: 0.15)) {
                    if isExpanded {
                        expandedCallIDs.remove(tool.callID)
                    } else {
                        expandedCallIDs.insert(tool.callID)
                    }
                }
            } label: {
                HStack(spacing: 6) {
                    statusIcon(for: tool.status)
                        .frame(width: 14, height: 14)

                    Text(tool.toolName)
                        .font(.system(size: 12, weight: .medium, design: .monospaced))
                        .foregroundStyle(.primary)
                        .lineLimit(1)

                    if let subtitle = Self.inlineSubtitle(for: tool), !subtitle.isEmpty {
                        Text(subtitle)
                            .font(.system(size: 11))
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                            .truncationMode(.middle)
                    }

                    Spacer(minLength: 6)

                    if let durationMs = tool.durationMs {
                        Text(Self.formatDuration(durationMs))
                            .font(.system(size: 11, design: .monospaced))
                            .foregroundStyle(.tertiary)
                    } else if tool.status == .waitingApproval {
                        Text("待确认")
                            .font(.system(size: 11, weight: .medium))
                            .foregroundStyle(.orange)
                    }

                    if hasDetails {
                        Image(systemName: isExpanded ? "chevron.down" : "chevron.right")
                            .font(.system(size: 9, weight: .semibold))
                            .foregroundStyle(.tertiary)
                    }
                }
                .padding(.horizontal, 9)
                .padding(.vertical, 5)
                .background(Color.primary.opacity(0.045), in: RoundedRectangle(cornerRadius: 8, style: .continuous))
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)

            if isExpanded {
                VStack(alignment: .leading, spacing: 6) {
                    if !tool.argumentsJSON.isEmpty && tool.argumentsJSON != "{}" {
                        Text(tool.argumentsJSON)
                            .font(.system(size: 11, design: .monospaced))
                            .foregroundStyle(.secondary)
                            .lineLimit(8)
                            .frame(maxWidth: .infinity, alignment: .leading)
                    }
                    if !tool.preview.isEmpty {
                        Text(tool.preview)
                            .font(.system(size: 11, design: .monospaced))
                            .foregroundStyle(tool.status == .error ? .red : .primary.opacity(0.8))
                            .lineLimit(6)
                            .frame(maxWidth: .infinity, alignment: .leading)
                    }
                    if let artifactPath = tool.artifactPath, !artifactPath.isEmpty {
                        Text("输出文件：\(artifactPath)")
                            .font(.system(size: 11))
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                            .truncationMode(.middle)
                    }
                }
                .padding(.horizontal, 10)
                .padding(.vertical, 6)
                .background(Color.primary.opacity(0.03), in: RoundedRectangle(cornerRadius: 7, style: .continuous))
            }
        }
    }

    @ViewBuilder
    private func statusIcon(for status: QuickAISession.ToolCall.Status) -> some View {
        switch status {
        case .running:
            ProgressView()
                .controlSize(.mini)
        case .waitingApproval:
            Image(systemName: "exclamationmark.shield.fill")
                .font(.system(size: 11))
                .foregroundStyle(.orange)
        case .ok:
            Image(systemName: "checkmark.circle.fill")
                .font(.system(size: 11))
                .foregroundStyle(.green)
        case .error:
            Image(systemName: "xmark.circle.fill")
                .font(.system(size: 11))
                .foregroundStyle(.red)
        case .denied:
            Image(systemName: "nosign")
                .font(.system(size: 11))
                .foregroundStyle(.orange)
        case .timeout:
            Image(systemName: "clock.badge.exclamationmark")
                .font(.system(size: 11))
                .foregroundStyle(.orange)
        case .cancelled:
            Image(systemName: "stop.circle.fill")
                .font(.system(size: 11))
                .foregroundStyle(.secondary)
        }
    }

    private static func inlineSubtitle(for tool: QuickAISession.ToolCall) -> String? {
        if let label = tool.subagentLabel, !label.isEmpty {
            if let steps = tool.subagentSteps {
                return String(localized: "\(label)（\(steps) 步）")
            }
            return label
        }
        return tool.argumentsSummary.isEmpty ? nil : tool.argumentsSummary
    }

    private static func formatDuration(_ ms: Int) -> String {
        if ms >= 1000 {
            return String(format: "%.1fs", Double(ms) / 1000.0)
        }
        return "\(ms)ms"
    }
}

// MARK: - 底部停靠人工审批卡片

/// 固定停靠在追问框上方的紧凑人工审批条：展示工具名、倒计时、审批原因、参数预览与允许/拒绝按钮。
private struct AgentApprovalCard: View {
    let pending: QuickAISession.PendingApproval
    let onApprove: () -> Void
    let onDeny: () -> Void

    @State private var showFullArguments = false

    private var request: AgentApprovalRequest { pending.request }

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 6) {
                Image(systemName: "exclamationmark.shield.fill")
                    .font(.system(size: 13))
                    .foregroundStyle(.orange)
                Text("需要确认：\(request.toolName)")
                    .font(.system(size: 12, weight: .semibold))
                    .lineLimit(1)
                Spacer(minLength: 6)
                TimelineView(.periodic(from: .now, by: 1)) { context in
                    let elapsed = Int(context.date.timeIntervalSince(pending.receivedAt))
                    let remaining = max(request.timeoutSeconds - elapsed, 0)
                    Text(remaining > 0 ? "剩余 \(remaining)s" : "即将超时")
                        .font(.system(size: 11, design: .monospaced))
                        .foregroundStyle(remaining <= 30 ? .orange : .secondary)
                }
            }

            let detailReason = (request.reviewerReason?.isEmpty == false ? request.reviewerReason : nil)
                ?? request.reason
            if !detailReason.isEmpty {
                Text(detailReason)
                    .font(.system(size: 11))
                    .foregroundStyle(.secondary)
                    .lineLimit(2)
                    .fixedSize(horizontal: false, vertical: true)
            }

            if !request.argumentsSummary.isEmpty || (showFullArguments && !request.argumentsJSON.isEmpty) {
                if showFullArguments {
                    ScrollView {
                        Text(request.argumentsJSON)
                            .font(.system(size: 11, design: .monospaced))
                            .foregroundStyle(.primary.opacity(0.85))
                            .frame(maxWidth: .infinity, alignment: .leading)
                    }
                    .frame(maxHeight: 84)
                    .padding(.horizontal, 8)
                    .padding(.vertical, 5)
                    .background(Color.primary.opacity(0.06), in: RoundedRectangle(cornerRadius: 6, style: .continuous))
                } else {
                    Text(request.argumentsSummary)
                        .font(.system(size: 11, design: .monospaced))
                        .foregroundStyle(.primary.opacity(0.85))
                        .lineLimit(1)
                        .truncationMode(.tail)
                        .padding(.horizontal, 8)
                        .padding(.vertical, 4)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .background(Color.primary.opacity(0.06), in: RoundedRectangle(cornerRadius: 6, style: .continuous))
                }
            }

            HStack(spacing: 8) {
                if !request.argumentsJSON.isEmpty && request.argumentsJSON != "{}" {
                    Button(showFullArguments ? "收起参数" : "查看参数") {
                        withAnimation(.easeOut(duration: 0.15)) {
                            showFullArguments.toggle()
                        }
                    }
                    .buttonStyle(.plain)
                    .font(.system(size: 11))
                    .foregroundStyle(.secondary)
                }
                Spacer()
                if pending.isSubmitting {
                    ProgressView()
                        .controlSize(.small)
                }
                Button {
                    onDeny()
                } label: {
                    HStack(spacing: 4) {
                        Text("拒绝")
                        Text(verbatim: "⌘⌫")
                            .font(.system(size: 10, weight: .medium))
                            .foregroundStyle(.secondary)
                    }
                    .font(.system(size: 12, weight: .medium))
                    .padding(.horizontal, 10)
                    .padding(.vertical, 4)
                    .background(Color.primary.opacity(0.08), in: Capsule())
                }
                .buttonStyle(.plain)
                .disabled(pending.isSubmitting)

                Button {
                    onApprove()
                } label: {
                    HStack(spacing: 4) {
                        Text("允许")
                        Text(verbatim: "⌘↩")
                            .font(.system(size: 10, weight: .medium))
                            .opacity(0.85)
                    }
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundStyle(.white)
                    .padding(.horizontal, 12)
                    .padding(.vertical, 4)
                    .background(Color.accentColor, in: Capsule())
                }
                .buttonStyle(.plain)
                .disabled(pending.isSubmitting)
            }
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 10)
        .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 14, style: .continuous))
        .overlay {
            RoundedRectangle(cornerRadius: 14, style: .continuous)
                .strokeBorder(Color.orange.opacity(0.35), lineWidth: 1)
        }
    }
}

/// 等待回答时三个依次起伏的小圆点（已经出字、仍在输出时用缩小的一组）；开启「减弱动态效果」时只明暗变化、不跳动。
private struct ThinkingIndicator: View {
    private static let period: Double = 1.2

    var dotSize: CGFloat = 6

    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        TimelineView(.animation) { context in
            let time = context.date.timeIntervalSinceReferenceDate
            HStack(spacing: 4) {
                ForEach(0..<3, id: \.self) { index in
                    let lift = max(0, sin(time * 2 * Double.pi / Self.period - Double(index) * Double.pi / 3))
                    Circle()
                        .frame(width: dotSize, height: dotSize)
                        .opacity(0.35 + 0.65 * lift)
                        .offset(y: reduceMotion ? 0 : -CGFloat(lift) * dotSize / 2)
                }
            }
        }
        .foregroundStyle(.secondary)
        .frame(height: dotSize * 3)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("正在思考…")
    }
}

/// 回答区滚动状态：当前偏移、可滚动的最大偏移与滚动区域的高度。
private struct ScrollMetrics: Equatable {
    var offset: CGFloat = 0
    var maxOffset: CGFloat = 0
    var containerHeight: CGFloat = 0
}
