import Security
import XCTest
@testable import PiMacKit

/// 可编排的钥匙串后端：用来模拟"无签名 / 无权限 / 已锁定"等降级场景。
final class FakeKeychainBackend: KeychainBackend, @unchecked Sendable {
    enum Mode {
        /// 正常读写。
        case working
        /// 所有操作都返回指定 OSStatus（模拟 errSecMissingEntitlement 等）。
        case failing(Int32)
        /// 读已成功但写入失败的混合场景（模拟未签名机器上 SecItemAdd 被拒）。
        case readOnly(Int32)
    }

    private let lock = NSLock()
    private var storage: [String: String] = [:]
    private(set) var putCount = 0
    private(set) var removeCount = 0
    private(set) var readCount = 0
    private var mode: Mode

    init(mode: Mode = .working, seed: [String: String] = [:]) {
        self.mode = mode
        self.storage = seed
    }

    func setMode(_ mode: Mode) {
        lock.lock()
        defer { lock.unlock() }
        self.mode = mode
    }

    private func currentMode() -> Mode {
        lock.lock()
        defer { lock.unlock() }
        return mode
    }

    func put(service: String, account: String, value: String) -> Int32 {
        lock.lock()
        defer { lock.unlock() }
        putCount += 1
        switch mode {
        case .working:
            storage[account] = value
            return errSecSuccess
        case .failing(let status), .readOnly(let status):
            return status
        }
    }

    func read(service: String, account: String) -> (status: Int32, value: String?) {
        lock.lock()
        defer { lock.unlock() }
        readCount += 1
        switch mode {
        case .working, .readOnly:
            guard let value = storage[account] else { return (errSecItemNotFound, nil) }
            return (errSecSuccess, value)
        case .failing(let status):
            return (status, nil)
        }
    }

    func remove(service: String, account: String) -> Int32 {
        lock.lock()
        defer { lock.unlock() }
        removeCount += 1
        switch mode {
        case .working:
            return storage.removeValue(forKey: account) == nil ? errSecItemNotFound : errSecSuccess
        case .failing(let status), .readOnly(let status):
            return status
        }
    }

    func accounts(service: String) -> (status: Int32, accounts: [String]) {
        lock.lock()
        defer { lock.unlock() }
        switch mode {
        case .working, .readOnly:
            return (storage.isEmpty ? errSecItemNotFound : errSecSuccess, storage.keys.sorted())
        case .failing(let status):
            return (status, [])
        }
    }
}

final class APIKeyNamesTests: XCTestCase {
    func testWhitelistMatchesPiCore() {
        // 与 picore/picore/secrets.py 的白名单保持一致，防止两端漂移。
        XCTAssertTrue(APIKeyNames.isAllowed("ANTHROPIC_API_KEY"))
        XCTAssertTrue(APIKeyNames.isAllowed("OPENAI_API_KEY"))
        XCTAssertTrue(APIKeyNames.isAllowed("ANTHROPIC_AWS_API_KEY"))
        XCTAssertTrue(APIKeyNames.isAllowed("  ANTHROPIC_API_KEY  "), "首尾空白应被归一化后再判定")
        XCTAssertTrue(APIKeyNames.isAllowed("BAILIAN_API_KEY"), "自定义 provider（百炼）应可入库")

        XCTAssertFalse(APIKeyNames.isAllowed("ANTHROPIC_BASE_URL"), "非 _API_KEY 后缀不得通过")
        XCTAssertFalse(APIKeyNames.isAllowed("BAILIAN_BASE_URL"), "百炼端点走 models.json，不收环境变量")
        XCTAssertFalse(APIKeyNames.isAllowed("PATH"))
        XCTAssertFalse(APIKeyNames.isAllowed("DYLD_INSERT_LIBRARIES"))
        XCTAssertFalse(APIKeyNames.isAllowed("GOOGLE_API_KEY"), "未授权前缀不得通过")
        XCTAssertFalse(APIKeyNames.isAllowed(""))
        XCTAssertFalse(APIKeyNames.isAllowed("anthropic_api_key"), "键名大小写敏感")
    }

