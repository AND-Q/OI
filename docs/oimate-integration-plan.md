# OIMate 云端 Agent 接入 OI Quick AI 设计方案

> 本文档记录 OI 启动器接入云端个人 Agent（OIMate）的最终对齐方案，作为实现、走查与后续迭代的依据。
> OIMate 服务端接口参考：`/Users/sthy/Code/OIMate/docs/api.md`、`/Users/sthy/Code/OIMate/docs/openapi.json`（只读参考，不修改服务端）。

---

## 一、目标概述

在 OI 现有 Quick AI 能力之上，增加 **Chat 模式（直连大模型极速问答，保留原行为）** 与 **Agent 模式（连接云端 OIMate 服务）** 双模式切换能力，并在 `640 × 458 pt` 紧凑启动器面板内原生支持：
- 云端会话持久化与 Prefix Cache 复用
- `oi` 渠道历史会话列表切换与 `/compact` 上下文压缩
- 实时工具调用进度（完成后自动折叠）与思考过程可折叠展示
- 底部停靠人工审批卡片（含倒计时、快捷键防误触与后台系统通知提醒）
- 完整的错误容错与两段式取消机制

---

## 二、核心设计决策

### 1. 入口与模式切换
- **固定三态 `Tab` 循环**：`搜索 → Chat → Agent → 搜索`（不改变顺序）。
- **展开态直切**：在 Quick AI 展开态支持通过 **`⇧Tab`** 或点击顶部标题栏切换控件在 `Chat ↔ Agent` 间直接切换；点击标题栏左侧 `‹` 直接返回搜索。
- **胶囊态入口**：未提问的 `640 × 57` 胶囊空输入时右侧放置纯文字紧凑 `Chat | Agent` 分段切换控件与历史图标（开始输入后自动隐藏）；左侧图标随模式切换（搜索为放大镜，Chat 为 `sparkles`，Agent 为 `brain.head.profile`）。
- **模式记忆**：记住上次离开 Quick AI 时选中的模式并持久化到 `AppSettings`；若未配置 OIMate，仍允许切换到 Agent 模式并在提问时给出明确的配置引导错误卡片。
- **双模式独立会话**：Chat 与 Agent 各自维护独立会话状态，切换模式时不销毁另一边内容，后台流式输出互不中断。

### 2. 会话生命周期
- **Chat 模式**：保持现行规则不变（收起后内存保留 5 分钟，超时或重启后清空；`Esc` 与复制并关闭结束本次对话）。
- **Agent 模式**：
  - **懒创建 + 持久化 `session_id`**：首次发消息时调 `POST /v1/sessions`（`mode: "agent", channel: "oi"`, 按设置附带 `approval_mode`），将 `session_id` 持久化到 `UserDefaults` 并与当前 OIMate BaseURL 绑定（修改服务地址后旧 `session_id` 自动失效）。
  - **恢复规则**：
    - 面板收起 **5 分钟内**再次呼出：直接回到收起前停留的模式与对话。
    - **超过 5 分钟或重启 OI 后**，按 `Tab` 切入 Agent：保持紧凑胶囊态，占位文案提示「继续上次会话，按回车发送（⌘N 新对话）」；发消息时立即展开并自动复用持久化 `session_id`（同时按需同步云端历史轮次）。
  - **新建会话**：按 **`⌘N`** 或点标题栏「新对话」清空当前持久化 `session_id` 与本地对话，回到 Agent 胶囊态。
- **云端历史会话列表（仅 `oi` 渠道）**：
  - 胶囊态与展开态标题栏提供轻量「历史会话」按钮，点击弹出 Popover 调用 `GET /v1/sessions?channel=oi&limit=20` 列出近期会话摘要与更新时间；
  - 点选任意会话调用 `GET /v1/sessions/{id}` 加载历史轮次与工具摘要，切换为当前持久化 `session_id` 继续对话。
- **上下文压缩（`/compact`）**：
  - 自动消费 SSE `compaction` 事件，在对话流中插入一行轻提示（如 `已自动压缩上下文：18.2k → 3.1k`）；
  - 手动压缩支持在 Agent 输入框输入 `/compact` 回车，或在历史/更多菜单中点击「压缩上下文」，调用 `POST /v1/sessions/{id}/compact` 并展示压缩结果提示。

