import Foundation

// MARK: - 四类对话框载荷（FR-401）

/// 选项：`value` 与 `label` 必须逐字呈现（不可改写、不可本地化）。
public struct PermissionOption: Sendable, Equatable, Identifiable, Hashable {
    public let value: String
    public let label: String
    public let detail: String?

    public var id: String { "\(value)#\(label)" }

    public init(value: String, label: String, detail: String? = nil) {
        self.value = value
        self.label = label
        self.detail = detail
    }

    init?(json: JSONValue) {
        if let object = json.objectValue {
            let rawValue = object["value"] ?? object["id"] ?? .string("")
            let rawLabel = object["label"] ?? object["title"] ?? rawValue
            guard let value = rawValue.stringValue else { return nil }
            self.value = value
            self.label = rawLabel.stringValue ?? value
            self.detail = object["description"]?.stringValue ?? object["detail"]?.stringValue
        } else if let value = json.stringValue {
            self.value = value
            self.label = value
            self.detail = nil
        } else {
            return nil
        }
    }
}

public struct SelectPayload: Sendable, Equatable {
    public let title: String
    public let message: String?
    public let options: [PermissionOption]
    public let defaultIndex: Int
    public let allowCustom: Bool
    public let multiSelect: Bool
}

public struct ConfirmPayload: Sendable, Equatable {
    public let title: String
    public let message: String?
    public let `default`: Bool
    public let danger: Bool
    public let confirmLabel: String?
    public let cancelLabel: String?
}

public struct InputPayload: Sendable, Equatable {
    public let title: String
    public let message: String?
    public let placeholder: String?
    public let secret: Bool
    public let `default`: String?
    public let maxLength: Int?
}

public enum EditorLanguage: String, Sendable, Equatable {
    case plaintext, markdown, json, python, shell, diff
}

public struct EditorPayload: Sendable, Equatable {
    public let title: String
    public let message: String?
    public let initialText: String
    public let language: EditorLanguage
    public let maxBytes: Int?

    public var displayLanguage: String { language.rawValue }
}

public enum PermissionPayload: Sendable, Equatable {
    case select(SelectPayload)
    case confirm(ConfirmPayload)
    case input(InputPayload)
    case editor(EditorPayload)

    public var kind: String {
        switch self {
        case .select: return "select"
        case .confirm: return "confirm"
        case .input: return "input"
        case .editor: return "editor"
        }
    }

    public var title: String {
        switch self {
        case .select(let payload): return payload.title
        case .confirm(let payload): return payload.title
        case .input(let payload): return payload.title
        case .editor(let payload): return payload.title
        }
    }

    public var message: String? {
        switch self {
        case .select(let payload): return payload.message
        case .confirm(let payload): return payload.message
        case .input(let payload): return payload.message
        case .editor(let payload): return payload.message
        }
    }

    /// 最保守默认值（评审要求：默认选中项必须最保守）。
    public var conservativeSummary: String {
        switch self {
        case .select(let payload):
            guard payload.options.indices.contains(payload.defaultIndex) else { return "默认：未选择" }
            return "默认：\(payload.options[payload.defaultIndex].label)"
        case .confirm(let payload):
            return payload.default ? "默认：确认" : "默认：不确认"
        case .input(let payload):
            return payload.default.map { "默认：\($0)" } ?? "默认：空"
        case .editor:
            return "默认：原始文本"
        }
    }
}

extension PermissionPayload: Decodable {
    private struct KindProbe: Decodable {
        let kind: String
    }

    public init(from decoder: Decoder) throws {
        let raw = try JSONValue(from: decoder)
        guard let object = raw.objectValue else {
            throw DecodingError.dataCorrupted(
                .init(codingPath: decoder.codingPath, debugDescription: "ui.request.payload 必须是对象")
            )
        }
        let kind = (object["kind"]?.stringValue ?? "").lowercased()
        let title = object["title"]?.stringValue ?? "需要你的确认"
        let message = object["message"]?.stringValue

        switch kind {
        case "select":
            var options: [PermissionOption] = []
            for item in object["options"]?.arrayValue ?? [] {
                if let option = PermissionOption(json: item) {
                    options.append(option)
                }
            }
            let defaultIndex = object["defaultIndex"]?.intValue ?? 0
            let clamped = options.isEmpty ? 0 : min(max(defaultIndex, 0), options.count - 1)
            self = .select(
                SelectPayload(
                    title: title,
                    message: message,
                    options: options,
                    defaultIndex: clamped,
                    allowCustom: object["allowCustom"]?.boolValue ?? false,
                    multiSelect: object["multiSelect"]?.boolValue ?? false
                )
            )
        case "confirm":
            self = .confirm(
                ConfirmPayload(
                    title: title,
                    message: message,
                    default: object["default"]?.boolValue ?? false,
                    danger: object["danger"]?.boolValue ?? false,
                    confirmLabel: object["confirmLabel"]?.stringValue,
                    cancelLabel: object["cancelLabel"]?.stringValue
                )
            )
        case "input":
            self = .input(
                InputPayload(
                    title: title,
                    message: message,
                    placeholder: object["placeholder"]?.stringValue,
                    secret: object["secret"]?.boolValue ?? false,
                    default: object["default"]?.stringValue,
                    maxLength: object["maxLength"]?.intValue
                )
            )
        case "editor":
            let language = EditorLanguage(rawValue: (object["language"]?.stringValue ?? "plaintext").lowercased()) ?? .plaintext
            self = .editor(
                EditorPayload(
                    title: title,
                    message: message,
                    initialText: object["initialText"]?.stringValue ?? object["text"]?.stringValue ?? "",
                    language: language,
                    maxBytes: object["maxBytes"]?.intValue
                )
            )
        default:
            throw DecodingError.dataCorrupted(
                .init(codingPath: decoder.codingPath, debugDescription: "不支持的对话框类型：\(kind)")
            )
        }
    }
}

