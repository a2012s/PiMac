import Foundation

// 说明：Bridge 消息模型（Envelope / HelloAck / StreamDelta / TurnEnded / EventMessage …）
// 定义在 `Model/BridgeModels.swift`，本文件只放从这些模型派生出来的轻量辅助类型，
// 避免与协议模型重复声明。

/// `stream.delta.kind` 的强类型视图。
public enum StreamKind: String, Sendable, CaseIterable {
    case text
    case thinking
    case tool

    public var label: String {
        switch self {
        case .text: return "正文"
        case .thinking: return "思考"
        case .tool: return "工具"
        }
    }
}

extension StreamDelta {
    public var streamKind: StreamKind { StreamKind(rawValue: kind) ?? .text }
}

extension TurnEnded {
    /// 结束状态的中文展示
    public var statusLabel: String {
        switch status {
        case "done": return "已完成"
        case "aborted": return "已中止"
        case "error": return "出错"
        default: return status
        }
    }
}

extension StreamChunk {
    public var streamKind: StreamKind { StreamKind(rawValue: kind) ?? .text }
}