### 3. `640 × 458` 紧凑面板的工具进度 / 审批 UI
面板展开后顶部标题栏 `44pt`、分隔线 `1pt`、底部追问框 `58pt`，中间可视滚动区约 `355pt × 596pt`。
- **工具执行进度**：
  - **执行中**：正文上方实时显示紧凑工具步骤列表，运行中的条目显示小进度指示器、工具名与单行关键参数摘要（如 `shell · git status`），已完成条目显示状态图标、工具名与耗时（点击可展开参数与 400 字裁剪 `preview`，子代理工具显示 `subagent_label` / `subagent_steps`）。
  - **轮次完成后**：当本轮工具调用数 ≥ 2 时，自动折叠为单行汇总胶囊（如 `已调用 3 个工具 · 1.4s ▸`），点击可重新展开明细，将垂直空间优先留给 Markdown 正文。
- **思考过程（`reasoning_delta`）**：
  - 收到 `reasoning_delta` 时显示单行浅色可折叠条「正在思考…」（点击可展开查看思考文本）；
  - 当正文 `text_delta` 开始输出或本轮结束时，自动折叠为「思考过程 ▸」。
- **人工审批（`approval_required`）**：
  - 底部固定停靠在追问框正上方（不受正文滚动位置影响），展示：警示图标 + 工具名 + 倒计时（基于 `timeout_s`）、`reason` / `reviewer_reason`、关键参数预览（可点开完整 JSON）、以及「允许（⌘↩）」与「拒绝（⌘⌫）」按钮；
  - 面板处于收起状态时收到 `approval_required`，通过 `UserNotifying` 发送系统通知（例如「OIMate 需要确认操作：shell」），防止 180 秒静默超时被拒。

### 4. 设置页布局与存储
- **侧边栏结构**：保持原有 5 项分类不变，在「Quick AI」页内拆为两个 Section（对齐「划词翻译」的多 Section 风格）：
  1. **Chat 模式（直连大模型）**：保留现有接口地址、模型、思考强度、API Key、获取模型 / 测试连接。
  2. **Agent 模式（OIMate）**：
     - 服务地址（复用 `AIEndpointConfiguration.baseURL` 协议补全与 `isPlaintextOverPublicNetwork` 公网 HTTP 明文警告）
     - API Token（`SecureField`，存于 `KeychainAPIKeyStore` 新增独立账户 `oimate.apiToken`，无 `initialValueAccount`，与 Chat / 翻译密钥完全隔离）
     - 审批模式（`Picker`：`跟随服务端` / `自动审批` / `手动确认`）
     - `测试连接`（调用 `GET /v1/health`，成功后显示云端模型名、可用工具数与默认审批模式）
- 同步更新 `SettingsCategory.quickAI.itemNames`，确保侧边栏搜索「Agent」「OIMate」「Token」「审批」「Chat」均可匹配。

### 5. 错误与取消处理
- **两段式 `Esc`（Agent 模式）**：
  - Agent 正在运行/输出/等待审批时，按第一次 `Esc` → 显式调用 `POST /v1/sessions/{id}/cancel` 并中断本地 SSE 任务，**留在面板内**（保留已到达的工具步骤与正文，输入框立即可用来追问纠偏）；
  - 空闲时按 `Esc` → 仅收起面板（保留持久化 `session_id`）。
- **审批防误触与 `Enter` 行为**：
  - 存在挂起审批时，禁用裸 `Enter` 批准，仅支持 **`⌘↩` 或点击「允许」按钮**批准，**`⌘⌫` 或点击「拒绝」按钮**拒绝；
  - Agent 空闲且输入框为空时按 `Enter`：复制最后一条可见回答并关闭面板（**不销毁云端 `session_id`**）；若最后一轮失败或无可见回答，按 `Enter` 重试本轮。
- **服务端异常容错**：
  - 未配置地址或 Token：提示前往「设置… → Quick AI」填写 OIMate 服务地址与 API Token；
  - `401 unauthorized`：提示 OIMate API Token 无效或已失效；
  - `404 session_not_found`：自动清除本地失效 `session_id`，静默新建会话并自动重试发送本轮（最多 1 次，附轻提示）；
  - `409 session_busy` / `409 session_locked`、`500 session_corrupted`：淡红卡片清晰提示原因，可按 `Enter` 重试或 `⌘N` 开启新对话；
  - `404 approval_not_found` / `409 approval_already_resolved`：温和收起审批条并展示状态轻提示，不打断会话。

---

## 三、交互与数据流程图

### 1. 模式切换与会话状态流转