    func testMaskNeverExposesMoreThanFourChars() {
        XCTAssertEqual(APIKeyNames.mask("sk-ant-api03-abcdefgh1234"), "***1234")
        XCTAssertEqual(APIKeyNames.mask("1234"), "***")
        XCTAssertEqual(APIKeyNames.mask("123"), "***")
        XCTAssertEqual(APIKeyNames.mask(""), "***")
    }

    func testKindSeparatesSecretsFromConfigs() {
        // 密钥型：写钥匙串、只回尾 4 位。
        XCTAssertEqual(APIKeyNames.kind(of: "OPENAI_API_KEY"), .secret)
        XCTAssertEqual(APIKeyNames.kind(of: "ANTHROPIC_OAUTH_TOKEN"), .secret)
        // 配置型：非敏感，允许明文回显（BASE_URL / region / 部署映射等）。
        XCTAssertEqual(APIKeyNames.kind(of: "AZURE_OPENAI_BASE_URL"), .config)
        XCTAssertEqual(APIKeyNames.kind(of: "AZURE_OPENAI_RESOURCE_NAME"), .config)
        XCTAssertEqual(APIKeyNames.kind(of: "AWS_REGION"), .config)
        XCTAssertNil(APIKeyNames.kind(of: "OPENAI_BASE_URL"), "pi 不读 OPENAI_BASE_URL，不属于任何已知键")
        XCTAssertNil(APIKeyNames.kind(of: "PATH"))
    }

    func testVariantLongestFamilyWins() {
        // 家族前缀按长度倒序匹配：AZURE_OPENAI 必须优先于更短的 AZURE。
        XCTAssertEqual(APIKeyNames.kind(of: "AZURE_OPENAI_STAGING_API_KEY"), .secret)
        XCTAssertEqual(APIKeyNames.normalize("  AZURE_OPENAI_STAGING_API_KEY  "), "AZURE_OPENAI_STAGING_API_KEY")
        XCTAssertEqual(APIKeyNames.kind(of: "ANTHROPIC_AWS_API_KEY"), .secret)
    }

    func testCatalogPayloadDecodesKindsInsteadOfDroppingThem() {
        // 字段名漂移（kind/entries）会让界面把所有项都当未知密钥，这里钉住解码结果。
        let json = """
        {"providers":[{"id":"azure-openai","label":"Azure OpenAI","tier":"standard","note":"n",
        "entries":[{"name":"AZURE_OPENAI_API_KEY","kind":"secret"},{"name":"AZURE_OPENAI_BASE_URL","kind":"config"}]}]}
        """
        guard let payload = try? JSONDecoder().decode(ProvidersPayload.self, from: Data(json.utf8)) else {
            return XCTFail("provider 清单解码失败")
        }
        let group = try? XCTUnwrap(payload.providers?.first)
        XCTAssertEqual(group?.id, "azure-openai")
        XCTAssertEqual(group?.entries.map(\.name), ["AZURE_OPENAI_API_KEY", "AZURE_OPENAI_BASE_URL"])
        XCTAssertEqual(group?.entries.map(\.isConfig), [false, true])
        XCTAssertEqual(group?.isCloud, false)
    }

    func testEveryKnownNameResolvesToAKind() {
        // 清单里的每一项都必须能分类；否则界面会把它当密钥遮起来、或反之。
        XCTAssertFalse(APIKeyNames.exact.isEmpty)
        for name in APIKeyNames.exact {
            XCTAssertNotNil(APIKeyNames.kind(of: name), "未分类的键名：\(name)")
        }
        for name in APIKeyNames.configs {
            XCTAssertTrue(APIKeyNames.exact.contains(name), "配置型必须同时在白名单内：\(name)")
        }
    }
}

final class KeychainStoreTests: XCTestCase {
    func testSaveLoadDeleteRoundtrip() {
        let backend = FakeKeychainBackend()
        let store = KeychainStore(serviceName: "test.pimac.apikey", backend: backend)

        XCTAssertTrue(store.save(name: "ANTHROPIC_API_KEY", value: "sk-ant-secret-value").isSuccess)
        XCTAssertEqual(store.load(name: "ANTHROPIC_API_KEY"), "sk-ant-secret-value")
        XCTAssertEqual(store.listKeys(), ["ANTHROPIC_API_KEY"])

        XCTAssertTrue(store.delete(name: "ANTHROPIC_API_KEY").isSuccess)
        XCTAssertNil(store.load(name: "ANTHROPIC_API_KEY"))
        XCTAssertEqual(store.listKeys(), [])
    }

