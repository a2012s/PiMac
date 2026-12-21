import Foundation

// MARK: - BridgeClient

/// Bridge WebSocket 客户端。
///
/// 职责：
/// - hello 握手（协议版本 / clientKind / lastSeq）、握手超时判定
/// - 断线后指数退避重连，并用 `hello.lastSeq` 请求 `stream.resend` 补齐
/// - 按 `messageId` 去重，保证 `seq` 严格递增后再向上抛（乱序/重复/续传都收敛在这里）
public actor BridgeClient {

    public struct Configuration: Sendable {
        public var url: URL
        public var token: String
        public var clientKind: String
        public var clientVersion: String
        public var protocolVersion: String
        public var deviceId: String
        public var capabilities: [String: Bool]
        public var handshakeTimeout: TimeInterval
        public var backoff: BackoffPolicy

        public init(
            url: URL,
            token: String,
            clientKind: String = "mac",
            clientVersion: String = BridgeConfiguration.clientVersion,
            protocolVersion: String = "1.0",
            deviceId: String = "mac-unknown",
            capabilities: [String: Bool] = ["session": true, "turn": true, "stream": true, "ui": true, "fs": true],
            handshakeTimeout: TimeInterval = 10,
            backoff: BackoffPolicy = BackoffPolicy()
        ) {
            self.url = url
            self.token = token
            self.clientKind = clientKind
            self.clientVersion = clientVersion
            self.protocolVersion = protocolVersion
            self.deviceId = deviceId
            self.capabilities = capabilities
            self.handshakeTimeout = handshakeTimeout
            self.backoff = backoff
        }

        public init(bridge: BridgeConfiguration, backoff: BackoffPolicy = BackoffPolicy()) {
            self.init(
                url: bridge.webSocketURL,
                token: bridge.token,
                clientKind: bridge.clientKind,
                clientVersion: bridge.clientVersion,
                protocolVersion: bridge.protocolVersion,
                deviceId: bridge.deviceId,
                backoff: backoff
            )
        }
    }

    public nonisolated let events: AsyncStream<BridgeEvent>

    private let continuation: AsyncStream<BridgeEvent>.Continuation
    private let configuration: Configuration
    private let urlSession: URLSession

    private var state: ConnectionState = .idle
    private var task: URLSessionWebSocketTask?
    private var runTask: Task<Void, Never>?
    private var receiveTask: Task<Void, Never>?

    private var ackWaiter: CheckedContinuation<HelloAck, Error>?
    private var pendingAck: HelloAck?
    private var pendingHandshakeFailure: BridgeFailure?
    /// 本次 connectOnce 是否已判定握手超时（防止超时之后注册的等待者永久悬空）。
    private var handshakeTimedOut = false

    private var closedFlag = true
    private var closedWaiter: CheckedContinuation<Void, Never>?

    /// messageId -> 已接收的最大 seq
    private var highestSeq: [String: Int] = [:]
    private var lastSeqOrder: [String] = []
    private var currentTurnId: String?
    private var resumeProjectId: String?
    private var negotiated: HelloAck?
    private var observedDeltas = 0

    /// 自建 session 的 delegate：只有它能收到 didOpen，用于"等连接真正打开再发 hello"。
    private let openCenterHolder: WebSocketOpenCenter
    private let ownsSession: Bool

    public init(configuration: Configuration, urlSession: URLSession? = nil) {
        var captured: AsyncStream<BridgeEvent>.Continuation?
        self.events = AsyncStream<BridgeEvent>(bufferingPolicy: .bufferingNewest(8192)) { continuation in
            captured = continuation
        }
        self.continuation = captured!
        self.configuration = configuration
        if let urlSession {
            self.urlSession = urlSession
            self.openCenterHolder = WebSocketOpenCenter()
            self.ownsSession = false
        } else {
            let delegate = WebSocketOpenCenter()
            self.openCenterHolder = delegate
            self.urlSession = URLSession(configuration: .default, delegate: delegate, delegateQueue: nil)
            self.ownsSession = true
        }
    }

    // MARK: - 生命周期

    public func start() {
        guard runTask == nil else { return }
        runTask = Task { [weak self] in
            await self?.runLoop()
        }
    }

    public func stop(reason: String = "手动停止") {
        runTask?.cancel()
        runTask = nil
        receiveTask?.cancel()
        if let socket = task {
            openCenterHolder.detach(taskIdentifier: socket.taskIdentifier, error: BridgeFailure(code: "WS_CLOSED", message: "客户端主动停止。"))
        }
        task?.cancel(with: .goingAway, reason: nil)
        task = nil
        closedFlag = true
        resumeClosedWaiter()
        setState(.stopped(reason: reason))
    }

    public func currentState() -> ConnectionState { state }

    public func helloAck() -> HelloAck? { negotiated }

    public func deltaCount() -> Int { observedDeltas }

    public func lastSeqSnapshot() -> [String: Int] { highestSeq }

    /// 断点续传上下文：当前项目（服务端要求 hello 里带 projectId 才会重放）。
    public func setResumeProject(_ projectId: String?) {
        resumeProjectId = projectId
        PiLog.info("续传上下文 projectId=\(projectId ?? "nil")", "bridge")
    }

    // MARK: - 主循环

    private func runLoop() async {
        var attempt = 0
        while !Task.isCancelled {
            do {
                try await connectOnce()
                // connectOnce 正常返回意味着连接已被对端关闭
                throw BridgeFailure(code: "WS_CLOSED", message: "PiCore 主动关闭了连接。")
            } catch {
                if Task.isCancelled { break }
                let failure = (error as? BridgeFailure)
                    ?? BridgeFailure(code: "WS_ERROR", message: "连不上 PiCore 后端（\(error.localizedDescription)）。")
                PiLog.warn("连接失败：\(failure.code) \(failure.message)", "bridge")
                continuation.yield(.handshakeFailed(failure))
                attempt += 1
                if configuration.backoff.maxAttempts > 0, attempt > configuration.backoff.maxAttempts {
                    setState(.stopped(reason: "重连次数超过上限（\(configuration.backoff.maxAttempts)）"))
                    break
                }
                let delay = configuration.backoff.delay(forAttempt: attempt)
                setState(.waiting(attempt: attempt, retryIn: delay))
                PiLog.info(String(format: "%.2fs 后重连（第 %d 次）", delay, attempt), "bridge")
                try? await Task.sleep(nanoseconds: UInt64(delay * 1_000_000_000))
            }
        }
        if Task.isCancelled {
            setState(.stopped(reason: "任务结束"))
        }
    }

    private func connectOnce() async throws {
        setState(.connecting)
        pendingAck = nil
        pendingHandshakeFailure = nil
        handshakeTimedOut = false
        closedFlag = false

        guard var components = URLComponents(url: configuration.url, resolvingAgainstBaseURL: false) else {
            throw BridgeFailure(code: "BAD_URL", message: "WebSocket 地址无效。")
        }
        // token 走 query（服务端同时支持 Authorization 头，但 URLSessionWebSocketTask 不方便设头）
        var items = components.queryItems ?? []
        items.append(URLQueryItem(name: "token", value: configuration.token))
        components.queryItems = items
        guard let url = components.url else {
            throw BridgeFailure(code: "BAD_URL", message: "WebSocket 地址无效。")
        }

        let socket = urlSession.webSocketTask(with: url)
        task = socket
        socket.resume()
        PiLog.info("WebSocket 已发起：\(configuration.url.absoluteString)（token 省略）", "bridge")

        // resume() 之后 async send/receive 会立刻报 "Socket is not connected"，
        // 必须等 didOpen 回调后才能发 hello。
        if ownsSession {
            do {
                try await openCenterHolder.waitOpen(taskIdentifier: socket.taskIdentifier, timeout: configuration.handshakeTimeout)
            } catch {
                socket.cancel(with: .goingAway, reason: nil)
                task = nil
                throw error
            }
        }
        guard !Task.isCancelled else {
            socket.cancel(with: .goingAway, reason: nil)
            task = nil
            throw CancellationError()
        }

        receiveTask = Task { [weak self, socket] in
            await self?.receiveLoop(socket)
        }

        setState(.handshaking)
        let ack = try await performHandshake(on: socket)
        negotiated = ack
        setState(.ready(mode: ack.mode, serverVersion: ack.serverVersion, protocolVersion: ack.protocolVersion))
        PiLog.info("握手成功：server=\(ack.serverVersion) protocol=\(ack.protocolVersion) mode=\(ack.mode)", "bridge")

        await waitForChannelClose()
        receiveTask = nil
        task = nil
    }

    private func receiveLoop(_ socket: URLSessionWebSocketTask) async {
        while !Task.isCancelled {
            do {
                let message = try await socket.receive()
                switch message {
                case .data(let data):
                    handleIncoming(data)
                case .string(let text):
                    if let data = text.data(using: .utf8) {
                        handleIncoming(data)
                    }
                @unknown default:
                    break
                }
            } catch {
                if !Task.isCancelled {
                    PiLog.warn("WS 接收终止：\(error.localizedDescription)", "bridge")
                }
                break
            }
        }
        closedFlag = true
        if ackWaiter != nil {
            pendingHandshakeFailure = BridgeFailure(code: "WS_CLOSED", message: "握手期间连接被关闭。")
            failPendingAck()
        }
        resumeClosedWaiter()
        if state.isReady {
            continuation.yield(.channelClosed(reason: "socket closed"))
        }
    }

    // MARK: - 握手

    private func performHandshake(on socket: URLSessionWebSocketTask) async throws -> HelloAck {
        let hello = helloMessage()
        try await sendRaw(hello, on: socket)

        return try await withThrowingTaskGroup(of: HelloAck.self) { group in
            group.addTask { try await self.waitForAck() }
            group.addTask {
                let timeout = await self.handshakeTimeoutSeconds()
                try await Task.sleep(nanoseconds: UInt64(timeout * 1_000_000_000))
                // 关键：必须先把挂起的 ack 等待者唤醒（抛出超时），否则
                // withThrowingTaskGroup 退出作用域时会等待这个永不结束的子任务，
                // performHandshake 永久挂起 → connectOnce 不返回 → 重连循环停摆。
                await self.timeoutPendingAck(BridgeFailure.handshakeTimeout)
                throw BridgeFailure.handshakeTimeout
            }
            guard let first = try await group.next() else {
                self.timeoutPendingAck(BridgeFailure.handshakeTimeout)
                throw BridgeFailure.handshakeTimeout
            }
            group.cancelAll()
            return first
        }
    }

    /// 握手超时：置标志并唤醒等待者。标志保证超时之后才注册的等待者也不会悬空。
    private func timeoutPendingAck(_ failure: BridgeFailure) {
        handshakeTimedOut = true
        if ackWaiter != nil {
            pendingHandshakeFailure = failure
            failPendingAck()
        }
    }

    private func handshakeTimeoutSeconds() -> TimeInterval { configuration.handshakeTimeout }

    private func waitForAck() async throws -> HelloAck {
        if handshakeTimedOut { throw BridgeFailure.handshakeTimeout }
        if let ack = pendingAck {
            pendingAck = nil
            return ack
        }
        if let failure = pendingHandshakeFailure {
            pendingHandshakeFailure = nil
            throw failure
        }
        return try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<HelloAck, Error>) in
            self.ackWaiter = continuation
        }
    }

    private func failPendingAck() {
        guard let waiter = ackWaiter else { return }
        ackWaiter = nil
        waiter.resume(throwing: pendingHandshakeFailure ?? BridgeFailure(code: "WS_CLOSED", message: "连接已关闭。"))
    }

    private func helloMessage() -> JSONValue {
        var object: [String: JSONValue] = [
            "type": .string("hello"),
            "id": .string("hello-\(UUID().uuidString.prefix(8))"),
            "protocolVersion": .string(configuration.protocolVersion),
            "clientKind": .string(configuration.clientKind),
            "clientVersion": .string(configuration.clientVersion),
            "deviceId": .string(configuration.deviceId),
            "capabilities": .object(configuration.capabilities.mapValues { .bool($0) }),
        ]
        if !highestSeq.isEmpty {
            object["lastSeq"] = .object(highestSeq.mapValues { .number(Double($0)) })
        }
        if let resumeProjectId {
            object["projectId"] = .string(resumeProjectId)
        }
        if let currentTurnId {
            object["turnId"] = .string(currentTurnId)
        }
        return .object(object)
    }

    // MARK: - 关闭等待

    private func waitForChannelClose() async {
        if closedFlag { return }
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            self.closedWaiter = continuation
        }
    }

    private func resumeClosedWaiter() {
        guard let waiter = closedWaiter else { return }
        closedWaiter = nil
        waiter.resume()
    }

    // MARK: - 收包

    private func handleIncoming(_ data: Data) {
        let decoder = JSONDecoder()
        guard let envelope = try? decoder.decode(Envelope.self, from: data) else {
            PiLog.warn("收到无法解析的消息（\(data.count) 字节）", "bridge")
            continuation.yield(.unknown(type: "<unparsable>"))
            return
        }
        switch envelope.type {
        case "hello.ack":
            if let ack = try? decoder.decode(HelloAck.self, from: data) {
                if let waiter = ackWaiter {
                    ackWaiter = nil
                    waiter.resume(returning: ack)
                } else {
                    pendingAck = ack
                }
                continuation.yield(.helloAck(ack))
            } else {
                pendingHandshakeFailure = BridgeFailure(code: "BAD_HELLO", message: "hello.ack 解析失败。")
                failPendingAck()
            }

        case "error":
            if let message = try? decoder.decode(ErrorMessage.self, from: data) {
                if ackWaiter != nil {
                    pendingHandshakeFailure = BridgeFailure(body: message.error)
                    failPendingAck()
                }
                PiLog.warn("服务端错误：\(message.error.code) \(message.error.message)", "bridge")
                continuation.yield(.serverError(message.error))
            }

        case "stream.delta":
            guard let delta = try? decoder.decode(StreamDelta.self, from: data) else {
                PiLog.warn("stream.delta 解码失败：\(String(data: data, encoding: .utf8)?.prefix(200) ?? "<binary>")", "bridge")
                return
            }
            if let accepted = accept(delta) {
                observedDeltas += 1
                PiLog.info("收到 delta messageId=\(accepted.messageId) seq=\(accepted.seq) kind=\(accepted.kind) len=\(accepted.text.count)", "bridge")
                continuation.yield(.streamDelta(accepted))
            } else {
                PiLog.warn("delta 被判重丢弃 messageId=\(delta.messageId) seq=\(delta.seq) 已记录=\(highestSeq[delta.messageId] ?? 0)", "bridge")
            }

        case "stream.resend":
            guard let resend = try? decoder.decode(StreamResend.self, from: data) else { return }
            PiLog.info("收到补发：\(resend.messageId) fromSeq=\(resend.fromSeq) 共 \(resend.deltas.count) 条", "bridge")
            // 补发只交给 SessionStore.apply 单点消费：这里若再 accept 并逐条 yield
            // streamDelta，同一批片段会被消费两次（highestSeq 被推进后 apply 会走
            // "覆盖"分支，把已渲染的前缀清掉），表现为历史内容被新流覆盖、丢字。
            continuation.yield(.streamResend(resend))

        case "message.user":
            if let user = try? decoder.decode(MessageUser.self, from: data) {
                continuation.yield(.messageUser(user))
            }

        case "turn.started":
            if let started = try? decoder.decode(TurnStarted.self, from: data) {
                currentTurnId = started.turnId
                continuation.yield(.turnStarted(started))
            }

        case "turn.ended":
            if let ended = try? decoder.decode(TurnEnded.self, from: data) {
                if currentTurnId == ended.turnId {
                    currentTurnId = nil
                }
                continuation.yield(.turnEnded(ended))
            }

        case "ui.request":
            if let request = try? decoder.decode(UiRequest.self, from: data) {
                PiLog.info("权限请求：\(request.permissionId) kind=\(request.payload.kind)", "bridge")
                continuation.yield(.permissionRequest(request))
            } else {
                PiLog.warn("ui.request 解析失败（可能是不支持的对话框类型）", "bridge")
                continuation.yield(.unknown(type: "ui.request.unsupported"))
            }

        case "ui.resolved":
            if let resolved = try? decoder.decode(UiResolved.self, from: data) {
                continuation.yield(.permissionResolved(resolved))
            }

        case "result":
            if let result = try? decoder.decode(ResultMessage.self, from: data) {
                if result.action == "prompt", let turnId = result.turnId {
                    currentTurnId = turnId
                }
                continuation.yield(.result(result))
            }

        case "event":
            if let event = try? decoder.decode(EventMessage.self, from: data) {
                continuation.yield(.event(event))
            }

        case "usage.message":
            if let report = try? decoder.decode(MessageUsageReport.self, from: data) {
                continuation.yield(.usageMessage(report))
            } else {
                PiLog.warn("usage.message 解码失败：\(String(data: data, encoding: .utf8)?.prefix(200) ?? "<binary>")", "bridge")
            }

        case "usage.session":
            if let report = try? decoder.decode(SessionUsageReport.self, from: data) {
                continuation.yield(.usageSession(report))
            } else {
                PiLog.warn("usage.session 解码失败：\(String(data: data, encoding: .utf8)?.prefix(200) ?? "<binary>")", "bridge")
            }

        case "session.state":
            if let state = try? decoder.decode(SessionStateMessage.self, from: data) {
                continuation.yield(.sessionState(state))
            }

        case "session.created", "session.switched":
            if let changed = try? decoder.decode(SessionChangedMessage.self, from: data) {
                continuation.yield(.sessionChanged(projectId: changed.projectId, sessionId: changed.sessionId ?? ""))
            }

        case "messages.result":
            if let messages = try? decoder.decode(MessagesResult.self, from: data) {
                continuation.yield(.messages(messages))
            }

        case "ping":
            Task { try? await self.sendObject(["type": .string("pong")]) }

        case "pong":
            break

        default:
            continuation.yield(.unknown(type: envelope.type))
        }
    }

    /// seq 去重：相同 messageId 只接受更大的 seq，保证 UI 顺序稳定。
    private func accept(_ delta: StreamDelta) -> StreamDelta? {
        let current = highestSeq[delta.messageId] ?? 0
        guard delta.seq > current else { return nil }
        highestSeq[delta.messageId] = delta.seq
        lastSeqOrder.removeAll { $0 == delta.messageId }
        lastSeqOrder.append(delta.messageId)
        if lastSeqOrder.count > 512 {
            // 只淘汰顺序记录，不动 highestSeq：highestSeq 就是 hello.lastSeq 的来源，
            // 一旦清掉，重连时该 messageId 会以 lastSeq=0 上报，服务端按"全量补发"
            // 回放整个 ring，客户端重复追加整段历史并瞬时吃掉大量内存。
            lastSeqOrder.removeFirst()
        }
        return delta
    }

    // MARK: - 发送

    private func setState(_ newState: ConnectionState) {
        guard state != newState else { return }
        state = newState
        continuation.yield(.stateChanged(newState))
    }

    private func sendRaw(_ value: JSONValue, on socket: URLSessionWebSocketTask) async throws {
        try await socket.send(.string(try Self.jsonText(value)))
    }

    /// 统一把 JSONValue 编成文本帧。协议层一律走文本帧：PiCore 侧按
    /// `receive_text()` 取首帧，binary 会被判为非法消息并直接断开。
    static func jsonText(_ value: JSONValue) throws -> String {
        let data = try JSONEncoder().encode(value)
        guard let text = String(data: data, encoding: .utf8) else {
            throw BridgeFailure(code: "ENCODE_FAILED", message: "消息编码为 UTF-8 失败。")
        }
        return text
    }

    @discardableResult
    public func sendObject(_ object: [String: JSONValue]) async throws -> String {
        guard let socket = task, state.isReady else {
            throw BridgeFailure.notConnected
        }
        var payload = object
        let identifier = payload["id"]?.stringValue ?? UUID().uuidString
        payload["id"] = .string(identifier)
        try await socket.send(.string(try Self.jsonText(.object(payload))))
        return identifier
    }

    // MARK: - 业务消息

    @discardableResult
    public func prompt(
        projectId: String,
        text: String,
        sessionId: String? = nil,
        model: String? = nil,
        thinking: String? = nil
    ) async throws -> String {
        var object: [String: JSONValue] = [
            "type": .string("prompt"),
            "projectId": .string(projectId),
            "text": .string(text),
        ]
        if let sessionId { object["sessionId"] = .string(sessionId) }
        if let model { object["model"] = .string(model) }
        if let thinking { object["thinking"] = .string(thinking) }
        return try await sendObject(object)
    }

    @discardableResult
    public func steer(projectId: String, text: String) async throws -> String {
        try await sendObject([
            "type": .string("steer"),
            "projectId": .string(projectId),
            "text": .string(text),
        ])
    }

    @discardableResult
    public func abort(projectId: String) async throws -> String {
        try await sendObject([
            "type": .string("abort"),
            "projectId": .string(projectId),
        ])
    }

    @discardableResult
    public func newSession(projectId: String) async throws -> String {
        try await sendObject([
            "type": .string("new_session"),
            "projectId": .string(projectId),
        ])
    }

    @discardableResult
    public func switchSession(projectId: String, sessionId: String) async throws -> String {
        try await sendObject([
            "type": .string("switch_session"),
            "projectId": .string(projectId),
            "sessionId": .string(sessionId),
        ])
    }

    @discardableResult
    public func getMessages(projectId: String, sessionId: String? = nil) async throws -> String {
        var object: [String: JSONValue] = [
            "type": .string("get_messages"),
            "projectId": .string(projectId),
        ]
        if let sessionId { object["sessionId"] = .string(sessionId) }
        return try await sendObject(object)
    }

    @discardableResult
    public func compactSession(projectId: String, instructions: String? = nil) async throws -> String {
        var object: [String: JSONValue] = [
            "type": .string("compact"),
            "projectId": .string(projectId),
        ]
        if let instructions { object["instructions"] = .string(instructions) }
        return try await sendObject(object)
    }

    // MARK: - 控制面：模型 / 思考等级 / Plan 模式

    @discardableResult
    public func getState(projectId: String) async throws -> String {
        try await sendObject([
            "type": .string("get_state"),
            "projectId": .string(projectId),
        ])
    }

    @discardableResult
    public func getAvailableModels(projectId: String) async throws -> String {
        try await sendObject([
            "type": .string("get_available_models"),
            "projectId": .string(projectId),
        ])
    }

    @discardableResult
    public func setModel(projectId: String, provider: String, modelId: String) async throws -> String {
        try await sendObject([
            "type": .string("set_model"),
            "projectId": .string(projectId),
            "provider": .string(provider),
            "modelId": .string(modelId),
        ])
    }

    @discardableResult
    public func cycleModel(projectId: String) async throws -> String {
        try await sendObject([
            "type": .string("cycle_model"),
            "projectId": .string(projectId),
        ])
    }

    @discardableResult
    public func setThinkingLevel(projectId: String, level: String) async throws -> String {
        try await sendObject([
            "type": .string("set_thinking_level"),
            "projectId": .string(projectId),
            "level": .string(level),
        ])
    }

    @discardableResult
    public func cycleThinkingLevel(projectId: String) async throws -> String {
        try await sendObject([
            "type": .string("cycle_thinking_level"),
            "projectId": .string(projectId),
        ])
    }

    @discardableResult
    public func setPlanMode(projectId: String, enabled: Bool) async throws -> String {
        try await sendObject([
            "type": .string("set_plan_mode"),
            "projectId": .string(projectId),
            "enabled": .bool(enabled),
        ])
    }

    /// 回传权限决定。`answer` 必须是整包对象，服务端做严格校验（选项不得改写）。
    @discardableResult
    public func respondPermission(
        permissionId: String,
        projectId: String?,
        decision: PermissionDecision
    ) async throws -> String {
        var object: [String: JSONValue] = [
            "type": .string("ui.response"),
            "permissionId": .string(permissionId),
            "answer": decision.answerObject,
        ]
        if let projectId { object["projectId"] = .string(projectId) }
        PiLog.info("发送 ui.response \(permissionId)：\(decision.auditLabel)", "bridge")
        return try await sendObject(object)
    }

    /// 用户主动关闭（不发 answer，交给 PiCore 收尾）。
    @discardableResult
    public func cancelPermission(permissionId: String, projectId: String?) async throws -> String {
        var object: [String: JSONValue] = [
            "type": .string("ui.response"),
            "permissionId": .string(permissionId),
            "cancelled": .bool(true),
        ]
        if let projectId { object["projectId"] = .string(projectId) }
        return try await sendObject(object)
    }
}