```mermaid
flowchart TD
    Search["搜索模式 (640x57 胶囊)"] -->|"Tab"| ChatCapsule["Quick AI · Chat 胶囊"]
    ChatCapsule -->|"Tab"| AgentCapsule["Quick AI · Agent 胶囊 (有旧 session_id 时提示续聊)"]
    AgentCapsule -->|"Tab"| Search

    ChatCapsule -->|"Shift+Tab 或点击"| AgentCapsule
    AgentCapsule -->|"Shift+Tab 或点击"| ChatCapsule
    ChatCapsule -->|"Esc"| Search
    AgentCapsule -->|"Esc"| Search

    ChatCapsule -->|"回车提问"| ChatExpanded["Chat 展开态 (640x458)"]
    AgentCapsule -->|"点历史图标选会话"| LoadHistory["GET /v1/sessions/{id}"]
    LoadHistory --> AgentExpanded["Agent 展开态 (640x458)"]
    AgentCapsule -->|"回车提问"| AgentResolve{"已有持久化 session_id?"}

    AgentResolve -->|"否"| CreateSession["POST /v1/sessions (agent, oi)"]
    CreateSession --> StreamTurn["POST /v1/sessions/{id}/turns (SSE)"]
    AgentResolve -->|"是 (必要时并发补齐历史)"| StreamTurn
    StreamTurn --> AgentExpanded

    ChatExpanded <-->|"Shift+Tab 或点击切换 (会话独立保留)"| AgentExpanded
    ChatExpanded -->|"Tab"| AgentExpanded
    AgentExpanded -->|"Tab"| Search
    ChatExpanded -->|"点击返回图标"| Search
    AgentExpanded -->|"点击返回图标"| Search

    AgentExpanded -->|"运行中按 Esc"| CancelTurn["POST /cancel + 停 SSE (留在面板)"]
    CancelTurn --> AgentExpanded
    AgentExpanded -->|"空闲按 Esc 或快捷键"| HideKeep["收起面板 (持久化 session_id, 运行中后台继续)"]
    AgentExpanded -->|"空闲无草稿 Enter"| CopyHide["复制最后回答并收起 (保留云端会话)"]
    AgentExpanded -->|"Cmd+N"| ClearSession["清空当前 session_id 回到 Agent 胶囊"]
    AgentExpanded -->|"输入 /compact 或菜单"| Compact["POST /v1/sessions/{id}/compact"]
    Compact --> AgentExpanded
```

### 2. Agent 单轮执行、审批与异常恢复时序

```mermaid
sequenceDiagram
    participant U as 用户 / OI 面板
    participant VM as LauncherViewModel
    participant C as OIMateClient
    participant S as 云端 OIMate API

    U->>VM: Agent 发送消息
    alt 无有效 session_id
        VM->>C: createSession(mode: agent, channel: oi, approval_mode)
        C->>S: POST /v1/sessions
        S-->>C: 201 {session_id, model, approval_mode}
        VM->>VM: 持久化 session_id (绑定 BaseURL)
    end

    VM->>C: streamTurn(session_id, message, approval_mode)
    C->>S: POST /v1/sessions/{id}/turns (SSE)

    alt 404 session_not_found
        S-->>C: 404 session_not_found
        VM->>VM: 清除失效 session_id 并给出轻提示
        VM->>C: 重建会话并自动重试一次
    else 401 / 409 / 500
        S-->>C: ErrorResponse {error: {code, message}}
        VM->>U: 展示淡红错误卡片 (支持 Enter 重试或 Cmd+N 新对话)
    else 200 text/event-stream
        S-->>C: event: turn_start
        loop SSE 事件流 (忽略 : ping 心跳)
            S-->>C: reasoning_delta / tool_start / tool_finish / compaction
            VM->>U: 更新可折叠思考条、紧凑工具列表、压缩轻提示
            opt 收到 approval_required
                S-->>C: event: approval_required (apr_xxx, timeout_s)
                VM->>U: 底部固定审批条 (若面板已收起则发系统通知)
                U->>VM: 点击或按 Cmd+Return 允许 / Cmd+Delete 拒绝
                VM->>C: submitApproval(session_id, apr_xxx, approved)
                C->>S: POST /v1/sessions/{id}/approvals/apr_xxx
                S-->>C: 200 accepted (或 404/409 温和收起审批条)
                S-->>C: event: tool_approval
            end
            S-->>C: event: text_delta
            VM->>U: 50ms 缓冲刷新 Markdown 正文
        end
        S-->>C: event: turn_done / turn_cancelled / error
        VM->>U: 轮次收尾 (思考收起; 工具数 >= 2 自动折叠为汇总)
    end
```

