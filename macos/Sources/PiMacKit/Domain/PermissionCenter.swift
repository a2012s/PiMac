import Foundation

/// 权限确认中心（客户端侧）。
///
/// 职责边界（与 PiCore 的 `PermissionCenter` 对称）：
/// - 只做"展示 → 收集决定 → 回传"，不做策略判断；
/// - 选项**逐字呈现**，不裁剪、不改写、不重新排序（服务端会做 strict 校验）；
/// - 超时自动关闭，不代替用户作答；关闭后卡片置灰保留现场。
@MainActor
public final class PermissionCenter: ObservableObject {

    /// 一张权限卡的运行时状态。
    public struct Card: Identifiable, Sendable, Equatable {
        public enum State: String, Sendable {
            case pending
            case answered
            case expired
            case closed
        }

        public let request: UiRequest
        public let receivedAt: Date
        public var state: State
        public var answeredLabel: String?

        public var id: String { request.permissionId }

        public var deadline: Date? {
            guard let deadlineAt = request.deadlineAt else { return nil }
            return Date(timeIntervalSince1970: deadlineAt)
        }

        public var isPending: Bool { state == .pending }
    }

    @Published public private(set) var cards: [Card] = []
    @Published public private(set) var lastSentDecision: String?

    /// 由运行时注入：把 `ui.response` 发到 WS。
    public var sendDecision: (@MainActor (String, PermissionDecision) async -> BridgeFailure?)?

    private var expiryTasks: [String: Task<Void, Never>] = [:]

    public init() {}

    // MARK: - 查询

    public var pendingCards: [Card] { cards.filter { $0.isPending } }

    public func card(for permissionId: String) -> Card? {
        cards.first { $0.request.permissionId == permissionId }
    }

    public func pendingRequests() -> [UiRequest] {
        pendingCards.map(\.request)
    }

    /// 保守默认值：`select` 用服务端给的 defaultIndex（fake_pi 默认落在"取消/拒绝"项），
    /// `confirm` 用 payload.default（默认 false），其余不预填。
    public func conservativeDefaultIndex(for request: UiRequest) -> Int? {
        if case .select(let payload) = request.payload {
            return min(max(payload.defaultIndex, 0), max(payload.options.count - 1, 0))
        }
        return nil
    }

    public func conservativeConfirmValue(for request: UiRequest) -> Bool {
        if case .confirm(let payload) = request.payload { return payload.default }
        return false
    }

    // MARK: - 生命周期

    public func open(_ request: UiRequest) {
        if let index = cards.firstIndex(where: { $0.request.permissionId == request.permissionId }) {
            // 服务端可能对同一 permissionId 重复投递（on_open 与 deliver 各一次）：
            // 已作答/已关闭/已超时的卡片不复活，否则用户刚点完的卡会重新变回待处理。
            guard cards[index].state == .pending else { return }
            cards[index] = Card(request: request, receivedAt: cards[index].receivedAt, state: .pending)
            scheduleExpiry(for: request)
            return
        }
        cards.append(Card(request: request, receivedAt: Date(), state: .pending))
        scheduleExpiry(for: request)
        trimFinished()
    }

    /// 终态卡片只保留最近一部分：一轮对话可能开很多权限卡，全留在内存里会持续膨胀，
    /// 且 UI 每次 body 都要遍历整张表。
    private func trimFinished(keeping limit: Int = 40) {
        let finished = cards.indices.filter { !cards[$0].isPending }
        guard finished.count > limit else { return }
        let drop = Set(finished.prefix(finished.count - limit))
        cards = cards.enumerated().filter { !drop.contains($0.offset) }.map(\.element)
    }

    public func open(_ requests: [UiRequest]) {
        for request in requests { open(request) }
    }

