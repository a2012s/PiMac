import PiMacKit
import SwiftUI

/// 变更浏览（只读）：左列 git 变更清单，右列 diff 文本。
struct ChangesView: View {
    @EnvironmentObject private var model: AppModel
    @State private var selectedPath: String?

    var body: some View {
        HSplitView {
            VStack(spacing: 0) {
                HStack(spacing: 8) {
                    Text("变更")
                        .font(.callout.weight(.semibold))
                    if !model.workspace.changes.isEmpty {
                        Text("\(model.workspace.changes.count)")
                            .font(.caption2)
                            .padding(.horizontal, 6)
                            .padding(.vertical, 1)
                            .background(Color.secondary.opacity(0.15), in: Capsule())
                    }
                    Spacer()
                    Button {
                        Task {
                            await model.workspace.refreshChanges()
                            selectedPath = nil
                        }
                    } label: {
                        Image(systemName: "arrow.clockwise")
                    }
                    .buttonStyle(.borderless)
                    .help("刷新 git 变更")
                }
                .padding(.horizontal, 12)
                .padding(.vertical, 8)
                Divider()
                content
            }
            .frame(minWidth: 260, idealWidth: 320, maxWidth: 420)

            diffPane
                .frame(minWidth: 380)
        }
        .task {
            if model.workspace.changes.isEmpty {
                await model.workspace.refreshChanges()
            }
        }
    }

    @ViewBuilder
    private var content: some View {
        switch model.workspace.changesState {
        case .loading:
            ProgressView("读取 git 状态…")
                .frame(maxWidth: .infinity, maxHeight: .infinity)
        case .failed(let message):
            VStack(spacing: 8) {
                Image(systemName: "exclamationmark.triangle")
                Text(message)
                    .font(.caption)
                    .multilineTextAlignment(.center)
                Button("重试") {
                    Task { await model.workspace.refreshChanges() }
                }
            }
            .padding()
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        default:
            if model.workspace.changes.isEmpty {
                Text("工作区干净，没有未提交变更")
                    .font(.callout)
                    .foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                List(selection: $selectedPath) {
                    ForEach(model.workspace.changes) { change in
                        ChangeRow(change: change)
                            .tag(change.path)
                    }
                }
                .listStyle(.inset)
                .onChange(of: selectedPath) { _, newValue in
                    Task { await model.workspace.loadDiff(path: newValue) }
                }
            }
        }
    }

    @ViewBuilder
    private var diffPane: some View {
        if let payload = model.workspace.selectedDiff {
            VStack(spacing: 0) {
                HStack(spacing: 8) {
                    Text(payload.path ?? "全部变更")
                        .font(.caption.weight(.semibold))
                        .lineLimit(1)
                        .truncationMode(.head)
                    if payload.truncated == true {
                        Text("已截断")
                            .font(.caption2)
                            .foregroundStyle(.orange)
                    }
                    Spacer()
                    Text("\(payload.lineCount ?? 0) 行")
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                }
                .padding(.horizontal, 12)
                .padding(.vertical, 8)
                Divider()
                DiffTextView(diff: payload.diff ?? "")
            }
        } else {
            Text(selectedPath == nil ? "选择左侧文件查看 diff（只读）" : "正在读取 diff…")
                .font(.callout)
                .foregroundStyle(.secondary)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
    }
}

private struct ChangeRow: View {
    let change: GitChange

    var body: some View {
        HStack(spacing: 8) {
            Text(change.statusGlyph)
                .font(.system(.caption, design: .monospaced).weight(.bold))
                .foregroundStyle(color)
                .frame(width: 14)
            VStack(alignment: .leading, spacing: 1) {
                Text(change.path)
                    .font(.callout)
                    .lineLimit(1)
                    .truncationMode(.head)
                if let directory = change.directory, !directory.isEmpty {
                    Text(directory)
                        .font(.caption2)
                        .foregroundStyle(.tertiary)
                        .lineLimit(1)
                }
            }
            Spacer()
            Text(change.counterLabel)
                .font(.caption2)
                .foregroundStyle(.secondary)
        }
        .padding(.vertical, 1)
    }

    private var color: Color {
        switch change.statusGlyph {
        case "A": return .green
        case "M": return .orange
        case "D": return .red
        case "R": return .blue
        default: return .secondary
        }
    }
}

/// diff 文本渲染：按行着色，禁止任何写操作入口（只读浏览）。
struct DiffTextView: View {
    let diff: String

    private var lines: [String] {
        diff.isEmpty ? ["（空 diff）"] : diff.components(separatedBy: "\n")
    }

    var body: some View {
        ScrollView([.vertical, .horizontal]) {
            VStack(alignment: .leading, spacing: 0) {
                ForEach(Array(lines.enumerated()), id: \.offset) { _, line in
                    Text(line.isEmpty ? " " : line)
                        .font(.system(size: 11.5, design: .monospaced))
                        .foregroundStyle(color(for: line))
                        .textSelection(.enabled)
                        .padding(.horizontal, 10)
                        .padding(.vertical, 0.5)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
            }
            .padding(.vertical, 6)
        }
        .background(Color(nsColor: .textBackgroundColor))
    }

    private func color(for line: String) -> Color {
        if line.hasPrefix("+++") || line.hasPrefix("---") {
            return .secondary
        }
        if line.hasPrefix("+") { return .green }
        if line.hasPrefix("-") { return .red }
        if line.hasPrefix("@@") { return .blue }
        if line.hasPrefix("diff ") || line.hasPrefix("index ") { return .secondary }
        return .primary
    }
}