// MARK: - explain（命令翻译结果）

public struct PermissionExplain: Decodable, Sendable, Equatable {
    public let command: String?
    public let recognized: Bool?
    public let risk: String?
    public let summary: String?
    public let ruleId: String?

    public var riskLabel: String {
        switch (risk ?? "unknown").lowercased() {
        case "low": return "低风险"
        case "medium": return "中风险"
        case "high": return "高风险"
        default: return "未识别"
        }
    }

    public var riskLevel: Int {
        switch (risk ?? "unknown").lowercased() {
        case "low": return 1
        case "medium": return 2
        case "high": return 3
        default: return 0
        }
    }
}

// MARK: - 权限请求

public struct UiRequest: Decodable, Sendable, Equatable {
    public let permissionId: String
    public let projectId: String?
    public let turnId: String?
    public let messageId: String?
    public let createdAt: Double?
    public let deadlineAt: Double?
    public let status: String?
    public let payload: PermissionPayload
    public let explain: PermissionExplain?

    private enum CodingKeys: String, CodingKey {
        case permissionId, projectId, turnId, messageId, createdAt, deadlineAt, status, payload, explain
    }

    public init(
        permissionId: String,
        projectId: String?,
        turnId: String? = nil,
        messageId: String? = nil,
        createdAt: Double? = nil,
        deadlineAt: Double? = nil,
        status: String? = nil,
        payload: PermissionPayload,
        explain: PermissionExplain? = nil
    ) {
        self.permissionId = permissionId
        self.projectId = projectId
        self.turnId = turnId
        self.messageId = messageId
        self.createdAt = createdAt
        self.deadlineAt = deadlineAt
        self.status = status
        self.payload = payload
        self.explain = explain
    }
}

/// 权限卡终态（`ui.resolved`）。
///
/// 服务端对同一 `permissionId` 只投递一次 `ui.request`，作答/关闭/超时统一走本帧，
/// 客户端据此把卡片置为终态，不再靠"重复 ui.request"去推断状态变化。
public struct UiResolved: Decodable, Sendable, Equatable {
    public let permissionId: String
    public let projectId: String?
    public let turnId: String?
    public let messageId: String?
    public let status: String
    public let closedReason: String?
    public let resolvedAt: Double?

    public var isAnswered: Bool { status == "answered" }
    public var isExpired: Bool { status == "expired" }

    private enum CodingKeys: String, CodingKey {
        case permissionId, projectId, turnId, messageId, status, closedReason, resolvedAt
    }

    public init(
        permissionId: String,
        projectId: String? = nil,
        turnId: String? = nil,
        messageId: String? = nil,
        status: String,
        closedReason: String? = nil,
        resolvedAt: Double? = nil
    ) {
        self.permissionId = permissionId
        self.projectId = projectId
        self.turnId = turnId
        self.messageId = messageId
        self.status = status
        self.closedReason = closedReason
        self.resolvedAt = resolvedAt
    }
}

// MARK: - 用户决定

public enum PermissionDecision: Sendable, Equatable {
    case select(index: Int)
    case confirm(Bool)
    case input(String)
    case editor(String)

    /// 转成 PiCore 严格校验接受的 `answer` 对象。
    /// 注意：必须整包放在 `answer` 字段里；平铺 `value/index` 会让服务端把
    /// 未填字段当成 `None` 参与校验并报 `UI_REQUEST_INVALID`。
    public var answerObject: JSONValue {
        switch self {
        case .select(let index):
            return .object(["index": .number(Double(index))])
        case .confirm(let value):
            return .object(["value": .bool(value)])
        case .input(let text):
            return .object(["value": .string(text)])
        case .editor(let text):
            return .object(["text": .string(text)])
        }
    }

    public var auditLabel: String {
        switch self {
        case .select(let index): return "选择第 \(index + 1) 项"
        case .confirm(let value): return value ? "确认" : "取消"
        case .input(let text): return "输入：\(text)"
        case .editor(let text): return "编辑：\(text.prefix(24))"
        }
    }
}
