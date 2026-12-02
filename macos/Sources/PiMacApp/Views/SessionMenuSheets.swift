import AppKit
import PiMacKit
import SwiftUI

// 侧栏「会话」右键菜单用到的小弹窗。放在独立文件里，
// RootView 已经够长，菜单逻辑与菜单 UI 拆开更好读。

// MARK: - 统计

struct SessionStatsPayload: Identifiable {
    let session: SessionSummary
    let stats: SessionStats

    var id: String { session.sessionId }
}

struct SessionStatsSheet: View {
    let payload: SessionStatsPayload
    let onClose: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text("会话统计")
                .font(.headline)
            Text(payload.session.displayTitle)
                .font(.subheadline)
                .foregroundStyle(.secondary)
                .lineLimit(2)

            Grid(alignment: .leading, horizontalSpacing: 18, verticalSpacing: 8) {
                statRow("消息数", value: payload.stats.messageCount)
                statRow("轮次", value: payload.stats.turns)
                statRow("输入 token", value: payload.stats.tokensIn)
                statRow("输出 token", value: payload.stats.tokensOut)
                Divider()
                statRow("合计 token", value: payload.stats.totalTokens)
            }

            HStack {
                Spacer()
                Button("关闭") { onClose() }
                    .keyboardShortcut(.defaultAction)
            }
        }
        .padding(20)
        .frame(width: 340)
    }

    private func statRow(_ label: String, value: Int?) -> some View {
        GridRow {
            Text(label)
                .foregroundStyle(.secondary)
            Text(value.map { "\($0)" } ?? "—")
                .monospacedDigit()
        }
    }
}

// MARK: - 重命名

struct SessionRenameSheet: View {
    let session: SessionSummary
    @State var draft: String
    let onCancel: () -> Void
    let onCommit: (String) -> Void

    private var trimmed: String { draft.trimmingCharacters(in: .whitespacesAndNewlines) }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text("重命名会话")
                .font(.headline)
            TextField("会话名称", text: $draft)
                .textFieldStyle(.roundedBorder)
                .onSubmit { commit() }
            Text("最多 200 个字符，留空不可提交。")
                .font(.caption)
                .foregroundStyle(.secondary)
            HStack {
                Spacer()
                Button("取消", role: .cancel) { onCancel() }
                    .keyboardShortcut(.cancelAction)
                Button("确定") { commit() }
                    .keyboardShortcut(.defaultAction)
                    .disabled(trimmed.isEmpty)
            }
        }
        .padding(20)
        .frame(width: 380)
    }

    private func commit() {
        guard !trimmed.isEmpty else { return }
        onCommit(trimmed)
    }
}

// MARK: - 分叉

struct SessionForkSheet: View {
    let session: SessionSummary
    let candidates: [SessionTreeNode]
    let isLoading: Bool
    let onCancel: () -> Void
    let onPick: (String) -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("从哪条消息分叉？")
                .font(.headline)
            Text("选一条用户消息作为新会话的起点，原会话不受影响。")
                .font(.caption)
                .foregroundStyle(.secondary)

            if isLoading {
                ProgressView("正在读取条目树…")
                    .frame(maxWidth: .infinity, minHeight: 120)
            } else if candidates.isEmpty {
                Text("这个会话里还没有可用作分叉点的用户消息。")
                    .font(.callout)
                    .foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity, minHeight: 120)
            } else {
                List(candidates) { node in
                    Button {
                        onPick(node.entryId)
                    } label: {
                        VStack(alignment: .leading, spacing: 2) {
                            Text(node.preview?.isEmpty == false ? node.preview! : "（无内容预览）")
                                .lineLimit(2)
                            Text(node.entryId)
                                .font(.caption2)
                                .foregroundStyle(.secondary)
                        }
                        .frame(maxWidth: .infinity, alignment: .leading)
                    }
                    .buttonStyle(.plain)
                }
                .frame(height: 260)
            }

            HStack {
                Spacer()
                Button("取消", role: .cancel) { onCancel() }
                    .keyboardShortcut(.cancelAction)
            }
        }
        .padding(20)
        .frame(width: 460)
    }
}
