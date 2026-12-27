import Combine
import CoreGraphics
import Foundation

@MainActor
final class LauncherViewModel: ObservableObject {
    /// 应用快照的有效期：超过后再次呼出面板时重新扫描。
    static let refreshInterval: TimeInterval = 600
    /// 文件与文件夹结果上方的分组标题。
    static let fileSectionTitle = String(localized: "文件与文件夹")
    /// 流式增量合并上屏的间隔：避免每个 token 都触发整段 Markdown 重新解析与重绘。
    static let quickAIFlushInterval: Duration = .milliseconds(50)
    /// 追问框右端「已复制」的显示时长。
    static let quickAICopiedHintDuration: Duration = .seconds(2)
    /// 收起面板后保留 Quick AI 对话的时长：在此之内再次呼出直接回到这段对话。
    static let quickAIRestoreInterval: TimeInterval = 300

    @Published var query = "" {
        didSet {
            // Quick AI 模式下输入框只是在写问题或下一条追问，不清空已有回答，也不做应用与文件检索。
            guard !isQuickAIModeActive else { return }
            refreshSearchResults()
        }
    }
    @Published private(set) var apps: [AppDescriptor] = []
    @Published private(set) var filteredApps: [AppDescriptor] = []
    @Published private(set) var fileResults: [FileDescriptor] = [] {
        // 文件结果异步到达时列表可能变短：光标仍在范围内则不动，越界则贴到最后一条，空列表归零。
        didSet { selectedIndex = min(selectedIndex, max(results.count - 1, 0)) }
    }
    @Published private(set) var quickQueryResult: QuickQueryResult?
    @Published private(set) var webURLResult: URL?
    /// 路径直达：输入以 `/` 或 `~` 开头且实际存在的路径时置顶显示的文件或文件夹。
    @Published private(set) var pathResult: FileDescriptor?
    @Published private(set) var selectedIndex = 0
    @Published private(set) var isActionSheetVisible = false
    @Published private(set) var selectedActionIndex = 0
    @Published private(set) var listResetRequest = 0
    @Published private(set) var focusRequest = 0
    @Published private(set) var loadState: LauncherLoadState = .idle
    @Published private(set) var launchState: LauncherLaunchState = .idle {
        // 失败横幅占用结果列表上方的高度，出现或消失时重算面板高度。
        didSet {
            let hadLaunchError: Bool
            if case .failed = oldValue { hadLaunchError = true } else { hadLaunchError = false }
            if hadLaunchError != (launchErrorMessage != nil) { updatePanelHeight() }
        }
    }
    @Published private(set) var fileSearchState: LauncherFileSearchState = .idle
    @Published private(set) var panelHeight = LauncherLayout.searchHeight
    /// Quick AI 模式是否激活（包含 Chat 与 Agent 两种子模式）。
    @Published private(set) var isQuickAIModeActive = false
    /// Quick AI 当前选中的子模式（Chat 直连大模型 / Agent 云端 OIMate）。
    @Published private(set) var quickAIMode: QuickAIMode = .chat
    /// 当前活跃模式正在展示的对话（Chat 与 Agent 各自独立保存，切换模式时同步到此处）。
    @Published private(set) var quickAISession: QuickAISession?
    @Published private(set) var quickAIScrollRequest = QuickAIScrollRequest()
    /// 再次呼出回到上一段对话或切换模式/历史会话时递增，回答区据此滚到最后一轮的顶部。
    @Published private(set) var quickAIRestoreRequest = 0
    /// 云端 Agent 历史会话列表（`oi` 渠道），供标题栏/胶囊弹出切换。
    @Published private(set) var agentHistorySessions: [AgentSessionSummary] = []
    @Published private(set) var isLoadingAgentHistory = false
    @Published private(set) var agentHistoryError: String?
    /// 正在从云端刷新当前 Agent 会话的累计用量与元信息（Popover 打开或点刷新时）。
    @Published private(set) var isRefreshingAgentSessionInfo = false
    @Published private(set) var agentSessionInfoError: String?

    private let discoverApplications: DiscoverApplications
    private let launchApplication: LaunchApplication
    private let searchFiles: SearchFiles?
    private let openFile: OpenFile?
    private let openURL: OpenURL?
    private let askQuickAI: AskQuickAI?
    private let manageAgentSession: ManageAgentSession?
    private let usageStore: any AppUsageStoring
    private let settingsStore: any AppSettingsStoring
    private let notifier: any UserNotifying
    private let quickQueryResolver: QuickQueryResolver
    private let aliases: [String: [String]]
    private let fileSearchMinimumQueryLength: Int
    private let fileSearchDebounce: Duration
    private let now: () -> Date

    private var loadTask: Task<Void, Never>?
    private var fileSearchTask: Task<Void, Never>?
    private var pathLookupTask: Task<Void, Never>?
    private var quickAICopiedHintTask: Task<Void, Never>?
    private var agentHistoryTask: Task<Void, Never>?
    private var agentSessionInfoTask: Task<Void, Never>?
    private var agentTurnTask: Task<Void, Never>?
    private var agentCompactTask: Task<Void, Never>?
    /// Chat 与 Agent 各自独立保留的对话，切换模式时不丢弃另一边内容。
    private var chatSession: QuickAISession?
    private var agentSession: QuickAISession?
    /// 带着 Quick AI 对话收起面板的时间；对话结束或重新回到面板时清除。
    private var quickAIClosedAt: Date?
    /// 面板当前是否处于可见展示状态（用于收起时收到 Agent 人工审批请求发系统通知）。
    private var isPanelPresented = false

    private lazy var quickAIRequest = StreamingRequest(flushInterval: LauncherViewModel.quickAIFlushInterval) { [weak self] text in
        guard let self, self.chatSession?.turns.isEmpty == false else { return }
        self.chatSession?.lastTurn.answer += text
        self.chatSession?.isAnswerCopied = false
        self.syncActiveSession()
    }
    private lazy var agentTextBuffer = StreamingTextBuffer(interval: LauncherViewModel.quickAIFlushInterval) { [weak self] text in
        guard let self, self.agentSession?.turns.isEmpty == false else { return }
        self.agentSession?.lastTurn.answer += text
        self.agentSession?.isAnswerCopied = false
        self.syncActiveSession()
    }
    private lazy var agentReasoningBuffer = StreamingTextBuffer(interval: LauncherViewModel.quickAIFlushInterval) { [weak self] text in
        guard let self, self.agentSession?.turns.isEmpty == false else { return }
        self.agentSession?.lastTurn.reasoning += text
        self.syncActiveSession()
    }
    private var refreshGeneration = 0
    private var fileSearchGeneration = 0
    private var pathLookupGeneration = 0
    private var agentTurnGeneration = 0
    private var searchIndex = ApplicationSearchIndex()
    private var usageRecords: [String: AppUsageRecord] = [:]
    private var lastRefreshedAt: Date?
    private var catalogIsDirty = false

