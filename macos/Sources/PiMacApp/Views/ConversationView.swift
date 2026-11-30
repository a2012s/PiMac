import PiMacKit
import SwiftUI

/// 会话区：流式消息列表 + 就地权限卡 + 输入框。
struct ConversationView: View {
    @EnvironmentObject private var model: AppModel
    @FocusState private var composerFocused: Bool

    var body: some View {
        VStack(spacing: 0) {
            transcript
            Divider()
            composer
        }
    }

    private var transcript: some View {
        ScrollViewReader { proxy in
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 16) {
                    if model.sessions.messages.isEmpty {
                        placeholder
                    }
                    ForEach(model.sessions.messages) { message in
                        MessageRowView(message: message)
                            .id(message.id)
                    }
                }
                .padding(.horizontal, 20)
                .padding(.vertical, 16)
            }
            .onChange(of: model.sessions.messages.count) { _, _ in
                scrollToBottom(proxy)
            }
            .onChange(of: model.sessions.messages.last?.text) { _, _ in
                scrollToBottom(proxy)
            }
            .onAppear { scrollToBottom(proxy, animated: false) }
        }
    }

    private func scrollToBottom(_ proxy: ScrollViewProxy, animated: Bool = true) {
        guard let last = model.sessions.messages.last?.id else { return }
        if animated {
            withAnimation(.easeOut(duration: 0.15)) { proxy.scrollTo(last, anchor: .bottom) }
        } else {
            proxy.scrollTo(last, anchor: .bottom)
        }
    }

    private var placeholder: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("开始一轮对话")
                .font(.title3.weight(.semibold))
            Text("消息通过 PiCore 的 WebSocket 桥接转发给 pi 子进程；流式增量按 seq 严格递增渲染，重复或乱序的分片会被丢弃。")
                .font(.callout)
                .foregroundStyle(.secondary)
            if let error = model.lastError {
                Label(error, systemImage: "exclamationmark.triangle")
                    .font(.caption)
                    .foregroundStyle(.orange)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.vertical, 24)
    }

    private var composer: some View {
        VStack(alignment: .leading, spacing: 8) {
            if let error = model.sessions.lastError ?? model.lastError {
                HStack(spacing: 6) {
                    Image(systemName: "exclamationmark.triangle.fill")
                    Text(error)
                        .lineLimit(2)
                }
                .font(.caption)
                .foregroundStyle(.orange)
            }

            HStack(alignment: .bottom, spacing: 10) {
                TextField("给 pi 发一条消息…（⌘↩ 发送）", text: $model.composerText, axis: .vertical)
                    .textFieldStyle(.plain)
                    .lineLimit(1...8)
                    .focused($composerFocused)
                    .padding(10)
                    .background(Color(nsColor: .textBackgroundColor), in: RoundedRectangle(cornerRadius: 10))
                    .overlay(RoundedRectangle(cornerRadius: 10).stroke(.quaternary))
                    .disabled(model.serverMode == "readonly")

                if model.sessions.isStreaming {
                    Button {
                        Task { await model.abortTurn() }
                    } label: {
                        Label("中止", systemImage: "stop.fill")
                    }
                    .buttonStyle(.bordered)
                } else {
                    Button {
                        Task { await model.sendPrompt() }
                    } label: {
                        Label("发送", systemImage: "paperplane.fill")
                    }
                    .buttonStyle(.borderedProminent)
                    .disabled(
                        model.isSendingPrompt
                            || model.composerText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                    )
                }
            }

            HStack(spacing: 12) {
                Text(model.sessions.isStreaming ? "正在流式接收…" : "空闲")
                    .font(.caption2)
                    .foregroundStyle(.secondary)
                if model.sessions.acceptedDeltaCount > 0 {
                    Text("已接收 \(model.sessions.acceptedDeltaCount) 个分片 · 丢弃重复 \(model.sessions.droppedDeltaCount)")
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                }
                Spacer()
                if model.serverMode == "readonly" {
                    Text("服务端只读，发送已被禁用")
                        .font(.caption2)
                        .foregroundStyle(.orange)
                }
                Text("⌘K 命令面板")
                    .font(.caption2)
                    .foregroundStyle(.tertiary)
            }
        }
        .padding(14)
        .background(.regularMaterial)
    }
}

// MARK: - 单条消息

struct MessageRowView: View {
    let message: ChatMessage
    @EnvironmentObject private var model: AppModel
    @State private var showThinking = false

    private var segments: [MarkdownSegment] { MarkdownLite.segments(from: message.text) }

    private var permissionCards: [PermissionCenter.Card] {
        model.permissions.cards.filter { message.permissionIds.contains($0.id) }
    }

