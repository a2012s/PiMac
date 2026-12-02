import Foundation

/// 工作区状态（项目 / 会话列表 / Changes / Files 浏览）。
///
/// 所有数据都来自 PiCore HTTP 接口，客户端不做本地索引，也不缓存磁盘内容。
/// 只读约束：这里没有任何写文件、删工作区文件、执行命令的方法。会话操作
/// （重命名 / 导出 / 压缩 / 删除 / 分叉 / 分享）只作用于会话元数据与会话文件，
/// 且全部委托给 PiCore，客户端不直接碰磁盘。
@MainActor
public final class WorkspaceStore: ObservableObject {

    public enum LoadState: Equatable, Sendable {
        case idle
        case loading
        case loaded
        case failed(String)

        public var isLoading: Bool { self == .loading }
        public var errorText: String? {
            if case .failed(let message) = self { return message }
            return nil
        }
    }

    @Published public private(set) var projects: [ProjectRecord] = []
    @Published public private(set) var sessions: [SessionSummary] = []
    @Published public private(set) var sessionsRoot: String?
    @Published public private(set) var changes: [GitChange] = []
    @Published public private(set) var entries: [FileEntry] = []
    @Published public private(set) var currentPath: String = ""
    @Published public private(set) var openFile: OpenFile?
    @Published public private(set) var selectedDiff: GitDiffPayload?

    @Published public private(set) var projectsState: LoadState = .idle
    @Published public private(set) var sessionsState: LoadState = .idle
    @Published public private(set) var changesState: LoadState = .idle
    @Published public private(set) var filesState: LoadState = .idle

    @Published public var selectedProjectId: String? {
        didSet {
            guard oldValue != selectedProjectId else { return }
            openFile = nil
            selectedDiff = nil
            entries = []
            changes = []
            currentPath = ""
        }
    }

    @Published public var selectedSessionId: String?

    public struct OpenFile: Sendable, Equatable {
        public let path: String
        public let mimeType: String
        public let text: String?
        public let byteCount: Int

        public var isBinary: Bool { text == nil }
    }

    private var client: PiCoreHTTPClient?

    public init() {}

    public var selectedProject: ProjectRecord? {
        guard let selectedProjectId else { return projects.first }
        return projects.first { $0.projectId == selectedProjectId } ?? projects.first
    }

    /// 连接就绪后注入 HTTP 客户端（token 可能是刚读到的）。
    public func configure(client: PiCoreHTTPClient) {
        self.client = client
    }

    private func requireClient() throws -> PiCoreHTTPClient {
        guard let client else {
            throw BridgeFailure(code: "BRIDGE_NOT_CONNECTED", message: "尚未配置 PiCore 连接。")
        }
        return client
    }

    // MARK: - 项目

    public func refreshProjects() async {
        projectsState = .loading
        do {
            let client = try requireClient()
            let items = try await client.projects()
            projects = items
            if selectedProjectId == nil { selectedProjectId = items.first?.projectId }
            projectsState = .loaded
        } catch {
            projectsState = .failed(Self.describe(error))
        }
    }

    /// 登记（打开）一个本地项目目录。WS 侧 prompt 前必须先完成登记。
    @discardableResult
    public func openProject(path: String) async -> ProjectRecord? {
        projectsState = .loading
        do {
            let client = try requireClient()
            let project = try await client.openProject(path: path)
            if let index = projects.firstIndex(where: { $0.projectId == project.projectId }) {
                projects[index] = project
            } else {
                projects.append(project)
            }
            selectedProjectId = project.projectId
            projectsState = .loaded
            return project
        } catch {
            projectsState = .failed(Self.describe(error))
            return nil
        }
    }

    public func removeProjectLocally(projectId: String) {
        projects.removeAll { $0.projectId == projectId }
        if selectedProjectId == projectId {
            selectedProjectId = projects.first?.projectId
        }
    }

    // MARK: - 会话

    public func refreshSessions() async {
        sessionsState = .loading
        do {
            let client = try requireClient()
            let result = try await client.sessions()
            sessions = result.items
            sessionsRoot = result.root
            if selectedSessionId == nil { selectedSessionId = result.items.first?.sessionId }
            sessionsState = .loaded
        } catch {
            sessionsState = .failed(Self.describe(error))
        }
    }

    public func loadTranscript(sessionId: String, limit: Int = 500) async -> TranscriptPayload? {
        do {
            let client = try requireClient()
            return try await client.transcript(sessionId: sessionId, limit: limit)
        } catch {
            sessionsState = .failed(Self.describe(error))
            return nil
        }
    }

    // MARK: - Changes

