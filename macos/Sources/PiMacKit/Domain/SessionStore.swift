import Foundation

/// 会话状态机（视图层唯一的数据来源）。
///
/// 三条铁律：
/// 1. `stream.delta` 必须按 `messageId` 去重并保证 `seq` 单调，乱序/重复/续传统一在这里收敛；
/// 2. 转录权威在磁盘 `.jsonl`，界面重建必须走 `get_messages`/transcript，不能凭空拼接；
/// 3. 视图层只读本对象，禁止直接持有进程、Pipe 或 socket。
@MainActor
public final class SessionStore: ObservableObject {

    @Published public private(set) var messages: [ChatMessage] = []
    @Published public private(set) var activeTurnId: String?
    @Published public private(set) var sessionId: String?
    @Published public private(set) var lastError: String?
    @Published public private(set) var turnStatus: ChatStatus = .done
    @Published public private(set) var isStreaming: Bool = false
    /// 会话级累计用量与上下文占用（`usage.session` 帧；未收到时为 nil）。
    @Published public private(set) var sessionUsage: SessionUsageReport?
    /// 本轮开始的时刻与最近一次增量的时刻（秒）。界面用它显示"已等待 Ns / 静默 Ns"，
    /// 让长思考和工具执行期间有可见进度，而不是看起来卡死。
    public private(set) var turnStartedAt: Double?
    public private(set) var lastDeltaAt: Double?

    /// 统计：用于自检（重复包 / 乱序包被丢弃的数量）。
    public private(set) var acceptedDeltaCount = 0
    public private(set) var droppedDeltaCount = 0
    public private(set) var resendCount = 0

    /// 每个 messageId 已接收的最大 seq。
    private var highestSeq: [String: Int] = [:]
    /// messageId -> (seq -> 片段)，补发时按需精确重建文本。
    private var seqLedger: [String: [Int: (kind: StreamKind, text: String)]] = [:]
    private var userMessageCounter = 0
    /// 已经收到 `turn.ended` 的轮次。服务端正常情况下不会在 turn.ended 之后再发
    /// 本轮的 stream.delta；但广播队列与 tick 线程的调度曾导致「尾巴 delta 晚于
    /// turn.ended」到达，若照常 accept 会把 isStreaming 重新置真，界面永久卡在
    /// 「正在处理」。这里按 turnId 记住已结束轮次，迟到增量直接丢弃。
    private var endedTurnIds: Set<String> = []
    private var endedTurnOrder: [String] = []
    private let endedTurnLimit = 64

    public init() {}

    // MARK: - 生命周期

    public func reset() {
        messages = []
        activeTurnId = nil
        lastError = nil
        turnStatus = .done
        isStreaming = false
        sessionUsage = nil
        turnStartedAt = nil
        lastDeltaAt = nil
        highestSeq = [:]
        seqLedger = [:]
        endedTurnIds = []
        endedTurnOrder = []
    }

    public func switchSession(_ sessionId: String?) {
        reset()
        self.sessionId = sessionId
    }

    // MARK: - 轮次

    public func startTurn(_ started: TurnStarted) {
        // 同一 turnId 重新开始（正常不会发生）时解除「已结束」标记。
        forgetEndedTurn(started.turnId)
        activeTurnId = started.turnId
        if let sessionId = started.sessionId { self.sessionId = sessionId }
        turnStatus = .streaming
        isStreaming = true
        lastError = nil
        turnStartedAt = Date().timeIntervalSince1970
        lastDeltaAt = nil
    }

    /// 本地回显用户输入（服务端不会把 prompt 文本再回推一遍）。
    @discardableResult
    public func appendUserPrompt(_ text: String) -> String {
        userMessageCounter += 1
        let messageId = "local-user-\(userMessageCounter)-\(Int(Date().timeIntervalSince1970 * 1000))"
        messages.append(
            ChatMessage(
                messageId: messageId,
                role: .user,
                text: text,
                status: .done,
                createdAt: Date().timeIntervalSince1970
            )
        )
        return messageId
    }