    init(
        discoverApplications: DiscoverApplications,
        launchApplication: LaunchApplication,
        searchFiles: SearchFiles? = nil,
        openFile: OpenFile? = nil,
        openURL: OpenURL? = nil,
        askQuickAI: AskQuickAI? = nil,
        manageAgentSession: ManageAgentSession? = nil,
        usageStore: any AppUsageStoring = MemoryAppUsageStore(),
        settingsStore: any AppSettingsStoring = MemoryAppSettingsStore(),
        notifier: any UserNotifying = MemoryUserNotifier(),
        ipAddressProvider: any LocalIPAddressProviding = MemoryLocalIPAddressProvider(),
        aliases: [String: [String]] = [:],
        fileSearchMinimumQueryLength: Int = 2,
        fileSearchDebounce: Duration = .milliseconds(120),
        now: @escaping () -> Date = { Date() }
    ) {
        self.discoverApplications = discoverApplications
        self.launchApplication = launchApplication
        self.searchFiles = searchFiles
        self.openFile = openFile
        self.openURL = openURL
        self.askQuickAI = askQuickAI
        self.manageAgentSession = manageAgentSession
        self.usageStore = usageStore
        self.settingsStore = settingsStore
        self.notifier = notifier
        self.quickQueryResolver = QuickQueryResolver(ipAddressProvider: ipAddressProvider)
        self.aliases = aliases
        self.fileSearchMinimumQueryLength = fileSearchMinimumQueryLength
        self.fileSearchDebounce = fileSearchDebounce
        self.now = now
        self.quickAIMode = manageAgentSession != nil ? settingsStore.load().quickAIMode : .chat
    }

    deinit {
        loadTask?.cancel()
        fileSearchTask?.cancel()
        pathLookupTask?.cancel()
        agentHistoryTask?.cancel()
        agentSessionInfoTask?.cancel()
        agentTurnTask?.cancel()
        agentCompactTask?.cancel()
    }

    /// 是否支持 Agent 模式（依赖图注入了 `ManageAgentSession` 时为 true）。
    var isAgentModeSupported: Bool {
        manageAgentSession != nil
    }

    /// 当前持久化且与当前服务地址匹配的云端 Agent `session_id`；服务地址变化或未创建时为 nil。
    var resumableAgentSessionID: String? {
        guard let manageAgentSession,
              let currentBaseURLKey = manageAgentSession.currentBaseURLKey() else { return nil }
        let settings = settingsStore.load()
        let savedID = settings.agentLastSessionID.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !savedID.isEmpty, settings.agentLastSessionBaseURL == currentBaseURLKey else { return nil }
        return savedID
    }

    /// 是否处于 Agent 胶囊态且存在可续接的云端会话（用于占位提示「继续上次会话」）。
    var hasResumableAgentSession: Bool {
        quickAIMode == .agent && agentSession == nil && resumableAgentSessionID != nil
    }

    /// 另一模式是否仍在后台流式输出（可在切换按钮上给轻提示）。
    var isOtherModeStreaming: Bool {
        switch quickAIMode {
        case .chat: agentSession?.isStreaming == true || agentSession?.pendingApproval != nil
        case .agent: chatSession?.isStreaming == true
        }
    }

    /// 当前 Agent 会话是否可手动执行上下文压缩。
    var canCompactAgentSession: Bool {
        guard isQuickAIModeActive, quickAIMode == .agent, manageAgentSession != nil else { return false }
        let sessionID = agentSession?.remoteSessionID ?? resumableAgentSessionID
        guard sessionID != nil else { return false }
        return agentSession?.isStreaming != true
            && agentSession?.pendingApproval == nil
            && agentSession?.isCompacting != true
    }

    /// 全部结果：网址与路径直达在前，其后依次是快速查询、应用与文件。
    var results: [SearchResult] {
        resultsAboveFiles + fileResults.map(SearchResult.file)
    }

    /// 列表显示的行：文件分组带标题，应用分组不带。
    var rows: [LauncherRow] {
        var rows = resultsAboveFiles.map(LauncherRow.result)
        if !fileResults.isEmpty {
            rows.append(.sectionHeader(Self.fileSectionTitle))
            rows += fileResults.map { .result(.file($0)) }
        }
        return rows
    }

    /// 文件分组之前的结果：直达、快速查询与应用。`results` 与 `rows` 共用这一排列顺序。
    private var resultsAboveFiles: [SearchResult] {
        (webURLResult.map { [.webURL($0)] } ?? [])
            + (pathResult.map { [.file($0)] } ?? [])
            + (quickQueryResult.map { [.quickQuery($0)] } ?? [])
            + filteredApps.map(SearchResult.application)
    }

    var selectedResult: SearchResult? {
        // Quick AI 模式下没有选中结果，结果相关快捷键（Cmd+F/Y/K 等）随之静默。
        guard isExpanded, !isQuickAIModeActive, results.indices.contains(selectedIndex) else { return nil }
        return results[selectedIndex]
    }

    var selectedApp: AppDescriptor? {
        guard case .application(let app)? = selectedResult else { return nil }
        return app
    }

    /// 选中结果在 `rows` 中的位置（计入文件分组标题这一行）。
    var selectedRowIndex: Int {
        selectedIndex < results.count - fileResults.count ? selectedIndex : selectedIndex + 1
    }

    var isLoading: Bool {
        if case .loading = loadState { return true }
        return false
    }

    var isSearchingFiles: Bool {
        if case .searching = fileSearchState { return true }
        return false
    }

    /// 面板是否展开（与聚焦搜索一致，输入为空时收成胶囊）。
    /// 纯空白输入按空查询处理（搜索计划 §8.3）；Quick AI 输入问题时保持胶囊，有回答时展开。
    var isExpanded: Bool {
        quickAISession != nil || (!isQuickAIModeActive && !normalizedQuery.isEmpty)
    }

    /// 展开区域显示的内容；放在这里，视图与窗口尺寸以同一处判断为准。
    var expandedContent: LauncherLayout.ExpandedContent {
        if quickAISession != nil {
            return .quickAI
        }
        if quickQueryResult == nil && webURLResult == nil && pathResult == nil && (
            (errorMessage != nil && apps.isEmpty)
                || (isLoading && apps.isEmpty)
                || (filteredApps.isEmpty && fileResults.isEmpty)
        ) {
            return .status
        }
        return .results(
            rowCount: results.count,
            sectionHeaderCount: fileResults.isEmpty ? 0 : 1,
            minHeight: isActionSheetVisible ? LauncherLayout.actionSheetMinHeight : 0,
            hasLaunchError: launchErrorMessage != nil
        )
    }

    var errorMessage: String? {
        guard case .failed(let message) = loadState else { return nil }
        return message
    }

    var launchErrorMessage: String? {
        guard case .failed(let message) = launchState else { return nil }
        return message
    }

    @discardableResult
    func loadApps() -> Task<Void, Never>? {
        if loadTask != nil { return loadTask }
        if case .loaded = loadState { return nil }
        return refreshApplications(force: true)
    }

    /// 在后台刷新应用快照。强制刷新会取消进行中的扫描，最新的请求胜出（搜索计划 §11）；
    /// 自动刷新只在快照为空、过期或目录有变动时进行。
    @discardableResult
    func refreshApplications(force: Bool) -> Task<Void, Never>? {
        if let loadTask {
            guard force else { return loadTask }
            loadTask.cancel()
        } else if !force, !shouldRefreshAutomatically {
            return nil
        }

        refreshGeneration += 1
        let generation = refreshGeneration
        loadState = .loading

        let discoverApplications = self.discoverApplications
        let usageStore = self.usageStore
        let aliases = self.aliases

        let task = Task { [weak self] in
            do {
                let descriptors = try await discoverApplications.execute()
                try Task.checkCancellation()

                // 历史记录始终加载为内存缓存；是否参与排序由检索期按设置决定。
                let usage = await usageStore.records()
                let index = await Task.detached(priority: .userInitiated) {
                    ApplicationSearchIndex(applications: descriptors, aliases: aliases)
                }.value

                guard let self, self.refreshGeneration == generation else { return }
                self.apps = descriptors
                self.searchIndex = index
                self.usageRecords = usage
                self.lastRefreshedAt = self.now()
                self.catalogIsDirty = false
                self.loadState = .loaded
                if !self.updateFilteredApps(preservingSelection: true) {
                    self.requestListReset()
                }
                if !descriptors.isEmpty {
                    self.pruneUsageRecords(keepingKeys: descriptors.map(\.usageKey))
                }
            } catch is CancellationError {
                guard let self, self.refreshGeneration == generation else { return }
                self.loadState = self.apps.isEmpty ? .idle : .loaded
            } catch {
                guard let self, self.refreshGeneration == generation else { return }
                self.loadState = .failed(LauncherErrorMessage.message(for: error))
            }

            if let self, self.refreshGeneration == generation {
                self.loadTask = nil
            }
        }
        loadTask = task
        return task
    }