    public func refreshChanges() async {
        guard let project = selectedProject else { return }
        changesState = .loading
        do {
            let client = try requireClient()
            changes = try await client.changes(projectId: project.projectId)
            changesState = .loaded
        } catch {
            changesState = .failed(Self.describe(error))
        }
    }

    public func loadDiff(path: String?, staged: Bool = false) async {
        guard let project = selectedProject else { return }
        do {
            let client = try requireClient()
            selectedDiff = try await client.diff(projectId: project.projectId, path: path, staged: staged)
        } catch {
            changesState = .failed(Self.describe(error))
        }
    }

    // MARK: - Files（只读浏览）

    public func listFiles(path: String = "") async {
        guard let project = selectedProject else { return }
        filesState = .loading
        do {
            let client = try requireClient()
            let payload = try await client.listFiles(projectId: project.projectId, path: path)
            entries = (payload.entries ?? []).sorted { lhs, rhs in
                if lhs.isDirectory != rhs.isDirectory { return lhs.isDirectory }
                return lhs.name.localizedStandardCompare(rhs.name) == .orderedAscending
            }
            currentPath = payload.path ?? path
            filesState = .loaded
        } catch {
            filesState = .failed(Self.describe(error))
        }
    }

    public func enterDirectory(_ entry: FileEntry) async {
        guard entry.isDirectory else {
            await openFile(entry)
            return
        }
        await listFiles(path: entry.path)
    }

    public func goUp() async {
        guard !currentPath.isEmpty else { return }
        var components = currentPath.split(separator: "/").map(String.init)
        if !components.isEmpty { components.removeLast() }
        await listFiles(path: components.joined(separator: "/"))
    }

    public func openFile(_ entry: FileEntry) async {
        await openFile(path: entry.path)
    }

    public func openFile(path: String) async {
        guard let project = selectedProject else { return }
        do {
            let client = try requireClient()
            let content = try await client.fileContent(projectId: project.projectId, path: path)
            openFile = OpenFile(
                path: content.path,
                mimeType: content.mimeType,
                text: content.isImage ? nil : content.text,
                byteCount: content.data.count
            )
        } catch {
            filesState = .failed(Self.describe(error))
        }
    }

    public func closeFile() {
        openFile = nil
    }

    // MARK: - 会话操作（右键菜单一期）
    //
    // 统一约定：返回 `nil` 表示失败，失败原因写进 `lastSessionActionError`，
    // 由 UI 决定用 toast 还是 alert 呈现；成功路径自己刷新会话列表。

    /// 会话操作进行中的标记（用于菜单项显示进度并防重复点击）。
    @Published public private(set) var sessionActionInFlight: String?
    @Published public private(set) var lastSessionActionError: String?

    public var isSessionActionBusy: Bool { sessionActionInFlight != nil }

    private func beginSessionAction(_ label: String) throws -> PiCoreHTTPClient {
        let client = try requireClient()
        sessionActionInFlight = label
        lastSessionActionError = nil
        return client
    }

    private func endSessionAction() {
        sessionActionInFlight = nil
    }

    @discardableResult
    private func runSessionAction<T>(_ label: String, _ body: (PiCoreHTTPClient) async throws -> T) async -> T? {
        do {
            let client = try beginSessionAction(label)
            defer { endSessionAction() }
            return try await body(client)
        } catch {
            lastSessionActionError = Self.describe(error)
            return nil
        }
    }

    public func clearSessionActionError() {
        lastSessionActionError = nil
    }

    /// 重命名当前会话（只对活动会话有效）。
    @discardableResult
    public func renameSession(sessionId: String, name: String) async -> Bool {
        let result: SessionRenameResult? = await runSessionAction("重命名") { client in
            try await client.renameSession(sessionId: sessionId, name: name)
        }
        guard result != nil else { return false }
        await refreshSessions()
        return true
    }

    /// 导出为 HTML。返回落盘路径；失败返回 nil。
    public func exportSession(sessionId: String, path: String? = nil) async -> String? {
        let result: SessionExportResult? = await runSessionAction("导出") { client in
            try await client.exportSession(sessionId: sessionId, path: path)
        }
        guard let path = result?.path, !path.isEmpty else {
            if result != nil { lastSessionActionError = "导出完成但没有返回文件路径。" }
            return nil
        }
        return path
    }

    public func sessionStats(sessionId: String) async -> SessionStats? {
        let result: SessionStatsResult? = await runSessionAction("统计") { client in
            try await client.sessionStats(sessionId: sessionId)
        }
        return result?.stats
    }

