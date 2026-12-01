import Foundation

// MARK: - 健康与状态

public struct HealthSnapshot: Decodable, Sendable, Equatable {
    public let ok: Bool?
    public let status: String?
    public let serverVersion: String?
    public let protocolVersion: String?
    public let mode: String?
    public let piAvailable: Bool?
    public let piVersion: String?
    public let piBin: String?
    public let gitAvailable: Bool?
    public let uptime: Double?

    public var isReadOnly: Bool { (mode ?? "full") == "readonly" }
}

public struct AuthSnapshot: Decodable, Sendable, Equatable {
    public let deviceId: String?
    public let kind: String?
    public let readonly: Bool?
    public let isLocal: Bool?
}

public struct StatusSnapshot: Decodable, Sendable {
    public let status: String?
    public let serverVersion: String?
    public let protocolVersion: String?
    public let mode: String?
    public let piVersion: String?
    public let piAvailable: Bool?
    public let gitAvailable: Bool?
    public let registries: [ProjectRecord]?
    public let auth: AuthSnapshot?
}

// MARK: - 项目

public struct ProjectRecord: Decodable, Sendable, Equatable, Identifiable {
    public let projectId: String
    public let name: String
    public let path: String

    public var id: String { projectId }

    public var displayName: String {
        name.isEmpty ? (path as NSString).lastPathComponent : name
    }
}

public struct ProjectsPayload: Decodable, Sendable {
    public let items: [ProjectRecord]?
}

public struct OpenProjectPayload: Decodable, Sendable {
    public let project: ProjectRecord?
}

// MARK: - 会话

public struct SessionSummary: Decodable, Sendable, Equatable, Identifiable {
    public let sessionId: String
    public let path: String
    public let title: String
    public let createdAt: Double?
    public let updatedAt: Double?
    public let size: Int?
    public let messageCount: Int?
    public let cwd: String?

    public var id: String { sessionId }

    public var displayTitle: String {
        let trimmed = title.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? sessionId : trimmed
    }

    public var updatedDate: Date? {
        updatedAt.map { Date(timeIntervalSince1970: $0) }
    }
}

public struct SessionsPayload: Decodable, Sendable {
    public let items: [SessionSummary]?
    public let root: String?
}

public struct TranscriptPayload: Decodable, Sendable {
    public let sessionId: String?
    public let path: String?
    public let count: Int?
    public let messages: [JSONValue]?
}

// MARK: - API Key（B8：只回键名 + 掩码，永不回明文）

public struct SecretSummary: Decodable, Sendable, Equatable, Identifiable {
    public let name: String
    /// `secret`（真密钥，只回掩码）/ `config`（非敏感配置，如 `*_BASE_URL`，回明文）。
    public let kind: String?
    /// `***` + 尾 4 位。仅 `kind == "secret"` 有值。
    public let masked: String?
    /// 仅 `kind == "config"` 有值：服务端回显明文（用于界面回填与核对）。
    /// `kind == "secret"` 时服务端**不返回该字段**（不是返回 nil）。
    public let value: String?
    public let updatedAt: Double?

    public var id: String { name }

    /// 非密钥类配置项（BASE_URL / MODEL / REGION 等）。
    public var isConfig: Bool { kind == "config" }

    public var updatedDate: Date? {
        updatedAt.map { Date(timeIntervalSince1970: $0) }
    }
}

public struct SecretsPayload: Decodable, Sendable {
    public let items: [SecretSummary]?
    public let count: Int?
}

public struct SecretMutationPayload: Decodable, Sendable {
    public let name: String?
    public let kind: String?
    public let masked: String?
    public let value: String?
    /// 仅 DELETE 返回：是否真的删掉了一条。
    public let deleted: Bool?
}

// MARK: - Provider 清单（`GET /api/providers`，只有键名与分类，没有值）

public struct ProviderEntry: Decodable, Sendable, Equatable, Identifiable {
    public let name: String
    /// `secret` / `config`
    public let kind: String

    public var id: String { name }
    public var isConfig: Bool { kind == "config" }

    /// 供离线兜底与测试构造使用（解码路径走合成 init）。
    public init(name: String, kind: String) {
        self.name = name
        self.kind = kind
    }

    /// 本地兜底：按 `APIKeyNames` 的分类推断（服务端目录不可用时用）。
    public init(name: String) {
        self.init(name: name, kind: APIKeyNames.kind(of: name) == .config ? "config" : "secret")
    }
}

public struct ProviderGroup: Decodable, Sendable, Equatable, Identifiable {
    public let id: String
    public let label: String
    /// `standard`（默认开放）/ `cloud`（需 `PIMAC_ALLOW_CREDENTIALS` 显式开启）
    public let tier: String?
    public let note: String?
    public let entries: [ProviderEntry]

    public var isCloud: Bool { tier == "cloud" }

    public init(id: String, label: String, tier: String? = nil, note: String? = nil, entries: [ProviderEntry]) {
        self.id = id
        self.label = label
        self.tier = tier
        self.note = note
        self.entries = entries
    }
}

public struct ProvidersPayload: Decodable, Sendable {
    public let providers: [ProviderGroup]?
    public let count: Int?
}

// MARK: - 文件系统

public struct FileEntry: Decodable, Sendable, Equatable, Identifiable {
    public let name: String
    public let path: String
    /// directory / file
    public let type: String
    public let size: Int?
    public let modifiedAt: Double?

    public var id: String { path }

    public var isDirectory: Bool { type == "directory" }

    public var sizeLabel: String {
        guard let size else { return isDirectory ? "—" : "" }
        return ByteCountFormatter.string(fromByteCount: Int64(size), countStyle: .file)
    }
}

public struct FileListPayload: Decodable, Sendable {
    public let projectId: String?
    public let path: String?
    public let entries: [FileEntry]?
    public let truncated: Bool?
}

// MARK: - Git

public struct GitChange: Decodable, Sendable, Equatable, Identifiable {
    public let path: String
    public let status: String
    public let originalPath: String?
    public let additions: Int?
    public let deletions: Int?
    /// 所在子目录（顶层文件为空串）
    public let directory: String?

    public var id: String { path }

    public var statusGlyph: String {
        switch status.uppercased() {
        case "A", "?": return "A"
        case "M", "T": return "M"
        case "D": return "D"
        case "R", "C": return "R"
        case "!": return "!"
        default: return status.uppercased()
        }
    }

    public var counterLabel: String {
        let added = additions ?? 0
        let removed = deletions ?? 0
        if added == 0 && removed == 0 { return "" }
        return "+\(added) −\(removed)"
    }
}

public struct GitChangesPayload: Decodable, Sendable {
    public let projectId: String?
    public let count: Int?
    public let files: [GitChange]?
}

public struct GitDiffPayload: Decodable, Sendable {
    public let projectId: String?
    public let path: String?
    public let staged: Bool?
    public let truncated: Bool?
    public let lineCount: Int?
    public let diff: String?
}