    /// 撤回一条本地回显的用户消息（发送失败时用）。
    ///
    /// 只允许撤本地回显（messageId 前缀 `local-user-`）：服务端广播过的真消息不能从
    /// 这里消失，否则界面会与磁盘转录对不上。
    @discardableResult
    public func discardLocalUserMessage(_ messageId: String) -> Bool {
        guard messageId.hasPrefix("local-user-"),
              let index = messages.firstIndex(where: { $0.messageId == messageId }) else { return false }
        messages.remove(at: index)
        return true
    }

    /// 采纳服务端广播的 `message.user`（手机端发来的、或本机自己发的那条的权威版本）。
    ///
    /// 本机发 prompt 时会先本地回显一条，服务端随后把同一条消息也广播回来，
    /// 这里用服务端 messageId 接管那条回显，避免同一句话出现两遍；
    /// 来源不是本机（手机 / 终端 / 接口）时直接追加一条带来源标签的用户消息。
    @discardableResult
    public func adoptExternalUserMessage(_ user: MessageUser) -> String? {
        let text = user.text
        guard !text.isEmpty else { return nil }
        let createdAt = user.at.map { $0 > 1_000_000_000_000 ? $0 / 1000 : $0 } ?? Date().timeIntervalSince1970
        let messageId = user.messageId ?? "remote-user-\(userMessageCounter + 1)-\(Int(createdAt * 1000))"

        if let index = messages.firstIndex(where: { $0.messageId == messageId }) {
            // 断线重放同一条：只刷新正文与来源，不新增。
            messages[index].text = text
            messages[index].origin = user.origin
            messages[index].originLabel = user.originLabel
            return messages[index].messageId
        }

        if user.isLocalEcho,
           let index = messages.lastIndex(where: {
               $0.role == .user && $0.messageId.hasPrefix("local-user-") && $0.text == text
           }) {
            messages.remove(at: index)
        }

        userMessageCounter += 1
        messages.append(
            ChatMessage(
                messageId: messageId,
                role: .user,
                text: text,
                status: .done,
                createdAt: user.at ?? createdAt,
                origin: user.origin,
                originLabel: user.originLabel
            )
        )
        return messageId
    }

    public func finish(_ ended: TurnEnded) {
        rememberEndedTurn(ended.turnId)
        activeTurnId = nil
        isStreaming = false
        turnStartedAt = nil
        lastDeltaAt = nil
        switch ended.status {
        case "done": turnStatus = .done
        case "aborted": turnStatus = .aborted
        default: turnStatus = .failed
        }
        if let error = ended.error {
            lastError = "\(error.code)：\(error.message)"
        }
        // 收尾：把仍在 streaming 的消息与工具行标成终态，避免界面一直转圈。
        for index in messages.indices {
            if messages[index].status == .streaming {
                messages[index].status = turnStatus
            }
            for toolIndex in messages[index].toolRuns.indices
            where messages[index].toolRuns[toolIndex].status == .streaming {
                messages[index].toolRuns[toolIndex].status = turnStatus
            }
        }
    }

    public func failTurn(_ failure: BridgeFailure) {
        isStreaming = false
        activeTurnId = nil
        turnStatus = .failed
        lastError = "\(failure.code)：\(failure.message)"
        for index in messages.indices where messages[index].status == .streaming {
            messages[index].status = .failed
        }
    }

    // MARK: - 流式增量

    /// 收到一个 `stream.delta`。返回是否被接受（重复或乱序的包会被丢弃）。
    @discardableResult
    public func accept(_ delta: StreamDelta) -> Bool {
        // 迟到增量：该轮已经 turn.ended。文本若再并入会重新把消息标成 streaming，
        // 并让 isStreaming 永久为真（服务端明明已经 ready）。直接丢弃并计数。
        if endedTurnIds.contains(delta.turnId) {
            droppedDeltaCount += 1
            PiLog.warn("丢弃 turn.ended 之后的迟到增量：turnId=\(delta.turnId) seq=\(delta.seq)", "session")
            return false
        }
        let current = highestSeq[delta.messageId] ?? 0
        guard delta.seq > current else {
            droppedDeltaCount += 1
            return false
        }
        // 中间有洞：仍然渲染（文本是增量的，丢掉会更糟），但记录 seq 供排查。
        highestSeq[delta.messageId] = delta.seq
        acceptedDeltaCount += 1
        recordLedger(delta.messageId, seq: delta.seq, kind: delta.streamKind, text: delta.text)

        let messageIndex = indexOfMessage(delta.messageId, projectId: delta.projectId, turnId: delta.turnId)
        switch delta.streamKind {
        case .thinking:
            messages[messageIndex].thinking += delta.text
        case .text:
            messages[messageIndex].text += delta.text
        case .tool:
            // 工具类增量以事件为准，文本只是兜底展示
            if messages[messageIndex].text.isEmpty {
                messages[messageIndex].text += delta.text
            }
        }
        if messages[messageIndex].status != .streaming {
            messages[messageIndex].status = .streaming
        }
        isStreaming = true
        if turnStatus != .streaming { turnStatus = .streaming }
        lastDeltaAt = Date().timeIntervalSince1970
        return true
    }

