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

/// 「测试连接」的回执（`POST /api/secrets/probe`）。
///
/// 后端只发一次 GET（不消耗模型额度），把结果压成这几个字段：
/// - `outcome`：`verified` / `rate_limited` / `no_models_api` / `unauthorized` /
///   `blocked` / `server_error` / `unreachable` / `unsupported`；
/// - `ok`：这次测试是否通过（`rate_limited` 也算通过 —— 认证已经过了）；
/// - `keyVerified`：**密钥本身**是否被对方认可。`no_models_api` 时是 false，
///   因为对方不提供可探的端点，测不出来，不等于密钥错了。
public struct SecretProbeResult: Decodable, Sendable, Equatable {
    public let name: String?
    public let provider: String?
    public let outcome: String?
    public let ok: Bool?
    public let status: Int?
    public let latencyMs: Int?
    public let keyVerified: Bool?
    /// 探活打到的地址（已去掉任何查询串里的密钥）。
    public let endpoint: String?
    public let message: String?
    public let note: String?
    /// `input`（测输入框里的值）/ `stored`（测 PiCore 内存里已存的那个）。
    public let source: String?

    public var succeeded: Bool { ok == true }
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

// MARK: - 会话操作（侧栏右键菜单一期）

/// 重命名结果（`POST /api/sessions/{id}/rename`）。
public struct SessionRenameResult: Decodable, Sendable {
    public let sessionId: String?
    public let name: String?
}

/// 导出结果（`POST /api/sessions/{id}/export`）。`path` 为空表示由 pi 决定落点。
public struct SessionExportResult: Decodable, Sendable {
    public let path: String?
}

/// 会话统计（`GET /api/sessions/{id}/stats` 的内层 `stats`）。
public struct SessionStats: Decodable, Sendable, Equatable {
    public let sessionId: String?
    public let messageCount: Int?
    public let turns: Int?
    public let tokensIn: Int?
    public let tokensOut: Int?

    public var totalTokens: Int { (tokensIn ?? 0) + (tokensOut ?? 0) }
}

public struct SessionStatsResult: Decodable, Sendable {
    public let stats: SessionStats?
}

/// fork / clone 的返回：两者都会在 PiCore 侧换到新会话。
public struct SessionBranchResult: Decodable, Sendable {
    public let sessionId: String?
    public let cancelled: Bool?
    public let text: String?
}

/// 会话条目树节点（`GET /api/sessions/{id}/tree`）。
public struct SessionTreeNode: Decodable, Sendable, Identifiable, Equatable {
    public let entryId: String
    public let parentId: String?
    public let type: String?
    public let timestamp: Double?
    public let role: String?
    public let preview: String?
    public let isLeaf: Bool?

    public var id: String { entryId }

    /// fork 的候选起点：只有用户消息能作为分叉点。
    public var isForkCandidate: Bool { role == "user" }
}

public struct SessionTreePayload: Decodable, Sendable {
    public let sessionId: String?
    public let path: String?
    public let title: String?
    public let cwd: String?
    public let leafId: String?
    public let count: Int?
    public let nodes: [SessionTreeNode]?
}

/// 删除结果：服务端是「移入回收站」而非物理删除。
public struct SessionDeleteResult: Decodable, Sendable {
    public let sessionId: String?
    public let trashed: Bool?
    public let trashPath: String?
    public let originalPath: String?
}
