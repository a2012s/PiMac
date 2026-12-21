import AppKit
import PiMacKit
import SwiftUI

/// 三段式外壳：侧边栏（项目 / 会话）+ 详情（会话 / 变更 / 文件）。
struct RootView: View {
    @EnvironmentObject private var model: AppModel

    var body: some View {
        NavigationSplitView {
            SidebarView()
                .navigationSplitViewColumnWidth(min: 240, ideal: 286, max: 380)
        } detail: {
            DetailView()
        }
        .sheet(isPresented: $model.showCommandPalette) {
            CommandPaletteView()
                .environmentObject(model)
        }
        .sheet(isPresented: $model.showSettings) {
            SettingsView()
                .environmentObject(model)
        }
        .overlay(alignment: .top) {
            if let toast = model.toast {
                Text(toast)
                    .font(.callout)
                    .padding(.horizontal, 14)
                    .padding(.vertical, 8)
                    .background(.regularMaterial, in: Capsule())
                    .padding(.top, 12)
                    .transition(.move(edge: .top).combined(with: .opacity))
                    .task {
                        try? await Task.sleep(nanoseconds: 2_600_000_000)
                        model.toast = nil
                    }
            }
        }
    }
}

// MARK: - 侧边栏

struct SidebarView: View {
    @EnvironmentObject private var model: AppModel
    @Environment(\.openWindow) private var openWindow

    // 会话右键菜单的弹窗状态都放在这一层：菜单项本身只负责置位。
    @State private var renameTarget: SessionSummary?
    @State private var renameDraft = ""
    @State private var statsTarget: SessionStatsPayload?
    @State private var forkTarget: SessionSummary?
    @State private var forkCandidates: [SessionTreeNode] = []
    @State private var isLoadingForkCandidates = false
    @State private var deleteTarget: SessionSummary?
    @State private var sessionSearch = ""
    @State private var showWorktreeSheet = false
    @State private var worktreeBranch = ""