    /// 一条 assistant 消息的用量：挂到对应消息上（消息还没建就先建一条）。
    public func applyMessageUsage(_ report: MessageUsageReport) {
        let index = indexOfMessage(report.messageId, projectId: report.projectId, turnId: report.turnId)
        messages[index].usage = report.usage
        if !report.model.isEmpty { messages[index].model = report.model }
    }

    /// 会话累计：口径与 pi footer 一致（全部 assistant 消息求和），服务端每次全量重算后覆盖。
    public func applySessionUsage(_ report: SessionUsageReport) {
        sessionUsage = report
    }

    /// 断线重连后的补发包。`fromSeq` 表示这段内当前 buffer 已覆盖的长度。
    public func apply(_ resend: StreamResend) {
        resendCount += 1
        let messageIndex = indexOfMessage(resend.messageId, projectId: resend.projectId, turnId: resend.turnId)
        let known = highestSeq[resend.messageId] ?? 0

        // 服务端补发是"权威重整"：同一 seq 的文本可能与本地切分不同（本地一条 AB，
        // 服务端两条 A/B）。所以用 seq -> 文本台账重建整段文本，而不是在本地文本上
        // 盲加或整段覆盖：既不会重复（seq 覆盖写），也不会丢掉 fromSeq 之前的前缀。
        guard !resend.deltas.isEmpty else { return }
        for chunk in resend.deltas {
            recordLedger(resend.messageId, seq: chunk.seq, kind: chunk.streamKind, text: chunk.text)
        }
        let maxSeq = resend.deltas.map(\.seq).max() ?? known
        highestSeq[resend.messageId] = max(known, maxSeq)
        rebuildText(messageIndex, messageId: resend.messageId)
        if resend.truncated {
            // 服务端 ring 已淘汰缺口之前的片段：正文开头不可补齐，宁可提示也不静默残缺
            PiLog.warn("补发不完整：messageId=\(resend.messageId) fromSeq=\(resend.fromSeq)", "session")
        }
    }

    /// 每个 messageId 的 seq -> (kind, text) 台账，用于补发时精确重建。
    private func recordLedger(_ messageId: String, seq: Int, kind: StreamKind, text: String) {
        var ledger = seqLedger[messageId] ?? [:]
        ledger[seq] = (kind, text)
        if ledger.count > 4096 {
            // 只保留最近的 seq，避免超长消息把内存吃穿
            let keep = ledger.keys.sorted().suffix(2048)
            ledger = ledger.filter { keep.contains($0.key) }
        }
        seqLedger[messageId] = ledger
    }

    /// 按 seq 顺序重建该消息的正文与思考流。
    private func rebuildText(_ messageIndex: Int, messageId: String) {
        guard let ledger = seqLedger[messageId] else { return }
        var text = ""
        var thinking = ""
        for seq in ledger.keys.sorted() {
            guard let entry = ledger[seq] else { continue }
            switch entry.kind {
            case .thinking: thinking += entry.text
            case .text, .tool: text += entry.text
            }
        }
        messages[messageIndex].text = text
        messages[messageIndex].thinking = thinking
    }

    // MARK: - 工具事件