    /// 打开结果：网址经默认浏览器，应用经启动用例，文件用默认 App 打开。
    /// 打开在后台进行、面板随即收起，失败经系统通知告知。
    @discardableResult
    func open(_ result: SearchResult) -> Task<Void, Never>? {
        switch result {
        case .application(let application):
            launch(application)
        case .file(let file):
            open(file)
        case .webURL(let url):
            openExternalURL(url)
        case .quickQuery:
            nil
        }
    }

    /// 用设置中选择的搜索引擎在默认浏览器中搜索当前输入（`Cmd+Enter`）。
    @discardableResult
    func searchWeb() -> Task<Void, Never>? {
        let text = normalizedQuery
        guard !text.isEmpty,
              let searchURL = settingsStore.load().webSearchEngine.searchURL(for: text) else { return nil }
        return openExternalURL(searchURL)
    }

    /// 在 Finder 中显示选中的条目（`Cmd+F`）。
    func reveal(_ result: SearchResult) {
        guard let url = result.url, url.isFileURL else { return }
        openFile?.reveal(url: url)
    }

    /// 在终端中打开条目所在的目录（`Cmd+K` 操作菜单）。
    func openInTerminal(url: URL) {
        openFile?.openInTerminal(url: url)
    }

    /// 「用其他 App 打开…」为文件结果列出的 App，默认 App 在前。
    func applications(toOpen file: FileDescriptor) -> [OpenWithApplication] {
        openFile?.applications(toOpen: file) ?? []
    }

    /// 用选择的 App 在后台打开文件，与默认方式打开一致；失败经系统通知告知。
    @discardableResult
    func open(_ file: FileDescriptor, withApplicationAt applicationURL: URL) -> Task<Void, Never>? {
        guard let openFile else { return nil }
        return Task { [weak self] in
            do {
                try await openFile.execute(file, withApplicationAt: applicationURL)
            } catch {
                self?.notifyOpenFailure(error)
            }
        }
    }

    /// 条目无法打开或定位时直接显示失败横幅。
    func publishFileOpenError(fileName: String, reason: String) {
        launchState = .failed(LauncherErrorMessage.message(
            for: ApplicationError.fileOpenFailed(fileName: fileName, reason: reason)
        ))
    }

    /// 在后台启动应用：面板随即收起，不等应用启动完成（冷启动可能要数秒）。
    @discardableResult
    func launch(_ application: AppDescriptor) -> Task<Void, Never>? {
        let launchApplication = self.launchApplication
        return Task { [weak self] in
            do {
                try await launchApplication.execute(application)
                self?.recordUsage(for: application)
            } catch {
                self?.notifyOpenFailure(error)
            }
        }
    }

    func cancelOperations() {
        isActionSheetVisible = false
        stopChatQuickAI()
        cancelAgentTurn(notifyServer: true)
        agentHistoryTask?.cancel()
        agentHistoryTask = nil
        agentSessionInfoTask?.cancel()
        agentSessionInfoTask = nil
        isRefreshingAgentSessionInfo = false
        agentSessionInfoError = nil
        agentCompactTask?.cancel()
        agentCompactTask = nil
        loadTask?.cancel()
        fileSearchTask?.cancel()
        if isLoading { loadState = .idle }
        if isSearchingFiles { fileSearchState = .idle }
    }

    /// 呼出面板前调用：
    /// - 若有进行中的 Agent 任务或等待中的人工审批，始终直接回到 Agent 对话；
    /// - 否则若在收起后 5 分钟内且存在 Quick AI 对话，恢复刚才的模式与对话；
    /// - 否则清空内存会话（Agent 的持久化 `session_id` 保留）并以空检索打开。
    func prepareForPresentation() {
        isPanelPresented = true
        isActionSheetVisible = false

        let hasLiveAgentActivity = agentSession?.isStreaming == true || agentSession?.pendingApproval != nil
        if hasLiveAgentActivity {
            quickAIClosedAt = nil
            isQuickAIModeActive = true
            quickAIMode = .agent
            syncActiveSession()
            quickAIRestoreRequest &+= 1
        } else if let closedAt = quickAIClosedAt,
                  hasAnyQuickAISession,
                  now().timeIntervalSince(closedAt) < Self.quickAIRestoreInterval {
            quickAIClosedAt = nil
            syncActiveSession()
            quickAIRestoreRequest &+= 1
        } else {
            discardChatSession()
            discardInMemoryAgentSession()
            isQuickAIModeActive = false
            syncActiveSession()
            query = ""
        }
        refreshApplications(force: false)
    }

    /// 面板收起（呼出快捷键、点到别处）时调用：有对话时记下收起时间，供 5 分钟内再次呼出恢复；
    /// 进行中的 Chat 或 Agent 回答都在后台继续输出，回来时看到完整结果。
    func prepareForDismissal() {
        isPanelPresented = false
        quickAIClosedAt = hasAnyQuickAISession ? now() : nil
    }

    /// Chat 模式的 `Esc` 与复制并关闭（`Enter`）结束这段对话：中断进行中的回答，再次呼出时不再恢复；
    /// 对话本身留到下次呼出时才丢弃，避免淡出途中面板高度收缩。
    func endQuickAIConversation() {
        if quickAIMode == .chat {
            stopChatQuickAI()
            quickAIClosedAt = nil
        } else {
            // Agent 会话持久化在云端，空闲关闭时不销毁 session_id，也不重置对话；
            // 若在收起后 5 分钟内再呼出仍可无缝恢复，超过 5 分钟再呼出回到胶囊续聊。
            quickAIClosedAt = hasAnyQuickAISession ? now() : nil
        }
    }

    /// 标记应用目录有变动，下次呼出面板时刷新（由目录监听调用）。
    func markCatalogDirty() {
        catalogIsDirty = true
    }

    func requestFocus() {
        focusRequest &+= 1
    }

    func moveSelection(by offset: Int) {
        guard !isQuickAIModeActive else { return }
        let count = results.count
        guard count > 0 else { return }
        let newIndex = min(max(selectedIndex + offset, 0), count - 1)
        guard newIndex != selectedIndex else { return }
        let wasActionSheetVisible = isActionSheetVisible
        isActionSheetVisible = false
        selectedIndex = newIndex
        if wasActionSheetVisible {
            updatePanelHeight()
        }
    }

    /// 复制（`Enter` / `Cmd+C`）用的最后一条回答，不含 `<think>` 推理内容；尚无可见内容时为 nil。
    var quickAIAnswerToCopy: String? {
        quickAISession?.answerToCopy
    }

    /// 回车在 Quick AI 对话中的作用，面板按键与追问框右端的提示共用；尚未提问时为 nil（回车即提问）。
    var quickAIReturnAction: QuickAISession.ReturnAction? {
        quickAISession?.returnAction(hasDraft: !normalizedQuery.isEmpty)
    }

