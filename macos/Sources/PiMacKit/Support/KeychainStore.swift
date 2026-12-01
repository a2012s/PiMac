import Foundation
import Security

/// API Key 的键名规则（与 PiCore `picore/picore/secrets.py` 保持一致）。
///
/// 白名单只有两条：`ANTHROPIC_API_KEY`、`OPENAI_API_KEY`，以及它们同前缀的
/// `_API_KEY` 变体（例如 `ANTHROPIC_AWS_API_KEY`）。其他名字一律拒绝，
/// 避免把任意系统变量（`PATH`、`DYLD_*`）当成密钥推给 PiCore 再注入子进程。
public enum APIKeyNames {
    /// 固定允许的键名。
    public static let exact: Set<String> = ["ANTHROPIC_API_KEY", "OPENAI_API_KEY"]
    /// 允许的前缀（配合 `_API_KEY` 后缀构成变体）。
    public static let prefixes: [String] = ["ANTHROPIC_", "OPENAI_"]
    /// 变体键名统一后缀。
    public static let suffix = "_API_KEY"

    /// 键名是否属于白名单。
    public static func isAllowed(_ raw: String) -> Bool {
        let name = normalize(raw)
        guard !name.isEmpty else { return false }
        if exact.contains(name) { return true }
        guard name.hasSuffix(suffix) else { return false }
        return prefixes.contains { name.hasPrefix($0) }
    }

    /// 裁掉首尾空白（键名本身不允许再含空白）。
    public static func normalize(_ raw: String) -> String {
        raw.trimmingCharacters(in: .whitespacesAndNewlines)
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
        guard !value.isEmpty, value == value.trimmingCharacters(in: .whitespacesAndNewlines) else {
            return KeychainOutcome(status: errSecParam)
        }
        let status = backend.put(service: serviceName, account: name, value: value)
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

/// 界面用的密钥状态摘要：键名 + 掩码 + 来源（本地钥匙串 / 服务端内存）。
public struct APIKeyStatus: Sendable, Equatable, Identifiable {
    public let name: String
    /// 钥匙串里是否已有该键。
    public let inKeychain: Bool
    /// PiCore 内存中是否已有该键（来自 `GET /api/secrets`）。
    public let onServer: Bool
    /// 服务端返回的掩码（`***` + 尾 4 位），本地无值时为 nil。
    public let masked: String?

    public var id: String { name }

    public init(name: String, inKeychain: Bool, onServer: Bool, masked: String?) {
        self.name = name
        self.inKeychain = inKeychain
        self.onServer = onServer
        self.masked = masked
    }

    /// 界面展示的一行状态文案。
    public var summary: String {
        if let masked, onServer {
            return inKeychain ? "已存钥匙串 · 服务端 \(masked)" : "仅服务端 \(masked)"
        }
        if inKeychain { return "已存钥匙串 · 未推送" }
        return "未配置"
    }
}