    public func applyToolEvent(_ event: EventMessage) {
        guard let payload = ToolExecutionPayload(payload: event.payload) else { return }
        let targetIndex = messageIndexForTurn(event.turnId, fallbackMessageId: nil)

        switch event.event {
        case BridgeEventName.toolStart, BridgeEventName.toolUpdate:
            let summary = ToolSummarizer.summarize(name: payload.name, args: payload.args)
            if let existing = messages[targetIndex].toolRuns.firstIndex(where: { $0.toolCallId == payload.toolCallId }) {
                messages[targetIndex].toolRuns[existing].status = .streaming
            } else {
                messages[targetIndex].toolRuns.append(
                    ToolRunGroup(
                        toolCallId: payload.toolCallId,
                        name: payload.name,
                        summary: summary.summary,
                        detail: summary.detail,
                        status: .streaming,
                        startedAt: event.payload?["timestamp"]?.doubleValue
                    )
                )
            }
        case BridgeEventName.toolEnd:
            // 以 pi 的 isError 为准；JSON null 的 error 不是错误（只有非 null 才算失败）。
            let failed = payload.isError ?? (payload.error.map { !$0.isNull } ?? false)
            let status: ChatStatus = failed ? .failed : .done
            if let existing = messages[targetIndex].toolRuns.firstIndex(where: { $0.toolCallId == payload.toolCallId }) {
                messages[targetIndex].toolRuns[existing].status = status
                if let result = ToolSummarizer.resultSummary(result: payload.result, error: payload.error) {
                    messages[targetIndex].toolRuns[existing].detail = result
                }
            } else {
                let summary = ToolSummarizer.summarize(name: payload.name, args: payload.args)
                messages[targetIndex].toolRuns.append(
                    ToolRunGroup(
                        toolCallId: payload.toolCallId,
                        name: payload.name,
                        summary: summary.summary,
                        detail: ToolSummarizer.resultSummary(result: payload.result, error: payload.error),
                        status: status
                    )
                )
            }
        default:
            break
        }
    }

    /// 权限卡挂到当前消息上（就地渲染，不弹模态）。
    public func attachPermission(_ request: UiRequest) {
        // 服务端同一 permissionId 可能投递多次（on_open 与 deliver 各一次），全局去重：
        // 只按"同一消息内"去重时，非当前轮次每次都会新建消息，导致同一张卡挂两处。
        guard !messages.contains(where: { $0.permissionIds.contains(request.permissionId) }) else { return }
        let targetIndex = messageIndexForTurn(request.turnId, fallbackMessageId: request.messageId)
        messages[targetIndex].permissionIds.append(request.permissionId)
    }

    public func attachPermission(_ requests: [UiRequest]) {
        for request in requests { attachPermission(request) }
    }

    // MARK: - 历史重建（权威来源：磁盘 jsonl / get_messages）

    public func loadTranscript(_ raw: [JSONValue], sessionId: String? = nil) {
        reset()
        self.sessionId = sessionId
        var rebuilt: [ChatMessage] = []
        for (offset, entry) in raw.enumerated() {
            guard let message = TranscriptDecoder.message(from: entry, fallbackIndex: offset) else { continue }
            rebuilt.append(message)
        }
        messages = rebuilt
        turnStatus = .done
        isStreaming = false
    }

    // MARK: - 内部

    private func rememberEndedTurn(_ turnId: String) {
        guard !turnId.isEmpty else { return }
        if endedTurnIds.insert(turnId).inserted {
            endedTurnOrder.append(turnId)
        }
        // 只保留最近 N 轮，避免长时间会话无限增长。
        while endedTurnOrder.count > endedTurnLimit {
            let evicted = endedTurnOrder.removeFirst()
            endedTurnIds.remove(evicted)
        }
    }

    private func forgetEndedTurn(_ turnId: String) {
        guard endedTurnIds.remove(turnId) != nil else { return }
        endedTurnOrder.removeAll { $0 == turnId }
    }

    private func indexOfMessage(_ messageId: String, projectId: String?, turnId: String) -> Int {
        if let index = messages.firstIndex(where: { $0.messageId == messageId }) {
            return index
        }
        messages.append(
            ChatMessage(
                messageId: messageId,
                role: .assistant,
                status: .streaming,
                createdAt: Date().timeIntervalSince1970
            )
        )
        if activeTurnId == nil { activeTurnId = turnId }
        return messages.count - 1
    }