    /// 回答区滚动一步（Quick AI 中的 `↑` / `↓`）。
    func scrollQuickAIAnswer(by direction: Int) {
        guard quickAISession != nil else { return }
        quickAIScrollRequest = QuickAIScrollRequest(
            direction: direction,
            serial: quickAIScrollRequest.serial &+ 1
        )
    }

    // MARK: - 模式切换（搜索 / Chat / Agent）

    /// `Tab` 键三态固定循环：`搜索 → Chat → Agent → 搜索`（未注入 Agent 服务时保持 `搜索 ↔ Chat`）。
    /// Chat 与 Agent 的会话各自独立保存，后台输出互不中断。
    func cycleModeWithTab() {
        guard askQuickAI != nil || manageAgentSession != nil else { return }
        guard manageAgentSession != nil else {
            toggleQuickAIMode()
            return
        }
        isActionSheetVisible = false
        if !isQuickAIModeActive {
            isQuickAIModeActive = true
            setQuickAIMode(.chat)
        } else if quickAIMode == .chat {
            setQuickAIMode(.agent)
        } else {
            isQuickAIModeActive = false
            syncActiveSession()
            refreshSearchResults()
        }
    }

    /// 在检索与 Quick AI 模式之间切换（兼容现有接口与标题栏左侧 `‹` 返回搜索）。
    func toggleQuickAIMode() {
        if isQuickAIModeActive {
            if quickAIMode == .chat, manageAgentSession == nil {
                discardChatSession()
            } else if quickAIMode == .chat, chatSession?.isStreaming != true {
                discardChatSession()
            }
            isQuickAIModeActive = false
            syncActiveSession()
            refreshSearchResults()
        } else {
            guard askQuickAI != nil || manageAgentSession != nil else { return }
            isActionSheetVisible = false
            isQuickAIModeActive = true
            let preferredMode: QuickAIMode = manageAgentSession != nil ? settingsStore.load().quickAIMode : .chat
            setQuickAIMode(preferredMode)
        }
    }

    /// 标题栏左侧 `‹` 返回搜索：不中断后台流式任务；Chat 空闲会话随返回清掉，Agent 持久化会话保持可续聊。
    func returnToSearch() {
        guard isQuickAIModeActive else { return }
        if quickAIMode == .chat, chatSession?.isStreaming != true {
            discardChatSession()
        }
        isQuickAIModeActive = false
        syncActiveSession()
        refreshSearchResults()
    }

    /// `⇧Tab` 或点击胶囊/标题栏切换控件，在 Chat 与 Agent 间直接切换并记住选择。
    func toggleChatAndAgentMode() {
        guard manageAgentSession != nil else { return }
        switchQuickAIMode(to: quickAIMode == .chat ? .agent : .chat)
    }

    /// 显式切到 Chat 或 Agent 模式；Chat 与 Agent 各自保留独立会话状态。
    func switchQuickAIMode(to mode: QuickAIMode) {
        if mode == .agent, manageAgentSession == nil { return }
        isActionSheetVisible = false
        isQuickAIModeActive = true
        setQuickAIMode(mode)
    }

    /// 新对话（`⌘N` 或标题栏的「新对话」）：
    /// - Chat 模式：丢弃当前内存对话，回到 Chat 胶囊；
    /// - Agent 模式：取消可能运行中的轮次、清空当前与持久化的 `session_id`，回到 Agent 胶囊（追问框草稿保留）。
    func startNewQuickAIConversation() {
        guard isQuickAIModeActive else { return }
        switch quickAIMode {
        case .chat:
            guard chatSession != nil else { return }
            discardChatSession()
            syncActiveSession()
        case .agent:
            guard agentSession != nil || resumableAgentSessionID != nil else { return }
            clearPersistedAgentSessionID()
            discardInMemoryAgentSession(notifyServerCancel: true)
            syncActiveSession()
        }
    }

    // MARK: - Quick AI 提问与重试

    /// 把当前输入作为问题发送（Quick AI 模式下按 `Enter`）：按当前模式路由到 Chat 或 Agent。
    /// Agent 模式下输入 `/compact` 触发手动上下文压缩。
    @discardableResult
    func startQuickAI() -> Task<Void, Never>? {
        let question = normalizedQuery
        guard isQuickAIModeActive, !question.isEmpty else { return nil }

        switch quickAIMode {
        case .chat:
            return startChatQuickAI(question: question)
        case .agent:
            if question.lowercased() == "/compact" {
                query = ""
                return compactCurrentAgentSession()
            }
            return startAgentTurn(message: question)
        }
    }

    /// 重试最后一轮（失败或没有收到回答时按 `Enter`）。
    @discardableResult
    func retryQuickAI() -> Task<Void, Never>? {
        switch quickAIMode {
        case .chat:
            guard chatSession?.isStreaming == false else { return nil }
            chatSession?.restartLastTurn()
            syncActiveSession()
            return streamLastChatTurn()
        case .agent:
            guard let session = agentSession, !session.isStreaming, session.pendingApproval == nil else { return nil }
            agentSession?.restartLastTurn()
            syncActiveSession()
            return streamLastAgentTurn(needsHistoryHydration: false)
        }
    }

    /// 中断当前模式的流式输出：
    /// - Chat 模式：取消本地流并保留已到达内容；
    /// - Agent 模式：显式调用 `/cancel` 通知云端释放会话锁并留在面板。
    func stopQuickAI() {
        switch quickAIMode {
        case .chat:
            stopChatQuickAI()
        case .agent:
            cancelAgentTurn(notifyServer: true)
        }
    }

    /// Agent 运行或等待审批时按第一次 `Esc`：仅中断本轮，留在面板方便纠偏。返回 true 表示拦截了此次 Esc。
    @discardableResult
    func cancelActiveAgentTurnIfRunning() -> Bool {
        guard isQuickAIModeActive, quickAIMode == .agent,
              let session = agentSession,
              session.isStreaming || session.pendingApproval != nil else {
            return false
        }
        cancelAgentTurn(notifyServer: true)
        return true
    }

    func markQuickAIAnswerCopied() {
        switch quickAIMode {
        case .chat:
            chatSession?.isAnswerCopied = true
        case .agent:
            agentSession?.isAnswerCopied = true
        }
        syncActiveSession()
        quickAICopiedHintTask?.cancel()
        quickAICopiedHintTask = Task { [weak self] in
            try? await Task.sleep(for: Self.quickAICopiedHintDuration)
            guard !Task.isCancelled, let self else { return }
            self.chatSession?.isAnswerCopied = false
            self.agentSession?.isAnswerCopied = false
            self.syncActiveSession()
        }
    }

    // MARK: - Agent 审批、历史会话与手动压缩