    func testSaveOverwritesExistingValue() {
        let backend = FakeKeychainBackend(seed: ["OPENAI_API_KEY": "old-value"])
        let store = KeychainStore(serviceName: "test.pimac.apikey", backend: backend)

        XCTAssertTrue(store.save(name: "OPENAI_API_KEY", value: "new-value").isSuccess)
        XCTAssertEqual(store.load(name: "OPENAI_API_KEY"), "new-value")
        XCTAssertEqual(store.listKeys(), ["OPENAI_API_KEY"])
    }

    func testRejectsNamesOutsideWhitelistBeforeTouchingBackend() {
        let backend = FakeKeychainBackend()
        let store = KeychainStore(serviceName: "test.pimac.apikey", backend: backend)

        let outcome = store.save(name: "PATH", value: "/usr/bin")
        XCTAssertFalse(outcome.isSuccess)
        XCTAssertEqual(backend.putCount, 0, "非白名单键名不得写入钥匙串")
        XCTAssertTrue(store.listKeys().isEmpty)
    }

    func testRejectsEmptyOrWhitespaceOnlyValue() {
        let backend = FakeKeychainBackend()
        let store = KeychainStore(serviceName: "test.pimac.apikey", backend: backend)

        XCTAssertFalse(store.save(name: "ANTHROPIC_API_KEY", value: "").isSuccess)
        XCTAssertFalse(store.save(name: "ANTHROPIC_API_KEY", value: "   \n\t ").isSuccess)
        XCTAssertEqual(backend.putCount, 0)
    }

    func testPaddedValueIsTrimmedInsteadOfRejected() {
        // 回归：从控制台复制密钥几乎必然带尾随换行，旧实现直接判 errSecParam，
        // 界面回「密钥值格式不受支持」，而服务端其实是 strip 后照收。
        let backend = FakeKeychainBackend()
        let store = KeychainStore(serviceName: "test.pimac.apikey", backend: backend)

        let outcome = store.save(name: "BAILIAN_API_KEY", value: "  sk-sp-abc.def-123\n")
        XCTAssertTrue(outcome.isSuccess)
        XCTAssertEqual(store.load(name: "BAILIAN_API_KEY"), "sk-sp-abc.def-123", "入库值必须是裁剪后的")
        // 内部夹换行仍要拒绝：那不是密钥，是粘贴事故
        XCTAssertFalse(store.save(name: "BAILIAN_API_KEY", value: "sk-sp-abc\ndef").isSuccess)
    }

    func testDeleteMissingItemIsTreatedAsSuccess() {
        let backend = FakeKeychainBackend()
        let store = KeychainStore(serviceName: "test.pimac.apikey", backend: backend)

        let outcome = store.delete(name: "ANTHROPIC_API_KEY")
        XCTAssertTrue(outcome.isSuccess)
        XCTAssertEqual(backend.removeCount, 1)
    }

    /// 评审要求的核心降级用例：无签名机器上钥匙串返回 errSecMissingEntitlement。
    func testMissingEntitlementDegradesWithoutCrashing() {
        let backend = FakeKeychainBackend(mode: .failing(errSecMissingEntitlement))
        let store = KeychainStore(serviceName: "test.pimac.apikey", backend: backend)

        let outcome = store.save(name: "ANTHROPIC_API_KEY", value: "sk-ant-secret-value")
        XCTAssertFalse(outcome.isSuccess)
        XCTAssertEqual(outcome.status, errSecMissingEntitlement)
        XCTAssertNotNil(outcome.degradedReason)
        XCTAssertTrue(outcome.degradedReason?.contains("未签名") ?? false)

        XCTAssertNil(store.load(name: "ANTHROPIC_API_KEY"))
        XCTAssertTrue(store.listKeys().isEmpty, "枚举失败必须回退为空数组而不是崩溃")
        XCTAssertFalse(store.delete(name: "ANTHROPIC_API_KEY").isSuccess)
    }

