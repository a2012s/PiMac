import Foundation
import PiMacKit

/// 应用级运行时：把 BridgeClient 的事件流翻译成领域层状态。
///
/// 视图层只持有 `AppModel` 与三个领域对象，**不直接持有 socket / Process / Pipe**。
@MainActor
public final class AppModel: ObservableObject {

    // MARK: - 连接

    @Published public private(set) var connection: ConnectionState = .idle
    @Published public private(set) var configuration: BridgeConfiguration?
    @Published public private(set) var bootstrapError: String?
    @Published public private(set) var lastError: String?
    @Published public private(set) var serverMode: String = "unknown"
    @Published public private(set) var serverVersion: String = "—"
    @Published public private(set) var protocolVersion: String = "—"
    @Published public private(set) var isInitialLoadDone = false

    // MARK: - 领域层

    public let sessions = SessionStore()
    public let permissions = PermissionCenter()
    public let workspace = WorkspaceStore()

    // MARK: - 界面态

    @Published public var composerText: String = ""
    /// 正在发送中（防双击重复提交）。
    @Published public var isSendingPrompt: Bool = false
    @Published public var showCommandPalette = false
    @Published public var detailTab: DetailTab = .conversation
    @Published public var sidebarSelection: String?
    @Published public var toast: String?

    public enum DetailTab: String, CaseIterable, Identifiable {
        case conversation
        case changes
        case files

        public var id: String { rawValue }

        public var title: String {
            switch self {
            case .conversation: return "会话"
            case .changes: return "变更"
            case .files: return "文件"
            }
        }

        public var systemImage: String {
            switch self {
            case .conversation: return "bubble.left.and.text.bubble.right"
            case .changes: return "arrow.triangle.branch"
            case .files: return "folder"
            }
        }
    }

    private var bridge: BridgeClient?
    private var http: PiCoreHTTPClient?
    private var eventTask: Task<Void, Never>?
    private var autoPromptTask: Task<Void, Never>?
    private let autoPromptText: String?
    private let exitAfterAutoPrompt: Bool

    public init() {
        let environment = ProcessInfo.processInfo.environment
        let raw = environment["PIMAC_AUTOPROMPT"] ?? ""
        autoPromptText = raw.isEmpty ? nil : raw
        exitAfterAutoPrompt = (environment["PIMAC_EXIT_AFTER_AUTOPROMPT"] ?? "") == "1"
    }

    // MARK: - 启动

    public func bootstrap() async {
        guard bridge == nil else { return }
        do {
            let configuration = try BridgeConfiguration.load()
            self.configuration = configuration
            PiLog.info("配置就绪：base=\(configuration.baseURL.absoluteString) ws=\(configuration.webSocketURL.absoluteString) token=\(configuration.maskedToken)", "app")

            let http = PiCoreHTTPClient(bridge: configuration)
            self.http = http
            workspace.configure(client: http)

            let client = BridgeClient(configuration: .init(bridge: configuration))
            self.bridge = client

            permissions.sendDecision = { [weak self] permissionId, decision in
                await self?.deliver(permissionId: permissionId, decision: decision)
            }

            eventTask = Task { [weak self, client] in
                for await event in client.events {
                    await MainActor.run {
                        self?.handle(event)
                    }
                }
            }

            await client.start()
            await refreshAll()
            bootstrapError = nil
        } catch {
            bootstrapError = WorkspaceStore.describe(error)
            PiLog.error("启动失败：\(bootstrapError ?? "未知错误")", "app")
        }
    }

    public func reconnect() async {
        guard let bridge else { return }
        await bridge.stop(reason: "手动重连")
        self.bridge = nil
        eventTask?.cancel()
        eventTask = nil
        await bootstrap()
    }

    // MARK: - 事件分发

