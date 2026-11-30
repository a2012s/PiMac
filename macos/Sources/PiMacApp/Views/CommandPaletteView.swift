import PiMacKit
import SwiftUI

/// 命令面板的可执行命令集合。当前任务以用户消息为准。
@MainActor
enum AppCommand: String, CaseIterable, Identifiable {
    case showConversation
    case showChanges
    case showFiles
    case newSession
    case refreshAll
    case refreshChanges
    case refreshFiles
    case reconnect
    case abortTurn
    case copyProjectPath
    case revealTokenFolder

    nonisolated var id: String { rawValue }

    var title: String {
        switch self {
        case .showConversation: return "切换到会话"
        case .showChanges: return "切换到变更"
        case .showFiles: return "切换到文件"
        case .newSession: return "新建会话"
        case .refreshAll: return "刷新项目与会话"
        case .refreshChanges: return "刷新 git 变更"
        case .refreshFiles: return "刷新文件列表"
        case .reconnect: return "重新连接 PiCore"
        case .abortTurn: return "中止当前轮次"
        case .copyProjectPath: return "复制当前项目路径"
        case .revealTokenFolder: return "在 Finder 中打开 PiMac 数据目录"
        }
    }

    var subtitle: String {
        switch self {
        case .showConversation: return "查看流式对话与权限卡"
        case .showChanges: return "只读浏览 git diff"
        case .showFiles: return "只读浏览项目文件"
        case .newSession: return "在 PiCore 侧开启新的 pi 会话"
        case .refreshAll: return "重新拉取 /api/projects 与 /api/sessions"
        case .refreshChanges: return "重新拉取 /api/git/changes"
        case .refreshFiles: return "重新拉取 /api/fs/list"
        case .reconnect: return "重建 WebSocket 并重新 hello 握手"
        case .abortTurn: return "向 PiCore 发送 abort"
        case .copyProjectPath: return "把项目绝对路径放进剪贴板"
        case .revealTokenFolder: return "token 文件位于 ~/Library/Application Support/PiMac/token"
        }
    }

    var systemImage: String {
        switch self {
        case .showConversation: return "bubble.left.and.bubble.right"
        case .showChanges: return "plus.forwardslash.minus"
        case .showFiles: return "folder"
        case .newSession: return "plus.bubble"
        case .refreshAll: return "arrow.triangle.2.circlepath"
        case .refreshChanges: return "arrow.clockwise"
        case .refreshFiles: return "arrow.clockwise.circle"
        case .reconnect: return "bolt.horizontal"
        case .abortTurn: return "stop.circle"
        case .copyProjectPath: return "doc.on.doc"
        case .revealTokenFolder: return "folder.badge.gearshape"
        }
    }

    var shortcutHint: String? {
        switch self {
        case .newSession: return "⇧⌘N"
        case .refreshAll: return "⌘R"
        case .reconnect: return "⇧⌘R"
        default: return nil
        }
    }

    func matches(_ query: String) -> Bool {
        let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return true }
        let haystack = (title + " " + subtitle + " " + rawValue).lowercased()
        return trimmed.lowercased().split(separator: " ").allSatisfy { haystack.contains($0) }
    }

    func run(on model: AppModel) async {
        switch self {
        case .showConversation:
            model.selectTab(.conversation)
        case .showChanges:
            model.selectTab(.changes)
            await model.workspace.refreshChanges()
        case .showFiles:
            model.selectTab(.files)
            await model.workspace.listFiles(path: "")
        case .newSession:
            await model.newSession()
        case .refreshAll:
            await model.refreshAll()
        case .refreshChanges:
            await model.workspace.refreshChanges()
        case .refreshFiles:
            await model.workspace.listFiles(path: model.workspace.currentPath)
        case .reconnect:
            await model.reconnect()
        case .abortTurn:
            await model.abortTurn()
        case .copyProjectPath:
            guard let path = model.workspace.selectedProject?.path else {
                model.toast = "当前没有选中项目"
                return
            }
            NSPasteboard.general.clearContents()
            NSPasteboard.general.setString(path, forType: .string)
            model.toast = "已复制项目路径"
        case .revealTokenFolder:
            let base = FileManager.default.homeDirectoryForCurrentUser
                .appendingPathComponent("Library/Application Support/PiMac", isDirectory: true)
            NSWorkspace.shared.activateFileViewerSelecting([base])
        }
    }
}

/// ⌘K 命令面板。
struct CommandPaletteView: View {
    @EnvironmentObject private var model: AppModel
    @Environment(\.dismiss) private var dismiss
    @State private var query = ""
    @State private var selection: AppCommand?
    @FocusState private var searchFocused: Bool

    private var results: [AppCommand] {
        AppCommand.allCases.filter { $0.matches(query) }
    }

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 8) {
                Image(systemName: "command")
                    .foregroundStyle(.secondary)
                TextField("输入命令…", text: $query)
                    .textFieldStyle(.plain)
                    .focused($searchFocused)
                    .onSubmit { run(selection ?? results.first) }
                if !query.isEmpty {
                    Button {
                        query = ""
                    } label: {
                        Image(systemName: "xmark.circle.fill")
                    }
                    .buttonStyle(.borderless)
                    .foregroundStyle(.tertiary)
                }
            }
            .padding(12)
            Divider()

            List(selection: $selection) {
                Section("命令") {
                    ForEach(results) { command in
                        HStack(spacing: 10) {
                            Image(systemName: command.systemImage)
                                .frame(width: 18)
                                .foregroundStyle(.secondary)
                            VStack(alignment: .leading, spacing: 1) {
                                Text(command.title)
                                    .font(.callout)
                                Text(command.subtitle)
                                    .font(.caption2)
                                    .foregroundStyle(.secondary)
                            }
                            Spacer()
                            if let hint = command.shortcutHint {
                                Text(hint)
                                    .font(.caption2)
                                    .foregroundStyle(.tertiary)
                            }
                        }
                        .contentShape(Rectangle())
                        .tag(command)
                        .onTapGesture { run(command) }
                    }
                }
            }
            .listStyle(.inset)
            .frame(height: 340)

            Divider()
            HStack {
                Text(results.isEmpty ? "没有匹配命令" : "↑↓ 选择 · ↩ 执行 · esc 关闭")
                    .font(.caption2)
                    .foregroundStyle(.tertiary)
                Spacer()
                Button("关闭") { dismiss() }
                    .keyboardShortcut(.cancelAction)
            }
            .padding(10)
        }
        .frame(width: 560)
        .onAppear {
            selection = results.first
            searchFocused = true
        }
    }

    private func run(_ command: AppCommand?) {
        guard let command else { return }
        dismiss()
        Task { await command.run(on: model) }
    }
}
