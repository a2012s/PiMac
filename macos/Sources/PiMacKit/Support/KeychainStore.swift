import Foundation
import Security

/// 键名分类：真密钥（服务端只回掩码）还是非敏感配置（服务端回明文）。
public enum APIKeyKind: String, Sendable, Equatable {
    case secret
    case config
}

/// Apple 侧键名规则（与 PiCore `picore/picore/providers.py` 同步）。
///
/// 单一真源是服务端注册表：界面分组、哪些键属于 `secret` / `config`，一律以
/// `GET /api/providers` 为准。本枚举只是**本地写入前的格式兜底**（防止把
/// `PATH`、`DYLD_*` 之类系统变量当密钥塞进钥匙串再推给 PiCore），
/// 不复刻服务端的云凭据开关策略——那个判定只发生在服务端 `providers.resolve()`。
public enum APIKeyNames {
    /// 注册表里的密钥型键名（精确匹配）。
    public static let secrets: Set<String> = [
        "ANTHROPIC_API_KEY",
        "ANTHROPIC_OAUTH_TOKEN",
        "OPENAI_API_KEY",
        "AZURE_OPENAI_API_KEY",
        "DEEPSEEK_API_KEY",
        "GEMINI_API_KEY",
        "GROQ_API_KEY",
        "CEREBRAS_API_KEY",
        "XAI_API_KEY",
        "FIREWORKS_API_KEY",
        "TOGETHER_API_KEY",
        "OPENROUTER_API_KEY",
        "AI_GATEWAY_API_KEY",
        "ZAI_API_KEY",
        "MISTRAL_API_KEY",
        "MINIMAX_API_KEY",
        "MOONSHOT_API_KEY",
        "OPENCODE_API_KEY",
        "KIMI_API_KEY",
        "XIAOMI_API_KEY",
        "XIAOMI_TOKEN_PLAN_CN_API_KEY",
        "XIAOMI_TOKEN_PLAN_AMS_API_KEY",
        "XIAOMI_TOKEN_PLAN_SGP_API_KEY",
        "CLOUDFLARE_API_KEY",
        "AWS_BEARER_TOKEN_BEDROCK",
        "AWS_SECRET_ACCESS_KEY",
        // 自定义 provider：pi 内置清单里没有百炼，键名由 ~/.pi/agent/models.json 的
        // apiKey 引用环境变量名生效，因此服务端注册表与这里都要收
        "BAILIAN_API_KEY"
    ]

    /// 注册表里的配置型键名（`*_BASE_URL` / `*_MODEL` / region 等，非敏感）。
    public static let configs: Set<String> = [
        "AZURE_OPENAI_BASE_URL",
        "AZURE_OPENAI_RESOURCE_NAME",
        "AZURE_OPENAI_API_VERSION",
        "AZURE_OPENAI_DEPLOYMENT_NAME_MAP",
        "CLOUDFLARE_ACCOUNT_ID",
        "CLOUDFLARE_GATEWAY_ID",
        "AWS_PROFILE",
        "AWS_ACCESS_KEY_ID",
        "AWS_REGION"
    ]

    /// 固定允许的键名（密钥 + 配置）。
    public static var exact: Set<String> { secrets.union(configs) }

    /// 允许的家族前缀（配合 `_API_KEY` 后缀构成变体）；按长度倒序，
    /// 保证 `AZURE_OPENAI_STAGING_API_KEY` 先命中 `AZURE_OPENAI_` 而不是 `AZURE_`。
    public static let families: [String] = [
        "AZURE_OPENAI",
        "AI_GATEWAY",
        "CLOUDFLARE",
        "OPENROUTER",
        "FIREWORKS",
        "ANTHROPIC",
        "DEEPSEEK",
        "OPENCODE",
        "TOGETHER",
        "MOONSHOT",
        "CEREBRAS",
        "MINIMAX",
        "MISTRAL",
        "XIAOMI",
        "GEMINI",
        "OPENAI",
        "KIMI",
        "GROQ",
        "AWS",
        "ZAI",
        "XAI"
    ]

    /// 变体键名统一后缀。
    public static let suffix = "_API_KEY"