    private func handle(_ event: BridgeEvent) {
        switch event {
        case .stateChanged(let state):
            connection = state
            if case .ready(let mode, let serverVersion, let protocolVersion) = state {
                self.serverMode = mode
                self.serverVersion = serverVersion
                self.protocolVersion = protocolVersion
                Task { await refreshAll() }
                scheduleAutoPromptIfNeeded()
            }

        case .helloAck(let ack):
            serverMode = ack.mode
            serverVersion = ack.serverVersion
            protocolVersion = ack.protocolVersion

        case .streamDelta(let delta):
            sessions.accept(delta)

        case .streamResend(let resend):
            sessions.apply(resend)

        case .turnStarted(let started):
            sessions.startTurn(started)

        case .turnEnded(let ended):
            sessions.finish(ended)
            permissions.closeTurn(turnId: ended.turnId)
            if autoPromptText != nil {
                PiLog.info(
                    "AUTOPROMPT_TURN_ENDED status=\(ended.status) deltas=\(sessions.acceptedDeltaCount) chars=\(sessions.messages.reduce(0) { $0 + $1.text.count }) permissions=\(permissions.cards.count)",
                    "app"
                )
                if exitAfterAutoPrompt {
                    Task {
                        try? await Task.sleep(nanoseconds: 300_000_000)
                        exit(0)
                    }
                }
            }

        case .permissionRequest(let request):
            // on_open 与 deliver 会对同一 permissionId 各发一次 ui.request：只有第一次真正
            // 入列，第二次直接忽略，否则会出现重复作答并触发 UI_REQUEST_CLOSED。
            let alreadyTracked = permissions.cards.contains { $0.request.permissionId == request.permissionId }
            permissions.open(request)
            sessions.attachPermission(request)
            PiLog.info("权限卡入列：\(request.permissionId) kind=\(request.payload.kind)", "app")
            if autoPromptText != nil, !alreadyTracked {
                Task {
                    // 自动化验证用：按最保守默认值作答，模拟用户点确认
                    let decision = Self.conservativeDecision(for: request)
                    PiLog.info("AUTOPROMPT_ANSWER \(request.permissionId) → \(decision.auditLabel)", "app")
                    let failure = await permissions.submit(permissionId: request.permissionId, decision: decision)
                    if let failure {
                        PiLog.warn("权限回传失败：\(failure.code) \(failure.message)", "app")
                    }
                }
            }

        case .messages(let result):
            // 只接受当前会话的转录：get_messages 的返回可能晚于用户切换会话到达，
            // 无条件 loadTranscript 会用旧会话内容整体替换当前会话（表现为会话内容
            // 突然变成别的会话、或已被清空的会话又"回魂"）。
            let target = result.sessionId
            if let target, !target.isEmpty, let current = sessions.sessionId, !current.isEmpty, target != current {
                PiLog.warn("丢弃过期转录：sessionId=\(target) 当前=\(current)", "app")
            } else {
                sessions.loadTranscript(result.messages ?? [], sessionId: target)
            }

        case .sessionChanged(_, let sessionId):
            if !sessionId.isEmpty {
                sessions.switchSession(sessionId)
                workspace.selectedSessionId = sessionId
            }
            Task { await workspace.refreshSessions() }

        case .serverError(let error):
            lastError = "\(error.code)：\(error.message)"

        case .handshakeFailed(let failure):
            lastError = "\(failure.code)：\(failure.message)"

        case .event(let event):
            sessions.applyToolEvent(event)

        case .result, .channelClosed, .unknown:
            break
        }
    }

    public static func conservativeDecision(for request: UiRequest) -> PermissionDecision {
        switch request.payload {
        case .select(let payload):
            let index = payload.options.isEmpty ? 0 : min(max(payload.defaultIndex, 0), payload.options.count - 1)
            return .select(index: index)
        case .confirm(let payload):
            return .confirm(payload.default)
        case .input(let payload):
            return .input(payload.default ?? "")
        case .editor(let payload):
            return .editor(payload.initialText)
        }
    }

    // MARK: - 权限回传

    private func deliver(permissionId: String, decision: PermissionDecision) async -> BridgeFailure? {
        guard let bridge else {
            return BridgeFailure(code: "BRIDGE_NOT_CONNECTED", message: "尚未连接 PiCore。")
        }
        let projectId = permissions.card(for: permissionId)?.request.projectId ?? workspace.selectedProject?.projectId
        do {
            try await bridge.respondPermission(permissionId: permissionId, projectId: projectId, decision: decision)
            return nil
        } catch {
            return (error as? BridgeFailure) ?? BridgeFailure(code: "WS_SEND_FAILED", message: error.localizedDescription)
        }
    }

    /// 用户在权限卡上作答；`decision == nil` 表示用户主动关闭该次确认。
    public func answerPermission(permissionId: String, decision: PermissionDecision?) async -> BridgeFailure? {
        let projectId = permissions.card(for: permissionId)?.request.projectId ?? workspace.selectedProject?.projectId
        guard let decision else {
            permissions.dismiss(permissionId: permissionId)
            if let bridge {
                _ = try? await bridge.cancelPermission(permissionId: permissionId, projectId: projectId)
            }
            return nil
        }
        return await permissions.submit(permissionId: permissionId, decision: decision)
    }

    // MARK: - 数据刷新

    public func refreshAll() async {
        await workspace.refreshProjects()
        await workspace.refreshSessions()
        if let projectId = workspace.selectedProject?.projectId {
            await bridge?.setResumeProject(projectId)
        }
        if detailTab == .changes { await workspace.refreshChanges() }
        if detailTab == .files { await workspace.listFiles(path: "") }
        isInitialLoadDone = true
    }

    public func selectTab(_ tab: DetailTab) {
        detailTab = tab
        Task {
            switch tab {
            case .conversation: break
            case .changes: await workspace.refreshChanges()
            case .files: await workspace.listFiles(path: "")
            }
        }
    }

    public func selectProject(_ project: ProjectRecord) async {
        workspace.selectedProjectId = project.projectId
        await bridge?.setResumeProject(project.projectId)
        sessions.reset()
        await workspace.refreshSessions()
        await workspace.refreshChanges()
    }

    public func addProject(path: String) async {
        guard let project = await workspace.openProject(path: path) else { return }
        await selectProject(project)
        toast = "已登记项目：\(project.displayName)"
    }

    // MARK: - 会话操作

