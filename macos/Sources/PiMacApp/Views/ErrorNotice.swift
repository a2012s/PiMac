import AppKit
import SwiftUI

/// 统一的错误 / 警告提示行。
///
/// 两条硬要求：
/// 1. **文字可选中复制**（`.textSelection(.enabled)`）并且带「复制」按钮 —— 报错是拿来
///    贴进 issue、搜索或转给别人的，选不中等于是死信息；
/// 2. 图标 + 最多两行 + 尾部按钮，长文案不会把输入区顶走；完整内容靠选中或复制拿。
///
/// 只负责展示，不持有业务状态；`message` 由调用方拼好（含错误码与原文）。
struct ErrorNotice: View {
    let message: String
    var tint: Color = .orange
    /// 极简模式：用在紧凑行内（如设置页同步失败），不换行、不加图标留白。
    var compact: Bool = false

    @State private var copied = false

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: 6) {
            if !compact {
                Image(systemName: "exclamationmark.triangle.fill")
                    .font(.caption2)
            }
            Text(message)
                .textSelection(.enabled)
                .lineLimit(compact ? 3 : 2)
                .frame(maxWidth: .infinity, alignment: .leading)
            Button {
                copyToPasteboard()
            } label: {
                Image(systemName: copied ? "checkmark" : "doc.on.doc")
                    .font(.caption2)
            }
            .buttonStyle(.borderless)
            .help(copied ? "已复制" : "复制错误信息")
        }
        .font(compact ? .caption2 : .caption)
        .foregroundStyle(tint)
    }

    private func copyToPasteboard() {
        let pasteboard = NSPasteboard.general
        pasteboard.clearContents()
        pasteboard.setString(message, forType: .string)
        copied = true
        Task {
            try? await Task.sleep(nanoseconds: 1_200_000_000)
            copied = false
        }
    }
}