    /// 键名是否属于白名单（等价于服务端 `providers.is_allowed_name`）。
    public static func isAllowed(_ raw: String) -> Bool {
        kind(of: raw) != nil
    }

    /// 键名分类；不在白名单返回 nil。
    ///
    /// 精确键名按注册表分类；`<FAMILY>_..._API_KEY` 变体一律算 `secret`。
    public static func kind(of raw: String) -> APIKeyKind? {
        let name = normalize(raw)
        guard !name.isEmpty,
              name.range(of: #"^[A-Z][A-Z0-9_]{0,63}$"#, options: .regularExpression) != nil
        else {
            return nil
        }
        if configs.contains(name) { return .config }
        if secrets.contains(name) { return .secret }
        guard name.hasSuffix(suffix) else { return nil }
        for family in families where name.hasPrefix(family + "_") {
            let middle = name.dropFirst(family.count + 1).dropLast(suffix.count)
            guard !middle.isEmpty, !middle.hasPrefix("_") else { return nil }
            return .secret
        }
        return nil
    }

    /// 裁掉首尾空白（键名本身不允许再含空白）。
    public static func normalize(_ raw: String) -> String {
        raw.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// 密钥值的规范化：只裁首尾空白，不动中间。
    ///
    /// 从控制台/网页复制密钥几乎必然带上尾随换行或空格（`sk-sp-...\n`）。服务端
    /// `providers.validate_value` 本来就是 `strip()` 后收下，客户端此前直接比对
    /// 「原值 == 裁剪后」，把这种粘贴一律判成 `errSecParam`，回一句「密钥值格式不受
    /// 支持」——纯属客户端比服务端更严造成的假失败。这里与服务端对齐。
    public static func normalizeValue(_ raw: String) -> String {
        raw.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// 值里是否含控制字符（含换行、制表、NUL）；含则不是合法密钥。
    public static func hasControlCharacters(_ value: String) -> Bool {
        value.unicodeScalars.contains { $0.value < 0x20 || $0.value == 0x7F }
    }

    /// 界面与 `GET /api/secrets` 的统一掩码口径：`***` + 末尾 4 位。
    public static func mask(_ value: String) -> String {
        guard value.count > 4 else { return "***" }
        return "***" + String(value.suffix(4))
    }
}

/// 钥匙串操作的原始结果。
///
/// 不承载密钥值本身，因此可以随意打印到日志。
public struct KeychainOutcome: Sendable, Equatable {
    public let status: Int32

    public init(status: Int32) {
        self.status = status
    }

    public var isSuccess: Bool { status == errSecSuccess }
    public var isMissing: Bool { status == errSecItemNotFound }

    /// 无签名 / 未授权 / 用户取消等"降级"场景的说明；成功时为 nil。
    ///
    /// 本机没有代码签名身份时，`SecItemAdd` 可能返回 `errSecMissingEntitlement`
    /// 或交互被拒。这类情况必须被当作"可用性降级"上报，而不是崩溃或静默丢数据。
    public var degradedReason: String? {
        guard !isSuccess else { return nil }
        switch status {
        case errSecItemNotFound:
            return "钥匙串中没有该条目。"
        case errSecMissingEntitlement:
            return "当前应用未签名或缺少钥匙串权限，无法访问系统钥匙串。"
        case errSecInteractionNotAllowed:
            return "钥匙串已锁定或不允许交互访问，请解锁钥匙串后重试。"
        case errSecNotAvailable:
            return "钥匙串服务不可用。"
        case errSecAuthFailed:
            return "钥匙串认证失败。"
        case errSecParam:
            return "密钥值格式不受支持。"
        case errSecDuplicateItem:
            return "钥匙串中已存在同名条目。"
        default:
            return "钥匙串操作失败（OSStatus \(status)）。"
        }
    }
}

/// 钥匙串后端：抽象出来便于在无签名环境 / 单元测试里替换实现。
public protocol KeychainBackend: Sendable {
    /// 写入或更新一条记录，返回 OSStatus。
    func put(service: String, account: String, value: String) -> Int32
    /// 读取一条记录，返回 (OSStatus, 明文或 nil)。
    func read(service: String, account: String) -> (status: Int32, value: String?)
    /// 删除一条记录，返回 OSStatus。
    func remove(service: String, account: String) -> Int32
    /// 列出某个 service 下的全部 account，返回 (OSStatus, 键名数组)。
    func accounts(service: String) -> (status: Int32, accounts: [String])
}

/// 基于 `SecItem*` 的真实实现（登录钥匙串，`kSecClassGenericPassword`）。
///
/// 刻意不加 `kSecUseDataProtectionKeychain` / access group：本机无签名身份时
/// 数据保护钥匙串会直接返回 `errSecMissingEntitlement`，而文件型登录钥匙串可用。
public struct SecurityKeychainBackend: KeychainBackend {
    public init() {}

    private func baseQuery(service: String, account: String) -> [String: Any] {
        [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
        ]
    }

    public func put(service: String, account: String, value: String) -> Int32 {
        guard let data = value.data(using: .utf8) else { return errSecParam }
        let query = baseQuery(service: service, account: account)
        let attributes: [String: Any] = [
            kSecValueData as String: data,
            kSecAttrAccessible as String: kSecAttrAccessibleWhenUnlocked,
            kSecAttrDescription as String: "PiMac API Key（仅本机，不落盘）",
        ]
        let updateStatus = SecItemUpdate(query as CFDictionary, attributes as CFDictionary)
        if updateStatus == errSecSuccess { return errSecSuccess }
        if updateStatus != errSecItemNotFound { return updateStatus }

        var insert = query
        insert.merge(attributes) { _, new in new }
        return SecItemAdd(insert as CFDictionary, nil)
    }

    public func read(service: String, account: String) -> (status: Int32, value: String?) {
        var query = baseQuery(service: service, account: account)
        query[kSecReturnData as String] = true
        query[kSecMatchLimit as String] = kSecMatchLimitOne
        var item: CFTypeRef?
        let status = SecItemCopyMatching(query as CFDictionary, &item)
        guard status == errSecSuccess,
              let data = item as? Data,
              let text = String(data: data, encoding: .utf8)
        else {
            return (status, nil)
        }
        return (status, text)
    }

    public func remove(service: String, account: String) -> Int32 {
        SecItemDelete(baseQuery(service: service, account: account) as CFDictionary)
    }

    public func accounts(service: String) -> (status: Int32, accounts: [String]) {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecReturnAttributes as String: true,
            kSecMatchLimit as String: kSecMatchLimitAll,
        ]
        var item: CFTypeRef?
        let status = SecItemCopyMatching(query as CFDictionary, &item)
        guard status == errSecSuccess else { return (status, []) }
        let rows: [[String: Any]]
        if let list = item as? [[String: Any]] {
            rows = list
        } else if let single = item as? [String: Any] {
            rows = [single]
        } else {
            return (errSecSuccess, [])
        }
        let names = rows.compactMap { $0[kSecAttrAccount as String] as? String }
        return (errSecSuccess, names.sorted())
    }
}

/// API Key 的钥匙串仓库：**只存引用**，值不出钥匙串、不进日志。
///
/// 评审修正 B8：macOS 侧不再依赖 `PIMAC_TOKEN` 之外的明文环境变量，
/// 密钥存钥匙串；连接 PiCore 成功后再推送到服务端（服务端只驻留内存）。
public struct KeychainStore: Sendable {
    /// 固定 service 标识（评审要求）。
    public static let service = "com.pimac.apikey"

    public let serviceName: String
    private let backend: any KeychainBackend

    public init(serviceName: String = KeychainStore.service, backend: any KeychainBackend = SecurityKeychainBackend()) {
        self.serviceName = serviceName
        self.backend = backend
    }

    /// 保存（新增或覆盖）一个 API Key。
    ///
    /// - Returns: 原始 OSStatus 包装；失败不抛错、不崩溃，交由调用方决定是否提示。
    @discardableResult
    public func save(name rawName: String, value: String) -> KeychainOutcome {
        let name = APIKeyNames.normalize(rawName)
        guard APIKeyNames.isAllowed(name) else { return KeychainOutcome(status: errSecParam) }
        // 与 Service 侧 `providers.validate_value` 对齐：先裁首尾空白，再判空/控制字符。
        // 只有"裁剪后的值"才是真正入库并推给 PiCore 的值。
        let trimmed = APIKeyNames.normalizeValue(value)
        guard !trimmed.isEmpty, !APIKeyNames.hasControlCharacters(trimmed) else {
            return KeychainOutcome(status: errSecParam)
        }
        let status = backend.put(service: serviceName, account: name, value: trimmed)
        PiLog.info("钥匙串写入：\(name) → \(status == errSecSuccess ? "ok" : "status=\(status)")", "keychain")
        return KeychainOutcome(status: status)
    }

    /// 读取明文（仅在需要推送给 PiCore 时调用，切勿写日志）。
    public func load(name rawName: String) -> String? {
        let name = APIKeyNames.normalize(rawName)
        guard APIKeyNames.isAllowed(name) else { return nil }
        let result = backend.read(service: serviceName, account: name)
        return result.status == errSecSuccess ? result.value : nil
    }

    /// 删除一条；条目不存在按成功语义处理（`isMissing`）。
    @discardableResult
    public func delete(name rawName: String) -> KeychainOutcome {
        let name = APIKeyNames.normalize(rawName)
        guard APIKeyNames.isAllowed(name) else { return KeychainOutcome(status: errSecParam) }
        let status = backend.remove(service: serviceName, account: name)
        PiLog.info("钥匙串删除：\(name) → status=\(status)", "keychain")
        return KeychainOutcome(status: status == errSecItemNotFound ? errSecSuccess : status)
    }

    /// 列出已存的白名单键名（按字母序）；访问失败返回空数组。
    public func listKeys() -> [String] {
        let result = backend.accounts(service: serviceName)
        guard result.status == errSecSuccess else {
            PiLog.warn("钥匙串枚举失败：status=\(result.status)", "keychain")
            return []
        }
        return result.accounts.filter { APIKeyNames.isAllowed($0) }.sorted()
    }

    /// 是否存在该键（只探测，不取明文）。
    public func contains(name: String) -> Bool {
        listKeys().contains(APIKeyNames.normalize(name))
    }
}

/// 界面用的配置项状态摘要：键名 + 掩码/明文 + 来源（本地钥匙串 / 服务端内存）。
public struct APIKeyStatus: Sendable, Equatable, Identifiable {
    public let name: String
    /// `secret` / `config`；未知时按 `secret` 处理（更保守：只显示掩码）。
    public let kind: APIKeyKind
    /// 钥匙串里是否已有该键。
    public let inKeychain: Bool
    /// PiCore 内存中是否已有该键（来自 `GET /api/secrets`）。
    public let onServer: Bool
    /// 服务端返回的掩码（`***` + 尾 4 位）；config 型与本地无值时为 nil。
    public let masked: String?
    /// 服务端回显的明文，仅 config 型有值（`*_BASE_URL` 之类本来就不敏感）。
    public let plainValue: String?

    public var id: String { name }
    public var isConfig: Bool { kind == .config }

    public init(
        name: String,
        kind: APIKeyKind = .secret,
        inKeychain: Bool,
        onServer: Bool,
        masked: String?,
        plainValue: String? = nil
    ) {
        self.name = name
        self.kind = kind
        self.inKeychain = inKeychain
        self.onServer = onServer
        self.masked = masked
        self.plainValue = plainValue
    }

    /// 界面展示的一行状态文案。
    public var summary: String {
        if isConfig {
            guard let plainValue else {
                return onServer ? "服务端有值（未回显）" : "未配置"
            }
            return inKeychain ? "已存钥匙串 · 服务端 \(plainValue)" : "仅服务端 \(plainValue)"
        }
        if let masked, onServer {
            return inKeychain ? "已存钥匙串 · 服务端 \(masked)" : "仅服务端 \(masked)"
        }
        if inKeychain { return "已存钥匙串 · 未推送" }
        return "未配置"
    }
}