    /// 工具/权限事件只有 turnId，没有 messageId：优先落到该轮的消息上。
    private func messageIndexForTurn(_ turnId: String?, fallbackMessageId: String?) -> Int {
        if let fallbackMessageId, let index = messages.firstIndex(where: { $0.messageId == fallbackMessageId }) {
            return index
        }
        // 只有"当前轮次"才复用最后一条 assistant 消息；否则新建一条。
        // 之前无条件兜底到最后一条 assistant，会把新轮次（或另一个会话）的工具调用/
        // 权限卡挂到历史消息上，表现为卡片串会话、错轮次。
        if turnId == nil || turnId == activeTurnId,
           let last = messages.indices.last(where: { messages[$0].role == .assistant }) {
            return last
        }
        // 非当前轮次：复用该轮已经开出的消息，避免同一轮的工具事件/权限卡被拆到多条消息上。
        if let turnId, let existing = messages.firstIndex(where: { $0.messageId.hasPrefix("assistant-\(turnId)-") }) {
            return existing
        }
        let messageId = "assistant-\(turnId ?? "turn")-\(messages.count)"
        messages.append(
            ChatMessage(
                messageId: messageId,
                role: .assistant,
                status: .streaming,
                createdAt: Date().timeIntervalSince1970
            )
        )
        return messages.count - 1
    }
}

// MARK: - 转录解码（对 pi 的 jsonl 结构保持宽容）

public enum TranscriptDecoder {

    public static func message(from entry: JSONValue, fallbackIndex: Int) -> ChatMessage? {
        guard let object = entry.objectValue else { return nil }

        // 常见两种包裹：{"type":"message","message":{...}} 与裸 {"role":...,"content":...}
        let inner = object["message"]?.objectValue ?? object
        guard let roleRaw = inner["role"]?.stringValue else {
            // 非消息行（session 头、标题等）忽略
            return nil
        }

        let role: ChatRole
        switch roleRaw {
        case "user": role = .user
        case "assistant": role = .assistant
        default: role = .system
        }

        let (text, thinking, tools) = decodeContent(inner["content"], fallback: inner["text"]?.stringValue)
        if text.isEmpty && thinking.isEmpty && tools.isEmpty && role != .user {
            return nil
        }

        let messageId = inner["id"]?.stringValue
            ?? object["id"]?.stringValue
            ?? "history-\(fallbackIndex)-\(role.rawValue)"

        return ChatMessage(
            messageId: messageId,
            role: role,
            text: text,
            thinking: thinking,
            toolRuns: tools,
            status: .done,
            createdAt: (inner["timestamp"]?.doubleValue ?? object["timestamp"]?.doubleValue)
                ?? (inner["createdAt"]?.doubleValue ?? object["createdAt"]?.doubleValue)
        )
    }

    private static func decodeContent(_ content: JSONValue?, fallback: String?) -> (String, String, [ToolRunGroup]) {
        var text = ""
        var thinking = ""
        var tools: [ToolRunGroup] = []

        if let string = content?.stringValue {
            return (string, "", [])
        }

        if let blocks = content?.arrayValue {
            for block in blocks {
                guard let object = block.objectValue else {
                    if let raw = block.stringValue { text += raw }
                    continue
                }
                switch object["type"]?.stringValue {
                case "text":
                    text += object["text"]?.stringValue ?? ""
                case "thinking", "reasoning":
                    thinking += object["thinking"]?.stringValue ?? object["text"]?.stringValue ?? ""
                case "tool_use", "tool_call":
                    let name = object["name"]?.stringValue ?? "tool"
                    let callId = object["id"]?.stringValue ?? UUID().uuidString
                    let summary = ToolSummarizer.summarize(name: name, args: object["input"] ?? object["args"])
                    tools.append(
                        ToolRunGroup(
                            toolCallId: callId,
                            name: name,
                            summary: summary.summary,
                            detail: summary.detail,
                            status: .done
                        )
                    )
                case "tool_result":
                    let callId = object["tool_use_id"]?.stringValue ?? ""
                    if let index = tools.firstIndex(where: { $0.toolCallId == callId }) {
                        tools[index].detail = object["content"]?.compactDescription(limit: 160)
                    }
                default:
                    if let raw = object["text"]?.stringValue { text += raw }
                }
            }
        } else if let fallback {
            text = fallback
        }

        return (text, thinking, tools)
    }
}
