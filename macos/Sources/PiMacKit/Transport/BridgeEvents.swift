import Foundation

// MARK: - 连接状态

public enum ConnectionState: Equatable, Sendable {
    case idle
    case connecting
    case handshaking
    case ready(mode: String, serverVersion: String, protocolVersion: String)
    case waiting(attempt: Int, retryIn: TimeInterval)
    case stopped(reason: String)

    public var isReady: Bool {
        if case .ready = self { return true }
        return false
    }

    public var isReadOnly: Bool {
        if case .ready(let mode, _, _) = self { return mode == "readonly" }
        return false
    }

    public var label: String {
        switch self {
        case .idle: return "未连接"
        case .connecting: return "连接中…"
        case .handshaking: return "握手中…"
        case .ready(let mode, let serverVersion, let protocolVersion):
            let modeLabel = mode == "readonly" ? "只读" : "可写"
            return "已连接 PiCore \(serverVersion) · 协议 \(protocolVersion) · \(modeLabel)"
        case .waiting(let attempt, let retryIn):
            return String(format: "断线重连中（第 %d 次，%.1fs 后重试）", attempt, retryIn)
        case .stopped(let reason): return "已停止：\(reason)"
        }
    }

    public var shortLabel: String {
        switch self {
        case .idle: return "未连接"
        case .connecting, .handshaking: return "连接中"
        case .ready: return "已连接"
        case .waiting: return "重连中"
        case .stopped: return "已停止"
        }
    }
}

// MARK: - 客户端事件

public enum BridgeEvent: Sendable {
    case stateChanged(ConnectionState)
    case helloAck(HelloAck)
    case streamDelta(StreamDelta)
    case streamResend(StreamResend)
    case messageUser(MessageUser)
    case turnStarted(TurnStarted)
    case turnEnded(TurnEnded)
    case permissionRequest(UiRequest)
    case permissionResolved(UiResolved)
    case result(ResultMessage)
    case event(EventMessage)
    /// 单条 assistant 消息的 token 用量（`usage.message`）
    case usageMessage(MessageUsageReport)
    /// 会话级累计用量与上下文占用（`usage.session`）
    case usageSession(SessionUsageReport)
    /// 运行态快照（`session.state`：模型 / 思考等级 / Plan 模式）
    case sessionState(SessionStateMessage)
    case sessionChanged(projectId: String?, sessionId: String)
    case messages(MessagesResult)
    case serverError(BridgeErrorBody)
    case channelClosed(reason: String)
    case handshakeFailed(BridgeFailure)
    case unknown(type: String)
}

// MARK: - 退避策略

/// 指数退避：`initial * multiplier^(attempt-1)`，夹到 `maximum`，带 ±jitter 抖动。
public struct BackoffPolicy: Sendable, Equatable {
    public var initial: TimeInterval
    public var multiplier: Double
    public var maximum: TimeInterval
    public var jitter: Double
    /// 0 表示无限重试
    public var maxAttempts: Int

    public init(
        initial: TimeInterval = 0.5,
        multiplier: Double = 1.8,
        maximum: TimeInterval = 10,
        jitter: Double = 0.2,
        maxAttempts: Int = 0
    ) {
        self.initial = initial
        self.multiplier = multiplier
        self.maximum = maximum
        self.jitter = jitter
        self.maxAttempts = maxAttempts
    }

    public static let `default` = BackoffPolicy()

    /// 第 attempt 次重试的等待时长（attempt 从 1 开始）。
    public func delay(forAttempt attempt: Int, random: () -> Double = { Double.random(in: 0...1) }) -> TimeInterval {
        let index = max(attempt - 1, 0)
        let raw = initial * pow(multiplier, Double(index))
        let capped = min(raw, maximum)
        guard jitter > 0 else { return capped }
        let factor = 1 + (random() * 2 - 1) * jitter
        return max(0.05, capped * factor)
    }
}