    public func sendPrompt() async {
        // 防重复提交：双击发送按钮、或回车与按钮几乎同时触发时，之前会发两次 prompt
        // （表现为"没点也会自动又提交一次"）。流式中也不允许再发，避免与正在跑的
        // 轮次抢同一个 pi 进程。
        guard !isSendingPrompt, !sessions.isStreaming else { return }
        let text = composerText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { return }
        guard let projectId = workspace.selectedProject?.projectId else {
            toast = "请先在侧边栏选择或登记一个项目。"
            return
        }
        guard let bridge else {
            toast = "尚未连接 PiCore。"
            return
        }
        isSendingPrompt = true
        defer { isSendingPrompt = false }
        composerText = ""
        sessions.appendUserPrompt(text)
        do {
            try await bridge.prompt(projectId: projectId, text: text, sessionId: sessions.sessionId)
        } catch {
            let failure = (error as? BridgeFailure) ?? BridgeFailure(code: "WS_SEND_FAILED", message: error.localizedDescription)
            sessions.failTurn(failure)
            lastError = failure.errorDescription
        }
    }

    public func abortTurn() async {
        guard let projectId = workspace.selectedProject?.projectId, let bridge else { return }
        do {
            try await bridge.abort(projectId: projectId)
        } catch {
            toast = WorkspaceStore.describe(error)
        }
    }

    public func newSession() async {
        guard let projectId = workspace.selectedProject?.projectId, let bridge else { return }
        // 先发请求、成功后再清空：之前先 reset 再请求，一旦 PiCore 侧失败
        // （READ_ONLY_MODE / 超时 / pi 未就绪）本地会话已被清空且无法恢复。
        do {
            try await bridge.newSession(projectId: projectId)
            sessions.reset()
            permissions.clearAll()
            await workspace.refreshSessions()
        } catch {
            toast = WorkspaceStore.describe(error)
        }
    }

    /// 切换到历史会话：先用 `switch_session` 让 PiCore 打开该会话，再用磁盘转录重建界面。
    public func openSession(_ session: SessionSummary) async {
        workspace.selectedSessionId = session.sessionId
        sessions.switchSession(session.sessionId)
        if let projectId = workspace.selectedProject?.projectId {
            _ = try? await bridge?.switchSession(projectId: projectId, sessionId: session.sessionId)
        }
        if let transcript = await workspace.loadTranscript(sessionId: session.sessionId) {
            sessions.loadTranscript(transcript.messages ?? [], sessionId: session.sessionId)
        }
    }

    /// 用 `get_messages` 从 PiCore 侧重建当前会话（权威来源）。
    public func reloadMessages() async {
        guard let projectId = workspace.selectedProject?.projectId, let bridge else { return }
        do {
            try await bridge.getMessages(projectId: projectId, sessionId: sessions.sessionId)
        } catch {
            toast = WorkspaceStore.describe(error)
        }
    }

    // MARK: - 自动化冒烟（PIMAC_AUTOPROMPT）

    private func scheduleAutoPromptIfNeeded() {
        guard let autoPromptText, autoPromptTask == nil else { return }
        autoPromptTask = Task { [weak self] in
            guard let self else { return }
            await self.runAutoPrompt(autoPromptText)
        }
    }

    private func runAutoPrompt(_ text: String) async {
        PiLog.info("AUTOPROMPT_START text=\(text)", "app")

        // 项目必须先在 PiCore 登记，否则 WS 会回 PROJECT_NOT_FOUND
        let envPath = ProcessInfo.processInfo.environment["PIMAC_PROJECT"] ?? FileManager.default.currentDirectoryPath
        if workspace.projects.isEmpty {
            await workspace.openProject(path: envPath)
        }
        guard let projectId = workspace.selectedProject?.projectId else {
            PiLog.error("AUTOPROMPT_ABORT 无可用项目", "app")
            if exitAfterAutoPrompt { exit(2) }
            return
        }
        await bridge?.setResumeProject(projectId)
        PiLog.info("AUTOPROMPT_PROJECT projectId=\(projectId) path=\(envPath)", "app")

        composerText = text
        await sendPrompt()
        PiLog.info("AUTOPROMPT_SENT", "app")

        // 等待轮次结束（或 30s 超时）
        let deadline = Date().addingTimeInterval(30)
        while Date() < deadline {
            if !sessions.isStreaming, sessions.acceptedDeltaCount > 0 {
                let chars = sessions.messages.reduce(0) { $0 + $1.text.count }
                PiLog.info(
                    "AUTOPROMPT_DONE deltas=\(sessions.acceptedDeltaCount) messages=\(sessions.messages.count) chars=\(chars) permissions=\(permissions.cards.count)",
                    "app"
                )
                if exitAfterAutoPrompt {
                    try? await Task.sleep(nanoseconds: 300_000_000)
                    exit(0)
                }
                return
            }
            try? await Task.sleep(nanoseconds: 200_000_000)
        }
        PiLog.warn("AUTOPROMPT_TIMEOUT deltas=\(sessions.acceptedDeltaCount)", "app")
        if exitAfterAutoPrompt { exit(3) }
    }
}