    /// 分叉：成功后 PiCore 已切到新会话，这里同步刷新列表并返回新会话 ID。
    public func forkSession(sessionId: String, entryId: String) async -> String? {
        let result: SessionBranchResult? = await runSessionAction("分叉") { client in
            try await client.forkSession(sessionId: sessionId, entryId: entryId)
        }
        guard let result else { return nil }
        if result.cancelled == true { return nil }
        await refreshSessions()
        if let newId = result.sessionId {
            selectedSessionId = newId
            return newId
        }
        return nil
    }

    /// 克隆：整段会话复制为新会话。
    public func cloneSession(sessionId: String) async -> String? {
        let result: SessionBranchResult? = await runSessionAction("克隆") { client in
            try await client.cloneSession(sessionId: sessionId)
        }
        guard let result, result.cancelled != true else { return nil }
        await refreshSessions()
        if let newId = result.sessionId {
            selectedSessionId = newId
            return newId
        }
        return nil
    }

    /// 会话条目树（只读，任何会话都能查）。
    public func sessionTree(sessionId: String) async -> SessionTreePayload? {
        await runSessionAction("读取条目树") { client in
            try await client.sessionTree(sessionId: sessionId)
        }
    }

    /// 删除：服务端把会话文件移进回收站，不物理删除。
    @discardableResult
    public func deleteSession(sessionId: String) async -> Bool {
        let ok: Bool? = await runSessionAction("删除") { client in
            try await client.deleteSession(sessionId: sessionId)
            return true
        }
        guard ok == true else { return false }
        if selectedSessionId == sessionId { selectedSessionId = nil }
        await refreshSessions()
        return true
    }

    // MARK: - 会话回收站（`_trash`：只读 + 清理）
    //
    // 与「会话操作」分开维护状态：回收站不针对某个会话，也不该被会话菜单的忙碌标记卡住。
    // 唯一会动磁盘的路径是 `collectTrash()`，且必须先用 `previewTrashCollect()` 拿预览，
    // 由界面二次确认后才允许真删。

    @Published public private(set) var trashEntries: [TrashEntry] = []
    @Published public private(set) var trashStats: TrashStats?
    @Published public private(set) var trashState: LoadState = .idle
    /// 最近一次 dryRun 预览（真删按钮据此解锁；真删成功后清空）。
    @Published public private(set) var trashPreview: TrashCollectResult?
    /// 最近一次真删结果（用于界面回执）。
    @Published public private(set) var trashLastCollect: TrashCollectResult?
    @Published public private(set) var trashInFlight: Bool = false
    @Published public private(set) var lastTrashError: String?

    public var isTrashBusy: Bool { trashInFlight }

    /// 拉取回收站快照。条目按 mtime 升序（最旧在前），与后端「先删最旧」的规则一致。
    public func refreshTrash() async {
        trashState = .loading
        do {
            let client = try requireClient()
            let payload = try await client.trash()
            trashEntries = (payload.items ?? []).sorted {
                ($0.updatedAt ?? 0, $0.path) < ($1.updatedAt ?? 0, $1.path)
            }
            trashStats = payload.stats
            trashState = .loaded
        } catch {
            trashState = .failed(Self.describe(error))
        }
    }

    /// dryRun 预览：只回报「将删哪些」，磁盘无变化。
    @discardableResult
    public func previewTrashCollect() async -> TrashCollectResult? {
        let result = await runTrashAction { client in
            try await client.collectTrash(dryRun: true)
        }
        guard let result else { return nil }
        // 预览不是真删，旧的完成回执要清掉，免得界面同时显示两条结论。
        trashLastCollect = nil
        trashPreview = result
        return result
    }

    /// 真删（`dryRun: false`）。只清 `_trash` 内的文件，活动会话不受影响。
    @discardableResult
    public func collectTrash() async -> TrashCollectResult? {
        let result = await runTrashAction { client in
            try await client.collectTrash(dryRun: false)
        }
        guard let result else { return nil }
        trashPreview = nil
        trashLastCollect = result
        if let stats = result.stats { trashStats = stats }
        await refreshTrash()
        return result
    }

    /// 清掉预览 / 回执 / 错误（关窗或手动刷新时调用）。
    public func clearTrashFeedback() {
        trashPreview = nil
        trashLastCollect = nil
        lastTrashError = nil
    }

    private func runTrashAction(_ body: (PiCoreHTTPClient) async throws -> TrashCollectResult) async -> TrashCollectResult? {
        guard !trashInFlight else { return nil }
        trashInFlight = true
        lastTrashError = nil
        defer { trashInFlight = false }
        do {
            let client = try requireClient()
            return try await body(client)
        } catch {
            lastTrashError = Self.describe(error)
            return nil
        }
    }

    // MARK: - 工具

    public static func describe(_ error: Error) -> String {
        if let failure = error as? BridgeFailure {
            return "\(failure.code)：\(failure.message)"
        }
        return error.localizedDescription
    }
}