    /// 提交当前挂起的工具调用人工审批结果（`approved: true` 允许 / `false` 拒绝）。
    @discardableResult
    func submitPendingAgentApproval(approved: Bool) -> Task<Void, Never>? {
        guard let manageAgentSession,
              let sessionID = agentSession?.remoteSessionID,
              let pending = agentSession?.pendingApproval,
              !pending.isSubmitting else { return nil }

        agentSession?.pendingApproval?.isSubmitting = true
        agentSession?.notice = nil
        syncActiveSession()

        let approvalID = pending.request.approvalID
        return Task { [weak self] in
            do {
                try await manageAgentSession.submitApproval(
                    sessionID: sessionID,
                    approvalID: approvalID,
                    approved: approved
                )
                guard let self else { return }
                if self.agentSession?.pendingApproval?.request.approvalID == approvalID {
                    self.agentSession?.pendingApproval = nil
                    self.syncActiveSession()
                }
            } catch let error as ApplicationError {
                guard let self else { return }
                if case .agentApprovalExpired(let reason) = error {
                    if self.agentSession?.pendingApproval?.request.approvalID == approvalID {
                        self.agentSession?.pendingApproval = nil
                    }
                    self.agentSession?.notice = reason
                } else {
                    if self.agentSession?.pendingApproval?.request.approvalID == approvalID {
                        self.agentSession?.pendingApproval?.isSubmitting = false
                    }
                    self.agentSession?.notice = LauncherErrorMessage.message(for: error)
                }
                self.syncActiveSession()
            } catch {
                guard let self else { return }
                if self.agentSession?.pendingApproval?.request.approvalID == approvalID {
                    self.agentSession?.pendingApproval?.isSubmitting = false
                }
                self.agentSession?.notice = LauncherErrorMessage.message(for: error)
                self.syncActiveSession()
            }
        }
    }

    /// 拉取云端近期 `oi` 渠道的 Agent 会话列表，供弹出历史选择器展示。
    @discardableResult
    func loadAgentHistorySessions() -> Task<Void, Never>? {
        guard let manageAgentSession else { return nil }
        agentHistoryTask?.cancel()
        isLoadingAgentHistory = true
        agentHistoryError = nil
        let task = Task { [weak self] in
            do {
                let sessions = try await manageAgentSession.listSessions(limit: 20)
                guard !Task.isCancelled, let self else { return }
                self.agentHistorySessions = sessions
                self.isLoadingAgentHistory = false
            } catch is CancellationError {
                return
            } catch {
                guard let self else { return }
                self.agentHistoryError = LauncherErrorMessage.message(for: error)
                self.isLoadingAgentHistory = false
            }
        }
        agentHistoryTask = task
        return task
    }

    /// 切换到指定的历史云端会话：拉取历史轮次与工具摘要并持久化为当前 `session_id`。
    @discardableResult
    func selectAgentHistorySession(_ summary: AgentSessionSummary) -> Task<Void, Never>? {
        guard let manageAgentSession else { return nil }
        cancelAgentTurn(notifyServer: true)
        isQuickAIModeActive = true
        setQuickAIMode(.agent)

        agentTurnGeneration += 1
        let generation = agentTurnGeneration
        let task = Task { [weak self] in
            do {
                let detail = try await manageAgentSession.getSession(sessionID: summary.sessionID)
                guard !Task.isCancelled, let self, self.agentTurnGeneration == generation else { return }
                let historyTurns = Self.makeHistoryTurns(from: detail.turns)
                self.persistAgentSessionID(detail.sessionID)
                if historyTurns.isEmpty {
                    // 空会话（无轮次）回到胶囊并保持绑定该 session_id
                    self.agentSession = nil
                } else {
                    var restored = QuickAISession(
                        mode: .agent,
                        modelName: detail.model,
                        remoteSessionID: detail.sessionID,
                        turns: historyTurns,
                        isRestoredFromHistory: true
                    )
                    restored.applySessionDetail(detail)
                    self.agentSession = restored
                }
                self.agentSessionInfoTask?.cancel()
                self.agentSessionInfoTask = nil
                self.isRefreshingAgentSessionInfo = false
                self.agentSessionInfoError = nil
                self.syncActiveSession()
                self.quickAIRestoreRequest &+= 1
            } catch is CancellationError {
                return
            } catch {
                guard let self, self.agentTurnGeneration == generation else { return }
                if self.agentSession == nil {
                    var failed = QuickAISession(question: summary.preview, modelName: summary.model, mode: .agent)
                    failed.lastTurn.state = .failed(LauncherErrorMessage.message(for: error))
                    self.agentSession = failed
                } else {
                    self.agentSession?.notice = LauncherErrorMessage.message(for: error)
                }
                self.syncActiveSession()
            }
        }
        agentTurnTask = task
        return task
    }

    /// 手动触发当前云端 Agent 会话的上下文压缩（输入 `/compact` 或菜单触发）。
    @discardableResult
    func compactCurrentAgentSession() -> Task<Void, Never>? {
        guard let manageAgentSession else { return nil }
        guard agentSession?.isStreaming != true,
              agentSession?.pendingApproval == nil,
              agentSession?.isCompacting != true else { return nil }

        guard let sessionID = agentSession?.remoteSessionID ?? resumableAgentSessionID else {
            if agentSession != nil {
                agentSession?.notice = String(localized: "当前还没有可压缩的云端会话。")
                syncActiveSession()
            }
            return nil
        }

        agentCompactTask?.cancel()
        if agentSession == nil {
            agentSession = QuickAISession(
                mode: .agent,
                modelName: "",
                remoteSessionID: sessionID,
                turns: [],
                isRestoredFromHistory: true
            )
        }
        agentSession?.isCompacting = true
        agentSession?.notice = String(localized: "正在压缩上下文…")
        syncActiveSession()

        let task = Task { [weak self] in
            do {
                let result = try await manageAgentSession.compactSession(sessionID: sessionID)
                guard !Task.isCancelled, let self else { return }
                self.agentSession?.isCompacting = false
                self.agentSession?.recordCompaction(result)
                self.agentSession?.notice = Self.compactionMessage(
                    status: result.status,
                    tokensBefore: result.tokensBefore,
                    tokensAfter: result.tokensAfter,
                    reason: result.reason
                )
                if self.agentSession?.turns.isEmpty == true {
                    // 若本来是从胶囊直接压缩且没有本地轮次，顺手补齐云端历史让提示有上下文承载。
                    if let detail = try? await manageAgentSession.getSession(sessionID: sessionID) {
                        self.agentSession?.applySessionDetail(detail)
                        self.agentSession?.prependHistoryTurns(Self.makeHistoryTurns(from: detail.turns))
                    }
                }
                self.syncActiveSession()
            } catch is CancellationError {
                return
            } catch {
                guard let self else { return }
                self.agentSession?.isCompacting = false
                self.agentSession?.notice = LauncherErrorMessage.message(for: error)
                self.syncActiveSession()
            }
        }
        agentCompactTask = task
        return task
    }

    /// 无锁拉取当前云端 Agent 会话详情，刷新累计用量、缓存命中率与环境元信息（Popover 打开或点刷新时调用）。
    @discardableResult
    func refreshAgentSessionInfo() -> Task<Void, Never>? {
        guard let manageAgentSession,
              let sessionID = agentSession?.remoteSessionID else { return nil }
        agentSessionInfoTask?.cancel()
        isRefreshingAgentSessionInfo = true
        agentSessionInfoError = nil

        let task = Task { [weak self] in
            do {
                let detail = try await manageAgentSession.getSession(sessionID: sessionID)
                guard !Task.isCancelled, let self, self.agentSession?.remoteSessionID == sessionID else { return }
                self.agentSession?.applySessionDetail(detail)
                self.isRefreshingAgentSessionInfo = false
                self.agentSessionInfoTask = nil
                self.syncActiveSession()
            } catch is CancellationError {
                return
            } catch {
                guard let self, self.agentSession?.remoteSessionID == sessionID else { return }
                self.agentSessionInfoError = LauncherErrorMessage.message(for: error)
                self.isRefreshingAgentSessionInfo = false
                self.agentSessionInfoTask = nil
            }
        }
        agentSessionInfoTask = task
        return task
    }

    // MARK: - Action Sheet

    var currentAvailableActions: [ResultMenuAction] {
        guard let selectedResult else { return [] }
        return LauncherActionMenu.availableActions(for: selectedResult)
    }

