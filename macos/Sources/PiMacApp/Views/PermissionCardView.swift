import PiMacKit
import SwiftUI

/// 权限确认卡：四种对话框（select / confirm / input / editor）统一外观。
/// 红线：
/// - 选项文案逐字呈现，不做任何改写、缩写或排序；
/// - 默认选中项取服务端给出的最保守值（select → defaultIndex，confirm → default）；
/// - 提交失败要留在卡片上并给出原因，绝不放行。
struct PermissionCardView: View {
    let card: PermissionCenter.Card

    @EnvironmentObject private var model: AppModel
    @State private var selectIndex: Int = 0
    @State private var confirmValue: Bool = false
    @State private var inputText: String = ""
    @State private var editorText: String = ""
    @State private var prepared = false
    @State private var submitting = false
    @State private var failure: String?

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            header
            if let message = card.request.payload.message, !message.isEmpty {
                Text(message)
                    .font(.callout)
                    .foregroundStyle(.secondary)
                    .textSelection(.enabled)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
            if let explain = card.request.explain {
                explainView(explain)
            }
            controls
            footer
        }
        .padding(12)
        .background(accentColor.opacity(0.06), in: RoundedRectangle(cornerRadius: 10))
        .overlay(
            RoundedRectangle(cornerRadius: 10)
                .stroke(accentColor.opacity(card.isPending ? 0.55 : 0.25), lineWidth: 1)
        )
        .onAppear(perform: prepare)
    }

    // MARK: - 头部

    private var header: some View {
        HStack(alignment: .firstTextBaseline, spacing: 8) {
            Image(systemName: "lock.shield")
                .foregroundStyle(accentColor)
            Text(card.request.payload.title)
                .font(.callout.weight(.semibold))
                .textSelection(.enabled)
            Text(kindLabel)
                .font(.caption2)
                .padding(.horizontal, 6)
                .padding(.vertical, 2)
                .background(Color.secondary.opacity(0.14), in: Capsule())
            Spacer()
            stateBadge
        }
    }

    private var kindLabel: String {
        switch card.request.payload {
        case .select: return "选择"
        case .confirm: return "确认"
        case .input: return "输入"
        case .editor: return "编辑"
        }
    }

    @ViewBuilder
    private var stateBadge: some View {
        if card.isPending {
            TimelineView(.periodic(from: .now, by: 1)) { context in
                Text(remainingText(now: context.date))
                    .font(.caption2)
                    .foregroundStyle(.secondary)
            }
        } else {
            Text(card.answeredLabel ?? card.state.rawValue)
                .font(.caption2)
                .foregroundStyle(.secondary)
        }
    }

    private func remainingText(now: Date) -> String {
        guard let deadline = card.deadline else { return "等待回应" }
        let seconds = Int(deadline.timeIntervalSince(now).rounded())
        if seconds <= 0 { return "已超时" }
        if seconds >= 60 { return "剩余 \(seconds / 60) 分 \(seconds % 60) 秒" }
        return "剩余 \(seconds) 秒"
    }

    private var accentColor: Color {
        guard let risk = card.request.explain?.riskLevel, risk >= 2 else {
            return card.request.payload.isDanger ? .red : .accentColor
        }
        return risk >= 3 ? .red : .orange
    }

    // MARK: - 命令解释

    private func explainView(_ explain: PermissionExplain) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack(spacing: 8) {
                if let risk = explain.risk {
                    Text(riskLabel(risk))
                        .font(.caption2.weight(.semibold))
                        .padding(.horizontal, 6)
                        .padding(.vertical, 2)
                        .background(riskColor(risk).opacity(0.18), in: Capsule())
                }
                if let ruleId = explain.ruleId {
                    Text("规则 \(ruleId)")
                        .font(.caption2)
                        .foregroundStyle(.tertiary)
                }
                if let recognized = explain.recognized {
                    Text(recognized ? "本地规则已识别" : "本地规则未识别")
                        .font(.caption2)
                        .foregroundStyle(.tertiary)
                }
                Spacer()
            }
            if let summary = explain.summary, !summary.isEmpty {
                Text(summary)
                    .font(.caption)
            }
            if let command = explain.command, !command.isEmpty {
                Text(command)
                    .font(.system(.caption, design: .monospaced))
                    .textSelection(.enabled)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(6)
                    .background(Color(nsColor: .textBackgroundColor), in: RoundedRectangle(cornerRadius: 6))
            }
        }
    }

    private func riskLabel(_ risk: String) -> String {
        switch risk {
        case "high": return "高风险"
        case "medium": return "中风险"
        case "low": return "低风险"
        default: return risk
        }
    }

    private func riskColor(_ risk: String) -> Color {
        switch risk {
        case "high": return .red
        case "medium": return .orange
        case "low": return .green
        default: return .secondary
        }
    }

    // MARK: - 分类型控件

    @ViewBuilder
    private var controls: some View {
        switch card.request.payload {
        case .select(let payload):
            selectControls(payload)
        case .confirm(let payload):
            confirmControls(payload)
        case .input(let payload):
            inputControls(payload)
        case .editor(let payload):
            editorControls(payload)
        }
    }

    private func selectControls(_ payload: SelectPayload) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            ForEach(Array(payload.options.enumerated()), id: \.offset) { index, option in
                Button {
                    selectIndex = index
                } label: {
                    HStack(alignment: .firstTextBaseline, spacing: 8) {
                        Image(systemName: selectIndex == index ? "largecircle.fill.circle" : "circle")
                            .foregroundStyle(selectIndex == index ? Color.accentColor : .secondary)
                        VStack(alignment: .leading, spacing: 2) {
                            // 选项 label 逐字呈现，不做任何改写
                            Text(option.label)
                                .font(.callout)
                                .multilineTextAlignment(.leading)
                            if let detail = option.detail, !detail.isEmpty {
                                Text(detail)
                                    .font(.caption2)
                                    .foregroundStyle(.secondary)
                            }
                        }
                        Spacer()
                        if index == payload.defaultIndex {
                            Text("默认")
                                .font(.caption2)
                                .foregroundStyle(.tertiary)
                        }
                    }
                    .contentShape(Rectangle())
                    .padding(8)
                    .background(
                        selectIndex == index ? Color.accentColor.opacity(0.12) : Color.clear,
                        in: RoundedRectangle(cornerRadius: 8)
                    )
                    .overlay(
                        RoundedRectangle(cornerRadius: 8)
                            .stroke(selectIndex == index ? Color.accentColor.opacity(0.5) : Color.secondary.opacity(0.2))
                    )
                }
                .buttonStyle(.plain)
                .disabled(!card.isPending)
            }
            if payload.multiSelect {
                Text("注意：pi 侧声明该对话框支持多选，v0.1 仅回传单选结果。")
                    .font(.caption2)
                    .foregroundStyle(.orange)
            }
        }
    }

    private func confirmControls(_ payload: ConfirmPayload) -> some View {
        HStack(spacing: 10) {
            Text(payload.danger ? "该操作被标记为危险操作。" : "确认继续？")
                .font(.callout)
            Spacer()
            Button(payload.cancelLabel?.isEmpty == false ? payload.cancelLabel! : "取消") {
                confirmValue = false
            }
            .buttonStyle(.bordered)
            .tint(confirmValue ? Color.secondary : (payload.danger ? .red : .accentColor))
            .disabled(!card.isPending)

            Button(payload.confirmLabel?.isEmpty == false ? payload.confirmLabel! : "确认") {
                confirmValue = true
            }
            .buttonStyle(.borderedProminent)
            .tint(payload.danger ? .red : .accentColor)
            .disabled(!card.isPending)
        }
    }

    private func inputControls(_ payload: InputPayload) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            Group {
                if payload.secret {
                    SecureField(payload.placeholder ?? "", text: $inputText)
                } else {
                    TextField(payload.placeholder ?? "", text: $inputText)
                }
            }
            .textFieldStyle(.roundedBorder)
            .disabled(!card.isPending)
            HStack(spacing: 10) {
                if payload.secret {
                    Label("敏感输入（密文展示）", systemImage: "eye.slash")
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                }
                Spacer()
                if let maxLength = payload.maxLength {
                    Text("\(inputText.count) / \(maxLength)")
                        .font(.caption2)
                        .foregroundStyle(inputText.count > maxLength ? .red : .secondary)
                }
            }
        }
    }

    private func editorControls(_ payload: EditorPayload) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            TextEditor(text: $editorText)
                .font(.system(.callout, design: .monospaced))
                .frame(minHeight: 96, maxHeight: 220)
                .overlay(RoundedRectangle(cornerRadius: 6).stroke(.quaternary))
                .disabled(!card.isPending)
            HStack(spacing: 10) {
                Text("语言：\(payload.displayLanguage)")
                    .font(.caption2)
                    .foregroundStyle(.secondary)
                Spacer()
                if let maxBytes = payload.maxBytes {
                    Text("\(editorText.utf8.count) / \(maxBytes) 字节")
                        .font(.caption2)
                        .foregroundStyle(editorText.utf8.count > maxBytes ? .red : .secondary)
                }
            }
        }
    }

    // MARK: - 底部操作

    private var footer: some View {
        HStack(spacing: 10) {
            if let failure {
                Label(failure, systemImage: "exclamationmark.triangle.fill")
                    .font(.caption)
                    .foregroundStyle(.red)
                    .lineLimit(2)
            } else if let answered = card.answeredLabel, !card.isPending {
                Text(answered)
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            Spacer()
            if card.isPending {
                Button("取消") {
                    Task { await submit(cancelled: true) }
                }
                .disabled(submitting)

                Button {
                    Task { await submit(cancelled: false) }
                } label: {
                    if submitting {
                        ProgressView().controlSize(.small)
                    } else {
                        Text("提交")
                    }
                }
                .buttonStyle(.borderedProminent)
                .disabled(submitting || !canSubmit)
            }
        }
    }

    private var canSubmit: Bool {
        switch card.request.payload {
        case .select(let selectPayload):
            return selectIndex >= 0 && selectIndex < selectPayload.options.count
        case .confirm:
            return true
        case .input(let inputPayload):
            if let maxLength = inputPayload.maxLength, inputText.count > maxLength { return false }
            return !inputText.isEmpty || inputPayload.default != nil
        case .editor(let editorPayload):
            if let maxBytes = editorPayload.maxBytes, editorText.utf8.count > maxBytes { return false }
            return true
        }
    }

    private func prepare() {
        guard !prepared else { return }
        prepared = true
        switch card.request.payload {
        case .select(let payload):
            // 最保守默认项直接采用服务端给的 defaultIndex
            selectIndex = min(max(payload.defaultIndex, 0), max(payload.options.count - 1, 0))
        case .confirm(let payload):
            confirmValue = payload.default
        case .input(let payload):
            inputText = payload.default ?? ""
        case .editor(let payload):
            editorText = payload.initialText
        }
    }

    private func submit(cancelled: Bool) async {
        failure = nil
        submitting = true
        defer { submitting = false }

        let decision: PermissionDecision? = cancelled ? nil : currentDecision
        let error = await model.answerPermission(permissionId: card.id, decision: decision)
        if let error {
            failure = error.errorDescription ?? "\(error.code)：\(error.message)"
        }
    }

    private var currentDecision: PermissionDecision? {
        switch card.request.payload {
        case .select:
            return .select(index: selectIndex)
        case .confirm:
            return .confirm(confirmValue)
        case .input:
            return .input(inputText)
        case .editor:
            return .editor(editorText)
        }
    }
}

extension PermissionPayload {
    /// 只有 confirm 类型才有"危险"语义。
    var isDanger: Bool {
        if case .confirm(let payload) = self { return payload.danger }
        return false
    }
}