    var body: some View {
        List(selection: $model.sidebarSelection) {
            if let bootstrapError = model.bootstrapError {
                Section {
                    OnboardingHint(title: "无法读取 PiCore 配置", message: bootstrapError)
                }
            }

            Section("项目") {
                ForEach(model.workspace.projects) { project in
                    ProjectRow(project: project, selected: project.projectId == model.workspace.selectedProject?.projectId)
                        .tag("project:\(project.projectId)")
                }
                if model.workspace.projects.isEmpty {
                    Text(model.workspace.projectsState.isLoading ? "正在读取项目…" : "还没有登记项目")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }

            Section("会话") {
                ForEach(model.workspace.sessions) { session in
                    SessionRow(session: session, selected: session.sessionId == model.sessions.sessionId)
                        .tag("session:\(session.sessionId)")
                        .contextMenu { sessionMenu(for: session) }
                }
                if model.workspace.sessions.isEmpty {
                    Text(model.workspace.sessionKeyword.isEmpty ? "当前项目暂无历史会话" : "没有匹配「\(model.workspace.sessionKeyword)」的会话")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }

            if !model.workspace.worktrees.isEmpty {
                Section("并行工作树") {
                    ForEach(model.workspace.worktrees) { worktree in
                        VStack(alignment: .leading, spacing: 1) {
                            Text(worktree.shortBranch.isEmpty ? (worktree.path as NSString).lastPathComponent : worktree.shortBranch)
                                .font(.callout)
                                .lineLimit(1)
                            Text(worktree.path)
                                .font(.caption2)
                                .foregroundStyle(.tertiary)
                                .lineLimit(1)
                                .truncationMode(.head)
                        }
                        .contextMenu {
                            Button("复制路径") {
                                NSPasteboard.general.clearContents()
                                NSPasteboard.general.setString(worktree.path, forType: .string)
                            }
                            if worktree.path != model.workspace.selectedProject?.path {
                                Button("移除 worktree…", role: .destructive) {
                                    Task { await model.removeWorktree(worktree) }
                                }
                            }
                        }
                    }
                }
            }
        }
        .listStyle(.sidebar)
        .searchable(text: $sessionSearch, placement: .sidebar, prompt: "搜索会话（标题 / 路径）")
        .task(id: sessionSearch) {
            // 输入防抖：250ms 内的连续输入只发一次查询
            try? await Task.sleep(nanoseconds: 250_000_000)
            guard !Task.isCancelled else { return }
            await model.searchSessions(keyword: sessionSearch)
        }
        .sheet(isPresented: $showWorktreeSheet) {
            VStack(alignment: .leading, spacing: 12) {
                Text("新建并行工作树")
                    .font(.headline)
                Text("会创建新的 git worktree 并登记为独立项目（独立 pi 进程），可以和主工作区并行跑会话。")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                TextField("分支名（如 feat/login）", text: $worktreeBranch)
                    .textFieldStyle(.roundedBorder)
                HStack {
                    Spacer()
                    Button("取消") { showWorktreeSheet = false }
                    Button("创建") {
                        let branch = worktreeBranch
                        showWorktreeSheet = false
                        Task { await model.createWorktree(branch: branch) }
                    }
                    .buttonStyle(.borderedProminent)
                    .disabled(worktreeBranch.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                }
            }
            .padding(18)
            .frame(minWidth: 420)
        }
        .sheet(item: $renameTarget) { session in
            SessionRenameSheet(
                session: session,
                draft: renameDraft,
                onCancel: { renameTarget = nil },
                onCommit: { name in
                    renameTarget = nil
                    Task { _ = await model.renameSession(session, to: name) }
                }
            )
        }
        .sheet(item: $statsTarget) { payload in
            SessionStatsSheet(payload: payload) { statsTarget = nil }
        }
        .sheet(item: $forkTarget) { session in
            SessionForkSheet(
                session: session,
                candidates: forkCandidates,
                isLoading: isLoadingForkCandidates,
                onCancel: { forkTarget = nil },
                onPick: { entryId in
                    forkTarget = nil
                    Task { _ = await model.forkSession(session, at: entryId) }
                }
            )
        }
        .alert(
            "删除会话？",
            isPresented: Binding(
                get: { deleteTarget != nil },
                set: { if !$0 { deleteTarget = nil } }
            ),
            presenting: deleteTarget
        ) { session in
            Button("移到回收站", role: .destructive) {
                deleteTarget = nil
                Task { await model.deleteSession(session) }
            }
            Button("取消", role: .cancel) { deleteTarget = nil }
        } message: { session in
            Text("「\(session.displayTitle)」会被移入回收站（不会立刻从磁盘抹掉），可在 PiCore 的会话回收站里恢复或清理。")
        }
        .onChange(of: model.sidebarSelection) { _, newValue in
            guard let newValue else { return }
            if newValue.hasPrefix("project:") {
                let projectId = String(newValue.dropFirst("project:".count))
                guard let project = model.workspace.projects.first(where: { $0.projectId == projectId }) else { return }
                Task {
                    await model.selectProject(project)
                    await model.refreshWorktrees()
                }
            } else if newValue.hasPrefix("session:") {
                let sessionId = String(newValue.dropFirst("session:".count))
                guard let session = model.workspace.sessions.first(where: { $0.sessionId == sessionId }) else { return }
                Task { await model.openSession(session) }
            }
        }
        .safeAreaInset(edge: .bottom) {
            VStack(alignment: .leading, spacing: 8) {
                Divider()
                HStack(spacing: 8) {
                    Circle()
                        .fill(connectionColor)
                        .frame(width: 8, height: 8)
                    Text(model.connection.shortLabel)
                        .font(.caption.weight(.medium))
                    Spacer()
                    Button {
                        model.showSettings = true
                    } label: {
                        Image(systemName: "key.horizontal")
                    }
                    .buttonStyle(.borderless)
                    .help("API Key 设置（只存钥匙串）")
                    Button {
                        Task { await model.refreshAll() }
                    } label: {
                        Image(systemName: "arrow.clockwise")
                    }
                    .buttonStyle(.borderless)
                    .help("刷新项目与会话")
                    Button {
                        openWindow(id: PiMacWindowID.trash)
                    } label: {
                        Image(systemName: "trash")
                    }
                    .buttonStyle(.borderless)
                    .help("会话回收站（只读 + 清理）")
                }
                Text(model.connection.label)
                    .font(.caption2)
                    .foregroundStyle(.secondary)
                    .lineLimit(2)
                HStack(spacing: 8) {
                    Button("添加项目…") { addProject() }
                        .controlSize(.small)
                    Button("新会话") {
                        Task { await model.newSession() }
                    }
                    .controlSize(.small)
                    Button("并行工作树…") {
                        worktreeBranch = ""
                        showWorktreeSheet = true
                    }
                    .controlSize(.small)
                    .disabled(model.serverMode == "readonly")
                }
                if model.inboxCount > 0 {
                    Menu {
                        if model.inboxCrashed.isEmpty {
                            Text("没有崩溃的会话")
                        } else {
                            ForEach(model.inboxCrashed) { runtime in
                                Button("重启 \(runtime.name ?? runtime.projectId)") {
                                    Task { await model.restartRuntime(projectId: runtime.projectId) }
                                }
                            }
                        }
                    } label: {
                        Text("收件箱：\(model.inboxCount) 项待处理")
                            .font(.caption2)
                            .foregroundStyle(.orange)
                    }
                    .menuStyle(.borderlessButton)
                    .menuIndicator(.hidden)
                    .fixedSize()
                    .disabled(model.serverMode == "readonly")
                    .help("点击可重启崩溃的会话")
                }
            }
            .padding(.horizontal, 12)
            .padding(.bottom, 10)
            .background(.thinMaterial)
        }
    }

    // MARK: - 会话右键菜单（一期）

    @ViewBuilder
    private func sessionMenu(for session: SessionSummary) -> some View {
        // 除了「切换 / 复制 / Finder / 删除」，其余操作 PiCore 只认当前打开的会话，
        // 这里提前置灰并在菜单里给出原因，避免用户点了才吃到 SESSION_FILE_LOCKED。
        let isActive = session.sessionId == model.currentSessionId
        let draft = model.workspace.isSessionActionBusy

        Button("切换到该会话") {
            model.sidebarSelection = "session:\(session.sessionId)"
            Task { await model.openSession(session) }
        }
        .disabled(isActive || draft)

        Divider()

        Button("重命名…") {
            renameDraft = session.displayTitle
            renameTarget = session
        }
        .disabled(!isActive || draft)
        .help(isActive ? "修改当前会话名称" : "先切换到该会话")

        // 分享＝导出到本机自己发出去（微信 / 邮件 / 内网盘）。不上传任何第三方中继，
        // 与 IMPLEMENTATION_PLAN「/share 不纳入 v0.1 命令面板」一致。
        Button("导出为 HTML…") {
            Task {
                if let path = await model.exportSession(session) {
                    NSWorkspace.shared.activateFileViewerSelecting([URL(fileURLWithPath: path)])
                }
            }
        }
        .disabled(!isActive || draft)
        .help(isActive ? "导出到本机，自行通过微信 / 邮件发送" : "先切换到该会话")

        Button("压缩上下文…") {
            Task { await model.compactSession() }
        }
        .disabled(!isActive || draft)
        .help(isActive ? "与 CLI 的 /compact 等价" : "先切换到该会话")

        Button("查看会话统计…") {
            Task {
                if let stats = await model.sessionStats(session) {
                    statsTarget = SessionStatsPayload(session: session, stats: stats)
                }
            }
        }
        .disabled(!isActive || draft)
        .help(isActive ? "查看消息数、轮次与 token 用量" : "先切换到该会话")

        Divider()

        // 分叉要先读条目树选起点，所以这一项点开后才去拉 candidates。
        Button("分叉出新会话…") {
            forkCandidates = []
            forkTarget = session
            isLoadingForkCandidates = true
            Task {
                forkCandidates = await model.forkCandidates(for: session)
                isLoadingForkCandidates = false
            }
        }
        .disabled(!isActive || draft)
        .help(isActive ? "从某条历史消息处分叉" : "先切换到该会话")

        Button("克隆会话") {
            Task { _ = await model.cloneSession(session) }
        }
        .disabled(!isActive || draft)
        .help(isActive ? "复制整段会话为新会话" : "先切换到该会话")

        Divider()

        Button("复制会话 ID") {
            copyToPasteboard(session.sessionId)
        }

        Button("复制会话文件路径") {
            copyToPasteboard(session.path)
        }

        Button("在 Finder 中显示") {
            NSWorkspace.shared.activateFileViewerSelecting([URL(fileURLWithPath: session.path)])
        }

        Divider()

        Button("移到回收站…", role: .destructive) {
            deleteTarget = session
        }
        // 删除当前打开的会话会被 PiCore 拒绝，菜单层直接禁掉。
        .disabled(isActive || draft)
        .help(isActive ? "先切换到其他会话再删除" : "移入回收站，可恢复")

        if !isActive {
            Divider()
            Text("灰显项需先切换到该会话")
        }
        if draft {
            Text("上一个会话操作还在进行中…")
        }
    }

    private func copyToPasteboard(_ text: String) {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(text, forType: .string)
        model.toast = "已复制"
    }

    private var connectionColor: Color {
        switch model.connection {
        case .ready(_, _, _): return .green
        case .connecting, .handshaking, .waiting: return .orange
        case .idle, .stopped: return .secondary
        }
    }

    private func addProject() {
        let panel = NSOpenPanel()
        panel.canChooseFiles = false
        panel.canChooseDirectories = true
        panel.allowsMultipleSelection = false
        panel.prompt = "登记项目"
        panel.message = "选择一个本地仓库作为 PiMac 项目"
        if panel.runModal() == .OK, let url = panel.url {
            Task { await model.addProject(path: url.path) }
        }
    }
}

private struct ProjectRow: View {
    let project: ProjectRecord
    let selected: Bool

    var body: some View {
        HStack(spacing: 8) {
            Image(systemName: selected ? "folder.fill" : "folder")
                .foregroundStyle(selected ? Color.accentColor : .secondary)
            VStack(alignment: .leading, spacing: 1) {
                Text(project.displayName)
                    .lineLimit(1)
                Text(project.path)
                    .font(.caption2)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .truncationMode(.head)
            }
        }
        .padding(.vertical, 2)
    }
}

private struct SessionRow: View {
    let session: SessionSummary
    let selected: Bool

    var body: some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(session.displayTitle)
                .lineLimit(1)
            HStack(spacing: 6) {
                if let count = session.messageCount {
                    Text("\(count) 条")
                }
                if let date = session.updatedDate {
                    Text(date.formatted(date: .numeric, time: .shortened))
                }
            }
            .font(.caption2)
            .foregroundStyle(.secondary)
        }
        .padding(.vertical, 1)
    }
}

private struct OnboardingHint: View {
    let title: String
    let message: String

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(title)
                .font(.caption.weight(.semibold))
            Text(message)
                .font(.caption2)
                .foregroundStyle(.secondary)
        }
    }
}