    var selectedAction: ResultMenuAction? {
        let actions = currentAvailableActions
        guard actions.indices.contains(selectedActionIndex) else { return nil }
        return actions[selectedActionIndex]
    }

    func toggleActionSheet() {
        let actions = currentAvailableActions
        guard !actions.isEmpty else {
            if isActionSheetVisible {
                isActionSheetVisible = false
                updatePanelHeight()
            }
            return
        }
        if isActionSheetVisible {
            isActionSheetVisible = false
        } else {
            selectedActionIndex = 0
            isActionSheetVisible = true
        }
        updatePanelHeight()
    }

    func dismissActionSheet() {
        guard isActionSheetVisible else { return }
        isActionSheetVisible = false
        updatePanelHeight()
    }

    func moveActionSelection(by delta: Int) {
        let actions = currentAvailableActions
        guard !actions.isEmpty else { return }
        let count = actions.count
        let nextIndex = (selectedActionIndex + delta + count) % count
        selectedActionIndex = nextIndex
    }

    // MARK: - Chat 模式内部执行

    private func startChatQuickAI(question: String) -> Task<Void, Never>? {
        guard askQuickAI != nil, chatSession?.isStreaming != true else { return nil }
        if chatSession == nil {
            let modelName = settingsStore.load().quickAIModel.trimmingCharacters(in: .whitespacesAndNewlines)
            chatSession = QuickAISession(question: question, modelName: modelName, mode: .chat)
        } else {
            chatSession?.append(question: question)
        }
        query = ""
        syncActiveSession()
        return streamLastChatTurn()
    }

    private func streamLastChatTurn() -> Task<Void, Never>? {
        guard let askQuickAI, let session = chatSession else { return nil }
        isActionSheetVisible = false
        updatePanelHeight()

        let question = session.lastTurn.question
        let history = session.history
        return quickAIRequest.start { onDelta in
            try await askQuickAI.execute(question: question, history: history, onDelta: onDelta)
        } onCompletion: { [weak self] error in
            guard let self else { return }
            if let error {
                self.chatSession?.lastTurn.state = .failed(LauncherErrorMessage.message(for: error))
            } else {
                self.chatSession?.lastTurn.state = .finished
            }
            self.syncActiveSession()
        }
    }

    private func stopChatQuickAI() {
        guard quickAIRequest.stop() else { return }
        if chatSession?.isStreaming == true {
            chatSession?.lastTurn.state = .finished
            syncActiveSession()
        }
    }

    private func discardChatSession() {
        stopChatQuickAI()
        quickAIRequest.discard()
        chatSession = nil
        if !hasAnyQuickAISession {
            quickAIClosedAt = nil
        }
    }

    // MARK: - Agent 模式内部执行

    private func startAgentTurn(message: String) -> Task<Void, Never>? {
        guard manageAgentSession != nil,
              agentSession?.isStreaming != true,
              agentSession?.pendingApproval == nil,
              agentSession?.isCompacting != true else { return nil }

        let persistedID = resumableAgentSessionID
        let needsHistoryHydration: Bool
        if agentSession == nil {
            agentSession = QuickAISession(
                question: message,
                modelName: "",
                mode: .agent,
                remoteSessionID: persistedID
            )
            needsHistoryHydration = persistedID != nil
        } else {
            if agentSession?.remoteSessionID == nil {
                agentSession?.remoteSessionID = persistedID
            }
            agentSession?.append(question: message)
            needsHistoryHydration = false
        }
        query = ""
        syncActiveSession()
        return streamLastAgentTurn(needsHistoryHydration: needsHistoryHydration)
    }

    private func streamLastAgentTurn(needsHistoryHydration: Bool) -> Task<Void, Never>? {
        guard let manageAgentSession, let currentSession = agentSession else { return nil }
        isActionSheetVisible = false
        updatePanelHeight()

        agentTurnTask?.cancel()
        agentTextBuffer.discard()
        agentReasoningBuffer.discard()
        agentTurnGeneration += 1
        let generation = agentTurnGeneration
        let message = currentSession.lastTurn.question

        let task = Task { [weak self] in
            guard let self else { return }
            do {
                var sessionID = self.agentSession?.remoteSessionID ?? self.resumableAgentSessionID
                var didRecreateExpiredSession = false

                // 1. 若从胶囊续接持久化的 session_id，先无锁拉取历史轮次补在上方，顺便校验会话是否存在。
                if needsHistoryHydration, let existingID = sessionID {
                    do {
                        let detail = try await manageAgentSession.getSession(sessionID: existingID)
                        guard !Task.isCancelled, self.agentTurnGeneration == generation else { return }
                        self.agentSession?.applySessionDetail(detail)
                        let historyTurns = Self.makeHistoryTurns(from: detail.turns)
                        self.agentSession?.prependHistoryTurns(historyTurns)
                        self.syncActiveSession()
                    } catch ApplicationError.agentSessionNotFound {
                        guard !Task.isCancelled, self.agentTurnGeneration == generation else { return }
                        self.clearPersistedAgentSessionID()
                        self.agentSession?.remoteSessionID = nil
                        sessionID = nil
                        didRecreateExpiredSession = true
                    } catch is CancellationError {
                        return
                    } catch {
                        // 仅拉取历史失败时（如临时网络波动）仍交由下方主流程处理或直接报错。
                        throw error
                    }
                }

                // 2. 尚未创建云端会话时懒创建。
                if sessionID == nil {
                    let created = try await manageAgentSession.createSession()
                    guard !Task.isCancelled, self.agentTurnGeneration == generation else { return }
                    sessionID = created.sessionID
                    self.agentSession?.applySessionCreated(created)
                    self.persistAgentSessionID(created.sessionID)
                    if didRecreateExpiredSession {
                        self.agentSession?.notice = String(localized: "原云端会话不存在，已自动开启新会话。")
                    }
                    self.syncActiveSession()
                }

                guard let activeSessionID = sessionID else { return }

                // 3. 发起 SSE 流式对话；若遇到 404 session_not_found（且尚未重试过）则清空旧 ID 自动重建重试 1 次。
                do {
                    try await self.runAgentStream(
                        manageAgentSession: manageAgentSession,
                        sessionID: activeSessionID,
                        message: message,
                        generation: generation
                    )
                } catch ApplicationError.agentSessionNotFound where !didRecreateExpiredSession {
                    guard !Task.isCancelled, self.agentTurnGeneration == generation else { return }
                    self.clearPersistedAgentSessionID()
                    let created = try await manageAgentSession.createSession()
                    guard !Task.isCancelled, self.agentTurnGeneration == generation else { return }
                    self.agentSession?.applySessionCreated(created)
                    self.persistAgentSessionID(created.sessionID)
                    self.agentSession?.notice = String(localized: "原云端会话不存在，已自动开启新会话。")
                    self.syncActiveSession()
                    try await self.runAgentStream(
                        manageAgentSession: manageAgentSession,
                        sessionID: created.sessionID,
                        message: message,
                        generation: generation
                    )
                }

                guard !Task.isCancelled, self.agentTurnGeneration == generation else { return }
                self.agentReasoningBuffer.flush()
                self.agentTextBuffer.flush()
                if self.agentSession?.isStreaming == true {
                    self.agentSession?.lastTurn.state = .finished
                }
                self.agentSession?.pendingApproval = nil
                self.syncActiveSession()
            } catch is CancellationError {
                return
            } catch {
                guard self.agentTurnGeneration == generation else { return }
                self.agentReasoningBuffer.flush()
                self.agentTextBuffer.flush()
                self.agentSession?.pendingApproval = nil
                self.agentSession?.lastTurn.state = .failed(LauncherErrorMessage.message(for: error))
                self.syncActiveSession()
            }

            if self.agentTurnGeneration == generation {
                self.agentTurnTask = nil
            }
        }
        agentTurnTask = task
        return task
    }

