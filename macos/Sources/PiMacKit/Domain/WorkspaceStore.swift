import Foundation

/// 工作区状态（项目 / 会话列表 / Changes / Files 只读浏览）。
///
/// 所有数据都来自 PiCore HTTP 接口，客户端不做本地索引，也不缓存磁盘内容。
/// 只读约束：这里没有任何写文件、删文件、执行命令的方法。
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

    // MARK: - 工具

    public static func describe(_ error: Error) -> String {
        if let failure = error as? BridgeFailure {
            return "\(failure.code)：\(failure.message)"
        }
        return error.localizedDescription
    }
}