    /// 服务端广播的终态（`ui.resolved`）：把卡片置为 answered/closed/expired。
    ///
    /// 这是"卡片状态变化"的唯一权威来源；`ui.request` 只负责首次建卡，
    /// 因此不再需要依赖重复投递去推断状态。
    public func resolve(_ resolved: UiResolved) {
        guard let index = cards.firstIndex(where: { $0.request.permissionId == resolved.permissionId }) else { return }
        guard cards[index].isPending else { return }
        switch resolved.status {
        case "answered":
            cards[index].state = .answered
            cards[index].answeredLabel = cards[index].answeredLabel ?? "已由其他端作答"
        case "expired":
            cards[index].state = .expired
            cards[index].answeredLabel = "已超时，未作答"
        default:
            cards[index].state = .closed
            cards[index].answeredLabel = resolved.closedReason.map { "已关闭：\($0)" } ?? "已关闭"
        }
        cancelExpiry(resolved.permissionId)
    }

    /// 轮次结束时把该轮所有未决卡片收掉（服务端已经 close，客户端不再展示为待处理）。
    public func closeTurn(turnId: String?, reason: String = "轮次结束") {
        for index in cards.indices where cards[index].isPending {
            let matchesTurn = turnId == nil || cards[index].request.turnId == turnId
            guard matchesTurn else { continue }
            cards[index].state = .closed
            cards[index].answeredLabel = reason
            cancelExpiry(cards[index].request.permissionId)
        }
    }

    public func clearAll() {
        for task in expiryTasks.values { task.cancel() }
        expiryTasks.removeAll()
        cards.removeAll()
    }

    // MARK: - 作答

    /// 用户提交决定。返回值：nil 表示已发出，否则是发送失败原因。
    @discardableResult
    public func submit(permissionId: String, decision: PermissionDecision) async -> BridgeFailure? {
        guard let index = cards.firstIndex(where: { $0.request.permissionId == permissionId }) else {
            return BridgeFailure(code: "UI_REQUEST_CLOSED", message: "该权限请求已不存在。")
        }
        guard cards[index].isPending else {
            return BridgeFailure(code: "UI_REQUEST_CLOSED", message: "该权限请求已关闭。")
        }

        let failure = await sendDecision?(permissionId, decision)
        if let failure {
            cards[index].answeredLabel = "发送失败：\(failure.message)"
            return failure
        }
        cards[index].state = .answered
        cards[index].answeredLabel = decision.auditLabel
        lastSentDecision = "\(permissionId) → \(decision.auditLabel)"
        cancelExpiry(permissionId)
        return nil
    }

    /// 用户点击"关闭"：只关卡片，不代替作答（服务端会在轮次结束时收尾）。
    public func dismiss(permissionId: String) {
        guard let index = cards.firstIndex(where: { $0.request.permissionId == permissionId }) else { return }
        guard cards[index].isPending else { return }
        cards[index].state = .closed
        cards[index].answeredLabel = "已关闭（未作答）"
        cancelExpiry(permissionId)
    }

    // MARK: - 超时

    private func scheduleExpiry(for request: UiRequest) {
        cancelExpiry(request.permissionId)
        guard let deadline = request.deadlineAt else { return }
        let remaining = deadline - Date().timeIntervalSince1970
        guard remaining > 0 else {
            expire(permissionId: request.permissionId)
            return
        }
        let permissionId = request.permissionId
        expiryTasks[permissionId] = Task { [weak self] in
            let nanoseconds = UInt64(remaining * 1_000_000_000)
            try? await Task.sleep(nanoseconds: nanoseconds)
            guard !Task.isCancelled else { return }
            await MainActor.run {
                self?.expire(permissionId: permissionId)
            }
        }
    }

    private func cancelExpiry(_ permissionId: String) {
        expiryTasks[permissionId]?.cancel()
        expiryTasks[permissionId] = nil
    }

    private func expire(permissionId: String) {
        guard let index = cards.firstIndex(where: { $0.request.permissionId == permissionId }) else { return }
        guard cards[index].isPending else { return }
        cards[index].state = .expired
        cards[index].answeredLabel = "已超时关闭"
        cancelExpiry(permissionId)
    }
}