    private func runAgentStream(
        manageAgentSession: ManageAgentSession,
        sessionID: String,
        message: String,
        generation: Int
    ) async throws {
        try await manageAgentSession.streamTurn(sessionID: sessionID, message: message) { [weak self] event in
            guard let self, self.agentTurnGeneration == generation else { return }
            self.handleAgentEvent(event)
        }
    }

    private func handleAgentEvent(_ event: AgentStreamEvent) {
        switch event {
        case .turnStart(let sessionID, _, _, let approvalMode):
            agentSession?.recordTurnStart(sessionID: sessionID, approvalMode: approvalMode)
            syncActiveSession()
        case .reasoningDelta(let text):
            agentReasoningBuffer.append(text)
        case .textDelta(let text):
            agentReasoningBuffer.flush()
            agentTextBuffer.append(text)
        case .toolStart(let callID, let toolName, let summary, let prettyJSON):
            agentReasoningBuffer.flush()
            agentTextBuffer.flush()
            agentSession?.recordToolStart(
                callID: callID,
                toolName: toolName,
                argumentsSummary: summary,
                argumentsJSON: prettyJSON
            )
            syncActiveSession()
        case .approvalRequired(let request):
            agentReasoningBuffer.flush()
            agentTextBuffer.flush()
            agentSession?.markToolWaitingApproval(callID: request.callID)
            agentSession?.pendingApproval = QuickAISession.PendingApproval(
                request: request,
                receivedAt: now()
            )
            syncActiveSession()
            if !isPanelPresented {
                let body = request.reason.isEmpty
                    ? String(localized: "工具「\(request.toolName)」等待人工确认，请呼出 OI 处理。")
                    : String(localized: "工具「\(request.toolName)」等待确认：\(request.reason)")
                notifier.notify(title: String(localized: "OIMate 需要确认操作"), body: body)
            }
        case .toolApproval(let approval):
            agentSession?.recordToolApproval(approval)
            syncActiveSession()
        case .toolFinish(let finish):
            agentSession?.recordToolFinish(finish)
            syncActiveSession()
        case .compaction(let compaction):
            agentSession?.lastTurn.compaction = QuickAISession.CompactionNotice(
                status: compaction.status,
                tokensBefore: compaction.tokensBefore,
                tokensAfter: compaction.tokensAfter,
                reason: compaction.reason
            )
            agentSession?.recordAutoCompaction(compaction)
            syncActiveSession()
        case .turnDone(let steps, let stopReason, let usage, let context):
            agentReasoningBuffer.flush()
            agentTextBuffer.flush()
            agentSession?.pendingApproval = nil
            agentSession?.recordTurnDone(
                steps: steps,
                stopReason: stopReason,
                usage: usage,
                context: context
            )
            agentSession?.lastTurn.state = .finished
            syncActiveSession()
        case .turnCancelled:
            agentReasoningBuffer.flush()
            agentTextBuffer.flush()
            agentSession?.markLastTurnCancelled()
            syncActiveSession()
        case .error(_, let message):
            agentReasoningBuffer.flush()
            agentTextBuffer.flush()
            agentSession?.pendingApproval = nil
            agentSession?.lastTurn.state = .failed(LauncherErrorMessage.message(for: ApplicationError.agentRequestFailed(reason: message)))
            syncActiveSession()
        }
    }

    private func cancelAgentTurn(notifyServer: Bool) {
        let wasActive = agentTurnTask != nil || agentSession?.isStreaming == true || agentSession?.pendingApproval != nil
        guard wasActive else { return }
        let sessionID = agentSession?.remoteSessionID
        agentTurnGeneration += 1
        agentTurnTask?.cancel()
        agentTurnTask = nil
        agentReasoningBuffer.flush()
        agentTextBuffer.flush()
        agentSession?.markLastTurnCancelled()
        syncActiveSession()

        if notifyServer, let manageAgentSession, let sessionID {
            Task {
                await manageAgentSession.cancelTurn(sessionID: sessionID)
            }
        }
    }

    private func discardInMemoryAgentSession(notifyServerCancel: Bool = false) {
        if notifyServerCancel {
            cancelAgentTurn(notifyServer: true)
        } else {
            agentTurnGeneration += 1
            agentTurnTask?.cancel()
            agentTurnTask = nil
            agentReasoningBuffer.discard()
            agentTextBuffer.discard()
        }
        agentSessionInfoTask?.cancel()
        agentSessionInfoTask = nil
        isRefreshingAgentSessionInfo = false
        agentSessionInfoError = nil
        agentCompactTask?.cancel()
        agentCompactTask = nil
        agentSession = nil
        if !hasAnyQuickAISession {
            quickAIClosedAt = nil
        }
    }

    private func setQuickAIMode(_ mode: QuickAIMode) {
        let modeChanged = quickAIMode != mode
        quickAIMode = mode
        if manageAgentSession != nil {
            var updated = settingsStore.load()
            if updated.quickAIMode != mode {
                updated.quickAIMode = mode
                settingsStore.save(updated)
            }
        }
        syncActiveSession()
        if modeChanged, quickAISession != nil {
            quickAIRestoreRequest &+= 1
        }
    }

    private func syncActiveSession() {
        let target: QuickAISession? = if isQuickAIModeActive {
            switch quickAIMode {
            case .chat: chatSession
            case .agent: agentSession
            }
        } else {
            nil
        }
        if quickAISession != target {
            quickAISession = target
        }
        updatePanelHeight()
    }

    private var hasAnyQuickAISession: Bool {
        chatSession != nil || agentSession != nil
    }

    private func persistAgentSessionID(_ sessionID: String) {
        guard let manageAgentSession,
              let baseURLKey = manageAgentSession.currentBaseURLKey() else { return }
        var updated = settingsStore.load()
        updated.agentLastSessionID = sessionID
        updated.agentLastSessionBaseURL = baseURLKey
        settingsStore.save(updated)
    }

    private func clearPersistedAgentSessionID() {
        var updated = settingsStore.load()
        guard !updated.agentLastSessionID.isEmpty || !updated.agentLastSessionBaseURL.isEmpty else { return }
        updated.agentLastSessionID = ""
        updated.agentLastSessionBaseURL = ""
        settingsStore.save(updated)
    }

    private static func makeHistoryTurns(from items: [AgentTurnHistoryItem]) -> [QuickAISession.Turn] {
        items.map { item in
            let tools = item.tools.map { tool in
                let status: QuickAISession.ToolCall.Status = switch tool.status {
                case "ok": .ok
                case "denied": .denied
                case "timeout": .timeout
                case "cancelled": .cancelled
                default: tool.isError ? .error : .ok
                }
                return QuickAISession.ToolCall(
                    callID: tool.callID,
                    toolName: tool.toolName,
                    argumentsSummary: "",
                    argumentsJSON: "",
                    status: status,
                    durationMs: tool.durationMs
                )
            }
            return QuickAISession.Turn(
                question: item.userMessage,
                answer: item.assistantMessage,
                state: .finished,
                toolCalls: tools
            )
        }
    }