// MARK: - 详情区

struct DetailView: View {
    @EnvironmentObject private var model: AppModel

    var body: some View {
        VStack(spacing: 0) {
            header
            Divider()
            content
        }
        .toolbar {
            ToolbarItem(placement: .automatic) {
                Picker("", selection: Binding(
                    get: { model.detailTab },
                    set: { model.selectTab($0) }
                )) {
                    ForEach(AppModel.DetailTab.allCases) { tab in
                        Label(tab.title, systemImage: tab.systemImage).tag(tab)
                    }
                }
                .pickerStyle(.segmented)
                .frame(width: 320)
            }
        }
    }

    private var header: some View {
        HStack(alignment: .center, spacing: 12) {
            VStack(alignment: .leading, spacing: 2) {
                Text(model.workspace.selectedProject?.displayName ?? "PiMac")
                    .font(.headline)
                Text(model.workspace.selectedProject?.path ?? "选择左侧项目开始")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .truncationMode(.head)
            }
            Spacer()
            if model.serverMode == "readonly" {
                Label("只读模式", systemImage: "lock")
                    .font(.caption)
                    .padding(.horizontal, 8)
                    .padding(.vertical, 3)
                    .background(Color.orange.opacity(0.16), in: Capsule())
            }
            Text(model.connection.shortLabel)
                .font(.caption)
                .foregroundStyle(.secondary)
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 10)
    }