    var body: some View {
        HStack(alignment: .top, spacing: 10) {
            avatar
            VStack(alignment: .leading, spacing: 8) {
                header

                ForEach(message.toolRuns) { run in
                    ToolRunRow(run: run)
                }

                if !message.thinking.isEmpty {
                    DisclosureGroup(isExpanded: $showThinking) {
                        Text(message.thinking)
                            .font(.system(.caption, design: .monospaced))
                            .foregroundStyle(.secondary)
                            .textSelection(.enabled)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .padding(8)
                    } label: {
                        Label("思考过程（\(message.thinking.count) 字）", systemImage: "brain")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                }

                ForEach(segments) { segment in
                    segmentView(segment)
                }

                ForEach(permissionCards) { card in
                    PermissionCardView(card: card)
                }
            }
            Spacer(minLength: 0)
        }
    }

    private var avatar: some View {
        Image(systemName: iconName)
            .font(.system(size: 13, weight: .semibold))
            .foregroundStyle(.white)
            .frame(width: 26, height: 26)
            .background(avatarColor, in: RoundedRectangle(cornerRadius: 7))
    }

    private var iconName: String {
        switch message.role {
        case .user: return "person.fill"
        case .assistant: return "sparkles"
        case .system: return "gearshape.fill"
        }
    }

    private var avatarColor: Color {
        switch message.role {
        case .user: return .blue
        case .assistant: return .purple
        case .system: return .gray
        }
    }

    private var header: some View {
        HStack(spacing: 8) {
            Text(roleLabel)
                .font(.caption.weight(.semibold))
            if let createdAt = message.createdAt {
                Text(Self.timeFormatter.string(from: Date(timeIntervalSince1970: createdAt / 1000)))
                    .font(.caption2)
                    .foregroundStyle(.tertiary)
            }
            statusBadge
            Spacer()
        }
    }

    private var roleLabel: String {
        switch message.role {
        case .user: return "我"
        case .assistant: return "pi"
        case .system: return "系统"
        }
    }

    @ViewBuilder
    private var statusBadge: some View {
        switch message.status {
        case .streaming:
            Text("流式中")
                .font(.caption2)
                .padding(.horizontal, 6)
                .padding(.vertical, 2)
                .background(Color.accentColor.opacity(0.15), in: Capsule())
        case .aborted:
            Text("已中止")
                .font(.caption2)
                .foregroundStyle(.secondary)
        case .failed:
            Text("失败")
                .font(.caption2)
                .foregroundStyle(.red)
        case .done:
            EmptyView()
        }
    }

    @ViewBuilder
    private func segmentView(_ segment: MarkdownSegment) -> some View {
        switch segment.kind {
        case .text:
            Text(MarkdownLite.attributedText(segment.content))
                .textSelection(.enabled)
                .fixedSize(horizontal: false, vertical: true)
                .frame(maxWidth: .infinity, alignment: .leading)
        case .inlineCode:
            Text(segment.content)
                .font(.system(.callout, design: .monospaced))
                .padding(.horizontal, 5)
                .padding(.vertical, 1)
                .background(Color(nsColor: .controlBackgroundColor), in: RoundedRectangle(cornerRadius: 4))
        case .codeBlock:
            CodeBlockView(content: segment.content, language: segment.language)
        case .math:
            // v0.1 不引入 KaTeX：数学公式一律降级为等宽源码，原样可复制。
            VStack(alignment: .leading, spacing: 4) {
                HStack(spacing: 6) {
                    Image(systemName: "function")
                    Text("数学公式（降级为等宽文本）")
                    Spacer()
                    Button {
                        copy(segment.content)
                    } label: {
                        Image(systemName: "doc.on.doc")
                    }
                    .buttonStyle(.borderless)
                    .help("复制公式源码")
                }
                .font(.caption2)
                .foregroundStyle(.secondary)
                Text(segment.content)
                    .font(.system(.callout, design: .monospaced))
                    .textSelection(.enabled)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
            .padding(8)
            .background(Color(nsColor: .controlBackgroundColor), in: RoundedRectangle(cornerRadius: 8))
        }
    }

    private func copy(_ text: String) {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(text, forType: .string)
    }

    private static let timeFormatter: DateFormatter = {
        let formatter = DateFormatter()
        formatter.dateFormat = "HH:mm:ss"
        return formatter
    }()
}

// MARK: - 代码块

struct CodeBlockView: View {
    let content: String
    let language: String?

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack {
                Text(language ?? "code")
                    .font(.caption2)
                    .foregroundStyle(.secondary)
                Spacer()
                Button {
                    NSPasteboard.general.clearContents()
                    NSPasteboard.general.setString(content, forType: .string)
                } label: {
                    Image(systemName: "doc.on.doc")
                }
                .buttonStyle(.borderless)
                .help("复制代码")
            }
            ScrollView(.horizontal, showsIndicators: false) {
                Text(content)
                    .font(.system(.callout, design: .monospaced))
                    .textSelection(.enabled)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
        }
        .padding(10)
        .background(Color(nsColor: .textBackgroundColor), in: RoundedRectangle(cornerRadius: 8))
        .overlay(RoundedRectangle(cornerRadius: 8).stroke(.quaternary))
    }
}

// MARK: - 工具调用折叠行

struct ToolRunRow: View {
    let run: ToolRunGroup
    @State private var expanded = false

    var body: some View {
        DisclosureGroup(isExpanded: $expanded) {
            VStack(alignment: .leading, spacing: 4) {
                if let detail = run.detail {
                    Text(detail)
                        .font(.system(.caption, design: .monospaced))
                        .textSelection(.enabled)
                } else {
                    Text("（该工具没有可展开的参数详情）")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(8)
            .background(Color(nsColor: .controlBackgroundColor), in: RoundedRectangle(cornerRadius: 6))
        } label: {
            HStack(spacing: 6) {
                Image(systemName: statusIcon)
                    .foregroundStyle(statusColor)
                Text(run.name)
                    .font(.caption.weight(.semibold))
                    .padding(.horizontal, 5)
                    .padding(.vertical, 1)
                    .background(Color.secondary.opacity(0.14), in: RoundedRectangle(cornerRadius: 4))
                Text(run.summary)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                Spacer()
            }
        }
        .disclosureGroupStyle(.automatic)
        .padding(8)
        .background(Color.secondary.opacity(0.06), in: RoundedRectangle(cornerRadius: 8))
    }

    private var statusIcon: String {
        switch run.status {
        case .streaming: return "hourglass"
        case .done: return "checkmark.circle"
        case .failed: return "xmark.octagon"
        case .aborted: return "stop.circle"
        }
    }

    private var statusColor: Color {
        switch run.status {
        case .streaming: return .orange
        case .done: return .green
        case .failed: return .red
        case .aborted: return .secondary
        }
    }
}