    private static func compactionMessage(
        status: String,
        tokensBefore: Int,
        tokensAfter: Int,
        reason: String
    ) -> String {
        switch status {
        case "compacted":
            let before = Self.formatTokenCount(tokensBefore)
            let after = Self.formatTokenCount(tokensAfter)
            return String(localized: "已压缩上下文：\(before) → \(after)")
        case "skipped":
            return reason.isEmpty ? String(localized: "历史较短，无需压缩上下文。") : reason
        default:
            return reason.isEmpty
                ? String(localized: "上下文压缩失败，原有历史未受影响。")
                : String(localized: "上下文压缩失败：\(reason)")
        }
    }

    static func formatTokenCount(_ tokens: Int) -> String {
        if tokens >= 1_000_000 {
            let mega = Double(tokens) / 1_000_000.0
            return String(format: "%.2fM", mega)
        }
        if tokens >= 1000 {
            let kilo = Double(tokens) / 1000.0
            return String(format: "%.1fk", kilo)
        }
        return "\(tokens)"
    }

    /// 将模型上下文窗口上限格式化为易读简写（如 `1048576` → `1M`，`131072`/`128000` → `128k`，`200000` → `200k`）。
    static func formatContextWindow(_ tokens: Int) -> String {
        if tokens > 0 && tokens % 1_048_576 == 0 {
            return "\(tokens / 1_048_576)M"
        }
        if tokens > 0 && tokens % 1_000_000 == 0 {
            return "\(tokens / 1_000_000)M"
        }
        if tokens >= 1_000_000 {
            return String(format: "%.1fM", Double(tokens) / 1_000_000.0)
        }
        if tokens >= 16_384 && tokens % 1024 == 0 {
            return "\(tokens / 1024)k"
        }
        if tokens >= 1000 && tokens % 1000 == 0 {
            return "\(tokens / 1000)k"
        }
        return formatTokenCount(tokens)
    }

    /// 上下文窗口占比格式化：小于 10% 且非零时保留 1 位小数（避免大窗口下 `0.65%` 粗略四舍五入），其余显示整数百分比。
    static func formatContextUsagePercent(_ ratio: Double) -> String {
        let clamped = min(max(ratio, 0), 1)
        let percent = clamped * 100
        if percent > 0 && percent < 10 {
            return String(format: "%.1f%%", percent)
        }
        return "\(Int(percent.rounded()))%"
    }

    // MARK: - 打开与检索辅助

    @discardableResult
    private func open(_ file: FileDescriptor) -> Task<Void, Never>? {
        guard let openFile else { return nil }
        return Task { [weak self] in
            do {
                try await openFile.execute(file)
            } catch {
                self?.notifyOpenFailure(error)
            }
        }
    }

    @discardableResult
    private func openExternalURL(_ url: URL) -> Task<Void, Never>? {
        guard let openURL else { return nil }
        return Task { [weak self] in
            do {
                try await openURL.execute(url)
            } catch {
                self?.notifyOpenFailure(error)
            }
        }
    }

    private func notifyOpenFailure(_ error: Error) {
        let notification = LauncherErrorMessage.notification(for: error)
        notifier.notify(title: notification.title, body: notification.body)
    }

    private func refreshSearchResults() {
        isActionSheetVisible = false
        if case .failed = launchState {
            launchState = .idle
        }
        quickQueryResult = quickQueryResolver.resolve(query)
        webURLResult = WebURLResolver.recognize(query)
        schedulePathLookup()
        scheduleFileSearch()
        updateFilteredApps()
        requestListReset()
    }

    private var normalizedQuery: String {
        query.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private var isPathQuery: Bool {
        normalizedQuery.hasPrefix("/") || normalizedQuery.hasPrefix("~")
    }

    private var shouldRefreshAutomatically: Bool {
        if apps.isEmpty { return true }
        if catalogIsDirty { return true }
        guard let lastRefreshedAt else { return true }
        return now().timeIntervalSince(lastRefreshedAt) >= Self.refreshInterval
    }

    private func recordUsage(for application: AppDescriptor) {
        guard settingsStore.load().isUsageRankingEnabled else { return }
        let key = application.usageKey
        let usageStore = self.usageStore
        Task { [weak self] in
            await usageStore.recordLaunch(key: key)
            self?.usageRecords = await usageStore.records()
        }
    }

    private func pruneUsageRecords(keepingKeys: [String]) {
        let usageStore = self.usageStore
        Task { [weak self] in
            await usageStore.prune(keeping: keepingKeys)
            self?.usageRecords = await usageStore.records()
        }
    }

    @discardableResult
    private func updateFilteredApps(preservingSelection: Bool = false) -> Bool {
        let previousSelectionID = preservingSelection ? selectedResult?.id : nil
        let normalizedQuery = self.normalizedQuery
        let effectiveUsage = settingsStore.load().isUsageRankingEnabled ? usageRecords : [:]
        filteredApps = normalizedQuery.isEmpty
            ? apps
            : searchIndex.search(query: normalizedQuery, usage: effectiveUsage, now: now())

        if let previousSelectionID,
           let index = results.firstIndex(where: { $0.id == previousSelectionID }) {
            selectedIndex = index
            updatePanelHeight()
            return true
        }
        isActionSheetVisible = false
        selectedIndex = 0
        updatePanelHeight()
        return false
    }

    private func schedulePathLookup() {
        pathLookupTask?.cancel()
        pathLookupTask = nil
        pathLookupGeneration += 1
        let generation = pathLookupGeneration

        guard isPathQuery, let openFile else {
            pathResult = nil
            return
        }
        let path = normalizedQuery
        pathLookupTask = Task { [weak self] in
            let item = await openFile.item(atPath: path)
            guard let self, self.pathLookupGeneration == generation else { return }
            self.pathLookupTask = nil
            guard item != self.pathResult else { return }
            self.pathResult = item
            self.isActionSheetVisible = false
            self.selectedIndex = 0
            self.updatePanelHeight()
            self.requestListReset()
        }
    }

    private func scheduleFileSearch() {
        fileSearchTask?.cancel()
        fileSearchTask = nil
        fileSearchGeneration += 1
        let generation = fileSearchGeneration

        let normalizedQuery = self.normalizedQuery
        guard let searchFiles,
              settingsStore.load().isFileSearchEnabled,
              !isPathQuery,
              normalizedQuery.count >= fileSearchMinimumQueryLength else {
            if !fileResults.isEmpty { fileResults = [] }
            fileSearchState = .idle
            return
        }

        let stillMatching = fileResults.filter {
            $0.name.range(
                of: normalizedQuery,
                options: [.caseInsensitive, .diacriticInsensitive, .widthInsensitive]
            ) != nil
        }
        if stillMatching.count != fileResults.count { fileResults = stillMatching }
        fileSearchState = .searching
        let debounce = fileSearchDebounce
        fileSearchTask = Task { [weak self] in
            do {
                try await Task.sleep(for: debounce)
                let files = try await searchFiles.execute(query: normalizedQuery)
                guard let self, self.fileSearchGeneration == generation else { return }
                self.fileResults = files
                self.fileSearchState = .loaded
                self.updatePanelHeight()
            } catch is CancellationError {
                guard let self, self.fileSearchGeneration == generation else { return }
                self.fileSearchState = .idle
            } catch {
                guard let self, self.fileSearchGeneration == generation else { return }
                self.fileResults = []
                self.fileSearchState = .loaded
                self.updatePanelHeight()
            }

            if let self, self.fileSearchGeneration == generation {
                self.fileSearchTask = nil
            }
        }
    }

    private func updatePanelHeight() {
        panelHeight = LauncherLayout.totalHeight(
            isExpanded: isExpanded,
            content: isExpanded ? expandedContent : nil
        )
    }

    private func requestListReset() {
        listResetRequest &+= 1
    }
}
