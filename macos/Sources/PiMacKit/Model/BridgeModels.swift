import Foundation

// MARK: - 通用信封

/// 所有 WS 消息的公共外层（`protocol/bridge.schema.json` §envelope）。
/// `id` 在少数服务端广播（`turn.ended` / `session.created`）中缺省，因此为可选。
public struct Envelope: Decodable, Sendable {
    public let type: String
    public let id: String?
    public let ts: Double?
    public let projectId: String?
    public let replyTo: String?

    public init(type: String, id: String? = nil, ts: Double? = nil, projectId: String? = nil, replyTo: String? = nil) {
        self.type = type
        self.id = id
        self.ts = ts
        self.projectId = projectId
        self.replyTo = replyTo
    }
}

/// 服务端统一错误消息 `{"type":"error","id":...,"error":{...}}`。
public struct ErrorMessage: Decodable, Sendable {
    public let id: String?
    public let error: BridgeErrorBody
    public let projectId: String?
}

// MARK: - 握手

public struct HelloAck: Decodable, Sendable, Equatable {
    public let protocolVersion: String
    public let serverVersion: String
    public let piVersion: String?
    public let mode: String
    public let clientKind: String?
    public let capabilities: [String: Bool]
    public let ts: Double?

    public var isReadOnly: Bool { mode == "readonly" }

    private enum CodingKeys: String, CodingKey {
        case protocolVersion, serverVersion, piVersion, mode, clientKind, capabilities, ts
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        protocolVersion = (try? container.decode(String.self, forKey: .protocolVersion)) ?? ""
        serverVersion = (try? container.decode(String.self, forKey: .serverVersion)) ?? ""
        piVersion = try? container.decodeIfPresent(String.self, forKey: .piVersion)
        mode = (try? container.decode(String.self, forKey: .mode)) ?? "full"
        clientKind = try? container.decodeIfPresent(String.self, forKey: .clientKind)
        ts = try? container.decodeIfPresent(Double.self, forKey: .ts)
        if let raw = try? container.decodeIfPresent([String: JSONValue].self, forKey: .capabilities) {
            var mapped: [String: Bool] = [:]
            for (key, value) in raw {
                mapped[key] = value.boolValue ?? false
            }
            capabilities = mapped
        } else {
            capabilities = [:]
        }
    }

    public init(
        protocolVersion: String,
        serverVersion: String,
        piVersion: String? = nil,
        mode: String = "full",
        clientKind: String? = nil,
        capabilities: [String: Bool] = [:],
        ts: Double? = nil
    ) {
        self.protocolVersion = protocolVersion
        self.serverVersion = serverVersion
        self.piVersion = piVersion
        self.mode = mode
        self.clientKind = clientKind
        self.capabilities = capabilities
        self.ts = ts
    }
}

// MARK: - 流式

public struct StreamDelta: Decodable, Sendable, Equatable {
    public let projectId: String
    public let turnId: String
    public let messageId: String
    public let seq: Int
    public let text: String
    /// text / thinking / tool
    public let kind: String

    public init(projectId: String, turnId: String, messageId: String, seq: Int, text: String, kind: String) {
        self.projectId = projectId
        self.turnId = turnId
        self.messageId = messageId
        self.seq = seq
        self.text = text
        self.kind = kind
    }
}

public struct StreamChunk: Decodable, Sendable, Equatable {
    public let seq: Int
    public let text: String
    public let kind: String
}

public struct StreamResend: Decodable, Sendable, Equatable {
    public let projectId: String
    public let turnId: String
    public let messageId: String
    public let fromSeq: Int
    /// 服务端 ring 已淘汰缺口之前的片段：`true` 表示开头无法补齐。
    public let truncated: Bool
    public let deltas: [StreamChunk]

    private enum CodingKeys: String, CodingKey {
        case projectId, turnId, messageId, fromSeq, truncated, deltas
    }

