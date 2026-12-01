import PiMacKit
import SwiftUI

/// 会话区：流式消息列表 + 就地权限卡 + 输入框。
struct ConversationView: View {
    @EnvironmentObject private var model: AppModel
    @FocusState private var composerFocused: Bool
    /// 自动贴底的节流时刻：流式每 24ms 一帧，若每帧都带 withAnimation 滚一次，
    /// 动画会在主线程排队堆积（表现为界面越流越卡、最后像卡死）。
    @State private var lastAutoScrollAt: Double = 0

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
                autoScrollDuringStream(proxy)
            }
            .onAppear { scrollToBottom(proxy, animated: false) }
        }
    }

    /// 流式期间的贴底：最多每 150ms 一次，且不带动画（动画会排队叠加）。
    private func autoScrollDuringStream(_ proxy: ScrollViewProxy) {
        let now = Date().timeIntervalSince1970
        guard now - lastAutoScrollAt >= 0.15 else { return }
        lastAutoScrollAt = now
        guard let last = model.sessions.messages.last?.id else { return }
        proxy.scrollTo(last, anchor: .bottom)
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
                ErrorNotice(message: error)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.vertical, 24)
    }

    private var composer: some View {
        VStack(alignment: .leading, spacing: 8) {
            if let error = model.sessions.lastError ?? model.lastError {
                ErrorNotice(message: error)
            }

            HStack(alignment: .bottom, spacing: 10) {
                TextField("给 pi 发一条消息…（Enter 发送 · Shift+↩ 换行）", text: $model.composerText, axis: .vertical)
                    .textFieldStyle(.plain)
                    .lineLimit(1...8)
                    .focused($composerFocused)
                    .padding(10)
                    .background(Color(nsColor: .textBackgroundColor), in: RoundedRectangle(cornerRadius: 10))
                    .overlay(RoundedRectangle(cornerRadius: 10).stroke(.quaternary))
                    .disabled(model.serverMode == "readonly")
                    // 多行 TextField 默认把 Return 当换行，这里改成「Enter 直接发送」：
                    // Shift+Return 保留换行；空内容或正在流式时吞掉回车，避免插入空行。
                    .onKeyPress(.return, phases: .down) { press in
                        if press.modifiers.contains(.shift) { return .ignored }
                        guard !model.sessions.isStreaming,
                              !model.isSendingPrompt,
                              !model.composerText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                        else { return .handled }
                        Task { await model.sendPrompt() }
                        return .handled
                    }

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
                // 流式期间显示"已等待 / 静默"秒数：长思考和工具执行时界面不再看起来是死的。
                TimelineView(.periodic(from: .now, by: 1)) { context in
                    Text(progressText(now: context.date.timeIntervalSince1970, store: model.sessions))
                        .font(.caption2)
                        .foregroundStyle(model.sessions.isStreaming ? Color.accentColor : Color.secondary)
                }
                if model.sessions.acceptedDeltaCount > 0 {
                    Text("已接收 \(model.sessions.acceptedDeltaCount) 个分片 · 丢弃重复 \(model.sessions.droppedDeltaCount)")
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                }
                // 会话累计用量 + 上下文占用：对齐 pi TUI footer 的那一行。
                if let report = model.sessions.sessionUsage {
                    Text(sessionUsageLine(report))
                        .font(.caption2)
                        .foregroundStyle(.tertiary)
                        .textSelection(.enabled)
                        .help("累计输入 \(report.usage.input) · 输出 \(report.usage.output) · 缓存读 \(report.usage.cacheRead) · 缓存写 \(report.usage.cacheWrite) · 合计 \(report.usage.totalTokens) tokens · \(report.usage.requests) 次请求 · 上下文 \(report.contextTokens)/\(report.contextWindow)")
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

    /// Markdown 分段结果缓存：解析是按整段文本做的，若每次 body 重算都会重新解析，
    /// 流式期间（每 24ms 一帧）就是 O(n²)，界面会肉眼可见地卡住。
    @State private var segments: [MarkdownSegment] = []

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
                        // 折叠时不渲染正文：长思考（几千字）即使不可见也会参与布局，
                        // 流式期间每帧重排会直接拖垮主线程。
                        Group {
                            if showThinking {
                                Text(message.thinking)
                            } else {
                                EmptyView()
                            }
                        }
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

                if message.status == .streaming {
                    // 流式期间不做 Markdown 解析，只把文本丢给 Text：解析成本随长度线性增长、
                    // 而分片是每 24ms 一帧，加起来就是平方级的重解析。
                    Text(message.text.isEmpty ? " " : message.text)
                        .textSelection(.enabled)
                        .fixedSize(horizontal: false, vertical: true)
                        .frame(maxWidth: .infinity, alignment: .leading)
                } else {
                    ForEach(segments) { segment in
                        segmentView(segment)
                    }
                }

                ForEach(permissionCards) { card in
                    PermissionCardView(card: card)
                }
            }
            Spacer(minLength: 0)
        }
        .onAppear { refreshSegments() }
        .onChange(of: message.text) { _, _ in refreshSegments() }
        .onChange(of: message.status) { _, _ in refreshSegments() }
    }

    /// 只有非流式（已收尾）才解析 Markdown；流式期间清空，避免白算。
    private func refreshSegments() {
        guard message.status != .streaming else {
            if !segments.isEmpty { segments = [] }
            return
        }
        segments = MarkdownLite.segments(from: message.text)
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
            // pi 原生 TUI 的尾部状态：模型名 + ↑输入 ↓输出 R缓存 $费用。
            // 数据来自 usage.message 帧（pi 自己的 message.usage），口径完全一致。
            if message.role == .assistant, let usage = message.usage {
                Text(Self.usageLine(usage))
                    .font(.caption2)
                    .foregroundStyle(.tertiary)
                    .textSelection(.enabled)
                    .help("输入 \(usage.input) · 输出 \(usage.output) · 缓存读 \(usage.cacheRead) · 缓存写 \(usage.cacheWrite) · 合计 \(usage.totalTokens) tokens")
            }
            if message.role == .assistant, let name = message.model, !name.isEmpty {
                Text(name)
                    .font(.caption2)
                    .foregroundStyle(.tertiary)
            }
            Spacer()
        }
    }

    /// `↑12k ↓345 R8k $0.012`：与 pi footer 相同的记号，零值项不显示。
    static func usageLine(_ usage: TokenUsage) -> String {
        var parts: [String] = []
        if usage.input > 0 { parts.append("↑" + TokenFormat.short(usage.input)) }
        if usage.output > 0 { parts.append("↓" + TokenFormat.short(usage.output)) }
        if usage.cacheRead > 0 { parts.append("R" + TokenFormat.short(usage.cacheRead)) }
        if usage.cacheWrite > 0 { parts.append("W" + TokenFormat.short(usage.cacheWrite)) }
        if usage.cost.total > 0 { parts.append(String(format: "$%.3f", usage.cost.total)) }
        return parts.joined(separator: " ")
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

// MARK: - 用量展示文案

/// 会话级累计用量 + 上下文占用，对齐 pi TUI footer 的 `↑12k ↓345 R8k $0.012 6.7%/131k`。
/// 费用为 0 时（套餐制 / 本地模型）不显示 $ 段，避免一堆 `$0.000` 占地方。
func sessionUsageLine(_ report: SessionUsageReport) -> String {
    var parts: [String] = []
    if report.usage.input > 0 { parts.append("↑" + TokenFormat.short(report.usage.input)) }
    if report.usage.output > 0 { parts.append("↓" + TokenFormat.short(report.usage.output)) }
    if report.usage.cacheRead > 0 { parts.append("R" + TokenFormat.short(report.usage.cacheRead)) }
    if report.usage.cacheWrite > 0 { parts.append("W" + TokenFormat.short(report.usage.cacheWrite)) }
    if report.usage.cost > 0 { parts.append(String(format: "$%.3f", report.usage.cost)) }
    if report.contextWindow > 0 {
        parts.append("上下文 " + TokenFormat.context(
            tokens: report.contextTokens,
            window: report.contextWindow,
            percent: report.contextPercent
        ))
    }
    return parts.joined(separator: " · ")
}

// MARK: - 会话进度文案

/// 流式中的进度文案：`正在输出…（已 12s）` / `pi 正在思考或执行工具…（已 20s，静默 9s）`。
///
/// pi 跑工具、思考、读大文件时会长时间没有 delta，界面若只显示一个静态的"流式中"，
/// 用户无法区分"在干活"和"卡死了"。这里用本轮开始时刻 + 最近增量时刻换算出两个秒数。
@MainActor
func progressText(now: Double, store: SessionStore) -> String {
    guard store.isStreaming else { return "空闲" }
    guard let startedAt = store.turnStartedAt else { return "正在处理…" }
    let elapsed = max(0, Int(now - startedAt))
    guard let lastDelta = store.lastDeltaAt else {
        return "pi 正在思考…（已 \(elapsed)s）"
    }
    let silence = max(0, Int(now - lastDelta))
    if silence >= 3 {
        return "pi 正在思考或执行工具…（已 \(elapsed)s · 静默 \(silence)s）"
    }
    return "正在输出…（已 \(elapsed)s）"
}