    @ViewBuilder
    private var content: some View {
        if let bootstrapError = model.bootstrapError {
            EmptyStateView(
                icon: "bolt.horizontal.circle",
                title: "未连接到 PiCore",
                message: bootstrapError
            ) {
                Button("重新连接") {
                    Task { await model.bootstrap() }
                }
            }
        } else if !ConversationPresentation.shouldShowConversation(
            hasSelectedProject: model.workspace.selectedProject != nil,
            sessionId: model.sessions.sessionId,
            messageCount: model.sessions.messages.count,
            isStreaming: model.sessions.isStreaming
        ) {
            EmptyStateView(
                icon: "square.stack.3d.up",
                title: "还没有选择项目",
                message: "PiCore 会把项目登记成 workspace。点击左侧「添加项目…」或直接在下方聊天（会使用当前工作目录）。"
            ) {
                Button("刷新") {
                    Task { await model.refreshAll() }
                }
            }
        } else {
            switch model.detailTab {
            case .conversation:
                ConversationView()
            case .changes:
                ChangesView()
            case .files:
                FilesView()
            }
        }
    }
}

struct EmptyStateView<Actions: View>: View {
    let icon: String
    let title: String
    let message: String
    @ViewBuilder var actions: () -> Actions

    var body: some View {
        VStack(spacing: 12) {
            Image(systemName: icon)
                .font(.system(size: 34))
                .foregroundStyle(.tertiary)
            Text(title)
                .font(.title3.weight(.semibold))
            Text(message)
                .font(.callout)
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
                .frame(maxWidth: 460)
            actions()
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .padding(32)
    }
}