    /// 供测试与本地构造使用；`truncated` 缺省为 false（老服务端不带该字段时等价）。
    public init(
        projectId: String,
        turnId: String,
        messageId: String,
        fromSeq: Int,
        truncated: Bool = false,
        deltas: [StreamChunk],
    ) {
        self.projectId = projectId
        self.turnId = turnId
        self.messageId = messageId
        self.fromSeq = fromSeq
        self.truncated = truncated
        self.deltas = deltas
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        projectId = try container.decode(String.self, forKey: .projectId)
        turnId = try container.decode(String.self, forKey: .turnId)
        messageId = try container.decode(String.self, forKey: .messageId)
        fromSeq = try container.decode(Int.self, forKey: .fromSeq)
        truncated = try container.decodeIfPresent(Bool.self, forKey: .truncated) ?? false
        deltas = try container.decode([StreamChunk].self, forKey: .deltas)
    }
}

// MARK: - 轮次

public struct TurnStarted: Decodable, Sendable, Equatable {
    public let projectId: String?
    public let turnId: String
    public let sessionId: String?
    public let messageId: String?
    public let startedAt: Double?
}

/// `message.user`：一轮里真正被送进 pi 的用户消息（含手机端/PWA 发来的），
/// 先于 `turn.started` 广播，用于把别的客户端说的话也显示在本机会话里。
public struct MessageUser: Decodable, Sendable, Equatable {
    public let projectId: String?
    public let turnId: String?
    public let messageId: String?
    public let text: String
    public let imageCount: Int?
    /// mac / pwa / cli / api / unknown
    public let origin: String?
    /// 「本机」「手机」或配对设备名
    public let originLabel: String?
    public let at: Double?
    public let steer: Bool?

    /// 本机自己发起的消息：服务端也会广播回来，界面需接管本地回显而不是重复一条。
    public var isLocalEcho: Bool { (origin ?? "unknown") == "mac" }
}

public struct TurnEnded: Decodable, Sendable, Equatable {
    public let projectId: String?
    public let turnId: String
    /// done / aborted / error
    public let status: String
    public let reason: String?
    public let endedAt: Double?
    public let error: BridgeErrorBody?

    public var isSuccess: Bool { status == "done" }
}

// MARK: - 结果与事件

public struct ResultMessage: Decodable, Sendable {
    public let action: String?
    public let turnId: String?
    public let sessionId: String?
    public let permissionId: String?
    public let requestId: String?
    public let projectId: String?
}

public struct EventMessage: Decodable, Sendable {
    public let projectId: String?
    public let turnId: String?
    /// agent_start / agent_ready / agent_settled / message_update /
    /// tool_execution_start / tool_execution_update / tool_execution_end /
    /// pi.ready / pi.exit / ui.unsupported / extension_ui_request / unknown
    public let event: String
    public let payload: JSONValue?
}

/// 工具执行事件载荷（`event=tool_execution_*`）。
public struct ToolExecutionPayload: Sendable, Equatable {
    public let toolCallId: String
    public let name: String
    public let args: JSONValue?
    public let result: JSONValue?
    public let error: JSONValue?
    /// pi 原生的失败标记。缺失时为 nil（老服务端只发 error），由调用方回退判定。
    public let isError: Bool?

    public init?(payload: JSONValue?) {
        guard let object = payload?.objectValue else { return nil }
        let callId = object["toolCallId"]?.stringValue ?? object["tool_call_id"]?.stringValue
        guard let callId else { return nil }
        toolCallId = callId
        name = object["name"]?.stringValue ?? object["toolName"]?.stringValue ?? "tool"
        args = object["args"]
        result = object["result"]
        error = object["error"]
        isError = object["isError"]?.boolValue
    }
}

// MARK: - 会话

public struct SessionChangedMessage: Decodable, Sendable {
    public let projectId: String?
    public let sessionId: String?
}

public struct MessagesResult: Decodable, Sendable {
    public let projectId: String?
    public let sessionId: String?
    public let messages: [JSONValue]?
}

// MARK: - 规范化工具事件名

public enum BridgeEventName {
    public static let toolStart = "tool_execution_start"
    public static let toolUpdate = "tool_execution_update"
    public static let toolEnd = "tool_execution_end"
    public static let agentSettled = "agent_settled"
    public static let uiUnsupported = "ui.unsupported"
}
