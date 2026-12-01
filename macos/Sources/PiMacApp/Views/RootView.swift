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
                }
                if model.workspace.sessions.isEmpty {
                    Text("当前项目暂无历史会话")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }
        }
        .listStyle(.sidebar)
        .onChange(of: model.sidebarSelection) { _, newValue in
            guard let newValue else { return }
            if newValue.hasPrefix("project:") {
                let projectId = String(newValue.dropFirst("project:".count))
                guard let project = model.workspace.projects.first(where: { $0.projectId == projectId }) else { return }
                Task { await model.selectProject(project) }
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
                }
            }
            .padding(.horizontal, 12)
            .padding(.bottom, 10)
            .background(.thinMaterial)
        }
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