---

## 四、分层架构与文件规划

严格遵循 OI 的单 App Target 分层依赖规范与 Swift 6 完整严格并发检查：

1. **Domain 层（Foundation-only, `Sendable`）**
   - `Domain/Models/QuickAIMode.swift`：`QuickAIMode`（`chat` / `agent`）、`AgentApprovalPreference`（`serverDefault` / `auto` / `manual`）
   - `Domain/Models/AgentModels.swift`：`AgentHealth`、`AgentTokenUsage`、`AgentSessionSummary`、`AgentSessionCreated`、`AgentTurnHistoryItem`、`AgentTurnToolSummary`、`AgentSessionDetail`、`AgentCompactResult`、`AgentApprovalRequest`、`AgentToolFinish`、`AgentCompactionNotice`、`AgentStreamEvent`

2. **Application 层**
   - `Application/Ports/AgentServicing.swift`：云端 Agent 通信契约（`AgentConfiguration`、`AgentServicing`、`AgentServiceError`）
   - `Application/Ports/AppSettingsStoring.swift`：扩展 `AppSettings`（`quickAIMode`、`agentBaseURL`、`agentApprovalPreference`、`agentLastSessionID`、`agentLastSessionBaseURL`）
   - `Application/Errors/ApplicationError.swift`：新增 `agentNotConfigured`、`agentRequestFailed(reason:)`、`agentSessionNotFound`、`agentSessionBusy(reason:)`
   - `Application/UseCases/AgentUseCases.swift`：`CheckAgentHealth`、`ManageAgentSession`（列出会话、创建会话、获取详情、压缩上下文、取消轮次、提交审批、流式发消息）

3. **Infrastructure 层**
   - `Infrastructure/AI/OIMateClient.swift`：实现 `AgentServicing`，严格解析 `event:` + `data:` SSE 帧与 `: ping` 保活、统一 `ErrorResponse` 映射
   - `Infrastructure/AI/KeychainAPIKeyStore.swift`：新增 `oimateAccount = "oimate.apiToken"`
   - `Infrastructure/Settings/UserDefaultsAppSettingsStore.swift`：读写新增的 Agent 设置与会话持久化字段

4. **Features & UI 层**
   - `Features/Launcher/LauncherState.swift`：扩展 `QuickAISession` / `Turn`（支持工具调用列表、思考过程、压缩提示、审批挂起状态、模式标识与云端 `sessionID`）
   - `Features/Launcher/LauncherViewModel.swift`：支持三态循环、`⇧Tab` 切换、独立持有 Chat 与 Agent 会话、后台流式并行不互扰、持久化会话恢复/历史加载、审批提交与后台系统通知、`/compact`、两段式取消与 404 自动重建重试
   - `Features/Launcher/LauncherErrorMessage.swift`：补充 Agent 错误文案
   - `Features/Launcher/QuickAIAnswerView.swift`：渲染可折叠思考条、紧凑工具进度与自动折叠汇总、压缩轻提示、底部固定停靠审批卡片（带倒计时与完整参数展开）
   - `UI/Panel/LauncherView.swift`、`UI/Panel/LauncherSearchInput.swift`、`UI/Panel/LauncherPanelController.swift`：胶囊与标题栏双模式切换控件、历史会话弹出列表与压缩菜单项、三态 `Tab` / `⇧Tab` / 两段式 `Esc` / `⌘↩` & `⌘⌫` 审批快捷键
   - `Features/Settings/SettingsCategory.swift`、`Features/Settings/SettingsViewModel.swift`、`UI/Settings/SettingsView.swift`、`UI/Settings/SettingsWindowController.swift`：Quick AI 页拆分为 Chat 与 Agent 两个 Section、OIMate Token 读写保存与 `GET /v1/health` 测试连接
   - `App/AppDependencies.swift`：组装 `OIMateClient` 与 `oimateKeyStore`

5. **工程与本地化**
   - `Localizable.xcstrings`：补充所有新增界面文字的 `en` 与 `zh-Hans` 译文
   - `OI.xcodeproj/project.pbxproj`：注册所有新增 Swift 文件的 `PBXFileReference`、`PBXBuildFile`、`PBXGroup` 与 `Sources` 构建阶段
