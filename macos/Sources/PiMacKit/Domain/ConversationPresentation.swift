import Foundation

/// 会话区可见性与项目切换重置策略。
///
/// 抽成纯函数是为了能被 `swift test` 覆盖：这两处一旦回退，表现为
/// 「PiCore 重启 / 列表刷新时，正在输出的会话突然消失」。
public enum ConversationPresentation {

    /// 项目列表为空时是否仍然显示会话区。
    ///
    /// PiCore 重启后 supervisor 的项目登记是内存态，`/api/projects` 会先返回空列表。
    /// 此时只要本机还有活动会话、消息或正在流式输出，就必须保留会话区，
    /// 不能切到「还没有选择项目」的空状态页。
    public static func shouldShowConversation(
        hasSelectedProject: Bool,
        sessionId: String?,
        messageCount: Int,
        isStreaming: Bool
    ) -> Bool {
        if hasSelectedProject { return true }
        if isStreaming { return true }
        if messageCount > 0 { return true }
        return !((sessionId ?? "").trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
    }

    /// 这次项目选择是否需要 `sessions.reset()`。
    ///
    /// 只有真正切换到不同项目才清空；重复选中同一项目（列表刷新回写 selection
    /// 也会走到这里）必须保持当前会话不动。
    public static func shouldResetSession(currentProjectId: String?, targetProjectId: String) -> Bool {
        currentProjectId != targetProjectId
    }
}