    func testInteractionNotAllowedDegradesWithoutCrashing() {
        let backend = FakeKeychainBackend(mode: .failing(errSecInteractionNotAllowed))
        let store = KeychainStore(serviceName: "test.pimac.apikey", backend: backend)

        let outcome = store.save(name: "OPENAI_API_KEY", value: "sk-openai-secret")
        XCTAssertFalse(outcome.isSuccess)
        XCTAssertNotNil(outcome.degradedReason)
        XCTAssertNil(store.load(name: "OPENAI_API_KEY"))
    }

    /// 混合场景：读可用、写被拒（未签名机器上常见）。
    func testWriteRejectedButExistingValueStillReadable() {
        let backend = FakeKeychainBackend(mode: .working, seed: ["ANTHROPIC_API_KEY": "existing"])
        backend.setMode(.readOnly(errSecMissingEntitlement))
        let store = KeychainStore(serviceName: "test.pimac.apikey", backend: backend)

        XCTAssertFalse(store.save(name: "ANTHROPIC_API_KEY", value: "new").isSuccess)
        XCTAssertEqual(store.load(name: "ANTHROPIC_API_KEY"), "existing")
        XCTAssertEqual(store.listKeys(), ["ANTHROPIC_API_KEY"])
    }

    /// 真实 `SecItem*` 实现：本机无签名身份时要么成功、要么返回明确 OSStatus，
    /// 绝不允许抛异常或崩溃；无论结果如何都清理测试条目。
    func testSecurityBackendNeverCrashesInUnsignedEnvironment() {
        let service = "com.pimac.apikey.unsigned-test"
        let account = "ANTHROPIC_API_KEY"
        let store = KeychainStore(serviceName: service, backend: SecurityKeychainBackend())
        defer { _ = store.delete(name: account) }

        let outcome = store.save(name: account, value: "sk-ant-probe-value")
        if outcome.isSuccess {
            XCTAssertEqual(store.load(name: account), "sk-ant-probe-value")
            XCTAssertTrue(store.listKeys().contains(account))
        } else {
            XCTAssertNotNil(outcome.degradedReason, "失败时必须给出可读的降级说明")
            XCTAssertNil(store.load(name: account))
        }
    }

    func testMaskedHintUsedForDisplayNeverLeaksValue() {
        let backend = FakeKeychainBackend(seed: ["ANTHROPIC_API_KEY": "sk-ant-api03-zzzz9876"])
        let store = KeychainStore(serviceName: "test.pimac.apikey", backend: backend)

        let status = APIKeyStatus(
            name: "ANTHROPIC_API_KEY",
            inKeychain: store.listKeys().contains("ANTHROPIC_API_KEY"),
            onServer: true,
            masked: APIKeyNames.mask(store.load(name: "ANTHROPIC_API_KEY") ?? "")
        )
        XCTAssertEqual(status.masked, "***9876")
        XCTAssertTrue(status.summary.contains("***9876"))
        XCTAssertFalse(status.summary.contains("sk-ant-api03"), "状态文案不得含明文前缀")
    }
}

final class SecretSummaryDecodingTests: XCTestCase {
    func testSecretsPayloadDecodesNameAndMaskOnly() throws {
        let json = #"{"items":[{"name":"ANTHROPIC_API_KEY","masked":"***1234"}],"count":1}"#
        let payload = try JSONDecoder().decode(SecretsPayload.self, from: Data(json.utf8))
        XCTAssertEqual(payload.count, 1)
        XCTAssertEqual(payload.items?.first?.name, "ANTHROPIC_API_KEY")
        XCTAssertEqual(payload.items?.first?.masked, "***1234")
    }

    func testMutationPayloadDecodesDeleteResult() throws {
        let put = try JSONDecoder().decode(SecretMutationPayload.self, from: Data(#"{"name":"OPENAI_API_KEY","masked":"***abcd"}"#.utf8))
        XCTAssertEqual(put.masked, "***abcd")
        XCTAssertNil(put.deleted)

        let deleted = try JSONDecoder().decode(SecretMutationPayload.self, from: Data(#"{"name":"OPENAI_API_KEY","deleted":true}"#.utf8))
        XCTAssertTrue(deleted.deleted ?? false)
    }
}
